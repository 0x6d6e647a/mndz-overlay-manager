{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import CLI.Jobs (SmokeSetup)
import CLI.Parser
  ( ColorMode,
    Counts (..),
    Options (..),
    parseOptions,
    resolveColorMode,
    resolveCounts,
    showTopLevelHelpExit1,
  )
import CLI.Parser qualified as Cmd
import CLI.Progress
  ( MultiHandle (..),
    ProgressConfig (..),
    detachActivePanel,
    mhStatus,
    mkProgressConfig,
    pauseActivePanel,
    progressEnabled,
    resumeActivePanel,
    runProgressStep,
    withMultiProgress,
    withSmokeProgress,
    withStepProgress,
  )
import Colog (LogAction, Message, WithLog, logError, logInfo, logWarning, usingLoggerT)
import Config.Loader
  ( configErrorMessage,
    defaultConfigPath,
    loadConfig,
    loadConfigAllowPlaintextToken,
  )
import Config.Types (CacheMaxSize, OverlayConfig (..))
import Control.Concurrent.MVar (newMVar)
import Control.Exception (IOException, bracket, finally, handle, throwIO, try)
import Control.Monad (forM, forM_, unless, void, when)
import Control.Monad.IO.Class (MonadIO, liftIO)
import Data.Aeson ((.=))
import Data.Bifunctor (first)
import Data.Containers.ListUtils (nubOrd)
import Data.Either (fromRight)
import Data.Foldable (for_)
import Data.IORef (newIORef)
import Data.Maybe (isJust)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (getCurrentTime)
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Conc (getNumProcessors)
import Logging.Bootstrap (LogHold, mkLogHold, mkLogger)
import Metrics.Container (productionCgroupRoots)
import Metrics.Core (Metrics (..), setCount, withSpan, withSpanResult)
import Metrics.Failure (RunFailure (..), recordLogEvents)
import Metrics.Process (timedRunner)
import Metrics.Run (RunSetup (..), countsAttrs, invocationFor, withRunMetrics)
import Metrics.Sampler (productionSamplerConfig, startSampler)
import Metrics.Startup
  ( MetricsStart (..),
    commandName,
    metricsGate,
    productionMetricsStartupOps,
  )
import Overlay.Discovery (collectEbuilds, discoveryErrorMessage)
import Overlay.Types (Ebuild (..), ebuildAtom)
import Overlay.Validation (OverlayError (..), validateOverlay)
import Overlay.Version (prettyVersion)
import Process.Owner (currentOwner)
import Process.Priority (EffectivePriority, PriorityRequest)
import Process.Priority.Apply (applyCommandPriority, productionThreadOps)
import Smoke.Ceilings (loadHostCeilings)
import Smoke.Check (SmokeDef)
import Smoke.CompileCache
  ( CacheState,
    CacheUse (..),
    HelperCfg (..),
    PrepareCfg (..),
    PrepareResult (..),
    compileCacheLockPath,
    finishCache,
    newCacheStateWithWarning,
    prepareCompileCache,
    recordCacheReport,
    recordCleanup,
    rememberCleanup,
    removalSummary,
    withPackageCache,
  )
import Smoke.Container
  ( FailStage (..),
    OverlayMount (..),
    RunOutcome (..),
    RunResult (..),
    SmokeContainerCfg (..),
    checkUidFor,
    performRun,
    runNotStarted,
    runOutcomeSpan,
    runSandboxProbe,
    withSmokeContainer,
  )
import Smoke.Definitions (definitionErrors, lookupSmokeDef)
import Smoke.Image
  ( SmokeImageConfig (..),
    defaultSmokeCacheDir,
    ensureSmokeImage,
    smokeImageTag,
  )
import Smoke.Plan (PackageInput (..), PlannedItem (..), SmokeRun (..), expandTypes, laneRuntimeFor, planSmokeRuns, runAtom, smokeTechnique)
import Smoke.Prefix.Image (PrefixImageConfig (..), ensurePrefixImage, githubUpstreamBootstrapHead, prefixArchFor, prefixImageTag, readPrefixToolchain)
import Smoke.Preflight (gatePrerequisites, smokePreflight)
import Smoke.Run
  ( ItemOutcome (..),
    SmokeOps (..),
    SmokeProgress (..),
    SmokeSummary (..),
    missingDefinitions,
    pruneRunLogs,
    reportSmokeSummary,
    runSmoke,
    smokeFailureReason,
    smokeLogsRoot,
    uncommittedPackages,
  )
import Smoke.Tree (SnapshotCfg (..), dockerSafe, snapshotTag, sweepStaleSnapshots, withSnapshot)
import Smoke.Type (SmokeType (..), allSmokeTypes, smokeTypeLabel)
import System.Directory (createDirectoryIfMissing, findExecutable, makeAbsolute, removeDirectoryRecursive)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath ((</>))
import System.IO (hFlush, stdout)
import System.Posix.User (getRealUserID)
import Update.Apply (OutcomeCounts (..), failureReason, outcomeCounts, productionEbuildRunner)
import Update.Apply.Rebuild (selectRebuild)
import Update.Assets.Release (ReleaseFailure (..), ReleaseOps (..), productionReleaseOpsWithLatch)
import Update.Assets.Verify (verifyPublishedAsset, verifyUnitAssets)
import Update.Auth
  ( decryptConfigEnvelope,
    prepareGitHubToken,
    productionSecretPrompt,
  )
import Update.Check
  ( LiveGitHubMode (..),
    PackageEntry (..),
    checkOverlayWithDepsPlan,
    finishOutdatedReports,
    groupByPackage,
    groupNewest,
    needsLiveGitHubApi,
    productionFetcherWithLatch,
  )
import Update.CheckCache
  ( cacheSummaryLine,
    flushCheckCache,
    openCheckCache,
    recordCacheCounters,
    withCheckCacheTreeCommit,
  )
import Update.Deps.Plan (productionDepsPlanOpsWithLatch)
import Update.DiskSpace (productionDiskSpaceProbe)
import Update.Distfiles
  ( cleanManagerDistfiles,
    probeDistfilesDir,
    resolveDistfilesPath,
  )
import Update.Gate (GateHandle, GateIdentity (..), GateRequest (..), md5CacheDependencies, md5CacheEntryPath)
import Update.Gate.Session (GateSessionCfg (..), UnitGateCfg (..), candidateDependencies, gateWaitSpan, runUnitGate, unitObservable, withGateSession)
import Update.GentooTree (GentooTree, gentooTreeCommit, gentooTreePath, productionTreeEnv, releaseGentooTree, resolveGentooTree)
import Update.Git (checkOverlaySync, checkUpstreamSync, isGitWorkTree, productionGitOps, pushOverlayCommit, resolveOverlayTarget)
import Update.GitHub
  ( GitHubLatch,
    fetchCommittedCargoLock,
    fetchHasRepoFile,
    gitRemoteOriginUrl,
    gitRemotePushUrl,
    newGitHubLatch,
  )
import Update.GitHubHealth
  ( GitHubHealthScope (..),
    interpretHealthOutcome,
    productionGitHubHealthHttp,
    runGitHubHealthPreflight,
    runGitOperationsHealth,
  )
import Update.GitHubToken
  ( productionGitHubTokenOps,
    runGitHubTokenCommand,
  )
import Update.GpgAgent
  ( newGpgHandle,
    prepareSigningSession,
    productionGpgAgentOps,
    takeGpgSessionSupervisor,
    teardownGpgHandle,
  )
import Update.Hardcoded (lookupPolicy)
import Update.Held (defaultHeldRoot)
import Update.Http (httpLbsEither, newMetricsManager)
import Update.Materialize (EnsureConfig (..), RecipeArch (..), defaultMaterializeSidecarDir, ensureMaterializeImage, ensureNodeGypBootstrap, ensureToolsImage, hostMachineArch, lookupRecipeArch, productionEnsureNow, prunePreviousMaterializeImage, stage3DigestWith)
import Update.Md5Cache
  ( checkLayoutCacheFormats,
    gencachePackages,
    preflightGencache,
    productionEgencacheRunner,
  )
import Update.OverlayTree (newTreeLock, readEbuildEither, withNewTreeLock)
import Update.Preflight
  ( AssetsPreflight (..),
    preflightUpdateTools,
  )
import Update.Process (CommandRunner, Teardown (..), groupedCommandRunner, plainTeardown, productionCommandRunner)
import Update.Process.Docker
  ( ToolsSession,
    materializeImageEnvVar,
    reportSweep,
    resolveToolsContainerCfg,
    secretMaterializeEnvKeys,
    sweepStaleContainers,
    withToolsSession,
  )
import Update.Shutdown (Shutdown, newShutdown, pressCount, updateTeardown, withShutdownStep)
import Update.Spine
  ( UpdateSpineDeps (..),
    UpdateSpineResult (..),
    abandonProcess,
    runRebuildPhases,
    runUpdatePhases,
  )
import Update.SshAgent (productionSshAgentOps, takeSshSessionSupervisor)
import Update.TagGuard (tagFindingMessage)
import Update.TagReport (newTagNotes, observeTags, reportTagFindings)
import Update.Targets
  ( PackageSelection (..),
    emptySelectionError,
    exclusionWarning,
    selectExcluding,
    targetErrorMessage,
  )
import Update.TempWorkspace (newRunId, openRunRootWith, rrPath)
import Update.Types (ApplyOutcome (..), PackageKey (..), PackagePolicy (..), SuccessLine (..), UpdateReport (..), formatOutdatedLine, mkPackageKey, packageKeyText)
import Update.Types qualified as U

-- | Per-invocation state. @c@ is the resolved counts: '()' until the config
-- is loaded ('BaseRuntime'), 'Counts' after ('CountedRuntime'), so no code
-- that needs a count can run before the config merge.
data Runtime c = Runtime
  { rtOptions :: Options,
    rtCommand :: Cmd.Command,
    rtCounts :: c,
    rtColor :: ColorMode,
    rtLogger :: LogAction IO Message,
    rtHold :: LogHold,
    rtProgress :: ProgressConfig,
    -- | One id per invocation: temp run root, metrics directory, container labels.
    rtRunId :: String,
    -- | 'commandTreeSync' of the command: whether it reads the managed Gentoo
    -- tree, and whether it forces a sync.
    rtTreeSync :: Maybe Bool,
    -- | Command-line priority request (merged with the config's at load).
    rtPriority :: PriorityRequest,
    -- | This run's metrics directory, when the run is recorded.
    rtRunDir :: Maybe FilePath
  }

-- | Before the config load: no counts yet.
type BaseRuntime = Runtime ()

-- | After the config load: counts merged from options, config and defaults.
type CountedRuntime = Runtime Counts

rtJobs, rtNetJobs, rtMakeJobs, rtXzThreads :: CountedRuntime -> Int
rtJobs = cJobs . rtCounts
rtNetJobs = cNetJobs . rtCounts
rtMakeJobs = cMakeJobs . rtCounts
rtXzThreads = cXzThreads . rtCounts

main :: IO ()
main = do
  tookGpg <- takeGpgSessionSupervisor
  tookSsh <- takeSshSessionSupervisor
  unless (tookGpg || tookSsh) runProgram

runProgram :: IO ()
runProgram = do
  (opts, cliPriority) <- parseOptions
  color <- resolveColorMode (optNoColor opts)
  hold <- mkLogHold
  let logger = mkLogger (optVerbosity opts) color hold
  enabled <- progressEnabled (optNoProgress opts)
  pcfg <- mkProgressConfig enabled color hold logger
  case optCommand opts of
    Nothing -> showTopLevelHelpExit1
    Just cmd -> do
      runId <- newRunId
      gate <-
        metricsGate
          productionMetricsStartupOps
          (usingLoggerT logger . logWarning)
          (optNoMetrics opts)
          cmd
          runId
      let -- Warnings about the recording itself keep the plain logger.
          recorded m = recordLogEvents m <> logger
          rtFor runDir m =
            Runtime
              { rtOptions = opts,
                rtCommand = cmd,
                rtCounts = (),
                rtColor = color,
                rtLogger = recorded m,
                rtHold = hold,
                rtProgress = pcfg {pcMetrics = m, pcLogger = recorded m},
                rtRunId = runId,
                rtTreeSync = Cmd.commandTreeSync cmd,
                rtPriority = cliPriority,
                rtRunDir = runDir
              }
          dispatch runDir m = do
            registerEnvSecrets m
            usingLoggerT (recorded m) (runCommand (rtFor runDir m) cmd)
      -- A failing exit, already logged and by now recorded.
      handle (\(RunFailure _) -> exitWith (ExitFailure 1)) $ case gate of
        Left err -> do
          usingLoggerT logger (logError err)
          exitWith (ExitFailure 1)
        Right MetricsOff -> dispatch Nothing (pcMetrics pcfg)
        Right (MetricsOn dir timeVersion) ->
          withRunMetrics
            RunSetup
              { rsRunDir = dir,
                rsRunId = runId,
                rsCommand = commandName cmd,
                rsTimeVersion = timeVersion,
                rsInvocation = invocationFor cmd,
                rsWarn = usingLoggerT logger . logWarning,
                rsStartSampler = \rec -> do
                  cfg <- productionSamplerConfig
                  startSampler cfg rec
              }
            (dispatch (Just dir))

runCommand :: (WithLog env Message m, MonadIO m) => BaseRuntime -> Cmd.Command -> m ()
runCommand rt cmd =
  case cmd of
    Cmd.List -> runList rt
    Cmd.Outdated refresh pkgs excludeArgs ->
      runOutdated rt refresh pkgs excludeArgs
    Cmd.Update refresh pkgs excludeArgs noCompileCache ->
      runUpdate rt refresh pkgs excludeArgs noCompileCache
    Cmd.Rebuild pkgs noCompileCache -> runRebuild rt pkgs noCompileCache
    Cmd.Gencache targets force excludeArgs ->
      runGencache rt targets force excludeArgs
    Cmd.Smoke pkgs excludeArgs noCache resetCache types resetPrefix -> runSmokeCommand rt pkgs excludeArgs noCache resetCache types resetPrefix
    Cmd.Eclean -> runEclean rt
    Cmd.GitHubToken force -> runGitHubToken rt force

rtMetrics :: Runtime c -> Metrics
rtMetrics = pcMetrics . rtProgress

-- | Close the open command phase and open @phase.\<name\>@ (run metrics).
enterPhase :: (MonadIO m) => Runtime c -> Text -> m ()
enterPhase rt = liftIO . mEnterPhase (rtMetrics rt)

-- | Values of 'secretMaterializeEnvKeys' are redacted from recorded argv.
registerEnvSecrets :: Metrics -> IO ()
registerEnvSecrets m =
  for_ secretMaterializeEnvKeys $ \key -> do
    v <- lookupEnv key
    for_ v (mAddSecret m . T.pack)

runList :: (WithLog env Message m, MonadIO m) => BaseRuntime -> m ()
runList rt = do
  ebuilds <- loadValidatedEbuilds rt
  liftIO $ mapM_ (T.putStrLn . ebuildAtom) ebuilds

-- | Resolve positionals minus exclusions. Target errors exit before the
-- warning. An empty selection logs only the empty-selection error.
resolveCommandSelection ::
  (WithLog env Message m, MonadIO m) =>
  [PackageEntry] ->
  [Text] ->
  [Text] ->
  m [PackageKey]
resolveCommandSelection entries positionals excludes =
  case selectExcluding entries positionals excludes of
    Left errs -> do
      let msgs = map targetErrorMessage errs
      mapM_ logError msgs
      failRun (T.intercalate "\n" msgs)
    Right PackageSelection {selectedKeys, removedKeys}
      | null selectedKeys && not (null removedKeys) -> do
          let msg = emptySelectionError removedKeys
          logError msg
          failRun msg
      | otherwise -> do
          for_ (exclusionWarning removedKeys) logWarning
          pure selectedKeys

runOutdated ::
  (WithLog env Message m, MonadIO m) =>
  BaseRuntime ->
  Bool ->
  [String] ->
  [String] ->
  m ()
runOutdated rt0 refresh pkgArgs excludeArgs = do
  enterPhase rt0 "config"
  (rt, cfg, overlayResolved, ebuilds, _priority) <- loadValidatedEbuildsFull rt0
  let entries = groupNewest ebuilds
      tokens = map T.pack pkgArgs
      excludes = map T.pack excludeArgs
  enterPhase rt "select"
  resolveCommandSelection entries tokens excludes >>= \keys -> do
    let selectedEntries = [e | e <- entries, peKey e `elem` keys]
        filteredEbuilds =
          filter
            ( \eb ->
                mkPackageKey (ebuildCategory eb) (ebuildPackage eb) `elem` keys
            )
            ebuilds
        total = length selectedEntries
        byPkg = groupByPackage ebuilds
    tree <- resolveTreeOrDie rt cfg
    enterPhase rt "auth"
    (cache, cacheWarn) <-
      liftIO $
        first (withCheckCacheTreeCommit (gentooTreeCommit tree))
          <$> openCheckCache (checkCacheTtl cfg) refresh overlayResolved
    mapM_ logWarning cacheWarn
    willLive <-
      liftIO
        ( needsLiveGitHubApi
            LiveForOutdated
            cache
            overlayResolved
            selectedEntries
            byPkg
        )
    decryptCache <- liftIO (newIORef Nothing)
    let secretPrompt =
          productionSecretPrompt
            (pauseActivePanel (rtProgress rt))
            (resumeActivePanel (rtProgress rt))
    prepared <-
      liftIO (prepareGitHubToken cfg secretPrompt decryptCache willLive)
    (token, latch) <- case prepared of
      Left err -> dieError (T.unpack err)
      Right (tok, warns) -> do
        mapM_ logWarning warns
        for_ tok (liftIO . mAddSecret (rtMetrics rt))
        l <- liftIO newGitHubLatch
        when willLive $ runGitHubHealth (rtMetrics rt) l tok
        pure (tok, l)
    fetch <- liftIO (productionFetcherWithLatch (rtMetrics rt) latch token)
    depsOps <-
      liftIO
        ( productionDepsPlanOpsWithLatch
            (rtMetrics rt)
            latch
            (gentooTreePath tree)
            token
            (rtNetJobs rt)
            (Just overlayResolved)
        )
    enterPhase rt "check"
    liftIO (mWorkStarted (rtMetrics rt))
    tagNotes <- liftIO newTagNotes
    reports <-
      liftIO $
        withMultiProgress (rtProgress rt) "Checking packages" total $ \mh ->
          checkOverlayWithDepsPlan
            (rtNetJobs rt)
            mh
            fetch
            (observeTags tagNotes depsOps)
            cache
            filteredEbuilds
    liftIO (flushCheckCache cache)
    liftIO $ do
      recordCacheCounters (rtMetrics rt) cache
      setCount (rtMetrics rt) "packages.selected" total
      setCount (rtMetrics rt) "packages.needs_work" (length [() | U.Outdated _ <- map reportStatus reports])
      setCount (rtMetrics rt) "packages.failed" (length [() | U.FetchError _ <- map reportStatus reports])
    mSummary <- liftIO (cacheSummaryLine cache)
    mapM_ logInfo mSummary
    enterPhase rt "report"
    liftIO (reportTagFindings (rtProgress rt) tagFindingMessage tagNotes byPkg)
    (keep, mAbort) <- liftIO (finishOutdatedReports latch reports)
    mapM_ emitReport keep
    case mAbort of
      Just err -> do
        let keptKeys = Set.fromList (map reportKey keep)
        for_ reports $ \report ->
          unless (Set.member (reportKey report) keptKeys) (emitReport report)
        dieError (T.unpack err)
      Nothing -> pure ()

runUpdate ::
  (WithLog env Message m, MonadIO m) =>
  BaseRuntime ->
  Bool ->
  [String] ->
  [String] ->
  -- | @--no-compile-cache@
  Bool ->
  m ()
runUpdate rt0 refresh pkgArgs excludeArgs noCompileCache =
  runSpineCommand rt0 refresh pkgArgs excludeArgs noCompileCache $ \entries ebuilds selected ->
    Right (\deps -> runUpdatePhases deps entries ebuilds selected)

runRebuild ::
  (WithLog env Message m, MonadIO m) =>
  BaseRuntime ->
  [String] ->
  -- | @--no-compile-cache@
  Bool ->
  m ()
runRebuild rt0 pkgArgs noCompileCache =
  -- A rebuild never plans from the check cache.
  runSpineCommand rt0 True pkgArgs [] noCompileCache $ \entries ebuilds selected -> do
    selection <- selectRebuild (groupByPackage ebuilds) selected
    Right (\deps -> runRebuildPhases deps entries ebuilds selection)

-- | Run @update@ or @rebuild@.
runSpineCommand ::
  (WithLog env Message m, MonadIO m) =>
  BaseRuntime ->
  -- | Ignore the check cache.
  Bool ->
  [String] ->
  [String] ->
  -- | @--no-compile-cache@
  Bool ->
  -- | The command's phases for all entries, all ebuilds and the selection, or
  -- why it does not accept the selection.
  ([PackageEntry] -> [Ebuild] -> [PackageEntry] -> Either [T.Text] (UpdateSpineDeps -> IO (Either T.Text UpdateSpineResult))) ->
  m ()
runSpineCommand rt0 refresh pkgArgs excludeArgs noCompileCache phasesFor = do
  enterPhase rt0 "config"
  (rt, cfg, overlayPath, ebuilds, priority) <- loadValidatedEbuildsFull rt0
  let entries = groupNewest ebuilds
      tokens = map T.pack pkgArgs
      excludes = map T.pack excludeArgs
  enterPhase rt "select"
  resolveCommandSelection entries tokens excludes >>= \keys -> do
    let selected = [e | e <- entries, peKey e `elem` keys]
        -- Spine tools only; language/assets tools come after plan.
        spinePf =
          AssetsPreflight
            { apNeedAssets = False,
              apNeedGo = False,
              apNeedNpm = False,
              apNeedBun = False,
              apNeedCargo = False,
              apNeedDocker = False
            }
    phases <- case phasesFor entries ebuilds selected of
      Left errs -> mapM_ logError errs >> failRun (T.intercalate "\n" errs)
      Right run -> pure run
    enterPhase rt "tools"
    preflightOk <- liftIO $ runSpineToolSteps (rtProgress rt) spinePf
    case preflightOk of
      Left err -> dieError (T.unpack err)
      Right () -> pure ()
    layoutOk <- liftIO $ checkLayoutCacheFormats overlayPath
    case layoutOk of
      Left err -> dieError (T.unpack err)
      Right () -> pure ()
    distDir <-
      liftIO $
        resolveDistfilesPath
          (optDistfilesPath (rtOptions rt))
          (distfilesPath cfg)
    probeOk <- liftIO $ probeDistfilesDir distDir
    case probeOk of
      Left err -> dieError (T.unpack err)
      Right () -> pure ()
    tree <- resolveTreeOrDie rt cfg
    -- Open check cache before plan phase.
    enterPhase rt "auth"
    (cache, cacheWarn) <-
      liftIO $
        first (withCheckCacheTreeCommit (gentooTreeCommit tree))
          <$> openCheckCache (checkCacheTtl cfg) refresh overlayPath
    mapM_ logWarning cacheWarn
    willLive <-
      liftIO
        ( needsLiveGitHubApi
            LiveForUpdate
            cache
            overlayPath
            selected
            (groupByPackage ebuilds)
        )
    decryptCache <- liftIO (newIORef Nothing)
    let pcfg = rtProgress rt
        secretPrompt =
          productionSecretPrompt
            (pauseActivePanel pcfg)
            (resumeActivePanel pcfg)
    prepared <-
      liftIO (prepareGitHubToken cfg secretPrompt decryptCache willLive)
    (token, latch) <- case prepared of
      Left err -> dieError (T.unpack err)
      Right (tok, warns) -> do
        mapM_ logWarning warns
        for_ tok (liftIO . mAddSecret (rtMetrics rt))
        l <- liftIO newGitHubLatch
        when willLive $ runGitHubHealth (rtMetrics rt) l tok
        pure (tok, l)
    fetch <- liftIO (productionFetcherWithLatch (rtMetrics rt) latch token)
    depsOps <-
      liftIO
        ( productionDepsPlanOpsWithLatch
            (rtMetrics rt)
            latch
            (gentooTreePath tree)
            token
            (rtNetJobs rt)
            (Just overlayPath)
        )
    cargoLockManager <- liftIO (newMetricsManager (rtMetrics rt))
    dummyReleaseOps <-
      liftIO $
        case token of
          Just t -> productionReleaseOpsWithLatch (rtMetrics rt) latch t
          Nothing ->
            pure
              ReleaseOps
                { roGetReleaseByTag = \_ _ _ -> pure (Left "GitHub token required"),
                  roDownloadAsset = \_ _ -> pure (Left "GitHub token required"),
                  roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "GitHub token required"))
                }
    let run = timedRunner (rtMetrics rt) productionCommandRunner
        gpgOps =
          productionGpgAgentOps
            (rtMetrics rt)
            (pauseActivePanel pcfg)
            (resumeActivePanel pcfg)
    ensureCfg <- liftIO (productionEnsureConfig rt cfg run overlayPath tree)
    heldRoot <- liftIO defaultHeldRoot
    overlayAbs <- liftIO (makeAbsolute overlayPath)
    shutdown <- liftIO newShutdown
    -- A second stop press skips removing update's smoke containers and its
    -- tree snapshot; the next run's sweep removes them.
    self <- liftIO currentOwner
    senv <- liftIO (skippableTeardown rt shutdown <$> mkSmokeEnv rt cfg run overlayAbs tree ebuilds priority (Just latch) token False)
    uname <- liftIO hostMachineArch
    let hostArch = maybe "" raKeywords (lookupRecipeArch uname)
    spineResult <-
      liftIO $
        withRunToolsSession rt run ensureCfg tree (Just distDir) priority $ \tools ->
          bracket
            (newGpgHandle gpgOps)
            (withShutdownStep shutdown "stopping session agents" . teardownGpgHandle)
            ( \gpg -> do
                let unlockEnvelope =
                      case githubToken cfg of
                        Nothing ->
                          pure $
                            Left
                              "GitHub token required for assets publish (set github-token in config or GITHUB_TOKEN/GH_TOKEN)"
                        Just envelope -> do
                          r <- decryptConfigEnvelope secretPrompt decryptCache envelope
                          for_ r (mAddSecret (rtMetrics rt))
                          pure r
                    deps =
                      UpdateSpineDeps
                        { usdJobs = rtJobs rt,
                          usdNetJobs = rtNetJobs rt,
                          usdMakeJobs = rtMakeJobs rt,
                          usdXzThreads = rtXzThreads rt,
                          usdPriority = priority,
                          usdRunId = rtRunId rt,
                          usdProgress = pcfg,
                          usdFetcher = fetch,
                          usdFetchCargoLock = fetchCommittedCargoLock latch (httpLbsEither cargoLockManager) token,
                          usdHasRepoFile = fetchHasRepoFile latch (httpLbsEither cargoLockManager) token,
                          usdDepsPlanOps = depsOps,
                          usdReleaseOps = dummyReleaseOps,
                          usdDiskProbe = productionDiskSpaceProbe,
                          usdGitOps = productionGitOps (rtMetrics rt) gpg,
                          usdCheckCache = cache,
                          usdAssetsOwner = "0x6d6e647a",
                          usdAssetsRepo = "mndz-overlay-assets",
                          usdGitHubToken = token,
                          usdUnlockConfigToken = unlockEnvelope,
                          usdMkReleaseOps = productionReleaseOpsWithLatch (rtMetrics rt) latch,
                          usdGitOriginUrl = gitRemoteOriginUrl run,
                          usdGitPushUrl = gitRemotePushUrl run,
                          usdCommandRunner = run,
                          usdAssetsPathCfg = assetsPath cfg,
                          usdDistDir = distDir,
                          usdOverlayRoot = overlayAbs,
                          usdSshOps = productionSshAgentOps (rtMetrics rt),
                          usdSshIdentity = sshIdentity cfg,
                          usdEbuildRunner = productionEbuildRunner tools distDir,
                          usdEgencacheRunner = productionEgencacheRunner tools,
                          usdPreflightTools = preflightUpdateTools,
                          usdEnsureNodeGypBootstrap = \report lock -> ensureNodeGypBootstrap lock ensureCfg {ecProgress = report},
                          usdEnsureImage = \report lock -> ensureMaterializeImage lock ensureCfg {ecProgress = report},
                          usdPruneMaterialize =
                            prunePreviousMaterializeImage ensureCfg,
                          usdSweepMaterialize =
                            sweepStaleContainers run self
                              >>= reportSweep (rtMetrics rt) (usingLoggerT (rtLogger rt) . logWarning),
                          usdMaterializeDockerRunner =
                            Just run,
                          usdGitHubLatch = latch,
                          usdGitOperationsHealth = productionGitOperationsHealth (rtMetrics rt),
                          usdUpstreamSync = checkUpstreamSync run (productionGitOperationsHealth (rtMetrics rt)),
                          usdResolveOverlay = resolveOverlayTarget run,
                          usdOverlaySync = checkOverlaySync run (productionGitOperationsHealth (rtMetrics rt)),
                          usdPushOverlay = pushOverlayCommit run,
                          usdVerifyAsset = \prefix root key pv names -> do
                            mgr <- newMetricsManager (rtMetrics rt)
                            verifyUnitAssets
                              (verifyPublishedAsset (httpLbsEither mgr))
                              prefix
                              root
                              key
                              pv
                              names,
                          usdWithGate = productionGateSession shutdown rt senv run overlayAbs tree hostArch noCompileCache,
                          usdGatePrereqs = do
                            pre <- smokePreflight findExecutable run overlayAbs
                            prefixArch <- prefixArchFor (gentooTreePath tree) uname
                            pure (gatePrerequisites uname definitionErrors pre prefixArch),
                          usdHeldRoot = heldRoot,
                          -- Holds run git in its own process group: a second
                          -- Ctrl-C at the terminal must not interrupt a hold.
                          usdGitRunner = timedRunner (rtMetrics rt) groupedCommandRunner,
                          usdPrepareSigning =
                            \runRoot mayAssets overlay mAssets ->
                              prepareSigningSession
                                gpg
                                runRoot
                                ( overlay
                                    : [ assets
                                      | mayAssets,
                                        Just assets <- [mAssets]
                                      ]
                                ),
                          usdReleaseSigning = teardownGpgHandle gpg,
                          usdHangupLog = (</> "hangup.log") <$> rtRunDir rt,
                          usdOnHangup = detachActivePanel pcfg,
                          usdShutdown = shutdown,
                          usdAbandon = mAbandonRunEnd (rtMetrics rt) >> abandonProcess
                        }
                phases deps
            )
    case spineResult of
      Left err -> dieError (T.unpack err)
      Right res -> do
        liftIO $ do
          let counts = outcomeCounts (usrOutcomes res)
              m = rtMetrics rt
          setCount m "packages.selected" (length selected)
          setCount m "packages.applied" (ocApplied counts)
          setCount m "packages.skipped" (ocSkipped counts)
          setCount m "packages.failed" (ocFailed counts)
        mapM_ logWarning (usrWarnings res)
        mapM_ logInfo (usrCacheSummary res)
        case usrOutcomes res of
          [ApplyHardFail (PackageKey "") msg _ _] ->
            dieError (T.unpack msg)
          outcomes -> do
            mapM_ emitOutcome outcomes
            for_ (failureReason outcomes) failRun

