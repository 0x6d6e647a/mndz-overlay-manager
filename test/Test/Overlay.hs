{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedStrings #-}

module Test.Overlay (tests) where

import Data.Foldable (for_)
import Data.List (dropWhileEnd, isPrefixOf, sort)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Overlay.Discovery
  ( DiscoveryError (..),
    UnreadablePackage (..),
    collectOverlay,
    discoveryErrorMessage,
    parseEbuildFileName,
  )
import Overlay.Types (Ebuild (..), ebuildAtom)
import Overlay.Validation (OverlayError (..), validateOverlay)
import Overlay.Version
  ( EbuildVersion (..),
    comparePV,
    parseEbuildVersion,
    prettyVersion,
    renderPV,
    renderPVNoRev,
    samePV,
  )
import System.Directory (createDirectoryIfMissing, createDirectoryLink, createFileLink, makeAbsolute, removeDirectoryRecursive, removeFile)
import System.Exit (exitFailure)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Types (FileMode)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Support (collectEbuilds, referenceRows, withMode)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Test.Tasty.QuickCheck
  ( Arbitrary (..),
    Gen,
    Property,
    checkCoverage,
    choose,
    cover,
    elements,
    forAll,
    frequency,
    listOf1,
    oneof,
    property,
    resize,
    testProperty,
    vectorOf,
    (.&&.),
    (===),
  )
import Update.OverlayTree (listPackageDirectory, withNewTreeLock)

tests :: TestTree
tests =
  testGroup
    "Overlay"
    [ testCase "Ebuild Atom" testEbuildAtom,
      testCase "Parse Ebuild File Name" testParseEbuildFileName,
      testCase "Discovery Happy Path" testDiscoveryHappyPath,
      testCase "Discovery Skips Non Categories" testDiscoverySkipsNonCategories,
      testCase "Discovery Bad Name" testDiscoveryBadName,
      testCase "Discovery Package Mismatch" testDiscoveryPackageMismatch,
      testCase "Empty Inventory Is Empty List" testEmptyInventoryIsEmptyList,
      testGroup
        "directories that cannot be read"
        [ testCase "a package directory without permissions" (testUnreadableDirectory 0 "permission denied"),
          testCase "a package directory that can be listed but not entered" (testUnreadableDirectory 0o644 "cannot enter the directory"),
          testCase "a link in place of a package directory" testPackageLinks,
          testCase "the only package of a category" testOnlyPackageUnreadable,
          testCase "a category" testUnreadableCategory,
          testCase "the overlay itself" testUnreadableRoot,
          testCase "files and names with a dot are ignored" testDotNames,
          testCase "an entry that is gone when it is examined is absent" testRemovedEntry
        ],
      testCase "Validate Populated" testValidatePopulated,
      testCase "Validate Not A Directory" testValidateNotADirectory,
      testCase "Validate Missing Directory" testValidateMissingDirectory,
      testCase "Validate Missing File" testValidateMissingFile,
      testCase "Validate Repo Name Mismatch" testValidateRepoNameMismatch,
      testCase "Version Parse" testVersionParse,
      testCase "Version Render" testVersionRender,
      testCase "Version Compare" testVersionCompare,
      testCase "Version Residual Edges" testVersionResidualEdges,
      testCase "a version keeps a number that is too large" testLargeNumbers,
      testCase "Portage gives the same order" testVersionReference,
      testGroup
        "Properties"
        [ testProperty "comparing a version with itself gives equal" propComparePVReflexive,
          testProperty "comparing the other way round gives the opposite" propComparePVAntisymmetric,
          testProperty "the order is transitive" propComparePVTransitive,
          testProperty "a rendered version has the numbers of the text" propRenderKeepsValue,
          testProperty "parsing a rendered version gives it back" propParseRenderRoundTrip,
          testProperty "a package and a version make a file name" propParseEbuildFileName
        ]
    ]

testEbuildAtom :: IO ()
testEbuildAtom = do
  let e = Ebuild "app-editors" "vim" "9.0.1234" "/tmp/vim-9.0.1234.ebuild"
  assertEq "ebuildAtom" "app-editors/vim-9.0.1234" (ebuildAtom e)

testParseEbuildFileName :: IO ()
testParseEbuildFileName = do
  assertEq "simple" (Just ("haskell", "9.4.5")) (parseEbuildFileName "haskell-9.4.5.ebuild")
  assertEq "revision" (Just ("vim", "9.0.1234-r1")) (parseEbuildFileName "vim-9.0.1234-r1.ebuild")
  assertEq "missing version" Nothing (parseEbuildFileName "haskell.ebuild")
  assertEq "not ebuild" Nothing (parseEbuildFileName "Manifest")

testDiscoveryHappyPath :: IO ()
testDiscoveryHappyPath = do
  root <- makeAbsolute "test/fixtures/populated-overlay"
  ebuilds <- assertRight "happy collect" =<< collectEbuilds root
  let atoms = sort (map (T.unpack . ebuildAtom) ebuilds)
  assertEq
    "atoms"
    [ "app-editors/vim-9.0.1234",
      "dev-lang/haskell-9.4.5",
      "dev-lang/haskell-9.6.1"
    ]
    atoms

testDiscoverySkipsNonCategories :: IO ()
testDiscoverySkipsNonCategories = do
  root <- makeAbsolute "test/fixtures/populated-overlay"
  ebuilds <- assertRight "skip non-cat" =<< collectEbuilds root
  let cats = map (T.unpack . ebuildCategory) ebuilds
  assertTrue "no eclass category" ("eclass" `notElem` cats)
  assertTrue "no licenses category" ("licenses" `notElem` cats)
  assertTrue "no profiles category" ("profiles" `notElem` cats)
  assertTrue "no metadata category" ("metadata" `notElem` cats)

testDiscoveryBadName :: IO ()
testDiscoveryBadName = do
  root <- makeAbsolute "test/fixtures/bad-ebuild-name"
  err <- assertLeft "bad name" =<< collectEbuilds root
  case err of
    MalformedEbuildName path ->
      assertTrue "path mentions haskell.ebuild" ("haskell.ebuild" `elem` splitPath path)
    other -> do
      hPutStrLn stderr $ "expected MalformedEbuildName, got " <> show other
      exitFailure
  where
    splitPath = map T.unpack . T.splitOn "/" . T.pack

testDiscoveryPackageMismatch :: IO ()
testDiscoveryPackageMismatch = do
  root <- makeAbsolute "test/fixtures/package-mismatch"
  err <- assertLeft "mismatch" =<< collectEbuilds root
  case err of
    PackageNameMismatch path expected got -> do
      assertEq "expected package" "haskell" expected
      assertEq "got package" "foo" got
      assertTrue "path has foo-1.0.ebuild" ("foo-1.0.ebuild" `elem` splitPath path)
    other -> do
      hPutStrLn stderr $ "expected PackageNameMismatch, got " <> show other
      exitFailure
  where
    splitPath = map T.unpack . T.splitOn "/" . T.pack

testEmptyInventoryIsEmptyList :: IO ()
testEmptyInventoryIsEmptyList = do
  root <- makeAbsolute "test/fixtures/empty-valid-overlay"
  ebuilds <- assertRight "empty collect" =<< collectEbuilds root
  assertEq "empty list" [] ebuilds

-- | An overlay with @dev-lang/ghc@ and @dev-lang/haskell@.
withTwoPackages :: (FilePath -> IO a) -> IO a
withTwoPackages action =
  withSystemTempDirectory "om-ov-unreadable" $ \root -> do
    for_ ["ghc", "haskell"] $ \pn -> do
      createDirectoryIfMissing True (root </> "dev-lang" </> pn)
      TIO.writeFile (root </> "dev-lang" </> pn </> pn <> "-1.0.ebuild") "EAPI=8\n"
    action root

-- | The other package is returned, and haskell's directory is named once with
-- this reason.
assertHaskellUnreadable :: String -> T.Text -> FilePath -> IO ()
assertHaskellUnreadable what reason root = do
  (ebuilds, unreadable) <- assertRight what =<< collectOverlay root
  assertEq (what <> ": the other package") ["dev-lang/ghc-1.0"] (map ebuildAtom ebuilds)
  assertHaskellReason what reason root unreadable

assertHaskellReason :: String -> T.Text -> FilePath -> [UnreadablePackage] -> IO ()
assertHaskellReason what reason root unreadable = do
  assertEq (what <> ": unreadable") [("dev-lang", "haskell")] [(upCategory u, upPackage u) | u <- unreadable]
  for_ unreadable $ \u -> do
    assertTrue (what <> ": " <> T.unpack (upReason u)) (reason `T.isInfixOf` upReason u)
    assertEq (what <> ": the directory, once") 1 (T.count (T.pack (root </> "dev-lang" </> "haskell")) (upReason u))

testUnreadableDirectory :: FileMode -> T.Text -> IO ()
testUnreadableDirectory mode reason =
  withTwoPackages $ \root ->
    withMode mode (root </> "dev-lang" </> "haskell") $
      assertHaskellUnreadable "mode" reason root

testPackageLinks :: IO ()
testPackageLinks =
  withTwoPackages $ \root -> do
    let link = root </> "dev-lang" </> "haskell"
        elsewhere = root </> "metadata" </> "haskell"
        linkTo target = removeFile link >> createDirectoryLink target link
    removeDirectoryRecursive link
    createDirectoryLink (root </> "gone") link
    assertHaskellUnreadable "broken link" "broken link" root
    linkTo "haskell"
    assertHaskellUnreadable "link to itself" "symbolic links" root
    createDirectoryIfMissing True elsewhere
    TIO.writeFile (elsewhere </> "haskell-2.0.ebuild") "EAPI=8\n"
    linkTo elsewhere
    (ebuilds, unreadable) <- assertRight "link to a directory" =<< collectOverlay root
    assertEq "a readable directory behind a link" ["dev-lang/ghc-1.0", "dev-lang/haskell-2.0"] (map ebuildAtom ebuilds)
    assertEq "nothing is unreadable" [] unreadable

testOnlyPackageUnreadable :: IO ()
testOnlyPackageUnreadable =
  withTwoPackages $ \root -> do
    let link = root </> "dev-lang" </> "haskell"
    removeDirectoryRecursive (root </> "dev-lang" </> "ghc")
    removeDirectoryRecursive link
    createDirectoryLink (root </> "gone") link
    (ebuilds, unreadable) <- assertRight "only package" =<< collectOverlay root
    assertEq "no ebuilds" [] ebuilds
    assertHaskellReason "only package" "broken link" root unreadable

testUnreadableCategory :: IO ()
testUnreadableCategory =
  withTwoPackages $ \root -> do
    let category = root </> "dev-lang"
        extra = root </> "sec-keys"
        fails what path = do
          err <- assertLeft what =<< collectOverlay root
          case err of
            UnreadableDirectory reason -> assertEq (what <> ": " <> T.unpack reason) 1 (T.count (T.pack path) reason)
            other -> assertFailure ("expected UnreadableDirectory, got " <> show other)
    for_ [0, 0o644] $ \mode -> withMode mode category (fails ("mode " <> show mode) category)
    createDirectoryLink (root </> "gone") extra
    fails "broken link" extra
    removeFile extra
    createDirectoryLink "sec-keys" extra
    fails "link to itself" extra

testUnreadableRoot :: IO ()
testUnreadableRoot =
  withTwoPackages $ \root ->
    for_ [0, 0o644] $ \mode -> do
      err <- withMode mode root (assertLeft "root" =<< collectOverlay root)
      assertTrue (discoveryErrorMessage err) (("cannot read the overlay: " <> root <> ": ") `isPrefixOf` discoveryErrorMessage err)

testRemovedEntry :: IO ()
testRemovedEntry =
  withTwoPackages $ \root -> do
    let dir = root </> "dev-lang" </> "haskell"
        entries = withNewTreeLock (`listPackageDirectory` dir)
    assertEq "listed" (Just ["haskell-1.0.ebuild"]) =<< entries
    removeDirectoryRecursive dir
    assertEq "gone" Nothing =<< entries

testDotNames :: IO ()
testDotNames =
  withTwoPackages $ \root -> do
    TIO.writeFile (root </> "dev-lang" </> "metadata.xml") "<x/>\n"
    TIO.writeFile (root </> "README.md") "read me\n"
    createFileLink "user@host.1" (root </> "dev-lang" </> ".#metadata.xml")
    createFileLink "user@host.1" (root </> ".#README.md")
    createDirectoryLink (root </> "gone") (root </> "profiles")
    (ebuilds, unreadable) <- assertRight "dot names" =<< collectOverlay root
    assertEq "both packages" ["dev-lang/ghc-1.0", "dev-lang/haskell-1.0"] (map ebuildAtom ebuilds)
    assertEq "nothing is unreadable" [] unreadable

testValidatePopulated :: IO ()
testValidatePopulated = do
  root <- makeAbsolute "test/fixtures/populated-overlay"
  _ <- assertRight "validate populated" =<< validateOverlay root
  pure ()

testValidateNotADirectory :: IO ()
testValidateNotADirectory =
  withSystemTempDirectory "om-ov-file" $ \tmp -> do
    let filePath = tmp </> "not-a-dir"
    TIO.writeFile filePath "x"
    err <- assertLeft "not a directory" =<< validateOverlay filePath
    case err of
      NotADirectory path -> assertEq "path" filePath path
      other -> do
        hPutStrLn stderr $ "expected NotADirectory, got " <> show other
        exitFailure

testValidateMissingDirectory :: IO ()
testValidateMissingDirectory =
  withSystemTempDirectory "om-ov-missing-dir" $ \tmp -> do
    err <- assertLeft "missing dir" =<< validateOverlay tmp
    case err of
      MissingDirectory path ->
        assertTrue "mentions profiles" ("profiles" `T.isInfixOf` T.pack path)
      other -> do
        hPutStrLn stderr $ "expected MissingDirectory, got " <> show other
        exitFailure

testValidateMissingFile :: IO ()
testValidateMissingFile =
  withSystemTempDirectory "om-ov-missing-file" $ \tmp -> do
    createDirectoryIfMissing True (tmp </> "profiles")
    createDirectoryIfMissing True (tmp </> "metadata")
    -- directories present but required files absent
    err <- assertLeft "missing file" =<< validateOverlay tmp
    case err of
      MissingFile path ->
        assertTrue
          "mentions repo_name or layout.conf"
          ( "repo_name" `T.isInfixOf` T.pack path
              || "layout.conf" `T.isInfixOf` T.pack path
          )
      other -> do
        hPutStrLn stderr $ "expected MissingFile, got " <> show other
        exitFailure

testValidateRepoNameMismatch :: IO ()
testValidateRepoNameMismatch =
  withSystemTempDirectory "om-ov-bad-repo" $ \tmp -> do
    createDirectoryIfMissing True (tmp </> "profiles")
    createDirectoryIfMissing True (tmp </> "metadata")
    TIO.writeFile (tmp </> "profiles" </> "repo_name") "not-mndz\n"
    TIO.writeFile (tmp </> "metadata" </> "layout.conf") "masters = gentoo\n"
    err <- assertLeft "repo name" =<< validateOverlay tmp
    case err of
      RepoNameMismatch path got -> do
        assertTrue "path mentions repo_name" ("repo_name" `T.isInfixOf` T.pack path)
        assertEq "wrong name" "not-mndz" got
      other -> do
        hPutStrLn stderr $ "expected RepoNameMismatch, got " <> show other
        exitFailure

------------------------------------------------------------------------
-- Ebuild version
------------------------------------------------------------------------

testVersionParse :: IO ()
testVersionParse = do
  assertEq
    "numeric with rev"
    (Numeric [1, 5, 3] (Just 2))
    (parseEbuildVersion "1.5.3-r2")
  assertEq
    "numeric no rev"
    (Numeric [0, 2, 93] Nothing)
    (parseEbuildVersion "0.2.93")
  assertEq
    "raw fallback"
    (Raw "1.0_alpha")
    (parseEbuildVersion "1.0_alpha")

testVersionRender :: IO ()
testVersionRender = do
  assertEq
    "pretty with rev"
    "1.5.3-r2"
    (prettyVersion (Numeric [1, 5, 3] (Just 2)))
  assertEq
    "pretty no rev"
    "2.1.10"
    (prettyVersion (Numeric [2, 1, 10] Nothing))

testVersionCompare :: IO ()
testVersionCompare = do
  assertEq
    "outdated"
    (Just LT)
    (comparePV (parseEbuildVersion "1.17.16") (parseEbuildVersion "1.17.18"))
  assertEq
    "rev ignored"
    (Just EQ)
    (comparePV (parseEbuildVersion "1.2.3-r5") (parseEbuildVersion "1.2.3"))
  assertEq
    "numeric order"
    (Just GT)
    (comparePV (parseEbuildVersion "1.10.0") (parseEbuildVersion "1.9.0"))
  assertEq
    "incomparable raw"
    Nothing
    (comparePV (Raw "foo") (parseEbuildVersion "1.0"))

-- | Residual parse/render/compare arms not covered by the baseline cases.
testVersionResidualEdges :: IO ()
testVersionResidualEdges = do
  -- incomplete revision suffix and empty input become Raw
  assertEq "incomplete -r" (Raw "1.0-r") (parseEbuildVersion "1.0-r")
  assertEq "empty raw" (Raw "") (parseEbuildVersion "")
  assertEq "non-digit trailing" (Raw "1.2x") (parseEbuildVersion "1.2x")
  -- renderPV / renderPVNoRev / Raw passthrough
  assertEq
    "renderPV with rev"
    "1.2.3-r4"
    (renderPV (Numeric [1, 2, 3] (Just 4)))
  assertEq
    "renderPV no rev"
    "9.0"
    (renderPV (Numeric [9, 0] Nothing))
  assertEq "renderPV raw" "live" (renderPV (Raw "live"))
  assertEq
    "renderPVNoRev strips rev"
    "1.2.3"
    (renderPVNoRev (Numeric [1, 2, 3] (Just 9)))
  assertEq "renderPVNoRev raw" "9999" (renderPVNoRev (Raw "9999"))
  -- trailing-zero component comparison and samePV
  assertEq
    "trailing zeros equal"
    (Just EQ)
    (comparePV (Numeric [1, 0] Nothing) (Numeric [1, 0, 0] Nothing))
  assertEq
    "shorter less when nonzero pad"
    (Just LT)
    (comparePV (Numeric [1] Nothing) (Numeric [1, 1] Nothing))
  assertEq
    "longer greater when nonzero pad"
    (Just GT)
    (comparePV (Numeric [1, 1] Nothing) (Numeric [1] Nothing))
  assertTrue "samePV true" (samePV (parseEbuildVersion "2.0-r1") (parseEbuildVersion "2.0"))
  assertTrue
    "samePV false on order"
    (not (samePV (parseEbuildVersion "1.0") (parseEbuildVersion "2.0")))
  assertTrue
    "samePV false on raw"
    (not (samePV (Raw "a") (parseEbuildVersion "1.0")))

testLargeNumbers :: IO ()
testLargeNumbers = do
  for_ ["18446744073709551616.1", "1.18446744073709551616", "1.0-r18446744073709551616"] $ \text -> do
    let version = parseEbuildVersion text
    assertEq "stays text" (Raw text) version
    assertEq "renders as it was" text (renderPV version)
    assertEq "incomparable" Nothing (comparePV version (parseEbuildVersion "0.1"))
  assertEq "the largest number" (Numeric [18446744073709551615, 1] Nothing) (parseEbuildVersion "18446744073709551615.1")

testVersionReference :: IO ()
testVersionReference = do
  rows <- referenceRows "versions.tsv"
  assertTrue "has rows" (length rows > 200)
  for_ rows $ \case
    [left, order, right] ->
      assertEq
        (T.unpack (T.unwords [left, "and", right]))
        ( if
            | any tooLarge [left, right] -> Nothing
            -- Portage orders these. Here a missing part, leading zeros and the
            -- revision make no difference.
            | plain left == plain right -> Just EQ
            | otherwise -> Map.lookup order (Map.fromList [("<", LT), ("=", EQ), (">", GT)])
        )
        (comparePV (parseEbuildVersion left) (parseEbuildVersion right))
    row -> assertEq "three columns" 3 (length row)
  where
    tooLarge = T.isInfixOf "18446744073709551616"
    plain = dropWhileEnd T.null . map (T.dropWhile (== '0')) . T.splitOn "." . fst . T.breakOn "-r"

newtype NumericVersion = NumericVersion EbuildVersion
  deriving (Eq, Show)

instance Arbitrary NumericVersion where
  arbitrary = NumericVersion <$> oneof [smallVersion, Numeric <$> listOf1 (choose (0, 99)) <*> arbitrary]

propComparePVReflexive :: NumericVersion -> Bool
propComparePVReflexive (NumericVersion v) =
  comparePV v v == Just EQ

propComparePVAntisymmetric :: NumericVersion -> NumericVersion -> Property
propComparePVAntisymmetric (NumericVersion a) (NumericVersion b) =
  case (comparePV a b, comparePV b a) of
    (Just x, Just y) -> property (x == flipOrd y)
    _ -> property False
  where
    flipOrd LT = GT
    flipOrd EQ = EQ
    flipOrd GT = LT

-- | Few components with small numbers, so that equal versions are common.
smallVersion :: Gen EbuildVersion
smallVersion = do
  size <- choose (1, 3)
  (`Numeric` Nothing) <$> vectorOf size (choose (0, 2))

propComparePVTransitive :: Property
propComparePVTransitive =
  forAll ((,,) <$> smallVersion <*> smallVersion <*> smallVersion) $ \(a, b, c) ->
    case (comparePV a b, comparePV b c) of
      (Just x, Just y)
        | x == y || y == EQ -> comparePV a c === Just x
        | x == EQ -> comparePV a c === Just y
      _ -> property True

propRenderKeepsValue :: Property
propRenderKeepsValue =
  checkCoverage $
    forAll (resize 4 (listOf1 component)) $ \parts ->
      forAll (frequency [(2, pure Nothing), (1, Just <$> component)]) $ \revision ->
        let text = T.intercalate "." parts <> foldMap ("-r" <>) revision
            numbers = map number (parts <> foldMap pure revision)
            fits = all (<= 18446744073709551615) numbers
            rendered = renderPV (parseEbuildVersion text)
         in cover 20 fits "numeric" . cover 10 (not fits) "too large" $
              if fits
                then map number (T.split (`elem` (".-" :: String)) (T.replace "-r" "-" rendered)) === numbers
                else rendered === text
  where
    component =
      frequency
        [ (8, T.pack . show <$> choose (0, 3000 :: Integer)),
          (2, ("0" <>) . T.pack . show <$> choose (0, 99 :: Integer)),
          (1, T.pack . show <$> choose (18446744073709551610, 18446744073709551700 :: Integer))
        ]
    number :: T.Text -> Integer
    number = read . T.unpack

propParseRenderRoundTrip :: NumericVersion -> Property
propParseRenderRoundTrip (NumericVersion v) =
  parseEbuildVersion (renderPV v) === v

pkgNameGen :: Gen String
pkgNameGen = do
  let firstChars = ['a' .. 'z']
  let restChars = ['a' .. 'z'] ++ ['0' .. '9'] ++ ['+', '_', '-']
  n <- choose (1, 8 :: Int)
  rest <- mapM (\_ -> elements restChars) [1 .. n]
  c0 <- elements firstChars
  pure (c0 : rest)

verCompGen :: Gen String
verCompGen = do
  comps <- listOf1 (choose (0, 99 :: Int))
  pure $ go (map show comps)
  where
    go [] = ""
    go [x] = x
    go (x : xs) = x ++ "." ++ go xs

propParseEbuildFileName :: Property
propParseEbuildFileName =
  forAll pkgNameGen $ \pn ->
    forAll verCompGen $ \ver ->
      let fname = pn ++ "-" ++ ver ++ ".ebuild"
       in case parseEbuildFileName fname of
            Just (pn', ver') -> (pn' === pn) .&&. (ver' === ver)
            Nothing -> property False
