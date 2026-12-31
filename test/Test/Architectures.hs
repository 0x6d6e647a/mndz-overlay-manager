{-# LANGUAGE OverloadedStrings #-}

-- | Which architectures an ebuild can name: what the metadata cache says,
-- which versions fit a dependency, and the rule that follows from both.
module Test.Architectures (unitTests, integrationTests, writeWithEntry) where

import Control.Monad (forM_)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Overlay.Version (EbuildVersion (..), comparePV, renderPVNoRev)
import System.Directory (createDirectoryIfMissing, createDirectoryLink)
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Support (referenceRows)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Test.Tasty.QuickCheck (Property, arbitrary, chooseInt, elements, forAll, listOf, listOf1, resize, testProperty, (.&&.), (===), (==>))
import Update.Apply.TestSupport
  ( Architectures (..),
    CacheEntry (..),
    EbuildArchitectures (..),
    FlagRule (..),
    PackageVersion (..),
    architecturesOf,
    atomParts,
    describeChanges,
    ebuildArchitectures,
    neededPackages,
    newPackageVersions,
    parseCacheEntry,
    parsePackageVersion,
    parsePortageVersion,
    readCacheEntry,
    satisfiesAtom,
    setEbuildArchitectures,
    versionsOf,
    withoutDownload,
  )
import Update.Architectures.Plan (EbuildRule (..), ListedArchitectures (..), listedArchitectures)
import Update.Md5Cache (cacheFilePath, ebuildFileMd5)
import Update.OverlayTree (withNewTreeLock)
import Update.Types (mkPackageKey, packageKeyText)

unitTests :: TestTree
unitTests =
  testGroup
    "Architectures"
    [ testGroup
        "versions"
        [ testCase "Portage orders them the same way" testPortageOrder,
          testCase "Portage finds the same ones for a dependency" testPortageProvides,
          testCase "text that is no version" testNoVersion
        ],
      testGroup
        "default dependencies"
        [ testCase "a missing dependency drops an architecture" testMissing,
          testCase "one that appears later brings it back" testAppears,
          testCase "behind a flag that is off" testFlagOff,
          testCase "behind a flag that is on" testFlagOn,
          testCase "one alternative is enough" testAlternatives,
          testCase "every alternative is missing" testNoAlternative,
          testCase "alternatives behind flags that are off need nothing" testNoneApplies,
          testCase "only a patched version exists" testPatched,
          testCase "a version or slot that no version has" testUnfit,
          testCase "conditions on the architecture and the system" testSystemFlags,
          testCase "blockers are ignored" testBlocker,
          testCase "a dependency that an eclass adds" testEclassDependency,
          testCase "every package that a dependency names" testNeededPackages,
          testCase "a value that cannot be read is an error" testUnreadable
        ],
      testGroup
        "flags"
        [ testCase "an optional driver without a package" testOptionalDriver,
          testCase "a driver that becomes available" testDriverAvailable,
          testCase "a flag that has to stay on" testRequiredFlag,
          testCase "no rule for an architecture that is dropped" testNoRuleForDropped
        ],
      testGroup
        "downloads"
        [ testCase "one file for each architecture" testDownloads,
          testCase "one file for all" testSharedDownload,
          testCase "a shared file does not stand for a missing one" testSharedAndOwn
        ],
      testGroup
        "the block of flag rules"
        [ testCase "an optional driver without a package" testBlockWritten,
          testCase "a driver that becomes available" testBlockReplaced,
          testCase "a rule written by hand" testHandWrittenRule,
          testCase "where the block goes" testBlockPlace,
          testCase "a block that cannot be read is an error" testBlockUnreadable
        ],
      testGroup
        "listed architectures"
        [ testCase "the list and the ebuild differ" testListDiffers,
          testCase "no download for a listed architecture" testListedDownload,
          testCase "one download for all" testListedShared,
          testCase "no architecture is left" testListedNothingLeft
        ],
      testGroup
        "changes"
        [ testCase "one reason" testOneReason,
          testCase "two reasons" testTwoReasons,
          testCase "an added architecture" testAddedArchitecture,
          testCase "a flag rule" testFlagRuleChanges,
          testCase "every kind of change" testChangeOrder,
          testCase "nothing changes" testNoChange
        ],
      testGroup
        "Properties"
        [ testProperty "numbers compare as the planned versions do" propPlannedOrder,
          testProperty "the block holds the rules and touches nothing else" propBlock
        ]
    ]

integrationTests :: TestTree
integrationTests =
  testGroup
    "Architectures files"
    [ testCase "a missing entry" testEntryMissing,
      testCase "a stale entry" testEntryStale,
      testCase "live versions provide nothing" testLive,
      testCase "both repositories are read, once" testReadOnce,
      testCase "a providing package that cannot be read is not absent" testProviderUnreadable,
      testCase "an overlay package with a stale entry" testProviderStale
    ]

------------------------------------------------------------------------
-- Versions
------------------------------------------------------------------------

testPortageOrder :: IO ()
testPortageOrder = forM_ ["versions.tsv", "suffixes.tsv"] $ \table -> do
  rows <- referenceRows table
  assertTrue "has rows" (length rows > 200)
  forM_ rows $ \row -> do
    let answers = [(l, r, order) | [left, order, right] <- [row], Just l <- [parsePortageVersion left], Just r <- [parsePortageVersion right]]
    assertEq "both parse" 1 (length answers)
    forM_ answers $ \(l, r, order) -> do
      assertEq (T.unpack (T.unwords row)) (Map.lookup order orders) (Just (compare l r))
      assertEq (T.unpack (T.unwords row) <> ", equal") (order == "=") (l == r)
  where
    orders = Map.fromList [("<", LT), ("=", EQ), (">", GT)] :: Map Text Ordering

testPortageProvides :: IO ()
testPortageProvides = do
  rows <- referenceRows "provides.tsv"
  assertTrue "has rows" (length rows > 400)
  forM_ rows $ \row -> do
    let answers =
          [ (answer == "true", satisfiesAtom atom version)
          | [text, number, slot, answer] <- [row],
            Just atom <- [atomParts text],
            Just version <- [parsePackageVersion number ("SLOT=" <> slot)]
          ]
    assertEq "both parse" 1 (length answers)
    forM_ answers $ uncurry (assertEq (T.unpack (T.unwords row)))

testNoVersion :: IO ()
testNoVersion = do
  assertEq "refused" [] (mapMaybe parsePortageVersion ["", "a", "1.", ".1", "1..2", "1ab", "1_foo", "1_p1a", "1-r", "1.0-rc1"])
  assertEq "no package version" Nothing (parsePackageVersion "scm" "SLOT=0\nKEYWORDS=amd64")
  assertEq "a pattern needs =" (Just False) (satisfies ">=a/b-1.2*" "1.2")
  where
    satisfies text number = satisfiesAtom <$> atomParts text <*> parsePackageVersion number "SLOT=0"

-- | Versions that only differ in zeros at the end are left out: 1.0 is 1 for
-- 'comparePV', and more than 1 for Gentoo.
propPlannedOrder :: Property
propPlannedOrder = forAll numbers $ \a -> forAll numbers $ \b ->
  (a == b || trimmed a /= trimmed b) ==>
    (compare <$> parsed a <*> parsed b) === comparePV (version a) (version b)
      .&&. (compare <$> parsed a <*> parsed (a <> [1])) === Just LT
  where
    numbers = map toEnum <$> resize 4 (listOf1 (chooseInt (0, 12)))
    trimmed = reverse . dropWhile (== 0) . reverse
    version ns = Numeric ns Nothing
    parsed = parsePortageVersion . renderPVNoRev . version

------------------------------------------------------------------------
-- The rule
------------------------------------------------------------------------

-- | The versions of packages: name, version, slot and keywords.
type World = [(Text, Text, Text, Text)]

inWorld :: World -> Text -> [PackageVersion]
inWorld world package = [v | (name, version, slot, keywords) <- world, name == package, Just v <- [parsePackageVersion version (T.unlines ["KEYWORDS=" <> keywords, "SLOT=" <> slot])]]

entryOf :: [Text] -> IO CacheEntry
entryOf = assertRight "entry" . parseCacheEntry . T.unlines

ruleOf :: World -> [Text] -> [Text] -> IO Architectures
ruleOf world arches fields = (\entry -> architecturesOf (inWorld world) entry (Set.fromList arches)) <$> entryOf fields

missingOn :: Architectures -> [(Text, [Text])]
missingOn result = [(arch, Set.toList packages) | (arch, packages) <- Map.toList (arMissing result)]

craftArches :: [Text]
craftArches = ["amd64", "arm", "arm64", "loong", "ppc64", "riscv", "s390", "sparc", "x86"]

gridcraft :: [Text]
gridcraft = ["RDEPEND=media-libs/vulkan-loader >=sys-apps/xdg-desktop-portal-1.18", "SLOT=0"]

testMissing :: IO ()
testMissing = do
  result <-
    ruleOf
      [ ("media-libs/vulkan-loader", "1.4.330", "0", "amd64 arm arm64 ~loong ppc64 ~riscv x86"),
        ("sys-apps/xdg-desktop-portal", "1.20.3", "0", "amd64 arm arm64 ~loong ppc64 ~riscv x86")
      ]
      craftArches
      gridcraft
  assertEq "staying" (Set.fromList ["amd64", "arm", "arm64", "loong", "ppc64", "riscv", "x86"]) (arStaying result)
  assertEq "missing" [(arch, ["media-libs/vulkan-loader", "sys-apps/xdg-desktop-portal"]) | arch <- ["s390", "sparc"]] (missingOn result)

testAppears :: IO ()
testAppears = do
  result <-
    ruleOf
      [ ("media-libs/vulkan-loader", "1.4.330", "0", "amd64 arm arm64 ~loong ppc64 ~riscv ~s390 x86"),
        ("sys-apps/xdg-desktop-portal", "1.20.3", "0", "amd64 arm arm64 ~loong ppc64 ~riscv ~s390 x86")
      ]
      craftArches
      gridcraft
  assertEq "s390 stays" ["sparc"] (map fst (missingOn result))

filmcraft :: [Text]
filmcraft = ["IUSE=+cli gui nvenc", "RDEPEND=nvenc? ( x11-drivers/nvidia-drivers ) gui? ( dev-libs/wayland )"]

filmWorld :: Text -> World
filmWorld driverArches =
  [ ("x11-drivers/nvidia-drivers", "595.80", "0/595", driverArches),
    ("dev-libs/wayland", "1.24.0", "0", "amd64 arm arm64 ~loong ppc64 ~riscv")
  ]

testFlagOff :: IO ()
testFlagOff = do
  result <- ruleOf (filmWorld "-* amd64 ~arm64") ["amd64", "riscv"] filmcraft
  assertEq "riscv stays" (Set.fromList ["amd64", "riscv"]) (arStaying result)

testFlagOn :: IO ()
testFlagOn = do
  result <- ruleOf [("app-text/ronn-ng", "0.10.1", "0", "amd64 arm64")] ["amd64", "loong"] ["IUSE=+man", "BDEPEND=man? ( app-text/ronn-ng )"]
  assertEq "loong is dropped" [("loong", ["app-text/ronn-ng"])] (missingOn result)
  assertEq "amd64 stays" (Set.singleton "amd64") (arStaying result)

claudes :: World
claudes = [("dev-util/claude-code-bin", "2.1.358", "0", "-* ~amd64 ~arm64"), ("dev-util/claude-code", "2.0.0", "0", "~amd64")]

testAlternatives :: IO ()
testAlternatives = do
  result <- ruleOf claudes ["amd64", "arm64"] ["RDEPEND=|| ( dev-util/claude-code-bin dev-util/claude-code )"]
  assertEq "both stay" (Set.fromList ["amd64", "arm64"]) (arStaying result)

testNoAlternative :: IO ()
testNoAlternative = do
  result <- ruleOf (("a/b", "1", "0", "x86") : claudes) ["x86"] ["RDEPEND=|| ( dev-util/claude-code-bin ( a/b dev-util/claude-code ) )"]
  assertEq "what each alternative lacks" [("x86", ["dev-util/claude-code", "dev-util/claude-code-bin"])] (missingOn result)

testNoneApplies :: IO ()
testNoneApplies = do
  result <- ruleOf [] ["amd64"] ["IUSE=x y", "RDEPEND=|| ( x? ( a/b ) y? ( c/d ) )"]
  assertEq "amd64 stays" (Set.singleton "amd64") (arStaying result)

testPatched :: IO ()
testPatched = do
  result <- ruleOf [("app-arch/unzip", "6.0_p29", "0", "amd64 ~mips")] ["amd64", "mips", "s390"] ["BDEPEND=app-arch/unzip"]
  assertEq "where the version is" (Set.fromList ["amd64", "mips"]) (arStaying result)

testUnfit :: IO ()
testUnfit = do
  result <-
    ruleOf
      [("a/new", "1", "0", "amd64 arm64"), ("a/new", "2", "0", "~amd64"), ("a/slot", "5", "5", "amd64"), ("a/slot", "4", "4", "arm64")]
      ["amd64", "arm64"]
      ["DEPEND=>=a/new-2:= a/slot:5="]
  assertEq "both on arm64" [("arm64", ["a/new", "a/slot"])] (missingOn result)

testSystemFlags :: IO ()
testSystemFlags = do
  result <-
    ruleOf
      []
      ["amd64", "arm64"]
      ["PDEPEND=arm64? ( a/arm ) elibc_musl? ( a/musl )", "IDEPEND=!arm64? ( !elibc_glibc? ( a/other ) kernel_linux? ( a/linux ) )"]
  assertEq "conditions" [("amd64", ["a/linux"]), ("arm64", ["a/arm"])] (missingOn result)

testBlocker :: IO ()
testBlocker = do
  result <- ruleOf [] ["amd64"] ["RDEPEND=!a/b !!<c/d-2 !a/b? ( )"]
  assertEq "amd64 stays" (Set.singleton "amd64") (arStaying result)

testEclassDependency :: IO ()
testEclassDependency = do
  result <- ruleOf [("dev-build/ninja", "1.13", "0", "amd64 ~mips")] ["amd64", "mips"] ["BDEPEND=dev-build/ninja || ( >=dev-lang/rust-bin-1.88:* >=dev-lang/rust-1.88:* )", "INHERIT=cargo"]
  assertEq "every alternative is named" [(arch, ["dev-lang/rust", "dev-lang/rust-bin"]) | arch <- ["amd64", "mips"]] (missingOn result)

testNeededPackages :: IO ()
testNeededPackages = do
  entry <- entryOf ["IUSE=x", "DEPEND=>=a/one-1:= !a/no", "BDEPEND=x? ( a/two[y?] ) || ( a/three ( a/four ) )", "SRC_URI=https://example.org/a/file.tar.xz"]
  assertEq "all of them" (Set.fromList ["a/one", "a/two", "a/three", "a/four"]) (neededPackages entry)

testUnreadable :: IO ()
testUnreadable = forM_ [("|| ( a/b", "unterminated || group"), ("x? ( a/b", "unterminated USE group"), ("( a/b", "unterminated group"), ("a/b )", "unbalanced group"), ("|| a/b", "|| without group")] $ \(value, reason) -> do
  err <- assertLeft (T.unpack value) (parseCacheEntry ("RDEPEND=" <> value))
  assertEq "reason" ("unparseable DEPEND-family (" <> reason <> ")") err

------------------------------------------------------------------------
-- Flags
------------------------------------------------------------------------

rulesOf :: Architectures -> [(Text, Bool, Text)]
rulesOf result = [(frFlag rule, frOn rule, frArch rule) | rule <- Set.toList (arRules result)]

filmArches :: [Text]
filmArches = ["amd64", "arm", "arm64", "loong", "ppc64", "riscv"]

testOptionalDriver :: IO ()
testOptionalDriver = do
  result <- ruleOf (filmWorld "-* amd64 ~arm64") filmArches filmcraft
  assertEq "every architecture stays" (Set.fromList filmArches) (arStaying result)
  assertEq "refused" [("nvenc", False, arch) | arch <- ["arm", "loong", "ppc64", "riscv"]] (rulesOf result)

testDriverAvailable :: IO ()
testDriverAvailable = do
  result <- ruleOf (filmWorld "-* amd64 ~arm64 ~riscv") filmArches filmcraft
  assertEq "no rule for riscv" [("nvenc", False, arch) | arch <- ["arm", "loong", "ppc64"]] (rulesOf result)

testRequiredFlag :: IO ()
testRequiredFlag = do
  result <- ruleOf [("a/bundled", "1", "0", "amd64 arm64"), ("a/system", "1", "0", "amd64")] ["amd64", "arm64"] ["IUSE=+bundled -other", "RDEPEND=bundled? ( a/bundled ) !bundled? ( a/system )"]
  assertEq "arm64 needs it" [("bundled", True, "arm64")] (rulesOf result)

testNoRuleForDropped :: IO ()
testNoRuleForDropped = do
  result <- ruleOf [("a/b", "1", "0", "amd64"), ("a/c", "1", "0", "amd64")] ["amd64", "arm64"] ["IUSE=x", "RDEPEND=a/b x? ( a/c )"]
  assertEq "dropped" ["arm64"] (map fst (missingOn result))
  assertEq "no rule" [] (rulesOf result)

------------------------------------------------------------------------
-- Downloads
------------------------------------------------------------------------

lackingDownload :: [Text] -> Text -> IO (Set Text)
lackingDownload arches uris = (`withoutDownload` Set.fromList arches) <$> entryOf ["IUSE=verify-sig", "SRC_URI=" <> uris]

testDownloads :: IO ()
testDownloads = do
  both <- lackingDownload ["amd64", "arm64"] "amd64? ( elibc_glibc? ( https://a/x.zip?v=1 -> x.zip ) elibc_musl? ( https://a/m.zip ) ) arm64? ( https://a/y.zip )"
  assertEq "both" Set.empty both
  one <- lackingDownload ["amd64", "arm64"] "amd64? ( https://a/x.zip -> x.zip )"
  assertEq "arm64 lacks it" (Set.singleton "arm64") one
  signature <- lackingDownload ["amd64"] "verify-sig? ( https://a/x.sig )"
  assertEq "a file for a flag that is off" (Set.singleton "amd64") signature

testSharedDownload :: IO ()
testSharedDownload = do
  shared <- lackingDownload ["amd64", "riscv", "x64-macos"] "https://a/qlot.tar.gz"
  assertEq "all have it" Set.empty shared
  nothing <- lackingDownload ["amd64", "arm64"] ""
  assertEq "nobody has one" (Set.fromList ["amd64", "arm64"]) nothing
  assertEq "no architectures" Set.empty =<< lackingDownload [] "https://a/qlot.tar.gz"

testSharedAndOwn :: IO ()
testSharedAndOwn = do
  missing <- lackingDownload ["amd64", "arm64", "x86"] "https://a/completions.txt amd64? ( https://a/x.zip ) arm64? ( https://a/y.zip )"
  assertEq "x86 has only the shared one" (Set.singleton "x86") missing

------------------------------------------------------------------------
-- The block of flag rules
------------------------------------------------------------------------

filmcraftText :: Text
filmcraftText =
  T.unlines
    [ "EAPI=8",
      "KEYWORDS=\"~amd64 ~arm\"",
      "IUSE=\"+gui +cli nvenc\"",
      "REQUIRED_USE=\"|| ( gui cli ) gui? ( || ( X wayland ) )\"",
      "RESTRICT=\"!test? ( test )\""
    ]

rulesText :: [FlagRule] -> Text -> IO Text
rulesText rules text = do
  own <- assertRight "read" (ebuildArchitectures text)
  written <- assertRight "write" (setEbuildArchitectures own {eaRules = Set.fromList rules} text)
  assertEq "read again" (Right own {eaRules = Set.fromList rules}) (ebuildArchitectures written)
  assertEq "written again" (Right written) (setEbuildArchitectures own {eaRules = Set.fromList rules} written)
  pure written

noNvenc :: [Text] -> [FlagRule]
noNvenc = map (FlagRule "nvenc" False)

testBlockWritten :: IO ()
testBlockWritten = do
  written <- rulesText (noNvenc ["riscv", "arm"]) filmcraftText
  assertEq
    "below the other rules"
    ( T.unlines
        [ "EAPI=8",
          "KEYWORDS=\"~amd64 ~arm\"",
          "IUSE=\"+gui +cli nvenc\"",
          "REQUIRED_USE=\"|| ( gui cli ) gui? ( || ( X wayland ) )\"",
          "# Flags without their dependencies on an architecture",
          "REQUIRED_USE+=\" arm? ( !nvenc ) riscv? ( !nvenc )\"",
          "RESTRICT=\"!test? ( test )\""
        ]
    )
    written

testBlockReplaced :: IO ()
testBlockReplaced = do
  both <- rulesText (noNvenc ["arm", "riscv"]) filmcraftText
  one <- rulesText (noNvenc ["arm"]) both
  assertEq "only arm" (T.replace " riscv? ( !nvenc )" "" both) one
  assertEq "no block" filmcraftText =<< rulesText [] one

testHandWrittenRule :: IO ()
testHandWrittenRule = do
  let byHand = filmcraftText <> "REQUIRED_USE+=\" arm64? ( !cli )\"\n"
  assertEq "not a rule of the block" (Right Set.empty) (eaRules <$> ebuildArchitectures byHand)
  written <- rulesText [FlagRule "gui" True "arm64"] byHand
  assertEq "both" (byHand <> "# Flags without their dependencies on an architecture\nREQUIRED_USE+=\" arm64? ( gui )\"\n") written
  assertEq "it stays" byHand =<< rulesText [] written

testBlockPlace :: IO ()
testBlockPlace = do
  let block = "# Flags without their dependencies on an architecture\nREQUIRED_USE+=\" arm? ( !nvenc )\"\n"
  assertEq "below IUSE" ("EAPI=8\nIUSE=\"nvenc\"\n" <> block <> "KEYWORDS=\"~arm\"\n") =<< rulesText (noNvenc ["arm"]) "EAPI=8\nIUSE=\"nvenc\"\nKEYWORDS=\"~arm\"\n"
  assertEq "below KEYWORDS" ("EAPI=8\nKEYWORDS=\"~arm\"\n" <> block <> "SLOT=0\n") =<< rulesText (noNvenc ["arm"]) "EAPI=8\nKEYWORDS=\"~arm\"\nSLOT=0\n"

testBlockUnreadable :: IO ()
testBlockUnreadable = forM_ cases $ \(block, reason) -> do
  err <- assertLeft (T.unpack reason) (ebuildArchitectures ("KEYWORDS=\"~arm\"\n" <> block))
  assertEq "reason" reason err
  assertEq "not written" (Left err) (setEbuildArchitectures (EbuildArchitectures ["~arm"] Set.empty) ("KEYWORDS=\"~arm\"\n" <> block))
  where
    marker = "# Flags without their dependencies on an architecture\n"
    quoted = "\"" <> T.strip marker <> "\""
    cases =
      [ (marker, "3: no REQUIRED_USE+= below " <> quoted),
        (marker <> "\nREQUIRED_USE+=\" arm? ( !x )\"\n", "3: no REQUIRED_USE+= below " <> quoted),
        (marker <> "REQUIRED_USE=\"arm? ( !x )\"\n", "3: no REQUIRED_USE+= below " <> quoted),
        (marker <> "REQUIRED_USE+=\" arm? ( !x )\"\n" <> marker, "4: a second " <> quoted),
        (marker <> "REQUIRED_USE+=\" arm? ( x? ( y ) )\"\n", "3: cannot read the flags in REQUIRED_USE:  arm? ( x? ( y ) )"),
        (marker <> "REQUIRED_USE+=\" arm? ( x\"\n", "3: cannot read the flags in REQUIRED_USE:  arm? ( x")
      ]

propBlock :: Property
propBlock = forAll rules $ \before -> forAll rules $ \after ->
  forAll (elements [filmcraftText, "KEYWORDS=\"~arm\"\n", "KEYWORDS=\"~arm\"\nIUSE=\"a\"\n\nsrc_install() {\n\t:\n}\n"]) $ \text ->
    let write wanted ebuild = ebuildArchitectures ebuild >>= \own -> setEbuildArchitectures own {eaRules = wanted} ebuild
        both = write before text >>= write after
     in (eaRules <$> (both >>= ebuildArchitectures)) === Right after
          .&&. both === write after text
          .&&. (both >>= write Set.empty) === Right text
  where
    rules = Set.fromList <$> resize 6 (listOf (FlagRule <$> elements ["nvenc", "gui", "a+b_c@d"] <*> arbitrary <*> elements ["arm", "arm64", "x64-macos"]))

------------------------------------------------------------------------
-- Listed architectures
------------------------------------------------------------------------

-- | What a policy with this list wants of an ebuild with these keywords and
-- cache fields.
listedFor :: World -> [Text] -> Text -> [Text] -> IO (Either Text ListedArchitectures)
listedFor world listed keywords fields = do
  entry <- entryOf fields
  let readRule _ _ = pure (Right EbuildRule {erArchitectures = architecturesOf (inWorld world) entry, erWithoutDownload = withoutDownload entry})
  listedArchitectures readRule (mkPackageKey "dev-lang" "deno-bin") listed "deno-bin-2.9.10.ebuild" ("KEYWORDS=\"" <> keywords <> "\"\n")

denoUris :: Text
denoUris = "SRC_URI=amd64? ( https://a/x.zip ) arm64? ( https://a/y.zip )"

testListDiffers :: IO ()
testListDiffers = do
  let wants label changes wanted keywords = do
        found <- assertRight label =<< listedFor [] ["amd64", "arm64"] keywords [denoUris]
        assertEq label (ListedArchitectures (EbuildArchitectures wanted Set.empty) changes) found
  wants "-* stays" "adds arm64" ["-*", "~amd64", "~arm64"] "-* ~amd64"
  wants "-* is not added" "adds arm64" ["~amd64", "~arm64"] "~amd64"
  wants "not in the list" "drops riscv" ["~amd64", "~arm64"] "~amd64 ~arm64 ~riscv"
  wants "as it should be" "" ["-*", "~amd64", "~arm64"] "-* ~arm64 ~amd64"

testListedDownload :: IO ()
testListedDownload = do
  err <- assertLeft "arm64" =<< listedFor [] ["amd64", "arm64"] "-* ~amd64" ["SRC_URI=amd64? ( https://a/x.zip )"]
  assertEq "message" "SRC_URI has no download for arm64" err

testListedShared :: IO ()
testListedShared = do
  let qlot = ["amd64", "ppc", "ppc64", "riscv", "sparc", "x64-macos", "x86"]
  found <- assertRight "qlot" =<< listedFor [] qlot "~amd64 ~ppc ~ppc64 ~riscv ~sparc ~x86 ~x64-macos" ["SRC_URI=https://a/qlot.tar.gz"]
  assertEq "every one" (map ("~" <>) qlot) (eaKeywords (laWanted found))
  assertEq "no change" "" (laChanges found)

testListedNothingLeft :: IO ()
testListedNothingLeft = do
  let world = [("a/b", "1", "0", "riscv")]
  err <- assertLeft "nothing left" =<< listedFor world ["amd64", "arm64"] "~amd64" [denoUris, "RDEPEND=a/b a/c"]
  assertEq "message" "no architecture has every dependency; missing: a/b, a/c" err

------------------------------------------------------------------------
-- Changes
------------------------------------------------------------------------

-- | The changes from these keywords and rules, when these packages are missing
-- on architectures.
changesFrom :: [Text] -> [FlagRule] -> [(Text, [Text])] -> [Text] -> [FlagRule] -> Text
changesFrom keywords old missing staying new =
  describeChanges
    Architectures {arStaying = Set.fromList staying, arMissing = Map.fromList (map (fmap Set.fromList) missing), arRules = Set.fromList new}
    (EbuildArchitectures keywords (Set.fromList old))

testOneReason :: IO ()
testOneReason =
  assertEq "gridcraft" "drops s390, sparc: no media-libs/vulkan-loader, sys-apps/xdg-desktop-portal" $
    changesFrom ["~amd64", "~sparc", "~s390"] [] [(arch, ["sys-apps/xdg-desktop-portal", "media-libs/vulkan-loader"]) | arch <- ["sparc", "s390"]] ["amd64"] []

testTwoReasons :: IO ()
testTwoReasons =
  assertEq "pdfcraft" "drops arm: no dev-lang/nasm; drops s390, sparc: no dev-lang/nasm, media-libs/vulkan-loader" $
    changesFrom
      ["~amd64", "~arm", "~s390", "~sparc"]
      []
      [("s390", ["dev-lang/nasm", "media-libs/vulkan-loader"]), ("sparc", ["dev-lang/nasm", "media-libs/vulkan-loader"]), ("arm", ["dev-lang/nasm"])]
      ["amd64"]
      []

testAddedArchitecture :: IO ()
testAddedArchitecture = assertEq "claude-agent-acp" "adds arm64" (changesFrom ["-*", "~amd64"] [] [] ["amd64", "arm64"] [])

testFlagRuleChanges :: IO ()
testFlagRuleChanges = do
  let arches = ["arm", "riscv"]
  assertEq "refused" "refuses nvenc on arm, riscv" (changesFrom ["~arm", "~riscv"] [] [] arches (noNvenc ["riscv", "arm"]))
  assertEq "required" "requires man on arm" (changesFrom ["~arm", "~riscv"] [] [] arches [FlagRule "man" True "arm"])
  assertEq "free again" "frees nvenc on riscv" (changesFrom ["~arm", "~riscv"] (noNvenc arches) [] arches (noNvenc ["arm"]))

testChangeOrder :: IO ()
testChangeOrder =
  assertEq "all" "drops s390: no a/b; drops mips; adds arm64; refuses x on arm64; requires y on amd64; frees z on amd64" $
    changesFrom
      ["~amd64", "~mips", "~s390"]
      [FlagRule "z" False "amd64"]
      [("s390", ["a/b"]), ("sparc", ["c/d"])]
      ["amd64", "arm64"]
      [FlagRule "y" True "amd64", FlagRule "x" False "arm64"]

testNoChange :: IO ()
testNoChange = assertEq "a stable keyword and -*" "" (changesFrom ["-*", "amd64"] [] [("sparc", ["a/b"])] ["amd64"] [])

------------------------------------------------------------------------
-- Files
------------------------------------------------------------------------

-- | Write an ebuild and its cache entry. The entry matches the ebuild when no
-- other checksum is given.
writeEbuildWithEntry :: FilePath -> Text -> Text -> Maybe Text -> [Text] -> IO FilePath
writeEbuildWithEntry root package version = writeWithEntry root package version "EAPI=8\n"

-- | 'writeEbuildWithEntry' with the text of the ebuild.
writeWithEntry :: FilePath -> Text -> Text -> Text -> Maybe Text -> [Text] -> IO FilePath
writeWithEntry root package version body mMd5 fields = do
  let (category, pn) = T.drop 1 <$> T.breakOn "/" package
      path = root </> T.unpack package </> T.unpack (pn <> "-" <> version <> ".ebuild")
      entry = cacheFilePath root category pn version
  createDirectoryIfMissing True (takeDirectory path)
  createDirectoryIfMissing True (takeDirectory entry)
  TIO.writeFile path body
  md5 <- maybe (withNewTreeLock (`ebuildFileMd5` path)) pure mMd5
  TIO.writeFile entry (T.unlines (fields <> ["_md5_=" <> md5]))
  pure path

testEntryMissing :: IO ()
testEntryMissing = withSystemTempDirectory "om-arch" $ \root -> do
  let path = root </> "dev-util" </> "biodiff" </> "biodiff-1.2.0.ebuild"
      key = mkPackageKey "dev-util" "biodiff"
  createDirectoryIfMissing True (takeDirectory path)
  TIO.writeFile path "EAPI=8\n"
  err <- assertLeft "missing" =<< withNewTreeLock (\tree -> readCacheEntry tree root key "1.2.0" path)
  assertTrue (T.unpack err) ("gencache dev-util/biodiff" `T.isSuffixOf` err)
  gone <- withNewTreeLock (\tree -> readCacheEntry tree root key "1.2.0" (path <> ".gone"))
  _ <- assertLeft "no ebuild" gone
  pure ()

testEntryStale :: IO ()
testEntryStale = withSystemTempDirectory "om-arch" $ \root -> do
  let key = mkPackageKey "dev-util" "biodiff"
      fields = ["DESCRIPTION=Vergleicht Bin\228rdateien", "IUSE=+man", "BDEPEND=virtual/pkgconfig", "SRC_URI=https://a/b.tar.gz"]
  path <- writeEbuildWithEntry root (packageKeyText key) "1.2.0" Nothing fields
  let entryNow = withNewTreeLock (\tree -> readCacheEntry tree root key "1.2.0" path)
  entry <- assertRight "matching" =<< entryNow
  assertEq "with what the eclass adds" (Set.singleton "virtual/pkgconfig") (neededPackages entry)
  assertEq "flags" (Map.singleton "man" True) (ceFlags entry)
  TIO.writeFile path "EAPI=8\n# edited\n"
  err <- assertLeft "stale" =<< entryNow
  assertTrue (T.unpack err) ("gencache --force dev-util/biodiff" `T.isSuffixOf` err)

testLive :: IO ()
testLive = withSystemTempDirectory "om-arch" $ \root -> do
  _ <- writeEbuildWithEntry root "dev-util/codex" "9999" Nothing ["KEYWORDS=~amd64 ~arm64", "SLOT=0"]
  _ <- writeEbuildWithEntry root "dev-util/codex" "1.9999" Nothing ["KEYWORDS=~arm64", "PROPERTIES=interactive live", "SLOT=0"]
  _ <- writeEbuildWithEntry root "dev-util/codex" "0.180.0" Nothing ["KEYWORDS=-* ~amd64 arm", "SLOT=0"]
  versions <- newPackageVersions root Nothing
  found <- assertRight "read" =<< versionsOf versions "dev-util/codex"
  assertEq "one version" [("0.180.0", Set.fromList ["amd64", "arm"])] [(pkText v, pkArches v) | v <- found]

testReadOnce :: IO ()
testReadOnce = withSystemTempDirectory "om-arch" $ \tmp -> do
  let gentoo = tmp </> "gentoo"
      overlay = tmp </> "overlay"
      write root version arches md5 = writeEbuildWithEntry root "dev-lang/bun-bin" version md5 ["KEYWORDS=" <> arches, "SLOT=0"]
  -- Entries of the managed tree are not compared with their ebuilds.
  _ <- write gentoo "1.0" "amd64" (Just "0")
  _ <- write overlay "1.5.0" "~arm64" Nothing
  versions <- newPackageVersions gentoo (Just overlay)
  let texts = fmap (map pkText) <$> versionsOf versions "dev-lang/bun-bin"
  assertEq "both" (Right ["1.0", "1.5.0"]) =<< texts
  _ <- write overlay "1.6.0" "~arm64" Nothing
  assertEq "the same later in the run" (Right ["1.0", "1.5.0"]) =<< texts
  absent <- versionsOf versions "dev-lang/bun"
  assertEq "nobody has it" (Right []) absent

-- | Its packages would look absent otherwise, and @outdated@ would propose
-- flags for that.
testProviderUnreadable :: IO ()
testProviderUnreadable = withSystemTempDirectory "om-arch" $ \root -> do
  let dir = root </> "sec-keys" </> "openpgp-keys-anthropic-claude-code"
  createDirectoryIfMissing True (root </> "sec-keys")
  createDirectoryLink "gone" dir
  versions <- newPackageVersions (root </> "gentoo") (Just root)
  err <- assertLeft "broken link" =<< versionsOf versions "sec-keys/openpgp-keys-anthropic-claude-code"
  assertEq (T.unpack err) 1 (T.count (T.pack dir) err)

testProviderStale :: IO ()
testProviderStale = withSystemTempDirectory "om-arch" $ \root -> do
  _ <- writeEbuildWithEntry root "dev-util/codex" "0.180.0" (Just "0") ["KEYWORDS=~amd64", "SLOT=0"]
  versions <- newPackageVersions (root </> "gentoo") (Just root)
  err <- assertLeft "stale" =<< versionsOf versions "dev-util/codex"
  assertTrue (T.unpack err) ("gencache --force dev-util/codex" `T.isSuffixOf` err)