-- | Default-tag ensure configuration for this run.
productionEnsureConfig :: Runtime c -> OverlayConfig -> CommandRunner -> FilePath -> GentooTree -> IO EnsureConfig
productionEnsureConfig rt cfg run overlayPath tree = do
  mgr <- newMetricsManager (rtMetrics rt)
  sidecarDir <- defaultMaterializeSidecarDir
  uname <- hostMachineArch
  mOvr <- lookupEnv materializeImageEnvVar
  prev <- newMVar Nothing
  buildLock <- newMVar ()
  pure
    EnsureConfig
      { ecRun = run,
        ecProbe = productionDiskSpaceProbe,
        ecOverlayRoot = overlayPath,
        ecSidecarDir = sidecarDir,
        ecNow = productionEnsureNow,
        ecUname = uname,
        ecOverrideTag = case mOvr of
          Just s | not (null s) -> Just s
          _ -> Nothing,
        ecPrevImageId = prev,
        ecGentooTree = gentooTreePath tree,
        ecGentooCommit = gentooTreeCommit tree,
        ecStage3Digest = stage3DigestWith (httpLbsEither mgr),
        ecBaseCheckInterval = materializeBaseCheckInterval cfg,
        ecWarn = usingLoggerT (rtLogger rt) . logWarning,
        ecBuildLock = buildLock,
        ecProgress = Nothing
      }

