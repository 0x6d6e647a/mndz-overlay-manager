{-# LANGUAGE OverloadedStrings #-}

-- | Testable @update@ spine: plan → conditional preflight → classify → disk gate → mutate.
module Update.Spine
  ( UpdateSpineDeps (..),
    UpdateSpineResult (..),
    runUpdatePhases,
    runRebuildPhases,
    termAsInterrupt,
    StopHooks (..),
    abandonProcess,
    statusIgnoresHangup,
  )
where

import CLI.Jobs (ImageReporter, ReadyPool, SmokeSetup, StepPriority (..), mapConcurrentlyKind, newPackSlot, newReadyPool, observeImage, packSlotWithMetrics, scheduledSmokeSetup, withReadyStep)
import CLI.Progress
  ( ProgressConfig (..),
    noopMultiHandle,
    runProgressStep,
    withApplyProgress,
    withStepProgress,
    writeStopNotice,
  )
import Colog (logError, logWarning, usingLoggerT)
import Control.Concurrent (myThreadId, throwTo)
import Control.Concurrent.MVar (newMVar)
import Control.Exception (AsyncException (..), IOException, SomeException, bracket, finally, try)
import Control.Monad (unless, void, when)
import Data.Aeson (Value (..))
import Data.Containers.ListUtils (nubOrd)
import Data.Foldable (for_, traverse_)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Clock (getMonotonicTimeNSec)
import Metrics.Core (Metrics (..), setCount)
import Overlay.Discovery (UnreadablePackage (..), unreadableName)
import Overlay.Types (Ebuild)
import Overlay.Version (renderPVNoRev)
import Process.Hangup (redirectAfterHangup, sighupIgnored, statusIgnoresHangup)
import Process.Priority (EffectivePriority)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.Posix.Process (exitImmediately)
import System.Posix.Signals (Handler (..), installHandler, sigHUP, sigINT, sigTERM)
import Update.Apply
  ( ApplyEnv (..),
    EbuildRunner,
    MutateEnsure (..),
    applyOverlayFromPlan,
  )
import Update.Apply.Env (PublishControl (..), newPublishControl)
import Update.Apply.Plan
  ( ClassifyPackageResult (..),
    DepsWork (..),
    PackagePlanResult (..),
    PlannedWork (..),
    classifyNeedsWorkPackages,
    needsWorkDepsAssets,
    planLeftovers,
    planPackages,
    planResultKey,
    unitPlansFromClassifyResults,
  )
import Update.Apply.Publish (mkHold)
import Update.Apply.Rebuild (RebuildSelection, planRebuild, rebuildFindingMessage)
import Update.Assets.Release (ReleaseOps (..))
import Update.Bun.Cache (mkBunCacheOps)
import Update.Cargo.Crates (craftI18nPinFile, mkCargoOps)
import Update.Cargo.Lock (gitLockConflict, parseGitCheckouts)
import Update.Check
  ( PackageEntry (..),
    groupByPackage,
  )
import Update.CheckCache
  ( CheckCacheHandle,
    cacheSummaryLine,
    flushCheckCache,
    recordCacheCounters,
  )
import Update.Deps.Plan (DepsPlanOps (..))
import Update.DiskSpace
  ( DiskGateOk (..),
    DiskSpaceProbe (..),
    extendDiskPlans,
    newDiskAdmission,
    resolveTempRoot,
    runDiskSpaceGate,
  )
import Update.Distfiles (seedManagerDistfiles)
import Update.EbuildEdit (isStorytoldCraftApp)
import Update.Gate (GateHandle, passThroughGate)
import Update.Gate.Staging (copyStagingFile)
import Update.Git (GitOps (..), OverlayTarget (..), UpstreamSync, upstreamSyncError)
import Update.GitHub (GitHubLatch, gitHubAbortLog, parseGitHubOrigin, peekGitHubLatch, versionTag)
import Update.Go.Vendor (mkVendorOps)
import Update.Hardcoded (isAccountPackage, lookupPolicy)
import Update.Http (HttpLbs)
import Update.Leftovers (LeftoverPlan, leftoverWork)
import Update.Materialize
  ( EnsureOutcome (..),
    NeededFloors (..),
    emptyFloors,
    floorsIsEmpty,
    fullPathKeysFromClassify,
    imageOverlayTools,
    neededFloorsFromClassified,
    plannedGitMvVersion,
    plannedNewestVersion,
    providerFallbackWarning,
    readOverlayBunFloor,
    readOverlayNodeGypFloor,
    readOverlayQlotFloor,
    unionFloors,
    withoutFailedProviders,
  )
import Update.Md5Cache (EgencacheRunner)
import Update.Npm.Cache (mkNpmCacheOps)
import Update.OverlayTree
  ( InTree,
    TreeLock,
    newTreeLock,
    withNewTreeLock,
    withOverlayTree,
  )
import Update.OverlayWaves
  ( AdmitSets (..),
    OverlayPlanKind (..),
    bunBinPackageKey,
    classifyAdmit,
    dirtyPreflightStepLabel,
    nodeGypPackageKey,
    overlayCeilingProviderForKey,
    overlayDirtyPreflightMessage,
    overlayPackageRelDir,
    qlotPackageKey,
  )
import Update.Pdm.Deps (mkPdmDepsOps)
import Update.PlanReport (newPlanNotes, observePlans, reportPlans)
import Update.Preflight
  ( AssetsPreflight (..),
    assetsPreflightFromPlan,
    buildGitMvUnitPlans,
    validateAssetsPath,
  )
import Update.Process (CommandRunner, ProcessResult (..))
import Update.Process.Docker (MaterializeDockerCfg (..), resolveMaterializeDockerCfg)
import Update.Runtime.Lanes (missingTargets)
import Update.Sbcl.Deps (mkSbclDepsOps)
import Update.Shutdown (Shutdown, StopSignal (..), beginStep, endStep, hungUp, lineReporter, markAbandoned, notifyPress, recordPress, registerPress, setHurry, setWaitReporter, shutdownOutcome, shutdownOutcomeText, startWatchdog, stopNotice, updateTeardown, withShutdownStep)
import Update.SourceArchive (managerSourceArchives)
import Update.SshAgent
  ( SshAgentOps,
    SshSession,
    ensureSshAgent,
    guardSshIdentityOfferedFor,
    prepareSshIdentity,
    teardownSshSession,
  )
import Update.TagGuard (tagFindingMessage)
import Update.TempWorkspace (RunRoot (..), openRunRootWith, runRootPath)
import Update.Types
  ( ApplyOutcome (..),
    CargoSource (..),
    EcosystemSpec (..),
    Fetcher,
    PackageKey (..),
    PackagePolicy (..),
    UpdateSource (..),
    packageKeyText,
    splitPackageKey,
    techniqueNeedsAssets,
  )
import Update.UpstreamTag (TagFinding)
import Update.Uv.Deps (mkUvDepsOps)

-- | Injectable dependencies for the update spine (tests override probes/ops).
data UpdateSpineDeps = UpdateSpineDeps
  { -- | Package execution slots (apply, gate, pack, disk admission, image build).
    usdJobs :: Int,
    -- | Concurrent package planning; independent of 'usdJobs'.
    usdNetJobs :: Int,
    usdMakeJobs :: Int,
    usdXzThreads :: Int,
    -- | The manager's effective priority; materialize workloads follow it.
    usdPriority :: EffectivePriority,
    -- | Invocation run id (temp run root, metrics directory, container labels).
    usdRunId :: String,
    usdProgress :: ProgressConfig,
    usdHttp :: HttpLbs,
    -- | The warnings about failing hosts, given each failed package's message.
    usdHostWarnings :: [(PackageKey, Text)] -> IO [Text],
    usdFetcher :: Fetcher,
    usdFetchCargoLock :: Text -> Text -> Text -> FilePath -> IO (Either Text (Text, Text)),
    -- | Whether a repository has a file at a commit: owner, repo, commit, path.
    usdHasRepoFile :: Text -> Text -> Text -> FilePath -> IO (Either Text Bool),
    usdDepsPlanOps :: DepsPlanOps,
    usdReleaseOps :: ReleaseOps,
    usdDiskProbe :: DiskSpaceProbe,
    usdGitOps :: GitOps,
    usdCheckCache :: CheckCacheHandle,
    usdAssetsOwner :: Text,
    usdAssetsRepo :: Text,
    usdGitHubToken :: Maybe Text,
    -- | Decrypt the config envelope when a token is required and env is empty.
    usdUnlockConfigToken :: IO (Either Text Text),
    -- | Build release ops for a resolved live token.
    usdMkReleaseOps :: Text -> IO ReleaseOps,
    -- | @git remote get-url origin@ in the assets worktree.
    usdGitOriginUrl :: FilePath -> IO (Either Text Text),
    -- | @git remote get-url --push origin@ in the assets worktree.
    usdGitPushUrl :: FilePath -> IO (Either Text Text),
    -- | @ssh -G@ and @git config@ for the offer check.
    usdCommandRunner :: CommandRunner,
    usdAssetsPathCfg :: Maybe FilePath,
    usdDistDir :: FilePath,
    usdOverlayRoot :: FilePath,
    -- | The selected packages whose directory cannot be read.
    usdUnreadable :: [UnreadablePackage],
    usdSshOps :: SshAgentOps,
    -- | Raw @ssh-identity@ from config. Resolved only when this run will push.
    usdSshIdentity :: Maybe FilePath,
    usdEbuildRunner :: EbuildRunner,
    usdEgencacheRunner :: EgencacheRunner,
    usdPreflightTools :: AssetsPreflight -> IO (Either Text ()),
    -- | Ensure the materialize image for these floors (fake in tests).
    usdEnsureNodeGypBootstrap :: Maybe ImageReporter -> TreeLock -> NeededFloors -> IO (Either Text String),
    usdEnsureImage :: Maybe ImageReporter -> TreeLock -> NeededFloors -> IO (Either Text EnsureOutcome),
    -- | Toolchains of the recorded materialize image, which a rebuild installs
    -- again.
    usdRecordedToolchains :: IO NeededFloors,
    -- | Whether 'usdEnsureImage' is expected to build for these floors.
    usdImageWouldBuild :: NeededFloors -> IO Bool,
    -- | Whether the image for the Portage tools container is there.
    usdToolsImageExists :: IO Bool,
    -- | Build the image for the Portage tools container when it is missing.
    usdEnsureToolsImage :: Maybe ImageReporter -> TreeLock -> IO (Either Text ()),
    -- | After mutate: rmi previous default-tag id if unused, then prune -f.
    usdPruneMaterialize :: IO (),
    -- | Best-effort leftover materialize-session sweep (no-op in tests).
    usdSweepMaterialize :: IO (),
    -- | Inner @docker@ CLI for per-unit sessions. @Nothing@ keeps placeholder
    -- ops (tests). Production is the GNU time decorated production runner.
    usdMaterializeDockerRunner :: Maybe CommandRunner,
    usdGitHubLatch :: GitHubLatch,
    -- | Git Operations Statuspage check before assets @git push@ (no-op when unused).
    usdGitOperationsHealth :: IO (Either Text ()),
    -- | Fetch a worktree's upstream (after the Git Operations check) and
    -- compare its current branch with it.
    usdUpstreamSync :: FilePath -> IO (Either Text UpstreamSync),
    usdResolveOverlay :: FilePath -> IO (Either Text OverlayTarget),
    usdOverlaySync :: FilePath -> OverlayTarget -> IO (Either Text UpstreamSync),
    usdPushOverlay :: FilePath -> OverlayTarget -> Text -> IO (Either Text ()),
    -- | Verify a unit's published assets at the URLs its ebuild names.
    usdVerifyAsset :: Text -> FilePath -> PackageKey -> Text -> [Text] -> IO (Either (Text, Text) ()),
    -- | Run mutate with the smoke gate for these packages with work, and a
    -- check that returns why no further unit may start.
    usdWithGate :: forall a. SmokeSetup -> [PackageKey] -> (GateHandle -> IO (Maybe Text) -> IO a) -> IO a,
    -- | Smoke prerequisites (Docker 28, containerd store), checked before
    -- mutation when a unit has work.
    usdGatePrereqs :: IO (Either Text ()),
    -- | Root of held entries.
    usdHeldRoot :: FilePath,
    -- | Runs @git@ for held capture and rollback. In production each child
    -- has its own process group, so a Ctrl-C at the terminal cannot
    -- interrupt a hold.
    usdGitRunner :: CommandRunner,
    -- | Before workers and the image build, when a selected unit may sign.
    -- Arguments: run root, whether this run may publish assets, overlay root,
    -- assets worktree.
    usdPrepareSigning ::
      FilePath ->
      Bool ->
      FilePath ->
      Maybe FilePath ->
      IO (Either Text ()),
    -- | Kill the session agent before a successful run root is removed.
    usdReleaseSigning :: IO (),
    -- | Where output goes after a terminal hangup during mutate:
    -- @hangup.log@ in the metrics run directory, or 'Nothing' to discard it.
    usdHangupLog :: Maybe FilePath,
    -- | Runs first on a terminal hangup, before output is redirected (the
    -- activity panel stops drawing).
    usdOnHangup :: IO (),
    -- | Stopping state of the mutate phase: presses, @hurry@, steps.
    usdShutdown :: Shutdown,
    -- | The third stop press: write the run's footer and quit at once with
    -- status 130 ('abandonProcess' after the footer in production).
    usdAbandon :: IO ()
  }

data UpdateSpineResult = UpdateSpineResult
  { usrOutcomes :: [ApplyOutcome],
    usrWarnings :: [Text],
    usrCacheSummary :: Maybe Text
  }
  deriving (Eq, Show)

-- | Token + origin parse when DepsAndAssets work needs GitHub. Fails before mutate.
resolveAssetsGitHub ::
  UpdateSpineDeps ->
  IO
    ( Either
        Text
        ( Maybe FilePath,
          Text,
          Text,
          Maybe Text,
          ReleaseOps
        )
    )
resolveAssetsGitHub deps = do
  toolsAssets <-
    usdPreflightTools
      deps
      AssetsPreflight
        { apNeedAssets = True,
          apNeedGo = False,
          apNeedNpm = False,
          apNeedBun = False,
          apNeedCargo = False,
          apNeedDocker = False
        }
  case toolsAssets of
    Left err -> pure (Left err)
    Right () -> do
      eTok <-
        case usdGitHubToken deps of
          Just t -> pure (Right t)
          Nothing -> usdUnlockConfigToken deps
      case eTok of
        Left err -> pure (Left err)
        Right token -> do
          eRoot <- validateAssetsPath (usdAssetsPathCfg deps)
          case eRoot of
            Left err -> pure (Left err)
            Right root -> do
              eUrl <- usdGitOriginUrl deps root
              case eUrl of
                Left err -> pure (Left err)
                Right url ->
                  case parseGitHubOrigin url of
                    Left err -> pure (Left err)
                    Right (owner, repo) -> do
                      ops <- usdMkReleaseOps deps token
                      pure (Right (Just root, owner, repo, Just token, ops))

-- | Production spine after spine tools / layout / distfiles already succeeded.
--
-- Order: plan → (token/assets/xz if needs-work DepsAndAssets) → classify →
-- language tools → disk gate → mutate. Always mutates after successful gate.
runUpdatePhases ::
  UpdateSpineDeps ->
  [PackageEntry] ->
  [Ebuild] ->
  [PackageEntry] ->
  IO (Either Text UpdateSpineResult)
runUpdatePhases deps entries allEbuilds selection =
  runPhases deps entries allEbuilds tagFindingMessage $ \depsOps -> do
    results <-
      planPackages
        (usdProgress deps)
        (usdFetcher deps)
        depsOps
        (usdCheckCache deps)
        (usdNetJobs deps)
        withNewTreeLock
        selected
        byPkg
    leftovers <- planLeftovers (pcMetrics (usdProgress deps)) (usdNetJobs deps) (usdOverlayRoot deps) byPkg results
    pure (results, leftovers)
  where
    byPkg = groupByPackage allEbuilds
    -- Account packages leave before planning: a soft skip would log a warning.
    selected = filter (not . isAccountPackage . peKey) selection

-- | The same phases for @rebuild@, which plans differently and removes no
-- version.
runRebuildPhases ::
  UpdateSpineDeps ->
  [PackageEntry] ->
  [Ebuild] ->
  RebuildSelection ->
  IO (Either Text UpdateSpineResult)
runRebuildPhases deps entries allEbuilds selection =
  runPhases deps entries allEbuilds rebuildFindingMessage $ \depsOps ->
    (,Map.empty) <$> planRebuild (usdProgress deps) depsOps (usdNetJobs deps) withNewTreeLock selection

runPhases ::
  UpdateSpineDeps ->
  [PackageEntry] ->
  [Ebuild] ->
  -- | How this command words what it finds about upstream tags.
  (PackageKey -> TagFinding -> Text) ->
  (DepsPlanOps -> IO ([PackagePlanResult], LeftoverPlan)) ->
  IO (Either Text UpdateSpineResult)
runPhases deps entries allEbuilds findingMessage plan = do
  let jobs = usdJobs deps
      pcfg = usdProgress deps
      cache = usdCheckCache deps
      overlayRoot = usdOverlayRoot deps
      distDir = usdDistDir deps
      byPkg = groupByPackage allEbuilds
  -- PLAN
  mEnterPhase (pcMetrics pcfg) "plan"
  planNotes <- newPlanNotes
  (planned, leftovers) <- plan (observePlans planNotes (usdDepsPlanOps deps))
  let planResults = planned <> [PlanHardFail (PackageKey (unreadableName u)) (upReason u) | u <- usdUnreadable deps]
  setCount
    (pcMetrics pcfg)
    "packages.needs_work"
    (Set.size (Set.fromList [k | PlanNeedsWork k _ <- planResults] <> leftoverWork leftovers))
  -- Before any write: the findings compare the ebuilds as they are now.
  reportPlans pcfg findingMessage planNotes byPkg
  mPlanAbort <- peekGitHubLatch (usdGitHubLatch deps)
  result <- case mPlanAbort of
    Just err -> pure (Left (gitHubAbortLog err))
    Nothing -> do
      checked <-
        mapConcurrentlyKind "net" (pcMetrics pcfg) (usdNetJobs deps) (checkCargoPlan deps) planResults
      let (plans, commits) = unzip checked
          pins = concat commits
          gitLocks = Set.fromList [k | (k, pin) <- pins, cpGitLock pin]
          languagePins = Set.fromList [k | (k, pin) <- pins, cpLanguagePin pin]
      runAfterPlan deps entries plans leftovers (Map.fromList [(k, cpCommit pin) | (k, pin) <- pins]) gitLocks languagePins cache overlayRoot distDir jobs pcfg
  case result of
    Left _ -> do
      failing <- usdHostWarnings deps [(key, reason) | PlanHardFail key reason <- planResults]
      usingLoggerT (pcLogger pcfg) $ do
        for_ planResults $ \case
          PlanSoftSkip key reason -> logWarning (packageKeyText key <> ": " <> reason)
          PlanHardFail key reason -> logError (packageKeyText key <> ": " <> reason)
          PlanNeedsWork {} -> pure ()
        mapM_ logWarning failing
    Right _ -> pure ()
  pure result

-- | What the Cargo preflight learned about one PV.
data CargoPin = CargoPin
  { cpCommit :: Text,
    -- | The lock records git packages.
    cpGitLock :: Bool,
    -- | A craft app's tag has a @craft-i18n.rev@.
    cpLanguagePin :: Bool
  }

-- | Validate all PVs that can write an ebuild before wave and asset admission.
checkCargoPlan ::
  UpdateSpineDeps ->
  PackagePlanResult ->
  IO (PackagePlanResult, [((PackageKey, Text), CargoPin)])
checkCargoPlan deps result = case result of
  PlanNeedsWork
    key
    ( PlannedDeps
        DepsWork
          { pdEco = Cargo lockSub _ CargoGitTag,
            pdSource = GitHub owner repo prefix,
            pdPlan = plan,
            pdLocalPVs = localPVs,
            pdContentFix = contentFix
          }
      ) -> do
      let path = maybe "Cargo.lock" (</> "Cargo.lock") lockSub
          pvs = nubOrd (map renderPVNoRev (missingTargets localPVs plan <> contentFix))
      checks <- traverse (check key owner repo prefix path) pvs
      pure $ case sequence checks of
        Left err -> (PlanHardFail key err, [])
        Right commits -> (result, commits)
  _ -> pure (result, [])
  where
    check key@(PackageKey pkg) owner repo prefix path pv = do
      let tag = versionTag prefix pv
          fileError file err =
            pkg
              <> "-"
              <> pv
              <> ": "
              <> owner
              <> "/"
              <> repo
              <> "@"
              <> tag
              <> ":"
              <> T.pack file
              <> ": "
              <> err
          lockError = fileError path
          craftApp = maybe False (isStorytoldCraftApp . snd) (splitPackageKey key)
      fetched <- usdFetchCargoLock deps owner repo tag path
      hasPin <- case fetched of
        Right (commit, _) | craftApp -> usdHasRepoFile deps owner repo commit craftI18nPinFile
        _ -> pure (Right False)
      pure $ do
        (commit, body) <- either (Left . lockError) Right fetched
        rows <- either (Left . lockError) Right (parseGitCheckouts body)
        languagePin <- either (Left . fileError craftI18nPinFile) Right hasPin
        let pinned =
              Right
                ( (key, pv),
                  CargoPin
                    { cpCommit = commit,
                      cpGitLock = not (null rows),
                      cpLanguagePin = languagePin
                    }
                )
        -- Codex target-only entries may be dropped by its literal filter.
        -- Storytold craft apps vendor each git revision separately.
        if pkg == "dev-util/codex" || craftApp
          then pinned
          else maybe pinned Left (gitLockConflict key pv rows)

runAfterPlan ::
  UpdateSpineDeps ->
  [PackageEntry] ->
  [PackagePlanResult] ->
  LeftoverPlan ->
  Map.Map (PackageKey, Text) Text ->
  Set.Set (PackageKey, Text) ->
  Set.Set (PackageKey, Text) ->
  CheckCacheHandle ->
  FilePath ->
  FilePath ->
  Int ->
  ProgressConfig ->
  IO (Either Text UpdateSpineResult)
runAfterPlan deps entries planResults leftovers cargoCommits cargoGitLocks craftLanguagePins cache overlayRoot distDir jobs pcfg = do
  let kinds = [(planResultKey r, planKind r) | r <- planResults]
      admit = classifyAdmit overlayCeilingProviderForKey kinds
      admittedKeys = asReady admit
      withheldKeys = map fst (asWithheld admit)
      admittedPlans =
        [r | r <- planResults, planResultKey r `elem` admittedKeys]
      needDepsAdmitted = any needsWorkDepsAssets admittedPlans
      withheldNeedsAssets =
        any
          ( \k ->
              case lookupPolicy k of
                Just pol -> techniqueNeedsAssets (policyTechnique pol)
                Nothing -> False
          )
          withheldKeys
      needDeps = needDepsAdmitted || withheldNeedsAssets
      enterPhase = mEnterPhase (pcMetrics pcfg)
      recordImageCounter = \case
        EnsureBuilt -> mSetCounter (pcMetrics pcfg) "image" (String "built")
        EnsureSkipped -> mSetCounter (pcMetrics pcfg) "image" (String "reused")
      dirtyPreflight = runDirtyPreflight pcfg (usdGitOps deps) overlayRoot
      -- A package whose plan failed is not touched, so its changes cannot end
      -- up in a commit.
      plannedKeys = [planResultKey r | r <- planResults, planKind r /= OverlayPlanFail]
      -- The plans of Bun packages come from the bun-bin ebuilds on disk.
      planProviders = [p | PlanNeedsWork k _ <- planResults, Just p <- [overlayCeilingProviderForKey k]]
  enterPhase "preflight"
  eDirty <- dirtyPreflight (nubOrd (plannedKeys <> planProviders))
  case eDirty of
    Left err -> pure (Left err)
    Right () -> do
      -- Conditional assets/token before classify (token needed for probe)
      eTokenAssets <-
        if needDeps
          then resolveAssetsGitHub deps
          else
            pure $
              Right
                ( Nothing,
                  usdAssetsOwner deps,
                  usdAssetsRepo deps,
                  usdGitHubToken deps,
                  usdReleaseOps deps
                )
      case eTokenAssets of
        Left err -> pure (Left err)
        Right (mAssetsRoot, assetsOwner, assetsRepo, resolvedToken, releaseOps) -> do
          let withheldNeedsWork =
                [ r
                | r@PlanNeedsWork {} <- planResults,
                  planResultKey r `elem` withheldKeys
                ]
          -- CLASSIFY admitted and withheld hypo-planned consumers (t0 floors)
          enterPhase "classify"
          classifyResults <-
            classifyNeedsWorkPackages
              releaseOps
              assetsOwner
              assetsRepo
              overlayRoot
              distDir
              (admittedPlans ++ withheldNeedsWork)
          let planResults' = mergeClassifyHardFails planResults classifyResults
              admittedAfter =
                [r | r <- planResults', planResultKey r `elem` admittedKeys]
          gitMvUnits <- buildGitMvUnitPlans overlayRoot distDir admittedAfter
          let units = unitPlansFromClassifyResults classifyResults gitMvUnits
              t0FullKeys = fullPathKeysFromClassify classifyResults
          enterPhase "disk-gate"
          diskGate <-
            withStepProgress pcfg 1 $ \step ->
              runProgressStep step "Checking free disk space" $ do
                tempRoot <- resolveTempRoot
                runDiskSpaceGate (usdDiskProbe deps) jobs tempRoot distDir units >>= \case
                  Left err -> pure (Left err)
                  Right (DiskGateOk warns) ->
                    fmap (warns,)
                      <$> newDiskAdmission
                        (usdDiskProbe deps)
                        (pcMetrics pcfg)
                        tempRoot
                        distDir
                        (runRootPath tempRoot (usdRunId deps))
                        units
          case diskGate of
            Left err -> pure (Left err)
            Right (warns, admission) -> do
              enterPhase "mutate"
              mSetCounter (pcMetrics pcfg) "image" (String "not-needed")
              t0EnsureOutcome <- newIORef (Nothing :: Maybe (Either Text ()))
              let willEnsure = not (null t0FullKeys)
              -- A run without an image does not depend on the image's tools.
              ePrefloors <-
                if willEnsure
                  then withNewTreeLock $ \tree -> do
                    eBun <- bunFloorForEnsure tree overlayRoot planResults'
                    eQlot <- qlotFloorForEnsure tree overlayRoot planResults'
                    eNode <- nodeGypFloorForEnsure tree overlayRoot
                    pure ((,,) <$> eBun <*> eQlot <*> eNode)
                  else pure (Right (Nothing, Nothing, Nothing))
              case ePrefloors of
                Left err -> pure (Left err)
                Right (bunFloor, qlotFloor, nodeGypFloor) -> do
                  treeLock <- newTreeLock
                  let t0Floors =
                        neededFloorsFromClassified
                          classifyResults
                          planResults'
                          bunFloor
                          qlotFloor
                          nodeGypFloor
                      hasWork key = not (null [() | PlanNeedsWork k _ <- planResults', k == key])
                  -- A rebuilt image has the tools of this run and those of the
                  -- recorded image.
                  imageTools <-
                    if willEnsure
                      then imageOverlayTools . (`unionFloors` t0Floors) <$> usdRecordedToolchains deps
                      else pure []
                  -- The tools whose update the image waits for. Without a
                  -- rebuild, a tool that only the record lists does not matter.
                  let updatedTools = filter hasWork imageTools
                      neededTools = imageOverlayTools t0Floors
                  gateEnsure <-
                    if null updatedTools || any (`elem` neededTools) updatedTools
                      then pure updatedTools
                      else do
                        rebuildExpected <- usdImageWouldBuild deps t0Floors
                        pure (if rebuildExpected then updatedTools else [])
                  let bunNeedsGitMv =
                        any
                          ( \case
                              PlanNeedsWork k PlannedGitMv {} ->
                                k == bunBinPackageKey
                              _ -> False
                          )
                          planResults'
                      delayCommit =
                        if willEnsure && bunNeedsGitMv
                          then Just bunBinPackageKey
                          else Nothing
                      bootstrapNodeGyp =
                        nodeGypPackageKey `elem` gateEnsure && nodeGypPackageKey `elem` t0FullKeys
                      imageWaitKeys =
                        if bootstrapNodeGyp then filter (/= nodeGypPackageKey) t0FullKeys else t0FullKeys
                      recordEnsure outcome = do
                        -- Units needed the image and it was not ensured.
                        case outcome of
                          Left _ -> mSetCounter (pcMetrics pcfg) "image" (String "failed")
                          Right () -> pure ()
                        writeIORef t0EnsureOutcome (Just outcome)
                        pure outcome
                      -- After image providers failed, their results and those of
                      -- the consumers withheld on them no longer count, so each
                      -- failed provider is read from the overlay at HEAD.
                      runEnsure pool classifyForFloors plansForFloors failedProviders _mh = do
                        let (classifyUsable, plansUsable) =
                              withoutFailedProviders
                                (asWithheld admit)
                                failedProviders
                                classifyForFloors
                                plansForFloors
                        eLive <-
                          withOverlayTree treeLock $ \tree -> do
                            eBun <- bunFloorForEnsure tree overlayRoot plansUsable
                            eQlot <- qlotFloorForEnsure tree overlayRoot plansUsable
                            eNode <- nodeGypFloorForEnsure tree overlayRoot
                            pure ((,,) <$> eBun <*> eQlot <*> eNode)
                        case eLive of
                          Left err -> recordEnsure (Left err)
                          Right (bunFl, qlotFl, nodeGypFl) -> do
                            let floors =
                                  neededFloorsFromClassified
                                    classifyUsable
                                    plansUsable
                                    bunFl
                                    qlotFl
                                    nodeGypFl
                                headVersion k
                                  | k == bunBinPackageKey = bunFl
                                  | k == qlotPackageKey = qlotFl
                                  | k == nodeGypPackageKey = nodeGypFl
                                  | otherwise = Nothing
                            if floorsIsEmpty floors
                              then recordEnsure (Right ())
                              else do
                                for_ (Set.toList failedProviders) $ \k ->
                                  usingLoggerT (pcLogger pcfg) . logWarning $
                                    providerFallbackWarning k (plannedNewestVersion k plansForFloors) (headVersion k)
                                observeImage (pcEnabled pcfg) pool False (\report -> usdEnsureImage deps report treeLock floors) >>= \case
                                  Left err -> recordEnsure (Left err)
                                  Right out -> do
                                    recordImageCounter out
                                    recordEnsure (Right ())
                      diskAfterClassify classifyR planned' = do
                        gitMvU <-
                          buildGitMvUnitPlans overlayRoot distDir planned'
                        let newUnits =
                              unitPlansFromClassifyResults classifyR gitMvU
                        if null newUnits
                          then pure (Right planned')
                          else do
                            tempRoot <- resolveTempRoot
                            disk <-
                              runDiskSpaceGate
                                (usdDiskProbe deps)
                                jobs
                                tempRoot
                                distDir
                                newUnits
                            case disk of
                              Left err -> pure (Left err)
                              Right (DiskGateOk _) -> do
                                extendDiskPlans admission newUnits
                                pure (Right planned')
                      prepare pool _provider consumers mh = do
                        -- Admit withheld consumers on the t0 hypo plan (no disk re-plan).
                        let planned =
                              [ r
                              | r <- planResults',
                                planResultKey r `elem` consumers
                              ]
                            needWork = [r | r@PlanNeedsWork {} <- planned]
                        classifyR <-
                          classifyNeedsWorkPackages
                            releaseOps
                            assetsOwner
                            assetsRepo
                            overlayRoot
                            distDir
                            needWork
                        let planned' = mergeClassifyHardFails planned classifyR
                            rePf =
                              (assetsPreflightFromPlan planned' classifyR)
                                { apNeedAssets = False
                                }
                        eReLang <- usdPreflightTools deps rePf
                        case eReLang of
                          Left err ->
                            pure (failNeedsWork err planned')
                          Right () -> do
                            mEns <- readIORef t0EnsureOutcome
                            case mEns of
                              Just (Left err) ->
                                pure (failNeedsWork err planned')
                              Just (Right ()) ->
                                diskAfterClassify classifyR planned' >>= \case
                                  Left err ->
                                    pure (failNeedsWork err planned')
                                  Right ok -> pure ok
                              Nothing -> do
                                eEns <- runEnsure pool classifyR planned' Set.empty mh
                                case eEns of
                                  Left err ->
                                    pure (failNeedsWork err planned')
                                  Right () ->
                                    diskAfterClassify classifyR planned' >>= \case
                                      Left err ->
                                        pure (failNeedsWork err planned')
                                      Right ok -> pure ok
                      maySign =
                        not (Set.null (leftoverWork leftovers))
                          || any
                            ( \case
                                PlanNeedsWork _ _ -> True
                                _ -> False
                            )
                            planResults'
                      mayPublishAssets =
                        any
                          ( \case
                              PlanNeedsWork _ PlannedDeps {} -> True
                              _ -> False
                          )
                          planResults'
                      runMutate target = do
                        let sd = usdShutdown deps
                            m = pcMetrics pcfg
                        mShutdownSource m (shutdownOutcomeText <$> shutdownOutcome sd)
                        -- Without the activity panel, the waiting-on report
                        -- is a line like a stop notice.
                        lineReporter getMonotonicTimeNSec (writeStopNotice pcfg) >>= setWaitReporter sd
                        termAsInterrupt
                          sd
                          StopHooks
                            { stopHangupLog = usdHangupLog deps,
                              stopOnHangup = usdOnHangup deps,
                              stopRecord = recordPress m,
                              stopNotify = writeStopNotice pcfg,
                              stopAbandon = usdAbandon deps
                            }
                          (mutateUnderSignals target)
                      mutateUnderSignals target = do
                        assetsLock <- newMVar ()
                        overlayLock <- newMVar ()
                        tempRun <- openRunRootWith (usdRunId deps)
                        eSign <-
                          if maySign
                            then
                              usdPrepareSigning
                                deps
                                (rrPath tempRun)
                                mayPublishAssets
                                overlayRoot
                                mAssetsRoot
                            else pure (Right ())
                        case eSign of
                          Left err -> pure (stoppedRun err)
                          Right () ->
                            mutateSigned target assetsLock overlayLock tempRun
                      -- The one failure of a run that changed nothing.
                      stoppedRun err = [ApplyHardFail (PackageKey "") err False False]
                      -- Every update writes its Manifest in a container of
                      -- this image, so without it no package could succeed.
                      ensureToolsFirst pool = do
                        ready <- if maySign then usdToolsImageExists deps else pure True
                        if ready
                          then pure (Right ())
                          else
                            imageStepAlone pcfg pool (\report -> usdEnsureToolsImage deps report treeLock) >>= \case
                              Left err -> do
                                when willEnsure $ void (recordEnsure (Left err))
                                pure (Left ("could not build the image for the Portage tools: " <> err))
                              Right () -> pure (Right ())
                      mutateSigned target assetsLock overlayLock tempRun = do
                        pool <- newReadyPool (pcMetrics pcfg) jobs
                        ensureToolsFirst pool >>= \case
                          Left err -> pure (stoppedRun err)
                          Right () -> mutateWithTools target pool assetsLock overlayLock tempRun
                      mutateWithTools target pool assetsLock overlayLock tempRun = do
                        let mutate = mutateGated target pool assetsLock overlayLock tempRun
                        if maySign
                          then do
                            -- The session closes once the gated work has
                            -- ended; that close is a shutdown step.
                            closing <- newIORef Nothing
                            let sd = usdShutdown deps
                                closeStep = beginStep sd "closing the gate session" >>= writeIORef closing . Just
                            -- Without the packages that only have leftovers:
                            -- their removal comes last, so no unit may wait
                            -- for them.
                            usdWithGate
                              deps
                              (scheduledSmokeSetup pool)
                              [k | PlanNeedsWork k _ <- planResults']
                              (\gate stop -> mutate gate stop `finally` closeStep)
                              `finally` (readIORef closing >>= traverse_ (endStep sd))
                          else mutate passThroughGate (pure Nothing)
                      mutateGated target pool assetsLock overlayLock tempRun gate gateStop = do
                        unless (null t0FullKeys) $
                          usdSweepMaterialize deps
                        mMatDocker <-
                          case usdMaterializeDockerRunner deps of
                            Nothing -> pure Nothing
                            Just inner
                              | null t0FullKeys -> pure Nothing
                              | otherwise -> do
                                  cfg <- resolveMaterializeDockerCfg (usdMakeJobs deps) (rrRunId tempRun) (mTimeDir (pcMetrics pcfg)) (dpoGentooTree (usdDepsPlanOps deps)) (usdPriority deps)
                                  pure (Just (cfg {mdcTeardown = updateTeardown (usdShutdown deps) (usingLoggerT (pcLogger pcfg) . logWarning)}, inner))
                        inFlight <- newIORef Map.empty
                        publishControl0 <- newPublishControl target (usdPushOverlay deps) (usdVerifyAsset deps)
                        let publishControl =
                              publishControl0
                                { pcStopStarting =
                                    pcStopStarting publishControl0 >>= \case
                                      Just halted -> pure (Just halted)
                                      Nothing -> gateStop
                                }
                        compressSlot <- packSlotWithMetrics (pcMetrics pcfg) <$> newPackSlot
                        let closedRun _ =
                              pure
                                ProcessResult
                                  { prExitCode = ExitFailure 127,
                                    prStdout = "",
                                    prStderr = "internal: materialize session not opened"
                                  }
                            env =
                              ApplyEnv
                                { aeHttpLbs = usdHttp deps,
                                  aeGitOps = usdGitOps deps,
                                  aeEbuildRunner = usdEbuildRunner deps,
                                  aeSeedDistfiles = \_ _ -> seedManagerDistfiles distDir,
                                  aeSourceArchives = managerSourceArchives distDir,
                                  aeEgencacheRunner = usdEgencacheRunner deps,
                                  aeVendorOps = mkVendorOps (usdXzThreads deps) compressSlot closedRun,
                                  aeNpmCacheOps = mkNpmCacheOps (usdXzThreads deps) compressSlot closedRun,
                                  aeBunCacheOps = mkBunCacheOps (usdXzThreads deps) compressSlot closedRun,
                                  aeCargoOps = mkCargoOps jobs (usdXzThreads deps) compressSlot closedRun,
                                  aeCargoCommits = cargoCommits,
                                  aeCargoGitLocks = cargoGitLocks,
                                  aeCraftLanguagePins = craftLanguagePins,
                                  aeSbclDepsOps = mkSbclDepsOps (usdXzThreads deps) compressSlot closedRun,
                                  aeUvDepsOps = mkUvDepsOps (usdXzThreads deps) compressSlot closedRun,
                                  aePdmDepsOps = mkPdmDepsOps (usdXzThreads deps) compressSlot closedRun,
                                  aeReleaseOps = releaseOps,
                                  aeAssetsRoot = mAssetsRoot,
                                  aeGitHubToken = resolvedToken,
                                  aeAssetsOwner = assetsOwner,
                                  aeAssetsRepo = assetsRepo,
                                  aeAssetsLock = assetsLock,
                                  aeOverlayLock = overlayLock,
                                  aeTreeLock = treeLock,
                                  aeJobs = jobs,
                                  aeXzThreads = usdXzThreads deps,
                                  aePackSlot = compressSlot,
                                  aeMulti = noopMultiHandle,
                                  aeDepsPlanOps = usdDepsPlanOps deps,
                                  aeTempRun = tempRun,
                                  aeCheckCache = cache,
                                  aeMaterializeDocker = mMatDocker,
                                  aeAtomClosure = Nothing,
                                  aeGitOperationsHealth = usdGitOperationsHealth deps,
                                  aeReleaseSigningSession = usdReleaseSigning deps,
                                  aeGate = gate,
                                  aeHold = mkHold (usdGitRunner deps) treeLock overlayRoot (usdHeldRoot deps) (T.pack (rrRunId tempRun)),
                                  aePublish = publishControl,
                                  aeDiskAdmission = Just admission,
                                  aeStageCopy = \_ _ -> copyStagingFile,
                                  aeReserveDistFetch = \_ _ _ -> pure (Right ()),
                                  aeFreeBytes = dspFreeBytes (usdDiskProbe deps),
                                  aeWithDiskUnit = \_ _ action -> Right <$> action,
                                  aeInFlight = inFlight,
                                  aeShutdown = usdShutdown deps
                                }
                            overlapReady =
                              [ r
                              | r@(PlanNeedsWork k _) <- admittedAfter,
                                k `notElem` imageWaitKeys
                              ]
                            t0Ensure = runEnsure pool classifyResults planResults'
                            emptyMutate =
                              MutateEnsure
                                { meFullPathKeys = [],
                                  meImageEnsure = \_ _ -> pure (Right ()),
                                  meNodeGypBootstrap = Nothing,
                                  meImagePrerequisiteFailed = const (pure ()),
                                  meDelayCommit = Nothing,
                                  meGateEnsureOnFiles = [],
                                  meRunEnsure = False
                                }
                        if null t0FullKeys
                          then
                            applyOverlayFromPlan
                              pool
                              pcfg
                              env
                              overlayRoot
                              entries
                              planResults'
                              leftovers
                              (prepare pool)
                              emptyMutate
                          else
                            if bootstrapNodeGyp || not (null overlapReady)
                              then
                                applyOverlayFromPlan
                                  pool
                                  pcfg
                                  env
                                  overlayRoot
                                  entries
                                  planResults'
                                  leftovers
                                  (prepare pool)
                                  MutateEnsure
                                    { meFullPathKeys = imageWaitKeys,
                                      meImageEnsure = t0Ensure,
                                      meNodeGypBootstrap =
                                        if bootstrapNodeGyp
                                          then Just (observeImage (pcEnabled pcfg) pool True (\report -> usdEnsureNodeGypBootstrap deps report treeLock emptyFloors {nfNode = nfNode t0Floors}))
                                          else Nothing,
                                      meImagePrerequisiteFailed = void . recordEnsure . Left,
                                      meDelayCommit = delayCommit,
                                      meGateEnsureOnFiles = gateEnsure,
                                      meRunEnsure = True
                                    }
                              else do
                                eEns <-
                                  if floorsIsEmpty t0Floors
                                    then recordEnsure (Right ()) >> pure (Right EnsureSkipped)
                                    else do
                                      preLock <- newTreeLock
                                      imageStepAlone pcfg pool (\report -> usdEnsureImage deps report preLock t0Floors) >>= \case
                                        Left err -> do
                                          void (recordEnsure (Left err))
                                          pure (Left err)
                                        Right out -> do
                                          recordImageCounter out
                                          void (recordEnsure (Right ()))
                                          pure (Right out)
                                case eEns of
                                  Right _ ->
                                    applyOverlayFromPlan
                                      pool
                                      pcfg
                                      env
                                      overlayRoot
                                      entries
                                      planResults'
                                      leftovers
                                      (prepare pool)
                                      emptyMutate
                                  Left err ->
                                    applyOverlayFromPlan
                                      pool
                                      pcfg
                                      env
                                      overlayRoot
                                      entries
                                      planResults'
                                      leftovers
                                      (prepare pool)
                                      MutateEnsure
                                        { meFullPathKeys = t0FullKeys,
                                          meImageEnsure = \_ _ -> pure (Left err),
                                          meNodeGypBootstrap = Nothing,
                                          meImagePrerequisiteFailed = const (pure ()),
                                          meDelayCommit = Nothing,
                                          meGateEnsureOnFiles = [],
                                          meRunEnsure = True
                                        }
                  eDirtyTools <- if null imageTools then pure (Right ()) else dirtyPreflight imageTools
                  case eDirtyTools of
                    Left err -> pure (Left err)
                    Right () -> do
                      -- Any unit with work publishes: SSH for the
                      -- overlay (and assets) push, then both sync checks,
                      -- all before the first mutation.
                      eOutcomes <-
                        if maySign
                          then
                            usdResolveOverlay deps overlayRoot >>= \case
                              Left err -> pure (Left err)
                              Right target ->
                                bracket
                                  (openPublishSsh deps overlayRoot target mAssetsRoot)
                                  ( \case
                                      Left _ -> pure ()
                                      Right sess -> withShutdownStep (usdShutdown deps) "stopping session agents" (teardownSshSession (usdSshOps deps) sess)
                                  )
                                  ( \case
                                      Left err ->
                                        pure . Right $
                                          [ ApplyHardFail
                                              (PackageKey "")
                                              ("SSH agent setup failed: " <> err)
                                              False
                                              False
                                          ]
                                      Right _sess ->
                                        syncPreflight deps overlayRoot target mAssetsRoot >>= \case
                                          Left err -> pure (Left err)
                                          Right () ->
                                            usdGatePrereqs deps >>= \case
                                              Left err -> pure (Left err)
                                              Right () -> Right <$> runMutate (Just target)
                                  )
                          else Right <$> runMutate Nothing
                      case eOutcomes of
                        Left err -> pure (Left err)
                        Right outcomes -> do
                          when maySign (usdPruneMaterialize deps)
                          flushCheckCache cache
                          recordCacheCounters (pcMetrics pcfg) cache
                          mSummary <- cacheSummaryLine cache
                          pure $
                            Right
                              UpdateSpineResult
                                { usrOutcomes = outcomes,
                                  usrWarnings = warns,
                                  usrCacheSummary = mSummary
                                }

-- | Resolve the key, reject an offer mismatch for the overlay push URL and,
-- when this run publishes assets, the assets push URL, then start or reuse
-- the agent.
--
-- 'Left' is the pre-prompt SSH failure. It does not start an agent.
openPublishSsh ::
  UpdateSpineDeps ->
  FilePath ->
  OverlayTarget ->
  Maybe FilePath ->
  IO (Either Text SshSession)
openPublishSsh deps overlayRoot target mAssetsRoot = do
  prepared <- prepareSshIdentity (usdSshOps deps) (usdSshIdentity deps)
  case prepared of
    Left err -> pure (Left err)
    Right path -> do
      checked <- offer "overlay" overlayRoot path (otEndpoint target)
      case checked of
        Left err -> pure (Left err)
        Right () -> do
          assets <- case mAssetsRoot of
            Nothing -> pure (Right ())
            Just root ->
              usdGitPushUrl deps root >>= \case
                Left err -> pure (Left err)
                Right url -> offer "assets" root path url
          case assets of
            Left err -> pure (Left err)
            Right () -> ensureSshAgent (usdSshOps deps) path
  where
    offer label = guardSshIdentityOfferedFor label (usdCommandRunner deps) (usdSshOps deps)

-- | The overlay, and the assets worktree when this run publishes assets,
-- must each be in sync with its upstream.
syncPreflight :: UpdateSpineDeps -> FilePath -> OverlayTarget -> Maybe FilePath -> IO (Either Text ())
syncPreflight deps overlayRoot target mAssetsRoot = do
  overlay <- check "overlay" overlayRoot (usdOverlaySync deps overlayRoot target)
  case (overlay, mAssetsRoot) of
    (Right (), Just dir) -> check "assets worktree" dir (usdUpstreamSync deps dir)
    _ -> pure overlay
  where
    check label dir sync =
      sync >>= \case
        Left err -> pure (Left (label <> " sync check failed: " <> err))
        Right state -> pure (maybe (Right ()) Left (upstreamSyncError label dir state))

-- | What a stop press does besides counting and acting on the count.
data StopHooks = StopHooks
  { -- | Where output goes after a terminal hangup, or 'Nothing' to discard it.
    stopHangupLog :: Maybe FilePath,
    -- | Runs on the first hangup, before output is redirected.
    stopOnHangup :: IO (),
    -- | Record the press (signal and count after it), before acting on it.
    stopRecord :: StopSignal -> Int -> IO (),
    -- | Print the press's notice.
    stopNotify :: Text -> IO (),
    -- | Quit at once (third press). Does not return.
    stopAbandon :: IO ()
  }

-- | End the process at once with status 130. No finalizer runs.
abandonProcess :: IO ()
abandonProcess = exitImmediately (ExitFailure 130)

-- | While mutating, Ctrl-C, SIGTERM and a terminal hangup count as presses
-- toward one shared count in @sd@:
--
-- 1. interrupts this thread with 'UserInterrupt', so units in flight are
--    held before the program exits;
-- 2. sets @hurry@, so cleanup that has not finished is skipped; nothing is
--    thrown, so holds run to their end;
-- 3. quits at once through 'stopAbandon', from the signal handler, even
--    while this thread waits on something that cannot be interrupted.
--
-- Each press is recorded and acknowledged with a notice first.
--
-- A hangup counts unless SIGHUP is already ignored, as it is under @nohup@,
-- and counts once. The first hangup runs 'stopOnHangup', points standard
-- output and error at 'stopHangupLog' (or @\/dev\/null@) and standard input
-- at @\/dev\/null@, then acts as a press. Cleanup output, including that of
-- child processes started later, lands in the log. Later hangups do nothing,
-- here and, once one has fired, for the rest of the process.
--
-- The previous SIGINT, SIGTERM and SIGHUP dispositions are restored
-- afterwards.
termAsInterrupt :: Shutdown -> StopHooks -> IO a -> IO a
termAsInterrupt sd hooks act = do
  tid <- myThreadId
  hupIgnored <- sighupIgnored
  let press sig =
        registerPress sd sig >>= \case
          Nothing -> pure ()
          Just n -> do
            void (try @SomeException (stopRecord hooks sig n))
            when (sig == SigHup) $ do
              void (try @IOException (stopOnHangup hooks))
              redirectAfterHangup (stopHangupLog hooks)
            void (try @SomeException (stopNotify hooks (stopNotice sig n)))
            notifyPress sd n
            case n of
              1 -> startWatchdog sd >> throwTo tid UserInterrupt
              2 -> setHurry sd
              _ -> markAbandoned sd >> stopAbandon hooks
      install = do
        oldInt <- installHandler sigINT (Catch (press SigInt)) Nothing
        oldTerm <- installHandler sigTERM (Catch (press SigTerm)) Nothing
        oldHup <-
          if hupIgnored
            then pure Nothing
            else Just <$> installHandler sigHUP (Catch (press SigHup)) Nothing
        pure (oldInt, oldTerm, oldHup)
      restore (oldInt, oldTerm, oldHup) = do
        void (installHandler sigINT oldInt Nothing)
        void (installHandler sigTERM oldTerm Nothing)
        for_ oldHup $ \old -> do
          gone <- hungUp sd
          void (installHandler sigHUP (if gone then Ignore else old) Nothing)
  bracket install restore (const act)

-- | Promote classify hard-fails into plan results so mutate skips them.
mergeClassifyHardFails ::
  [PackagePlanResult] ->
  [ClassifyPackageResult] ->
  [PackagePlanResult]
mergeClassifyHardFails plans classify =
  let failMap =
        Map.fromList
          [ (k, msg)
          | ClassifyHardFail k msg <- classify
          ]
   in map
        ( \p ->
            case Map.lookup (planKey p) failMap of
              Just msg -> PlanHardFail (planKey p) msg
              Nothing -> p
        )
        plans
  where
    planKey = \case
      PlanSoftSkip k _ -> k
      PlanHardFail k _ -> k
      PlanNeedsWork k _ -> k

planKind :: PackagePlanResult -> OverlayPlanKind
planKind = \case
  PlanSoftSkip {} -> OverlayPlanSkip
  PlanHardFail {} -> OverlayPlanFail
  PlanNeedsWork {} -> OverlayPlanWork

failNeedsWork :: Text -> [PackagePlanResult] -> [PackagePlanResult]
failNeedsWork err =
  map
    ( \case
        PlanNeedsWork k _ -> PlanHardFail k err
        other -> other
    )

-- | Fail when one of these package directories differs from @HEAD@.
runDirtyPreflight ::
  ProgressConfig ->
  GitOps ->
  FilePath ->
  [PackageKey] ->
  IO (Either Text ())
runDirtyPreflight pcfg gitOps overlayRoot keys =
  withStepProgress pcfg 1 $ \step ->
    runProgressStep step dirtyPreflightStepLabel (go keys)
  where
    go [] = pure (Right ())
    go (k : ks) =
      case overlayPackageRelDir k of
        Nothing -> go ks
        Just rel -> do
          r <- goPathsDirty gitOps overlayRoot [rel]
          case r of
            Left err -> pure (Left err)
            Right True ->
              pure (Left (overlayDirtyPreflightMessage k rel))
            Right False -> go ks

-- | An image step that no package runs beside, with its own panel.
imageStepAlone ::
  ProgressConfig ->
  ReadyPool PackageKey ->
  (Maybe ImageReporter -> IO (Either Text a)) ->
  IO (Either Text a)
imageStepAlone pcfg pool action =
  withApplyProgress pool pcfg 0 $ \_ -> withStepProgress pcfg {pcEnabled = False} 1 $ \step ->
    runProgressStep step "Ensuring materialize image" $
      withReadyStep pool Nothing UnlocksWork (observeImage (pcEnabled pcfg) pool False action)

-- | Overlay bun floor for ensure: planned bun-bin remote when selected GitMv.
bunFloorForEnsure ::
  InTree ->
  FilePath ->
  [PackagePlanResult] ->
  IO (Either Text (Maybe Text))
bunFloorForEnsure tree overlayRoot =
  overlayGitMvFloorForEnsure bunBinPackageKey (readOverlayBunFloor tree overlayRoot)

-- | Overlay qlot floor for ensure: planned qlot remote when selected GitMv.
qlotFloorForEnsure ::
  InTree ->
  FilePath ->
  [PackagePlanResult] ->
  IO (Either Text (Maybe Text))
qlotFloorForEnsure tree overlayRoot =
  overlayGitMvFloorForEnsure qlotPackageKey (readOverlayQlotFloor tree overlayRoot)

-- | Overlay node-gyp floor for ensure: newest non-live overlay PV (scan after
-- file work when that work precedes docker).
nodeGypFloorForEnsure :: InTree -> FilePath -> IO (Either Text (Maybe Text))
nodeGypFloorForEnsure = readOverlayNodeGypFloor

overlayGitMvFloorForEnsure ::
  PackageKey ->
  IO (Either Text (Maybe Text)) ->
  [PackagePlanResult] ->
  IO (Either Text (Maybe Text))
overlayGitMvFloorForEnsure key scanOverlay plans =
  maybe scanOverlay (pure . Right . Just) (plannedGitMvVersion key plans)
