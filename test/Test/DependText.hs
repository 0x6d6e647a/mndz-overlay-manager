{-# LANGUAGE OverloadedStrings #-}

-- | Dependencies in ebuild text: finding them and changing one package's.
module Test.DependText (tests) where

import Control.Exception (evaluate)
import Control.Monad (forM_)
import Data.Either (isRight)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (diffUTCTime, getCurrentTime)
import Overlay.Version (parseEbuildVersion)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Support (fromJson, referenceRows)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Test.Tasty.QuickCheck
  ( Arbitrary (..),
    Gen,
    Property,
    checkCoverage,
    chooseInt,
    conjoin,
    counterexample,
    cover,
    elements,
    forAll,
    forAllShrink,
    frequency,
    listOf,
    listOf1,
    oneof,
    property,
    resize,
    shrinkList,
    sublistOf,
    testProperty,
    vectorOf,
    (===),
  )
import Update.Apply.TestSupport
  ( DepNeed (..),
    OverlayAtom (..),
    asSlotZero,
    parseConsumerNeeds,
    pvsSatisfyNeed,
  )
import Update.EbuildEdit
  ( AssignOp (..),
    Assignment (..),
    assignedValue,
    assignmentsTo,
    bunBdependAtomFor,
    dependTokens,
    dependencyAligned,
    ebuildHasDevLangGoBdepend,
    ebuildNeedsContentFixAtom,
    ensureBunBdependFor,
    ensureGoBdepend,
    ensureNodejsBdepend,
    ensurePythonSlot,
    ensureSbclAtom,
    goBdependAtom,
    goBdependMatches,
    nodejsBdependAtom,
    nodejsBdependMatches,
    renderDependTokens,
    sbclBdependAtom,
    sbclBdependMatches,
  )
import Update.Gastown.Gates (alignDolt)
import Update.Types (PackageKey, mkPackageKey)

tests :: TestTree
tests =
  testGroup
    "DependText"
    [ testGroup
        "aligning a runtime"
        [ testCase "a package whose name starts the same stays" testNamePrefix,
          testCase "a comment and a message stay" testMessage,
          testCase "further USE flags stay, and the next run finds nothing" testExtraFlag,
          testCase "a blocker is refused" testBlocker,
          testGroup
            "an upper bound is refused"
            [ testCase "exceeded" (testUpperBound (ensureGoBdepend "1.28.0") bounded "2: cannot align <dev-lang/go-1.27 in BDEPEND"),
              testCase "satisfied" (testUpperBound (ensureGoBdepend "1.26.0") bounded "2: cannot align <dev-lang/go-1.27 in BDEPEND"),
              testCase "or equal" (testUpperBound (ensureGoBdepend "1.28.0") "BDEPEND=\"<=dev-lang/go-1.27:=\"\n" "1: cannot align <=dev-lang/go-1.27:= in BDEPEND"),
              testCase "on Python" (testUpperBound (ensurePythonSlot "3.14") "PYTHON_COMPAT=( python3_13 )\nRDEPEND=\"dev-lang/python:3.13 <dev-lang/python-3.15\"\n" "2: cannot align <dev-lang/python-3.15 in RDEPEND")
            ],
          testCase "a version pattern is refused" testPattern,
          testCase "a variable that the dependencies refer to is aligned" testReferred,
          testCase "text elsewhere is no dependency" testElsewhere,
          testCase "a missing dependency takes effect" testAdded,
          testCase "a dependency is not added below one in a condition" testAddedCondition,
          testCase "a Python slot keeps the rest of its atom" testPythonSlot
        ],
      testGroup
        "overlay packages"
        [ testCase "variables of the same ebuild are expanded" testSharedVariable,
          testCase "variables of an eclass are ignored" testEclassVariable,
          testCase "both branches of a condition count" testBranches,
          testCase "a variable that cannot be read is an error" testUnreadableVariable,
          testCase "a long value is read quickly" testLongValue,
          testCase "Portage finds the same packages" testPortagePackages,
          testCase "Portage accepts the same versions" testPortageVersions
        ],
      testGroup
        "Properties"
        [ testProperty "printing tokens gives the same text" propTokens,
          testGroup "only atoms of the package change" [testProperty (rtName rt) (propOnlyAtoms rt) | rt <- dolt : runtimes],
          testGroup "a blocker, an upper bound or a pattern is refused with line and atom" [testProperty (rtName rt) (propRefused rt) | rt <- dolt : runtimes],
          testGroup "the final value has the new atom and all old ones" [testProperty (rtName rt) (propAddedAtom rt) | rt <- runtimes],
          testProperty "an ebuild without a Dolt atom is refused" propNoDolt,
          testProperty "every overlay package is found or the text is refused" propPackages
        ]
    ]
  where
    bounded = "EAPI=8\nBDEPEND=\">=dev-lang/go-1.24:= <dev-lang/go-1.27\"\n"

------------------------------------------------------------------------
-- Aligning a runtime
------------------------------------------------------------------------

testNamePrefix :: IO ()
testNamePrefix =
  assertEq
    "bootstrap"
    (Right "BDEPEND=\"dev-lang/go-bootstrap >=dev-lang/go-1.26.5:=\"\n")
    (ensureGoBdepend "1.26.5" "BDEPEND=\"dev-lang/go-bootstrap >=dev-lang/go-1.25:=\"\n")

testMessage :: IO ()
testMessage = do
  let text floor' =
        T.unlines
          [ "# Needs dev-lisp/sbcl-2.0 or later.",
            "BDEPEND=\"",
            "\t>=dev-lisp/sbcl-" <> floor' <> ":=[source]",
            "\"",
            "src_configure() {",
            "\tdie \"need >=dev-lisp/sbcl-2.6.6:=[source], have dev-lisp/sbcl-${floor}[source]\"",
            "}"
          ]
  assertEq "raised" (Right (text "2.6.10")) (ensureSbclAtom "2.6.10" (text "2.6.6"))

testExtraFlag :: IO ()
testExtraFlag = do
  let before = "RDEPEND=\">=net-libs/nodejs-20[npm,ssl]\"\n"
      after = "RDEPEND=\">=net-libs/nodejs-22.1.0[npm,ssl]\"\n"
  assertEq "flag kept" (Right after) (ensureNodejsBdepend "22.1.0" before)
  assertEq "aligned before" (Right False) (nodejsBdependMatches "22.1.0" before)
  assertEq "aligned after" (Right True) (nodejsBdependMatches "22.1.0" after)
  assertEq "missing flag added in front" (Right after) (ensureNodejsBdepend "22.1.0" "RDEPEND=\"net-libs/nodejs[ssl]\"\n")

testBlocker :: IO ()
testBlocker = do
  err <- assertLeft "blocker" (ensureGoBdepend "1.26.5" "EAPI=8\nBDEPEND=\">=dev-lang/go-1.25:= !<dev-lang/go-1.2\"\n")
  assertEq "names line and atom" "2: cannot align !<dev-lang/go-1.2 in BDEPEND: it blocks the package" err

-- | Whether a bound still fits is for a person to decide, so it is refused
-- even when the new version satisfies it.
testUpperBound :: (Text -> Either Text Text) -> Text -> Text -> IO ()
testUpperBound align text err = assertEq "names line and atom" (Left (err <> ": it is an upper bound")) (align text)

testPattern :: IO ()
testPattern = do
  err <- assertLeft "pattern" (ensureGoBdepend "1.26.5" "BDEPEND=\"=dev-lang/go-1.25*\"\n")
  assertEq "names line and atom" "1: cannot align =dev-lang/go-1.25* in BDEPEND: it is a version pattern" err

testReferred :: IO ()
testReferred = do
  assertEq
    "aligned where it is"
    (Right "COMMON='>=dev-lang/go-1.26.5:= app-arch/zstd'\nGO=dev-lang/go\nBDEPEND=\"${COMMON}\"\n")
    (ensureGoBdepend "1.26.5" "COMMON='dev-lang/go app-arch/zstd'\nGO=dev-lang/go\nBDEPEND=\"${COMMON}\"\n")
  assertEq
    "a part of a word is no atom"
    (Right "GO=\"dev-lang/go\"\nBDEPEND=\">=${GO}-1.25\"\nBDEPEND+=\" >=dev-lang/go-1.26.5:=\"\n")
    (ensureGoBdepend "1.26.5" "GO=\"dev-lang/go\"\nBDEPEND=\">=${GO}-1.25\"\n")

testElsewhere :: IO ()
testElsewhere = do
  let message = "inherit go-module\nsrc_compile() {\n\tdie \"needs >=dev-lang/go-1.26.5:=\"\n}\n"
  assertEq "presence" (Right False) (ebuildHasDevLangGoBdepend message)
  assertEq "match" (Right False) (goBdependMatches "1.26.5" message)
  assertEq
    "added"
    (Right "inherit go-module\n\nBDEPEND=\">=dev-lang/go-1.26.5:=\"\n\nsrc_compile() {\n\tdie \"needs >=dev-lang/go-1.26.5:=\"\n}\n")
    (ensureGoBdepend "1.26.5" message)

-- | The table has bash's value of each text that the program writes here.
testAdded :: IO ()
testAdded = do
  rows <- referenceRows "assignments.tsv"
  let bashValue text = lookup text [(fromJson t, fromJson value :: Text) | [t, "BDEPEND", value] <- rows]
  forM_
    [ ("BDEPEND=\"app-arch/zstd\"\n", ["app-arch/zstd"]),
      ("inherit go-module\nBDEPEND='\n\tapp-arch/zstd\n\tdev-vcs/git\n' # tools\nRDEPEND=\"x/y\"\n", ["app-arch/zstd", "dev-vcs/git"]),
      ("BDEPEND=app-arch/zstd\nBDEPEND+=\" dev-vcs/git\"\nIUSE=\"a\"\n", ["app-arch/zstd", "dev-vcs/git"]),
      ("BDEPEND=\"app-arch/zstd\"\nif true; then\n\tBDEPEND+=\" dev-vcs/git\"\nfi\n", ["app-arch/zstd", "dev-vcs/git"]),
      ("BDEPEND=\"${RDEPEND}\"\n", ["${RDEPEND}"]),
      ("inherit go-module \\\n\txdg\n\nSLOT=\"0\"\n", [])
    ]
    $ \(text, old) -> do
      new <- assertRight (T.unpack text) (ensureGoBdepend "1.26.5" text)
      case bashValue new of
        Nothing -> assertEq "assignments.tsv has this text" "" (show new)
        Just value -> assertEq (T.unpack new) (old <> [">=dev-lang/go-1.26.5:="]) (sortLast (T.words value))
  where
    -- The new atom can be before an append in a condition.
    sortLast ws = filter (/= atom) ws <> filter (== atom) ws
    atom = ">=dev-lang/go-1.26.5:="

testAddedCondition :: IO ()
testAddedCondition =
  forM_
    [ ("only there", "if true; then\n\tBDEPEND=\"app-arch/zstd\"\nfi\n", "2"),
      ("set again there", "BDEPEND=\"a/b\"\nif true; then\n\tBDEPEND=\"app-arch/zstd\"\nfi\n", "3")
    ]
    $ \(label, text, line) ->
      assertEq
        label
        (Left (line <> ": cannot add >=dev-lang/go-1.26.5:= to BDEPEND: it is set in a condition"))
        (ensureGoBdepend "1.26.5" text)

testPythonSlot :: IO ()
testPythonSlot = do
  assertEq
    "flags and operator kept, message kept"
    (Right "RDEPEND=\"dev-lang/python:3.14=[ssl] dev-lang/python-exec\"\nPYTHON_COMPAT=( python3_14 )\n# dev-lang/python:3.13\n")
    (ensurePythonSlot "3.14" "RDEPEND=\"dev-lang/python:3.13=[ssl] dev-lang/python-exec\"\nPYTHON_COMPAT=( python3_13 )\n# dev-lang/python:3.13\n")
  err <- assertLeft "blocker" (ensurePythonSlot "3.14" "PYTHON_COMPAT=( python3_13 )\nRDEPEND=\"!dev-lang/python:3.12 dev-lang/python:3.13\"\n")
  assertTrue (T.unpack err) ("!dev-lang/python:3.12" `T.isInfixOf` err)

------------------------------------------------------------------------
-- Overlay packages
------------------------------------------------------------------------

usage, hk, consumer :: PackageKey
usage = mkPackageKey "dev-util" "usage"
hk = mkPackageKey "dev-util" "hk"
consumer = mkPackageKey "dev-util" "consumer"

packagesIn :: Set.Set PackageKey -> Text -> Either Text (Set.Set PackageKey)
packagesIn keys text = Set.fromList . concatMap atomKeys <$> parseConsumerNeeds keys consumer text
  where
    atomKeys = \case
      NeedAtom atom -> [oaKey atom]
      NeedOr atoms -> map oaKey atoms

testSharedVariable :: IO ()
testSharedVariable = do
  let found = packagesIn (Set.fromList [usage, hk])
  assertEq "braces" (Right (Set.singleton usage)) (found "COMMON_DEPEND=\"dev-util/usage\"\nRDEPEND=\"${COMMON_DEPEND}\"\n")
  assertEq "no braces" (Right (Set.singleton usage)) (found "COMMON_DEPEND=\"dev-util/usage\"\nRDEPEND=\"$COMMON_DEPEND x/y\"\n")
  assertEq "over two variables" (Right (Set.singleton usage)) (found "A=dev-util/usage\nB=\"${A}\"\nRDEPEND=\"${B}\"\n")
  assertEq "value at that point" (Right (Set.singleton usage)) (found "A=dev-util/usage\nRDEPEND=\"${A}\"\nA=dev-util/hk\n")
  assertEq "set below" (Right Set.empty) (found "RDEPEND=\"${A}\"\nA=dev-util/usage\n")
  assertEq "a part of the name" (Right (Set.singleton usage)) (found "A=usage\nRDEPEND=\"dev-util/${A}\"\n")

testEclassVariable :: IO ()
testEclassVariable =
  assertEq
    "the rest is read"
    (Right (Set.singleton usage))
    (packagesIn (Set.singleton usage) "RDEPEND=\"${PYTHON_DEPS} dev-util/usage\"\n")

testBranches :: IO ()
testBranches =
  assertEq
    "both"
    (Right (Set.fromList [usage, hk]))
    (packagesIn (Set.fromList [usage, hk]) "if true; then\n\tRDEPEND=\"dev-util/usage\"\nelse\n\tRDEPEND=\"dev-util/hk\"\nfi\n")

testUnreadableVariable :: IO ()
testUnreadableVariable = do
  err <- assertLeft "array" (packagesIn (Set.singleton usage) "COMMON=( dev-util/usage )\nRDEPEND=\"${COMMON}\"\n")
  assertTrue (T.unpack err) ("1: cannot read COMMON: the value is an array" `T.isSuffixOf` err)
  assertEq "not referred to" (Right (Set.singleton usage)) (packagesIn (Set.singleton usage) "COMMON=( x )\nRDEPEND=\"dev-util/usage\"\n")

testLongValue :: IO ()
testLongValue = do
  let text = "RDEPEND=\"\n" <> T.replicate 2000 "\tdev-util/usage\n" <> "\"\n"
  assertTrue "32,000 characters" (T.length text > 32000)
  start <- getCurrentTime
  _ <- evaluate (isRight (packagesIn (Set.singleton usage) text))
  end <- getCurrentTime
  let seconds = realToFrac (diffUTCTime end start) :: Double
  assertTrue ("took " <> show seconds <> " s") (seconds < 1)

testPortagePackages :: IO ()
testPortagePackages = do
  rows <- referenceRows "atoms.tsv"
  let packages = [(fromJson text, fromJson answer) | ["packages", text, answer] <- rows] :: [(Text, [Text])]
  assertTrue "has rows" (length packages > 20)
  forM_ packages $ \(text, answer) -> do
    let keys = Set.fromList [mkPackageKey (T.takeWhile (/= '/') p) (T.drop 1 (T.dropWhile (/= '/') p)) | p <- answer]
        found = packagesIn keys ("RDEPEND=\"" <> text <> "\"\n")
    if any (`T.isInfixOf` text) refused
      then assertTrue (T.unpack text <> ": refused") (either (const True) (const False) found)
      else assertEq (T.unpack text) (Right keys) found
  where
    -- No overlay package uses these on another one, so they fail closed.
    refused = ["!a/b", "!!<a/b", "=a/b-1.2*", "::gentoo"]

testPortageVersions :: IO ()
testPortageVersions = do
  rows <- referenceRows "atoms.tsv"
  let matches = [(version, fromJson atom, fromJson answer) | [question, atom, answer] <- rows, Just version <- [T.stripPrefix "matches " question]] :: [(Text, Text, Bool)]
  assertTrue "has rows" (length matches > 50)
  forM_ matches $ \(version, atom, answer) -> do
    needs <- assertRight (T.unpack atom) (parseConsumerNeeds (Set.singleton provider) consumer ("RDEPEND=\"" <> atom <> "\"\n"))
    let accepts v = all (pvsSatisfyNeed (const (asSlotZero [parseEbuildVersion v]))) needs
        label = T.unpack (atom <> " with " <> version)
    -- Overlay versions compare by their numbers: 1.2.0 is 1.2, and a
    -- revision does not count.
    assertEq label (if version `elem` ["1.2.0", "1.2-r1"] then accepts "1.2" else answer) (accepts version)
  where
    provider = mkPackageKey "a" "b"

------------------------------------------------------------------------
-- Properties
------------------------------------------------------------------------

propTokens :: Property
propTokens = forAllShrink (T.concat <$> resize 30 (listOf piece)) (map T.pack . shrinkList (const []) . T.unpack) $ \text ->
  renderDependTokens (dependTokens text) === text
  where
    piece = oneof [elements ["a/b", ">=a/b-1.2:=[x,-y]", "x?", "!x?", "||", "|", "(", ")", "[", "]", "${A}", "${A", "$A", "$(", "$", "#", "\\\n", "\"", "'", "?", ",", "ä/ö"], elements [" ", "\n\t"]]

-- | A runtime package and what aligns the dependency on it.
data Runtime = Runtime
  { rtName :: String,
    rtPackage :: Text,
    rtAlign :: Text -> Text -> Either Text Text,
    rtMatches :: Text -> Text -> Either Text Bool,
    rtAtom :: Text -> Text,
    rtFlags :: [Text]
  }

-- | A missing Dolt atom is an error. The others are added.
dolt :: Runtime
dolt = Runtime "dolt" "dev-db/dolt" alignDolt (dependencyAligned . atom) atom []
  where
    atom = (">=dev-db/dolt-" <>)

runtimes :: [Runtime]
runtimes =
  [ Runtime "go" "dev-lang/go" ensureGoBdepend goBdependMatches goBdependAtom [],
    Runtime "nodejs" "net-libs/nodejs" ensureNodejsBdepend nodejsBdependMatches nodejsBdependAtom ["npm"],
    Runtime "sbcl" "dev-lisp/sbcl" ensureSbclAtom sbclBdependMatches sbclBdependAtom ["source"],
    bun "bun floor" (mkPackageKey "dev-util" "ralph-tui"),
    bun "bun pin" (mkPackageKey "dev-util" "opencode")
  ]
  where
    bun name key =
      Runtime name "dev-lang/bun-bin" (ensureBunBdependFor key) (bodyMatches . bunBdependAtomFor key) (bunBdependAtomFor key) []
    -- Only the dependency is checked: the other parts are always wrong here.
    bodyMatches atom text = do
      withAtom <- ebuildNeedsContentFixAtom "x" [] (adequate <> text) (Just atom)
      pure (not withAtom)
    adequate = "SRC_URI=\"https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/x-${PV}/x-${PV}-deps.tar.xz\"\nKEYWORDS=\"\"\n"

-- | A piece of an ebuild, and what it is after aligning to a version.
data Piece = Piece Text Text
  deriving (Show)

unchanged :: Text -> Piece
unchanged t = Piece t t

-- | An atom of the runtime package in any form that can be aligned.
genAtom :: Runtime -> Text -> Gen Piece
genAtom rt ver = do
  versioned <- elements ["", ">=", "~", "="]
  old <- elements ["1", "1.25", "1.26.5_p1-r2", "${MIN}"]
  slot <- elements ["", ":=", ":0", ":0/1.2="]
  extra <- sublistOf ["ssl", "-doc", "icu?", "system-icu(+)"]
  own <- sublistOf (rtFlags rt)
  let flags fs = if null fs then "" else "[" <> T.intercalate "," fs <> "]"
      (base, wantedFlags) = T.breakOn "[" (rtAtom rt ver)
      newFlags = [f | f <- T.splitOn "," (T.dropAround (`elem` ("[]" :: String)) wantedFlags), not (T.null f)]
  pure (Piece (versioned <> rtPackage rt <> (if T.null versioned then "" else "-" <> old) <> slot <> flags (own <> extra)) (base <> flags (newFlags <> extra)))

-- | Words of a dependency value that are not the runtime package.
genOther :: Runtime -> Gen Text
genOther rt =
  elements
    [ "app-arch/zstd",
      ">=dev-util/usage-1.2:0=[x]",
      "!app-misc/old",
      rtPackage rt <> "-bootstrap",
      ">=" <> rtPackage rt <> "-tools-1.2",
      "x" <> rtPackage rt <> "-1",
      "${PYTHON_DEPS}",
      "( a/b c/d )"
    ]

newtype Value = Value [Piece]
  deriving (Show)

genValue :: Runtime -> Text -> Gen Value
genValue rt ver = do
  pieces <- resize 4 (listOf1 (frequency [(2, genAtom rt ver), (3, unchanged <$> genOther rt), (1, grouped)]))
  separator <- elements [" ", "\n\t"]
  pure (Value (concatMap (\p -> [unchanged separator, p]) pieces))
  where
    grouped = do
      Piece old new <- genAtom rt ver
      open <- elements ["x? ( ", "|| ( a/b ", "( "]
      pure (Piece (open <> old <> " )") (open <> new <> " )"))

-- | An atom that a person has to change, and why.
genRefused :: Runtime -> Gen (Text, Text)
genRefused rt = do
  (operator, version, reason) <-
    oneof
      [ (,,"it blocks the package") <$> elements ["!", "!!", "!<", "!!>=", "!="] <*> old,
        (,,"it is an upper bound") <$> elements ["<", "<="] <*> old,
        (,,"it is a version pattern") "=" . (<> "*") <$> old
      ]
  rest <- elements ["", ":=", ":0", "[ssl,-doc]"]
  let versioned = if T.all (== '!') operator then "" else "-" <> version
  pure (operator <> rtPackage rt <> versioned <> rest, reason)
  where
    old = elements ["1", "1.27", "99"]

-- | Ebuild text with some atoms of the runtime, before and after aligning.
genEbuild :: Runtime -> Text -> Gen [Piece]
genEbuild rt ver = genEbuildWith rt (genValue rt ver)

-- | Ebuild text with dependency variables of the given values.
genEbuildWith :: Runtime -> Gen Value -> Gen [Piece]
genEbuildWith rt value = do
  blocks <- vectorOf 2 (oneof [unchanged <$> noise, assignment])
  required <- assignment
  position <- chooseInt (0, 2)
  let (before, after) = splitAt position blocks
  pure (before <> [required] <> after)
  where
    noise =
      elements
        [ "# " <> rtPackage rt <> "-1.2 is old\n",
          "src_test() {\n\tdie \"need >=" <> rtPackage rt <> "-1.2:=[source]\"\n}\n",
          "DESCRIPTION=\"Uses " <> rtPackage rt <> "\"\n",
          "if use x; then\n\tIUSE+=\" " <> rtPackage rt <> "\"\nfi\n",
          "\n"
        ]
    assignment = do
      name <- elements ["BDEPEND", "RDEPEND", "DEPEND", "BDEPEND+", "PDEPEND"]
      quote <- elements ["\"", "'"]
      Value pieces <- value
      let text side = name <> "=" <> quote <> T.concat (map side pieces) <> quote <> " # " <> rtPackage rt <> "\n"
      pure (Piece (text oldText) (text newText))

oldText, newText :: Piece -> Text
oldText (Piece old _) = old
newText (Piece _ new) = new

propOnlyAtoms :: Runtime -> Property
propOnlyAtoms rt = checkCoverage $ forAllShrink (genEbuild rt ver) (shrinkList (const [])) $ \pieces ->
  let old = T.concat (map oldText pieces)
      new = T.concat (map newText pieces)
      result = rtAlign rt ver old
      hasAtom = old /= new
   in cover 60 hasAtom "an atom to align" . counterexample (T.unpack old) $
        if hasAtom
          then conjoin [result === Right new, (result >>= rtAlign rt ver) === Right new, (result >>= rtMatches rt ver) === Right True]
          else property True
  where
    ver = "1.88.77"

propRefused :: Runtime -> Property
propRefused rt =
  forAll (genEbuild rt ver) $ \pieces ->
    forAll (chooseInt (0, length pieces)) $ \position ->
      forAll (elements ["BDEPEND", "RDEPEND", "DEPEND", "PDEPEND"]) $ \name ->
        forAll ((,) <$> resize 3 (listOf (genOther rt)) <*> resize 3 (listOf (genOther rt))) $ \(front, back) ->
          forAll (genRefused rt) $ \(atom, reason) ->
            let (before, after) = splitAt position (map oldText pieces)
                assignment = name <> "+=\" " <> T.unwords (front <> [atom] <> back) <> "\"\n"
                text = T.concat (before <> [assignment] <> after)
                line = 1 + T.count "\n" (T.concat before)
             in counterexample (T.unpack text) $
                  rtAlign rt ver text === Left (T.pack (show line) <> ": cannot align " <> atom <> " in " <> name <> ": " <> reason)
  where
    ver = "1.88.77"

propNoDolt :: Property
propNoDolt =
  forAll (genEbuildWith dolt (Value . concatMap (\w -> [unchanged " ", unchanged w]) <$> resize 4 (listOf (genOther dolt)))) $ \pieces ->
    let text = T.concat (map oldText pieces)
     in counterexample (T.unpack text) (alignDolt "2.0.7" text === Left "ebuild has no dev-db/dolt dependency atom")

propAddedAtom :: Runtime -> Property
propAddedAtom rt =
  forAll (resize 6 (listOf (genOther rt))) $ \others ->
    forAll (elements ["", " # tools"]) $ \comment ->
      forAll (chooseInt (0, length others)) $ \split ->
        let (first', second) = splitAt split others
            assignments =
              ["BDEPEND=\"" <> T.unwords first' <> "\"" <> comment | not (null others)]
                <> ["BDEPEND+=\" " <> T.unwords second <> "\"" | not (null second)]
            text = T.unlines (["EAPI=8", "inherit x"] <> assignments <> ["IUSE=\"a\""])
            result = rtAlign rt ver text
            final = fmap (foldl (\old a -> (if asOp a == AssignSet then "" else old) <> assignedValue a) "") . assignmentsTo "BDEPEND"
         in counterexample (T.unpack text) $
              conjoin
                [ (T.words <$> (result >>= final)) === Right (T.words (T.unwords others) <> [rtAtom rt ver]),
                  (result >>= rtAlign rt ver) === result
                ]
  where
    ver = "1.88.77"

-- | A dependency expression.
data Expr
  = Atom Text
  | Group Text [Expr]
  | -- | Through a variable of the ebuild.
    Variable [Expr]
  deriving (Show)

instance Arbitrary Expr where
  arbitrary = expr (2 :: Int)
    where
      expr depth =
        frequency
          ( [ (8, Atom <$> elements ["dev-util/usage", ">=dev-util/usage-1.2:=", "~dev-util/hk-3[x?]", "dev-util/hk:0", "sys-apps/other", "x/hk-tools", "${PYTHON_DEPS}"]),
              -- These are refused.
              (1, Atom <$> elements ["=dev-util/hk-1*", "!dev-util/usage", "~dev-util/usage-${PV}", "dev-util/hk::gentoo"])
            ]
              <> [(4, Group <$> elements ["", "x? ", "!x? ", "|| "] <*> resize 3 (listOf (expr (depth - 1)))) | depth > 0]
              <> [(2, Variable <$> resize 3 (listOf (expr (depth - 1)))) | depth > 0]
          )
  shrink = \case
    Atom _ -> []
    Group open es -> es <> [Group open es' | es' <- shrink es]
    Variable es -> es <> [Variable es' | es' <- shrink es]

-- | The assignments that an expression needs, and its text.
renderExpr :: Text -> Expr -> ([Text], Text)
renderExpr name = \case
  Atom w -> ([], w)
  Group open es -> let (lines', text) = renderAll name es in (lines', open <> "( " <> text <> " )")
  Variable es -> let (lines', text) = renderAll name es in (lines' <> [name <> "=\"" <> text <> "\""], "${" <> name <> "}")

renderAll :: Text -> [Expr] -> ([Text], Text)
renderAll name es = (concatMap fst parts, T.unwords (map snd parts))
  where
    parts = [renderExpr (name <> "_" <> T.pack (show i)) e | (i, e) <- zip [0 :: Int ..] es]

propPackages :: Property
propPackages = checkCoverage $ forAllShrink (resize 4 (listOf1 arbitrary)) shrink $ \es ->
  let (lines', value) = renderAll "V" es
      text = T.unlines (lines' <> ["RDEPEND=\"" <> value <> "\""])
      named = Set.fromList [key | (part, key) <- [("dev-util/usage", usage), ("dev-util/hk", hk)], part `T.isInfixOf` text]
      found = packagesIn (Set.fromList [usage, hk]) text
   in cover 25 (isRight found && not (Set.null named)) "found" . counterexample (T.unpack text) $
        either (const (property True)) (=== named) found