-- | The run's Portage tools container (created on first @ebuild@ /
-- @egencache@, removed when the continuation returns).
withRunToolsSession ::
  CountedRuntime ->
  CommandRunner ->
  EnsureConfig ->
  GentooTree ->
  Maybe FilePath ->
  EffectivePriority ->
  (ToolsSession -> IO a) ->
  IO a
withRunToolsSession rt run ensureCfg tree mDist priority k = do
  let workers = case optCommand (rtOptions rt) of
        Just Cmd.Update {} -> rtMakeJobs rt
        Just Cmd.Rebuild {} -> rtMakeJobs rt
        _ -> rtJobs rt
  cfg <- resolveToolsContainerCfg workers (rtRunId rt) (gentooTreePath tree) (ecOverlayRoot ensureCfg) mDist priority
  baseLock <- newTreeLock
  withToolsSession run cfg (ensureToolsImage baseLock ensureCfg) k

-- | Resolve the managed Gentoo tree once per run, before any tree read.
-- Syncs when due or when the command forces it ('commandTreeSync'); holds
-- the tree shared until exit.
resolveTreeOrDie ::
  (WithLog env Message m, MonadIO m) =>
  Runtime c ->
  OverlayConfig ->
  m GentooTree
resolveTreeOrDie rt cfg = do
  refresh <- case rtTreeSync rt of
    Just r -> pure r
    Nothing -> dieError "internal error: this command does not use the Gentoo tree"
  enterPhase rt "tree"
  let say f = usingLoggerT (rtLogger rt) . f
  env <-
    liftIO $
      productionTreeEnv
        (rtMetrics rt)
        (gentooTreeMaxAge cfg)
        refresh
        (say logInfo)
        (say logWarning)
  result <- liftIO (resolveGentooTree env)
  either (dieError . T.unpack) pure result

