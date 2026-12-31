{-# LANGUAGE OverloadedStrings #-}

-- | Unit + Integration coverage for product Update.Check and Update.Deps.Plan
-- entry points with injectable Fetcher / DepsPlanOps — no live network.
module Test.CheckPlan (unitTests, integrationTests) where

import CLI.Parser (ColorMode (..))
import CLI.Progress (MultiHandle (..), ProgressConfig (pcMetrics), mkProgressConfig, noopMultiHandle)
import CLI.Results (reportOutdated)
import Colog (LogAction (..), Msg (..), Severity (..), usingLoggerT)
import Config.Types (CheckCacheTtl (..))
import Control.Concurrent.MVar (modifyMVar_, newMVar)
import Control.Exception (finally, throwIO, try)
import Control.Monad (forM, forM_, void)
import Data.Aeson (Value (..))
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString.Char8 qualified as BSC
import Data.ByteString.Lazy.Char8 qualified as LBSC
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time.Clock (addUTCTime, getCurrentTime)
import Logging.Bootstrap (mkLogHold)
import Network.HTTP.Client (path)
import Overlay.Types (Ebuild (..))
import Overlay.Version (EbuildVersion, parseEbuildVersion)
import System.Directory (createDirectoryIfMissing, createDirectoryLink, emptyPermissions, removeFile, renameDirectory, setOwnerReadable, setOwnerSearchable, setOwnerWritable, setPermissions)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertRight, assertTrue)
import Test.Git (withSignedRepo)
import Test.HttpFake (fakeResponse)
import Test.Metrics (spanStarts, withRecorded)
import Test.Support (dualArchGoCeilings, everyArchitectureStays, fetching, fullyReleased, listTagged, peakFetcher, taggedVersions, withEbuildOf, withMode)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Apply
  ( ChannelsWork (..),
    DepsWork (..),
    PackagePlanResult (..),
    PlanEnv (..),
    PlannedWork (..),
    planPackage,
    planPackages,
  )
import Update.Channels (ChannelLine (..), ChannelPlan (..), ChannelTarget (..))
import Update.Check
  ( LiveGitHubMode (..),
    PackageEntry (..),
    checkOverlayWithDepsPlan,
    checkPackage,
    checkPackageDeps,
    groupByPackage,
    groupNewest,
    needsLiveGitHubApi,
  )
import Update.CheckCache (CheckCacheHandle, flushCheckCache, openCheckCache, openCheckCacheAt)
import Update.Deps.Plan
  ( BunProbe,
    DepsPlanOps (..),
    minimumBunProbe,
    planDepsPackageWithProgress,
    planDepsPackageWithProgressDonor,
    readNpmDonorBody,
    withListVersionsSuccessCache,
  )
import Update.EbuildEdit (ensureNodejsBdepend, nodejsBdependMatches)
import Update.GitHub (newGitHubLatch)
import Update.Go.Lanes
  ( CargoTagFloorSnapshot (..),
    LaneTarget (..),
    PlanError (..),
    RuntimeLanePlan (..),
    planErrorMessage,
  )
import Update.Go.ModFetch (GoModKey (..))
import Update.Go.Plan (noopPlanProgress)
import Update.Http (fetchHttpWithHttp)
import Update.Npm.Cache (NpmEngines (..))
import Update.OverlayTree (withNewTreeLock)
import Update.OverlayWaves (bunBinPackageKey, overlayRefuseMessage)
import Update.Requirement (Requirement (..))
import Update.Runtime.Ceilings (RuntimeCeilings (..))
import Update.Targets (resolveTargets)
import Update.Types (CargoSource (..), EcosystemSpec (..), Fetched (..), OutdatedLine (..), PackageKey (..), UpdateReport (..), UpdateSource (..), UpdateStatus (..), fetched, formatOutdatedLine, mkPackageKey, packageKeyText, reportFailure, reportNeedsWork)
import Update.UpstreamFile (UpstreamFile (..))

unitTests :: TestTree
unitTests =
  testGroup
    "CheckPlan"
    [ testGroup
        "formatOutdatedLine"
        [testCase "gap, removal, and note" testFormatOutdatedLine],
      testGroup
        "checkPackage GitMvAndManifest"
        [ testCase "outdated" testCheckPackageOutdated,
          testCase "ok" testCheckPackageOk,
          testCase "ahead" testCheckPackageAhead,
          testCase "fetch error" testCheckPackageFetchError,
          testCase "unconfigured" testCheckPackageUnconfigured,
          testCase "qlot outdated empty tag prefix" testCheckPackageQlotOutdated,
          testCase "update tells a package ahead of upstream from one that is up to date" testPlanNotRenamed
        ],
      testGroup
        "checkPackageDeps"
        [ testCase "Go outdated via product plan" testCheckPackageDepsGoOutdated,
          testCase "plan failure becomes FetchError" testCheckPackageDepsPlanFail
        ],
      testGroup
        "planDepsPackageWithProgress"
        [ testCase "Go success" testPlanGoSuccess,
          testCase "Npm success" testPlanNpmSuccess,
          testCase "Bun success" testPlanBunSuccess,
          testCase "Cargo success" testPlanCargoSuccess,
          testCase "Cargo namespaced features plan" testPlanCargoNamespacedFeatures,
          testCase "Cargo incomplete newest skipped" testPlanCargoIncompleteSkipped,
          testCase "Cargo complete absence uses 0.0.0" testPlanCargoCompleteAbsence,
          testCase "Cargo parse failure fails package" testPlanCargoParseFails,
          testCase "Go wrong source" testPlanGoWrongSource,
          testCase "Npm wrong source" testPlanNpmWrongSource,
          testCase "an unreadable bun-bin ebuild in the overlay fails Bun packages" testPlanBunUnreadableOverlay,
          testCase "Bun missing overlay" testPlanBunMissingOverlay,
          testCase "Cargo wrong source" testPlanCargoWrongSource,
          testCase "empty local PVs" testPlanNoNonLiveLocal,
          testCase "list versions failure" testPlanListVersionsFailed,
          testCase "zero planned PVs" testPlanZeroPlannedPVs,
          testCase "npm probe failure" testPlanNpmProbeFailed,
          testCase "npm absent engines uses donor" testPlanNpmAbsentEnginesUsesDonor,
          testCase "npm donor body is highest non-live" testReadNpmDonorHighest
        ],
      testGroup
        "overlay plan-delta refuse"
        [ testCase "refuse when bun-bin unselected and plan-delta" testRefusePlanDelta,
          testCase "no-delta still plans on-disk" testNoPlanDeltaAllowsOnDisk,
          testCase "provider fetch fail-closed" testRefuseFailClosed,
          testCase "ralph refuses, mise still plans" testRefuseRalphStillPlansMise,
          testCase "selected bun-bin uses hypo working plan" testSelectedBunBinHypoWorkingPlan,
          testCase "equal ceilings do not refuse and skip hypo list/probe" testRefuseEqualCeilingsSkip
        ],
      testGroup
        "deps plan success memos"
        [ testCase "successful list is cached; Left is retried" testListVersionsSuccessCache
        ]
    ]

integrationTests :: TestTree
integrationTests =
  testGroup
    "CheckPlan"
    [ testCase
        "checkOverlayWithDepsPlan multi-package"
        testCheckOverlayWithDepsPlanMulti,
      testCase "a Gentoo directory that cannot be listed fails only its packages" testUnlistableDirectory,
      testGroup
        "unreadable overlay files"
        [ testCase "a file that is not UTF-8 fails only the packages that need it" testNotUtf8,
          testCase "a file without read permission fails only its package" testNoReadPermission,
          testCase "an ebuild that disappears fails only its package" testEbuildDisappears,
          testCase "a bun-bin directory that cannot be read fails the packages that use Bun" testUnreadableBunDirectory,
          testCase "an unreadable package needs no GitHub call" testUnreadableNeedsNoGitHub,
          testCase "an I/O error outside the overlay ends the check" testOtherErrorEndsCheck
        ],
      testCase "net jobs bound concurrent package checks" testNetJobsBoundChecks,
      testCase "check slot waits use kind net" testCheckSlotWaitKindNet,
      testCase "net jobs bound planning independent of jobs" testNetJobsBoundPlan,
      testCase "contentFix Go content-only reusable" testContentFixGoReusable,
      testCase "contentFix Npm content-only reusable" testContentFixNpmReusable,
      testCase "contentFix Bun content-only reusable" testContentFixBunReusable,
      testCase "contentFix Cargo content-only reusable" testContentFixCargoReusable,
      testCase "Cargo written floor above tag is adequate" testCargoWrittenAboveTagAdequate,
      testCase "Codex pin-keyed rusty-v8 URL is adequate" testCodexRustyV8UrlAdequate,
      testCase "Cargo usage path-closure adequacy" testUsagePathClosureAdequacy,
      testCase "Cargo incomplete candidate is not a zero-floor gap" testIncompleteNotZeroFloorGap,
      testCase "checkPackageDeps Sbcl outdated floor" testCheckPackageDepsSbclOutdated,
      testCase "outdated ralph blocked on bun-bin" testOutdatedBlockedOn,
      testCase "outdated fail-closed when bun-bin latest missing" testOutdatedFailClosed,
      testCase "outdated bun-bin still has its own line" testOutdatedBunBinOwnLine,
      testCase "equal ceilings skip blocked-on and second list/probe" testOutdatedEqualCeilingsSkip,
      testCase "two hypothetical lanes stay two lines" testOutdatedTwoHypoLanes,
      testCase "satisfied hypothetical plan prints nothing" testOutdatedSatisfiedHypoSilent,
      testCase "left-out plan-delta with nothing to print still refuses" testOutdatedLeftOutRefuseOnly,
      testCase "provider not GitMv-outdated keeps on-disk lines" testOutdatedProviderNotOutdated,
      testCase "prune-only package prints removal lines" testOutdatedPruneOnly,
      testCase "pinned PV is not reported removed" testOutdatedPinnedNotRemoved,
      testCase "keep-set failure does not guess a removal" testOutdatedKeepFailure,
      testGroup
        "leftover versions"
        [ testCase "a pinned version stays, the rest are listed" testLeftoverPinnedStays,
          testCase "a minimum version keeps nothing old" testLeftoverMinimumKeepsNothing,
          testCase "an older version added by hand is listed" testLeftoverAddedByHand,
          testCase "a live ebuild is no leftover" testLeftoverLiveStays,
          testCase "removals follow the version line" testLeftoverAfterVersionLine,
          testCase "a package ahead of upstream keeps its warning" testLeftoverAhead,
          testCase "an unreadable ebuild is an error without a removal" testLeftoverUnreadable,
          testCase "a version that cannot be ordered is an error" testLeftoverUnorderedVersion,
          testCase "one version does not read the keep-set" testLeftoverOneVersionReadsNothing
        ],
      testGroup
        "channel outdated"
        [ testCase "both channels behind print two labelled lines" testChannelOutdatedBothBehind,
          testCase "only latest behind prints one line" testChannelOutdatedLatestOnly,
          testCase "stable catching up prints a removal" testChannelOutdatedCatchUp,
          testCase "one feed returning 503 fails the package" testChannelOutdatedFeed503,
          testCase "an ahead channel warns without a line" testChannelOutdatedAhead,
          testCase "a channel package with an unknown removal fails in part" testChannelOutdatedKeepFailure
        ],
      testGroup
        "channel plan"
        [ testCase "cached channel targets plan without refetching" testChannelPlanCached,
          testCase "current channels soft-skip" testChannelPlanCurrent,
          testCase "a removal alone needs work" testChannelPlanRemovalOnly,
          testCase "bare name claude-code-bin selects the package" testChannelBareName
        ],
      testGroup
        "Unsupported not fetched"
        [ testCase "craft-fonts prints nothing and fetches nothing" (testUnsupportedNotFetched "media-fonts" "craft-fonts" "0.1.0"),
          testCase "the Anthropic key package prints nothing and fetches nothing" (testUnsupportedNotFetched "sec-keys" "openpgp-keys-anthropic-claude-code" "20260401"),
          testCase "an account package prints nothing and fetches nothing" (testUnsupportedNotFetched "acct-user" "witen-warden" "0"),
          testCase "an unmapped package outside the account categories is unconfigured" testUnmappedStillUnconfigured
        ]
    ]

------------------------------------------------------------------------
-- Helpers
------------------------------------------------------------------------

entry :: T.Text -> T.Text -> T.Text -> PackageEntry
entry cat pn ver =
  PackageEntry
    { peKey = mkPackageKey cat pn,
      pePN = pn,
      peLocal = parseEbuildVersion ver,
      pePath = "/tmp/" <> T.unpack pn <> "-" <> T.unpack ver <> ".ebuild"
    }

-- | Dual-arch ceilings with a caller-chosen runtime atom label.
dualArchCeilings :: T.Text -> Maybe T.Text -> Maybe T.Text -> RuntimeCeilings
dualArchCeilings atom plain tilde =
  let base = dualArchGoCeilings plain tilde
   in base {rcAtom = atom}

goCeilings :: RuntimeCeilings
goCeilings = dualArchCeilings "dev-lang/go" (Just "1.26.3") (Just "1.26.5")

nodeCeilings :: RuntimeCeilings
nodeCeilings = dualArchCeilings "net-libs/nodejs" (Just "20.0.0") (Just "22.0.0")

bunCeilings :: RuntimeCeilings
bunCeilings = dualArchCeilings "dev-lang/bun-bin" (Just "1.1.0") (Just "1.2.0")

rustCeilings :: RuntimeCeilings
rustCeilings = dualArchCeilings "dev-lang/rust|rust-bin" (Just "1.80.0") (Just "1.85.0")

sbclCeilings :: RuntimeCeilings
sbclCeilings = dualArchCeilings "dev-lisp/sbcl" (Just "2.6.2") (Just "2.6.6")

-- | Fully mocked DepsPlanOps with pre-filled ceiling caches (no portageq / network).
mkDepsPlanOps ::
  (UpdateSource -> IO (Either T.Text [EbuildVersion])) ->
  (GoModKey -> IO UpstreamFile) ->
  (T.Text -> T.Text -> IO (Either T.Text NpmEngines)) ->
  (T.Text -> T.Text -> T.Text -> T.Text -> IO (Either T.Text (Requirement BunProbe))) ->
  (T.Text -> T.Text -> T.Text -> T.Text -> Maybe FilePath -> IO UpstreamFile) ->
  Maybe FilePath ->
  IO DepsPlanOps
mkDepsPlanOps listVers fetchGo fetchNpm fetchBun fetchCargo mOverlay = do
  goCache <- newMVar (Just goCeilings)
  nodeCache <- newMVar (Just nodeCeilings)
  bunCache <- newMVar (Just bunCeilings)
  rustCache <- newMVar (Just rustCeilings)
  sbclCache <- newMVar (Just sbclCeilings)
  pure
    DepsPlanOps
      { dpoGentooTree = "/nonexistent/gentoo-tree",
        dpoListVersions = listTagged listVers,
        dpoReleases = fullyReleased,
        dpoOnUpstreamTags = \_ _ _ -> pure (),
        dpoOnCachedTags = \_ _ -> pure (),
        dpoOnUnreadable = \_ _ _ -> pure (),
        dpoOnWaiting = \_ _ -> pure (),
        dpoOnSkippedEbuilds = \_ -> pure (),
        dpoUnreadableLocalFails = True,
        dpoFetchGoMod = fetchGo,
        dpoFetchNpmEngines = fetchNpm,
        dpoFetchBunEngines = fetchBun,
        dpoFetchCargoToml = fetchCargo,
        dpoFetchRustToolchain = \_ _ _ _ _ -> pure FileMissing,
        dpoFetchSbclVersion = \_ _ _ _ -> pure (FileFailed "sbcl.version unused"),
        dpoGoCeilingsCache = goCache,
        dpoNodeCeilingsCache = nodeCache,
        dpoBunCeilingsCache = bunCache,
        dpoRustCeilingsCache = rustCache,
        dpoSbclCeilingsCache = sbclCache,
        dpoOverlayRoot = mOverlay,
        dpoReadEbuildRule = everyArchitectureStays,
        dpoFetchFile = \_ _ _ _ -> pure FileMissing,
        dpoProbeUvSync = \_ _ _ _ _ -> pure (Left "uv sync probe unused")
      }

unusedGoMod :: GoModKey -> IO UpstreamFile
unusedGoMod _ = pure (FileFailed "go.mod unused")

unusedNpm :: T.Text -> T.Text -> IO (Either T.Text NpmEngines)
unusedNpm _ _ = pure (Left "npm engines unused")

unusedBun :: T.Text -> T.Text -> T.Text -> T.Text -> IO (Either T.Text (Requirement BunProbe))
unusedBun _ _ _ _ = pure (Left "bun engines unused")

unusedCargo ::
  T.Text ->
  T.Text ->
  T.Text ->
  T.Text ->
  Maybe FilePath ->
  IO UpstreamFile
unusedCargo _ _ _ _ _ = pure (FileFailed "cargo toml unused")

unusedFetch :: UpdateSource -> IO (Either T.Text EbuildVersion)
unusedFetch _ = pure (Left "provider latest unused")

listFixed :: [T.Text] -> UpdateSource -> IO (Either T.Text [EbuildVersion])
listFixed vers _ = pure (Right (map parseEbuildVersion vers))

isOutdated :: UpdateStatus -> Bool
isOutdated (Outdated _) = True
isOutdated _ = False

disabledCache :: IO CheckCacheHandle
disabledCache = fst <$> openCheckCache CacheDisabled False "/tmp"

------------------------------------------------------------------------
-- checkPackage (GitMvAndManifest / resolveSource path)
------------------------------------------------------------------------

-- Uses real hardcoded keys so resolveSource + checkPackage run product code.
testCheckPackageOutdated :: IO ()
testCheckPackageOutdated = do
  let e = entry "dev-lang" "deno-bin" "0.1.0"
      fetch _ = pure (Right (parseEbuildVersion "0.2.0"))
  cache <- disabledCache
  report <- withEbuildOf e "-* ~amd64 ~arm64" $ \ebuild -> checkPackage everyArchitectureStays (fetching fetch) cache ebuild []
  case reportStatus report of
    Outdated [OutdatedLine {olFrom = from, olTo = to}] -> do
      assertEq "from" (parseEbuildVersion "0.1.0") from
      assertEq "to" (parseEbuildVersion "0.2.0") to
    other -> assertFailure $ "expected Outdated, got " <> show other

