{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

module Test.Progress (unitTests, integrationTests) where

import CLI.Jobs
  ( GrantState (..),
    ReadySnapshot (..),
    SharedWork (..),
    SmokeStage (..),
    WaitReason (..),
    mapConcurrentlyN,
    newWorkBudget,
    withWorkSlot,
    workBudgetCapacity,
  )
import CLI.Parser (ColorMode (..), resolveVerbosity)
import CLI.Parser qualified as V
import CLI.Progress
  ( ActiveJob (..),
    DrawPlan (..),
    JobRow (..),
    MultiHandle (..),
    MultiState (..),
    PanelIO (..),
    ProgressConfig (..),
    StepHandle (..),
    TerminalSize (..),
    atVersion,
    clearBytes,
    defaultPanelIO,
    detachActivePanel,
    frameBytes,
    mhStatus,
    mhWait,
    mkProgressConfig,
    multiHandle,
    noopMultiHandle,
    pauseActivePanel,
    planDraw,
    renderMulti,
    renderTimedMulti,
    resumeActivePanel,
    runProgressStep,
    withMultiProgressIO,
    withStepProgressIO,
    writeStopNotice,
  )
import CLI.TerminalSize (windowSize)
import Colog (LogAction (..), Message, Msg (..))
import Colog qualified as C
import Config.Loader (ConfigError (..), loadConfig)
import Config.Types (OverlayConfig (..))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (mapConcurrently, race, wait, withAsync)
import Control.Concurrent.MVar (MVar, newEmptyMVar, newMVar, putMVar, readMVar, takeMVar, tryPutMVar, tryTakeMVar)
import Control.Exception (IOException, SomeException, bracket, finally, throwIO, try)
import Control.Monad (forM_, forever, replicateM_, unless, void, when)
import Data.Aeson (eitherDecodeStrict')
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as BS
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isInfixOf, isPrefixOf, isSuffixOf, nub, sort, sortBy, tails)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, isNothing)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Text.IO qualified as TIO
import GHC.IO.Exception (IOErrorType (..), IOException (..))
import GHC.Stack (callStack)
import Logging.Bootstrap
  ( fmtMessageColored,
    mkLogHold,
    showSeverityColored,
    verbosityToSeverity,
  )
import Metrics.Core (Outcome (..), noopMetrics)
import Overlay.Discovery
  ( DiscoveryError (..),
    collectEbuilds,
    parseEbuildFileName,
  )
import Overlay.Types (Ebuild (..), ebuildAtom)
import Overlay.Validation (validateOverlay)
import Overlay.Version
  ( EbuildVersion (..),
    comparePV,
    parseEbuildVersion,
    prettyVersion,
  )
import Smoke.Type (SmokeType (..))
import System.Directory (createDirectoryIfMissing, doesFileExist, makeAbsolute)
import System.Exit (exitFailure)
import System.FilePath (takeDirectory, (</>))
import System.IO (BufferMode (..), Handle, IOMode (..), hClose, hFlush, hPutStrLn, hSetBuffering, openFile, stderr, withFile)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Terminal (getSlaveTerminalName, openPseudoTerminal)
import System.Posix.Types (Fd)
import System.Process (callProcess, createPipe)
import System.Timeout (timeout)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Support (fullyReleased, mkTestApplyEnv, unusedVendorOps)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Apply
  ( ApplyEnv (..),
    EbuildRunner,
    applyPackagePhase1Tracked,
    foldExitHardFail,
  )
import Update.Apply.Errors
  ( ApplyUnitError (..),
    applyUnitErrorMessage,
    applyUnitHardFail,
  )
import Update.Apply.TestSupport
  ( applyPackagePhase1,
    contentFixNeeded,
    fullPathMaterializeSteps,
    goPublishAndOverlay,
    markSuccessLinesReused,
    materializePlan,
    materializeStepTotalUpper,
    newEbuildFileName,
    renderPVNoRev,
    reusePathMaterializeSteps,
    reviseMaterializeStepTotal,
    signedOverlayCommit,
  )
import Update.Assets.Hash (FileDigests (..), digestSHA512, hashBytes, sidecarLine)
import Update.Assets.Layout (cratesTarballName, depsTarballName, vendorTarballName)
import Update.Assets.Release
  ( ReleaseAsset (..),
    ReleaseInfo (..),
    ReleaseOps (..),
    findAssetByName,
    lookupNamedAsset,
    parseReleaseInfo,
  )
import Update.Auth (resolveGitHubTokenWith)
import Update.Bun.Cache (productionBunCacheOps)
import Update.Cargo.Crates (productionCargoOps)
import Update.Cargo.Msrv
  ( combineMsrv,
    normalizeRustVersion,
    parseRustMinVerFromEbuild,
    parseRustVersionField,
  )
import Update.Check (PackageEntry (..), groupNewest)
import Update.Deps.Plan (DepsPlanOps (..), productionDepsPlanOps)
import Update.EbuildEdit
  ( assetsSrcUriParameterized,
    ebuildHasDevLangGoBdepend,
    ebuildNeedsCargoContentFix,
    ebuildNeedsContentFix,
    ensureCargoAssetsSrcUri,
    ensureGoBdepend,
    ensureNodejsBdepend,
    ensureRustMinVer,
    goBdependAtom,
    goBdependMatches,
    keywordsMatch,
    manifestHasVendorDist,
    nextRevisionVersion,
    nodejsBdependMatches,
    parameterizeAssetsSrcUri,
    parseManifestVendorSHA512,
    setKeywords,
    writeVersionForPlannedPV,
  )
import Update.Engines (parseEnginesMinimum)
import Update.Git (GitOps (..))
import Update.GitHub (stripAndParse)
import Update.Go.Lanes
  ( GapLine (..),
    LaneId (..),
    LaneTarget (..),
    PlanError (..),
    PlannedEbuild (..),
    RuntimeLanePlan (..),
    VersionCandidate (..),
    assembleKeywords,
    buildGapLines,
    collapsePlannedEbuilds,
    extrasToDelete,
    filterCandidateVersions,
    laneLabel,
    laneLabelWith,
    ltLane,
    maxVersionUnder,
    missingTargets,
    planErrorMessage,
    planFromTargets,
    planNeedsWork,
    selectAllLaneTargets,
    zeroPlannedPVsError,
    pattern LaneAmd64Plain,
    pattern LaneAmd64Tilde,
    pattern LaneArm64Plain,
    pattern LaneArm64Tilde,
  )
import Update.Go.ModFetch (GoModKey (..), withGoModCache)
import Update.Go.Plan
  ( PlanOps (..),
    PlanProgress (..),
    noopPlanProgress,
    planGoPackage,
    planGoPackageWithProgress,
  )
import Update.Go.Vendor
  ( VendorOps (..),
    VendorProgress (..),
    VendorResult (..),
    buildVendorTarball,
    noopVendorProgress,
  )
import Update.Go.Version
  ( compareGoVersions,
    enrichGoModDownloadError,
    goVersionTooOldMessage,
    hostMeetsGoRequirement,
    looksLikeToolchainError,
    parseGoModGoDirective,
    parseGoVersionOutput,
    parseGoVersionToken,
  )
import Update.GpgAgent
  ( GpgAgentOps (..),
    Keygrip (..),
    ensureGpgReady,
    newGpgHandle,
    parseKeyinfoCached,
    parseSignCapableKeygrip,
    pinentryChildEnv,
    teardownGpgHandle,
  )
import Update.Hardcoded (lookupHardcoded, lookupPolicy)
import Update.Materialize
  ( ensuringMaterializeImageStatus,
    waitingOnMaterializeImage,
  )
import Update.Md5Cache
  ( EgencacheRequest (..),
    GencacheAction (..),
    PackageCacheIssue (..),
    VersionCacheStatus (..),
    buildRepositoriesConfiguration,
    cacheFilePath,
    checkLayoutCacheFormats,
    classifyVersionCache,
    decideGencacheAction,
    ebuildFileMd5,
    gencachePackages,
    inspectPackageCache,
    listNonLiveEbuildVersions,
    packageCacheGateError,
    readCacheMd5Field,
  )
import Update.Npm.Cache (productionNpmCacheOps)
import Update.OverlayWaves
  ( committingOverlayStatus,
    regeneratingManifestStatus,
  )
import Update.Preflight (checkToolsOnPath, goAssetsRequiredTools, updateRequiredTools)
import Update.Resolve (resolveSource)
import Update.Runtime.Ceilings
  ( ArchCeilings (..),
    RuntimeCeilings (..),
    RuntimeEbuildMeta (..),
    computeCeilings,
    discoverGoCeilingsWith,
    emptyCeilings,
    isLiveRuntimeVersion,
    keywordsHasBare,
    keywordsHasTildeOrBare,
    mergeCeilingsMax,
    normalizeArchToken,
    parseKeywordsField,
    parseRuntimeEbuildMeta,
  )
import Update.Shutdown (StopSignal (..), beginStep, newShutdownWith, registerPress, stoppingHeader, waitingText, watchdogTick, withWaitReporter)
import Update.SshAgent
  ( SshAgentOps (..),
    SshSession (..),
    ensureSshAgent,
  )
import Update.Targets (TargetError (..), resolveTargetToken, resolveTargets)
import Update.Types
  ( ApplyOutcome (..),
    EcosystemSpec (..),
    OutdatedLine (..),
    PackageKey (..),
    PackagePolicy (..),
    SuccessLine (..),
    UpdateReport (..),
    UpdateSource (..),
    UpdateStatus (..),
    UpdateTechnique (..),
    mkPackageKey,
    packageKeyText,
  )