-- | Spine-tool preflight step (git/gpg/docker only).
runSpineToolSteps :: ProgressConfig -> AssetsPreflight -> IO (Either T.Text ())
runSpineToolSteps pcfg ap =
  withStepProgress pcfg 1 $ \step ->
    runProgressStep step "Checking required tools" (preflightUpdateTools ap)

emitOutcome :: (WithLog env Message m, MonadIO m) => ApplyOutcome -> m ()
emitOutcome = \case
  ApplySuccess key lines_ _paths -> do
    liftIO $
      mapM_ (T.putStrLn . formatSuccessLine key) lines_
    mapM_
      ( \sl ->
          forM_ (slAssetsReused sl) $ \release ->
            logInfo $
              packageKeyText key
                <> ": reused release assets for "
                <> prettyVersion (slTo sl)
                <> " (tag/asset "
                <> release
                <> "); verify complete"
      )
      lines_
  ApplySoftSkip key reason ->
    logWarning $ packageKeyText key <> ": " <> reason
  ApplyHardFail key msg halfApplied assetsPublished -> do
    logError
      ( if T.null (packageKeyText key)
          then msg
          else packageKeyText key <> ": " <> msg
      )
    when halfApplied $
      logWarning $
        packageKeyText key
          <> ": package directory may be left dirty or half-applied; fix or restore before retrying; \
             \if ebuild and md5-cache disagree, run gencache or gencache --force for this package"
    when assetsPublished $
      logWarning $
        packageKeyText key
          <> ": assets release may already be published but the overlay update did not complete"