testCheckPackageOk :: IO ()
testCheckPackageOk = do
  let e = entry "dev-lang" "deno-bin" "1.0.0"
      fetch _ = pure (Right (parseEbuildVersion "1.0.0"))
  cache <- disabledCache
  report <- withEbuildOf e "-* ~amd64 ~arm64" $ \ebuild -> checkPackage everyArchitectureStays (fetching fetch) cache ebuild []
  case reportStatus report of
    Ok v -> assertEq "ok" (parseEbuildVersion "1.0.0") v
    other -> assertFailure $ "expected Ok, got " <> show other

testCheckPackageAhead :: IO ()
testCheckPackageAhead = do
  let e = entry "dev-lang" "bun-bin" "2.0.0"
      fetch _ = pure (Right (parseEbuildVersion "1.5.0"))
  cache <- disabledCache
  report <- checkPackage everyArchitectureStays (fetching fetch) cache e []
  case reportStatus report of
    Ahead local remote -> do
      assertEq "local" (parseEbuildVersion "2.0.0") local
      assertEq "remote" (parseEbuildVersion "1.5.0") remote
    other -> assertFailure $ "expected Ahead, got " <> show other

-- | How @update@ skips bun-bin 1.5.0 while upstream has this version.
planBunBinAt150 :: T.Text -> IO PackagePlanResult
planBunBinAt150 latest = do
  ops <- mkDepsPlanOps (listFixed []) unusedGoMod unusedNpm unusedBun unusedCargo Nothing
  cache <- disabledCache
  let env = mkRalphPlanEnv (\_ -> pure (Right (parseEbuildVersion latest))) ops cache [bunBinPackageKey]
  withEbuildOf (entry "dev-lang" "bun-bin" "1.5.0") "~amd64 ~arm64" (planPackage env Map.empty)

testPlanNotRenamed :: IO ()
testPlanNotRenamed = do
  assertEq "ahead" (PlanSoftSkip bunBinPackageKey "local version is ahead of upstream (1.5.0 > 1.4.4)") =<< planBunBinAt150 "1.4.4"
  assertEq "equal" (PlanSoftSkip bunBinPackageKey "already at latest upstream version") =<< planBunBinAt150 "1.5.0"

testCheckPackageFetchError :: IO ()
testCheckPackageFetchError = do
  let e = entry "dev-lang" "deno-bin" "1.0.0"
      fetch _ = pure (Left "network down")
  cache <- disabledCache
  report <- checkPackage everyArchitectureStays fetch cache e []
  case reportStatus report of
    FetchError msg -> assertTrue "error text" ("network down" `T.isInfixOf` msg)
    other -> assertFailure $ "expected FetchError, got " <> show other

testCheckPackageQlotOutdated :: IO ()
testCheckPackageQlotOutdated = do
  let e = entry "dev-lisp" "qlot" "1.8.4"
      fetch src = case src of
        GitHub "fukamachi" "qlot" "" ->
          pure (Right (parseEbuildVersion "1.8.5"))
        _ -> pure (Left "unexpected qlot source")
  cache <- disabledCache
  report <- withEbuildOf e "~amd64" $ \ebuild -> checkPackage everyArchitectureStays (fetching fetch) cache ebuild []
  case reportStatus report of
    Outdated [OutdatedLine {olFrom = from, olTo = to}] -> do
      assertEq "from" (parseEbuildVersion "1.8.4") from
      assertEq "to" (parseEbuildVersion "1.8.5") to
    other -> assertFailure $ "expected qlot Outdated, got " <> show other

testCheckPackageUnconfigured :: IO ()
testCheckPackageUnconfigured = do
  let e = entry "dev-lang" "haskell" "9.6.1"
      fetch _ = pure (Left "should not be called")
  cache <- disabledCache
  report <- checkPackage everyArchitectureStays fetch cache e []
  assertEq "unconfigured" Unconfigured (reportStatus report)

------------------------------------------------------------------------
-- checkPackageDeps
------------------------------------------------------------------------

testCheckPackageDepsGoOutdated :: IO ()
testCheckPackageDepsGoOutdated = do
  ops <-
    mkDepsPlanOps
      (listFixed ["0.84.0", "0.82.0"])
      ( \key ->
          pure $
            FileBody $
              case gmkTag key of
                "v0.82.0" -> "module x\ngo 1.26.3\n"
                "v0.84.0" -> "module x\ngo 1.26.5\n"
                _ -> "module x\n"
      )
      unusedNpm
      unusedBun
      unusedCargo
      Nothing
  let e = entry "dev-util" "beads" "0.80.0"
      locals =
        [ Ebuild "dev-util" "beads" "0.80.0" (pePath e)
        ]
      src = GitHub "gastownhall" "beads" "v"
  cache <- disabledCache
  report <-
    checkPackageDeps noopMultiHandle (fetching unusedFetch) ops cache e locals src (Go Nothing) Set.empty
  assertTrue "outdated gaps" (isOutdated (reportStatus report))
  assertEq "key" (PackageKey "dev-util/beads") (reportKey report)

testCheckPackageDepsSbclOutdated :: IO ()
testCheckPackageDepsSbclOutdated = do
  base <-
    mkDepsPlanOps
      (listFixed ["0.18.0", "0.17.2"])
      unusedGoMod
      unusedNpm
      unusedBun
      unusedCargo
      Nothing
  let ops =
        base
          { dpoFetchSbclVersion = \_ _ _ pv ->
              pure $
                FileBody $
                  case pv of
                    "0.17.2" -> "2.6.4\n"
                    "0.18.0" -> "2.6.4\n"
                    _ -> "not-a-version\n"
          }
      e = entry "dev-util" "autolith" "0.17.2"
      locals =
        [ Ebuild "dev-util" "autolith" "0.17.2" (pePath e)
        ]
      src = GitHub "luciusmagn" "autolith" "v"
  cache <- disabledCache
  report <-
    checkPackageDeps noopMultiHandle (fetching unusedFetch) ops cache e locals src Sbcl Set.empty
  case reportStatus report of
    Outdated lines_ -> do
      let gaps = [ol | ol@OutdatedLine {} <- lines_]
      assertTrue "has gaps" (not (null gaps))
      assertTrue
        "sbcl label"
        (any (maybe False ("dev-lisp/sbcl" `T.isInfixOf`)) [label | OutdatedLine {olLabel = label} <- lines_])
      assertTrue
        "targets 0.18.0"
        (parseEbuildVersion "0.18.0" `elem` [to | OutdatedLine {olTo = to} <- lines_])
    other -> assertFailure $ "expected Outdated, got " <> show other

testCheckPackageDepsPlanFail :: IO ()
testCheckPackageDepsPlanFail = do
  ops <-
    mkDepsPlanOps
      (\_ -> pure (Left "registry unreachable"))
      unusedGoMod
      unusedNpm
      unusedBun
      unusedCargo
      Nothing
  let e = entry "dev-util" "openspec" "0.1.0"
      locals = [Ebuild "dev-util" "openspec" "0.1.0" (pePath e)]
      src = Npm "@fission-ai/openspec"
  cache <- disabledCache
  report <-
    checkPackageDeps noopMultiHandle (fetching unusedFetch) ops cache e locals src NpmEco Set.empty
  case reportStatus report of
    FetchError msg ->
      assertTrue
        "list failure surfaced"
        ("list versions failed" `T.isInfixOf` msg || "registry unreachable" `T.isInfixOf` msg)
    other -> assertFailure $ "expected FetchError, got " <> show other

------------------------------------------------------------------------
-- planDepsPackageWithProgress per ecosystem
------------------------------------------------------------------------

testPlanGoSuccess :: IO ()
testPlanGoSuccess = do
  ops <-
    mkDepsPlanOps
      (listFixed ["0.84.0", "0.82.0"])
      ( \key ->
          pure $
            FileBody $
              case gmkTag key of
                "v0.82.0" -> "module x\ngo 1.26.3\n"
                "v0.84.0" -> "module x\ngo 1.26.5\n"
                _ -> "module x\n"
      )
      unusedNpm
      unusedBun
      unusedCargo
      Nothing
  plan <-
    assertRight "go plan"
      =<< planDepsPackageWithProgress
        ops
        noopPlanProgress
        (Go Nothing)
        (GitHub "o" "r" "v")
        [parseEbuildVersion "0.80.0"]
  assertEq "unique count" 2 (length (glpUniquePVs plan))
  assertTrue "has 0.82" (parseEbuildVersion "0.82.0" `elem` glpUniquePVs plan)
  assertTrue "has 0.84" (parseEbuildVersion "0.84.0" `elem` glpUniquePVs plan)
  assertEq "atom" "dev-lang/go" (glpRuntimeAtom plan)

testPlanNpmSuccess :: IO ()
testPlanNpmSuccess = do
  ops <-
    mkDepsPlanOps
      (listFixed ["2.0.0", "1.0.0"])
      unusedGoMod
      ( \_pkg pv ->
          pure $
            Right $
              EnginesMinimum $
                case pv of
                  "1.0.0" -> "20.0.0"
                  "2.0.0" -> "22.0.0"
                  _ -> "18.0.0"
      )
      unusedBun
      unusedCargo
      Nothing
  plan <-
    assertRight "npm plan"
      =<< planDepsPackageWithProgress
        ops
        noopPlanProgress
        NpmEco
        (Npm "@scope/pkg")
        [parseEbuildVersion "1.0.0"]
  assertTrue "planned non-empty" (not (null (glpUniquePVs plan)))
  assertEq "nodejs atom" "net-libs/nodejs" (glpRuntimeAtom plan)

testPlanBunSuccess :: IO ()
testPlanBunSuccess = do
  ops <-
    mkDepsPlanOps
      (listFixed ["1.5.0", "1.0.0"])
      unusedGoMod
      unusedNpm
      ( \_o _r _p pv ->
          pure $
            Right $
              Readable $
                minimumBunProbe $
                  case pv of
                    "1.0.0" -> "1.1.0"
                    "1.5.0" -> "1.2.0"
                    _ -> "1.0.0"
      )
      unusedCargo
      (Just "/tmp/fake-overlay") -- required; ceilings pre-cached so not scanned
  plan <-
    assertRight "bun plan"
      =<< planDepsPackageWithProgress
        ops
        noopPlanProgress
        Bun
        (GitHub "subsy" "ralph-tui" "v")
        [parseEbuildVersion "1.0.0"]
  assertTrue "planned non-empty" (not (null (glpUniquePVs plan)))
  assertEq "bun atom" "dev-lang/bun-bin" (glpRuntimeAtom plan)

testPlanCargoSuccess :: IO ()
testPlanCargoSuccess = do
  ops <-
    mkDepsPlanOps
      (listFixed ["0.50.0", "0.40.0"])
      unusedGoMod
      unusedNpm
      unusedBun
      ( \_o _r _p pv mSub ->
          pure $
            case (pv, mSub) of
              ("0.40.0", Nothing) ->
                FileBody " [package]\nrust-version = \"1.80.0\"\n"
              ("0.50.0", Nothing) ->
                FileBody " [package]\nrust-version = \"1.85.0\"\n"
              _ -> FileMissing
      )
      Nothing
  plan <-
    assertRight "cargo plan"
      =<< planDepsPackageWithProgress
        ops
        noopPlanProgress
        (Cargo Nothing Nothing CargoGitTag)
        (GitHub "jdx" "hk" "v")
        [parseEbuildVersion "0.40.0"]
  assertTrue "planned non-empty" (not (null (glpUniquePVs plan)))
  assertEq "rust atom" "dev-lang/rust|rust-bin" (glpRuntimeAtom plan)

testPlanCargoNamespacedFeatures :: IO ()
testPlanCargoNamespacedFeatures = do
  ops <-
    mkDepsPlanOps
      (listFixed ["0.50.0"])
      unusedGoMod
      unusedNpm
      unusedBun
      ( \_o _r _p pv mSub ->
          pure $
            case (pv, mSub) of
              ("0.50.0", Nothing) ->
                FileBody $
                  T.unlines
                    [ "[package]",
                      "name = \"mise\"",
                      "rust-version = \"1.85\"",
                      "[dependencies]",
                      "vfox = { path = \"crates/vfox\", default-features = false }",
                      "[features]",
                      "default = [\"vfox/vendored-lua\"]"
                    ]
              ("0.50.0", Just "crates/vfox") ->
                FileBody $
                  T.unlines
                    [ "[package]",
                      "name = \"vfox\"",
                      "rust-version = \"1.85\"",
                      "[features]",
                      "vendored-lua = [\"mlua/vendored\"]"
                    ]
              ("0.40.0", Nothing) -> FileBody "[package]\nname = \"mise\"\nrust-version = \"1.85\"\n"
              _ -> FileMissing
      )
      Nothing
  plan <-
    assertRight "cargo namespaced plan"
      =<< planDepsPackageWithProgress
        ops
        noopPlanProgress
        (Cargo Nothing Nothing CargoGitTag)
        (GitHub "jdx" "mise" "v")
        [parseEbuildVersion "0.40.0"]
  assertTrue
    "mise-style features still plan"
    (parseEbuildVersion "0.50.0" `elem` glpUniquePVs plan)

testPlanCargoIncompleteSkipped :: IO ()
testPlanCargoIncompleteSkipped = do
  ops <-
    mkDepsPlanOps
      (listFixed ["0.50.0", "0.40.0"])
      unusedGoMod
      unusedNpm
      unusedBun
      ( \_o _r _p pv mSub ->
          pure $
            case (pv, mSub) of
              ("0.50.0", Nothing) ->
                FileBody
                  "[package]\nname = \"p\"\nrust-version = \"1.80\"\n[dependencies]\ngone = { path = \"gone\" }\n"
              ("0.40.0", Nothing) ->
                FileBody "[package]\nname = \"p\"\nrust-version = \"1.85.0\"\n"
              _ -> FileMissing
      )
      Nothing
  plan <-
    assertRight "cargo incomplete skip"
      =<< planDepsPackageWithProgress
        ops
        noopPlanProgress
        (Cargo Nothing Nothing CargoGitTag)
        (GitHub "jdx" "hk" "v")
        [parseEbuildVersion "0.40.0"]
  assertTrue
    "older complete selected"
    (parseEbuildVersion "0.40.0" `elem` glpUniquePVs plan)
  assertTrue
    "incomplete newest not selected"
    (parseEbuildVersion "0.50.0" `notElem` glpUniquePVs plan)
  assertTrue
    "no 0.0.0 lane req"
    (not (any (\lt -> ltGoReq lt == Just "0.0.0") (glpLanes plan)))

testPlanCargoCompleteAbsence :: IO ()
testPlanCargoCompleteAbsence = do
  ops <-
    mkDepsPlanOps
      (listFixed ["0.50.0"])
      unusedGoMod
      unusedNpm
      unusedBun
      ( \_o _r _p pv mSub ->
          pure $
            case (pv, mSub) of
              ("0.50.0", Nothing) ->
                FileBody "[package]\nname = \"p\"\nversion = \"0.50.0\"\n"
              _ -> FileMissing
      )
      Nothing
  plan <-
    assertRight "cargo complete absence"
      =<< planDepsPackageWithProgress
        ops
        noopPlanProgress
        (Cargo Nothing Nothing CargoGitTag)
        (GitHub "jdx" "hk" "v")
        [parseEbuildVersion "0.40.0"]
  assertTrue
    "selects complete empty"
    (parseEbuildVersion "0.50.0" `elem` glpUniquePVs plan)
  assertTrue
    "selection-only 0.0.0"
    (any (\lt -> ltGoReq lt == Just "0.0.0") (glpLanes plan))
  case glpDirectTagFloors plan of
    (s : _) -> assertEq "stored absence" Nothing (ctfsFloor s)
    [] -> assertFailure "expected snapshot for selected PV"

testPlanCargoParseFails :: IO ()
testPlanCargoParseFails = do
  ops <-
    mkDepsPlanOps
      (listFixed ["0.50.0", "0.40.0"])
      unusedGoMod
      unusedNpm
      unusedBun
      ( \_o _r _p _pv mSub ->
          pure $
            case mSub of
              Nothing -> FileBody "[[[ not toml"
              _ -> FileMissing
      )
      Nothing
  err <-
    assertLeftPlan
      =<< planDepsPackageWithProgress
        ops
        noopPlanProgress
        (Cargo Nothing Nothing CargoGitTag)
        (GitHub "jdx" "hk" "v")
        [parseEbuildVersion "0.40.0"]
  case err of
    PlanProbeFailed msg ->
      assertTrue "malformed fails" ("malformed" `T.isInfixOf` msg)
    other -> assertFailure $ "expected PlanProbeFailed, got " <> show other
  opsHttp <-
    mkDepsPlanOps
      (listFixed ["0.50.0"])
      unusedGoMod
      unusedNpm
      unusedBun
      (\_o _r _p _pv _m -> pure (FileFailed "HTTP 500 from origin"))
      Nothing
  errHttp <-
    assertLeftPlan
      =<< planDepsPackageWithProgress
        opsHttp
        noopPlanProgress
        (Cargo Nothing Nothing CargoGitTag)
        (GitHub "jdx" "hk" "v")
        [parseEbuildVersion "0.40.0"]
  case errHttp of
    PlanProbeFailed msg ->
      assertTrue "HTTP fails package" ("HTTP 500" `T.isInfixOf` msg)
    other -> assertFailure $ "expected PlanProbeFailed, got " <> show other

testPlanGoWrongSource :: IO ()
testPlanGoWrongSource = do
  ops <-
    mkDepsPlanOps (listFixed []) unusedGoMod unusedNpm unusedBun unusedCargo Nothing
  err <-
    assertLeftPlan
      =<< planDepsPackageWithProgress
        ops
        noopPlanProgress
        (Go Nothing)
        (Npm "not-github")
        [parseEbuildVersion "1.0.0"]
  assertTrue
    "go needs github"
    ("GitHub" `T.isInfixOf` planErrorMessage err)