-- | Progress UI / state helpers without apply-plan spine.
unitTests :: TestTree
unitTests =
  testGroup
    "Progress"
    [ testCase "Multi Progress State" testMultiProgressState,
      testCase "Header after Ctrl-C" testStopHeader,
      testCase "Rows change after Ctrl-C" testStopRows,
      testCase "Smoke prerequisites track operations, waits, folding and shutdown" testSmokePrerequisites,
      testCase "Stopping takes precedence over suspended and shared grants" testStopGrants,
      testCase "Container removal is slow: the panel shows the step" testSlowRemovalPanel,
      testCase "Multi Progress Skip Vs Fail" testMultiProgressSkipVsFail,
      testCase "Terminal size of a pseudo-terminal" testWindowSize,
      testCase "No terminal size without a size or a terminal" testNoWindowSize,
      testCase "Resize multi" (testResize runMulti),
      testCase "Resize step" (testResize runStep),
      testCase "Apply clocks, suspension and distinct operations" testApplyTimers,
      testCase "Apply timer columns align before height folding" testTimerColumns,
      testCase "Apply timer columns fit or hide as a group" testTimerColumnFit,
      testCase "Plan Draw" testPlanDraw,
      testCase "Frame bytes are synchronized, hide the cursor, and keep the layout" testFrameBytes,
      testCase "Clear bytes show the cursor even for an empty band" testClearBytes,
      testCase "Frame and clear reach an unbuffered handle as UTF-8 builder bytes" testEmitBytes,
      testCase "Host shows the cursor when worker cleanup fails (multi)" (testHostRestoresCursor runMulti),
      testCase "Host shows the cursor when worker cleanup fails (step)" (testHostRestoresCursor runStep),
      testCase "Host shows the cursor after a draw failure" testCursorAfterDrawFailure,
      testCase "A write to a gone terminal detaches the panel (multi)" (testTerminalGoneDetaches runMulti),
      testCase "A write to a gone terminal detaches the panel (step)" (testTerminalGoneDetaches runStep),
      testCase "A detached panel writes nothing, not even at teardown" testDetachStopsWrites,
      testCase "A stop notice is written above a live panel" testStopNoticeAbovePanel,
      testCase "A stop notice does not wait on a stalled panel" testStopNoticeStalledPanel,
      testCase "Pause shows the cursor and resume hides it again" testPauseShowsCursor,
      testCase "Completion while drawing preserves package updates" testDrawOverlap,
      testCase "Sequential preflight counts successful work only" testSequentialCompletion,
      testCase "Rows fit the viewport and restore on growth" testViewport,
      testCase "Rows align their columns within a state group" testColumnAlignment,
      testCase "Alignment yields to single-line fit" testAlignmentFallback,
      testCase "Rows name the version of their current work" testVersionLabels,
      testCase "Multi Progress Draw Throw No Hang" testMultiProgressDrawThrowNoHang,
      testCase "Multi Progress Body Throw No Hang" testMultiProgressBodyThrowNoHang,
      testCase "Multi Progress Panel Fail Success" testMultiProgressPanelFailSuccess,
      testCase "Step Progress Draw Throw No Hang" testStepProgressDrawThrowNoHang,
      testCase "Step Progress Body Throw No Hang" testStepProgressBodyThrowNoHang,
      testCase "Step Progress Panel Fail Success" testStepProgressPanelFailSuccess,
      testCase "Pause Clear Throw Lock Not Stuck" testPauseClearThrowLockNotStuck,
      testCase "Waiting is not hard-fail chrome" testWaitingNotHardFail,
      testCase "Full-path waiting on ensure is not hard-fail" testWaitingOnEnsureNotHardFail,
      testCase "Ralph stays waiting on bun-bin through Manifest and commit" testRalphWaitsThroughManifestAndCommit,
      testCase "qlot Manifest is visible; Autolith is not waiting on qlot" testQlotManifestVisibleAutolithNotWaiting,
      testCase "node-gyp Manifest is visible; opencode is not waiting on node-gyp" testNodeGypManifestVisibleOpencodeNotWaiting,
      testCase "hk waiting on usage at overlay write; mise not waiting" testHkWaitingOnUsageMiseNot
    ]

-- | Soft-skip handle drives ApplyEnv / PlanOps apply path.
integrationTests :: TestTree
integrationTests =
  testGroup
    "Progress"
    [ testCase "Apply Progress Soft Skip Handle" testApplyProgressSoftSkipHandle
    ]

testMultiProgressState :: IO ()
testMultiProgressState = do
  stateRef <-
    newIORef
      MultiState
        { msLabel = "Checking packages",
          msTotal = 2,
          msSucceeded = 0,
          msJobs = Map.empty,
          msVersions = Map.empty,
          msStopping = Nothing,
          msWaitingOn = Nothing
        }
  let mh = multiHandle stateRef
      k1 = mkPackageKey "app-misc" "foo"
      k2 = mkPackageKey "dev-lang" "bar"
  mhStart mh k1
  mhStart mh k2
  mhStatus mh k1 "fetching"
  mhSteps mh k2 5
  mhStatus mh k2 "probing go.mod"
  mhComplete mh k2 "probing go.mod"
  mhComplete mh k2 "probing go.mod"
  s1 <- readIORef stateRef
  assertEq "top package done still 0" 0 (msSucceeded s1)
  case Map.lookup k1 (msJobs s1) of
    Just (JobActive aj) -> do
      assertEq "single-step total unset" 0 (ajStepTotal aj)
      assertEq "single-step name" "fetching" (ajName aj)
      assertTrue "omit bar when total <= 1" (ajStepTotal aj <= 1)
    _ -> do
      hPutStrLn stderr "expected active job for k1"
      exitFailure
  case Map.lookup k2 (msJobs s1) of
    Just (JobActive aj) -> do
      assertEq "multi step total" 5 (ajStepTotal aj)
      assertEq "multi step done" 2 (ajStepDone aj)
      assertTrue "show bar when total > 1" (ajStepTotal aj > 1)
    _ -> do
      hPutStrLn stderr "expected active job for k2"
      exitFailure
  -- Inner step advances must not bump package-level success counter.
  mhSteps mh k2 4
  mhComplete mh k2 "completed step name"
  s2 <- readIORef stateRef
  assertEq "top still 0 after inner steps" 0 (msSucceeded s2)
  assertEq
    "revised total retains count and description"
    (Just (JobActive (ActiveJob 4 3 "probing go.mod")))
    (Map.lookup k2 (msJobs s2))
  mhSuccess mh k2
  s3 <- readIORef stateRef
  assertEq "package success bumps top" 1 (msSucceeded s3)
  assertTrue "success removes row" (Map.notMember k2 (msJobs s3))
  let frame = renderMulti ColorOff Nothing 0 packageKeyText s1
  assertTrue "frame has package key" ("app-misc/foo" `T.isInfixOf` T.pack frame)
  assertTrue "clean frame has no outcome summary" (not ("succeeded" `isInfixOf` frame))
  assertTrue "frame has step fraction for multi" ("2/5" `T.isInfixOf` T.pack frame)
  -- Single-step row should not include a 0/0-style fraction.
  assertTrue
    "single-step omits 0/0 fraction"
    (not ("0/0" `T.isInfixOf` T.pack frame))

-- | Soft-skip and hard-fail terminals keep distinct chrome; both count as done.

-- | Soft-skip and hard-fail terminals keep distinct chrome; both count as done.
testMultiProgressSkipVsFail :: IO ()
testMultiProgressSkipVsFail = do
  stateRef <-
    newIORef
      MultiState
        { msLabel = "Updating packages",
          msTotal = 3,
          msSucceeded = 0,
          msJobs = Map.empty,
          msVersions = Map.empty,
          msStopping = Nothing,
          msWaitingOn = Nothing
        }
  let mh = multiHandle stateRef
      kSkip = mkPackageKey "app-misc" "skipped"
      kFail = mkPackageKey "dev-lang" "broken"
      kOk = mkPackageKey "dev-util" "ok"
  mhStart mh kSkip
  mhStart mh kFail
  mhStart mh kOk
  mhSkip mh kSkip "already at latest"
  mhFail mh kFail "dirty involved paths"
  mhSuccess mh kOk
  s <- readIORef stateRef
  assertEq "success bumps top" 1 (msSucceeded s)
  assertTrue "success removes row" (Map.notMember kOk (msJobs s))
  case Map.lookup kSkip (msJobs s) of
    Just (JobSkipped reason) ->
      assertEq "skip reason retained" "already at latest" reason
    other -> do
      hPutStrLn stderr ("expected JobSkipped, got: " <> show other)
      exitFailure
  case Map.lookup kFail (msJobs s) of
    Just (JobFailed reason) ->
      assertEq "fail reason retained" "dirty involved paths" reason
    other -> do
      hPutStrLn stderr ("expected JobFailed, got: " <> show other)
      exitFailure
  let frame = T.pack (renderMulti ColorOff Nothing 0 packageKeyText s)
  assertTrue "skip glyph" ("SKIPPED" `T.isInfixOf` frame)
  assertTrue "fail glyph" ("FAILED" `T.isInfixOf` frame)
  assertTrue "skip reason in frame" ("already at latest" `T.isInfixOf` frame)
  assertTrue "fail reason in frame" ("dirty involved paths" `T.isInfixOf` frame)
  assertTrue "skip package key" ("app-misc/skipped" `T.isInfixOf` frame)
  assertTrue "fail package key" ("dev-lang/broken" `T.isInfixOf` frame)
  -- Top done = 1 success + 2 retained terminals
  assertTrue "top done counts skip+fail" ("3/3" `T.isInfixOf` frame)
  -- Color on: skip uses yellow path, fail uses red path (distinct styling).
  let frameOn = T.pack (renderMulti ColorOn Nothing 0 packageKeyText s)
      yellow = "\ESC[93m"
      red = "\ESC[91m"
  assertTrue "skip styling yellow when color on" (yellow `T.isInfixOf` frameOn)
  assertTrue "fail styling red when color on" (red `T.isInfixOf` frameOn)

-- | Waiting rows name the provider, are not hard-fail, and do not count as done.
testWaitingNotHardFail :: IO ()
testWaitingNotHardFail = do
  stateRef <-
    newIORef
      MultiState
        { msLabel = "Updating packages",
          msTotal = 2,
          msSucceeded = 0,
          msJobs = Map.empty,
          msVersions = Map.empty,
          msStopping = Nothing,
          msWaitingOn = Nothing
        }
  let mh = multiHandle stateRef
      bun = mkPackageKey "dev-lang" "bun-bin"
      ralph = mkPackageKey "dev-util" "ralph-tui"
  mhStart mh bun
  mhWait mh ralph "waiting on dev-lang/bun-bin"
  s0 <- readIORef stateRef
  case Map.lookup ralph (msJobs s0) of
    Just (JobWaiting reason) ->
      assertEq "waiting names provider" "waiting on dev-lang/bun-bin" reason
    other -> do
      hPutStrLn stderr ("expected JobWaiting, got: " <> show other)
      exitFailure
  let frame = T.pack (renderMulti ColorOff Nothing 0 packageKeyText s0)
  assertTrue "waiting in frame" ("waiting on dev-lang/bun-bin" `T.isInfixOf` frame)
  assertTrue "ralph key in frame" ("dev-util/ralph-tui" `T.isInfixOf` frame)
  assertTrue "not fail glyph for waiting" (not ("FAILED" `T.isInfixOf` frame))
  assertTrue "panel not complete while waiting" ("0/2" `T.isInfixOf` frame)
  mhStart mh ralph
  s1 <- readIORef stateRef
  case Map.lookup ralph (msJobs s1) of
    Just (JobActive _) -> pure ()
    other -> do
      hPutStrLn stderr ("expected in-flight after admit, got: " <> show other)
      exitFailure

-- | Full-path waiting on materialize image uses waiting chrome, not hard-fail.
testWaitingOnEnsureNotHardFail :: IO ()
testWaitingOnEnsureNotHardFail = do
  stateRef <-
    newIORef
      MultiState
        { msLabel = "Updating packages",
          msTotal = 2,
          msSucceeded = 0,
          msJobs = Map.empty,
          msVersions = Map.empty,
          msStopping = Nothing,
          msWaitingOn = Nothing
        }
  let mh = multiHandle stateRef
      bun = mkPackageKey "dev-lang" "bun-bin"
      crush = mkPackageKey "dev-util" "crush"
  mhStart mh bun
  mhWait mh crush waitingOnMaterializeImage
  mhStatus mh crush ensuringMaterializeImageStatus
  s0 <- readIORef stateRef
  case Map.lookup crush (msJobs s0) of
    Just (JobWaiting reason) ->
      assertEq
        "waiting status updated"
        ensuringMaterializeImageStatus
        reason
    other -> do
      hPutStrLn stderr ("expected JobWaiting, got: " <> show other)
      exitFailure
  let frame = T.pack (renderMulti ColorOff Nothing 0 packageKeyText s0)
  assertTrue
    "ensuring in frame"
    (ensuringMaterializeImageStatus `T.isInfixOf` frame)
  assertTrue "not fail glyph" (not ("FAILED" `T.isInfixOf` frame))
  assertTrue "panel not complete" ("0/2" `T.isInfixOf` frame)

