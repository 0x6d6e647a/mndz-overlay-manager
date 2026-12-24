{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

module Test.CLI (environmentTests, tests) where

import CLI.Jobs
  ( GrantState (..),
    ReadySnapshot (..),
    SharedWork (..),
    SmokeSetup (..),
    SmokeStage (..),
    StepPriority (..),
    WaitReason (..),
    mapConcurrentlyN,
    newPackSlot,
    newReadyPool,
    newWorkBudget,
    readySnapshot,
    releaseReadyStep,
    resumeReadyStep,
    scheduledSmokeSetup,
    withImageActivity,
    withPackPool,
    withPackSlot,
    withReadyStep,
    withSharedStep,
    withWorkSlot,
    workBudgetCapacity,
  )
import CLI.Parser
  ( ColorMode (..),
    CountSource (..),
    Counts (..),
    Options (..),
    commandTreeSync,
    parserInfo,
    resolveColorMode,
    resolveCounts,
    resolveVerbosity,
    showTopLevelHelpExit1,
  )
import CLI.Parser qualified as CLI
import CLI.Parser qualified as V
import CLI.Progress
  ( ActiveJob (..),
    DrawPlan (..),
    JobRow (..),
    MultiHandle (..),
    MultiState (..),
    PanelIO (..),
    ProgressConfig,
    TerminalSize (..),
    defaultPanelIO,
    mkProgressConfig,
    multiHandle,
    noopMultiHandle,
    pauseActivePanel,
    planDraw,
    renderMulti,
    renderReadyMulti,
    resumeActivePanel,
    withMultiProgressIO,
    withStepProgressIO,
  )
import Colog (LogAction (..), Message, Msg (..))
import Colog qualified as C
import Config.Loader (ConfigError (..), loadConfig)
import Config.Types (CountSettings (..), OverlayConfig (..), noCountSettings)
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (cancel, mapConcurrently, race, wait, withAsync)
import Control.Concurrent.Chan (newChan, readChan, writeChan)
import Control.Concurrent.MVar (MVar, newEmptyMVar, newMVar, putMVar, takeMVar)
import Control.Concurrent.STM (atomically, check)
import Control.Exception (SomeException, bracket_, throwIO, try)
import Control.Monad (forever, replicateM, unless, void, when)
import Data.Aeson (eitherDecodeStrict')
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as BS
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isInfixOf, nub, sort, sortBy)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, isNothing)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Text.IO qualified as TIO
import GHC.Stack (callStack)
import Logging.Bootstrap
  ( beginLogHold,
    flushLogHold,
    fmtMessageColored,
    mkLogHold,
    mkLogger,
    showSeverityColored,
    verbosityToSeverity,
  )
