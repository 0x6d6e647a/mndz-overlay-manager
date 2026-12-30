{-# LANGUAGE OverloadedStrings #-}

-- | What the commands make of a version's architectures, with a small Gentoo
-- tree and an overlay on disk.
module Test.ArchitecturePlans (integrationTests) where

import CLI.Progress (noopMultiHandle)
import Config.Types (CheckCacheTtl (..))
import Control.Concurrent.MVar (modifyMVar_)
import Control.Monad (forM, forM_, void)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time.Clock (getCurrentTime)
import Overlay.Types (Ebuild (..))
import Overlay.Version (EbuildVersion, parseEbuildVersion, renderPV)
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Architectures (writeWithEntry)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Support (architecturesWithout, dualArchGoCeilings)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Test.Waves (mkWavePlanOps)
import Update.Apply (DepsWork (..), PackagePlanResult (..), PlanEnv (..), PlannedWork (..), planPackage)
import Update.Architectures.Plan (newReadEbuildRule, withArchitectures)
import Update.Check (PackageEntry (..), checkOverlayWithDepsPlan, groupByPackage, groupNewest)
import Update.CheckCache (CheckCacheHandle, flushCheckCache, openCheckCacheAt)
import Update.Deps.Plan (DepsPlanOps (..))
import Update.Go.Lanes (LaneId (..), LaneTarget (..), PlannedEbuild (..), RuntimeLanePlan (..), planFromTargets)
import Update.OverlayTree (withNewTreeLock)
import Update.Runtime.Ceilings (KeywordTier (..))
import Update.Types (Fetcher, PackageKey (..), UpdateReport (..), UpdateSource (..), UpdateStatus (..), formatOutdatedLine)
import Update.UpstreamFile (UpstreamFile (..))

integrationTests :: TestTree
integrationTests =
  testGroup
    "Architecture plans"
    [ testCase "a version planned only for a dropped architecture" testDroppedVersion,
      testCase "a dropped architecture has no lane line" testDroppedLane,
      testCase "versions from the check cache get their architectures again" testCachedPlan,
      testCase "one line for all lanes" testOneLine,
      testCase "no architecture left is an error" testNothingLeft,
      testCase "a stale cache entry is an error" testStaleEntry
    ]

ver :: Text -> EbuildVersion
ver = parseEbuildVersion

------------------------------------------------------------------------
-- The step
------------------------------------------------------------------------

testDroppedVersion :: IO ()
testDroppedVersion = do
  let lane arch tier pv = LaneTarget {ltLane = LaneId arch tier, ltCeiling = Just (ver "1.26.3"), ltPackagePV = Just (ver pv), ltGoReq = Just "1.26.3"}
      plan = planFromTargets [lane arch tier pv | (arch, pv) <- [("amd64", "0.84.0"), ("s390", "0.82.0")], tier <- [Plain, Tilde]]
      ruled gone = withArchitectures (architecturesWithout gone) (PackageKey "dev-util/crush") "crush-9999.ebuild" [] plan
  assertEq "as planned" [ver "0.84.0", ver "0.82.0"] (glpUniquePVs plan)
  result <- assertRight "one is left" =<< ruled ["s390"]
  assertEq "one version" [ver "0.84.0"] (glpUniquePVs result)
  assertEq "its keywords" [(ver "0.84.0", ["~amd64"])] [(pePV pe, peKeywords pe) | pe <- glpEbuilds result]
  assertEq "its lanes" (Set.singleton "amd64") (Set.fromList (map (liArch . ltLane) (glpLanes result)))
  err <- assertLeft "none is left" =<< ruled ["amd64", "s390"]
  assertEq "names what is missing" "no architecture has every dependency; missing: a/b" err

------------------------------------------------------------------------
-- The commands
------------------------------------------------------------------------

-- | An overlay with crush and beads. Both build with Go; crush also needs
-- @dev-libs/foo@.
data Scene = Scene
  { scTmp :: FilePath,
    scEbuilds :: [Ebuild],
    -- | The versions of crush upstream.
    scUpstream :: [Text]
  }

crush, beads :: PackageKey
crush = PackageKey "dev-util/crush"
beads = PackageKey "dev-util/beads"

withScene :: [Text] -> (Scene -> IO a) -> IO a
withScene upstream use = withSystemTempDirectory "om-arch-plan" $ \tmp -> do
  gentooPackage tmp "dev-lang/go" "1.26.3" "amd64 arm64"
  gentooPackage tmp "dev-libs/foo" "1.0" "amd64 arm64"
  ebuilds <- forM ["crush", "beads"] $ \pn -> do
    path <- overlayEbuild tmp pn "1.0.0" "~amd64 ~arm64"
    TIO.writeFile (takeDirectory path </> "Manifest") ("DIST " <> pn <> "-1.0.0-vendor.tar.xz 1 SHA512 deadbeef\n")
    pure (Ebuild "dev-util" pn "1.0.0" path)
  use (Scene tmp ebuilds upstream)

-- | Replace the only version of a Gentoo package.
gentooPackage :: FilePath -> Text -> Text -> Text -> IO ()
gentooPackage tmp package version keywords =
  void $ writeWithEntry (tmp </> "gentoo") package version "EAPI=8\n" Nothing ["KEYWORDS=" <> keywords, "SLOT=0"]

overlayEbuild :: FilePath -> Text -> Text -> Text -> IO FilePath
overlayEbuild tmp pn version keywords =
  writeWithEntry (tmp </> "ov") ("dev-util/" <> pn) version body Nothing ["BDEPEND=" <> T.unwords (">=dev-lang/go-1.26.3:=" : ["dev-libs/foo" | pn == "crush"])]
  where
    body =
      T.unlines
        [ "EAPI=8",
          "inherit go-module",
          "BDEPEND=\">=dev-lang/go-1.26.3:=\"",
          "KEYWORDS=\"" <> keywords <> "\"",
          "SRC_URI=\"https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/" <> pn <> "-${PV}/" <> pn <> "-${PV}-vendor.tar.xz\""
        ]

-- | A run of a command, with its own reader and the check cache of the run
-- before.
command :: Scene -> (DepsPlanOps -> CheckCacheHandle -> IO a) -> IO a
command scene run = do
  let overlay = scTmp scene </> "ov"
      versionsOf src = case src of
        GitHub "charmbracelet" "crush" _ | not (null (scUpstream scene)) -> Right (map ver (scUpstream scene))
        GitHub "gastownhall" "beads" _ -> Right [ver "1.0.0"]
        _ -> Left "not listed"
  ops <- mkWavePlanOps (pure . versionsOf) (\_ _ _ _ -> pure (Left "bun unused")) overlay
  modifyMVar_ (dpoGoCeilingsCache ops) (const (pure (Just (dualArchGoCeilings (Just "1.26.3") (Just "1.26.3")))))
  readRule <- newReadEbuildRule (scTmp scene </> "gentoo") overlay
  (cache, _) <- openCheckCacheAt getCurrentTime (Just (scTmp scene </> "cache")) (CacheTtl 300) False overlay
  result <- run ops {dpoFetchGoMod = \_ -> pure (FileBody "module x\ngo 1.26.3\n"), dpoReadEbuildRule = readRule} cache
  result <$ flushCheckCache cache

noFeeds :: Fetcher
noFeeds _ = pure (Left "not a GitMv package")

-- | What @outdated@ reports for a package: its lines, or why it fails.
outdated :: Scene -> IO (Map PackageKey (Either Text [Text]))
outdated scene = command scene $ \ops cache -> do
  reports <- checkOverlayWithDepsPlan 1 noopMultiHandle noFeeds ops cache (scEbuilds scene)
  pure (Map.fromList [(reportKey report, linesOf report) | report <- reports])
  where
    linesOf report = case reportStatus report of
      Outdated ls -> Right (map (formatOutdatedLine (reportKey report)) ls)
      FetchError err -> Left err
      _ -> Right []

-- | What @update@ plans for a package: its versions, or why it fails.
planned :: Scene -> IO (Map PackageKey (Either Text [Text]))
planned scene = command scene $ \ops cache -> do
  let entries = groupNewest (scEbuilds scene)
      env =
        PlanEnv
          { peFetcher = noFeeds,
            peDepsPlanOps = ops,
            peCheckCache = cache,
            peNetJobs = 1,
            peMulti = noopMultiHandle,
            peSelectedKeys = map peKey entries,
            peObserveTree = withNewTreeLock
          }
  results <- forM entries $ \entry -> (peKey entry,) <$> planPackage env (groupByPackage (scEbuilds scene)) entry
  pure (Map.fromList (map (fmap versionsIn) results))
  where
    versionsIn = \case
      PlanHardFail _ err -> Left err
      PlanSoftSkip _ _ -> Right []
      PlanNeedsWork _ (PlannedDeps work) -> Right (map renderPV (glpUniquePVs (pdPlan work)))
      PlanNeedsWork _ other -> Left (T.pack (show other))

testDroppedLane :: IO ()
testDroppedLane = withScene ["1.1.0", "1.0.0"] $ \scene -> do
  gentooPackage (scTmp scene) "dev-libs/foo" "1.0" "amd64"
  found <- outdated scene
  assertEq
    "lines"
    (Just (Right ["dev-util/crush 1.0.0 -> 1.1.0 (dev-lang/go amd64)", "dev-util/crush 1.0.0 -> 1.1.0 (dev-lang/go ~amd64)", "dev-util/crush 1.0.0 -> removed"]))
    (Map.lookup crush found)

testCachedPlan :: IO ()
testCachedPlan = withScene ["1.0.0"] $ \scene -> do
  -- Listing the versions again would fail.
  let later = scene {scUpstream = []}
      needsWork label expected = do
        found <- outdated later
        assertEq (label <> ", outdated") (Just expected) (either (const False) (not . null) <$> Map.lookup crush found)
        assertEq (label <> ", update") (Just (Right ["1.0.0" | expected])) . Map.lookup crush =<< planned later
        assertEq (label <> ", another package") (Just (Right [])) (Map.lookup beads found)
  assertEq "first run" (Just (Right [])) . Map.lookup crush =<< outdated scene
  needsWork "nothing changed" False
  gentooPackage (scTmp scene) "dev-libs/foo" "1.0" "amd64"
  needsWork "arm64 is gone" True
  gentooPackage (scTmp scene) "dev-libs/foo" "1.0" "amd64 ~arm64"
  needsWork "arm64 is back" False

-- | The amd64 and arm64 lanes, stable and testing, all target 1.0.0.
testOneLine :: IO ()
testOneLine = withScene ["1.0.0"] $ \scene -> do
  let prints label expected run = assertEq label (Just (Right expected)) . Map.lookup crush =<< outdated run
      -- The versions then come from the check cache.
      later = scene {scUpstream = []}
  prints "nothing to do" [] scene
  gentooPackage (scTmp scene) "dev-libs/foo" "1.0" "amd64"
  prints "dropped" ["dev-util/crush 1.0.0 -> 1.0.0-r1 (drops arm64: no dev-libs/foo)"] later
  _ <- overlayEbuild (scTmp scene) "crush" "1.0.0" "~amd64"
  prints "nothing to do without arm64" [] scene
  gentooPackage (scTmp scene) "dev-libs/foo" "1.0" "amd64 ~arm64"
  prints "added" ["dev-util/crush 1.0.0 -> 1.0.0-r1 (adds arm64)"] later

-- | Both commands fail for crush with this message, and go on with beads.
onlyCrushFails :: Scene -> Text -> IO ()
onlyCrushFails scene message = do
  before <- TIO.readFile (crushPath scene)
  forM_ [("outdated", outdated scene), ("update", planned scene)] $ \(label, run) -> do
    found <- run
    assertEq (label <> ", crush") (Just (Left message)) (Map.lookup crush found)
    assertEq (label <> ", beads") (Just (Right [])) (Map.lookup beads found)
  assertEq "the ebuild" before =<< TIO.readFile (crushPath scene)

crushPath :: Scene -> FilePath
crushPath scene = scTmp scene </> "ov" </> "dev-util" </> "crush" </> "crush-1.0.0.ebuild"

testNothingLeft :: IO ()
testNothingLeft = withScene ["1.1.0", "1.0.0"] $ \scene -> do
  gentooPackage (scTmp scene) "dev-libs/foo" "1.0" "riscv"
  onlyCrushFails scene "no architecture has every dependency; missing: dev-libs/foo"

testStaleEntry :: IO ()
testStaleEntry = withScene ["1.0.0"] $ \scene -> do
  TIO.appendFile (crushPath scene) "# edited\n"
  found <- outdated scene
  message <- maybe (assertFailure "crush is not reported") (assertLeft "crush fails") (Map.lookup crush found)
  assertTrue (T.unpack message) ("gencache --force dev-util/crush" `T.isSuffixOf` message)
  onlyCrushFails scene message