testPlanNpmWrongSource :: IO ()
testPlanNpmWrongSource = do
  ops <-
    mkDepsPlanOps (listFixed []) unusedGoMod unusedNpm unusedBun unusedCargo Nothing
  err <-
    assertLeftPlan
      =<< planDepsPackageWithProgress
        ops
        noopPlanProgress
        NpmEco
        (GitHub "o" "r" "v")
        [parseEbuildVersion "1.0.0"]
  assertTrue
    "npm needs Npm source"
    ("Npm" `T.isInfixOf` planErrorMessage err)

testPlanBunMissingOverlay :: IO ()
testPlanBunMissingOverlay = do
  ops <-
    mkDepsPlanOps (listFixed ["1.0.0"]) unusedGoMod unusedNpm unusedBun unusedCargo Nothing
  err <-
    assertLeftPlan
      =<< planDepsPackageWithProgress
        ops
        noopPlanProgress
        Bun
        (GitHub "o" "r" "v")
        [parseEbuildVersion "0.9.0"]
  assertTrue
    "overlay required"
    ("overlay path required" `T.isInfixOf` planErrorMessage err)

-- | The operator can repair an ebuild in the overlay, so it is not left out.
testPlanBunUnreadableOverlay :: IO ()
testPlanBunUnreadableOverlay = withSystemTempDirectory "om-bun-unreadable-" $ \overlay -> do
  let pkgDir = overlay </> "dev-lang" </> "bun-bin"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile (pkgDir </> "bun-bin-1.2.0.ebuild") "EAPI=8\nSLOT=\"0\"\nKEYWORDS=\"~amd64\"${EXTRA}\n"
  ops <-
    mkDepsPlanOps (listFixed ["1.0.0"]) unusedGoMod unusedNpm unusedBun unusedCargo (Just overlay)
  noCeilings <- newMVar Nothing
  err <-
    assertLeftPlan
      =<< planDepsPackageWithProgress
        ops {dpoBunCeilingsCache = noCeilings}
        noopPlanProgress
        Bun
        (GitHub "o" "r" "v")
        [parseEbuildVersion "0.9.0"]
  assertTrue
    (T.unpack (planErrorMessage err))
    ("dev-lang/bun-bin-1.2.0.ebuild:3: cannot read KEYWORDS: text after the closing quote" `T.isInfixOf` planErrorMessage err)

testPlanCargoWrongSource :: IO ()
testPlanCargoWrongSource = do
  ops <-
    mkDepsPlanOps (listFixed []) unusedGoMod unusedNpm unusedBun unusedCargo Nothing
  err <-
    assertLeftPlan
      =<< planDepsPackageWithProgress
        ops
        noopPlanProgress
        (Cargo Nothing Nothing CargoGitTag)
        (Http "https://example.com" Nothing)
        [parseEbuildVersion "1.0.0"]
  assertTrue
    "cargo needs github"
    ("GitHub" `T.isInfixOf` planErrorMessage err)

testPlanNoNonLiveLocal :: IO ()
testPlanNoNonLiveLocal = do
  ops <-
    mkDepsPlanOps
      (listFixed ["1.0.0"])
      unusedGoMod
      unusedNpm
      unusedBun
      unusedCargo
      Nothing
  err <-
    assertLeftPlan
      =<< planDepsPackageWithProgress
        ops
        noopPlanProgress
        (Go Nothing)
        (GitHub "o" "r" "v")
        []
  assertEq "empty locals" PlanNoNonLiveLocal err

testPlanListVersionsFailed :: IO ()
testPlanListVersionsFailed = do
  ops <-
    mkDepsPlanOps
      (\_ -> pure (Left "github 502"))
      unusedGoMod
      unusedNpm
      unusedBun
      unusedCargo
      Nothing
  err <-
    assertLeftPlan
      =<< planDepsPackageWithProgress
        ops
        noopPlanProgress
        (Go Nothing)
        (GitHub "o" "r" "v")
        [parseEbuildVersion "1.0.0"]
  case err of
    PlanListVersionsFailed msg ->
      assertTrue "list err" ("502" `T.isInfixOf` msg)
    other -> assertFailure $ "expected PlanListVersionsFailed, got " <> show other

testPlanZeroPlannedPVs :: IO ()
testPlanZeroPlannedPVs = do
  -- All candidates require go above every ceiling → no lane targets.
  ops <-
    mkDepsPlanOps
      (listFixed ["9.0.0"])
      (\_ -> pure (FileBody "module x\ngo 1.99.0\n"))
      unusedNpm
      unusedBun
      unusedCargo
      Nothing
  err <-
    assertLeftPlan
      =<< planDepsPackageWithProgress
        ops
        noopPlanProgress
        (Go Nothing)
        (GitHub "o" "r" "v")
        [parseEbuildVersion "1.0.0"]
  assertEq "zero planned" PlanZeroPlannedPVs err

testPlanNpmProbeFailed :: IO ()
testPlanNpmProbeFailed = do
  ops <-
    mkDepsPlanOps
      (listFixed ["2.0.0", "1.0.0"])
      unusedGoMod
      (\_ _ -> pure (Left "engines.node missing"))
      unusedBun
      unusedCargo
      Nothing
  err <-
    assertLeftPlan
      =<< planDepsPackageWithProgress
        ops
        noopPlanProgress
        NpmEco
        (Npm "@scope/pkg")
        [parseEbuildVersion "1.0.0"]
  case err of
    PlanProbeFailed msg ->
      assertTrue "probe err" ("engines.node" `T.isInfixOf` msg)
    other -> assertFailure $ "expected PlanProbeFailed, got " <> show other

testPlanNpmAbsentEnginesUsesDonor :: IO ()
testPlanNpmAbsentEnginesUsesDonor = do
  let donor =
        T.unlines
          [ "EAPI=8",
            "inherit npm",
            "BDEPEND=\">=net-libs/nodejs-22[npm]\""
          ]
  ops <-
    mkDepsPlanOps
      (listFixed ["2.0.0", "1.0.0"])
      unusedGoMod
      (\_ _ -> pure (Right EnginesOmitted))
      unusedBun
      unusedCargo
      Nothing
  plan <-
    assertRight "donor plan"
      =<< planDepsPackageWithProgressDonor
        ops
        noopPlanProgress
        NpmEco
        (Npm "@scope/pkg")
        [parseEbuildVersion "1.0.0"]
        []
        (Just donor)
  let reqs =
        [ req
        | lane <- glpLanes plan,
          ltPackagePV lane == Just (parseEbuildVersion "2.0.0"),
          Just req <- [ltGoReq lane]
        ]
  assertTrue "planned some lane" (not (null reqs))
  assertTrue "planned node requirement is donor" (all (== "22") reqs)
  fixed <- assertRight "rewrite" (ensureNodejsBdepend "22" donor)
  assertEq "atom kept" (Right True) (nodejsBdependMatches "22" fixed)
  assertEq
    "single [npm]"
    1
    (T.count "[npm]" fixed)
  err <-
    assertLeftPlan
      =<< planDepsPackageWithProgressDonor
        ops
        noopPlanProgress
        NpmEco
        (Npm "@scope/pkg")
        [parseEbuildVersion "1.0.0"]
        []
        (Just "DESCRIPTION=\"no nodejs\"\n")
  case err of
    PlanProbeFailed msg ->
      assertTrue "missing atom named" ("net-libs/nodejs" `T.isInfixOf` msg)
    other -> assertFailure $ "expected PlanProbeFailed, got " <> show other

testReadNpmDonorHighest :: IO ()
testReadNpmDonorHighest =
  withSystemTempDirectory "npm-donor" $ \dir -> do
    let writeBody name = TIO.writeFile (dir </> name)
    writeBody "pkg-1.0.0.ebuild" "BDEPEND=\">=net-libs/nodejs-18[npm]\""
    writeBody "pkg-1.13.0.ebuild" "BDEPEND=\">=net-libs/nodejs-22[npm]\""
    writeBody "pkg-9999.ebuild" "BDEPEND=\">=net-libs/nodejs-99[npm]\""
    let mk ver name =
          Ebuild "dev-util" "pkg" ver (dir </> name)
    got <-
      assertRight "highest"
        =<< readNpmDonorBody
          [ mk "1.0.0" "pkg-1.0.0.ebuild",
            mk "9999" "pkg-9999.ebuild",
            mk "1.13.0" "pkg-1.13.0.ebuild"
          ]
          TIO.readFile
    assertEq
      "donor is 1.13.0"
      (Just "BDEPEND=\">=net-libs/nodejs-22[npm]\"")
      got

assertLeftPlan :: Either PlanError a -> IO PlanError
assertLeftPlan = \case
  Left e -> pure e
  Right _ -> assertFailure "expected Left PlanError, got Right"

------------------------------------------------------------------------
-- Net jobs bound check and plan fan-out
------------------------------------------------------------------------

-- | Three GitMv packages with GitHub sources; no deps planning is involved.
netJobsEbuilds :: [Ebuild]
netJobsEbuilds =
  [ Ebuild "dev-lang" "deno-bin" "0.1.0" "/tmp/deno-bin-0.1.0.ebuild",
    Ebuild "dev-lang" "bun-bin" "0.1.0" "/tmp/bun-bin-0.1.0.ebuild",
    Ebuild "dev-lisp" "qlot" "0.1.0" "/tmp/qlot-0.1.0.ebuild"
  ]

trivialDepsOps :: IO DepsPlanOps
trivialDepsOps =
  mkDepsPlanOps (\_ -> pure (Right [])) (\_ -> pure (FileFailed "unused")) (\_ _ -> pure (Left "unused")) unusedBun unusedCargo Nothing

testNetJobsBoundChecks :: IO ()
testNetJobsBoundChecks = do
  ops <- trivialDepsOps
  cache <- disabledCache
  let peakFor netJobs = do
        ref <- newIORef (0, 0)
        reports <- checkOverlayWithDepsPlan netJobs noopMultiHandle (fetching (peakFetcher ref)) ops cache netJobsEbuilds
        (_, peak) <- readIORef ref
        pure (length reports, peak)
  assertEq "net jobs 1 never overlaps checks" (3, 1) =<< peakFor 1
  assertEq "net jobs 2 admits two checks" (3, 2) =<< peakFor 2

testCheckSlotWaitKindNet :: IO ()
testCheckSlotWaitKindNet = do
  ops <- trivialDepsOps
  cache <- disabledCache
  ref <- newIORef (0, 0)
  (_, evs) <- withRecorded $ \m ->
    void $ checkOverlayWithDepsPlan 2 noopMultiHandle {mhMetrics = m} (fetching (peakFetcher ref)) ops cache netJobsEbuilds
  let waits = [attrs | (_, _, "slot.wait", attrs) <- spanStarts evs]
  assertEq "one wait per package" 3 (length waits)
  assertTrue
    "every check wait is kind net with capacity 2"
    (all (\a -> KM.lookup "kind" a == Just (String "net") && KM.lookup "capacity" a == Just (Number 2)) waits)

testNetJobsBoundPlan :: IO ()
testNetJobsBoundPlan = do
  ops <- trivialDepsOps
  cache <- disabledCache
  hold <- mkLogHold
  pcfg <- mkProgressConfig False ColorOff hold (LogAction (\_ -> pure ()))
  let entries =
        [ PackageEntry (mkPackageKey (ebuildCategory e) (ebuildPackage e)) (ebuildPackage e) (parseEbuildVersion "0.1.0") (ebuildPath e)
        | e <- netJobsEbuilds
        ]
      byPkg = groupByPackage netJobsEbuilds
      planWith netJobs = do
        ref <- newIORef (0, 0)
        (results, evs) <- withRecorded $ \m ->
          planPackages pcfg {pcMetrics = m} (fetching (peakFetcher ref)) ops cache netJobs withNewTreeLock entries byPkg
        (_, peak) <- readIORef ref
        pure (length results, peak, [attrs | (_, _, "slot.wait", attrs) <- spanStarts evs])
  (planned1, peak1, waits1) <- planWith 1
  assertEq "net jobs 1 plans all packages" 3 planned1
  assertEq "net jobs 1 plans one package at a time" 1 peak1
  assertTrue "plan waits are kind net" (all (\a -> KM.lookup "kind" a == Just (String "net")) waits1)
  (planned3, peak3, _) <- planWith 3
  assertEq "net jobs 3 plans all packages" 3 planned3
  assertEq "net jobs 3 plans all three at once" 3 peak3

------------------------------------------------------------------------
-- Integration: multi-package overlay check
------------------------------------------------------------------------

testUnlistableDirectory :: IO ()
testUnlistableDirectory =
  withSystemTempDirectory "om-unlistable-" $ \gentoo -> do
    let goDir = gentoo </> "dev-lang" </> "go"
    createDirectoryIfMissing True goDir
    setPermissions goDir (setOwnerSearchable True emptyPermissions)
    ops <-
      mkDepsPlanOps
        (\_ -> pure (Right [parseEbuildVersion "0.2.0", parseEbuildVersion "0.1.0"]))
        unusedGoMod
        (\_ pv -> pure (Right (EnginesMinimum (if pv == "0.2.0" then "22.0.0" else "20.0.0"))))
        unusedBun
        unusedCargo
        Nothing
    noCeilings <- newMVar Nothing
    cache <- disabledCache
    let ebuilds = [Ebuild "dev-util" "beads" "0.1.0" "/tmp/beads-0.1.0.ebuild", Ebuild "dev-util" "openspec" "0.1.0" "/tmp/openspec-0.1.0.ebuild"]
    reports <-
      checkOverlayWithDepsPlan 2 noopMultiHandle (fetching unusedFetch) ops {dpoGentooTree = gentoo, dpoGoCeilingsCache = noCeilings} cache ebuilds
        `finally` setPermissions goDir (setOwnerReadable True (setOwnerWritable True (setOwnerSearchable True emptyPermissions)))
    case [(reportKey r, reportStatus r) | r <- reports] of
      [(PackageKey "dev-util/beads", FetchError err), (PackageKey "dev-util/openspec", status)] -> do
        assertTrue (T.unpack err) (("cannot list directory " <> T.pack goDir <> ": ") `T.isInfixOf` err && "ermission denied" `T.isInfixOf` err)
        assertTrue (show status) (isOutdated status)
      other -> assertFailure (show other)

-- | An overlay with packages of every kind of check. Upstream has a newer Deno
-- and a newer openspec.
withMixedOverlay :: (FilePath -> [Ebuild] -> IO a) -> IO a
withMixedOverlay action =
  withSystemTempDirectory "om-unreadable-" $ \overlay -> do
    ebuilds <- forM
      [ ("dev-lang", "bun-bin", "1.1.0"),
        ("dev-lang", "deno-bin", "2.9.9"),
        ("dev-lisp", "qlot", "1.8.4"),
        ("dev-util", "claude-code-bin", "2.1.354"),
        ("dev-util", "openspec", "0.1.0"),
        ("dev-util", "ralph-tui", "1.0.0")
      ]
      $ \(cat, pn, pv) -> do
        let pkgDir = overlay </> T.unpack cat </> T.unpack pn
            file = pkgDir </> T.unpack (pn <> "-" <> pv <> ".ebuild")
        createDirectoryIfMissing True pkgDir
        TIO.writeFile file "EAPI=8\nSLOT=\"0\"\nKEYWORDS=\"~amd64 ~arm64\"\n"
        TIO.writeFile (pkgDir </> "Manifest") "DIST x 1\n"
        pure (Ebuild cat pn pv file)
    action overlay ebuilds

mixedOps :: FilePath -> IO DepsPlanOps
mixedOps overlay =
  liveBunOps
    overlay
    ( \src -> pure . Right . map parseEbuildVersion $ case src of
        Npm _ -> ["0.2.0", "0.1.0"]
        _ -> ["1.0.0"]
    )
    bunEnginesForDelta
    >>= \ops -> pure ops {dpoFetchNpmEngines = \_ pv -> pure (Right (EnginesMinimum (if pv == "0.2.0" then "22.0.0" else "20.0.0")))}

mixedFetch :: UpdateSource -> IO (Either T.Text EbuildVersion)
mixedFetch src = pure . Right . parseEbuildVersion $ case src of
  GitHub "oven-sh" _ _ -> "1.1.0"
  GitHub "denoland" _ _ -> "2.9.10"
  GitHub {} -> "1.8.4"
  _ -> "2.1.354"

checkMixed :: FilePath -> [Ebuild] -> IO [UpdateReport]
checkMixed overlay ebuilds = do
  ops <- mixedOps overlay
  cache <- disabledCache
  checkOverlayWithDepsPlan 2 noopMultiHandle (fetching mixedFetch) ops cache ebuilds

-- | Exactly these packages fail, each with an error that names the file once,
-- and the others are reported as without the damage.
assertOnlyFail :: [T.Text] -> FilePath -> [UpdateReport] -> [UpdateReport] -> IO ()
assertOnlyFail failing file intact reports = do
  let failed = [(packageKeyText (reportKey r), err) | r <- reports, FetchError err <- [reportStatus r]]
      others = filter ((`notElem` failing) . packageKeyText . reportKey)
  assertEq (file <> ": failed packages") failing (map fst failed)
  forM_ failed $ \(key, err) ->
    assertEq (T.unpack (key <> " names the file once: " <> err)) 1 (T.count (T.pack file) err)
  assertEq (file <> ": the other packages") (others intact) (others reports)

testNotUtf8 :: IO ()
testNotUtf8 =
  withMixedOverlay $ \overlay ebuilds -> do
    intact <- checkMixed overlay ebuilds
    assertEq "nothing fails before" [] [err | FetchError err <- map reportStatus intact]
    assertTrue "the others have something to report" (any (isOutdated . reportStatus) intact)
    forM_
      [ ("dev-util/openspec/openspec-0.1.0.ebuild", ["dev-util/openspec"]),
        ("dev-util/openspec/Manifest", ["dev-util/openspec"]),
        ("dev-lisp/qlot/qlot-1.8.4.ebuild", ["dev-lisp/qlot"]),
        ("dev-lisp/qlot/Manifest", ["dev-lisp/qlot"]),
        ("dev-util/claude-code-bin/claude-code-bin-2.1.354.ebuild", ["dev-util/claude-code-bin"]),
        ("dev-lang/bun-bin/bun-bin-1.1.0.ebuild", ["dev-lang/bun-bin", "dev-util/ralph-tui"])
      ]
      $ \(name, failing) -> do
        let file = overlay </> name
        body <- BSC.readFile file
        BSC.writeFile file (body <> "# \xff\n")
        assertOnlyFail failing file intact =<< checkMixed overlay ebuilds
        BSC.writeFile file body