-- | Withheld ralph stays waiting on bun-bin through Manifest regen and commit.
testRalphWaitsThroughManifestAndCommit :: IO ()
testRalphWaitsThroughManifestAndCommit = do
  stateRef <-
    newIORef
      MultiState
        { msLabel = "Updating packages",
          msTotal = 2,
          msSucceeded = 0,
          msJobs = Map.empty,
          msVersions = Map.empty,
          msStopping = Nothing,
          msWaitingOn = Nothing
        }
  let mh = multiHandle stateRef
      bun = mkPackageKey "dev-lang" "bun-bin"
      ralph = mkPackageKey "dev-util" "ralph-tui"
  mhStart mh bun
  mhWait mh ralph "waiting on dev-lang/bun-bin"
  mhStatus mh bun regeneratingManifestStatus
  mhStatus mh bun committingOverlayStatus
  s0 <- readIORef stateRef
  case Map.lookup ralph (msJobs s0) of
    Just (JobWaiting reason) ->
      assertEq
        "ralph still waiting on bun-bin"
        "waiting on dev-lang/bun-bin"
        reason
    other -> do
      hPutStrLn stderr ("expected JobWaiting, got: " <> show other)
      exitFailure
  let frame = T.pack (renderMulti ColorOff Nothing 0 packageKeyText s0)
  assertTrue "waiting in frame" ("waiting on dev-lang/bun-bin" `T.isInfixOf` frame)
  assertTrue "commit status on bun-bin" (committingOverlayStatus `T.isInfixOf` frame)
  assertTrue "not fail glyph" (not ("FAILED" `T.isInfixOf` frame))
  assertTrue "one panel still 0/2" ("0/2" `T.isInfixOf` frame)

-- | qlot Manifest regen is visible; Autolith waits on the image, not qlot.
testQlotManifestVisibleAutolithNotWaiting :: IO ()
testQlotManifestVisibleAutolithNotWaiting = do
  stateRef <-
    newIORef
      MultiState
        { msLabel = "Updating packages",
          msTotal = 2,
          msSucceeded = 0,
          msJobs = Map.empty,
          msVersions = Map.empty,
          msStopping = Nothing,
          msWaitingOn = Nothing
        }
  let mh = multiHandle stateRef
      qlot = mkPackageKey "dev-lisp" "qlot"
      autolith = mkPackageKey "dev-util" "autolith"
  mhStart mh qlot
  mhWait mh autolith waitingOnMaterializeImage
  mhStatus mh qlot regeneratingManifestStatus
  s0 <- readIORef stateRef
  case Map.lookup autolith (msJobs s0) of
    Just (JobWaiting reason) ->
      assertEq
        "autolith waits on image"
        waitingOnMaterializeImage
        reason
    other -> do
      hPutStrLn stderr ("expected JobWaiting, got: " <> show other)
      exitFailure
  let frame = T.pack (renderMulti ColorOff Nothing 0 packageKeyText s0)
  assertTrue "qlot Manifest status" (regeneratingManifestStatus `T.isInfixOf` frame)
  assertTrue
    "autolith not waiting on qlot"
    (not ("waiting on dev-lisp/qlot" `T.isInfixOf` frame))
  assertTrue "image wait in frame" (waitingOnMaterializeImage `T.isInfixOf` frame)
  assertTrue "not fail glyph" (not ("FAILED" `T.isInfixOf` frame))

-- | node-gyp Manifest regen is visible; opencode waits on the image, not node-gyp.
testNodeGypManifestVisibleOpencodeNotWaiting :: IO ()
testNodeGypManifestVisibleOpencodeNotWaiting = do
  stateRef <-
    newIORef
      MultiState
        { msLabel = "Updating packages",
          msTotal = 2,
          msSucceeded = 0,
          msJobs = Map.empty,
          msVersions = Map.empty,
          msStopping = Nothing,
          msWaitingOn = Nothing
        }
  let mh = multiHandle stateRef
      nodeGyp = mkPackageKey "dev-build" "node-gyp"
      opencode = mkPackageKey "dev-util" "opencode"
  mhStart mh nodeGyp
  mhWait mh opencode waitingOnMaterializeImage
  mhStatus mh nodeGyp regeneratingManifestStatus
  s0 <- readIORef stateRef
  case Map.lookup opencode (msJobs s0) of
    Just (JobWaiting reason) ->
      assertEq
        "opencode waits on image"
        waitingOnMaterializeImage
        reason
    other -> do
      hPutStrLn stderr ("expected JobWaiting, got: " <> show other)
      exitFailure
  let frame = T.pack (renderMulti ColorOff Nothing 0 packageKeyText s0)
  assertTrue "node-gyp Manifest status" (regeneratingManifestStatus `T.isInfixOf` frame)
  assertTrue
    "opencode not waiting on node-gyp"
    (not ("waiting on dev-build/node-gyp" `T.isInfixOf` frame))
  assertTrue "image wait in frame" (waitingOnMaterializeImage `T.isInfixOf` frame)
  assertTrue "not fail glyph" (not ("FAILED" `T.isInfixOf` frame))

-- | Atom-closure overlay-write wait names usage; already-closed mise is not
-- waiting; Graph 1 ralph-on-bun-bin chrome is unchanged.
testHkWaitingOnUsageMiseNot :: IO ()
testHkWaitingOnUsageMiseNot = do
  stateRef <-
    newIORef
      MultiState
        { msLabel = "Updating packages",
          msTotal = 4,
          msSucceeded = 0,
          msJobs = Map.empty,
          msVersions = Map.empty,
          msStopping = Nothing,
          msWaitingOn = Nothing
        }
  let mh = multiHandle stateRef
      bun = mkPackageKey "dev-lang" "bun-bin"
      ralph = mkPackageKey "dev-util" "ralph-tui"
      hk = mkPackageKey "dev-util" "hk"
      mise = mkPackageKey "dev-util" "mise"
      usageKey = mkPackageKey "dev-util" "usage"
  mhStart mh bun
  mhWait mh ralph "waiting on dev-lang/bun-bin"
  mhStart mh usageKey
  mhStart mh mise
  mhWait mh hk "waiting on dev-util/usage"
  s0 <- readIORef stateRef
  case Map.lookup hk (msJobs s0) of
    Just (JobWaiting reason) ->
      assertEq "hk waiting names usage" "waiting on dev-util/usage" reason
    other -> do
      hPutStrLn stderr ("expected hk JobWaiting, got: " <> show other)
      exitFailure
  case Map.lookup mise (msJobs s0) of
    Just (JobActive _) -> pure ()
    other -> do
      hPutStrLn stderr ("expected mise in-flight, got: " <> show other)
      exitFailure
  case Map.lookup ralph (msJobs s0) of
    Just (JobWaiting reason) ->
      assertEq "ralph Graph 1 wait unchanged" "waiting on dev-lang/bun-bin" reason
    other -> do
      hPutStrLn stderr ("expected ralph JobWaiting, got: " <> show other)
      exitFailure
  let frame = T.pack (renderMulti ColorOff Nothing 0 packageKeyText s0)
  assertTrue "hk wait in frame" ("waiting on dev-util/usage" `T.isInfixOf` frame)
  assertTrue "ralph wait in frame" ("waiting on dev-lang/bun-bin" `T.isInfixOf` frame)
  assertTrue "single panel" ("Updating packages" `T.isInfixOf` frame)
  assertTrue "not fail glyph for waiting" (not ("FAILED" `T.isInfixOf` frame))

-- | Soft-skip-only package outcomes call mhSkip, not mhFail.
testApplyProgressSoftSkipHandle :: IO ()
testApplyProgressSoftSkipHandle = do
  withSystemTempDirectory "mndz-soft-skip-handle-" $ \tmp -> do
    assetsLock <- newMVar ()
    overlayLock <- newMVar ()
    terminal <- newIORef ([] :: [T.Text])
    let logTerm t = atomicModifyIORef' terminal (\xs -> (t : xs, ()))
        key = mkPackageKey "app-misc" "no-such-policy-pkg"
        entry =
          PackageEntry
            { peKey = key,
              pePN = "no-such-policy-pkg",
              peLocal = parseEbuildVersion "1.0.0",
              pePath = tmp </> "no-such-policy-pkg-1.0.0.ebuild"
            }
        mh =
          MultiHandle
            { mhStopRows = pure (),
              mhHolding = \_ -> pure (),
              mhStopping = \_ -> pure (),
              mhWaitingOn = \_ -> pure (),
              mhStart = \_ -> logTerm "start",
              mhWaitAt = \_ _ _ -> pure (),
              mhStatusAt = \_ _ _ -> pure (),
              mhSteps = \_ _ -> pure (),
              mhComplete = \_ _ -> pure (),
              mhSuccess = \_ -> logTerm "success",
              mhSkip = \_ reason -> logTerm ("skip:" <> reason),
              mhFail = \_ reason -> logTerm ("fail:" <> reason),
              mhMetrics = noopMetrics
            }
        gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head")
            }
        planOps =
          PlanOps
            { poGentooTree = "/nonexistent/gentoo-tree",
              poListVersions = \_ -> pure (Left "unused"),
              poReleases = fullyReleased,
              poFetchGoMod = \_ -> pure (Left "unused"),
              poWorkBudget = error "unused",
              poCeilingsCache = error "unused"
            }
        releaseOps =
          ReleaseOps
            { roGetReleaseByTag = \_ _ _ -> pure (Right Nothing),
              roDownloadAsset = \_ _ -> pure (Left "unused"),
              roCreateReleaseWithAssets = \_ _ -> pure (Right ())
            }
    env0 <-
      mkTestApplyEnv
        gitOps
        planOps
        (\_ _ -> pure (Right ()))
        releaseOps
        unusedVendorOps
        Nothing
        assetsLock
        overlayLock
    let env = env0 {aeMulti = mh}
    outcomes <- applyPackagePhase1Tracked env tmp entry
    case outcomes of
      [ApplySoftSkip k reason] -> do
        assertEq "soft-skip key" key k
        assertTrue "no-policy reason" ("no hardcoded policy" `T.isInfixOf` reason)
      other -> do
        hPutStrLn stderr ("expected soft-skip, got: " <> show other)
        exitFailure
    calls <- reverse <$> readIORef terminal
    assertTrue "started" ("start" `elem` calls)
    assertTrue
      "called mhSkip"
      (any ("skip:" `T.isPrefixOf`) calls)
    assertTrue "did not call mhFail" (not (any ("fail:" `T.isPrefixOf`) calls))
    assertTrue "did not call mhSuccess" ("success" `notElem` calls)

------------------------------------------------------------------------
-- Pure panel redraw plan (tight dynamic height)
------------------------------------------------------------------------

testPlanDraw :: IO ()
testPlanDraw = do
  -- First frame: no previous band.
  let first = planDraw 0 "top\nrow1\nrow2"
  assertEq "first move-up" 0 (dpMoveUp first)
  assertEq "first content" ["top", "row1", "row2"] (dpContentLines first)
  assertEq "first clear-extra" 0 (dpClearExtra first)
  assertEq "first move-back" 0 (dpMoveBack first)
  assertEq "first store" 3 (dpStore first)
  assertPlanInvariants "first" 0 first

  -- Grow: more content than previous height.
  let grow = planDraw 2 "a\nb\nc\nd"
  assertEq "grow move-up" 2 (dpMoveUp grow)
  assertEq "grow content count" 4 (length (dpContentLines grow))
  assertEq "grow clear-extra" 0 (dpClearExtra grow)
  assertEq "grow move-back" 0 (dpMoveBack grow)
  assertEq "grow store" 4 (dpStore grow)
  assertPlanInvariants "grow" 2 grow

  -- Same height: rewrite in place, no clear-extra / move-back.
  let same = planDraw 3 "x\ny\nz"
  assertEq "same move-up" 3 (dpMoveUp same)
  assertEq "same clear-extra" 0 (dpClearExtra same)
  assertEq "same move-back" 0 (dpMoveBack same)
  assertEq "same store" 3 (dpStore same)
  assertPlanInvariants "same" 3 same

  -- Shrink: clear leftover band lines and move cursor back under content.
  let shrink = planDraw 5 "top\nrow"
  assertEq "shrink move-up" 5 (dpMoveUp shrink)
  assertEq "shrink content" ["top", "row"] (dpContentLines shrink)
  assertEq "shrink clear-extra" 3 (dpClearExtra shrink)
  assertEq "shrink move-back" 3 (dpMoveBack shrink)
  assertEq "shrink store" 2 (dpStore shrink)
  assertPlanInvariants "shrink" 5 shrink

  -- Empty / clear-shaped: reclaim entire previous band.
  let empty = planDraw 4 ""
  assertEq "empty move-up" 4 (dpMoveUp empty)
  assertEq "empty content" [] (dpContentLines empty)
  assertEq "empty clear-extra" 4 (dpClearExtra empty)
  assertEq "empty move-back" 4 (dpMoveBack empty)
  assertEq "empty store" 0 (dpStore empty)
  assertPlanInvariants "empty" 4 empty

  -- Empty with no previous height is a no-op plan.
  let empty0 = planDraw 0 ""
  assertEq "empty0 store" 0 (dpStore empty0)
  assertPlanInvariants "empty0" 0 empty0

