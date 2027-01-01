{-# LANGUAGE OverloadedStrings #-}

-- | The @rebuild@ command: which versions it takes, and what it replaces and
-- publishes over fakes.
module Test.Rebuild (integrationTests) where

import CLI.Progress (ProgressConfig (..))
import Colog (LogAction (..), Msg (..), Severity (..))
import Config.Types (CheckCacheTtl (..))
import Control.Concurrent.MVar (modifyMVar_)
import Control.Monad (forM, forM_, unless, when)
import Data.ByteString qualified as BS
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.List (isInfixOf, sort)
import Data.Maybe (fromMaybe)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (getCurrentTime)
import Overlay.Types (Ebuild (..))
import Overlay.Version (EbuildVersion, parseEbuildVersion, renderPV, renderPVNoRev)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist, listDirectory)
import System.Exit (ExitCode (..))
import System.FilePath (takeBaseName, takeDirectory, takeExtension, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Process (callProcess)
import Test.Assert (assertEq, assertRight, assertTrue)
import Test.Support (architecturesWithout, dualArchGoCeilings, everyArchitectureStays, fakeCommit, fakeTagArchive, mockEgencacheWriteMatching, printedLines, writeMatchingCachesForPackage)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Test.Waves (baseSpine, cleanGit, disabledProgress, initGitDir, mkWavePlanOps, preflightOk, recordingGate, releaseMissing)
import Update.Apply (DepsWork (..), OutcomeCounts (..), PackagePlanResult (..), PlannedWork (..), outcomeCounts)
import Update.Apply.Rebuild (planRebuild, selectRebuild)
import Update.Architectures.Plan (ReadEbuildRule)
import Update.Assets.Hash (FileDigests (..), hashBytes)
import Update.Assets.Layout (AssetsPlan (..))
import Update.Assets.Release (ReleaseAsset (..), ReleaseInfo (..), ReleaseMeta (..), ReleaseOps (..))
import Update.Check (groupByPackage, groupNewest)
import Update.CheckCache (flushCheckCache, openCheckCacheAt)
import Update.Deps.Plan (DepsPlanOps (..))
import Update.EbuildEdit (ebuildAssetsRev)
import Update.Git (GitOps (..))
import Update.Go.ModFetch (GoModKey (..))
import Update.Manifest.Dist (removeDistRecords)
import Update.OverlayTree (withNewTreeLock)
import Update.Process (ProcessMode (..), ProcessRequest (..), ProcessResult (..))
import Update.Runtime.Lanes (PlannedEbuild (..), RuntimeLanePlan (..))
import Update.Spine (UpdateSpineDeps (..), UpdateSpineResult (..), runRebuildPhases)
import Update.Types (ApplyOutcome (..), PackageKey (..), UpdateSource (..))
import Update.UpstreamFile (UpstreamFile (..))
import Update.UpstreamTag (ReleaseLookup (..))

integrationTests :: TestTree
integrationTests =
  testGroup
    "Rebuild"
    [ testCase "removes only the named Manifest records" testRemoveRecords,
      testCase "refuses packages without assets or versions" testSelection,
      testCase "takes only the version whose tag moved" testOnlyMoved,
      testCase "takes every version when no tag moved" testAllVersions,
      testCase "a version no lane takes names its requirement" testNoLane,
      testCase "a version without an architecture names what is missing" testNoArchitecture,
      testCase "a moved tag without a full release fails" testMovedUnreleased,
      testCase "a missing tag fails" testMissingTag,
      testCase "a version that fails does not hold back another" testPartialFailure,
      testCase "a package that cannot be read does not hold back another" testUnreadablePackage,
      testCase "replaces a moved version and publishes new assets" testRebuildMoved,
      testCase "an unreadable version fails alone" testRebuildUnreadable,
      testCase "a taken release name fails before any change" testReleaseTaken,
      testCase "a failed gate publishes nothing" testGateFails,
      testCase "the rebuilt version gets its architectures" testRebuildArchitectures
    ]

crush :: PackageKey
crush = PackageKey "dev-util/crush"

ver :: T.Text -> EbuildVersion
ver = parseEbuildVersion

-- | The commit recorded for a version whose tag moved since.
oldCommit :: T.Text
oldCommit = T.replicate 40 "d"

-- | The commit that the upstream tag of a version points to.
liveCommit :: T.Text -> T.Text
liveCommit = fakeCommit . ver

------------------------------------------------------------------------
-- Selection and planning
------------------------------------------------------------------------

testRemoveRecords :: IO ()
testRemoveRecords = do
  let other =
        [ "DIST crush-1.0.0.tar.gz.sig 3 BLAKE2B aa SHA512 bb",
          "EBUILD crush-1.0.0.tar.gz 5 BLAKE2B aa SHA512 bb",
          "",
          "DIST  crush-1.1.0.tar.gz  7 SHA512 cc"
        ]
      manifest = T.intercalate "\n" ("DIST crush-1.0.0.tar.gz 9 BLAKE2B aa SHA512 bb" : other)
  assertEq "every other line is unchanged" (T.intercalate "\n" other) (removeDistRecords ["crush-1.0.0.tar.gz"] manifest)
  assertEq "a final newline is kept" "DIST b 1\n" (removeDistRecords ["a"] "DIST a 1\nDIST b 1\n")
  assertEq "no names, no change" manifest (removeDistRecords [] manifest)

testSelection :: IO ()
testSelection = do
  let ebuilds =
        [ Ebuild "dev-util" "crush" "1.0.0" "/ov/dev-util/crush/crush-1.0.0.ebuild",
          Ebuild "dev-util" "hk" "9999" "/ov/dev-util/hk/hk-9999.ebuild",
          Ebuild "dev-lang" "bun-bin" "1.1.0" "/ov/dev-lang/bun-bin/bun-bin-1.1.0.ebuild"
        ]
      select = selectRebuild (groupByPackage ebuilds) . groupNewest
      refusals = either sort (const [])
  assertTrue "a package with assets is taken" (either (const False) (const True) (select (take 1 ebuilds)))
  assertEq
    "each refused package is named with its reason"
    [ "cannot rebuild dev-lang/bun-bin: it publishes no dependency assets",
      "cannot rebuild dev-util/hk: it has no non-live version in the overlay"
    ]
    (refusals (select ebuilds))

-- | An overlay with crush at the given versions and recorded commits.
seedCrush :: FilePath -> [(T.Text, T.Text)] -> IO [Ebuild]
seedCrush overlay versions = do
  let pkgDir = overlay </> "dev-util" </> "crush"
  createDirectoryIfMissing True pkgDir
  ebuilds <- forM versions $ \(pv, commit) -> do
    let path = pkgDir </> "crush-" <> T.unpack pv <> ".ebuild"
    TIO.writeFile path (crushEbuild commit)
    pure (Ebuild "dev-util" "crush" pv path)
  seedCaches overlay
  pure ebuilds

crushEbuild :: T.Text -> T.Text
crushEbuild commit =
  T.unlines
    [ "EAPI=8",
      "# Upstream commit: " <> commit,
      "inherit go-module",
      "BDEPEND=\">=dev-lang/go-1.26.3:=\"",
      "KEYWORDS=\"~amd64 ~arm64\"",
      "SRC_URI=\"https://github.com/charmbracelet/crush/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
      "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/crush-${PV}/crush-${PV}-vendor.tar.xz\""
    ]

-- | crush's md5-cache with each version's upstream files, as egencache writes it.
seedCaches :: FilePath -> IO ()
seedCaches overlay = do
  let cacheDir = overlay </> "metadata" </> "md5-cache" </> "dev-util"
      pkgDir = overlay </> "dev-util" </> "crush"
  writeMatchingCachesForPackage overlay "dev-util" "crush" pkgDir
  ebuilds <- filter ((== ".ebuild") . takeExtension) <$> listDirectory pkgDir
  forM_ ebuilds $ \name -> do
    files <- ebuildFiles pkgDir name
    let url file
          | ".tar.gz" `T.isSuffixOf` file = "https://github.com/charmbracelet/crush/archive/refs/tags/v" <> renderPVNoRev (fileVersion name) <> ".tar.gz -> " <> file
          | otherwise = "https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/" <> T.replace "-vendor.tar.xz" "" file <> "/" <> file
    TIO.appendFile (cacheDir </> takeBaseName name) ("SRC_URI=" <> T.unwords (map url files) <> "\n")

fileVersion :: FilePath -> EbuildVersion
fileVersion = ver . T.drop (T.length "crush-") . T.pack . takeBaseName

-- | The source archive and the assets file that an ebuild names.
ebuildFiles :: FilePath -> FilePath -> IO [T.Text]
ebuildFiles pkgDir name = do
  body <- TIO.readFile (pkgDir </> name)
  rev <- assertRight "ASSETS_REV" (ebuildAssetsRev body)
  let p = "crush-" <> renderPVNoRev (fileVersion name)
  pure [p <> ".tar.gz", p <> fromMaybe "" rev <> "-vendor.tar.xz"]

-- | Go requirements of the upstream versions, with Go 1.26.3 stable and
-- 1.26.5 testing.
crushPlanOps :: FilePath -> [(T.Text, T.Text)] -> IO DepsPlanOps
crushPlanOps overlay upstream = do
  let list src = case src of
        GitHub "charmbracelet" "crush" _ -> pure (Right (map (ver . fst) upstream))
        _ -> pure (Left "unexpected version listing")
  ops <- mkWavePlanOps list (\_ _ _ _ -> pure (Left "bun unused")) overlay
  modifyMVar_ (dpoGoCeilingsCache ops) (const (pure (Just (dualArchGoCeilings (Just "1.26.3") (Just "1.26.5")))))
  pure
    ops
      { dpoFetchGoMod = \key ->
          pure $ case lookup (T.drop 1 (gmkTag key)) upstream of
            Just go -> FileBody ("module x\ngo " <> go <> "\n")
            Nothing -> FileFailed ("no go.mod at " <> gmkTag key)
      }

-- | Plan crush with recorded commits against upstream versions and their Go
-- requirements.
planCrush ::
  [(T.Text, T.Text)] ->
  [(T.Text, T.Text)] ->
  ReleaseLookup ->
  (PackagePlanResult -> IO a) ->
  IO a
planCrush = planCrushWith everyArchitectureStays

planCrushWith ::
  ReadEbuildRule ->
  [(T.Text, T.Text)] ->
  [(T.Text, T.Text)] ->
  ReleaseLookup ->
  (PackagePlanResult -> IO a) ->
  IO a
planCrushWith readRule locals upstream releases k =
  withSystemTempDirectory "om-rebuild-plan" $ \tmp -> do
    let overlay = tmp </> "ov"
    ebuilds <- seedCrush overlay locals
    ops <- crushPlanOps overlay upstream
    pcfg <- disabledProgress
    selection <- assertRight "selection" (selectRebuild (groupByPackage ebuilds) (groupNewest ebuilds))
    planned <- planRebuild pcfg ops {dpoReleases = releases, dpoReadEbuildRule = readRule} 2 withNewTreeLock selection
    case planned of
      [one] -> k one
      _ -> assertFailure ("expected one plan, got " <> show (length planned))

releasedExcept :: [T.Text] -> ReleaseLookup
releasedExcept missing =
  ReleaseLookup
    { rlFullRelease = \_ _ tag -> pure (Right (tag `notElem` missing)),
      rlCommitDate = \_ _ _ -> pure Nothing
    }

-- | The versions with their new revisions, the refused ones, and the lanes'.
plannedCrush :: PackagePlanResult -> IO ([(T.Text, T.Text)], [T.Text], [T.Text])
plannedCrush planned = case planned of
  PlanNeedsWork _ (PlannedDeps work) -> do
    let assets = pdAssets work
        fixed = map renderPV (pdContentFix work)
    assertTrue "a rebuild" (aplRebuild assets)
    assertEq "every version builds anew" fixed (map renderPV (pdForceFull work))
    assertEq "every version has a revision" fixed (map (renderPV . fst) (aplRevisions assets))
    pure
      ( sort [(renderPV pv, rev) | (pv, rev) <- aplRevisions assets],
        map snd (pdRefused work),
        sort (map renderPV (rlpUniquePVs (pdPlan work)))
      )
  PlanHardFail _ why -> assertFailure ("plan failed: " <> T.unpack why)
  _ -> assertFailure "expected planned dependency assets"

planFailure :: PackagePlanResult -> IO T.Text
planFailure planned = case planned of
  PlanHardFail key why -> assertEq "package" crush key >> pure why
  _ -> assertFailure "expected the plan to fail"

testOnlyMoved :: IO ()
testOnlyMoved =
  planCrush
    [("1.0.0", liveCommit "1.0.0"), ("1.1.0-r2", oldCommit)]
    [("1.0.0", "1.26.3"), ("1.1.0", "1.26.5"), ("1.2.0", "1.26.3")]
    (releasedExcept [])
    $ \planned -> do
      (revisions, refused, lanes) <- plannedCrush planned
      assertEq "the next revision of the moved version" [("1.1.0", "-r3")] (map strip revisions)
      assertEq "nothing refused" [] refused
      assertEq "no newer version" ["1.0.0", "1.1.0"] lanes
  where
    strip (pv, rev) = (T.takeWhile (/= '-') pv, rev)

testAllVersions :: IO ()
testAllVersions =
  planCrush
    [("1.0.0", liveCommit "1.0.0"), ("1.1.0", liveCommit "1.1.0")]
    [("1.0.0", "1.26.3"), ("1.1.0", "1.26.5"), ("1.2.0", "1.26.3")]
    (releasedExcept [])
    $ \planned -> do
      (revisions, refused, lanes) <- plannedCrush planned
      assertEq "both versions" [("1.0.0", "-r1"), ("1.1.0", "-r1")] revisions
      assertEq "nothing refused" [] refused
      assertEq "no newer version" ["1.0.0", "1.1.0"] lanes

testNoLane :: IO ()
testNoLane =
  planCrush [("1.0.0", oldCommit)] [("1.0.0", "1.99.0"), ("1.2.0", "1.26.3")] (releasedExcept []) $ \planned -> do
    why <- planFailure planned
    assertEq "names the requirement" "1.0.0: no runtime lane takes it (it needs dev-lang/go 1.99.0)" why

-- | Only 1.0.0 needs a dependency that is missing everywhere.
testNoArchitecture :: IO ()
testNoArchitecture = do
  let upstream = [("1.0.0", "1.26.3"), ("1.1.0", "1.26.5")]
      readRule key path
        | "1.0.0" `isInfixOf` path = architecturesWithout ["amd64", "arm64"] key path
        | otherwise = architecturesWithout ["arm64"] key path
      planBoth = planCrushWith readRule
  planBoth [("1.0.0", oldCommit), ("1.1.0", oldCommit)] upstream (releasedExcept []) $ \planned -> do
    (revisions, refused, lanes) <- plannedCrush planned
    assertEq "the other one" [("1.1.0", "-r1")] revisions
    assertEq "says why" ["1.0.0: no architecture has every dependency; missing: a/b"] refused
    assertEq "lanes" ["1.1.0"] lanes
    case planned of
      PlanNeedsWork _ (PlannedDeps work) -> assertEq "keywords" [["~amd64"]] (map peKeywords (rlpEbuilds (pdPlan work)))
      _ -> assertFailure "expected planned dependency assets"
  alone <- planBoth [("1.0.0", oldCommit)] (take 1 upstream) (releasedExcept []) planFailure
  assertEq "alone" "1.0.0: no architecture has every dependency; missing: a/b" alone

testMovedUnreleased :: IO ()
testMovedUnreleased =
  planCrush [("1.0.0", oldCommit)] [("1.0.0", "1.26.3")] (releasedExcept ["v1.0.0"]) $ \planned -> do
    why <- planFailure planned
    assertEq "says why" "1.0.0: upstream tag v1.0.0 moved and has no full GitHub release" why

testMissingTag :: IO ()
testMissingTag =
  planCrush [("1.0.0", liveCommit "1.0.0")] [("1.2.0", "1.26.3")] (releasedExcept []) $ \planned -> do
    why <- planFailure planned
    assertEq "says why" "1.0.0: upstream tag v1.0.0 no longer exists" why

testPartialFailure :: IO ()
testPartialFailure =
  planCrush [("1.0.0", oldCommit), ("1.1.0", oldCommit)] [("1.0.0", "1.26.3"), ("1.1.0", "1.26.5")] (releasedExcept ["v1.0.0"]) $ \planned -> do
    (revisions, refused, _) <- plannedCrush planned
    assertEq "the released one" [("1.1.0", "-r1")] revisions
    assertEq "the other one fails" ["1.0.0: upstream tag v1.0.0 moved and has no full GitHub release"] refused

testUnreadablePackage :: IO ()
testUnreadablePackage =
  withSystemTempDirectory "om-rebuild-plan" $ \overlay -> do
    crushEbuilds <- seedCrush overlay [("1.0.0", oldCommit)]
    let file = overlay </> "dev-util" </> "beads" </> "beads-1.0.0.ebuild"
        ebuilds = Ebuild "dev-util" "beads" "1.0.0" file : crushEbuilds
    createDirectoryIfMissing True (takeDirectory file)
    BS.writeFile file "EAPI=8 # \xff\n"
    ops <- crushPlanOps overlay [("1.0.0", "1.26.3")]
    pcfg <- disabledProgress
    selection <- assertRight "selection" (selectRebuild (groupByPackage ebuilds) (groupNewest ebuilds))
    planRebuild pcfg ops {dpoReleases = releasedExcept []} 2 withNewTreeLock selection >>= \case
      [PlanHardFail (PackageKey "dev-util/beads") why, planned] -> do
        assertTrue ("names the ebuild: " <> T.unpack why) ((T.pack file <> ": ") `T.isPrefixOf` why)
        (revisions, _, _) <- plannedCrush planned
        assertEq "crush has its plan" ["1.0.0"] (map fst revisions)
      other -> assertFailure ("expected two plans, got " <> show other)

------------------------------------------------------------------------
-- The whole command
------------------------------------------------------------------------

-- | What a rebuild of crush did.
data Run = Run
  { runOutcomes :: [ApplyOutcome],
    runEvents :: [T.Text],
    runWarnings :: [T.Text],
    runPkgDir :: FilePath,
    runDist :: FilePath,
    -- | The check cache as the run leaves it.
    runCache :: T.Text
  }

-- | A new assets file: the xz magic, which the packer checks for.
assetsBytes :: BS.ByteString
assetsBytes = BS.pack [253, 55, 122, 88, 90, 0]

record :: T.Text -> BS.ByteString -> T.Text
record name bytes = T.unwords ["DIST", name, T.pack (show (BS.length bytes)), "SHA512", digestSHA512 (hashBytes bytes)]

-- | Rebuild crush 1.0.0 and 1.1.0, of which only the tag of 1.1.0 moved.
runMovedCrush :: ReleaseOps -> [PackageKey] -> (Run -> IO a) -> IO a
runMovedCrush = runCrush ["1.1.0"] [("1.0.0", "1.26.3"), ("1.1.0", "1.26.5"), ("1.2.0", "1.26.3")]

-- | Rebuild crush 1.0.0 and 1.1.0, of which the tags of @moved@ moved, against
-- upstream versions and their Go requirements. The manager's distfiles still
-- hold the archives of the old commits.
runCrush :: [T.Text] -> [(T.Text, T.Text)] -> ReleaseOps -> [PackageKey] -> (Run -> IO a) -> IO a
runCrush = runCrushWith everyArchitectureStays

runCrushWith :: ReadEbuildRule -> [T.Text] -> [(T.Text, T.Text)] -> ReleaseOps -> [PackageKey] -> (Run -> IO a) -> IO a
runCrushWith readRule moved upstream releases gateFails k =
  withSystemTempDirectory "om-rebuild-spine" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        pkgDir = overlay </> "dev-util" </> "crush"
        commit pv = if pv `elem` moved then oldCommit else liveCommit pv
        source = fakeTagArchive . Just . commit
    ebuilds <- seedCrush overlay [(pv, commit pv) | pv <- ["1.0.0", "1.1.0"]]
    initGitDir assets
    createDirectoryIfMissing True dist
    TIO.writeFile (pkgDir </> "Manifest") . T.unlines $
      [ line
      | pv <- ["1.0.0", "1.1.0"],
        line <- [record ("crush-" <> pv <> "-vendor.tar.xz") "old-vendor", record ("crush-" <> pv <> ".tar.gz") (source pv)]
      ]
    forM_ ["1.0.0", "1.1.0"] $ \pv -> do
      BS.writeFile (dist </> "crush-" <> T.unpack pv <> ".tar.gz") (source pv)
      BS.writeFile (dist </> "crush-" <> T.unpack pv <> "-vendor.tar.xz") "old-vendor"
    -- A failed unit is restored from the overlay's HEAD.
    initGitDir overlay
    callProcess "git" ["-C", overlay, "add", "-A"]
    callProcess "git" ["-C", overlay, "-c", "user.name=test", "-c", "user.email=test@example.test", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "start"]
    ev <- newIORef []
    warnings <- newIORef []
    let git =
          cleanGit
            { goAddAndCommit = \root _ msg -> do
                note ev ((if root == assets then "assets " else "overlay ") <> msg)
                pure (Right ())
            }
        recorded =
          releases
            { roCreateReleaseWithAssets = \meta files -> do
                note ev ("release " <> rmTag meta)
                roCreateReleaseWithAssets releases meta files
            }
    deps <- baseSpine overlay assets dist git recorded 2 preflightOk
    (cache, _) <- openCheckCacheAt getCurrentTime (Just (tmp </> "cache")) (CacheTtl 300) True overlay
    ops <- crushPlanOps overlay upstream
    let entries = groupNewest ebuilds
        settings =
          deps
            { usdCheckCache = cache,
              usdDepsPlanOps = ops {dpoReadEbuildRule = readRule},
              usdProgress = (usdProgress deps) {pcLogger = LogAction (\m -> when (msgSeverity m == Warning) (modifyIORef' warnings (<> [msgText m])))},
              usdEbuildRunner = const (portageManifest dist),
              usdEgencacheRunner = \req -> mockEgencacheWriteMatching req <* seedCaches overlay,
              usdWithGate = \_ _ action -> action (recordingGate ev gateFails) (pure Nothing),
              usdPushOverlay = \_ _ _ -> note ev "push overlay" >> pure (Right ()),
              usdMaterializeDockerRunner = Just fakeContainer
            }
    selection <- assertRight "selection" (selectRebuild (groupByPackage ebuilds) entries)
    result <- runRebuildPhases settings entries ebuilds selection
    outcomes <- usrOutcomes <$> assertRight "spine" result
    flushCheckCache cache
    written <- doesDirectoryExist (tmp </> "cache")
    files <- if written then listDirectory (tmp </> "cache") else pure []
    cached <- T.concat <$> mapM (TIO.readFile . ((tmp </> "cache") </>)) files
    k =<< (Run outcomes <$> readIORef ev <*> readIORef warnings <*> pure pkgDir <*> pure dist <*> pure cached)

note :: IORef [T.Text] -> T.Text -> IO ()
note ev event = modifyIORef' ev (<> [event])

-- | A Go build in the tools container.
fakeContainer :: ProcessRequest -> IO ProcessResult
fakeContainer request = case prMode request of
  ExecCmd "docker" ("create" : _) -> result "container-id\n"
  ExecCmd "docker" ("inspect" : _) -> result "true\n"
  ExecCmd "docker" args
    | "clone" `elem` args -> do
        let dest = last args
        createDirectoryIfMissing True dest
        writeFile (dest </> "go.mod") "module x\ngo 1.26.5\n"
        result ""
    | "version" `elem` args -> result "go version go1.26.5 linux/amd64\n"
    | archive : _ <- drop 1 (dropWhile (/= "-cJf") args) -> BS.writeFile archive assetsBytes >> result ""
  _ -> result ""
  where
    result out = pure ProcessResult {prExitCode = ExitSuccess, prStdout = out, prStderr = ""}

-- | Like Portage: download what is missing and not recorded, refuse a file that differs from
-- its record, and drop records that no ebuild uses.
portageManifest :: FilePath -> FilePath -> FilePath -> IO (Either T.Text ())
portageManifest dist pkgDir _ = do
  old <- T.lines <$> TIO.readFile (pkgDir </> "Manifest")
  names <- filter ((== ".ebuild") . takeExtension) <$> listDirectory pkgDir
  records <- forM (sort names) $ \name -> do
    files <- ebuildFiles pkgDir name
    forM files $ \file -> do
      let path = dist </> T.unpack file
      cached <- doesFileExist path
      let known = any ((== ["DIST", file]) . take 2 . T.words) old
      unless (cached || known || not (".tar.gz" `T.isSuffixOf` file)) $
        BS.writeFile path (fakeTagArchive (Just (liveCommit (renderPVNoRev (fileVersion name)))))
      found <- doesFileExist path
      if not found
        then pure (Left ("could not fetch " <> file))
        else do
          new <- record file <$> BS.readFile path
          pure $ case [line | line <- old, take 2 (T.words line) == ["DIST", file]] of
            line : _ | line /= new -> Left ("digest mismatch for " <> file)
            _ -> Right new
  case sequence (concat records) of
    Left err -> pure (Left err)
    Right rows -> Right <$> TIO.writeFile (pkgDir </> "Manifest") (T.unlines rows)

testRebuildMoved :: IO ()
testRebuildMoved = runMovedCrush releaseMissing [] $ \run -> do
  assertEq "no failure" [] [why | ApplyHardFail _ why _ _ <- runOutcomes run]
  assertEq "one version rebuilt" 1 (length [() | ApplySuccess key _ _ <- runOutcomes run, key == crush])
  assertEq
    "assets are published under the new revision before the overlay is pushed"
    ["gate dev-util/crush", "assets dev-util/crush: 1.1.0-r1", "release crush-1.1.0-r1", "overlay dev-util/crush: 1.1.0-r1", "push overlay"]
    (runEvents run)
  names <- sort <$> listDirectory (runPkgDir run)
  assertEq "the moved version is replaced, the other one stays" ["Manifest", "crush-1.0.0.ebuild", "crush-1.1.0-r1.ebuild"] names
  body <- TIO.readFile (runPkgDir run </> "crush-1.1.0-r1.ebuild")
  assertTrue "records the new commit" (("# Upstream commit: " <> liveCommit "1.1.0") `T.isInfixOf` body)
  assertTrue "drops the old commit" (not (oldCommit `T.isInfixOf` body))
  assertTrue "names the new assets" ("ASSETS_REV=\"-r1\"" `T.isInfixOf` body)
  manifest <- T.lines <$> TIO.readFile (runPkgDir run </> "Manifest")
  assertEq
    "new records for the rebuilt version only"
    ( sort
        [ record "crush-1.0.0-vendor.tar.xz" "old-vendor",
          record "crush-1.0.0.tar.gz" (fakeTagArchive (Just (liveCommit "1.0.0"))),
          record "crush-1.1.0-r1-vendor.tar.xz" assetsBytes,
          record "crush-1.1.0.tar.gz" (fakeTagArchive (Just (liveCommit "1.1.0")))
        ]
    )
    (sort manifest)
  assertEq
    "one warning with both commits and their comparison"
    [ "dev-util/crush: upstream tag v1.1.0 of 1.1.0 moved from commit "
        <> oldCommit
        <> " to "
        <> liveCommit "1.1.0"
        <> "; compare them at https://github.com/charmbracelet/crush/compare/"
        <> oldCommit
        <> "..."
        <> liveCommit "1.1.0"
    ]
    (filter ("moved" `T.isInfixOf`) (runWarnings run))
  -- Its plan leaves out newer upstream versions, which outdated must see.
  assertTrue "the plan is not cached" (not ("dev-util/crush" `T.isInfixOf` runCache run))

-- | The version that is not rebuilt keeps its own.
testRebuildArchitectures :: IO ()
testRebuildArchitectures =
  runCrushWith (architecturesWithout ["arm64"]) ["1.1.0"] [("1.0.0", "1.26.3"), ("1.1.0", "1.26.5")] releaseMissing [] $ \run -> do
    assertEq "no failure" [] [why | ApplyHardFail _ why _ _ <- runOutcomes run]
    names <- sort . filter (/= "Manifest") <$> listDirectory (runPkgDir run)
    assertEq "one new revision" ["crush-1.0.0.ebuild", "crush-1.1.0-r1.ebuild"] names
    keywords <- mapM (fmap (filter ("KEYWORDS=" `T.isPrefixOf`) . T.lines) . TIO.readFile . (runPkgDir run </>)) names
    assertEq "keywords" [["KEYWORDS=\"~amd64 ~arm64\""], ["KEYWORDS=\"~amd64\""]] keywords
    printed <- printedLines (runOutcomes run)
    assertTrue (show printed) (not (null printed) && not (any ("drops" `T.isInfixOf`) printed))

-- | The @go@ line of 1.1.0 is empty.
testRebuildUnreadable :: IO ()
testRebuildUnreadable = runCrush ["1.0.0", "1.1.0"] [("1.0.0", "1.26.3"), ("1.1.0", "")] releaseMissing [] $ \run -> do
  assertEq
    "that version fails"
    ["1.1.0: no runtime lane takes it (its runtime requirement could not be read)"]
    [why | ApplyHardFail _ why _ _ <- runOutcomes run]
  assertEq "the other one is rebuilt" 1 (length [() | ApplySuccess key _ _ <- runOutcomes run, key == crush])
  names <- sort <$> listDirectory (runPkgDir run)
  assertEq "the unreadable version stays" ["Manifest", "crush-1.0.0-r1.ebuild", "crush-1.1.0.ebuild"] names
  assertEq "no skip warning" [] (filter ("skipped" `T.isInfixOf`) (runWarnings run))

-- | The package directory and distfiles are as before the run.
assertUntouched :: Run -> IO ()
assertUntouched run = do
  names <- sort <$> listDirectory (runPkgDir run)
  assertEq "ebuilds" ["Manifest", "crush-1.0.0.ebuild", "crush-1.1.0.ebuild"] names
  manifest <- TIO.readFile (runPkgDir run </> "Manifest")
  assertTrue "the old record" (record "crush-1.1.0.tar.gz" (fakeTagArchive (Just oldCommit)) `T.isInfixOf` manifest)

testReleaseTaken :: IO ()
testReleaseTaken = runMovedCrush taken [] $ \run -> do
  case [why | ApplyHardFail key why _ _ <- runOutcomes run, key == crush] of
    [why] -> assertTrue ("names the release: " <> T.unpack why) ("crush-1.1.0-r1" `T.isInfixOf` why)
    whys -> assertFailure ("expected one failure, got " <> show whys)
  assertEq "nothing gated, committed or published" [] (runEvents run)
  assertUntouched run
  assertTrue "the cached archive is kept" =<< doesFileExist (runDist run </> "crush-1.1.0.tar.gz")
  where
    taken =
      releaseMissing
        { roGetReleaseByTag = \_ _ tag ->
            pure . Right $
              if tag == "crush-1.1.0-r1"
                then Just (ReleaseInfo 1 tag [ReleaseAsset (tag <> "-vendor.tar.xz") "https://example.test/asset" (Just 1)])
                else Nothing
        }

testGateFails :: IO ()
testGateFails = runMovedCrush releaseMissing [crush] $ \run -> do
  assertEq "one failure" 1 (ocFailed (outcomeCounts (runOutcomes run)))
  assertEq "nothing committed or published" ["gate dev-util/crush"] (runEvents run)
  assertUntouched run