testNoReadPermission :: IO ()
testNoReadPermission =
  withMixedOverlay $ \overlay ebuilds -> do
    intact <- checkMixed overlay ebuilds
    let file = overlay </> "dev-util" </> "openspec" </> "openspec-0.1.0.ebuild"
    assertOnlyFail ["dev-util/openspec"] file intact =<< withMode 0 file (checkMixed overlay ebuilds)

-- | It was still there when the overlay was listed.
testEbuildDisappears :: IO ()
testEbuildDisappears =
  withMixedOverlay $ \overlay ebuilds -> do
    intact <- checkMixed overlay ebuilds
    let file = overlay </> "dev-lisp" </> "qlot" </> "qlot-1.8.4.ebuild"
    removeFile file
    assertOnlyFail ["dev-lisp/qlot"] file intact =<< checkMixed overlay ebuilds

testUnreadableBunDirectory :: IO ()
testUnreadableBunDirectory =
  withMixedOverlay $ \overlay ebuilds -> do
    let dir = overlay </> "dev-lang" </> "bun-bin"
        others = [e | e <- ebuilds, ebuildPackage e /= "bun-bin"]
    intact <- checkMixed overlay others
    let fails = assertOnlyFail ["dev-util/ralph-tui"] dir intact
    forM_ [0, 0o644] $ \mode -> fails =<< withMode mode dir (checkMixed overlay others)
    renameDirectory dir (overlay </> "elsewhere")
    createDirectoryLink "gone" dir
    fails =<< checkMixed overlay others

testUnreadableNeedsNoGitHub :: IO ()
testUnreadableNeedsNoGitHub =
  withMixedOverlay $ \overlay ebuilds -> do
    BSC.writeFile (overlay </> "dev-lisp" </> "qlot" </> "qlot-1.8.4.ebuild") "# \xff\n"
    cache <- disabledCache
    let live mode names =
          needsLiveGitHubApi everyArchitectureStays mode cache overlay [e | e <- groupNewest ebuilds, pePN e `elem` names] (groupByPackage ebuilds)
    forM_ [LiveForOutdated, LiveForUpdate] $ \mode -> do
      assertEq (show mode <> ": the unreadable package") False =<< live mode ["qlot"]
      assertEq (show mode <> ": a readable one after it") True =<< live mode ["qlot", "ralph-tui"]

testOtherErrorEndsCheck :: IO ()
testOtherErrorEndsCheck =
  withMixedOverlay $ \overlay ebuilds -> do
    ops <- mixedOps overlay
    cache <- disabledCache
    let diskFull = userError "disk full"
    result <- try (checkOverlayWithDepsPlan 2 noopMultiHandle (\_ -> throwIO diskFull) ops cache ebuilds)
    assertEq "the command ends with the error" (Left diskFull) result

testCheckOverlayWithDepsPlanMulti :: IO ()
testCheckOverlayWithDepsPlanMulti = withEbuildOf (entry "dev-lang" "deno-bin" "0.1.0") "-* ~amd64 ~arm64" $ \deno -> do
  ops <-
    mkDepsPlanOps
      ( \src -> pure $ case src of
          GitHub "gastownhall" "beads" _ ->
            Right
              [ parseEbuildVersion "0.84.0",
                parseEbuildVersion "0.82.0"
              ]
          Npm "@fission-ai/openspec" ->
            Right
              [ parseEbuildVersion "0.2.0",
                parseEbuildVersion "0.1.0"
              ]
          _ -> Right []
      )
      ( \key ->
          pure $
            FileBody $
              case gmkTag key of
                "v0.82.0" -> "module x\ngo 1.26.3\n"
                "v0.84.0" -> "module x\ngo 1.26.5\n"
                _ -> "module x\ngo 1.26.3\n"
      )
      ( \_pkg pv ->
          pure $
            Right $
              EnginesMinimum $
                case pv of
                  "0.1.0" -> "20.0.0"
                  "0.2.0" -> "22.0.0"
                  _ -> "20.0.0"
      )
      unusedBun
      unusedCargo
      Nothing
  let fetch src = pure $ case src of
        GitHub "denoland" "deno" _ ->
          Right (parseEbuildVersion "0.5.0")
        _ -> Left "unexpected fetch source"
      ebuilds =
        [ -- GitMv: outdated via checkPackage
          Ebuild
            "dev-lang"
            "deno-bin"
            "0.1.0"
            (pePath deno),
          -- DepsAndAssets Go: plan gaps
          Ebuild
            "dev-util"
            "beads"
            "0.80.0"
            "/tmp/beads-0.80.0.ebuild",
          -- DepsAndAssets Npm: plan gaps
          Ebuild
            "dev-util"
            "openspec"
            "0.1.0"
            "/tmp/openspec-0.1.0.ebuild",
          -- Unconfigured (no policy)
          Ebuild
            "dev-lang"
            "haskell"
            "9.6.1"
            "/tmp/haskell-9.6.1.ebuild"
        ]
  cache <- disabledCache
  reports <-
    checkOverlayWithDepsPlan 2 noopMultiHandle (fetching fetch) ops cache ebuilds
  let statuses = map reportStatus reports
  assertEq "four packages" 4 (length reports)
  assertTrue "has outdated" (any isOutdated statuses)
  assertTrue "has unconfigured" (Unconfigured `elem` statuses)
  -- At least one deps package reported outdated gaps.
  assertTrue
    "beads or openspec outdated"
    ( any
        ( \r ->
            reportKey r
              `elem` [ PackageKey "dev-util/beads",
                       PackageKey "dev-util/openspec"
                     ]
              && isOutdated (reportStatus r)
        )
        reports
    )
  assertTrue
    "deno-bin outdated"
    ( any
        ( \r ->
            reportKey r == PackageKey "dev-lang/deno-bin"
              && isOutdated (reportStatus r)
        )
        reports
    )

------------------------------------------------------------------------
-- contentFix: same-PV content/Manifest fix → olAssetsReusable (all ecos)
------------------------------------------------------------------------

assertContentOnlyReusable :: String -> UpdateStatus -> IO ()
assertContentOnlyReusable label status =
  case status of
    Outdated lines_ -> do
      let gaps = [ol | ol@OutdatedLine {} <- lines_]
      assertEq (label <> " gap lines only") (length lines_) (length gaps)
      assertTrue (label <> " non-empty gaps") (not (null gaps))
      assertTrue
        (label <> " all content-only reusable")
        (and [reusable | OutdatedLine {olAssetsReusable = reusable} <- lines_])
    other ->
      assertFailure $ label <> ": expected Outdated reusable, got " <> show other

assertOkStatus :: String -> UpdateStatus -> IO ()
assertOkStatus label status =
  case status of
    Ok _ -> pure ()
    other -> assertFailure $ label <> ": expected Ok, got " <> show other

-- | Go: present PV with missing Manifest vendor DIST → content-only reusable; fix → Ok.
testContentFixGoReusable :: IO ()
testContentFixGoReusable =
  withSystemTempDirectory "mndz-cf-go-" $ \tmp -> do
    let pkgDir = tmp </> "dev-util" </> "crush"
        pn = "crush" :: T.Text
        ver = "0.84.0" :: T.Text
        ebuildPath = pkgDir </> "crush-0.84.0.ebuild"
        body =
          T.unlines
            [ "EAPI=8",
              "inherit go-module",
              "BDEPEND=\">=dev-lang/go-1.26.5:=\"",
              "KEYWORDS=\"~amd64 ~arm64\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/crush-${PV}/crush-${PV}-vendor.tar.xz\""
            ]
    createDirectoryIfMissing True pkgDir
    TIO.writeFile ebuildPath body
    -- Manifest without vendor DIST forces content fix on same PV.
    TIO.writeFile (pkgDir </> "Manifest") "DIST crush-0.84.0.tar.gz 1 SHA512 dead\n"
    ops <-
      mkDepsPlanOps
        (listFixed ["0.84.0"])
        (\_ -> pure (FileBody "module x\ngo 1.26.5\n"))
        unusedNpm
        unusedBun
        unusedCargo
        Nothing
    let e =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "crush",
              pePN = pn,
              peLocal = parseEbuildVersion ver,
              pePath = ebuildPath
            }
        locals = [Ebuild "dev-util" pn ver ebuildPath]
        src = GitHub "charmbracelet" "crush" "v"
    cache <- disabledCache
    report <-
      checkPackageDeps noopMultiHandle (fetching unusedFetch) ops cache e locals src (Go Nothing) Set.empty
    assertContentOnlyReusable "go content-fix" (reportStatus report)
    -- Complete Manifest + good BDEPEND → Ok
    TIO.writeFile
      (pkgDir </> "Manifest")
      "DIST crush-0.84.0-vendor.tar.xz 1 BLAKE2B aa SHA512 abcdef0123456789\n"
    reportOk <-
      checkPackageDeps noopMultiHandle (fetching unusedFetch) ops cache e locals src (Go Nothing) Set.empty
    assertOkStatus "go content ok" (reportStatus reportOk)

-- | Npm: wrong nodejs BDEPEND on present PV → content-only reusable.
testContentFixNpmReusable :: IO ()
testContentFixNpmReusable =
  withSystemTempDirectory "mndz-cf-npm-" $ \tmp -> do
    let pkgDir = tmp </> "dev-util" </> "openspec"
        pn = "openspec" :: T.Text
        ver = "2.0.0" :: T.Text
        ebuildPath = pkgDir </> "openspec-2.0.0.ebuild"
        body =
          T.unlines
            [ "EAPI=8",
              "BDEPEND=\">=net-libs/nodejs-18.0.0[npm]\"",
              "KEYWORDS=\"~amd64 ~arm64\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/openspec-${PV}/openspec-${PV}-deps.tar.xz\""
            ]
    createDirectoryIfMissing True pkgDir
    TIO.writeFile ebuildPath body
    TIO.writeFile
      (pkgDir </> "Manifest")
      "DIST openspec-2.0.0-deps.tar.xz 1 SHA512 deadbeef\n"
    ops <-
      mkDepsPlanOps
        (listFixed ["2.0.0"])
        unusedGoMod
        (\_pkg _pv -> pure (Right (EnginesMinimum "22.0.0")))
        unusedBun
        unusedCargo
        Nothing
    let e =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "openspec",
              pePN = pn,
              peLocal = parseEbuildVersion ver,
              pePath = ebuildPath
            }
        locals = [Ebuild "dev-util" pn ver ebuildPath]
        src = Npm "@fission-ai/openspec"
    cache <- disabledCache
    report <-
      checkPackageDeps noopMultiHandle (fetching unusedFetch) ops cache e locals src NpmEco Set.empty
    assertContentOnlyReusable "npm content-fix" (reportStatus report)
    TIO.writeFile
      ebuildPath
      ( T.replace
          ">=net-libs/nodejs-18.0.0[npm]"
          ">=net-libs/nodejs-22.0.0[npm]"
          body
      )
    reportOk <-
      checkPackageDeps noopMultiHandle (fetching unusedFetch) ops cache e locals src NpmEco Set.empty
    assertOkStatus "npm content ok" (reportStatus reportOk)

-- | Bun: missing Manifest deps DIST on present PV → content-only reusable.
testContentFixBunReusable :: IO ()
testContentFixBunReusable =
  withSystemTempDirectory "mndz-cf-bun-" $ \tmp -> do
    let pkgDir = tmp </> "dev-util" </> "ralph-tui"
        pn = "ralph-tui" :: T.Text
        ver = "1.5.0" :: T.Text
        ebuildPath = pkgDir </> "ralph-tui-1.5.0.ebuild"
        body =
          T.unlines
            [ "EAPI=8",
              "BDEPEND=\">=dev-lang/bun-bin-1.2.0:0\"",
              "KEYWORDS=\"~amd64 ~arm64\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/ralph-tui-${PV}/ralph-tui-${PV}-deps.tar.xz\""
            ]
    createDirectoryIfMissing True pkgDir
    TIO.writeFile ebuildPath body
    TIO.writeFile (pkgDir </> "Manifest") "DIST ralph-tui-1.5.0.tar.gz 1 SHA512 x\n"
    _ <- seedBunBin tmp "1.2.0"
    ops <-
      mkDepsPlanOps
        (listFixed ["1.5.0"])
        unusedGoMod
        unusedNpm
        (\_o _r _p _pv -> pure (Right (Readable (minimumBunProbe "1.2.0"))))
        unusedCargo
        (Just tmp)
    let e =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "ralph-tui",
              pePN = pn,
              peLocal = parseEbuildVersion ver,
              pePath = ebuildPath
            }
        locals = [Ebuild "dev-util" pn ver ebuildPath]
        src = GitHub "subsy" "ralph-tui" "v"
    cache <- disabledCache
    let fetchBunLatest src0 = case src0 of
          GitHub "oven-sh" "bun" _ ->
            pure (Right (parseEbuildVersion "1.2.0"))
          _ -> unusedFetch src0
    report <-
      checkPackageDeps noopMultiHandle (fetching fetchBunLatest) ops cache e locals src Bun Set.empty
    assertContentOnlyReusable "bun content-fix" (reportStatus report)
    TIO.writeFile
      (pkgDir </> "Manifest")
      "DIST ralph-tui-1.5.0-deps.tar.xz 1 SHA512 deadbeef\n"
    reportOk <-
      checkPackageDeps noopMultiHandle (fetching fetchBunLatest) ops cache e locals src Bun Set.empty
    assertOkStatus "bun content ok" (reportStatus reportOk)

-- | Cargo: wrong RUST_MIN_VER on present PV → content-only reusable.
testContentFixCargoReusable :: IO ()
testContentFixCargoReusable =
  withSystemTempDirectory "mndz-cf-cargo-" $ \tmp -> do
    let pkgDir = tmp </> "dev-util" </> "hk"
        pn = "hk" :: T.Text
        ver = "0.50.0" :: T.Text
        ebuildPath = pkgDir </> "hk-0.50.0.ebuild"
        bodyBad =
          T.unlines
            [ "EAPI=8",
              "inherit cargo",
              "RUST_MIN_VER=\"1.70.0\"",
              "KEYWORDS=\"~amd64 ~arm64\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/hk-${PV}/hk-${PV}-crates.tar.xz\"",
              "CRATES=\"\""
            ]
        bodyOk =
          T.replace "1.70.0" "1.85.0" bodyBad
    createDirectoryIfMissing True pkgDir
    TIO.writeFile ebuildPath bodyBad
    TIO.writeFile
      (pkgDir </> "Manifest")
      "DIST hk-0.50.0-crates.tar.xz 1 SHA512 deadbeef\n"
    ops <-
      mkDepsPlanOps
        (listFixed ["0.50.0"])
        unusedGoMod
        unusedNpm
        unusedBun
        ( \_o _r _p _pv mSub ->
            pure $
              case mSub of
                Nothing -> FileBody " [package]\nrust-version = \"1.85.0\"\n"
                _ -> FileMissing
        )
        Nothing
    let e =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "hk",
              pePN = pn,
              peLocal = parseEbuildVersion ver,
              pePath = ebuildPath
            }
        locals = [Ebuild "dev-util" pn ver ebuildPath]
        src = GitHub "jdx" "hk" "v"
    cache <- disabledCache
    report <-
      checkPackageDeps
        noopMultiHandle
        (fetching unusedFetch)
        ops
        cache
        e
        locals
        src
        (Cargo Nothing Nothing CargoGitTag)
        Set.empty
    assertContentOnlyReusable "cargo content-fix" (reportStatus report)
    TIO.writeFile ebuildPath bodyOk
    reportOk <-
      checkPackageDeps
        noopMultiHandle
        (fetching unusedFetch)
        ops
        cache
        e
        locals
        src
        (Cargo Nothing Nothing CargoGitTag)
        Set.empty
    assertOkStatus "cargo content ok" (reportStatus reportOk)

-- | usage-style: written 1.95 vs tag 1.91 is adequate (too-low-only).
testCargoWrittenAboveTagAdequate :: IO ()
testCargoWrittenAboveTagAdequate =
  withSystemTempDirectory "mndz-cf-usage-" $ \tmp -> do
    let pkgDir = tmp </> "dev-util" </> "usage"
        pn = "usage" :: T.Text
        ver = "6.4.1" :: T.Text
        ebuildPath = pkgDir </> "usage-6.4.1.ebuild"
        body =
          T.unlines
            [ "EAPI=8",
              "inherit cargo",
              "RUST_MIN_VER=\"1.85.0\"",
              "KEYWORDS=\"~amd64 ~arm64\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/usage-${PV}/usage-${PV}-crates.tar.xz\"",
              "CRATES=\"\""
            ]
    createDirectoryIfMissing True pkgDir
    TIO.writeFile ebuildPath body
    TIO.writeFile
      (pkgDir </> "Manifest")
      "DIST usage-6.4.1-crates.tar.xz 1 SHA512 deadbeef\n"
    ops <-
      mkDepsPlanOps
        (listFixed ["6.4.1"])
        unusedGoMod
        unusedNpm
        unusedBun
        ( \_o _r _p _pv mSub ->
            pure $
              case mSub of
                Just "cli" -> FileBody "[package]\nrust-version = \"1.80\"\n"
                _ -> FileMissing
        )
        Nothing
    let e =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "usage",
              pePN = pn,
              peLocal = parseEbuildVersion ver,
              pePath = ebuildPath
            }
        locals = [Ebuild "dev-util" pn ver ebuildPath]
        src = GitHub "jdx" "usage" "v"
    cache <- disabledCache
    report <-
      checkPackageDeps
        noopMultiHandle
        (fetching unusedFetch)
        ops
        cache
        e
        locals
        src
        (Cargo Nothing (Just "cli") CargoGitTag)
        Set.empty
    assertOkStatus "usage 1.85 vs tag 1.80" (reportStatus report)