-- | store == content line count; move-back == max(0, prev − n); clear-extra matches.

-- | store == content line count; move-back == max(0, prev − n); clear-extra matches.
assertPlanInvariants :: String -> Int -> DrawPlan -> IO ()
assertPlanInvariants label prev plan = do
  let n = length (dpContentLines plan)
  assertEq (label <> " store equals content lines") n (dpStore plan)
  assertEq
    (label <> " move-back equals max(0, prev - n)")
    (max 0 (prev - n))
    (dpMoveBack plan)
  assertEq
    (label <> " clear-extra equals move-back")
    (dpMoveBack plan)
    (dpClearExtra plan)
  assertEq (label <> " move-up is prev") prev (dpMoveUp plan)

------------------------------------------------------------------------
-- Frame bytes, single-write emission and cursor lifecycle
------------------------------------------------------------------------

syncBeginSeq, syncEndSeq, hideSeq, showSeq :: String
syncBeginSeq = "\ESC[?2026h"
syncEndSeq = "\ESC[?2026l"
hideSeq = "\ESC[?25l"
showSeq = "\ESC[?25h"

testFrameBytes :: IO ()
testFrameBytes = do
  let check label prev frame body = do
        let bytes = frameBytes (planDraw prev frame)
        assertEq (label <> " frame is sync-wrapped with hide first and the prior layout inside") (syncBeginSeq <> hideSeq <> body <> syncEndSeq) bytes
        assertTrue (label <> " frame never shows the cursor") (not (showSeq `isInfixOf` bytes))
  check "first" 0 "top\nrow1\nrow2" "\r\ESC[2Ktop\r\n\ESC[2Krow1\r\n\ESC[2Krow2"
  check "grow" 2 "a\nb\nc\nd" "\r\ESC[1A\ESC[2Ka\r\n\ESC[2Kb\r\n\ESC[2Kc\r\n\ESC[2Kd"
  check "same" 3 "x\ny\nz" "\r\ESC[2A\ESC[2Kx\r\n\ESC[2Ky\r\n\ESC[2Kz"
  check "shrink" 5 "top\nrow" ("\r" <> concat (replicate 3 "\ESC[2K\ESC[1A") <> "\ESC[1A\ESC[2Ktop\r\n\ESC[2Krow")
  check "margin" 1 "界é" "\r\ESC[2K界é"

testClearBytes :: IO ()
testClearBytes = do
  assertEq
    "clear wraps the band in sync markers and ends with show"
    (syncBeginSeq <> "\r\ESC[2A\ESC[2K\r\n\ESC[2K\r\n\ESC[2K\r\ESC[2A" <> syncEndSeq <> showSeq)
    (clearBytes 3)
  assertEq "clear of one row" (syncBeginSeq <> "\r\ESC[2K\r" <> syncEndSeq <> showSeq) (clearBytes 1)
  assertEq "clear of an empty band still shows the cursor" showSeq (clearBytes 0)

-- | Write through a handle opened unbuffered and return the file's bytes.
captureUnbuffered :: (Handle -> IO a) -> IO (a, BS.ByteString)
captureUnbuffered use =
  withSystemTempDirectory "progress-bytes" $ \dir -> do
    let path = dir </> "stderr.bin"
    r <- withFile path WriteMode $ \h -> do
      hSetBuffering h NoBuffering
      use h
    bytes <- BS.readFile path
    pure (r, bytes)

encodeBytes :: String -> BS.ByteString
encodeBytes = encodeUtf8 . T.pack

testEmitBytes :: IO ()
testEmitBytes = do
  let frame = "界 top ⠋\nrow é\nrow3"
      expectedFrame = encodeBytes (frameBytes (planDraw 2 frame))
  (stored, framed) <- captureUnbuffered $ \h -> pioDrawFrame defaultPanelIO h 2 frame
  assertEq "stored height is the content line count" 3 stored
  assertEq "frame bytes are exactly the UTF-8 builder bytes" expectedFrame framed
  ((), cleared) <- captureUnbuffered $ \h -> pioClearLines defaultPanelIO h 4
  assertEq "clear bytes are exactly the UTF-8 builder bytes" (encodeBytes (clearBytes 4)) cleared
  (emptyStored, emptied) <- captureUnbuffered $ \h -> pioDrawFrame defaultPanelIO h 4 ""
  assertEq "empty frame stores zero" 0 emptyStored
  assertEq "empty frame is a clear that shows the cursor" (encodeBytes (clearBytes 4)) emptied

runMulti :: PanelIO -> ProgressConfig -> IO a -> IO a
runMulti io cfg body = withMultiProgressIO io cfg "Checking" 1 (const body)

runStep :: PanelIO -> ProgressConfig -> IO a -> IO a
runStep io cfg body = withStepProgressIO io cfg 1 (const body)

testWindowSize :: IO ()
testWindowSize =
  withPseudoTerminal $ \master slave -> do
    slavePath <- getSlaveTerminalName master
    callProcess "stty" ["-F", slavePath, "rows", "41", "cols", "133"]
    assertEq "rows, columns" (Just (41, 133)) =<< windowSize slave

testNoWindowSize :: IO ()
testNoWindowSize = do
  assertEq "a new pseudo-terminal has no size" Nothing =<< withPseudoTerminal (const windowSize)
  assertEq "/dev/null is not a terminal" Nothing
    =<< bracket (openFd "/dev/null" ReadOnly defaultFileFlags) closeFd windowSize

-- | Run @action@ on the master and slave of a new pseudo-terminal.
withPseudoTerminal :: (Fd -> Fd -> IO a) -> IO a
withPseudoTerminal =
  bracket openPseudoTerminal (\(master, slave) -> closeFd master >> closeFd slave) . uncurry

testResize :: (PanelIO -> ProgressConfig -> IO Int -> IO Int) -> IO ()
testResize run = do
  cfg <- mkEnabledProgressConfig
  let size n = Just (TerminalSize n 6)
  dims <- newIORef (size 4)
  frames <- newIORef (0, 0)
  drawn <- newEmptyMVar
  advance <- newEmptyMVar
  let io =
        defaultPanelIO
          { pioTerminalSize = readIORef dims,
            pioDrawFrame = \_ previous frame -> do
              writeIORef frames (previous, length (lines frame))
              pure (length (lines frame)),
            pioClearLines = \_ _ -> pure (),
            -- The panel reads the size again after it draws. Report the frame
            -- only here, so that the test cannot change the size before that.
            pioDelay = \_ -> (readIORef frames >>= putMVar drawn) >> takeMVar advance
          }
      next dimensions = writeIORef dims dimensions >> putMVar advance () >> takeMVar drawn
  void $ assertFinishesWithin "resize" $ run io cfg $ do
    (initial, height) <- takeMVar drawn
    assertEq "fresh anchor" 0 initial
    (short, _) <- next (size 1)
    assertEq "single row" 1 short
    (grown, _) <- next (size 8)
    assertEq "recover hidden prefix" height grown
    writeIORef dims (size 1)
    (same, count) <- next (size 8)
    assertTrue "same-size burst repaints" (same > 0)
    (unknown, _) <- next Nothing
    assertEq "unknown dimensions use hard lines" count unknown
    pauseActivePanel cfg
    resumeActivePanel cfg
    (fresh, _) <- next (size 4)
    assertEq "resume below prompt" 0 fresh
    pure 0

-- | The worker's own cleanup fails (non-empty band), so only the host's
-- restore can show the cursor; it records a zero-height clear.
testHostRestoresCursor :: (PanelIO -> ProgressConfig -> IO Int -> IO Int) -> IO ()
testHostRestoresCursor run = do
  cfg <- mkEnabledProgressConfig
  drawn <- newEmptyMVar
  calls <- newIORef ([] :: [Int])
  let io =
        defaultPanelIO
          { pioTerminalSize = pure Nothing,
            pioDrawFrame = \_ _ _ -> void (tryPutMVar drawn ()) >> pure 1,
            pioClearLines = \_ n ->
              if n > 0 then throwIO (userError "worker cleanup fails") else modifyIORef' calls (n :),
            pioDelay = \_ -> threadDelay 1000
          }
  r <- assertFinishesWithin "host restore" $ run io cfg (takeMVar drawn >> pure 42)
  assertEq "host returns the body result" 42 r
  assertEq "host showed the cursor once with an empty band" [0] =<< readIORef calls
  er <- assertFinishesWithin "host restore on throw" $ try @SomeException $ run io cfg (takeMVar drawn >> throwIO (userError "body boom"))
  assertTrue "body exception still propagates" (either (const True) (const False) er)
  assertEq "host showed the cursor again after the throw" [0, 0] =<< readIORef calls

testCursorAfterDrawFailure :: IO ()
testCursorAfterDrawFailure = do
  cfg <- mkEnabledProgressConfig
  calls <- newIORef ([] :: [Int])
  let io =
        drawBombIO
          { pioClearLines = \_ n -> modifyIORef' calls (n :)
          }
  r <- assertFinishesWithin "draw failure restore" $ withMultiProgressIO io cfg "Checking" 1 (\_ -> pure (42 :: Int))
  assertEq "body result survives a draw failure" 42 r
  recorded <- readIORef calls
  assertTrue "cursor show was requested at least once" (not (null recorded))
  assertTrue "only empty bands were cleared" (all (== 0) recorded)
  -- A failing show is ignored and the body result still comes back.
  r2 <- assertFinishesWithin "show failure ignored" $ withMultiProgressIO clearBombIO cfg "Checking" 1 (\_ -> pure (7 :: Int))
  assertEq "body result survives a failing show" 7 r2

-- | What a write to a hung-up terminal raises: EIO.
terminalGoneError :: IOException
terminalGoneError = IOError Nothing HardwareFault "hPutBuf" "Input/output error" (Just 5) Nothing

testTerminalGoneDetaches :: (PanelIO -> ProgressConfig -> IO Int -> IO Int) -> IO ()
testTerminalGoneDetaches run = do
  cfg <- mkEnabledProgressConfig
  attempted <- newEmptyMVar
  writes <- newIORef (0 :: Int)
  let io =
        defaultPanelIO
          { pioTerminalSize = pure Nothing,
            pioDrawFrame = \_ _ _ -> do
              modifyIORef' writes (+ 1)
              void (tryPutMVar attempted ())
              throwIO terminalGoneError,
            pioClearLines = \_ _ -> modifyIORef' writes (+ 1) >> throwIO terminalGoneError,
            pioDelay = \_ -> threadDelay 1000
          }
  r <-
    assertFinishesWithin "gone terminal teardown" $
      run io cfg (takeMVar attempted >> threadDelay 20_000 >> pure 42)
  assertEq "body result survives" 42 r
  assertEq "only the failed write reached the writer" 1 =<< readIORef writes
  assertTrue "panel detached" =<< readIORef (pcDetached cfg)