import Metrics.Core (Metrics (..), SpanId (..), noopMetrics)
import Metrics.Startup (metricsCommandName)
import Options.Applicative
  ( ParseError (ShowHelpText),
    ParserResult (..),
    defaultPrefs,
    execParserPure,
    getParseResult,
    parserFailure,
    renderFailure,
  )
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
import System.Environment (lookupEnv, setEnv, unsetEnv)
import System.Exit (ExitCode (..), exitFailure)
import System.FilePath (takeDirectory, (</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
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

tests :: TestTree
tests =
  testGroup
    "CLI"
    [ testCase "Verbosity Resolution" testVerbosityResolution,
      testCase "Severity Filter Mapping" testSeverityFilterMapping,
      testCase "Severity Colors" testSeverityColors,
      testCase "No Color Strips Escapes" testNoColorStripsEscapes,
      testCase "Jobs Bound" testJobsBound,
      testCase "Ready steps prioritize providers, preserve age and recover from cancellation" testReadyOrder,
      testCase "One-slot grant snapshots" (testGrantSnapshot 1),
      testCase "Two-slot grant snapshots" (testGrantSnapshot 2),
      testCase "Smoke probes compete for fresh grants and cancel cleanly" testSmokeGrants,
      testCase "One consumer batch grant through image handoff" testSharedGrant,
      testCase "Pending pack retains job and package key" testReadyPack,
      testCase "Pack FIFO across provider, repeated archive and failed tar" (testPackOrder False),
      testCase "Pack head cancellation" (testPackOrder True),
      testCase "Jobs One Serial" testJobsOneSerial,
      testCase "Work Budget Bound" testWorkBudgetBound,
      testCase "Resolve Jobs" testResolveJobs,
      testCase "Resolve config counts" testResolveConfigCounts,
      testCase "Count applicability" testCountApplicability,
      testCase "Net jobs help" testNetJobsHelp,
      testCase "Parser Pure Commands" testParserPureCommands,
      testCase "Commands that use the Gentoo tree" testCommandTreeSync,
      testCase "Parser github-token" testParserGitHubToken,
      testCase "Parser Residual Edges" testParserResidualEdges,
      testCase "ExcludeParser" testExcludeParser,
      testCase "ExcludeHelp" testExcludeHelp,
      testCase "Parser smoke" testParserSmoke,
      testCase "Parser update gate flag and help" testParserUpdateGate,
      testCase "Parser rebuild" testParserRebuild,
      testCase "Help Catalogs Eclean And Distfiles" testHelpCatalogDistfiles,
      testCase "Show Top Level Help Exit 1" testShowTopLevelHelpExit1,
      testCase "Logger Hold And Filter" testLoggerHoldAndFilter
    ]

-- | Tests that change the environment of the test process. test/Main.hs runs
-- them one at a time, before any other test.
environmentTests :: [TestTree]
environmentTests =
  [testCase "Resolve Color Mode" testResolveColorMode]

------------------------------------------------------------------------
-- Verbosity / logging / concurrency
------------------------------------------------------------------------

testVerbosityResolution :: IO ()
testVerbosityResolution = do
  assertEq "default" V.Warn (resolveVerbosity Nothing 0)
  assertEq "single -v" V.Info (resolveVerbosity Nothing 1)
  assertEq "double -v" V.Debug (resolveVerbosity Nothing 2)
  assertEq "triple caps at debug" V.Debug (resolveVerbosity Nothing 5)
  assertEq "explicit overrides -v" V.Error (resolveVerbosity (Just V.Error) 2)
  assertEq "explicit warn overrides -vv" V.Warn (resolveVerbosity (Just V.Warn) 2)
  assertEq "explicit debug" V.Debug (resolveVerbosity (Just V.Debug) 0)

testSeverityFilterMapping :: IO ()
testSeverityFilterMapping = do
  assertEq "error" C.Error (verbosityToSeverity V.Error)
  assertEq "warn" C.Warning (verbosityToSeverity V.Warn)
  assertEq "info" C.Info (verbosityToSeverity V.Info)
  assertEq "debug" C.Debug (verbosityToSeverity V.Debug)
  -- filterBySeverity keeps messages with severity >= threshold
  assertTrue "warn hides info" (C.Info < C.Warning)
  assertTrue "warn shows warning" (C.Warning >= C.Warning)
  assertTrue "debug shows all" (C.Debug <= C.Info && C.Debug <= C.Error)

testSeverityColors :: IO ()
testSeverityColors = do
  let err = showSeverityColored ColorOn C.Error
      info = showSeverityColored ColorOn C.Info
      warn = showSeverityColored ColorOn C.Warning
      dbg = showSeverityColored ColorOn C.Debug
  assertTrue "error has escape" ("\ESC[" `T.isInfixOf` err)
  assertTrue "info has escape" ("\ESC[" `T.isInfixOf` info)
  assertTrue "warning has escape" ("\ESC[" `T.isInfixOf` warn)
  assertTrue "debug has escape" ("\ESC[" `T.isInfixOf` dbg)
  assertTrue "error tag text" ("[Error]" `T.isInfixOf` err)
  assertTrue "info tag text" ("[Info]" `T.isInfixOf` info)

testNoColorStripsEscapes :: IO ()
testNoColorStripsEscapes = do
  let plain = showSeverityColored ColorOff C.Error
      msg =
        Msg
          { msgSeverity = C.Warning,
            msgStack = callStack,
            msgText = "hello"
          }
      formatted = fmtMessageColored ColorOff msg
  assertTrue "plain error no esc" (not ("\ESC[" `T.isInfixOf` plain))
  assertTrue "plain still has tag" ("[Error]" `T.isInfixOf` plain)
  assertTrue "fmt no esc" (not ("\ESC[" `T.isInfixOf` formatted))
  assertTrue "fmt has warning" ("[Warning]" `T.isInfixOf` formatted)
  assertTrue "fmt has body" ("hello" `T.isInfixOf` formatted)

testReadyOrder :: IO ()
testReadyOrder = do
  queued <- newChan
  order <- newChan
  release <- newEmptyMVar
  started <- newEmptyMVar
  let metrics = noopMetrics {mEnabled = True, mSpanStart = \_ _ -> writeChan queued () >> pure (SpanId 0)}
  pool <- newReadyPool metrics 1
  let step key = withReadyStep pool (Just (key :: String))
      mark key priority = step key priority (writeChan order key)
  result <- race (threadDelay 5_000_000) $
    withAsync (step "running" OrdinaryStep (putMVar started () >> takeMVar release)) $ \running -> do
      readChan queued
      -- The span-start hook fires when a step is queued, not when it is
      -- granted the slot, so wait until "running" really holds it.
      takeMVar started
      withAsync (mark "oldest" OrdinaryStep) $ \oldest -> do
        readChan queued
        withAsync (mark "cancelled" UnlocksWork) $ \cancelled -> do
          readChan queued
          cancel cancelled
          withAsync (mark "younger" OrdinaryStep) $ \younger -> do
            readChan queued
            withAsync (mark "provider" UnlocksWork) $ \provider -> do
              readChan queued
              putMVar release ()
              mapM_ wait [running, oldest, younger, provider]
              replicateM 3 (readChan order)
  assertEq "eligible provider first, then oldest ready" (Right ["provider", "oldest", "younger"]) result

testReadyPack :: IO ()
testReadyPack = do
  queued <- newChan
  order <- newChan
  entered <- newEmptyMVar
  release <- newEmptyMVar
  let metrics = noopMetrics {mEnabled = True, mSpanStart = \_ _ -> writeChan queued () >> pure (SpanId 0)}
  pool <- newReadyPool metrics 2
  pack <- newPackSlot
  let step key = withReadyStep pool (Just (key :: String)) OrdinaryStep
  result <- race (threadDelay 5_000_000) $
    withPackPool pack pool $
      withAsync (step "packing" (withPackSlot pack (putMVar entered () >> takeMVar release))) $ \packing -> do
        readChan queued
        readChan queued
        takeMVar entered
        withAsync (step "second" (withPackSlot pack (writeChan order ("pack" :: String)))) $ \second -> do
          readChan queued
          readChan queued
          withAsync (step "second" (writeChan order "same key")) $ \same -> do
            readChan queued
            view <- atomically (readySnapshot pool)
            assertEq "queued duplicate cannot mask the pack waiter" (ReadySnapshot 2 2 1 (Map.fromList [("packing", Packing), ("second", AwaitPack)]) []) view
            withAsync (step "third" (pure ())) $ \third -> do
              readChan queued
              before <- atomically (readySnapshot pool)
              assertEq "third job cannot start" (Just AwaitExecution) (Map.lookup "third" (packageGrants before))
              putMVar release ()
              mapM_ wait [packing, second, same, third]
              replicateM 2 (readChan order)
  assertEq "duplicate runs after compression" (Right ["pack", "same key"]) result

testPackOrder :: Bool -> IO ()
testPackOrder cancelHead = do
  probed <- newIORef False
  pool <- newReadyPool noopMetrics {mPackContext = writeIORef probed True >> pure Nothing} 3
  slot <- newPackSlot
  release <- newEmptyMVar
  order <- newChan
  busy <- newIORef False
  let step k = withReadyStep pool (Just (k :: String))
      await k state = atomically $ do
        view <- readySnapshot pool
        check (Map.lookup k (packageGrants view) == Just state)
      archive k =
        withPackSlot slot $
          bracket_
            (atomicModifyIORef' busy (True,) >>= assertEq "exclusive" False)
            (writeIORef busy False)
            (writeChan order (k :: String))
      failed = do
        result <- try @SomeException (withPackSlot slot (takeMVar release >> throwIO (userError "tar failed")))
        either (const (pure ())) (const (assertFailure "expected tar failure")) result
      owner = step "owner" UnlocksWork (failed >> archive "again")
  withPackPool slot pool $
    withAsync owner $ \a -> do
      await "owner" Packing
      withAsync (step "first" OrdinaryStep (archive "first")) $ \b -> do
        await "first" AwaitPack
        withAsync (step "provider" UnlocksWork (archive "provider")) $ \c -> do
          await "provider" AwaitPack
          when cancelHead (cancel b)
          putMVar release ()
          unless cancelHead (wait b)
          mapM_ wait [a, c]
          let expected = ["first" | not cancelHead] <> ["provider", "again"]
          assertEq "FIFO" expected =<< replicateM (length expected) (readChan order)
  assertEq "no leaked grants" (ReadySnapshot 3 0 0 Map.empty []) =<< atomically (readySnapshot pool)
  putMVar release ()
  failed
  archive "standalone"
  assertEq "no memory sampling when disabled" False =<< readIORef probed

testGrantSnapshot :: Int -> IO ()
testGrantSnapshot capacity = do
  pool <- newReadyPool noopMetrics capacity
  pack <- newPackSlot
  let step key = withReadyStep pool (Just (key :: T.Text)) OrdinaryStep
      snapshot = atomically (readySnapshot pool)
      verify label used packed states = do
        observed <- snapshot
        assertEq label (ReadySnapshot capacity used packed (Map.fromList states) []) observed
        let rows = Map.fromList [(key, JobActive (ActiveJob 9 2 "work")) | (key, _) <- states]
            panel = MultiState "Updating packages" 4 0 rows Map.empty Nothing Nothing
            frame = lines (renderReadyMulti ColorOff (Just (TerminalSize 10 120)) 0 id (Just observed) panel)
            count marker = length (filter (isInfixOf marker) frame)
        assertEq (label <> " running rows") used (count "RUNNING")
        assertEq (label <> " waiting rows") (length states - used) (count "WAITING")
        assertEq (label <> " only executing rows show counters") used (count "2/9")
      holder = step "other"
      fill action =
        if capacity == 2
          then do
            started <- newEmptyMVar
            stop <- newEmptyMVar
            withAsync (holder (putMVar started () >> takeMVar stop)) $ \worker -> do
              takeMVar started
              action
              putMVar stop ()
              wait worker
          else action
      others = [("other", Executing) | capacity == 2]
      checkOwner label grant = verify label capacity (if grant == Packing then 1 else 0) (("owner", grant) : others)
      await key state = atomically $ do
        view <- readySnapshot pool
        check (Map.lookup key (packageGrants view) == Just state)
      exercise = fill $ withPackPool pack pool $ step "owner" $ do
        checkOwner "granted" Executing
        checkOwner "ordinary after pack" Executing
        withAsync (step "cancel" (pure ())) $ \pending -> do
          await "cancel" AwaitExecution
          withPackSlot pack $ verify "pack before queued work" capacity 1 (("cancel", AwaitExecution) : ("owner", Packing) : others)
          verify "queued" capacity 0 (("cancel", AwaitExecution) : ("owner", Executing) : others)
          cancel pending
          checkOwner "cancelled waiter removed" Executing
        releaseReadyStep pool
        verify "released" (capacity - 1) 0 (("owner", Released Dependency) : others)
        stop <- newEmptyMVar
        withAsync (step "replacement" (takeMVar stop)) $ \replacement -> do
          await "replacement" Executing
          withAsync (await "owner" AwaitExecution >> putMVar stop ()) $ \barrier -> do
            resumeReadyStep pool
            wait barrier
          wait replacement
        checkOwner "resumed" Executing
  assertEq "grant barriers finish" (Right ()) =<< race (threadDelay 5000000) exercise
  verify "removed" 0 0 []
  blocked <- newEmptyMVar
  withAsync (step "owner" (withPackPool pack pool (withPackSlot pack (takeMVar blocked)))) $ \worker -> do
    await "owner" Packing
    cancel worker
  verify "cancelled pack releases both resources" 0 0 []

testSmokeGrants :: IO ()
testSmokeGrants = do
  pool <- newReadyPool noopMetrics 1
  order <- newIORef []
  finishNative <- newEmptyMVar
  finishProvider <- newEmptyMVar
  let stage = runSmokeStage (scheduledSmokeSetup pool)
      record name = modifyIORef' order (++ [name :: String])
      probes = do
        stage (SandboxProbe Native) (record "native" >> takeMVar finishNative)
        stage (SandboxProbe Prefix) (record "prefix")
      package key = withReadyStep pool (Just (key :: String))
      await predicate = atomically (readySnapshot pool >>= check . predicate)
      shared op state = await (elem (SmokePrerequisite op, state) . sharedGrants)
      queued key = await ((== Just AwaitExecution) . Map.lookup key . packageGrants)
      exercise = withAsync probes $ \smoke -> do
        shared (SandboxProbe Native) Executing
        withAsync (package "ordinary" OrdinaryStep (record "ordinary")) $ \ordinary -> do
          queued "ordinary"
          withAsync (package "provider" UnlocksWork (record "provider" >> takeMVar finishProvider)) $ \provider -> do
            queued "provider"
            putMVar finishNative ()
            shared (SandboxProbe Prefix) AwaitExecution
            putMVar finishProvider ()
            mapM_ wait [provider, smoke, ordinary]
      empty = assertEq "no stale steps" (ReadySnapshot 1 0 0 Map.empty []) =<< atomically (readySnapshot pool)
  assertEq "probe handoff completes" (Right ()) =<< race (threadDelay 5000000) exercise
  assertEq "oldest eligible provider, then probe before ordinary work" ["native", "provider", "prefix", "ordinary"] =<< readIORef order
  empty
  package "owner" OrdinaryStep $
    withAsync (stage CreateSnapshot (pure ())) $ \pending -> do
      shared CreateSnapshot AwaitExecution
      cancel pending
      assertEq "only the owner remains" (ReadySnapshot 1 1 0 (Map.singleton "owner" Executing) []) =<< atomically (readySnapshot pool)
  withAsync (stage CreateSnapshot (takeMVar finishNative)) $ \running -> do
    shared CreateSnapshot Executing
    cancel running
  empty

testSharedGrant :: IO ()
testSharedGrant = do
  pool <- newReadyPool noopMetrics 1
  let batch = PreparingConsumers ("dev/provider" :: T.Text)
      waiting = JobWaiting "waiting for preparation"
      jobs = Map.fromList [("dev/a", waiting), ("dev/b", waiting)]
      state = MultiState "Updating packages" 2 0 jobs Map.empty Nothing Nothing
      checkFrame owner expected absent = do
        view <- atomically (readySnapshot pool)
        assertEq "one shared grant" (ReadySnapshot 1 1 0 Map.empty [(owner, Executing)]) view
        let frame = renderReadyMulti ColorOff (Just (TerminalSize 10 120)) 0 id (Just view) state
            count marker = length (filter (isInfixOf marker) (lines frame))
        assertEq "one running, two waiting, no outcome" (1, 2, 1) (count "RUNNING", count "WAITING", count "0/2")
        assertEq "temporary identity" (1, 0) (count expected, count absent)
      checkBatch = checkFrame batch "consumers of dev/provider" "materialize image"
  withSharedStep pool batch UnlocksWork $ do
    checkBatch
    withImageActivity pool $ checkFrame MaterializeImage "materialize image" "consumers of dev/provider"
    checkBatch
    void (try @SomeException (withImageActivity pool (throwIO (userError "ensure failed"))))
    checkBatch
  assertEq "shared row removed" (ReadySnapshot 1 0 0 Map.empty []) =<< atomically (readySnapshot pool)

testJobsBound :: IO ()
testJobsBound = do
  results <- mapConcurrentlyN noopMetrics 4 pure [1 .. 10 :: Int]
  assertEq "preserves values" [1 .. 10] (sort results)

-- | With --jobs 1, concurrent slots never exceed one in-flight job.

-- | With --jobs 1, concurrent slots never exceed one in-flight job.
testJobsOneSerial :: IO ()
testJobsOneSerial = do
  inFlight <- newIORef (0 :: Int)
  maxSeen <- newIORef (0 :: Int)
  let job _ = do
        cur <-
          atomicModifyIORef' inFlight $ \n ->
            let n' = n + 1 in (n', n')
        atomicModifyIORef' maxSeen $ \m -> (max m cur, ())
        threadDelay 20_000
        atomicModifyIORef' inFlight $ \n -> (n - 1, ())
        pure ()
  void $ mapConcurrentlyN noopMetrics 1 job [1 .. 6 :: Int]
  peak <- readIORef maxSeen
  assertEq "jobs 1 peak concurrency" 1 peak
  -- Also verify higher bound can exceed 1 when work overlaps.
  inFlight2 <- newIORef (0 :: Int)
  maxSeen2 <- newIORef (0 :: Int)
  let job2 _ = do
        cur <-
          atomicModifyIORef' inFlight2 $ \n ->
            let n' = n + 1 in (n', n')
        atomicModifyIORef' maxSeen2 $ \m -> (max m cur, ())
        threadDelay 50_000
        atomicModifyIORef' inFlight2 $ \n -> (n - 1, ())
        pure ()
  void $ mapConcurrentlyN noopMetrics 3 job2 [1 .. 6 :: Int]
  peak2 <- readIORef maxSeen2
  assertTrue "jobs 3 can exceed 1" (peak2 > 1)

testWorkBudgetBound :: IO ()
testWorkBudgetBound = do
  let jobs = 3
  assertEq "capacity 2*jobs" 6 (workBudgetCapacity jobs)
  assertEq "capacity jobs=1" 2 (workBudgetCapacity 1)
  assertEq "capacity jobs=0 treated as 1" 2 (workBudgetCapacity 0)
  budget <- newWorkBudget jobs
  inFlight <- newIORef (0 :: Int)
  maxSeen <- newIORef (0 :: Int)
  let unit _ = withWorkSlot budget $ do
        cur <-
          atomicModifyIORef' inFlight $ \n ->
            let n' = n + 1 in (n', n')
        atomicModifyIORef' maxSeen $ \m -> (max m cur, ())
        threadDelay 30_000
        atomicModifyIORef' inFlight $ \n -> (n - 1, ())
  void $ mapConcurrently unit [1 .. 20 :: Int]
  peak <- readIORef maxSeen
  assertTrue "peak <= 2*jobs" (peak <= workBudgetCapacity jobs)
  assertTrue "peak can exceed 1" (peak > 1)

------------------------------------------------------------------------
-- CLI.Parser pure resolvers and execParserPure
------------------------------------------------------------------------

testResolveColorMode :: IO ()
testResolveColorMode = do
  offFlag <- resolveColorMode True
  assertEq "--no-color flag" ColorOff offFlag
  withNoColorEnv (Just "1") $ do
    offEnv <- resolveColorMode False
    assertEq "NO_COLOR set" ColorOff offEnv
  withNoColorEnv (Just "") $ do
    onEmpty <- resolveColorMode False
    assertEq "empty NO_COLOR keeps color" ColorOn onEmpty
  withNoColorEnv Nothing $ do
    onUnset <- resolveColorMode False
    assertEq "NO_COLOR unset keeps color" ColorOn onUnset

-- | Temporarily set or clear @NO_COLOR@, restoring the prior value afterward.
-- Only for 'environmentTests'.
withNoColorEnv :: Maybe String -> IO a -> IO a
withNoColorEnv mVal action = do
  prev <- lookupEnv "NO_COLOR"
  let restore = case prev of
        Nothing -> unsetEnv "NO_COLOR"
        Just v -> setEnv "NO_COLOR" v
      install = case mVal of
        Nothing -> unsetEnv "NO_COLOR"
        Just v -> setEnv "NO_COLOR" v
  bracket_ install restore action

testResolveJobs :: IO ()
testResolveJobs = do
  let counts cpus = countsWith cpus noCountSettings
      triple c = (cJobs c, cMakeJobs c, cXzThreads c)
      tuple c = (triple c, cNetJobs c)
  assertEq "update defaults" (Just ((2, 4, 4), 8)) (tuple <$> counts 8 ["update"])
  assertEq "one CPU" (Just ((1, 1, 1), 1)) (tuple <$> counts 1 ["update"])
  assertEq "one CPU outdated" (Just 1) (cNetJobs <$> counts 1 ["outdated"])
  assertEq "independent overrides" (Just ((1, 8, 12), 8)) (tuple <$> counts 8 (words "--jobs 1 --xz-threads 12 update"))
  assertEq "net jobs independent of jobs" (Just ((1, 8, 8), 8)) (tuple <$> counts 8 (words "--jobs 1 update"))
  assertEq "explicit net jobs on update" (Just ((2, 4, 4), 3)) (tuple <$> counts 8 (words "--net-jobs 3 update"))
  assertEq "explicit net jobs above CPUs" (Just 32) (cNetJobs <$> counts 8 (words "--net-jobs 32 update"))
  assertEq "explicit net jobs on outdated" (Just 3) (cNetJobs <$> counts 8 (words "--net-jobs 3 outdated"))
  assertEq "plain outdated net jobs" (Just 8) (cNetJobs <$> counts 8 ["outdated"])
  assertEq "smoke workers" (Just (4, 16, 16)) (triple <$> counts 64 (words "--jobs 4 smoke"))
  mapM_ (\cmd -> assertEq cmd Nothing (triple <$> counts 8 ["--jobs", "1", cmd])) ["list", "github-token", "eclean"]
  assertEq "gencache" (Just (8, 1, 1)) (triple <$> counts 8 ["gencache"])
  mapM_
    (\args -> assertEq args Nothing (counts 8 (words args)))
    ["--jobs 0 update", "--net-jobs 0 outdated", "--net-jobs x outdated", "--make-jobs -1 smoke", "--xz-threads 0 update", "--xz-threads 2 smoke", "--make-jobs 2 outdated", "--make-jobs 2 gencache"]

-- | Resolved counts for @args@ on a host with @cpus@ processors and the given
-- config count settings.
countsWith :: Int -> CountSettings -> [String] -> Maybe Counts
countsWith cpus settings args = do
  (opts, _) <- getParseResult (CLI.parseOptionsPure args)
  cmd <- optCommand opts
  pure (resolveCounts cpus cmd opts settings)

-- | Per-setting precedence of option, config key and default.
testResolveConfigCounts :: IO ()
testResolveConfigCounts = do
  let triple c = (cJobs c, cMakeJobs c, cXzThreads c)
      sources c = (cJobsSource c, cNetJobsSource c, cMakeJobsSource c, cXzThreadsSource c)
      with = countsWith 8
  assertEq
    "config jobs applies and tool counts follow it"
    (Just ((4, 2, 2), 8))
    ((\c -> (triple c, cNetJobs c)) <$> with noCountSettings {csJobs = Just 4} ["update"])
  assertEq
    "config jobs 1 gives tool counts of the processor count"
    (Just (1, 8, 8))
    (triple <$> with noCountSettings {csJobs = Just 1} ["update"])
  assertEq "option wins over key" (Just 2) (cJobs <$> with noCountSettings {csJobs = Just 4} (words "--jobs 2 update"))
  assertEq
    "option for one count leaves the other keys in effect"
    (Just (2, 3))
    ((\c -> (cJobs c, cXzThreads c)) <$> with noCountSettings {csJobs = Just 4, csXzThreads = Just 3} (words "--jobs 2 update"))
  assertEq
    "derived tool counts follow the option over the key"
    (Just (2, 4))
    ((\c -> (cJobs c, cMakeJobs c)) <$> with noCountSettings {csJobs = Just 4} (words "--jobs 2 update"))
  assertEq "config net jobs on outdated" (Just 3) (cNetJobs <$> with noCountSettings {csNetJobs = Just 3} ["outdated"])
  assertEq "config xz threads above the processor count" (Just 12) (cXzThreads <$> with noCountSettings {csXzThreads = Just 12} ["update"])
  assertEq "config make jobs on smoke" (Just 6) (cMakeJobs <$> with noCountSettings {csMakeJobs = Just 6} ["smoke"])
  assertEq "config jobs on gencache" (Just 3) (cJobs <$> with noCountSettings {csJobs = Just 3} ["gencache"])
  assertEq
    "sources are chosen per setting"
    (Just (CountFromCli, CountFromConfig, CountFromDefault, CountFromConfig))
    (sources <$> with noCountSettings {csNetJobs = Just 5, csXzThreads = Just 3} (words "--jobs 2 update"))
  assertEq
    "inapplicable key ignored"
    (Just (8, CountFromDefault))
    ((\c -> (cNetJobs c, cNetJobsSource c)) <$> with noCountSettings {csXzThreads = Just 4} ["outdated"])
  assertTrue "xz-threads key does not make smoke fail" (isJust (with noCountSettings {csXzThreads = Just 4} ["smoke"]))
  assertEq
    "inapplicable option still a usage error"
    Nothing
    (with noCountSettings {csXzThreads = Just 4} (words "--xz-threads 2 smoke"))
  assertEq
    "bad option is a usage error whatever the config says"
    Nothing
    (with noCountSettings {csJobs = Just 4} (words "--jobs 0 update"))

-- | @--jobs@ and @--net-jobs@ applicability and their usage-error messages.
testCountApplicability :: IO ()
testCountApplicability = do
  let failure args = case CLI.parseOptionsPure args of
        Failure f -> Just (fst (renderFailure f "mndz-overlay-manager"))
        _ -> Nothing
      rejects args needle =
        assertTrue
          (unwords args <> " rejected with " <> needle)
          (maybe False (isInfixOf needle) (failure args))
      accepts args = assertTrue (unwords args <> " accepted") (isNothing (failure args))
  rejects ["--jobs", "2", "outdated"] "--jobs does not apply to this command"
  rejects ["--net-jobs", "4", "smoke"] "--net-jobs does not apply to this command"
  rejects ["--net-jobs", "4", "gencache"] "--net-jobs does not apply to this command"
  rejects ["--net-jobs", "4", "list"] "--net-jobs does not apply to this command"
  rejects ["--net-jobs", "0", "outdated"] "--net-jobs requires a positive integer"
  rejects ["--net-jobs", "x", "outdated"] "--net-jobs requires a positive integer"
  accepts ["--net-jobs", "4", "outdated"]
  accepts ["--net-jobs", "4", "update"]
  accepts ["--jobs", "2", "--net-jobs", "4", "update"]
  accepts ["--jobs", "2", "smoke"]
  accepts ["--jobs", "2", "gencache"]
  assertEq
    "net jobs parsed"
    (Just (Just 4))
    (optNetJobs . fst <$> getParseResult (CLI.parseOptionsPure ["--net-jobs", "4", "outdated"]))

-- | Help text documents @--net-jobs@ separately from @--jobs@.
testNetJobsHelp :: IO ()
testNetJobsHelp = do
  let helpOf args = case execParserPure defaultPrefs parserInfo args of
        Failure f -> do
          let (msg, code) = renderFailure f "mndz-overlay-manager"
          assertEq (unwords args <> " exits 0 without config") ExitSuccess code
          pure (unwords (words msg))
        _ -> do
          hPutStrLn stderr ("expected help for " <> unwords args)
          exitFailure
  outdated <- helpOf ["outdated", "--help"]
  assertTrue "outdated help describes --net-jobs" ("--net-jobs limits concurrent package checks (default host CPUs)" `isInfixOf` outdated)
  assertTrue "outdated help does not mention --jobs" (not ("--jobs" `isInfixOf` outdated))
  update <- helpOf ["update", "--help"]
  assertTrue "update help describes --net-jobs as planning" ("--net-jobs limits concurrent package planning (default host CPUs)" `isInfixOf` update)
  assertTrue "update help separates --jobs" ("--jobs, which limits package execution slots" `isInfixOf` update)
  top <- helpOf ["--help"]
  assertTrue "top help lists --jobs" ("--jobs" `isInfixOf` top)
  assertTrue "top help says counts have config keys" ("each also has a config key of the same name (positive integer)" `isInfixOf` top)
  assertTrue "top help lists --net-jobs" ("--net-jobs" `isInfixOf` top)

-- | @list@, @eclean@, and @github-token@ never resolve the tree;
-- @outdated --refresh@ and @update --refresh@ force a sync.
testCommandTreeSync :: IO ()
testCommandTreeSync = do
  let parse args = getParseResult (execParserPure defaultPrefs parserInfo args)
      sync args = commandTreeSync <$> (optCommand =<< parse args)
  assertEq "list" (Just Nothing) (sync ["list"])
  assertEq "eclean" (Just Nothing) (sync ["eclean"])
  assertEq "github-token" (Just Nothing) (sync ["github-token"])
  assertEq "outdated" (Just (Just False)) (sync ["outdated"])
  assertEq "outdated --refresh" (Just (Just True)) (sync ["outdated", "--refresh"])
  assertEq "update --refresh" (Just (Just True)) (sync ["update", "--refresh"])
  assertEq "update" (Just (Just False)) (sync ["update"])
  assertEq "gencache" (Just (Just False)) (sync ["gencache"])
  assertEq "smoke syncs only when due" (Just (Just False)) (sync ["smoke"])

testParserPureCommands :: IO ()
testParserPureCommands = do
  let parse args = getParseResult (execParserPure defaultPrefs parserInfo args)
  case parse ["list"] of
    Just opts -> do
      assertEq "list cmd" (Just CLI.List) (optCommand opts)
      assertEq "list no config" Nothing (optConfig opts)
      assertEq "list no jobs" Nothing (optJobs opts)
      assertEq "list no net jobs" Nothing (optNetJobs opts)
      assertEq "list color on default" False (optNoColor opts)
    Nothing -> do
      hPutStrLn stderr "parse list failed"
      exitFailure
  case parse ["outdated", "dev-lang/go", "mise"] of
    Just opts ->
      assertEq
        "outdated targets"
        (Just (CLI.Outdated {CLI.outdatedRefresh = False, CLI.outdatedTargets = ["dev-lang/go", "mise"], CLI.outdatedExcludeTokens = []}))
        (optCommand opts)
    Nothing -> do
      hPutStrLn stderr "parse outdated failed"
      exitFailure
  case parse ["update"] of
    Just opts -> assertEq "update all" (Just (CLI.Update {CLI.updateRefresh = False, CLI.updateTargets = [], CLI.updateExcludeTokens = [], updateNoCompileCache = False})) (optCommand opts)
    Nothing -> do
      hPutStrLn stderr "parse update failed"
      exitFailure
  case parse ["update", "dev-util/hk"] of
    Just opts ->
      assertEq
        "update one"
        (Just (CLI.Update {CLI.updateRefresh = False, CLI.updateTargets = ["dev-util/hk"], CLI.updateExcludeTokens = [], updateNoCompileCache = False}))
        (optCommand opts)
    Nothing -> do
      hPutStrLn stderr "parse update target failed"
      exitFailure
  case parse ["gencache"] of
    Just opts ->
      assertEq
        "gencache default"
        (Just (CLI.Gencache {CLI.gencacheTargets = [], CLI.gencacheForce = False, CLI.gencacheExcludeTokens = []}))
        (optCommand opts)
    Nothing -> do
      hPutStrLn stderr "parse gencache failed"
      exitFailure
  case parse ["gencache", "--force", "dev-lang/go"] of
    Just opts ->
      assertEq
        "gencache force"
        (Just (CLI.Gencache {CLI.gencacheTargets = ["dev-lang/go"], CLI.gencacheForce = True, CLI.gencacheExcludeTokens = []}))
        (optCommand opts)
    Nothing -> do
      hPutStrLn stderr "parse gencache --force failed"
      exitFailure
  case parse ["--config", "/tmp/om.toml", "--overlay-path", "/tmp/ov", "--distfiles-path", "/tmp/df", "--net-jobs", "8", "--no-progress", "--no-color", "-v", "outdated"] of
    Just opts -> do
      assertEq "global config" (Just "/tmp/om.toml") (optConfig opts)
      assertEq "global overlay" (Just "/tmp/ov") (optOverlayPath opts)
      assertEq "global distfiles" (Just "/tmp/df") (optDistfilesPath opts)
      assertEq "global net jobs" (Just 8) (optNetJobs opts)
      assertEq "no jobs set" Nothing (optJobs opts)
      assertEq "global no-progress" True (optNoProgress opts)
      assertEq "global no-color" True (optNoColor opts)
      assertEq "global no-metrics default" False (optNoMetrics opts)
      assertEq "global -v" V.Info (optVerbosity opts)
      assertEq "global + outdated" (Just (CLI.Outdated False [] [])) (optCommand opts)
    Nothing -> do
      hPutStrLn stderr "parse globals + outdated failed"
      exitFailure
  case parse ["eclean"] of
    Just opts -> assertEq "eclean cmd" (Just CLI.Eclean) (optCommand opts)
    Nothing -> do
      hPutStrLn stderr "parse eclean failed"
      exitFailure
  case parse ["github-token"] of
    Just opts ->
      assertEq
        "github-token cmd"
        (Just (CLI.GitHubToken {CLI.githubTokenForce = False}))
        (optCommand opts)
    Nothing -> do
      hPutStrLn stderr "parse github-token failed"
      exitFailure
  case parse ["github-token", "--force"] of
    Just opts ->
      assertEq
        "github-token force"
        (Just (CLI.GitHubToken {CLI.githubTokenForce = True}))
        (optCommand opts)
    Nothing -> do
      hPutStrLn stderr "parse github-token --force failed"
      exitFailure
  case parse ["--log-level", "error", "outdated"] of
    Just opts -> assertEq "log-level error" V.Error (optVerbosity opts)
    Nothing -> do
      hPutStrLn stderr "parse log-level failed"
      exitFailure
  case parse [] of
    Just opts -> assertEq "bare no command" Nothing (optCommand opts)
    Nothing -> do
      hPutStrLn stderr "parse bare failed"
      exitFailure
  case parse ["not-a-command"] of
    Nothing -> pure ()
    Just opts -> do
      hPutStrLn stderr $ "expected parse failure, got " <> show opts
      exitFailure

-- | Residual verbosity / work-command edges beyond the baseline parser cases.
testParserResidualEdges :: IO ()
testParserResidualEdges = do
  let parse args = getParseResult (execParserPure defaultPrefs parserInfo args)
  case parse ["-vv", "list"] of
    Just opts -> assertEq "double -v is debug" V.Debug (optVerbosity opts)
    Nothing -> do
      hPutStrLn stderr "parse -vv list failed"
      exitFailure
  case parse ["--verbose", "--verbose", "list"] of
    Just opts -> assertEq "long verbose twice" V.Debug (optVerbosity opts)
    Nothing -> do
      hPutStrLn stderr "parse --verbose twice failed"
      exitFailure
  case parse ["--log-level", "info", "list"] of
    Just opts -> assertEq "log-level info" V.Info (optVerbosity opts)
    Nothing -> do
      hPutStrLn stderr "parse log-level info failed"
      exitFailure
  case parse ["--log-level", "warn", "list"] of
    Just opts -> assertEq "log-level warn" V.Warn (optVerbosity opts)
    Nothing -> do
      hPutStrLn stderr "parse log-level warn failed"
      exitFailure
  case parse ["--log-level", "debug", "list"] of
    Just opts -> assertEq "log-level debug" V.Debug (optVerbosity opts)
    Nothing -> do
      hPutStrLn stderr "parse log-level debug failed"
      exitFailure
  case parse ["-v", "--log-level", "error", "list"] of
    Just opts -> assertEq "log-level wins over -v" V.Error (optVerbosity opts)
    Nothing -> do
      hPutStrLn stderr "parse -v + log-level failed"
      exitFailure
  case parse ["--log-level", "nope", "list"] of
    Nothing -> pure ()
    Just opts -> do
      hPutStrLn stderr $ "expected invalid log-level failure, got " <> show opts
      exitFailure
  case parse ["outdated"] of
    Just opts -> assertEq "outdated all" (Just (CLI.Outdated {CLI.outdatedRefresh = False, CLI.outdatedTargets = [], CLI.outdatedExcludeTokens = []})) (optCommand opts)
    Nothing -> do
      hPutStrLn stderr "parse outdated bare failed"
      exitFailure
  case parse ["gencache", "dev-lang/go", "--force"] of
    Just opts ->
      assertEq
        "gencache force after target"
        (Just (CLI.Gencache {CLI.gencacheTargets = ["dev-lang/go"], CLI.gencacheForce = True, CLI.gencacheExcludeTokens = []}))
        (optCommand opts)
    Nothing -> do
      hPutStrLn stderr "parse gencache target --force failed"
      exitFailure
  case parse ["update", "a/b", "c/d"] of
    Just opts ->
      assertEq
        "update multi"
        (Just (CLI.Update {CLI.updateRefresh = False, CLI.updateTargets = ["a/b", "c/d"], CLI.updateExcludeTokens = [], updateNoCompileCache = False}))
        (optCommand opts)
    Nothing -> do
      hPutStrLn stderr "parse update multi failed"
      exitFailure
  case parse ["outdated", "--refresh", "crush"] of
    Just opts ->
      assertEq
        "outdated refresh"
        (Just (CLI.Outdated {CLI.outdatedRefresh = True, CLI.outdatedTargets = ["crush"], CLI.outdatedExcludeTokens = []}))
        (optCommand opts)
    Nothing -> do
      hPutStrLn stderr "parse outdated --refresh failed"
      exitFailure
  case parse ["update", "--refresh"] of
    Just opts ->
      assertEq
        "update refresh"
        (Just (CLI.Update {CLI.updateRefresh = True, CLI.updateTargets = [], CLI.updateExcludeTokens = [], updateNoCompileCache = False}))
        (optCommand opts)
    Nothing -> do
      hPutStrLn stderr "parse update --refresh failed"
      exitFailure

testExcludeParser :: IO ()
testExcludeParser = do
  let commandOf label args =
        case execParserPure defaultPrefs parserInfo args of
          Success opts -> pure (optCommand opts)
          Failure failure -> do
            let (msg, _) = renderFailure failure "mndz-overlay-manager"
            hPutStrLn stderr $ label <> " expected success: " <> msg
            exitFailure
          CompletionInvoked _ -> do
            hPutStrLn stderr $ label <> " expected success, got completion"
            exitFailure
      assertFail label args =
        case execParserPure defaultPrefs parserInfo args of
          Failure failure -> do
            let (_, code) = renderFailure failure "mndz-overlay-manager"
            assertEq (label <> " exit") (ExitFailure 1) code
          Success opts -> do
            hPutStrLn stderr $ label <> ": expected failure, got " <> show opts
            exitFailure
          CompletionInvoked _ -> do
            hPutStrLn stderr $ label <> ": expected failure, got completion"
            exitFailure
  comma <- commandOf "comma" ["gencache", "--exclude", "dev-util/codex,dev-util/crush"]
  assertEq
    "comma list remains one token for target resolution"
    (Just (CLI.Gencache [] False ["dev-util/codex,dev-util/crush"]))
    comma
  padded <-
    commandOf "padded" ["outdated", "--exclude", "  dev-util/codex \t\n dev-util/crush  "]
  assertEq
    "padded tokens trimmed"
    ( Just
        ( CLI.Outdated
            { CLI.outdatedRefresh = False,
              CLI.outdatedTargets = [],
              CLI.outdatedExcludeTokens = ["dev-util/codex", "dev-util/crush"]
            }
        )
    )
    padded
  repeated <-
    commandOf
      "repeated"
      ["update", "--exclude", "dev-util/codex", "--exclude", "dev-util/crush"]
  assertEq
    "repeated flags"
    ( Just
        ( CLI.Update
            { CLI.updateRefresh = False,
              CLI.updateTargets = [],
              CLI.updateExcludeTokens = ["dev-util/codex", "dev-util/crush"],
              CLI.updateNoCompileCache = False
            }
        )
    )
    repeated
  positionalComma <-
    commandOf "positional comma" ["outdated", "dev-util/codex,dev-util/crush"]
  assertEq
    "positional comma stays one target"
    ( Just
        ( CLI.Outdated
            { CLI.outdatedRefresh = False,
              CLI.outdatedTargets = ["dev-util/codex,dev-util/crush"],
              CLI.outdatedExcludeTokens = []
            }
        )
    )
    positionalComma
  excludeThenPos <-
    commandOf
      "exclude then positional"
      ["outdated", "--exclude", "dev-util/codex", "dev-util/crush"]
  assertEq
    "exclude does not swallow the next positional"
    ( Just
        ( CLI.Outdated
            { CLI.outdatedRefresh = False,
              CLI.outdatedTargets = ["dev-util/crush"],
              CLI.outdatedExcludeTokens = ["dev-util/codex"]
            }
        )
    )
    excludeThenPos
  assertFail "empty value" ["update", "--exclude", ""]
  assertFail "whitespace-only" ["update", "--exclude", "   "]
  assertFail "list rejects exclude" ["list", "--exclude", "dev-util/codex"]
  assertFail "eclean rejects exclude" ["eclean", "--exclude", "dev-util/codex"]
  assertFail "github-token rejects exclude" ["github-token", "--exclude", "dev-util/codex"]
  assertFail "global exclude rejected" ["--exclude", "dev-util/codex", "outdated"]

testExcludeHelp :: IO ()
testExcludeHelp = do
  let helpOf label args =
        case execParserPure defaultPrefs parserInfo args of
          Failure failure -> pure (renderFailure failure "mndz-overlay-manager")
          Success opts -> do
            hPutStrLn stderr $ label <> ": expected help, got " <> show opts
            exitFailure
          CompletionInvoked _ -> do
            hPutStrLn stderr $ label <> ": expected help, got completion"
            exitFailure
      assertDocuments label rendered = do
        let msg = unwords (words rendered)
        assertTrue (label <> " names --exclude") ("--exclude" `isInfixOf` msg)
        assertTrue (label <> " whitespace-separated") ("whitespace-separated" `isInfixOf` msg)
        assertTrue (label <> " quoted list") ("--exclude 'a b'" `isInfixOf` msg)
        assertTrue (label <> " repeatable") ("repeatable" `isInfixOf` msg)
        assertTrue (label <> " positional selection") ("positional selection" `isInfixOf` msg)
        assertTrue (label <> " whole inventory") ("whole inventory" `isInfixOf` msg)
        assertTrue (label <> " empty selection") ("empty selection is an error" `isInfixOf` msg)
  (outdatedMsg, outdatedCode) <- helpOf "outdated" ["outdated", "--help"]
  assertEq "outdated help exits 0 without config" ExitSuccess outdatedCode
  assertDocuments "outdated" outdatedMsg
  (updateMsg, updateCode) <- helpOf "update" ["update", "--help"]
  assertEq "update help exits 0 without config" ExitSuccess updateCode
  assertDocuments "update" updateMsg
  (gencacheMsg, gencacheCode) <- helpOf "gencache" ["gencache", "--help"]
  assertEq "gencache help exits 0 without config" ExitSuccess gencacheCode
  assertDocuments "gencache" gencacheMsg
  assertTrue "gencache help still documents --force" ("--force" `isInfixOf` gencacheMsg)
  (smokeMsg, smokeCode) <- helpOf "smoke" ["smoke", "--help"]
  assertEq "smoke help exits 0 without config" ExitSuccess smokeCode
  assertDocuments "smoke" smokeMsg
  (topMsg, topCode) <- helpOf "top" ["--help"]
  assertEq "top help exits 0 without config" ExitSuccess topCode
  assertTrue "top help does not document --exclude" (not ("--exclude" `isInfixOf` topMsg))
  (listMsg, listCode) <- helpOf "list" ["list", "--help"]
  assertEq "list help exits 0 without config" ExitSuccess listCode
  assertTrue "list help does not document --exclude" (not ("--exclude" `isInfixOf` listMsg))

testParserSmoke :: IO ()
testParserSmoke = do
  let parse = execParserPure defaultPrefs parserInfo
      cmdOf args = optCommand =<< getParseResult (parse args)
      helpOf args = case parse args of
        Failure failure -> pure (renderFailure failure "mndz-overlay-manager")
        _ -> do
          hPutStrLn stderr ("expected help for " <> unwords args)
          exitFailure
  let both = [Native, Prefix]
  assertEq "no targets" (Just (CLI.Smoke [] [] False False both False)) (cmdOf ["smoke"])
  assertEq
    "compile cache flags"
    (Just (CLI.Smoke ["crush"] [] True True both False))
    (cmdOf ["smoke", "--no-compile-cache", "--reset-compile-cache", "crush"])
  assertEq
    "targets and exclude"
    (Just (CLI.Smoke ["crush", "deno-bin"] ["dev-util/codex", "dev-util/hk"] False False both False))
    (cmdOf ["smoke", "crush", "deno-bin", "--exclude", "dev-util/codex dev-util/hk"])
  assertEq "type native" (Just [Native]) (CLI.smokeTypes <$> cmdOf ["smoke", "--type", "native"])
  assertEq "type prefix" (Just [Prefix]) (CLI.smokeTypes <$> cmdOf ["smoke", "--type", "prefix"])
  assertEq "type all" (Just both) (CLI.smokeTypes <$> cmdOf ["smoke", "--type", "all"])
  assertEq "invalid type" Nothing (cmdOf ["smoke", "--type", "chroot"])
  assertEq
    "type and reset with a target"
    (Just (CLI.Smoke ["crush"] [] False False [Prefix] True))
    (cmdOf ["smoke", "--type", "prefix", "--reset-prefix-image", "crush"])
  let pure' args = fst <$> getParseResult (V.parseOptionsPure args)
      pureFailure args = case V.parseOptionsPure args of
        Failure failure -> Just (renderFailure failure "mndz-overlay-manager")
        _ -> Nothing
  assertEq "reset with all" (Just True) (fmap CLI.smokeResetPrefixImage . optCommand =<< pure' ["smoke", "--reset-prefix-image"])
  case pureFailure ["smoke", "--type", "native", "--reset-prefix-image"] of
    Just (msg, code) -> do
      assertEq "native reset exits 1" (ExitFailure 1) code
      assertTrue "native reset names the flag" ("--reset-prefix-image" `isInfixOf` msg)
    Nothing -> do
      hPutStrLn stderr "expected --type native --reset-prefix-image to fail"
      exitFailure
  case pureFailure ["smoke", "--type", "chroot"] of
    Just (_, code) -> assertEq "invalid type exits 1" (ExitFailure 1) code
    Nothing -> do
      hPutStrLn stderr "expected --type chroot to fail"
      exitFailure
  assertEq "refresh rejected" Nothing (cmdOf ["smoke", "--refresh"])
  assertEq "jobs is global" (Just (Just 8)) (optJobs <$> getParseResult (parse ["--jobs", "8", "smoke", "crush"]))
  (msg, code) <- helpOf ["smoke", "--help"]
  assertEq "smoke help exits 0 without config" ExitSuccess code
  mapM_
    (\needle -> assertTrue ("smoke help mentions " <> needle) (needle `isInfixOf` unwords (words msg)))
    ["PACKAGE...", "test all discovered packages", "--exclude", "whitespace-separated", "--jobs", "build", "--make-jobs", "sequentially", "fresh", "containerd image store", "accepted before the subcommand", "--no-compile-cache", "--reset-compile-cache", "mndz-smoke-compile-cache", "--type native|prefix|all", "default: all", "Gentoo stage3", "Gentoo Prefix on CentOS 7", "several hours", "--reset-prefix-image", "fresh prefix bootstrap"]
  assertTrue "smoke help has no --refresh" (not ("--refresh" `isInfixOf` msg))
  (topMsg, topCode) <- helpOf ["--help"]
  assertEq "top help exits 0" ExitSuccess topCode
  assertTrue "top help lists smoke" ("smoke" `isInfixOf` topMsg)
  assertTrue "top help describes smoke" ("in a clean container" `isInfixOf` unwords (words topMsg))

testParserUpdateGate :: IO ()
testParserUpdateGate = do
  let parse = execParserPure defaultPrefs parserInfo
      cmdOf args = optCommand =<< getParseResult (parse args)
      helpOf args = case parse args of
        Failure failure -> pure (renderFailure failure "mndz-overlay-manager")
        _ -> do
          hPutStrLn stderr ("expected help for " <> unwords args)
          exitFailure
  assertEq "default uses the cache" (Just (CLI.Update False [] [] False)) (cmdOf ["update"])
  assertEq "opt-out" (Just (CLI.Update False ["hk"] [] True)) (cmdOf ["update", "--no-compile-cache", "hk"])
  assertEq
    "flag with exclude"
    (Just (CLI.Update False [] ["dev-util/mise"] True))
    (cmdOf ["update", "--no-compile-cache", "--exclude", "dev-util/mise"])
  (msg, code) <- helpOf ["update", "--help"]
  assertEq "update help exits 0" ExitSuccess code
  let flat = unwords (words msg)
  mapM_
    (\needle -> assertTrue ("update help mentions " <> needle) (needle `isInfixOf` flat))
    ["smoke-tested", "before anything about it is published or committed", "overlay is pushed", "--no-compile-cache", "without the per-package compile cache", "both smoke types, native and prefix"]

testParserRebuild :: IO ()
testParserRebuild = do
  let parse = execParserPure defaultPrefs parserInfo
      cmdOf args = optCommand =<< getParseResult (parse args)
      helpOf args = case parse args of
        Failure failure -> pure (renderFailure failure "mndz-overlay-manager")
        _ -> do
          hPutStrLn stderr ("expected a failure for " <> unwords args)
          exitFailure
  assertEq "packages" (Just (CLI.Rebuild ["opencode", "dev-util/crush"] False)) (cmdOf ["rebuild", "opencode", "dev-util/crush"])
  assertEq "no compile cache" (Just (CLI.Rebuild ["opencode"] True)) (cmdOf ["rebuild", "--no-compile-cache", "opencode"])
  (usage, usageCode) <- helpOf ["rebuild"]
  assertEq "no package exits 1" (ExitFailure 1) usageCode
  assertTrue "no package names the argument" ("PACKAGE..." `isInfixOf` usage)
  assertEq "exclude rejected" Nothing (cmdOf ["rebuild", "opencode", "--exclude", "dev-util/crush"])
  assertEq "refresh rejected" Nothing (cmdOf ["rebuild", "--refresh", "opencode"])
  assertEq "syncs only when due" (Just (Just False)) (commandTreeSync <$> cmdOf ["rebuild", "opencode"])
  assertEq "count options are those of update" (Just (V.countsApply (CLI.Update False [] [] False))) (V.countsApply <$> cmdOf ["rebuild", "opencode"])
  assertEq "recorded as rebuild" (Just (Just "rebuild")) (metricsCommandName <$> cmdOf ["rebuild", "opencode"])
  (msg, code) <- helpOf ["rebuild", "--help"]
  assertEq "rebuild help exits 0" ExitSuccess code
  let flat = unwords (words msg)
  mapM_
    (\needle -> assertTrue ("rebuild help mentions " <> needle) (needle `isInfixOf` flat))
    [ "at least one PACKAGE",
      "already in the overlay as new ebuild revisions with newly built dependency assets",
      "accepts a moved upstream tag",
      "never deletes a release",
      "--no-compile-cache",
      "before the subcommand"
    ]
  (topMsg, _) <- helpOf ["--help"]
  assertTrue "top help lists rebuild" ("Rebuild the overlay's versions" `isInfixOf` unwords (words topMsg))

-- | Top-level and @eclean --help@ catalog manager distfiles surfaces.
testHelpCatalogDistfiles :: IO ()
testHelpCatalogDistfiles = do
  let topFailure = parserFailure defaultPrefs parserInfo (ShowHelpText Nothing) mempty
      (topMsg, _) = renderFailure topFailure "mndz-overlay-manager"
  assertTrue "top help lists eclean" ("eclean" `isInfixOf` topMsg)
  assertTrue "top help lists github-token" ("github-token" `isInfixOf` topMsg)
  assertTrue "top help lists distfiles-path" ("distfiles-path" `isInfixOf` topMsg)
  assertTrue "top help lists no-metrics" ("--no-metrics" `isInfixOf` topMsg)
  assertTrue "top help names GNU time" ("/usr/bin/time" `isInfixOf` topMsg)
  case getParseResult (execParserPure defaultPrefs parserInfo ["--no-metrics", "outdated"]) of
    Just opts -> assertEq "global no-metrics" True (optNoMetrics opts)
    Nothing -> do
      hPutStrLn stderr "parse --no-metrics outdated failed"
      exitFailure
  case execParserPure defaultPrefs parserInfo ["eclean", "--help"] of
    Failure failure -> do
      let (msg, _) = renderFailure failure "mndz-overlay-manager"
      assertTrue "eclean help mentions manager" ("manager" `isInfixOf` msg || "distfiles" `isInfixOf` msg)
      assertTrue "eclean help mentions private/cache" ("cache" `isInfixOf` msg || "private" `isInfixOf` msg)
      assertTrue "eclean help mentions system not cleaned" ("system" `isInfixOf` msg)
    Success _ -> do
      hPutStrLn stderr "expected eclean --help Failure, got Success"
      exitFailure
    CompletionInvoked _ -> do
      hPutStrLn stderr "expected eclean --help Failure, got CompletionInvoked"
      exitFailure
  case execParserPure defaultPrefs parserInfo ["outdated", "--help"] of
    Failure failure -> do
      let (msg, _) = renderFailure failure "mndz-overlay-manager"
      assertTrue "outdated help mentions refresh" ("refresh" `isInfixOf` msg)
      assertTrue
        "outdated help does not claim no local flags"
        (not ("No subcommand-local flags" `isInfixOf` msg))
    Success _ -> do
      hPutStrLn stderr "expected outdated --help Failure, got Success"
      exitFailure
    CompletionInvoked _ -> do
      hPutStrLn stderr "expected outdated --help Failure, got CompletionInvoked"
      exitFailure
  case execParserPure defaultPrefs parserInfo ["update", "--help"] of
    Failure failure -> do
      let (msg, _) = renderFailure failure "mndz-overlay-manager"
      assertTrue "update help mentions refresh" ("refresh" `isInfixOf` msg)
    Success _ -> do
      hPutStrLn stderr "expected update --help Failure, got Success"
      exitFailure
    CompletionInvoked _ -> do
      hPutStrLn stderr "expected update --help Failure, got CompletionInvoked"
      exitFailure

testParserGitHubToken :: IO ()
testParserGitHubToken = do
  case execParserPure defaultPrefs parserInfo ["github-token", "--help"] of
    Failure failure -> do
      let (msg, code) = renderFailure failure "mndz-overlay-manager"
      assertEq "help exit 0" ExitSuccess code
      assertTrue "mentions force" ("force" `isInfixOf` msg)
      assertTrue "mentions wrap" ("password" `isInfixOf` msg || "wrap" `isInfixOf` msg)
      assertTrue "mentions fine-grained" ("fine-grained" `isInfixOf` msg || "github_pat_" `isInfixOf` msg)
      assertTrue "globals before subcommand" ("before the subcommand" `isInfixOf` unwords (words msg))
    Success _ -> do
      hPutStrLn stderr "expected github-token --help Failure, got Success"
      exitFailure
    CompletionInvoked _ -> do
      hPutStrLn stderr "expected github-token --help Failure, got CompletionInvoked"
      exitFailure

testShowTopLevelHelpExit1 :: IO ()
testShowTopLevelHelpExit1 = do
  result <- try @ExitCode showTopLevelHelpExit1
  case result of
    Left (ExitFailure 1) -> pure ()
    Left other -> do
      hPutStrLn stderr $ "expected ExitFailure 1, got " <> show other
      exitFailure
    Right _ -> do
      hPutStrLn stderr "showTopLevelHelpExit1 returned unexpectedly"
      exitFailure

testLoggerHoldAndFilter :: IO ()
testLoggerHoldAndFilter = do
  hold <- mkLogHold
  let logger = mkLogger V.Warn ColorOff hold
  captured <- newIORef ([] :: [T.Text])
  let capture =
        LogAction $ \msg ->
          atomicModifyIORef' captured (\xs -> (xs <> [msgText msg], ()))
  beginLogHold hold
  unLogAction logger (Msg {msgSeverity = C.Info, msgStack = callStack, msgText = "info-hidden"})
  unLogAction logger (Msg {msgSeverity = C.Warning, msgStack = callStack, msgText = "warn-held"})
  unLogAction logger (Msg {msgSeverity = C.Error, msgStack = callStack, msgText = "err-held"})
  flushLogHold hold capture
  msgs <- readIORef captured
  assertEq "held warn/error only, in order" ["warn-held", "err-held"] msgs
  -- ColorOn + Debug path: hold debug messages then flush
  hold2 <- mkLogHold
  let loggerColor = mkLogger V.Debug ColorOn hold2
  captured2 <- newIORef ([] :: [T.Text])
  let capture2 =
        LogAction $ \msg ->
          atomicModifyIORef' captured2 (\xs -> (xs <> [msgText msg], ()))
  beginLogHold hold2
  unLogAction loggerColor (Msg {msgSeverity = C.Debug, msgStack = callStack, msgText = "dbg-held"})
  flushLogHold hold2 capture2
  msgs2 <- readIORef captured2
  assertEq "debug held under ColorOn" ["dbg-held"] msgs2
  -- Non-hold emit path (writes filtered sink to stderr)
  unLogAction logger (Msg {msgSeverity = C.Warning, msgStack = callStack, msgText = "warn-direct"})