-- | Codex-shaped two-URL SRC_URI at the present PV is Ok, not 0.153.4 -> 0.153.4.
testCodexRustyV8UrlAdequate :: IO ()
testCodexRustyV8UrlAdequate =
  withSystemTempDirectory "mndz-cf-codex-" $ \tmp -> do
    let pkgDir = tmp </> "dev-util" </> "codex"
        pn = "codex" :: T.Text
        ver = "0.153.4" :: T.Text
        ebuildPath = pkgDir </> "codex-0.153.4.ebuild"
        body =
          T.unlines
            [ "EAPI=8",
              "inherit cargo",
              "RUST_MIN_VER=\"1.95.0\"",
              "KEYWORDS=\"-* ~amd64\"",
              "CRATES=\"\"",
              "SRC_URI=\"https://github.com/openai/codex/archive/refs/tags/rust-v${PV}.tar.gz -> ${P}.tar.gz\"",
              "SRC_URI+=\" ${CARGO_CRATE_URIS}\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/codex-${PV}/codex-${PV}-crates.tar.xz\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/rusty-v8-${RUSTY_V8_VER}/rusty-v8-${RUSTY_V8_VER}-with-submodules.tar.xz\""
            ]
    createDirectoryIfMissing True pkgDir
    TIO.writeFile ebuildPath body
    TIO.writeFile
      (pkgDir </> "Manifest")
      "DIST codex-0.153.4-crates.tar.xz 1 SHA512 deadbeef\n"
    ops <-
      mkDepsPlanOps
        (listFixed ["0.153.4"])
        unusedGoMod
        unusedNpm
        unusedBun
        ( \_o _r _p _pv mSub ->
            pure $
              case mSub of
                Just "codex-rs/cli" ->
                  FileBody "[package]\nrust-version = \"1.95.0\"\n"
                _ -> FileMissing
        )
        Nothing
    modifyMVar_
      (dpoRustCeilingsCache ops)
      ( \_ ->
          pure
            ( Just
                ( dualArchCeilings
                    "dev-lang/rust|rust-bin"
                    (Just "1.95.0")
                    (Just "1.95.0")
                )
            )
      )
    let e =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "codex",
              pePN = pn,
              peLocal = parseEbuildVersion ver,
              pePath = ebuildPath
            }
        locals = [Ebuild "dev-util" pn ver ebuildPath]
        src = GitHub "openai" "codex" "rust-v"
    cache <- disabledCache
    report <-
      checkPackageDeps
        noopMultiHandle
        (fetching unusedFetch)
        ops
        cache
        e
        locals
        src
        (Cargo (Just "codex-rs") (Just "codex-rs/cli") CargoGitTag)
        Set.empty
    assertOkStatus "codex 0.153.4 two-url body" (reportStatus report)

-- | usage-style path closure: benches/xtask 1.99 must not raise T above 1.91.
testUsagePathClosureAdequacy :: IO ()
testUsagePathClosureAdequacy =
  withSystemTempDirectory "mndz-cf-usage-closure-" $ \tmp -> do
    let pkgDir = tmp </> "dev-util" </> "usage"
        pn = "usage" :: T.Text
        ver = "6.4.1" :: T.Text
        ebuildPath = pkgDir </> "usage-6.4.1.ebuild"
        body =
          T.unlines
            [ "EAPI=8",
              "inherit cargo",
              "RUST_MIN_VER=\"1.91.0\"",
              "KEYWORDS=\"~amd64 ~arm64\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/usage-${PV}/usage-${PV}-crates.tar.xz\"",
              "CRATES=\"\""
            ]
    createDirectoryIfMissing True pkgDir
    TIO.writeFile ebuildPath body
    TIO.writeFile
      (pkgDir </> "Manifest")
      "DIST usage-6.4.1-crates.tar.xz 1 SHA512 deadbeef\n"
    ops <-
      mkDepsPlanOps
        (listFixed ["6.4.1"])
        unusedGoMod
        unusedNpm
        unusedBun
        ( \_o _r _p _pv mSub ->
            pure $
              case mSub of
                Just "cli" ->
                  FileBody
                    "[package]\nname = \"usage\"\nrust-version = \"1.91\"\n[dependencies]\nlib = { path = \"../lib\" }\n"
                Just "lib" ->
                  FileBody "[package]\nname = \"lib\"\nrust-version = \"1.91\"\n"
                Just "benches/shadows" ->
                  FileBody "[package]\nname = \"shadows\"\nrust-version = \"1.99\"\n"
                Just "xtask" ->
                  FileBody "[package]\nname = \"xtask\"\nrust-version = \"1.99\"\n"
                _ -> FileMissing
        )
        Nothing
    modifyMVar_
      (dpoRustCeilingsCache ops)
      ( \_ ->
          pure
            ( Just
                ( dualArchCeilings
                    "dev-lang/rust|rust-bin"
                    (Just "1.99.0")
                    (Just "1.99.0")
                )
            )
      )
    let e =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "usage",
              pePN = pn,
              peLocal = parseEbuildVersion ver,
              pePath = ebuildPath
            }
        locals = [Ebuild "dev-util" pn ver ebuildPath]
        src = GitHub "jdx" "usage" "v"
    cache <- disabledCache
    report <-
      checkPackageDeps
        noopMultiHandle
        (fetching unusedFetch)
        ops
        cache
        e
        locals
        src
        (Cargo Nothing (Just "cli") CargoGitTag)
        Set.empty
    assertOkStatus "usage path-closure 1.91" (reportStatus report)

-- | Incomplete newest tag is not reported as a 0.0.0 TO.
testIncompleteNotZeroFloorGap :: IO ()
testIncompleteNotZeroFloorGap =
  withSystemTempDirectory "mndz-cf-incomplete-" $ \tmp -> do
    let pkgDir = tmp </> "dev-util" </> "hk"
        pn = "hk" :: T.Text
        ver = "0.40.0" :: T.Text
        ebuildPath = pkgDir </> "hk-0.40.0.ebuild"
        body =
          T.unlines
            [ "EAPI=8",
              "inherit cargo",
              "RUST_MIN_VER=\"1.85.0\"",
              "KEYWORDS=\"~amd64 ~arm64\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/hk-${PV}/hk-${PV}-crates.tar.xz\"",
              "CRATES=\"\""
            ]
    createDirectoryIfMissing True pkgDir
    TIO.writeFile ebuildPath body
    TIO.writeFile
      (pkgDir </> "Manifest")
      "DIST hk-0.40.0-crates.tar.xz 1 SHA512 deadbeef\n"
    ops <-
      mkDepsPlanOps
        (listFixed ["0.50.0", "0.40.0"])
        unusedGoMod
        unusedNpm
        unusedBun
        ( \_o _r _p pv mSub ->
            pure $
              case (pv, mSub) of
                ("0.50.0", Nothing) ->
                  FileBody
                    "[package]\nname = \"hk\"\nrust-version = \"1.80\"\n[dependencies]\ngone = { path = \"gone\" }\n"
                ("0.40.0", Nothing) ->
                  FileBody "[package]\nname = \"hk\"\nrust-version = \"1.85.0\"\n"
                _ -> FileMissing
        )
        Nothing
    let e =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "hk",
              pePN = pn,
              peLocal = parseEbuildVersion ver,
              pePath = ebuildPath
            }
        locals = [Ebuild "dev-util" pn ver ebuildPath]
        src = GitHub "jdx" "hk" "v"
    cache <- disabledCache
    report <-
      checkPackageDeps
        noopMultiHandle
        (fetching unusedFetch)
        ops
        cache
        e
        locals
        src
        (Cargo Nothing Nothing CargoGitTag)
        Set.empty
    case reportStatus report of
      Ok _ -> pure ()
      Outdated lines_ ->
        assertTrue
          "incomplete newest is not a TO"
          (not (any isIncompleteTo lines_))
      other ->
        assertFailure ("expected Ok or no 0.50.0 TO, got " <> show other)
  where
    isIncompleteTo OutdatedLine {olTo = to} = to == parseEbuildVersion "0.50.0"
    isIncompleteTo _ = False

------------------------------------------------------------------------
-- Overlay wait-edge plan-delta / outdated blocked-on
------------------------------------------------------------------------

seedBunBin :: FilePath -> T.Text -> IO FilePath
seedBunBin overlay ver = do
  let pkgDir = overlay </> "dev-lang" </> "bun-bin"
      name = "bun-bin-" <> T.unpack ver <> ".ebuild"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile
    (pkgDir </> name)
    "EAPI=8\nKEYWORDS=\"~amd64 ~arm64\"\n"
  TIO.writeFile (pkgDir </> "Manifest") "DIST bun 1\n"
  pure (pkgDir </> name)

seedRalph :: FilePath -> T.Text -> IO FilePath
seedRalph overlay ver = do
  let pkgDir = overlay </> "dev-util" </> "ralph-tui"
      name = "ralph-tui-" <> T.unpack ver <> ".ebuild"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile (pkgDir </> name) "EAPI=8\nKEYWORDS=\"~amd64\"\n"
  TIO.writeFile (pkgDir </> "Manifest") "DIST ralph 1\n"
  pure (pkgDir </> name)

liveBunOps ::
  FilePath ->
  (UpdateSource -> IO (Either T.Text [EbuildVersion])) ->
  (T.Text -> T.Text -> T.Text -> T.Text -> IO (Either T.Text (Requirement BunProbe))) ->
  IO DepsPlanOps
liveBunOps overlay listVers fetchBun = do
  ops <-
    mkDepsPlanOps
      listVers
      unusedGoMod
      unusedNpm
      fetchBun
      unusedCargo
      (Just overlay)
  modifyMVar_ (dpoBunCeilingsCache ops) (\_ -> pure Nothing)
  pure ops

countingLiveBunOps ::
  FilePath ->
  [T.Text] ->
  IO (DepsPlanOps, IORef Int, IORef Int)
countingLiveBunOps overlay vers = do
  lists <- newIORef (0 :: Int)
  probes <- newIORef (0 :: Int)
  ops <-
    liveBunOps
      overlay
      ( \src -> do
          atomicModifyIORef' lists (\n -> (n + 1, ()))
          listFixed vers src
      )
      ( \o r p pv -> do
          atomicModifyIORef' probes (\n -> (n + 1, ()))
          bunEnginesForDelta o r p pv
      )
  pure (ops, lists, probes)

recordingListStatuses :: IORef [T.Text] -> MultiHandle PackageKey
recordingListStatuses events =
  noopMultiHandle
    { mhStatusAt = \_ _ name ->
        atomicModifyIORef' events (\es -> (name : es, ()))
    }

bunEnginesForDelta ::
  T.Text -> T.Text -> T.Text -> T.Text -> IO (Either T.Text (Requirement BunProbe))
bunEnginesForDelta _o _r _p pv =
  pure $
    Right $
      Readable $
        minimumBunProbe $
          case pv of
            "1.0.0" -> "1.1.0"
            "1.5.0" -> "1.2.0"
            _ -> "1.0.0"

ralphEbuild :: FilePath -> T.Text -> Ebuild
ralphEbuild path ver =
  Ebuild "dev-util" "ralph-tui" ver path

mkRalphPlanEnv ::
  (UpdateSource -> IO (Either T.Text EbuildVersion)) ->
  DepsPlanOps ->
  CheckCacheHandle ->
  [PackageKey] ->
  PlanEnv
mkRalphPlanEnv fetch ops cache selected =
  PlanEnv
    { peFetcher = fetching fetch,
      peDepsPlanOps = ops,
      peCheckCache = cache,
      peNetJobs = 1,
      peMulti = noopMultiHandle,
      peSelectedKeys = selected,
      peObserveTree = withNewTreeLock
    }

testRefusePlanDelta :: IO ()
testRefusePlanDelta =
  withSystemTempDirectory "om-refuse-delta" $ \tmp -> do
    let overlay = tmp </> "ov"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay "1.0.0"
    (ops, lists, _) <- countingLiveBunOps overlay ["1.5.0", "1.0.0"]
    cache <- disabledCache
    let fetch src = case src of
          GitHub "oven-sh" "bun" _ ->
            pure (Right (parseEbuildVersion "1.2.0"))
          _ -> pure (Left "unexpected source")
        ralphKey = mkPackageKey "dev-util" "ralph-tui"
        e =
          PackageEntry
            { peKey = ralphKey,
              pePN = "ralph-tui",
              peLocal = parseEbuildVersion "1.0.0",
              pePath = ralphPath
            }
        locals = [ralphEbuild ralphPath "1.0.0"]
        byPkg = groupByPackage (locals <> [Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath])
        env = mkRalphPlanEnv fetch ops cache [ralphKey]
    result <- planPackage env byPkg e
    case result of
      PlanHardFail k msg -> do
        assertEq "ralph key" ralphKey k
        assertTrue "names bun-bin" ("dev-lang/bun-bin" `T.isInfixOf` msg)
        assertTrue "mentions update" ("update" `T.isInfixOf` msg)
      other -> assertFailure $ "expected refuse hard-fail, got " <> show other
    listN <- readIORef lists
    assertEq "hypo still lists a second time when ceilings differ" 2 listN

testNoPlanDeltaAllowsOnDisk :: IO ()
testNoPlanDeltaAllowsOnDisk =
  withSystemTempDirectory "om-no-delta" $ \tmp -> do
    let overlay = tmp </> "ov"
    _ <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay "1.0.0"
    ops <-
      liveBunOps
        overlay
        (listFixed ["1.0.0"])
        bunEnginesForDelta
    cache <- disabledCache
    let fetch src = case src of
          GitHub "oven-sh" "bun" _ ->
            pure (Right (parseEbuildVersion "1.2.0"))
          _ -> pure (Left "unexpected source")
        ralphKey = mkPackageKey "dev-util" "ralph-tui"
        e =
          PackageEntry
            { peKey = ralphKey,
              pePN = "ralph-tui",
              peLocal = parseEbuildVersion "1.0.0",
              pePath = ralphPath
            }
        locals = [ralphEbuild ralphPath "1.0.0"]
        byPkg = groupByPackage locals
        env = mkRalphPlanEnv fetch ops cache [ralphKey]
    result <- planPackage env byPkg e
    case result of
      PlanHardFail _ msg ->
        assertFailure $ "did not expect refuse: " <> T.unpack msg
      PlanSoftSkip k _ -> assertEq "ralph skip or apply on-disk" ralphKey k
      PlanNeedsWork k _ -> assertEq "ralph needs work on-disk" ralphKey k

testRefuseFailClosed :: IO ()
testRefuseFailClosed =
  withSystemTempDirectory "om-fail-closed" $ \tmp -> do
    let overlay = tmp </> "ov"
    _ <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay "1.0.0"
    ops <-
      liveBunOps
        overlay
        (listFixed ["1.5.0", "1.0.0"])
        bunEnginesForDelta
    cache <- disabledCache
    let fetch _ = pure (Left "network down")
        ralphKey = mkPackageKey "dev-util" "ralph-tui"
        e =
          PackageEntry
            { peKey = ralphKey,
              pePN = "ralph-tui",
              peLocal = parseEbuildVersion "1.0.0",
              pePath = ralphPath
            }
        locals = [ralphEbuild ralphPath "1.0.0"]
        env = mkRalphPlanEnv fetch ops cache [ralphKey]
    result <- planPackage env (groupByPackage locals) e
    case result of
      PlanHardFail k msg -> do
        assertEq "ralph key" ralphKey k
        assertTrue "names bun-bin" ("dev-lang/bun-bin" `T.isInfixOf` msg)
        assertTrue
          "indicates upstream check failed"
          ("upstream" `T.isInfixOf` msg || "could not check" `T.isInfixOf` msg)
      other -> assertFailure $ "expected fail-closed, got " <> show other

testRefuseRalphStillPlansMise :: IO ()
testRefuseRalphStillPlansMise =
  withSystemTempDirectory "om-ralph-mise" $ \tmp -> do
    let overlay = tmp </> "ov"
    _ <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay "1.0.0"
    ops <-
      liveBunOps
        overlay
        ( \src -> case src of
            GitHub "subsy" "ralph-tui" _ ->
              listFixed ["1.5.0", "1.0.0"] src
            GitHub "jdx" "mise" _ ->
              listFixed ["2025.1.0"] src
            _ -> listFixed ["1.0.0"] src
        )
        bunEnginesForDelta
    cache <- disabledCache
    let fetch src = case src of
          GitHub "oven-sh" "bun" _ ->
            pure (Right (parseEbuildVersion "1.2.0"))
          _ -> pure (Left "unexpected")
        ralphKey = mkPackageKey "dev-util" "ralph-tui"
        miseKey = mkPackageKey "dev-util" "mise"
        ralphE =
          PackageEntry
            { peKey = ralphKey,
              pePN = "ralph-tui",
              peLocal = parseEbuildVersion "1.0.0",
              pePath = ralphPath
            }
        miseE = entry "dev-util" "mise" "2024.1.0"
        envBoth = mkRalphPlanEnv fetch ops cache [ralphKey, miseKey]
        ralphLocals = [ralphEbuild ralphPath "1.0.0"]
        miseLocals =
          [ Ebuild
              "dev-util"
              "mise"
              "2024.1.0"
              (pePath miseE)
          ]
    ralphR <- planPackage envBoth (groupByPackage ralphLocals) ralphE
    miseR <-
      planPackage
        envBoth
        (groupByPackage miseLocals)
        miseE
    case ralphR of
      PlanHardFail k _ -> assertEq "ralph refused" ralphKey k
      other -> assertFailure $ "expected ralph refuse, got " <> show other
    case miseR of
      PlanHardFail _ msg ->
        assertTrue
          "mise is not overlay-refuse"
          (not ("dev-lang/bun-bin" `T.isInfixOf` msg))
      _ -> pure ()