testDetachStopsWrites :: IO ()
testDetachStopsWrites = do
  cfg <- mkEnabledProgressConfig
  drawn <- newEmptyMVar
  writes <- newIORef (0 :: Int)
  let io =
        defaultPanelIO
          { pioTerminalSize = pure Nothing,
            pioDrawFrame = \_ _ _ -> do
              modifyIORef' writes (+ 1)
              void (tryPutMVar drawn ())
              pure 1,
            pioClearLines = \_ _ -> modifyIORef' writes (+ 1),
            pioDelay = \_ -> threadDelay 1000
          }
  before <-
    assertFinishesWithin "detach" $
      withMultiProgressIO io cfg "Checking" 1 $ \_ -> do
        takeMVar drawn
        detachActivePanel cfg
        n <- readIORef writes
        threadDelay 20_000
        pure n
  assertTrue "the panel drew before the detach" (before >= 1)
  assertEq "no frame, clear, or cursor-show after the detach" before =<< readIORef writes
  withStepProgressIO io cfg 1 (\_ -> threadDelay 20_000)
  assertEq "a later panel writes nothing either" before =<< readIORef writes

testPauseShowsCursor :: IO ()
testPauseShowsCursor = do
  cfg0 <- mkEnabledProgressConfig
  let io =
        defaultPanelIO
          { pioTerminalSize = pure Nothing,
            pioDelay = \_ -> threadDelay 2000
          }
      key = mkPackageKey "dev-util" "busy"
      hideB = encodeBytes hideSeq
      showB = encodeBytes showSeq
  (r, final) <- capturePipe $ \h snapshot -> do
    let cfg = cfg0 {pcHandle = h}
        await ready = do
          bytes <- snapshot
          if ready bytes then pure bytes else threadDelay 1000 >> await ready
    assertFinishesWithin "pause shows cursor" $
      withMultiProgressIO io cfg "Checking" 1 $ \mh -> do
        mhStart mh key
        before <- await (BS.isInfixOf hideB)
        assertTrue "no cursor show while the panel draws" (not (BS.isInfixOf showB before))
        pauseActivePanel cfg
        paused <- await (BS.isSuffixOf showB)
        resumeActivePanel cfg
        resumed <- await (BS.isInfixOf hideB . snd . BS.breakSubstring showB)
        pure (paused, resumed)
  assertTrue "pause ended with the cursor shown" (showB `BS.isSuffixOf` fst r)
  assertTrue "resume drew with the cursor hidden again" (hideB `BS.isInfixOf` snd (BS.breakSubstring showB (snd r)))
  assertTrue "teardown leaves the cursor shown" (showB `BS.isSuffixOf` final)

-- | Run against the write end of a pipe (so the output can be read while the
-- handle is open) and return everything written once it closes.
capturePipe :: (Handle -> IO BS.ByteString -> IO a) -> IO (a, BS.ByteString)
capturePipe use = do
  (rd, wr) <- createPipe
  hSetBuffering wr NoBuffering
  seen <- newIORef BS.empty
  let drain = do
        chunk <- BS.hGetSome rd 4096
        unless (BS.null chunk) $ modifyIORef' seen (<> chunk) >> drain
  withAsync drain $ \reader -> do
    r <- use wr (readIORef seen) `finally` hClose wr
    wait reader
    hClose rd
    (,) r <$> readIORef seen

------------------------------------------------------------------------
-- Progress host no-hang (injectable PanelIO; no TTY required)
------------------------------------------------------------------------

-- | Bound for host teardown in no-hang tests (≫ 300ms grace + one tick).
hostNoHangBoundMicros :: Int
hostNoHangBoundMicros = 2_000_000

silentLogger :: LogAction IO Message
silentLogger = LogAction (\_ -> pure ())

-- | Panel IO that writes @FRAME@ and @CLEAR@ markers to the panel's handle,
-- so they interleave with notices in write order. @stall@ blocks a draw
-- (under the draw lock) while it is set.
markerIO :: MVar () -> IORef Bool -> MVar () -> PanelIO
markerIO drawn stall release =
  defaultPanelIO
    { pioTerminalSize = pure Nothing,
      pioDrawFrame = \h _ frame -> do
        stalled <- readIORef stall
        when stalled (readMVar release)
        hPutStrLn h ("FRAME " <> show (length (lines frame)))
        hFlush h
        void (tryPutMVar drawn ())
        pure 1,
      pioClearLines = \h n -> hPutStrLn h ("CLEAR " <> show n) >> hFlush h,
      pioDelay = \_ -> threadDelay 1000
    }

-- | Write order on the panel's handle, for a panel whose body runs @body@.
withMarkedPanel :: (ProgressConfig -> MVar () -> IORef Bool -> MVar () -> IO ()) -> IO [String]
withMarkedPanel body =
  withSystemTempDirectory "om-notice" $ \tmp -> do
    cfg0 <- mkEnabledProgressConfig
    h <- openFile (tmp </> "panel") WriteMode
    drawn <- newEmptyMVar
    stall <- newIORef False
    release <- newEmptyMVar
    let cfg = cfg0 {pcHandle = h}
    assertFinishesWithin "panel with a notice" $
      withMultiProgressIO (markerIO drawn stall release) cfg "Updating packages" 1 $ \_ ->
        body cfg drawn stall release
    hClose h
    lines <$> readFile (tmp </> "panel")

testStopNoticeAbovePanel :: IO ()
testStopNoticeAbovePanel = do
  written <- withMarkedPanel $ \cfg drawn _ _ -> do
    takeMVar drawn
    writeStopNotice cfg "NOTICE"
    -- The next frame is drawn below the notice.
    _ <- tryTakeMVar drawn
    takeMVar drawn
  case break (== "NOTICE") written of
    (before, _ : after) -> do
      assertTrue "the band is cleared first" (take 1 (reverse before) == ["CLEAR 1"])
      assertTrue "a full frame follows the notice" ("FRAME 1" `elem` after)
      assertTrue "the notice comes before the panel clears" (not (null after))
    _ -> assertFailure ("no notice in " <> show written)

testStopNoticeStalledPanel :: IO ()
testStopNoticeStalledPanel = do
  written <- withMarkedPanel $ \cfg drawn stall release -> do
    takeMVar drawn
    writeIORef stall True
    -- Let the panel's next draw take the lock and stall in it.
    threadDelay 50_000
    -- The notice waits 200 ms for the lock. The limit only has to tell that
    -- from waiting for the stalled draw, so it leaves room for a busy host.
    -- It stays below 'hostNoHangBoundMicros', which would hide this message.
    timed <- timeout 1_000_000 (writeStopNotice cfg "NOTICE")
    putMVar release ()
    writeIORef stall False
    assertEq "the notice is written within 1 s" (Just ()) timed
  assertTrue "the notice is written directly" ("NOTICE" `elem` written)

mkEnabledProgressConfig :: IO ProgressConfig
mkEnabledProgressConfig = do
  hold <- mkLogHold
  mkProgressConfig True ColorOff hold silentLogger

drawBombIO :: PanelIO
drawBombIO =
  defaultPanelIO
    { pioDrawFrame = \_ _ _ -> throwIO (userError "draw bomb"),
      pioClearLines = \_ _ -> pure (),
      pioDelay = \_ -> pure ()
    }

-- | Draw blocks until cancelled (forces cancel-after-grace path).

-- | Draw blocks until cancelled (forces cancel-after-grace path).
stuckDrawIO :: PanelIO
stuckDrawIO =
  defaultPanelIO
    { pioDrawFrame = \_ _ _ -> forever (threadDelay 100_000),
      pioClearLines = \_ _ -> pure (),
      pioDelay = \_ -> pure ()
    }

clearBombIO :: PanelIO
clearBombIO =
  defaultPanelIO
    { pioDrawFrame = \_ _ _ -> pure 0,
      pioClearLines = \_ _ -> throwIO (userError "clear bomb"),
      pioDelay = threadDelay
    }

assertFinishesWithin :: String -> IO a -> IO a
assertFinishesWithin label action = do
  raced <- race (threadDelay hostNoHangBoundMicros) action
  case raced of
    Left () -> do
      hPutStrLn stderr $ label <> ": host did not finish within bound (hang)"
      exitFailure
    Right a -> pure a

-- Block the first draw with a stale snapshot while the worker completes.
testDrawOverlap :: IO ()
testDrawOverlap = do
  cfg <- mkEnabledProgressConfig
  drawn <- newEmptyMVar
  resume <- newEmptyMVar
  first <- newIORef True
  let io =
        defaultPanelIO
          { pioDrawFrame = \_ _ frame -> do
              initial <- atomicModifyIORef' first (False,)
              if initial then putMVar drawn frame >> takeMVar resume else putMVar drawn frame
              pure 0,
            pioClearLines = \_ _ -> pure ()
          }
      key = mkPackageKey "dev-util" "busy"
  assertFinishesWithin "draw and complete" $
    withMultiProgressIO io cfg "Checking" 1 $ \mh -> do
      mhStart mh key
      initial <- takeMVar drawn
      assertTrue "old snapshot reports zero" ("0/1" `isInfixOf` initial)
      mhSuccess mh key
      putMVar resume ()
      next <- takeMVar drawn
      assertTrue "next snapshot reports completion once" ("1/1" `isInfixOf` next)

testSequentialCompletion :: IO ()
testSequentialCompletion = do
  cfg <- mkEnabledProgressConfig
  latest <- newIORef ""
  let io =
        defaultPanelIO
          { pioTerminalSize = pure (Just (TerminalSize 5 12)),
            pioDrawFrame = \_ _ frame -> writeIORef latest frame >> pure 0,
            pioClearLines = \_ _ -> pure ()
          }
      awaitFrame fragment = do
        frame <- readIORef latest
        if fragment `isInfixOf` frame
          then pure frame
          else threadDelay 1000 >> awaitFrame fragment
  assertFinishesWithin "sequential completion" $
    withStepProgressIO io cfg 1 $ \step -> do
      failure <- runProgressStep step "Checking tools" $ do
        frame <- awaitFrame "tools"
        assertTrue "blocked preflight shows 0/1" ("0/1" `isInfixOf` frame)
        assertTrue "description wraps with indentation" ("  tools" `isInfixOf` frame)
        pure (Left "missing tool" :: Either String ())
      assertEq "failed result is preserved" (Left "missing tool") failure
      shStatus step "Retrying"
      frame <- awaitFrame "Retrying"
      assertTrue "failed step did not advance" ("0/1" `isInfixOf` frame)
      shFinish step OutcomeOk
      void (awaitFrame "1/1")