-- | @smoke@: spine, preflight, selection, tree, plan, then 'runSmoke'.
runSmokeCommand ::
  (WithLog env Message m, MonadIO m) =>
  BaseRuntime ->
  [String] ->
  [String] ->
  -- | @--no-compile-cache@
  Bool ->
  -- | @--reset-compile-cache@
  Bool ->
  -- | @--type@
  [SmokeType] ->
  -- | @--reset-prefix-image@
  Bool ->
  m ()
runSmokeCommand rt0 pkgArgs excludeArgs noCompileCache resetCompileCache types resetPrefixImage = do
  enterPhase rt0 "config"
  (rt, cfg, overlayPath', ebuilds, priority) <- loadValidatedEbuildsFull rt0
  let m = rtMetrics rt
      run = timedRunner m productionCommandRunner
  overlay <- liftIO (makeAbsolute overlayPath')
  enterPhase rt "preflight"
  preflight <- liftIO (smokePreflight findExecutable run overlay)
  either (dieError . T.unpack) pure preflight
  enterPhase rt "select"
  keys <- resolveCommandSelection (groupNewest ebuilds) (map T.pack pkgArgs) (map T.pack excludeArgs)
  case definitionErrors of
    [] -> pure ()
    errs -> dieError . T.unpack $ "invalid smoke definitions: " <> T.intercalate "; " errs
  case missingDefinitions lookupSmokeDef keys of
    [] -> pure ()
    missing ->
      dieError . T.unpack $
        "no smoke definition for: "
          <> T.intercalate ", " (map packageKeyText missing)
          <> " (exclude them with --exclude to test the rest)"
  dirty <- liftIO (uncommittedPackages run overlay keys)
  tree <- resolveTreeOrDie rt cfg
  enterPhase rt "plan"
  uname <- liftIO hostMachineArch
  arch <- case lookupRecipeArch uname of
    Just a -> pure (raKeywords a)
    Nothing -> dieError ("no official gentoo/stage3 OpenRC flavor for host architecture " <> uname)
  inputs <- fmap concat . forM keys $ \key -> do
    let pkgEbuilds = [e | e <- ebuilds, mkPackageKey (ebuildCategory e) (ebuildPackage e) == key]
    texts <- liftIO (withNewTreeLock (\inTree -> traverse (readEbuildEither inTree . ebuildPath) pkgEbuilds))
    case (sequence texts, smokeTechnique key) of
      (Left err, _) -> dieError ("could not read the ebuilds of " <> T.unpack (packageKeyText key) <> ": " <> T.unpack err)
      (_, Nothing) -> dieError ("no update policy for " <> T.unpack (packageKeyText key))
      (Right bodies, Just technique) ->
        pure [PackageInput {piKey = key, piTechnique = technique, piEbuilds = zip pkgEbuilds bodies}]
  let runtimes = nubOrd [r | i <- inputs, Just r <- [laneRuntimeFor (piTechnique i)]]
  eCeilings <- liftIO (loadHostCeilings arch (gentooTreePath tree) overlay runtimes)
  ceilings <- either (dieError . T.unpack) pure eCeilings
  let items = planSmokeRuns arch ceilings inputs
  when (Prefix `elem` types) $ do
    supported <- liftIO (prefixArchFor (gentooTreePath tree) uname)
    either (dieError . T.unpack) (const (pure ())) supported
  liftIO (setCount m "packages.selected" (length keys))
  enterPhase rt "smoke"
  senv <- liftIO (mkSmokeEnv rt cfg run overlay tree ebuilds priority Nothing Nothing resetPrefixImage)
  let prepareCfg =
        smokePrepareCfg
          senv
          types
          (nubOrd [packageKeyText (srKey r) | PlannedRun r <- items])
          (if resetCompileCache then map packageKeyText keys else [])
          (not noCompileCache)
      ops = smokeOpsFor rt senv prepareCfg (pure False) (releaseGentooTree tree) (WorktreeMount overlay)
      logsDir = seLogsDir senv
      defFor key = case lookupSmokeDef key of
        Just d -> d
        Nothing -> error "selected key without a definition"
  result <-
    liftIO $
      withSmokeProgress (rtProgress rt) (length (expandTypes types items)) emitSmokeLine $ \mh emit ->
        runSmoke
          m
          (rtJobs rt)
          types
          ops {soEmit = emit}
          SmokeProgress
            { smokeStarted = \key -> mhStart mh key >> mhStatus mh key "starting",
              smokeStage = mhStatus mh,
              smokeFinished = \key -> \case
                Passed -> mhSuccess mh key
                Skipped reason -> mhSkip mh key reason
                Failed _ reason _ -> mhFail mh key reason
            }
          defFor
          logsDir
          items
  case result of
    Left err -> dieError (T.unpack err)
    Right summary -> do
      liftIO $ do
        setCount m "runs.passed" (ssPassed summary)
        setCount m "runs.failed" (length (ssFailed summary))
        setCount m "runs.skipped" (ssSkipped summary)
      liftIO (reportSmokeSummary ops summary logsDir dirty)
      for_ (smokeFailureReason summary) failRun

-- | Command-scoped smoke settings shared by @smoke@ and @update@'s gate.
data SmokeEnv = SmokeEnv
  { seContainer :: SmokeContainerCfg,
    seImage :: SmokeImageConfig,
    sePrefixImage :: PrefixImageConfig,
    seSnapshot :: SnapshotCfg,
    seLogsDir :: FilePath,
    seCacheDir :: FilePath,
    seHelper :: HelperCfg,
    seMaxCacheSize :: CacheMaxSize,
    seCacheState :: CacheState
  }

-- | Container and snapshot removal that @update@'s second stop press skips.
skippableTeardown :: CountedRuntime -> Shutdown -> SmokeEnv -> SmokeEnv
skippableTeardown rt sd senv =
  senv
    { seContainer = (seContainer senv) {sccTeardown = teardown},
      seSnapshot = (seSnapshot senv) {scTeardown = teardown}
    }
  where
    teardown = updateTeardown sd (usingLoggerT (rtLogger rt) . logWarning)

-- | @latch@ and @token@ are the command's GitHub latch and token (@update@);
-- @smoke@ passes neither, so its stale-pin check is unauthenticated.
mkSmokeEnv ::
  CountedRuntime ->
  OverlayConfig ->
  CommandRunner ->
  FilePath ->
  GentooTree ->
  [Ebuild] ->
  EffectivePriority ->
  Maybe GitHubLatch ->
  Maybe T.Text ->
  -- | @--reset-prefix-image@
  Bool ->
  IO SmokeEnv
mkSmokeEnv rt cfg run overlay tree ebuilds priority mLatch token resetPrefix = do
  let m = rtMetrics rt
  cacheDir <- defaultSmokeCacheDir
  let logsRoot = smokeLogsRoot cacheDir
  pruneRunLogs logsRoot
  mgr <- newMetricsManager m
  uid <- getRealUserID
  self <- currentOwner
  uname <- hostMachineArch
  cacheState <- newCacheStateWithWarning (usingLoggerT (rtLogger rt) . logWarning)
  latch <- maybe newGitHubLatch pure mLatch
  let say f = usingLoggerT (rtLogger rt) . f
      teardown = plainTeardown {warnTeardown = say logWarning}
  pure
    SmokeEnv
      { seContainer =
          SmokeContainerCfg
            { sccRunId = rtRunId rt,
              sccOwner = self,
              sccImage = smokeImageTag,
              sccSnapshot = snapshotTag (rtRunId rt),
              sccOverlay = WorktreeMount overlay,
              sccTimeDir = if mEnabled m then mTimeDir m else Nothing,
              sccOperatorUid = fromIntegral uid,
              sccJobs = rtMakeJobs rt,
              sccOverlayNames = nubOrd [ebuildCategory e <> "/" <> ebuildPackage e | e <- ebuilds],
              sccCache = CacheOff,
              sccPriority = priority,
              sccType = Native,
              sccPrefixToolchain = "",
              sccTeardown = teardown
            },
        seImage =
          SmokeImageConfig
            { sicRun = run,
              sicProbe = productionDiskSpaceProbe,
              sicCacheDir = cacheDir,
              sicUname = uname,
              sicGentooTree = gentooTreePath tree,
              sicGentooCommit = gentooTreeCommit tree,
              sicOverlay = overlay,
              sicNow = getCurrentTime,
              sicStage3Digest = stage3DigestWith (httpLbsEither mgr),
              sicBaseCheckInterval = materializeBaseCheckInterval cfg,
              sicRefreshInterval = smokeImageRefreshInterval cfg,
              sicWarn = say logWarning
            },
        sePrefixImage =
          PrefixImageConfig
            { picRun = run,
              picRunId = rtRunId rt,
              picOwner = self,
              picProbe = productionDiskSpaceProbe,
              picCacheDir = cacheDir,
              picUname = uname,
              picGentooTree = gentooTreePath tree,
              picGentooCommit = gentooTreeCommit tree,
              picOverlay = overlay,
              picOwnerUid = checkUidFor (fromIntegral uid),
              picNow = getCurrentTime,
              picRefreshInterval = smokeImageRefreshInterval cfg,
              picPinCheckInterval = materializeBaseCheckInterval cfg,
              picUpstreamHead = githubUpstreamBootstrapHead latch (httpLbsEither mgr) token,
              picReset = resetPrefix,
              picWarn = say logWarning,
              picProgress = say logInfo . ("prefix image: " <>)
            },
        seSnapshot =
          SnapshotCfg
            { scRunId = rtRunId rt,
              scOwner = self,
              scImage = smokeImageTag,
              scTree = gentooTreePath tree,
              scTeardown = teardown
            },
        seLogsDir = logsRoot </> dockerSafe (rtRunId rt),
        seCacheDir = cacheDir,
        seHelper = HelperCfg {hcImage = smokeImageTag, hcPrefixUid = checkUidFor (fromIntegral uid), hcRunId = rtRunId rt, hcOwner = self},
        seMaxCacheSize = smokeCompileCacheMaxSize cfg,
        seCacheState = cacheState
      }

-- | Compile cache preparation for these selected packages and smoke types.
-- The helper runs in the native smoke image, or the prefix image when the
-- command runs no native type.
smokePrepareCfg :: SmokeEnv -> [SmokeType] -> [T.Text] -> [T.Text] -> Bool -> PrepareCfg
smokePrepareCfg senv types selected reset enabled =
  PrepareCfg
    { pcRun = sicRun (seImage senv),
      pcTypes = types,
      pcHelper = (seHelper senv) {hcImage = if Native `elem` types then smokeImageTag else prefixImageTag},
      pcLockPath = compileCacheLockPath (seCacheDir senv),
      pcNow = floor <$> getPOSIXTime,
      pcMaxSize = seMaxCacheSize senv,
      pcInventory = sccOverlayNames (seContainer senv),
      pcSelected = selected,
      pcReset = reset,
      pcEnabled = enabled
    }

-- | Session and run effects of a smoke command or gate. @progress@ gets a
-- run's atom and stage.
smokeOpsFor ::
  CountedRuntime ->
  SmokeEnv ->
  PrepareCfg ->
  IO Bool ->
  IO () ->
  OverlayMount ->
  SmokeOps
smokeOpsFor rt senv prepareCfg stopped releaseTree mount =
  SmokeOps
    { soSweepContainers = sweepStaleContainers run self >>= reportSweep m (say logWarning),
      soSweepSnapshots = sweepStaleSnapshots run self >>= reportSweep m (say logWarning),
      soEnsureImage = \case
        Native -> withSpan m "smoke.image" [] (void <$> ensureSmokeImage (seImage senv))
        Prefix -> withSpan m "smoke.prefix-image" [] (void <$> ensurePrefixImage (sePrefixImage senv)),
      soWithSnapshot = \setup -> withSpan m "smoke.snapshot" [] . withSnapshot setup run (seSnapshot senv) . const,
      soReleaseTree = releaseTree,
      soProbe = \case
        Native -> withSpan m "smoke.probe" [] (runSandboxProbe run (seContainer senv))
        Prefix -> withSpan m "smoke.prefix-probe" [] (runSandboxProbe run ((seContainer senv) {sccType = Prefix, sccImage = prefixImageTag})),
      soPrepareCache = \setup -> withSpan m "smoke.compile-cache" [] $ do
        prepared <- prepareCompileCache setup (say logWarning) prepareCfg
        mapM_ (say logWarning) (prWarnings prepared)
        for_ (prPlan prepared) $ \plan -> do
          for_ (removalSummary plan) (say logWarning)
          rememberCleanup (seCacheState senv) plan
          recordCleanup m plan
        pure (prUse prepared),
      soFinishCache = finishCache m (seCacheState senv) (seCacheDir senv) (pcNow prepareCfg) stopped (say logWarning),
      soRun = smokeRunIn rt senv mount . const,
      soEmit = emitSmokeLine,
      soLogFailure = say logError,
      soLogWarning = say logWarning,
      soLogInfo = say logInfo
    }
  where
    m = rtMetrics rt
    run = sicRun (seImage senv)
    self = sccOwner (seContainer senv)
    say f = usingLoggerT (rtLogger rt) . f

emitSmokeLine :: T.Text -> IO ()
emitSmokeLine line = T.putStrLn line >> hFlush stdout

-- | One run of one smoke type in a fresh container with @mount@ as its
-- overlay.
smokeRunIn ::
  CountedRuntime ->
  SmokeEnv ->
  OverlayMount ->
  (T.Text -> T.Text -> IO ()) ->
  CacheUse ->
  SmokeType ->
  SmokeRun ->
  SmokeDef ->
  FilePath ->
  IO RunOutcome
smokeRunIn rt senv mount progress cache ty smokeRun def dir =
  withSpanResult m "smoke.run" ["atom" .= runAtom smokeRun, "type" .= smokeTypeLabel ty] runOutcomeSpan $ do
    toolchain <- case ty of
      Native -> pure (Right "")
      Prefix -> readPrefixToolchain (seCacheDir senv)
    let runCfg =
          (seContainer senv)
            { sccCache = cache,
              sccOverlay = mount,
              sccType = ty,
              sccImage = case ty of
                Native -> smokeImageTag
                Prefix -> prefixImageTag,
              sccPrefixToolchain = fromRight "" toolchain
            }
    r <- case toolchain of
      Left err -> pure (Left err)
      Right _ ->
        withPackageCache (usingLoggerT (rtLogger rt) . logInfo) (seCacheDir senv) cache (srKey smokeRun) $
          withSmokeContainer m productionCgroupRoots run runCfg smokeRun $ \session ->
            performRun session runCfg (seCacheState senv) (srKey smokeRun) def smokeRun dir (progress (runAtom smokeRun))
    case r of
      Right res -> do
        for_ (roCache res) (recordCacheReport m (runAtom smokeRun))
        pure res
      Left err -> runNotStarted dir err
  where
    m = rtMetrics rt
    run = sicRun (seImage senv)

-- | The smoke gate of an @update@ run: the session opens concurrently with
-- the first units; each unit is run against its overlay snapshot.
productionGateSession ::
  Shutdown ->
  CountedRuntime ->
  SmokeEnv ->
  CommandRunner ->
  FilePath ->
  GentooTree ->
  T.Text ->
  -- | @--no-compile-cache@
  Bool ->
  SmokeSetup ->
  [PackageKey] ->
  (GateHandle -> IO (Maybe T.Text) -> IO a) ->
  IO a
productionGateSession shutdown rt senv run overlay tree arch noCompileCache setup keys k = do
  gateRoot <- rrPath <$> openRunRootWith (rtRunId rt <> "-gate")
  let workDir = gateRoot </> "gate"
  let prepareCfg = smokePrepareCfg senv allSmokeTypes (map packageKeyText keys) [] (not noCompileCache)
      ops = smokeOpsFor rt senv prepareCfg ((> 0) <$> pressCount shutdown) (pure ()) (WorktreeMount overlay)
      unitCfg =
        UnitGateCfg
          { ugRunner = run,
            ugOverlay = overlay,
            ugWorkDir = workDir,
            ugArch = arch,
            ugCeilings = loadHostCeilings arch (gentooTreePath tree),
            ugTechnique = fmap policyTechnique . lookupPolicy,
            ugDefinition = lookupSmokeDef,
            ugLogsDir = seLogsDir senv,
            ugMetrics = rtMetrics rt,
            ugRun = smokeRunIn rt senv
          }
  withGateSession
    GateSessionCfg
      { gscSmokeOps = ops,
        gscRunUnit = runUnitGate unitCfg ops,
        gscObservable = unitObservable unitCfg,
        gscDependencies = \req -> case grIdentity req of
          GatePrune -> candidateDependencies unitCfg req
          GatePV pv -> case md5CacheEntryPath overlay (grKey req) pv of
            Nothing -> pure (Right [])
            Just path -> do
              body <- try @IOException (TIO.readFile path)
              pure (Right (either (const []) md5CacheDependencies body)),
        gscAroundWait = gateWaitSpan (rtMetrics rt) (rtJobs rt)
      }
    setup
    keys
    k
    `finally` try @IOException (removeDirectoryRecursive gateRoot)

-- | Clean the manager private distfiles cache (never system Portage DISTDIR).
runGitHubToken :: (WithLog env Message m, MonadIO m) => BaseRuntime -> Bool -> m ()
runGitHubToken rt force = do
  let override = optConfig (rtOptions rt)
  result <- liftIO (loadConfigAllowPlaintextToken override)
  cfg <- case result of
    Left err -> dieError (configErrorMessage err)
    Right c -> pure c
  _ <- applyPriorityOrDie rt cfg
  configPath <- liftIO (maybe defaultConfigPath pure override)
  let pcfg = rtProgress rt
  ops <-
    liftIO $
      productionGitHubTokenOps
        (pauseActivePanel pcfg)
        (resumeActivePanel pcfg)
  written <- liftIO (runGitHubTokenCommand ops configPath cfg force)
  case written of
    Left err -> dieError (T.unpack err)
    Right writtenPath ->
      logInfo ("wrote encrypted github-token to " <> T.pack writtenPath)

runGitHubHealth ::
  (WithLog env Message m, MonadIO m) =>
  Metrics ->
  GitHubLatch ->
  Maybe T.Text ->
  m ()
runGitHubHealth metrics latch token = do
  http <- liftIO (productionGitHubHealthHttp metrics)
  outcome <-
    liftIO $
      runGitHubHealthPreflight
        latch
        http
        token
        GitHubHealthScope
          { ghsCheckApiRequests = True,
            ghsCheckGitOperations = False
          }
  case interpretHealthOutcome outcome of
    Left err -> dieError (T.unpack err)
    Right warns -> mapM_ logWarning warns

productionGitOperationsHealth :: Metrics -> IO (Either T.Text ())
productionGitOperationsHealth metrics = do
  http <- productionGitHubHealthHttp metrics
  outcome <- runGitOperationsHealth http
  pure $ case interpretHealthOutcome outcome of
    Left err -> Left err
    Right _ -> Right ()

runEclean :: (WithLog env Message m, MonadIO m) => BaseRuntime -> m ()
runEclean rt = do
  enterPhase rt "config"
  cfg <- loadConfigOrDie (optConfig (rtOptions rt))
  _ <- applyPriorityOrDie rt cfg
  distDir <-
    liftIO $
      resolveDistfilesPath
        (optDistfilesPath (rtOptions rt))
        (distfilesPath cfg)
  enterPhase rt "eclean"
  result <- liftIO (cleanManagerDistfiles (rtMetrics rt) distDir)
  case result of
    Left err -> dieError (T.unpack err)
    Right () ->
      logInfo $ "eclean: cleaned manager distfiles cache at " <> T.pack distDir

runGencache ::
  (WithLog env Message m, MonadIO m) =>
  BaseRuntime ->
  [String] ->
  Bool ->
  [String] ->
  m ()
runGencache rt0 pkgArgs force excludeArgs = do
  enterPhase rt0 "config"
  (rt, cfg, overlayPath, ebuilds, priority) <- loadValidatedEbuildsFull rt0
  enterPhase rt "preflight"
  isGit <- liftIO (isGitWorkTree (timedRunner (rtMetrics rt) productionCommandRunner) overlayPath)
  unless isGit $
    dieError ("overlay path is not a git work tree: " <> overlayPath)
  toolsOk <- liftIO preflightGencache
  case toolsOk of
    Left err -> dieError (T.unpack err)
    Right () -> pure ()
  layoutOk <- liftIO $ checkLayoutCacheFormats overlayPath
  case layoutOk of
    Left err -> dieError (T.unpack err)
    Right () -> pure ()
  let entries = groupNewest ebuilds
      tokens = map T.pack pkgArgs
      excludes = map T.pack excludeArgs
  enterPhase rt "select"
  resolveCommandSelection entries tokens excludes >>= \keys -> do
    tree <- resolveTreeOrDie rt cfg
    enterPhase rt "gencache"
    liftIO (setCount (rtMetrics rt) "packages.selected" (length keys))
    let pcfg = rtProgress rt
        gpgOps =
          productionGpgAgentOps
            (rtMetrics rt)
            (pauseActivePanel pcfg)
            (resumeActivePanel pcfg)
        run = timedRunner (rtMetrics rt) productionCommandRunner
    ensureCfg <- liftIO (productionEnsureConfig rt cfg run overlayPath tree)
    result <-
      liftIO $
        withRunToolsSession rt run ensureCfg tree Nothing priority $ \tools ->
          bracket
            (newGpgHandle gpgOps)
            teardownGpgHandle
            ( \gpg -> do
                mWorkStarted (rtMetrics rt)
                gencachePackages
                  (productionEgencacheRunner tools)
                  (productionGitOps (rtMetrics rt) gpg)
                  overlayPath
                  keys
                  force
                  (Just (rtJobs rt))
                  ( do
                      runRoot <- openRunRootWith (rtRunId rt)
                      prepareSigningSession gpg (rrPath runRoot) [overlayPath]
                  )
            )
    case result of
      Left err -> dieError (T.unpack err)
      Right Nothing ->
        logInfo "gencache: no md5-cache changes; no commit created"
      Right (Just paths) ->
        logInfo $
          "gencache: signed commit of "
            <> T.pack (show (length paths))
            <> " cache path(s)"

formatSuccessLine :: PackageKey -> SuccessLine -> T.Text
formatSuccessLine key sl =
  packageKeyText key
    <> " "
    <> prettyVersion (slFrom sl)
    <> " -> "
    <> prettyVersion (slTo sl)
    <> case slLabel sl of
      Nothing -> ""
      Just lab -> " " <> lab
    <> if isJust (slAssetsReused sl) then " [assets reused]" else ""

loadValidatedEbuilds ::
  (WithLog env Message m, MonadIO m) =>
  BaseRuntime ->
  m [Ebuild]
loadValidatedEbuilds rt = do
  (_, _, _, ebuilds, _) <- loadValidatedEbuildsFull rt
  pure ebuilds

-- | Load the config, apply the run's priority, resolve the counts from the
-- options and config (recording them), then validate the overlay and collect
-- its ebuilds. The returned runtime carries the counts.
loadValidatedEbuildsFull ::
  (WithLog env Message m, MonadIO m) =>
  BaseRuntime ->
  m (CountedRuntime, OverlayConfig, FilePath, [Ebuild], EffectivePriority)
loadValidatedEbuildsFull rt0 = do
  let opts = rtOptions rt0
  cfg <- loadConfigOrDie (optConfig opts)
  priority <- applyPriorityOrDie rt0 cfg
  cpus <- liftIO getNumProcessors
  let counts = resolveCounts cpus (rtCommand rt0) opts (configCounts cfg)
      rt = rt0 {rtCounts = counts}
  liftIO (mEvent (rtMetrics rt) "counts" (countsAttrs (rtCommand rt) counts))
  -- Local name must not shadow the OverlayConfig field accessor `overlayPath`.
  let resolvedOverlay = case optOverlayPath opts of
        Just p -> p
        Nothing -> overlayPath cfg
  liftIO (validateOverlay resolvedOverlay) >>= \case
    Left err -> dieError (overlayErrorMessage err)
    Right () -> pure ()
  liftIO (collectEbuilds resolvedOverlay) >>= \case
    Left err -> dieError (discoveryErrorMessage err)
    Right [] -> dieError ("no ebuilds found in overlay: " <> resolvedOverlay)
    Right ebuilds -> pure (rt, cfg, resolvedOverlay, ebuilds, priority)

emitReport :: (WithLog env Message m, MonadIO m) => UpdateReport -> m ()
emitReport report = do
  case reportStatus report of
    U.Outdated lines_ ->
      liftIO $
        mapM_ (T.putStrLn . formatOutdatedLine (reportKey report)) lines_
    U.Ok _ -> pure ()
    U.Ahead local remote ->
      logWarning $
        packageKeyText (reportKey report)
          <> " is ahead of upstream ("
          <> prettyVersion local
          <> " > "
          <> prettyVersion remote
          <> ")"
    U.SkippedUnsupported _ -> pure ()
    U.Unconfigured ->
      logWarning $
        packageKeyText (reportKey report)
          <> ": no update source configured"
    U.FetchError err ->
      logWarning $
        packageKeyText (reportKey report)
          <> ": "
          <> err
  for_ (reportWarnings report) $ \err ->
    logWarning $
      packageKeyText (reportKey report)
        <> ": "
        <> err

loadConfigOrDie :: (WithLog env Message m, MonadIO m) => Maybe FilePath -> m OverlayConfig
loadConfigOrDie override = do
  result <- liftIO (loadConfig override)
  case result of
    Left err -> dieError (configErrorMessage err)
    Right cfg -> pure cfg

-- | Apply the command-line and config priority to every manager thread
-- right after the config load, before any workload process starts.
applyPriorityOrDie :: (WithLog env Message m, MonadIO m) => Runtime c -> OverlayConfig -> m EffectivePriority
applyPriorityOrDie rt cfg = do
  applied <-
    liftIO $
      applyCommandPriority
        productionThreadOps
        (rtMetrics rt)
        (usingLoggerT (rtLogger rt) . logWarning)
        (rtPriority rt)
        (configPriority cfg)
  either (dieError . T.unpack) pure applied

dieError :: (WithLog env Message m, MonadIO m) => String -> m a
dieError msg = do
  logError (T.pack msg)
  failRun (T.pack msg)

-- | End the run with exit status 1. The reason goes to the run's metrics; the
-- operator has already seen it.
failRun :: (MonadIO m) => Text -> m a
failRun = liftIO . throwIO . RunFailure

overlayErrorMessage :: OverlayError -> String
overlayErrorMessage = \case
  NotADirectory path ->
    "overlay path is not a directory: " <> path
  MissingDirectory path ->
    "missing required overlay directory: " <> path
  MissingFile path ->
    "missing required overlay file: " <> path
  RepoNameMismatch path got ->
    "repo_name mismatch in " <> path <> ": expected mndz, got " <> got