testSelectedBunBinHypoWorkingPlan :: IO ()
testSelectedBunBinHypoWorkingPlan =
  withSystemTempDirectory "om-selected-hypo" $ \tmp -> do
    let overlay = tmp </> "ov"
    _ <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay "1.0.0"
    ops <-
      liveBunOps
        overlay
        (listFixed ["1.5.0", "1.0.0"])
        bunEnginesForDelta
    cache <- disabledCache
    let fetch src = case src of
          GitHub "oven-sh" "bun" _ ->
            pure (Right (parseEbuildVersion "1.2.0"))
          _ -> pure (Left "unexpected source")
        ralphKey = mkPackageKey "dev-util" "ralph-tui"
        e =
          PackageEntry
            { peKey = ralphKey,
              pePN = "ralph-tui",
              peLocal = parseEbuildVersion "1.0.0",
              pePath = ralphPath
            }
        locals = [ralphEbuild ralphPath "1.0.0"]
        env =
          mkRalphPlanEnv
            fetch
            ops
            cache
            [ralphKey, bunBinPackageKey]
    result <- planPackage env (groupByPackage locals) e
    case result of
      PlanNeedsWork k (PlannedDeps DepsWork {pdPlan = plan, pdHypoProvider = hypo}) -> do
        assertEq "ralph key" ralphKey k
        assertTrue
          "hypo unique PVs include 1.5.0"
          (parseEbuildVersion "1.5.0" `elem` glpUniquePVs plan)
        case hypo of
          Just (prov, pv) -> do
            assertEq "provider" bunBinPackageKey prov
            assertEq "remote PV" (parseEbuildVersion "1.2.0") pv
          Nothing -> assertFailure "expected hypo provider on working plan"
      other ->
        assertFailure $ "expected hypo needs-work, got " <> show other

testOutdatedBlockedOn :: IO ()
testOutdatedBlockedOn =
  withSystemTempDirectory "om-outdated-block" $ \tmp -> do
    let overlay = tmp </> "ov"
    _ <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay "1.0.0"
    (ops, lists, _) <- countingLiveBunOps overlay ["1.5.0", "1.0.0"]
    cache <- disabledCache
    let fetchBun src0 = case src0 of
          GitHub "oven-sh" "bun" _ ->
            pure (Right (parseEbuildVersion "1.2.0"))
          _ -> pure (Left "unexpected")
        e =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "ralph-tui",
              pePN = "ralph-tui",
              peLocal = parseEbuildVersion "1.0.0",
              pePath = ralphPath
            }
        locals = [ralphEbuild ralphPath "1.0.0"]
        src = GitHub "subsy" "ralph-tui" "v"
    report <-
      checkPackageDeps
        noopMultiHandle
        (fetching fetchBun)
        ops
        cache
        e
        locals
        src
        Bun
        Set.empty
    case reportStatus report of
      Outdated lines_ -> do
        assertEq
          "successful check, not a package error"
          []
          (reportWarnings report)
        let text = formattedReport report
            gaps = [ol | ol@OutdatedLine {} <- lines_]
            notes = [ol | ol@OutdatedNote {} <- lines_]
            refuse = overlayRefuseMessage bunBinPackageKey
        assertTrue "hypothetical gaps" (not (null gaps))
        assertTrue
          "gaps target 1.5.0"
          (all (== parseEbuildVersion "1.5.0") [to | OutdatedLine {olTo = to} <- lines_])
        assertTrue
          "lane names bun-bin"
          (all (maybe False ("dev-lang/bun-bin" `T.isInfixOf`)) [label | OutdatedLine {olLabel = label} <- lines_])
        assertTrue
          "no blocked on"
          (not (any ("blocked on" `T.isInfixOf`) text))
        assertEq "one refuse note" [OutdatedNote refuse] notes
        assertEq
          "one formatted refuse line"
          1
          (length (filter ("dev-util/ralph-tui:" `T.isPrefixOf`) text))
        assertRemovalOrder "gaps, then removal, then refuse" text
      other ->
        assertFailure $
          "expected outdated hypo lines plus refuse, got " <> show other
    listN <- readIORef lists
    assertEq "hypo still lists a second time when ceilings differ" 2 listN

testOutdatedFailClosed :: IO ()
testOutdatedFailClosed =
  withSystemTempDirectory "om-outdated-fc" $ \tmp -> do
    let overlay = tmp </> "ov"
    _ <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay "1.0.0"
    ops <-
      liveBunOps
        overlay
        (listFixed ["1.5.0", "1.0.0"])
        bunEnginesForDelta
    cache <- disabledCache
    let fetch _ = pure (Left "network down")
        e =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "ralph-tui",
              pePN = "ralph-tui",
              peLocal = parseEbuildVersion "1.0.0",
              pePath = ralphPath
            }
        locals = [ralphEbuild ralphPath "1.0.0"]
        src = GitHub "subsy" "ralph-tui" "v"
    report <-
      checkPackageDeps
        noopMultiHandle
        fetch
        ops
        cache
        e
        locals
        src
        Bun
        Set.empty
    case reportStatus report of
      FetchError msg -> do
        assertTrue "names bun-bin" ("dev-lang/bun-bin" `T.isInfixOf` msg)
      Ok _ ->
        assertFailure "fail-closed must not omit consumer as current"
      other ->
        assertFailure $ "expected FetchError, got " <> show other

testOutdatedBunBinOwnLine :: IO ()
testOutdatedBunBinOwnLine =
  withSystemTempDirectory "om-outdated-both" $ \tmp -> do
    let overlay = tmp </> "ov"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay "1.0.0"
    ops <-
      liveBunOps
        overlay
        (listFixed ["1.5.0", "1.0.0"])
        bunEnginesForDelta
    cache <- disabledCache
    let fetch src = case src of
          GitHub "oven-sh" "bun" _ ->
            pure (Right (parseEbuildVersion "1.2.0"))
          _ -> pure (Left "unexpected")
        ebuilds =
          [ Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath,
            ralphEbuild ralphPath "1.0.0"
          ]
    reports <-
      checkOverlayWithDepsPlan 2 noopMultiHandle (fetching fetch) ops cache ebuilds
    let bunRep =
          [ r
          | r <- reports,
            reportKey r == mkPackageKey "dev-lang" "bun-bin"
          ]
        ralphRep =
          [ r
          | r <- reports,
            reportKey r == mkPackageKey "dev-util" "ralph-tui"
          ]
    case bunRep of
      [r] ->
        case reportStatus r of
          Outdated lines_ -> do
            let text = formattedReport r
            assertTrue
              "bun-bin unlabeled latest line"
              (Nothing `elem` [label | OutdatedLine {olLabel = label} <- lines_])
            assertTrue
              "gitmv has no removal line"
              (not (any ("-> removed" `T.isInfixOf`) text))
          other ->
            assertFailure $ "expected bun-bin outdated, got " <> show other
      _ -> assertFailure "expected bun-bin report"
    case ralphRep of
      [r] ->
        case reportStatus r of
          Outdated _ -> do
            let text = formattedReport r
            assertTrue
              "hypothetical ralph gap"
              (any ("-> 1.5.0" `T.isInfixOf`) text)
            assertTrue
              "no blocked on"
              (not (any ("blocked on" `T.isInfixOf`) text))
            assertTrue
              "no refuse line"
              (not (any ("dev-util/ralph-tui:" `T.isPrefixOf`) text))
          other ->
            assertFailure $ "expected ralph hypothetical gaps, got " <> show other
      _ -> assertFailure "expected ralph report"

testOutdatedEqualCeilingsSkip :: IO ()
testOutdatedEqualCeilingsSkip =
  withSystemTempDirectory "om-outdated-eq-ceil" $ \tmp -> do
    let overlay = tmp </> "ov"
    _ <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay "1.0.0"
    (ops, lists, probes) <- countingLiveBunOps overlay ["1.5.0", "1.0.0"]
    statuses <- newIORef []
    cache <- disabledCache
    let fetchBun src0 = case src0 of
          GitHub "oven-sh" "bun" _ ->
            pure (Right (parseEbuildVersion "1.1.0"))
          _ -> pure (Left "unexpected")
        e =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "ralph-tui",
              pePN = "ralph-tui",
              peLocal = parseEbuildVersion "1.0.0",
              pePath = ralphPath
            }
        locals = [ralphEbuild ralphPath "1.0.0"]
        src = GitHub "subsy" "ralph-tui" "v"
    report <-
      checkPackageDeps
        (recordingListStatuses statuses)
        (fetching fetchBun)
        ops
        cache
        e
        locals
        src
        Bun
        Set.empty
    case reportStatus report of
      Outdated _ -> do
        let text = formattedReport report
        assertTrue
          "must not indicate blocked-on"
          (not (any ("blocked on" `T.isInfixOf`) text))
        assertTrue
          "no provider-refuse line"
          (not (any ("dev-util/ralph-tui:" `T.isPrefixOf`) text))
      FetchError msg ->
        assertFailure $ "equal ceilings must not fail-close: " <> T.unpack msg
      _ -> pure ()
    listN <- readIORef lists
    probeN <- readIORef probes
    evs <- readIORef statuses
    let listingStatuses = length [s | s <- evs, s == "listing versions"]
    assertEq "on-disk list only" 1 listN
    assertTrue "probed on-disk candidates" (probeN > 0)
    assertEq "one listing versions status" 1 listingStatuses

testRefuseEqualCeilingsSkip :: IO ()
testRefuseEqualCeilingsSkip =
  withSystemTempDirectory "om-refuse-eq-ceil" $ \tmp -> do
    let overlay = tmp </> "ov"
    _ <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay "1.0.0"
    (ops, lists, probes) <- countingLiveBunOps overlay ["1.5.0", "1.0.0"]
    cache <- disabledCache
    let fetch src = case src of
          GitHub "oven-sh" "bun" _ ->
            pure (Right (parseEbuildVersion "1.1.0"))
          _ -> pure (Left "unexpected source")
        ralphKey = mkPackageKey "dev-util" "ralph-tui"
        e =
          PackageEntry
            { peKey = ralphKey,
              pePN = "ralph-tui",
              peLocal = parseEbuildVersion "1.0.0",
              pePath = ralphPath
            }
        locals = [ralphEbuild ralphPath "1.0.0"]
        env = mkRalphPlanEnv fetch ops cache [ralphKey]
    result <- planPackage env (groupByPackage locals) e
    case result of
      PlanHardFail _ msg ->
        assertFailure $ "equal ceilings must not refuse: " <> T.unpack msg
      PlanSoftSkip k _ -> assertEq "ralph on-disk skip" ralphKey k
      PlanNeedsWork k _ -> assertEq "ralph on-disk needs-work" ralphKey k
    listN <- readIORef lists
    probeN <- readIORef probes
    assertEq "on-disk list only" 1 listN
    assertTrue "probed on-disk candidates" (probeN > 0)

formattedReport :: UpdateReport -> [T.Text]
formattedReport report =
  case reportStatus report of
    Outdated lines_ -> map (formatOutdatedLine (reportKey report)) lines_
    _ -> []

assertRemovalOrder :: String -> [T.Text] -> IO ()
assertRemovalOrder label text = do
  let idxs p = [i | (i, t) <- zip [0 :: Int ..] text, p t]
      gaps = idxs (\t -> "->" `T.isInfixOf` t && not ("removed" `T.isInfixOf` t))
      removals = idxs ("-> removed" `T.isInfixOf`)
      refuses = idxs ("dev-util/ralph-tui:" `T.isPrefixOf`)
  assertTrue (label <> ": has a gap") (not (null gaps))
  assertTrue (label <> ": has a removal") (not (null removals))
  assertTrue (label <> ": has a refuse") (not (null refuses))
  assertTrue (label <> ": removal after gaps") (maximum gaps < minimum removals)
  assertTrue (label <> ": refuse after removal") (maximum removals < minimum refuses)

testFormatOutdatedLine :: IO ()
testFormatOutdatedLine = do
  let gitKey = mkPackageKey "dev-lang" "deno-bin"
      ralphKey = mkPackageKey "dev-util" "ralph-tui"
      crushKey = mkPackageKey "dev-util" "crush"
      gap =
        OutdatedLine
          { olFrom = parseEbuildVersion "0.1.0",
            olTo = parseEbuildVersion "0.2.0",
            olLabel = Nothing,
            olAssetsReusable = False
          }
      labeled =
        OutdatedLine
          { olFrom = parseEbuildVersion "1.0.0",
            olTo = parseEbuildVersion "1.5.0",
            olLabel = Just "(dev-lang/bun-bin ~amd64)",
            olAssetsReusable = True
          }
  assertEq
    "gitmv unlabeled LOCAL -> REMOTE"
    "dev-lang/deno-bin 0.1.0 -> 0.2.0"
    (formatOutdatedLine gitKey gap)
  assertEq
    "lane gap with assets marker"
    "dev-util/ralph-tui 1.0.0 -> 1.5.0 (dev-lang/bun-bin ~amd64) [assets reusable]"
    (formatOutdatedLine ralphKey labeled)
  assertEq
    "removal strips revision and has no lane label"
    "dev-util/crush 6.6.1 -> removed"
    (formatOutdatedLine crushKey (OutdatedRemoval (parseEbuildVersion "6.6.1-r2")))
  assertEq
    "note is category/package: message"
    "dev-util/ralph-tui: overlay ceiling provider dev-lang/bun-bin is not selected"
    ( formatOutdatedLine
        ralphKey
        (OutdatedNote "overlay ceiling provider dev-lang/bun-bin is not selected")
    )

writeBunEbuild :: FilePath -> T.Text -> T.Text -> IO FilePath
writeBunEbuild overlay ver keywords = do
  let pkgDir = overlay </> "dev-lang" </> "bun-bin"
      name = "bun-bin-" <> T.unpack ver <> ".ebuild"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile
    (pkgDir </> name)
    ("EAPI=8\nKEYWORDS=\"" <> keywords <> "\"\n")
  TIO.writeFile (pkgDir </> "Manifest") "DIST bun 1\n"
  pure (pkgDir </> name)

testOutdatedTwoHypoLanes :: IO ()
testOutdatedTwoHypoLanes =
  withSystemTempDirectory "om-two-lanes" $ \tmp -> do
    let overlay = tmp </> "ov"
    _ <- writeBunEbuild overlay "1.1.0" "amd64"
    _ <- writeBunEbuild overlay "1.3.0" "~amd64"
    ralphPath <- seedRalph overlay "0.1.0"
    ops <-
      liveBunOps
        overlay
        (listFixed ["2.0.0", "1.0.0"])
        ( \_o _r _p pv ->
            pure $
              Right $
                Readable $
                  minimumBunProbe $
                    case pv of
                      "1.0.0" -> "1.1.0"
                      "2.0.0" -> "1.4.0"
                      _ -> "9.9.9"
        )
    cache <- disabledCache
    let fetch src = case src of
          GitHub "oven-sh" "bun" _ ->
            pure (Right (parseEbuildVersion "1.4.0"))
          _ -> pure (Left "unexpected")
        ralphKey = mkPackageKey "dev-util" "ralph-tui"
        e =
          PackageEntry
            { peKey = ralphKey,
              pePN = "ralph-tui",
              peLocal = parseEbuildVersion "0.1.0",
              pePath = ralphPath
            }
        locals = [ralphEbuild ralphPath "0.1.0"]
    report <-
      checkPackageDeps
        noopMultiHandle
        (fetching fetch)
        ops
        cache
        e
        locals
        (GitHub "subsy" "ralph-tui" "v")
        Bun
        (Set.fromList [bunBinPackageKey, ralphKey])
    case reportStatus report of
      Outdated lines_ -> do
        let text = formattedReport report
        case [to | OutdatedLine {olTo = to} <- lines_] of
          [a, b] ->
            assertTrue "different target PVs" (a /= b)
          _ ->
            assertFailure $ "expected two lane lines, got " <> show lines_
        assertTrue
          "no blocked on"
          (not (any ("blocked on" `T.isInfixOf`) text))
        assertEq "no refuse note" [] [n | n@OutdatedNote {} <- lines_]
      other ->
        assertFailure $ "expected two hypothetical lanes, got " <> show other

ralphAdequate :: T.Text -> T.Text
ralphAdequate bun =
  T.unlines
    [ "EAPI=8",
      "BDEPEND=\">=dev-lang/bun-bin-" <> bun <> ":0\"",
      "KEYWORDS=\"~amd64\"",
      "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/ralph-tui-${PV}/ralph-tui-${PV}-deps.tar.xz\""
    ]

-- | Plain bun 1.1.0 and tilde bun 1.3.0, with ralph 1.0.0 and 2.0.0 on disk.
-- A remote bun 1.4.0 selects both ralph PVs; the on-disk ceilings select only 1.0.0.
seedSplitBunRalph :: FilePath -> IO [Ebuild]
seedSplitBunRalph overlay = do
  plain <- writeBunEbuild overlay "1.1.0" "amd64"
  tilde <- writeBunEbuild overlay "1.3.0" "~amd64"
  let pkgDir = overlay </> "dev-util" </> "ralph-tui"
      p10 = pkgDir </> "ralph-tui-1.0.0.ebuild"
      p20 = pkgDir </> "ralph-tui-2.0.0.ebuild"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile p10 (ralphAdequate "1.1.0")
  TIO.writeFile p20 (ralphAdequate "1.4.0")
  TIO.writeFile
    (pkgDir </> "Manifest")
    ( T.unlines
        [ "DIST ralph-tui-1.0.0-deps.tar.xz 1 SHA512 deadbeef",
          "DIST ralph-tui-2.0.0-deps.tar.xz 1 SHA512 deadbeef"
        ]
    )
  pure
    [ Ebuild "dev-lang" "bun-bin" "1.1.0" plain,
      Ebuild "dev-lang" "bun-bin" "1.3.0" tilde,
      ralphEbuild p10 "1.0.0",
      ralphEbuild p20 "2.0.0"
    ]

splitBunEngines :: T.Text -> T.Text -> T.Text -> T.Text -> IO (Either T.Text (Requirement BunProbe))
splitBunEngines _o _r _p pv =
  pure $
    Right $
      Readable $
        minimumBunProbe $
          case pv of
            "1.0.0" -> "1.1.0"
            "2.0.0" -> "1.4.0"
            _ -> "9.9.9"

fetchBun14 :: UpdateSource -> IO (Either T.Text EbuildVersion)
fetchBun14 src = case src of
  GitHub "oven-sh" "bun" _ ->
    pure (Right (parseEbuildVersion "1.4.0"))
  _ -> pure (Left "unexpected")