testViewport :: IO ()
testViewport = do
  let st =
        MultiState
          { msLabel = "Checking packages",
            msTotal = 7,
            msSucceeded = 2,
            msJobs =
              Map.fromList
                [ ("dev-util/z-last", JobActive (ActiveJob 4 1 "building")),
                  ("dev-util/a-first", JobActive (ActiveJob 1 0 "checking")),
                  ("dev-util/界界é-provider", JobWaiting "waiting on dev-lang/a-very-long-provider"),
                  ("dev-util/failure", JobFailed "full failure reason"),
                  ("dev-util/skip", JobSkipped "full skip reason")
                ],
            msVersions = Map.empty,
            msStopping = Nothing,
            msWaitingOn = Nothing
          }
      at height width = lines (renderMulti ColorOff (Just (TerminalSize height width)) 0 id st)
      wide = at 10 82
      short = at 5 64
      tiny = at 1 24
      narrow = at 30 22
      compact = at 12 43
  case wide of
    [header, summary, first, second, waiting, failed, skipped] -> do
      assertTrue "aggregate count" ("Checking packages 4/7" `isInfixOf` header)
      assertEq "outcome counts" "2 succeeded 1 skipped 1 failed" summary
      assertTrue "widest row keeps both two-space gaps" ("RUNNING  dev-util/a-first  checking" `isInfixOf` first)
      assertTrue "running row includes spinner" (first /= "RUNNING  dev-util/a-first  checking")
      assertTrue "single step omits its fraction" (not ("0/1" `isInfixOf` first))
      assertTrue "action precedes step counter" ("building [##--------] 1/4" `isInfixOf` second)
      assertTrue "waiting names the full provider" ("WAITING  dev-util/界界é-provider  waiting on dev-lang/a-very-long-provider" `isInfixOf` waiting)
      assertTrue "failure state" ("FAILED  dev-util/failure" `isInfixOf` failed)
      assertTrue "skip state" ("SKIPPED  dev-util/skip" `isInfixOf` skipped)
    _ -> fail ("unexpected wide frame " <> show wide)
  assertEq "height budget" 5 (length short)
  assertTrue "hidden states counted by item" (any (isInfixOf "1 waiting 1 failed 1 skipped") short)
  assertEq "single-row summary" ["4/7 r=2 w=1 f=1 s=1"] tiny
  assertTrue "wide characters wrap at display width" (any (isInfixOf "  dev-util/界界é") narrow)
  let measured line = length line + length (filter (== '界') line) - length (filter (== '\x0301') line)
  assertTrue "wrapped lines fit in display cells" (all ((<= 22) . measured) narrow)
  assertTrue "bar shrinks to keep a short action on one line" $
    any (\line -> "building [" `isInfixOf` line && "] 1/4" `isInfixOf` line && not ("[##--------]" `isInfixOf` line)) compact
  assertTrue "continuations indent the long provider" (any (isInfixOf "  dev-lang/") narrow)
  assertTrue "larger frame retains the full reason" (any (isInfixOf "full skip reason") wide)