testOutdatedSatisfiedHypoSilent :: IO ()
testOutdatedSatisfiedHypoSilent =
  withSystemTempDirectory "om-hypo-silent" $ \tmp -> do
    let overlay = tmp </> "ov"
    ebuilds <- seedSplitBunRalph overlay
    ops <-
      liveBunOps
        overlay
        (listFixed ["2.0.0", "1.0.0"])
        splitBunEngines
    cache <- disabledCache
    reports <-
      checkOverlayWithDepsPlan 2 noopMultiHandle (fetching fetchBun14) ops cache ebuilds
    let bunRep = headReport (mkPackageKey "dev-lang" "bun-bin") reports
        ralphRep = headReport (mkPackageKey "dev-util" "ralph-tui") reports
    case reportStatus ralphRep of
      Ok _ -> pure ()
      other ->
        assertFailure $ "satisfied hypo must print nothing, got " <> show other
    case reportStatus bunRep of
      Outdated lines_ ->
        assertTrue
          "bun-bin unlabeled latest line"
          (Nothing `elem` [label | OutdatedLine {olLabel = label} <- lines_])
      other ->
        assertFailure $ "expected bun-bin outdated line, got " <> show other

testOutdatedLeftOutRefuseOnly :: IO ()
testOutdatedLeftOutRefuseOnly =
  withSystemTempDirectory "om-refuse-only" $ \tmp -> do
    let overlay = tmp </> "ov"
    ebuilds <- seedSplitBunRalph overlay
    ops <-
      liveBunOps
        overlay
        (listFixed ["2.0.0", "1.0.0"])
        splitBunEngines
    cache <- disabledCache
    let ralphKey = mkPackageKey "dev-util" "ralph-tui"
        ralphs = [e | e <- ebuilds, ebuildPackage e == "ralph-tui"]
        ralphPath = case ralphs of
          (e : _) -> ebuildPath e
          [] -> overlay
        entryR =
          PackageEntry
            { peKey = ralphKey,
              pePN = "ralph-tui",
              peLocal = parseEbuildVersion "2.0.0",
              pePath = ralphPath
            }
    report <-
      checkPackageDeps
        noopMultiHandle
        (fetching fetchBun14)
        ops
        cache
        entryR
        ralphs
        (GitHub "subsy" "ralph-tui" "v")
        Bun
        Set.empty
    case reportStatus report of
      Outdated [OutdatedNote note] -> do
        assertEq "refuse sentence" (overlayRefuseMessage bunBinPackageKey) note
        assertEq "no keep warning" [] (reportWarnings report)
        assertEq
          "only the refuse line"
          ["dev-util/ralph-tui: " <> overlayRefuseMessage bunBinPackageKey]
          (formattedReport report)
      other ->
        assertFailure $ "expected only the refuse line, got " <> show other

testOutdatedProviderNotOutdated :: IO ()
testOutdatedProviderNotOutdated =
  withSystemTempDirectory "om-provider-current" $ \tmp -> do
    let overlay = tmp </> "ov"
    _ <- seedBunBin overlay "1.2.0"
    ralphPath <- seedRalph overlay "1.0.0"
    (ops, lists, _) <- countingLiveBunOps overlay ["1.5.0", "1.0.0"]
    cache <- disabledCache
    let fetch src = case src of
          GitHub "oven-sh" "bun" _ ->
            pure (Right (parseEbuildVersion "1.1.0"))
          _ -> pure (Left "unexpected")
        ralphKey = mkPackageKey "dev-util" "ralph-tui"
        e =
          PackageEntry
            { peKey = ralphKey,
              pePN = "ralph-tui",
              peLocal = parseEbuildVersion "1.0.0",
              pePath = ralphPath
            }
        locals = [ralphEbuild ralphPath "1.0.0"]
    report <-
      checkPackageDeps
        noopMultiHandle
        (fetching fetch)
        ops
        cache
        e
        locals
        (GitHub "subsy" "ralph-tui" "v")
        Bun
        (Set.fromList [bunBinPackageKey, ralphKey])
    case reportStatus report of
      Outdated lines_ -> do
        let text = formattedReport report
        assertTrue
          "on-disk gap targets 1.5.0"
          (parseEbuildVersion "1.5.0" `elem` [to | OutdatedLine {olTo = to} <- lines_])
        assertTrue
          "no refuse line"
          (not (any ("dev-util/ralph-tui:" `T.isPrefixOf`) text))
      other ->
        assertFailure $ "expected on-disk lines, got " <> show other
    listN <- readIORef lists
    assertEq "no hypothetical list" 1 listN

crushOkBody :: T.Text
crushOkBody =
  T.unlines
    [ "EAPI=8",
      "inherit go-module",
      "BDEPEND=\">=dev-lang/go-1.26.5:=\"",
      "KEYWORDS=\"~amd64 ~arm64\"",
      "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/crush-${PV}/crush-${PV}-vendor.tar.xz\""
    ]

testOutdatedPruneOnly :: IO ()
testOutdatedPruneOnly =
  withSystemTempDirectory "om-prune-only" $ \tmp -> do
    let pkgDir = tmp </> "dev-util" </> "crush"
        vers = ["0.84.0", "0.80.0", "0.80.0-r1", "0.70.0"]
    createDirectoryIfMissing True pkgDir
    mapM_
      ( \ver ->
          TIO.writeFile
            (pkgDir </> ("crush-" <> T.unpack ver <> ".ebuild"))
            (if ver == "0.84.0" then crushOkBody else "EAPI=8\n")
      )
      vers
    TIO.writeFile
      (pkgDir </> "Manifest")
      "DIST crush-0.84.0-vendor.tar.xz 1 BLAKE2B aa SHA512 abcdef0123456789\n"
    ops <-
      mkDepsPlanOps
        (listFixed ["0.84.0"])
        (\_ -> pure (FileBody "module x\ngo 1.26.5\n"))
        unusedNpm
        unusedBun
        unusedCargo
        (Just tmp)
    cache <- disabledCache
    let ebuild ver =
          Ebuild
            "dev-util"
            "crush"
            ver
            (pkgDir </> ("crush-" <> T.unpack ver <> ".ebuild"))
        locals = map ebuild vers
        e =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "crush",
              pePN = "crush",
              peLocal = parseEbuildVersion "0.84.0",
              pePath = ebuildPath (ebuild "0.84.0")
            }
    report <-
      checkPackageDeps
        noopMultiHandle
        (fetching unusedFetch)
        ops
        cache
        e
        locals
        (GitHub "charmbracelet" "crush" "v")
        (Go Nothing)
        Set.empty
    assertEq
      "removal lines, package not omitted"
      [ "dev-util/crush 0.70.0 -> removed",
        "dev-util/crush 0.80.0 -> removed"
      ]
      (formattedReport report)

testOutdatedPinnedNotRemoved :: IO ()
testOutdatedPinnedNotRemoved =
  withSystemTempDirectory "om-pinned" $ \tmp -> do
    let crushDir = tmp </> "dev-util" </> "crush"
        otherDir = tmp </> "dev-util" </> "needs-crush"
    createDirectoryIfMissing True crushDir
    createDirectoryIfMissing True otherDir
    TIO.writeFile (crushDir </> "crush-0.84.0.ebuild") crushOkBody
    TIO.writeFile (crushDir </> "crush-0.80.0.ebuild") "EAPI=8\n"
    TIO.writeFile
      (crushDir </> "Manifest")
      "DIST crush-0.84.0-vendor.tar.xz 1 BLAKE2B aa SHA512 abcdef0123456789\n"
    TIO.writeFile
      (otherDir </> "needs-crush-1.0.0.ebuild")
      "EAPI=8\nDEPEND=\"=dev-util/crush-0.80.0\"\n"
    ops <-
      mkDepsPlanOps
        (listFixed ["0.84.0"])
        (\_ -> pure (FileBody "module x\ngo 1.26.5\n"))
        unusedNpm
        unusedBun
        unusedCargo
        (Just tmp)
    cache <- disabledCache
    let locals =
          [ Ebuild "dev-util" "crush" "0.84.0" (crushDir </> "crush-0.84.0.ebuild"),
            Ebuild "dev-util" "crush" "0.80.0" (crushDir </> "crush-0.80.0.ebuild")
          ]
        e =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "crush",
              pePN = "crush",
              peLocal = parseEbuildVersion "0.84.0",
              pePath = crushDir </> "crush-0.84.0.ebuild"
            }
    report <-
      checkPackageDeps
        noopMultiHandle
        (fetching unusedFetch)
        ops
        cache
        e
        locals
        (GitHub "charmbracelet" "crush" "v")
        (Go Nothing)
        Set.empty
    case reportStatus report of
      Ok _ ->
        assertTrue
          "no 0.80.0 removal"
          (not (any ("0.80.0 -> removed" `T.isInfixOf`) (formattedReport report)))
      other ->
        assertFailure $ "pinned extra must not become a removal line, got " <> show other

testOutdatedKeepFailure :: IO ()
testOutdatedKeepFailure =
  withSystemTempDirectory "om-keep-fail" $ \tmp -> do
    let crushDir = tmp </> "dev-util" </> "crush"
        otherDir = tmp </> "dev-util" </> "needs-crush"
    createDirectoryIfMissing True crushDir
    createDirectoryIfMissing True otherDir
    TIO.writeFile (crushDir </> "crush-0.84.0.ebuild") crushOkBody
    TIO.writeFile (crushDir </> "crush-0.80.0.ebuild") "EAPI=8\n"
    TIO.writeFile
      (crushDir </> "Manifest")
      "DIST crush-0.84.0-vendor.tar.xz 1 BLAKE2B aa SHA512 abcdef0123456789\n"
    TIO.writeFile
      (otherDir </> "needs-crush-1.0.0.ebuild")
      "EAPI=8\nDEPEND=\"unterminated\n"
    ops <-
      mkDepsPlanOps
        (listFixed ["0.90.0", "0.84.0"])
        (\_ -> pure (FileBody "module x\ngo 1.26.5\n"))
        unusedNpm
        unusedBun
        unusedCargo
        (Just tmp)
    cache <- disabledCache
    let locals =
          [ Ebuild "dev-util" "crush" "0.84.0" (crushDir </> "crush-0.84.0.ebuild"),
            Ebuild "dev-util" "crush" "0.80.0" (crushDir </> "crush-0.80.0.ebuild")
          ]
        e =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "crush",
              pePN = "crush",
              peLocal = parseEbuildVersion "0.84.0",
              pePath = crushDir </> "crush-0.84.0.ebuild"
            }
    report <-
      checkPackageDeps
        noopMultiHandle
        (fetching unusedFetch)
        ops
        cache
        e
        locals
        (GitHub "charmbracelet" "crush" "v")
        (Go Nothing)
        Set.empty
    case reportStatus report of
      Outdated lines_ -> do
        assertTrue
          "lane gap still emitted"
          (parseEbuildVersion "0.90.0" `elem` [to | OutdatedLine {olTo = to} <- lines_])
        assertTrue
          "no guessed removal"
          (not (any ("-> removed" `T.isInfixOf`) (formattedReport report)))
        assertTrue "a partial failure" (isJust (reportFailure report))
        assertEq "no warning" [] (reportWarnings report)
      other ->
        assertFailure $ "expected gaps plus keep error, got " <> show other

------------------------------------------------------------------------
-- Leftover versions (GitMvAndManifest without release channels)
------------------------------------------------------------------------

-- | Write one ebuild of the overlay and return it.
writeOverlayEbuild :: FilePath -> (T.Text, T.Text, T.Text, T.Text) -> IO Ebuild
writeOverlayEbuild root (cat, pn, pv, body) = do
  let pkgDir = root </> T.unpack cat </> T.unpack pn
      file = pkgDir </> T.unpack (pn <> "-" <> pv <> ".ebuild")
  createDirectoryIfMissing True pkgDir
  TIO.writeFile file body
  TIO.writeFile (pkgDir </> "Manifest") "DIST x 1\n"
  pure (Ebuild cat pn pv file)

bunVersion, denoVersion :: T.Text -> (T.Text, T.Text, T.Text, T.Text)
bunVersion pv = ("dev-lang", "bun-bin", pv, "EAPI=8\nKEYWORDS=\"~amd64 ~arm64\"\n")
denoVersion pv = ("dev-lang", "deno-bin", pv, "EAPI=8\nKEYWORDS=\"~amd64 ~arm64\"\n")

-- | An ebuild of another package with this dependency.
requiring :: T.Text -> T.Text -> (T.Text, T.Text, T.Text, T.Text)
requiring pn atom = ("dev-util", pn, "1.0.0", "EAPI=8\nBDEPEND=\"" <> atom <> "\"\n")

data OutdatedRun = OutdatedRun
  { orPrinted :: [T.Text],
    orLogged :: [(Severity, T.Text)],
    orReport :: UpdateReport,
    -- | Why the command exits with status 1.
    orFailure :: Maybe T.Text,
    -- | How the row of the package ended.
    orRow :: [T.Text]
  }

-- | @outdated@ for the package of the first ebuilds, printing and logging
-- included, when upstream reports the given version. The other ebuilds are
-- in the overlay but not selected.
runLeftoverOutdated ::
  FilePath ->
  T.Text ->
  [(T.Text, T.Text, T.Text, T.Text)] ->
  [(T.Text, T.Text, T.Text, T.Text)] ->
  IO OutdatedRun
runLeftoverOutdated root upstream selected others = do
  ebuilds <- mapM (writeOverlayEbuild root) selected
  mapM_ (writeOverlayEbuild root) others
  outdatedAt root (Right (fetched (parseEbuildVersion upstream))) ebuilds

outdatedAt :: FilePath -> Either T.Text Fetched -> [Ebuild] -> IO OutdatedRun
outdatedAt root upstream ebuilds = do
  printed <- newIORef []
  logged <- newIORef []
  rows <- newIORef []
  latch <- newGitHubLatch
  cache <- disabledCache
  ops <- mkDepsPlanOps (listFixed []) unusedGoMod unusedNpm unusedBun unusedCargo (Just root)
  let add ref x = atomicModifyIORef' ref (\xs -> (xs <> [x], ()))
      mh = noopMultiHandle {mhSuccess = \_ -> add rows "success", mhFail = \_ reason -> add rows reason, mhSkip = \_ reason -> add rows ("skipped: " <> reason)}
  reports <- checkOverlayWithDepsPlan 2 mh (\_ -> pure upstream) ops cache ebuilds
  failure <-
    usingLoggerT (LogAction (\m -> add logged (msgSeverity m, msgText m))) $
      reportOutdated (add printed) (\_ -> pure []) latch reports
  report <- case reports of
    [r] -> pure r
    _ -> assertFailure ("expected one report, got " <> show reports)
  run <- OutdatedRun <$> readIORef printed <*> readIORef logged <*> pure report <*> pure failure <*> readIORef rows
  assertEq "an error is logged when the command fails, and only then" (isJust failure) (Error `elem` map fst (orLogged run))
  pure run

testLeftoverPinnedStays :: IO ()
testLeftoverPinnedStays =
  withSystemTempDirectory "om-leftover-pin" $ \tmp -> do
    let versions = map bunVersion ["1.3.14", "1.4.2-r1", "1.4.4", "1.5.0"]
        pins =
          [ requiring "opencode" "~dev-lang/bun-bin-1.4.4",
            requiring "ralph-tui" ">=dev-lang/bun-bin-1.3.6:0"
          ]
        expected = ["dev-lang/bun-bin 1.3.14 -> removed", "dev-lang/bun-bin 1.4.2 -> removed"]
    run <- runLeftoverOutdated tmp "1.5.0" versions pins
    assertEq "only the unneeded versions, oldest first" expected (orPrinted run)
    assertEq "nothing logged" [] (orLogged run)
    assertEq "row" ["success"] (orRow run)
    assertTrue "the package has work" (reportNeedsWork (orReport run))
    -- In a Git work tree the committed ebuilds decide.
    ebuilds <- mapM (writeOverlayEbuild tmp) versions
    committed <- withSignedRepo tmp $ \_ -> outdatedAt tmp (Right (fetched (parseEbuildVersion "1.5.0"))) ebuilds
    assertEq "same from the committed tree" expected (orPrinted committed)

testLeftoverMinimumKeepsNothing :: IO ()
testLeftoverMinimumKeepsNothing =
  withSystemTempDirectory "om-leftover-min" $ \tmp -> do
    run <-
      runLeftoverOutdated
        tmp
        "1.5.0"
        (map bunVersion ["1.4.2", "1.5.0", "1.3.14", "1.4.4"])
        [requiring "ralph-tui" ">=dev-lang/bun-bin-1.3.6:0"]
    assertEq
      "everything except the newest"
      ["dev-lang/bun-bin 1.3.14 -> removed", "dev-lang/bun-bin 1.4.2 -> removed", "dev-lang/bun-bin 1.4.4 -> removed"]
      (orPrinted run)

testLeftoverAddedByHand :: IO ()
testLeftoverAddedByHand =
  withSystemTempDirectory "om-leftover-hand" $ \tmp -> do
    run <- runLeftoverOutdated tmp "2.9.10" (map denoVersion ["2.9.8", "2.9.10"]) []
    assertEq "not limited to bun-bin" ["dev-lang/deno-bin 2.9.8 -> removed"] (orPrinted run)

testLeftoverLiveStays :: IO ()
testLeftoverLiveStays =
  withSystemTempDirectory "om-leftover-live" $ \tmp -> do
    run <- runLeftoverOutdated tmp "2.9.10" (map denoVersion ["2.9.8", "2.9.10", "9999"]) []
    assertEq "neither the live nor the newest version" ["dev-lang/deno-bin 2.9.8 -> removed"] (orPrinted run)

testLeftoverAfterVersionLine :: IO ()
testLeftoverAfterVersionLine =
  withSystemTempDirectory "om-leftover-newer" $ \tmp -> do
    run <-
      runLeftoverOutdated
        tmp
        "1.5.1"
        (map bunVersion ["1.3.14", "1.4.4", "1.5.0"])
        [requiring "opencode" "~dev-lang/bun-bin-1.4.4"]
    assertEq
      "version line first, no line for the pinned version"
      ["dev-lang/bun-bin 1.5.0 -> 1.5.1", "dev-lang/bun-bin 1.3.14 -> removed"]
      (orPrinted run)

testLeftoverAhead :: IO ()
testLeftoverAhead =
  withSystemTempDirectory "om-leftover-ahead" $ \tmp -> do
    run <- runLeftoverOutdated tmp "1.4.4" (map bunVersion ["1.3.14", "1.5.0"]) []
    assertEq "the newest stays" ["dev-lang/bun-bin 1.3.14 -> removed"] (orPrinted run)
    assertEq
      "usual warning"
      [(Warning, "dev-lang/bun-bin is ahead of upstream (1.5.0 > 1.4.4)")]
      (orLogged run)

-- | An ebuild whose requirements cannot be parsed.
unreadableEbuild :: (T.Text, T.Text, T.Text, T.Text)
unreadableEbuild = ("dev-util", "needs-bun", "1.0.0", "EAPI=8\nDEPEND=\"unterminated\n")

testLeftoverUnreadable :: IO ()
testLeftoverUnreadable =
  withSystemTempDirectory "om-leftover-unreadable" $ \tmp -> do
    let versions = map bunVersion ["1.3.14", "1.5.0"]
        onlyError label run = do
          assertEq (label <> ": exit reason") (Just "1 package failed: dev-lang/bun-bin") (orFailure run)
          assertTrue (label <> ": no removal line") (not (any ("-> removed" `T.isSuffixOf`) (orPrinted run)))
          assertTrue (label <> ": no leftovers") (null (reportLeftovers (orReport run)))
          case orLogged run of
            [(Error, msg)] -> do
              assertTrue (label <> ": names the package") ("dev-lang/bun-bin: " `T.isPrefixOf` msg)
              assertEq (label <> ": row fails with the same reason") [T.drop (T.length "dev-lang/bun-bin: ") msg] (orRow run)
            other -> assertFailure (label <> ": expected one error, got " <> show other)
    current <- runLeftoverOutdated tmp "1.5.0" versions [unreadableEbuild]
    onlyError "current" current
    case reportStatus (orReport current) of
      FetchError err -> assertEq "row fails" [err] (orRow current)
      other -> assertFailure ("expected an error report, got " <> show other)
    behind <- runLeftoverOutdated tmp "1.5.1" versions [unreadableEbuild]
    onlyError "behind" behind
    assertEq "version line stays" ["dev-lang/bun-bin 1.5.0 -> 1.5.1"] (orPrinted behind)

testLeftoverUnorderedVersion :: IO ()
testLeftoverUnorderedVersion =
  withSystemTempDirectory "om-leftover-raw" $ \tmp -> do
    run <- runLeftoverOutdated tmp "1.5.0" (map bunVersion ["1.5.0", "1.4.0_beta2"]) []
    assertEq "no line" [] (orPrinted run)
    assertTrue
      "error for the package"
      ((Error, "dev-lang/bun-bin: incomparable local version: 1.4.0_beta2") `elem` orLogged run)

-- | Reading the keep-set of this overlay fails, so it was not read.
testLeftoverOneVersionReadsNothing :: IO ()
testLeftoverOneVersionReadsNothing =
  withSystemTempDirectory "om-leftover-one" $ \tmp -> do
    run <- runLeftoverOutdated tmp "1.5.0" [bunVersion "1.5.0"] [unreadableEbuild]
    assertEq "nothing printed" [] (orPrinted run)
    assertEq "nothing logged" [] (orLogged run)
    revisions <- runLeftoverOutdated tmp "1.5.0" (map bunVersion ["1.5.0", "1.5.0-r1"]) [unreadableEbuild]
    assertEq "revisions are one version" [] (orLogged revisions)

headReport :: PackageKey -> [UpdateReport] -> UpdateReport
headReport key reports =
  case [r | r <- reports, reportKey r == key] of
    (r : _) -> r
    [] ->
      UpdateReport
        { reportKey = key,
          reportStatus = FetchError "missing report",
          reportWarnings = [],
          reportPartialFailure = Nothing,
          reportLeftovers = []
        }

testListVersionsSuccessCache :: IO ()
testListVersionsSuccessCache = do
  fetchCount <- newIORef (0 :: Int)
  let src = GitHub "o" "r" "v"
      vers = taggedVersions src [parseEbuildVersion "1.0.0"]
      base _ = do
        n <- atomicModifyIORef' fetchCount (\c -> (c + 1, c + 1))
        if n == 1
          then pure (Left "transient")
          else pure (Right vers)
  cached <- withListVersionsSuccessCache base
  r1 <- cached src
  r2 <- cached src
  r3 <- cached src
  fetches <- readIORef fetchCount
  assertEq "Left is not stored" (Left "transient") r1
  assertEq "retry succeeds" (Right vers) r2
  assertEq "success is reused" (Right vers) r3
  assertEq "one retry after Left then cache hit" 2 fetches

------------------------------------------------------------------------
-- Release channels (dev-util/claude-code-bin)
------------------------------------------------------------------------

claudeKey :: PackageKey
claudeKey = mkPackageKey "dev-util" "claude-code-bin"

-- | A claude-code-bin package directory holding these versions.
writeClaudeOverlay :: FilePath -> [T.Text] -> IO [Ebuild]
writeClaudeOverlay root pvs = do
  let pkgDir = root </> "dev-util" </> "claude-code-bin"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile (pkgDir </> "Manifest") "DIST x 1\n"
  mapM
    ( \pv -> do
        let file = pkgDir </> ("claude-code-bin-" <> T.unpack pv <> ".ebuild")
        TIO.writeFile file "EAPI=8\nKEYWORDS=\"-* ~amd64 ~arm64\"\n"
        pure (Ebuild "dev-util" "claude-code-bin" pv file)
    )
    pvs

-- | The production Http fetcher against fake channel feeds: each feed is a
-- status and a body.
claudeFeeds :: (Int, String) -> (Int, String) -> IO (UpdateSource -> IO (Either T.Text EbuildVersion))
claudeFeeds latest stable = do
  let http req =
        pure . Right $ case BSC.unpack (path req) of
          "/claude-code-releases/latest" -> uncurry fakeResponse (fmap LBSC.pack latest)
          "/claude-code-releases/stable" -> uncurry fakeResponse (fmap LBSC.pack stable)
          _ -> fakeResponse 404 ""
  pure (fetchHttpWithHttp http)

runClaudeOutdated :: [T.Text] -> (Int, String) -> (Int, String) -> IO UpdateReport
runClaudeOutdated = runClaudeBeside []

-- | 'runClaudeOutdated' with other ebuilds in the overlay.
runClaudeBeside :: [(T.Text, T.Text, T.Text, T.Text)] -> [T.Text] -> (Int, String) -> (Int, String) -> IO UpdateReport
runClaudeBeside others pvs latest stable =
  withSystemTempDirectory "om-claude-channels" $ \tmp -> do
    mapM_ (writeOverlayEbuild tmp) others
    ebuilds <- writeClaudeOverlay tmp pvs
    fetch <- claudeFeeds latest stable
    ops <- mkDepsPlanOps (listFixed []) unusedGoMod unusedNpm unusedBun unusedCargo (Just tmp)
    cache <- disabledCache
    reports <- checkOverlayWithDepsPlan 2 noopMultiHandle (fetching fetch) ops cache ebuilds
    pure (headReport claudeKey reports)

testChannelOutdatedBothBehind :: IO ()
testChannelOutdatedBothBehind = do
  report <- runClaudeOutdated ["2.1.354", "2.1.345"] (200, "2.1.355\n") (200, "2.1.352\n")
  assertEq
    "labelled lines in policy order"
    [ "dev-util/claude-code-bin 2.1.354 -> 2.1.355 (latest)",
      "dev-util/claude-code-bin 2.1.345 -> 2.1.352 (stable)"
    ]
    (formattedReport report)
  assertEq "no warning" [] (reportWarnings report)

testChannelOutdatedLatestOnly :: IO ()
testChannelOutdatedLatestOnly = do
  report <- runClaudeOutdated ["2.1.354", "2.1.345"] (200, "2.1.355") (200, "2.1.345")
  assertEq
    "single line"
    ["dev-util/claude-code-bin 2.1.354 -> 2.1.355 (latest)"]
    (formattedReport report)

testChannelOutdatedCatchUp :: IO ()
testChannelOutdatedCatchUp = do
  report <- runClaudeOutdated ["2.1.356", "2.1.352"] (200, "2.1.356") (200, "2.1.356")
  assertEq
    "removal only"
    ["dev-util/claude-code-bin 2.1.352 -> removed"]
    (formattedReport report)

testChannelOutdatedFeed503 :: IO ()
testChannelOutdatedFeed503 = do
  report <- runClaudeOutdated ["2.1.354", "2.1.345"] (200, "2.1.355") (503, "unavailable")
  case reportStatus report of
    FetchError err -> do
      assertTrue "names the channel" ("stable channel" `T.isInfixOf` err)
      assertTrue "names the status" ("HTTP 503" `T.isInfixOf` err)
    other -> assertFailure ("expected a fetch error, got " <> show other)
  assertEq "no lines from a partial result" [] (formattedReport report)
  empty <- runClaudeOutdated ["2.1.354", "2.1.345"] (200, "2.1.355") (200, "  \n")
  case reportStatus empty of
    FetchError _ -> pure ()
    other -> assertFailure ("empty body: expected a fetch error, got " <> show other)

testChannelOutdatedAhead :: IO ()
testChannelOutdatedAhead = do
  report <- runClaudeOutdated ["2.1.356", "2.1.352"] (200, "2.1.355") (200, "2.1.352")
  assertEq "no line" [] (formattedReport report)
  assertEq "status" (Ok (parseEbuildVersion "2.1.356")) (reportStatus report)
  assertEq
    "ahead warning"
    ["latest channel is ahead of upstream (2.1.356 > 2.1.355)"]
    (reportWarnings report)
  assertEq "being ahead is no failure" Nothing (reportFailure report)

-- | The removal of 2.1.340 depends on an ebuild that cannot be parsed.
testChannelOutdatedKeepFailure :: IO ()
testChannelOutdatedKeepFailure = do
  report <- runClaudeBeside [unreadableEbuild] ["2.1.354", "2.1.345", "2.1.340"] (200, "2.1.355") (200, "2.1.345")
  assertEq "the version line stays" ["dev-util/claude-code-bin 2.1.354 -> 2.1.355 (latest)"] (formattedReport report)
  assertTrue "a partial failure" (isJust (reportFailure report))
  assertEq "no warning" [] (reportWarnings report)

------------------------------------------------------------------------
-- Unsupported packages
------------------------------------------------------------------------

testUnsupportedNotFetched :: T.Text -> T.Text -> T.Text -> IO ()
testUnsupportedNotFetched cat pn pv =
  withSystemTempDirectory "om-unsupported" $ \tmp -> do
    let pkgDir = tmp </> T.unpack cat </> T.unpack pn
        file = pkgDir </> T.unpack (pn <> "-" <> pv <> ".ebuild")
        key = mkPackageKey cat pn
    createDirectoryIfMissing True pkgDir
    TIO.writeFile file "EAPI=8\n"
    rows <- newIORef []
    let record kind k reason = atomicModifyIORef' rows (\acc -> (acc <> [(kind, k, reason)], ()))
        mh =
          noopMultiHandle
            { mhSuccess = \k -> record ("success" :: T.Text) k "",
              mhSkip = record "skip",
              mhFail = record "fail"
            }
        fetch src = fail ("an Unsupported package was fetched: " <> show src)
    ops <- mkDepsPlanOps (listFixed []) unusedGoMod unusedNpm unusedBun unusedCargo (Just tmp)
    cache <- disabledCache
    reports <- checkOverlayWithDepsPlan 2 mh fetch ops cache [Ebuild cat pn pv file]
    let report = headReport key reports
    case reportStatus report of
      SkippedUnsupported _ -> pure ()
      other -> assertFailure ("expected an unsupported skip, got " <> show other)
    assertEq "no stdout line" [] (formattedReport report)
    assertEq "no warning" [] (reportWarnings report)
    assertEq "row finishes as unsupported" [("skip", key, "unsupported")] =<< readIORef rows

-- | @outdated@ logs its "no update source" warning for this status.
testUnmappedStillUnconfigured :: IO ()
testUnmappedStillUnconfigured = do
  rows <- newIORef []
  let key = mkPackageKey "dev-util" "acct-user"
      mh = noopMultiHandle {mhFail = \k reason -> atomicModifyIORef' rows (\acc -> (acc <> [(k, reason)], ()))}
      fetch src = fail ("an unmapped package was fetched: " <> show src)
  ops <- mkDepsPlanOps (listFixed []) unusedGoMod unusedNpm unusedBun unusedCargo Nothing
  cache <- disabledCache
  reports <- checkOverlayWithDepsPlan 2 mh fetch ops cache [Ebuild "dev-util" "acct-user" "1.0" "/tmp/acct-user-1.0.ebuild"]
  assertEq "status" Unconfigured (reportStatus (headReport key reports))
  assertEq "row" [(key, "unconfigured")] =<< readIORef rows

------------------------------------------------------------------------
-- Release channels: update plan
------------------------------------------------------------------------

claudeEntryAt :: [Ebuild] -> PackageEntry
claudeEntryAt locals =
  case locals of
    e : _ ->
      PackageEntry
        { peKey = claudeKey,
          pePN = "claude-code-bin",
          peLocal = parseEbuildVersion (ebuildVersion e),
          pePath = ebuildPath e
        }
    [] -> entry "dev-util" "claude-code-bin" "0"

channelPlanEnv :: (UpdateSource -> IO (Either T.Text EbuildVersion)) -> DepsPlanOps -> CheckCacheHandle -> PlanEnv
channelPlanEnv fetch ops cache =
  PlanEnv
    { peFetcher = fetching fetch,
      peDepsPlanOps = ops,
      peCheckCache = cache,
      peNetJobs = 1,
      peMulti = noopMultiHandle,
      peSelectedKeys = [claudeKey],
      peObserveTree = withNewTreeLock
    }

planClaude :: [T.Text] -> (UpdateSource -> IO (Either T.Text EbuildVersion)) -> CheckCacheHandle -> FilePath -> IO PackagePlanResult
planClaude pvs fetch cache tmp = do
  locals <- writeClaudeOverlay tmp pvs
  planClaudeAt locals fetch cache tmp

planClaudeAt :: [Ebuild] -> (UpdateSource -> IO (Either T.Text EbuildVersion)) -> CheckCacheHandle -> FilePath -> IO PackagePlanResult
planClaudeAt locals fetch cache tmp = do
  ops <- mkDepsPlanOps (listFixed []) unusedGoMod unusedNpm unusedBun unusedCargo (Just tmp)
  planPackage (channelPlanEnv fetch ops cache) (groupByPackage locals) (claudeEntryAt locals)

testChannelPlanCached :: IO ()
testChannelPlanCached =
  withSystemTempDirectory "om-claude-plan" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        ttl = CacheTtl (5 * 60)
    locals <- writeClaudeOverlay overlay ["2.1.354", "2.1.345"]
    fetch <- claudeFeeds (200, "2.1.355") (200, "2.1.352")
    now <- getCurrentTime
    (cache, _) <- openCheckCacheAt (pure now) (Just cacheDir) ttl False overlay
    first <- planClaudeAt locals fetch cache overlay
    flushCheckCache cache
    (cache2, _) <- openCheckCacheAt (pure (addUTCTime 60 now)) (Just cacheDir) ttl False overlay
    let noFetch src = fail ("a channel feed was fetched within the TTL: " <> show src)
    second <- planClaudeAt locals noFetch cache2 overlay
    case first of
      PlanNeedsWork _ (PlannedChannels ChannelsWork {pchTargets = targets, pchPlan = plan}) -> do
        assertEq
          "targets"
          [ChannelTarget "latest" (parseEbuildVersion "2.1.355"), ChannelTarget "stable" (parseEbuildVersion "2.1.352")]
          targets
        assertEq
          "one line per channel"
          [ ("latest", parseEbuildVersion "2.1.354", parseEbuildVersion "2.1.355"),
            ("stable", parseEbuildVersion "2.1.345", parseEbuildVersion "2.1.352")
          ]
          [(clLabel l, clFrom l, clTo l) | l <- cpLines plan]
      other -> assertFailure ("expected channel work, got " <> show other)
    assertEq "the cached plan matches" first second

testChannelPlanCurrent :: IO ()
testChannelPlanCurrent =
  withSystemTempDirectory "om-claude-plan-current" $ \tmp -> do
    fetch <- claudeFeeds (200, "2.1.355") (200, "2.1.352")
    cache <- disabledCache
    result <- planClaude ["2.1.355", "2.1.352"] fetch cache tmp
    case result of
      PlanSoftSkip _ reason -> assertTrue "names the channels" ("release channel" `T.isInfixOf` reason)
      other -> assertFailure ("expected a soft skip, got " <> show other)

testChannelPlanRemovalOnly :: IO ()
testChannelPlanRemovalOnly =
  withSystemTempDirectory "om-claude-plan-removal" $ \tmp -> do
    fetch <- claudeFeeds (200, "2.1.356") (200, "2.1.356")
    cache <- disabledCache
    result <- planClaude ["2.1.356", "2.1.352"] fetch cache tmp
    case result of
      PlanNeedsWork _ (PlannedChannels ChannelsWork {pchPlan = plan}) -> do
        assertEq "no channel line" [] (cpLines plan)
        assertEq "the old stable is extra" [parseEbuildVersion "2.1.352"] (cpExtras plan)
      other -> assertFailure ("expected prune work, got " <> show other)

testChannelBareName :: IO ()
testChannelBareName = do
  let claude = entry "dev-util" "claude-code-bin" "2.1.355"
      acp = entry "dev-util" "claude-agent-acp" "0.119.0"
      inventory = map peKey [acp, claude]
  assertEq "bare" (Right [claudeKey]) (resolveTargets inventory ["claude-code-bin"])
  assertEq "qualified" (Right [claudeKey]) (resolveTargets inventory ["dev-util/claude-code-bin"])