-- | Display column (terminal cells) where the first occurrence of a needle starts.
columnOf :: String -> String -> Maybe Int
columnOf needle line =
  case [pre | (pre, rest) <- zip (inits' line) (tails line), needle `isPrefixOf` rest] of
    pre : _ -> Just (displayWidth pre)
    [] -> Nothing
  where
    inits' l = [take n l | n <- [0 .. length l]]

displayWidth :: String -> Int
displayWidth = sum . map width
  where
    width c
      | c == '界' = 2
      | c == '\x0301' = 0
      | otherwise = 1

testColumnAlignment :: IO ()
testColumnAlignment = do
  let frameAt height width jobs =
        lines
          ( renderMulti
              ColorOff
              (Just (TerminalSize height width))
              0
              id
              (MultiState "Checking" 9 1 (Map.fromList jobs) Map.empty Nothing Nothing)
          )
      frame = frameAt 30
      running name = (name, JobActive (ActiveJob 4 1 "building"))
      rowWith needle rows = case filter (isInfixOf needle) rows of
        row : _ -> row
        [] -> error ("missing row " <> needle)
  -- Equal actions, different key lengths: action text and bars share columns.
  let sameAction = frame 80 [running "a/bb", running "dev-util/z-last"]
      short = rowWith "a/bb" sameAction
      long = rowWith "z-last" sameAction
  assertEq "action column" (columnOf "building" long) (columnOf "building" short)
  assertEq "bar column" (columnOf "[" long) (columnOf "[" short)
  assertEq "bar width" (columnOf "]" long) (columnOf "]" short)
  assertEq "exact aligned row" "\10240 RUNNING  a/bb             building [##--------] 1/4" (map spinnerFree short)
  -- Different actions pad so bars share a column; a bar-less row neither pads nor widens.
  let mixed =
        frame
          80
          [ ("a/one", JobActive (ActiveJob 4 1 "building")),
            ("a/two", JobActive (ActiveJob 4 2 "fetching distfiles")),
            ("a/zero", JobActive (ActiveJob 1 0 "a very long action without any bar at all"))
          ]
      one = rowWith "a/one" mixed
      two = rowWith "a/two" mixed
      zero = rowWith "a/zero" mixed
  assertEq "bars share a column" (columnOf "[" two) (columnOf "[" one)
  assertEq "bar sits after the widest bar action" ((+ (length ("fetching distfiles" :: String) + 1)) <$> columnOf "building" one) (columnOf "[" one)
  assertEq "bar-less row is not padded" (Just (length zero)) (Just (length (dropWhileEnd' (== ' ') zero)))
  -- Groups align independently: SKIPPED rows carry no spinner offset.
  let grouped =
        frame
          80
          [ running "a/bb",
            ("dev-util/failure", JobSkipped "full skip reason"),
            ("a/s", JobSkipped "r")
          ]
      skippedShort = rowWith "a/s" grouped
      skippedLong = rowWith "dev-util/failure" grouped
  assertEq "skipped keys start two cells after the state word" (Just 9) (columnOf "a/s" skippedShort)
  assertEq "short skipped reason lines up" (Just 27) (columnOf "r" skippedShort)
  assertEq "skipped reason column" (Just 27) (columnOf "full skip reason" skippedLong)
  -- The widest row finishing narrows the next frame.
  let before = frame 80 [running "a/bb", running "dev-util/z-last"]
      after = frame 80 [running "a/bb"]
  assertTrue "finished widest row narrows the group" (columnOf "building" (rowWith "a/bb" before) > columnOf "building" (rowWith "a/bb" after))
  -- Folded rows keep the widths of the whole group.
  let folded = frameAt 4 80 [("a/s", JobSkipped "r"), ("dev-util/failure", JobSkipped "full skip reason")]
  assertEq "folded group keeps the full key width" (Just 27) (columnOf "r" (rowWith "a/s" folded))
  -- Wide and combining characters align by display cells.
  let wideKeys = frame 80 [running "a/界界", running "a/e\x0301\&e", running "a/eeee"]
      actionColumn name = columnOf "building" (rowWith name wideKeys)
  assertEq "wide keys align" (actionColumn "a/eeee") (actionColumn "a/界界")
  assertEq "combining keys align" (actionColumn "a/eeee") (actionColumn "a/e\x0301\&e")
  where
    spinnerFree c = if c >= '\x2800' && c <= '\x28ff' then '\10240' else c
    dropWhileEnd' p = reverse . dropWhile p . reverse

testAlignmentFallback :: IO ()
testAlignmentFallback = do
  let jobs =
        Map.fromList
          [ ("dev-util/a-quite-long-package-name", JobActive (ActiveJob 4 1 "b")),
            ("a/b", JobActive (ActiveJob 4 2 "building distfiles"))
          ]
      render width =
        lines
          ( renderMulti
              ColorOff
              (Just (TerminalSize 30 width))
              0
              id
              (MultiState "Checking" 9 1 jobs Map.empty Nothing Nothing)
          )
      barColumns rows = [columnOf "[" row | row <- rows, "/4" `isInfixOf` row]
  -- Roomy terminal: aligned rows, one line each, bars in one column.
  let roomy = render 80
  assertEq "roomy rows stay on one line" 3 (length roomy)
  assertTrue "roomy bars share a column" (length (nub (barColumns roomy)) == 1)
  -- Tight terminal: each row fits unaligned, but padding would wrap the long key row.
  let tight = render 60
  assertEq "tight rows stay on one line" 3 (length tight)
  assertTrue "tight group drops its padding" (any (isInfixOf "a/b building distfiles [") tight)
  assertTrue "tight bars no longer share a column" (length (nub (barColumns tight)) == 2)
  -- Boundary: both two-space gaps plus a 2-cell bar fill 74 cells exactly; one
  -- cell less falls back to single spaces.
  let boundary = render 74
      widest = filter (isInfixOf "a-quite-long") boundary
  assertTrue "boundary rows fit one line" (all ((<= 74) . displayWidth) boundary)
  assertTrue "boundary keeps the gaps" (any (isInfixOf "RUNNING  dev-util/a-quite-long-package-name  b") widest)
  assertTrue "boundary keeps the minimum bar" (any (isInfixOf "  b                  [--] 1/4") widest)
  assertTrue "boundary bars share a column" (length (nub (barColumns boundary)) == 1)
  let fallback = render 73
  assertEq "fallback rows stay on one line" 3 (length fallback)
  assertTrue "fallback uses single spaces" (any (isInfixOf "RUNNING a/b building distfiles [") fallback)
  assertTrue "fallback keeps single-space bar and fraction" (any (isInfixOf "] 2/4") fallback && any (isInfixOf "] 1/4") fallback)

testStopHeader :: IO ()
testStopHeader = do
  stateRef <- newIORef (MultiState "Updating packages" 2 0 Map.empty Map.empty Nothing Nothing)
  let mh = multiHandle stateRef
      frame = lines . renderMulti ColorOff Nothing 0 packageKeyText <$> readIORef stateRef
  mhStart mh (mkPackageKey "dev-util" "grok-bot-bin")
  mhStopping mh (Just (stoppingHeader 1))
  first <- frame
  assertTrue "says the run is stopping" (any (isInfixOf "Stopping") (take 2 first))
  assertTrue "says another press skips cleanup" (any (isInfixOf "Another press skips cleanup") (take 2 first))
  mhStopping mh (Just (stoppingHeader 2))
  second <- frame
  assertTrue "second press: cleanup is being skipped" (any (isInfixOf "skipping cleanup") (take 2 second))
  mhWaitingOn mh (Just "Waiting on removing smoke container c for 12s.")
  waiting <- frame
  assertTrue "waiting-on line in the header" (any (isInfixOf "removing smoke container c for 12s") (take 3 waiting))

testSmokePrerequisites :: IO ()
testSmokePrerequisites = do
  let panel = MultiState "Updating packages" 3 0 (Map.singleton "dev/failed" (JobFailed "failed build")) Map.empty Nothing Nothing
      frame height state view = snd (renderTimedMulti 0 Map.empty ColorOff (Just (TerminalSize height 140)) 0 id (Just view) state)
      draw = frame 12 panel
      stage op grant = ReadySnapshot 2 (if grant == Executing then 1 else 0) 0 Map.empty [(SmokePrerequisite op, grant)]
      label = "smoke prerequisites"
      operations =
        [ (SweepContainers, "removing stale containers"),
          (SweepSnapshots, "removing stale snapshots"),
          (PrepareImage Native, "preparing native smoke image"),
          (PrepareImage Prefix, "preparing prefix smoke image"),
          (CreateSnapshot, "creating Gentoo tree snapshot"),
          (SandboxProbe Native, "probing native sandbox"),
          (SandboxProbe Prefix, "probing prefix sandbox"),
          (MaintainCache, "maintaining compile cache")
        ]
  forM_ operations $ \(op, action) -> do
    let running = draw (stage op Executing)
        waiting = draw (stage op AwaitExecution)
    assertEq "single shared running row" 1 (length (filter (isInfixOf "RUNNING") (lines running)))
    assertTrue action (all (`isInfixOf` progressRow label running) ["RUNNING", action])
    assertTrue "one job" ("1/2 jobs | 0/1 pack" `isInfixOf` running)
    assertTrue "operation retained while queued" (all (`isInfixOf` progressRow label waiting) ["WAITING", action, "waiting for an execution slot"])
  let locked = stage MaintainCache (Released CompileCacheLock)
      queued = stage MaintainCache AwaitExecution
      stopped = frame 12 panel {msStopping = Just "Stopping"}
  assertTrue "lock wait" ("maintaining compile cache: waiting for compile-cache lock" `isInfixOf` progressRow label (draw locked))
  assertTrue "capacity replaces lock" (not ("compile-cache lock" `isInfixOf` draw queued))
  forM_ [locked, queued] $ \view ->
    assertTrue "no job while waiting" (all (`isInfixOf` draw view) ["WAITING", "0/2 jobs | 0/1 pack"])
  forM_ [locked, queued, stage MaintainCache Executing] $ \view -> do
    let row = progressRow label (stopped view)
    assertTrue "stop wins" ("STOPPING" `isInfixOf` row && not (any (`isInfixOf` row) ["WAITING", "RUNNING", "cache"]))
  let both = ReadySnapshot 2 2 0 Map.empty [(ImageStage True 4 6 "building image" Nothing, Executing), (SmokePrerequisite CreateSnapshot, Executing)]
      folded = frame 4 panel both
  assertTrue "bootstrap shown alongside snapshot" ("node-gyp bootstrap image" `isInfixOf` draw both && "creating Gentoo tree snapshot" `isInfixOf` draw both)
  assertTrue "snapshot folded" ("Hidden:" `isInfixOf` folded && not (label `isInfixOf` folded))
  forM_ [draw both, folded] $ \output ->
    assertTrue "shared jobs leave outcomes alone" (all (`isInfixOf` output) ["Updating packages 1/3", "0 succeeded 0 skipped 1 failed | 2/2 jobs | 0/1 pack"])
  let gate = ReadySnapshot 2 1 0 (Map.singleton "dev/gate" Executing) []
      after = frame 12 panel {msJobs = Map.singleton "dev/gate" (JobActive (ActiveJob 0 0 "testing"))} gate
  assertTrue "setup disappears before gates finish" ("dev/gate" `isInfixOf` after && not (label `isInfixOf` after))

testStopGrants :: IO ()
testStopGrants = do
  ref <- newIORef (MultiState "Updating packages" 1 0 Map.empty Map.empty Nothing Nothing)
  let mh = multiHandle ref
      key = "dev-util/probe" :: T.Text
      snapshot = ReadySnapshot 2 1 0 (Map.singleton key AwaitExecution) [(ImageStage False 4 6 "building image" (Just "installing packages"), Executing)]
      draw state = snd (renderTimedMulti 0 Map.empty ColorOff (Just (TerminalSize 12 120)) 0 id (Just snapshot) state)
  mhStart mh key
  mhWait mh key "waiting for execution"
  mhStopRows mh
  mhStopping mh (Just (stoppingHeader 1))
  stopped <- draw <$> readIORef ref
  assertEq "both started operations stop" 2 (length (filter (isInfixOf "STOPPING") (lines stopped)))
  assertTrue "stale grants cannot animate or relabel stopped work" (not (any (`isInfixOf` stopped) ["RUNNING", "WAITING", "installing packages", "4/6"]))
  mhHolding mh key
  holding <- draw <$> readIORef ref
  assertTrue "hold survives queue snapshot" ("HOLDING" `isInfixOf` holding)

testStopRows :: IO ()
testStopRows = do
  stateRef <- newIORef (MultiState "Updating packages" 2 0 Map.empty Map.empty Nothing Nothing)
  let mh = multiHandle stateRef
      grok = mkPackageKey "dev-util" "grok-bot-bin"
      ralph = mkPackageKey "dev-util" "ralph"
      frameAt tick = lines . renderMulti ColorOff Nothing tick packageKeyText <$> readIORef stateRef
      rowWith key rows = [row | row <- rows, T.unpack (packageKeyText key) `elem` words row]
  mhStart mh grok
  mhStatus mh grok "native smoke testing"
  mhWait mh ralph "waiting on dev-util/bun-bin"
  mhStopRows mh
  rows <- frameAt 0
  case rowWith grok rows of
    [row] -> assertTrue ("grok-bot-bin stopping: " <> row) ("STOPPING" `isInfixOf` row)
    other -> assertFailure ("expected one grok-bot-bin row, got " <> show other)
  case rowWith ralph rows of
    [row] -> assertTrue ("ralph not started: " <> row) ("not started" `isInfixOf` row)
    other -> assertFailure ("expected one ralph row, got " <> show other)
  later <- frameAt 7
  assertEq "no spinner: the frame does not move" rows later
  mhHolding mh grok
  holding <- frameAt 0
  assertTrue "holding" (any ("HOLDING" `isInfixOf`) (rowWith grok holding))
  mhFail mh grok "held: interrupted"
  held <- frameAt 0
  assertTrue "retained held row" (any (\r -> "FAILED" `isInfixOf` r && "held: interrupted" `isInfixOf` r) (rowWith grok held))

-- | The @cli-activity@ scenario "Waiting step shown on a slow stop": the
-- watchdog publishes into the panel's header.
testSlowRemovalPanel :: IO ()
testSlowRemovalPanel = do
  now <- newIORef 0
  sd <- newShutdownWith (readIORef now)
  stateRef <- newIORef (MultiState "Updating packages" 1 0 Map.empty Map.empty Nothing Nothing)
  let mh = multiHandle stateRef
      header = take 3 . lines . renderMulti ColorOff Nothing 0 packageKeyText <$> readIORef stateRef
  mhStart mh (mkPackageKey "dev-util" "hk")
  _ <- registerPress sd SigInt
  _ <- beginStep sd "removing smoke container mndz-smoke-r1-hk"
  withWaitReporter sd (mhWaitingOn mh . fmap waitingText) $ do
    writeIORef now 5_000_000_000
    watchdogTick sd
    early <- header
    assertTrue "nothing before 10 s" (not (any (isInfixOf "Waiting on") early))
    writeIORef now 12_000_000_000
    watchdogTick sd
    late <- header
    assertTrue
      ("the removal and its age: " <> show late)
      (any (isInfixOf "Waiting on removing smoke container mndz-smoke-r1-hk for 12s.") late)

testApplyTimers :: IO ()
testApplyTimers = do
  let key = "dev/consumer" :: T.Text
      state = MultiState "Updating packages" 1 0 Map.empty Map.empty Nothing Nothing
      snapshot AwaitPack = ReadySnapshot 2 2 1 (Map.fromList [(key, AwaitPack), ("dev/owner", Packing)]) []
      snapshot AwaitExecution = ReadySnapshot 2 0 0 (Map.singleton key AwaitExecution) []
      snapshot grant = ReadySnapshot 2 1 (if grant == Packing then 1 else 0) (Map.singleton key grant) []
      frame now old width view = renderTimedMulti now old ColorOff (Just (TerminalSize 12 width)) 0 id (Just view)
      second = 1000000000
  ref <- newIORef state
  let mh = multiHandle ref
      unit = atVersion (Just "1") mh
  mhStart mh key
  mhSteps mh key 9
  replicateM_ 2 (mhComplete mh key "prepare")
  mhStatus unit key "compressing tarball"
  active <- readIORef ref
  let draw now old width grant =
        let panel = if grant == AwaitPack then active {msJobs = Map.insert "dev/owner" (JobActive (ActiveJob 0 0 "compressing tarball")) (msJobs active), msTotal = 2} else active
         in frame now old width (snapshot grant) panel
      (initial, waiting) = draw 0 Map.empty 120 AwaitPack
      (_, early) = draw (30 * second - 1) initial 120 AwaitPack
      (later, atLimit) = draw (30 * second) initial 120 AwaitPack
      (narrow, small) = draw (60 * second) later 40 AwaitPack
      (_, restored) = draw (360001 * second) narrow 120 AwaitPack
      (running, resumed) = draw (360002 * second) narrow 120 Packing
      (_, changed) = draw (360003 * second) narrow 120 AwaitExecution
  assertTrue "waiting keeps version without a spinner or fraction" ("dev/consumer-1" `isInfixOf` waiting && not ("2/9" `isInfixOf` waiting))
  assertTrue "strict timer threshold" (not ("00:00:" `isInfixOf` early) && "00:00:30" `isInfixOf` atLimit)
  assertTrue "remove duration first and restore unbounded hours" (not ("00:01:00" `isInfixOf` small) && "100:00:01" `isInfixOf` restored)
  assertTrue "reason change resets" (not ("100:" `isInfixOf` changed))
  assertTrue "packing resumes" ("1/2 jobs | 1/1 pack" `isInfixOf` resumed && "2/9" `isInfixOf` resumed && not ("100:" `isInfixOf` resumed))
  mhStatus unit key "compressing tarball"
  repeated <- readIORef ref
  let (_, same) = frame (360032 * second) running 120 (snapshot Packing) repeated
  assertTrue "repeated status preserves time" ("2/9  00:00:30" `isInfixOf` same)
  mhWait mh key "waiting on dev/provider"
  mhStart mh key
  mhSteps mh key 5
  saved <- readIORef ref
  assertEq "provider suspension and dynamic reuse total" (Just (JobActive (ActiveJob 5 2 "compressing tarball"))) (Map.lookup key (msJobs saved))
  assertEq "version restored" (Just "1") (Map.lookup key (msVersions saved))
  mhSteps mh key 9
  replicateM_ 7 (mhComplete mh key "publish")
  completed <- readIORef ref
  assertTrue "materialization completed" ("9/9" `isInfixOf` renderMulti ColorOff Nothing 0 id completed)
  mhSteps mh key 0
  mhStatus mh key "smoke testing"
  prune <- readIORef ref
  let (_, gate) = frame 0 Map.empty 120 (snapshot (Released PruneGate)) prune
  assertTrue "package prune drops completed work" ("waiting for prune gate" `isInfixOf` gate && not ("9/9" `isInfixOf` gate || "consumer-1" `isInfixOf` gate))
  mhStatus mh key "waiting at gate for dev/provider"
  blocked <- readIORef ref
  let (_, dependency) = frame 0 Map.empty 120 (snapshot (Released PruneGate)) blocked
      (_, queuedPrune) = frame 0 Map.empty 120 (snapshot AwaitPrune) blocked
  assertTrue "prune names dependency" ("dev/provider" `isInfixOf` dependency)
  assertTrue "prune queue drops dependency" ("execution slot for prune" `isInfixOf` queuedPrune && not ("dev/provider" `isInfixOf` queuedPrune))
  mhStatusAt mh key (Just "2") "native smoke testing"
  checked <- readIORef ref
  let (_, retained) = frame 0 Map.empty 120 (snapshot Executing) checked
  assertTrue "retained version only" ("consumer-2" `isInfixOf` retained && not ("9/9" `isInfixOf` retained))
  let image info = ReadySnapshot 2 1 0 Map.empty [(ImageStage False 4 6 "building image" info, Executing)]
      consumer = state {msJobs = Map.singleton key (JobWaiting "waiting on materialize image")}
      (before, _) = frame 0 Map.empty 120 (image Nothing) consumer
      (_, built) = frame (60 * second) before 120 (image (Just "installing packages")) consumer
  assertTrue "live image detail preserves step count and action time" (all (`isInfixOf` built) ["RUNNING", "WAITING", "building image: installing packages", "4/6  00:01:00", "0/1 [", "1/2 jobs"])

testTimerColumns :: IO ()
testTimerColumns = do
  let barless = "app/barless"
      young = "app/young"
      jobs =
        Map.fromList
          [ (barless, JobActive (ActiveJob 0 0 "installing 界界界界 alongside e\x0301")),
            ("app/wrap", JobActive (ActiveJob 0 0 (T.replicate 100 "x"))),
            ("app/wait-a", JobWaiting "waiting on disk"),
            ("app/wait-b", JobWaiting "waiting on another package")
          ]
      draw now old height activeJobs =
        let runningGrants = Map.fromList [(key, Executing) | key <- [barless, "app/wrap", young], Map.member key activeJobs]
            grants = ReadySnapshot 5 (Map.size runningGrants + 1) 0 runningGrants [(ImageStage False 4 6 "build" Nothing, Executing)]
            panel = MultiState "Updating" 5 0 activeJobs Map.empty Nothing Nothing
         in renderTimedMulti now old ColorOff (Just (TerminalSize height 100)) 0 id (Just grants) panel
      second = 1000000000
      (initial, _) = draw 0 Map.empty 20 jobs
      currentJobs = Map.insert young (JobActive (ActiveJob 0 0 "a longer action whose timer has yet to reach the threshold")) jobs
      (_, untimed) = draw 0 Map.empty 20 currentJobs
      (_, full) = draw (30 * second) initial 20 currentJobs
      (_, folded) = draw (30 * second) initial 3 currentJobs
      timer = "00:00:30"
      imageKey = "materialize image"
      column key = columnOf timer (progressRow key full)
      afterBase key = Just (displayWidth (progressRow key untimed) + 2)
      withoutTimedRows = filter (\line -> all (\key -> not (key `isInfixOf` line)) [imageKey, "app/barless", "app/wait-a", "app/wait-b"]) . lines
  assertTrue "image row shows a step fraction" ("] 4/6" `isInfixOf` progressRow imageKey full)
  assertEq "wide action places the RUNNING timer two cells after the longest row" (afterBase "app/barless") (column "app/barless")
  assertEq "image and barless timers share a column" (column "app/barless") (column imageKey)
  assertEq "WAITING column starts two cells after its own longest row" (afterBase "app/wait-b") (column "app/wait-a")
  assertEq "WAITING timers share their column" (column "app/wait-a") (column "app/wait-b")
  assertTrue "WAITING column differs from RUNNING column" (column "app/wait-b" /= column imageKey)
  assertTrue "long action wraps" (any (isPrefixOf "  xxx") (lines untimed))
  assertEq "young and wrapped rows carry no timer or padding" (withoutTimedRows untimed) (withoutTimedRows full)
  assertTrue "widest RUNNING row is folded" ("Hidden:" `isInfixOf` folded && not ("app/barless" `isInfixOf` folded))
  assertEq "folding retains the image timer column" (column imageKey) (columnOf timer (progressRow imageKey folded))

testTimerColumnFit :: IO ()
testTimerColumnFit = do
  let oldKey = "app/older"
      newKey = "app/newer"
      initialJobs = Map.singleton oldKey (JobWaiting "waiting")
      jobs = Map.insert newKey (JobWaiting "waiting on a much longer prerequisite") initialJobs
      allJobs = Map.insert "app/work" (JobActive (ActiveJob 0 0 "work")) jobs
      draw now old width activeJobs =
        let grants = ReadySnapshot 3 1 0 (Map.singleton "app/work" Executing) []
            panel = MultiState "Updating" 3 0 activeJobs Map.empty Nothing Nothing
         in renderTimedMulti now old ColorOff (Just (TerminalSize 12 width)) 0 id (Just grants) panel
      second = 1000000000
      (initial, _) = draw 0 Map.empty 100 initialJobs
      (started, _) = draw (359970 * second) initial 100 allJobs
      (wideTimers, wide) = draw (360000 * second) started 100 allJobs
      (_, untimed) = draw 0 Map.empty narrowWidth allJobs
      (_, wideBase) = draw 0 Map.empty 100 allJobs
      narrowWidth = displayWidth (progressRow "app/newer" wideBase) + 2 + length ("00:00:30" :: String)
      (narrowTimers, narrow) = draw (360001 * second) wideTimers narrowWidth allJobs
      (_, restored) = draw (360002 * second) narrowTimers 100 allJobs
      waitRows = filter (isPrefixOf "WAITING") . lines
  assertTrue "100-hour duration fits on its own shorter row" (displayWidth (progressRow "app/older" untimed) + 2 + length ("100:00:01" :: String) <= narrowWidth)
  assertTrue "both durations are visible when wide" (all (`isInfixOf` wide) ["100:00:00", "00:00:30"])
  assertEq "narrowing removes the whole WAITING column and preserves the base rows" (waitRows untimed) (waitRows narrow)
  assertTrue "the RUNNING timer still fits independently" ("00:00:31" `isSuffixOf` progressRow "app/work" narrow)
  let restoredOld = columnOf "100:00:02" (progressRow "app/older" restored)
      restoredNew = columnOf "00:00:32" (progressRow "app/newer" restored)
  assertEq "widening restores both current timers at the shared column" (Just (narrowWidth - 8), Just (narrowWidth - 8)) (restoredOld, restoredNew)

progressRow :: String -> String -> String
progressRow key frame = case filter (isInfixOf key) (lines frame) of
  row : _ -> row
  [] -> error ("missing progress row " <> key <> " in " <> show frame)

testVersionLabels :: IO ()
testVersionLabels = do
  stateRef <- newIORef (MultiState "Updating packages" 2 0 Map.empty Map.empty Nothing Nothing)
  let mh = multiHandle stateRef
      pkg = mkPackageKey "dev-util" "b"
      -- Sorts after "dev-util/b" by key but before "dev-util/b-z" by label.
      other = mkPackageKey "dev-util" "b-a"
      frame = lines . renderMulti ColorOff Nothing 0 packageKeyText <$> readIORef stateRef
      -- The row whose label is exactly @label@ and whose action is @action@.
      rowOf label action rows = case [row | row <- rows, label `elem` words row, action `isSuffixOf` row] of
        row : _ -> Just row
        [] -> Nothing
  mhStart mh pkg
  mhStart mh other
  mhStatus mh pkg "fetching"
  assertTrue "package-wide work is unversioned" . isJust . rowOf "dev-util/b" "fetching" =<< frame
  -- A version-scoped view labels its statuses and waits.
  let unit = atVersion (Just "z") mh
  mhStatus unit pkg "applying"
  rows <- frame
  assertTrue "versioned label" (isJust (rowOf "dev-util/b-z" "applying" rows))
  assertEq "rows keep key order" ["dev-util/b-z", "dev-util/b-a"] [k | row <- rows, k <- words row, "dev-util/" `isPrefixOf` k]
  mhWait unit pkg "waiting for disk space"
  assertTrue "versioned wait" . isJust . rowOf "dev-util/b-z" "waiting for disk space" =<< frame
  -- An explicit version wins over the view's; a new version replaces the old.
  mhStatusAt unit pkg (Just "y") "smoke testing"
  assertTrue "explicit version" . isJust . rowOf "dev-util/b-y" "smoke testing" =<< frame
  mhStatus mh pkg "pruning"
  rows' <- frame
  assertTrue "package-wide work clears the version" (isJust (rowOf "dev-util/b" "pruning" rows'))
  assertTrue "no stale version" (isNothing (rowOf "dev-util/b-y" "pruning" rows'))
  -- Terminal outcomes drop the version and count the package once.
  mhStatus unit pkg "committing"
  mhSuccess mh pkg
  mhStatus unit other "applying"
  mhFail mh other "boom"
  s <- readIORef stateRef
  assertEq "one completion" 1 (msSucceeded s)
  assertEq "one row left" [other] (Map.keys (msJobs s))
  assertEq "no versions left" Map.empty (msVersions s)
  assertTrue "failed row is unversioned" . isJust . rowOf "dev-util/b-a" "boom" =<< frame
  -- Updating a finished row cannot attach a version to it.
  mhStatus unit pkg "late"
  assertEq "finished rows stay unversioned" Map.empty . msVersions =<< readIORef stateRef

testMultiProgressDrawThrowNoHang :: IO ()
testMultiProgressDrawThrowNoHang = do
  cfg <- mkEnabledProgressConfig
  void $
    assertFinishesWithin "multi draw throw" $
      withMultiProgressIO drawBombIO cfg "Checking" 1 $
        \_ -> pure ()

testMultiProgressBodyThrowNoHang :: IO ()
testMultiProgressBodyThrowNoHang = do
  cfg <- mkEnabledProgressConfig
  er <-
    assertFinishesWithin "multi body throw" $
      try @SomeException $
        withMultiProgressIO defaultPanelIO cfg "Checking" 1 $ \_ ->
          throwIO (userError "body boom")
  case er of
    Left _ -> pure ()
    Right () -> do
      hPutStrLn stderr "multi body throw: expected exception to propagate"
      exitFailure

testMultiProgressPanelFailSuccess :: IO ()
testMultiProgressPanelFailSuccess = do
  cfg <- mkEnabledProgressConfig
  -- Panel dies on first draw; body still succeeds.
  r1 <-
    assertFinishesWithin "multi panel fail success" $
      withMultiProgressIO drawBombIO cfg "Checking" 1 $
        \_ -> pure (42 :: Int)
  assertEq "multi panel fail returns body" 42 r1
  -- Stuck draw forces cancel-after-grace; body result preserved.
  r2 <-
    assertFinishesWithin "multi panel cancel success" $
      withMultiProgressIO stuckDrawIO cfg "Checking" 1 $
        \_ -> pure (7 :: Int)
  assertEq "multi panel cancel returns body" 7 r2

testStepProgressDrawThrowNoHang :: IO ()
testStepProgressDrawThrowNoHang = do
  cfg <- mkEnabledProgressConfig
  void $
    assertFinishesWithin "step draw throw" $
      withStepProgressIO drawBombIO cfg 1 $
        \_ -> pure ()

testStepProgressBodyThrowNoHang :: IO ()
testStepProgressBodyThrowNoHang = do
  cfg <- mkEnabledProgressConfig
  er <-
    assertFinishesWithin "step body throw" $
      try @SomeException $
        withStepProgressIO defaultPanelIO cfg 1 $ \_ ->
          throwIO (userError "body boom")
  case er of
    Left _ -> pure ()
    Right () -> do
      hPutStrLn stderr "step body throw: expected exception to propagate"
      exitFailure

testStepProgressPanelFailSuccess :: IO ()
testStepProgressPanelFailSuccess = do
  cfg <- mkEnabledProgressConfig
  r1 <-
    assertFinishesWithin "step panel fail success" $
      withStepProgressIO drawBombIO cfg 1 $
        \_ -> pure ("ok" :: String)
  assertEq "step panel fail returns body" "ok" r1
  r2 <-
    assertFinishesWithin "step panel cancel success" $
      withStepProgressIO stuckDrawIO cfg 1 $
        \_ -> pure ("ok2" :: String)
  assertEq "step panel cancel returns body" "ok2" r2

testPauseClearThrowLockNotStuck :: IO ()
testPauseClearThrowLockNotStuck = do
  cfg <- mkEnabledProgressConfig
  void $
    assertFinishesWithin "pause clear throw" $
      withMultiProgressIO clearBombIO cfg "Checking" 1 $ \_ -> do
        -- Clear under pause throws, but withDrawLock must release.
        er <- try @SomeException (pauseActivePanel cfg)
        case er of
          Left _ -> pure ()
          Right () -> do
            hPutStrLn stderr "pause clear throw: expected clear bomb"
            exitFailure
        -- Resume must not block indefinitely on an abandoned draw lock.
        resumeActivePanel cfg
        pure ()
