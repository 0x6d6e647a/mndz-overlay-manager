{-# LANGUAGE OverloadedStrings #-}

-- | Testable @update@ spine: plan → conditional preflight → classify → disk gate → mutate.
module Update.Spine
  ( UpdateSpineDeps (..),
    UpdateSpineResult (..),
    runUpdatePhases,
    termAsInterrupt,
    statusIgnoresHangup,
  )
where

import CLI.Jobs (StepPriority (..), mapConcurrentlyKind, newPackSlot, newReadyPool, packSlotWithMetrics, withReadyStep)
import CLI.Progress
  ( ProgressConfig (..),
    mhStatus,
    noopMultiHandle,
    runProgressStep,
    withStepProgress,
  )
import Colog (logError, logWarning, usingLoggerT)
import Control.Concurrent (myThreadId, throwTo)
import Control.Concurrent.MVar (newMVar)
import Control.Exception (AsyncException (..), IOException, bracket, try)
import Control.Monad (unless, void, when)
import Data.Aeson (Value (..))
import Data.Containers.ListUtils (nubOrd)
import Data.Foldable (for_)
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Metrics.Core (Metrics (..), setCount)
import Overlay.Types (Ebuild)
import Overlay.Version (renderPVNoRev)
import Process.Hangup (redirectAfterHangup, sighupIgnored, statusIgnoresHangup)
import Process.Priority (EffectivePriority)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.Posix.Signals (Handler (..), installHandler, sigHUP, sigTERM)
import Update.Apply
  ( ApplyEnv (..),
    EbuildRunner,
    MutateEnsure (..),
    applyOverlayFromPlan,
  )
import Update.Apply.Env (PublishControl (..), newPublishControl)
import Update.Apply.Plan
  ( ClassifyPackageResult (..),
    PackagePlanResult (..),
    PlannedWork (..),
    classifyNeedsWorkPackages,
    needsWorkDepsAssets,
    planPackages,
    planResultKey,
    unitPlansFromClassifyResults,
  )
import Update.Apply.Publish (mkHold)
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
import Update.Deps.Plan (DepsPlanOps (..), toGoPlanOps)
import Update.DiskSpace
  ( DiskGateOk (..),
    DiskSpaceProbe,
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
import Update.GitHub (GitHubLatch, gitHubAbortLog, parseGitHubOrigin, peekGitHubLatch)
import Update.Go.Lanes (missingTargets)
import Update.Go.Vendor (mkVendorOps, versionTag)
import Update.Hardcoded (lookupPolicy)
import Update.Http (httpLbsEither, newMetricsManager)
import Update.Materialize
  ( EnsureOutcome (..),
    NeededFloors (..),
    emptyFloors,
    ensuringMaterializeImageStatus,
    floorsIsEmpty,
    fullPathKeysFromClassify,
    neededFloorsFromClassified,
    plannedGitMvVersion,
    plannedNewestVersion,
    providerFallbackWarning,
    readOverlayBunFloor,
    readOverlayNodeGypFloor,
    readOverlayQlotFloor,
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
import Update.Preflight
  ( AssetsPreflight (..),
    assetsPreflightFromPlan,
    buildGitMvUnitPlans,
    validateAssetsPath,
  )
import Update.Process (CommandRunner, ProcessResult (..))
import Update.Process.Docker (resolveMaterializeDockerCfg)
import Update.Sbcl.Deps (mkSbclDepsOps)
import Update.SshAgent
  ( SshAgentOps,
    SshSession,
    ensureSshAgent,
    guardSshIdentityOfferedFor,
    prepareSshIdentity,
    teardownSshSession,
  )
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
    usdSshOps :: SshAgentOps,
    -- | Raw @ssh-identity@ from config. Resolved only when this run will push.
    usdSshIdentity :: Maybe FilePath,
    usdEbuildRunner :: EbuildRunner,
    usdEgencacheRunner :: EgencacheRunner,
    usdPreflightTools :: AssetsPreflight -> IO (Either Text ()),
    -- | Ensure the materialize image for these floors (fake in tests).
    usdEnsureNodeGypBootstrap :: TreeLock -> NeededFloors -> IO (Either Text String),
    usdEnsureImage :: TreeLock -> NeededFloors -> IO (Either Text EnsureOutcome),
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
    usdWithGate :: forall a. (IO (Either Text ()) -> IO (Either Text ())) -> [PackageKey] -> (GateHandle -> IO (Maybe Text) -> IO a) -> IO a,
    -- | Smoke prerequisites (Docker 28, containerd store), checked before
    -- mutation when a unit has work.
    usdGatePrereqs :: IO (Either Text ()),
    -- | Root of held entries.
    usdHeldRoot :: FilePath,
    -- | Runs @git@ for held capture and rollback.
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
    usdOnHangup :: IO ()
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
runUpdatePhases deps entries allEbuilds selected = do
  let jobs = usdJobs deps
      pcfg = usdProgress deps
      cache = usdCheckCache deps
      overlayRoot = usdOverlayRoot deps
      distDir = usdDistDir deps
      byPkg = groupByPackage allEbuilds
  -- PLAN
  mEnterPhase (pcMetrics pcfg) "plan"
  planResults <-
    planPackages
      pcfg
      (usdFetcher deps)
      (usdDepsPlanOps deps)
      cache
      (usdNetJobs deps)
      withNewTreeLock
      selected
      byPkg
  setCount
    (pcMetrics pcfg)
    "packages.needs_work"
    (length [() | PlanNeedsWork {} <- planResults])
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
      runAfterPlan deps entries selected plans (Map.fromList [(k, cpCommit pin) | (k, pin) <- pins]) gitLocks languagePins cache overlayRoot distDir jobs pcfg
  case result of
    Left _ ->
      usingLoggerT (pcLogger pcfg) $
        for_ planResults $ \case
          PlanSoftSkip key reason -> logWarning (packageKeyText key <> ": " <> reason)
          PlanHardFail key reason -> logError (packageKeyText key <> ": " <> reason)
          PlanNeedsWork {} -> pure ()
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
    PlannedDeps
      { pdEco = Cargo lockSub _ CargoGitTag,
        pdSource = GitHub owner repo prefix,
        pdPlan = plan,
        pdLocalPVs = localPVs,
        pdContentFix = contentFix
      } -> do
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
  [PackageEntry] ->
  [PackagePlanResult] ->
  Map.Map (PackageKey, Text) Text ->
  Set.Set (PackageKey, Text) ->
  Set.Set (PackageKey, Text) ->
  CheckCacheHandle ->
  FilePath ->
  FilePath ->
  Int ->
  ProgressConfig ->
  IO (Either Text UpdateSpineResult)
runAfterPlan deps entries selected planResults cargoCommits cargoGitLocks craftLanguagePins cache overlayRoot distDir jobs pcfg = do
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
  enterPhase "preflight"
  eDirty <-
    runDirtyPreflight
      pcfg
      (usdGitOps deps)
      overlayRoot
      (nubOrd (map peKey selected ++ [bunBinPackageKey]))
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
              ePrefloors <-
                withNewTreeLock $ \tree -> do
                  eBun <- bunFloorForEnsure tree overlayRoot planResults'
                  eQlot <- qlotFloorForEnsure tree overlayRoot planResults'
                  eNode <- nodeGypFloorForEnsure tree overlayRoot
                  pure ((,,) <$> eBun <*> eQlot <*> eNode)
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
                      bunNeedsGitMv =
                        any
                          ( \case
                              PlanNeedsWork k PlannedGitMv {} ->
                                k == bunBinPackageKey
                              _ -> False
                          )
                          planResults'
                      qlotNeedsGitMv =
                        any
                          ( \case
                              PlanNeedsWork k PlannedGitMv {} ->
                                k == qlotPackageKey
                              _ -> False
                          )
                          planResults'
                      nodeGypNeedsWork =
                        any
                          ( \case
                              PlanNeedsWork k _ ->
                                k == nodeGypPackageKey
                              _ -> False
                          )
                          planResults'
                      willEnsure = not (null t0FullKeys)
                      delayCommit =
                        if willEnsure && bunNeedsGitMv
                          then Just bunBinPackageKey
                          else Nothing
                      gateEnsure =
                        [ k
                        | (True, k) <-
                            [ ( willEnsure && bunNeedsGitMv && isJust (nfBun t0Floors),
                                bunBinPackageKey
                              ),
                              ( willEnsure && qlotNeedsGitMv && isJust (nfSbcl t0Floors),
                                qlotPackageKey
                              ),
                              ( willEnsure && nodeGypNeedsWork && isJust (nfNodeGyp t0Floors),
                                nodeGypPackageKey
                              )
                            ]
                        ]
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
                      runEnsure classifyForFloors plansForFloors failedProviders mh = do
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
                                for_ (fullPathKeysFromClassify classifyUsable) $ \k ->
                                  mhStatus mh k ensuringMaterializeImageStatus
                                usdEnsureImage deps treeLock floors >>= \case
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
                      prepare _provider consumers mh = do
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
                                eEns <- runEnsure classifyR planned' Set.empty mh
                                case eEns of
                                  Left err ->
                                    pure (failNeedsWork err planned')
                                  Right () ->
                                    diskAfterClassify classifyR planned' >>= \case
                                      Left err ->
                                        pure (failNeedsWork err planned')
                                      Right ok -> pure ok
                      maySign =
                        any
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
                      runMutate target = termAsInterrupt (usdHangupLog deps) (usdOnHangup deps) $ do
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
                          Left err ->
                            pure
                              [ ApplyHardFail
                                  (PackageKey "")
                                  err
                                  False
                                  False
                              ]
                          Right () ->
                            mutateSigned target assetsLock overlayLock tempRun
                      mutateSigned target assetsLock overlayLock tempRun = do
                        pool <- newReadyPool (pcMetrics pcfg) jobs
                        let mutate = mutateGated target pool assetsLock overlayLock tempRun
                        if maySign
                          then
                            usdWithGate
                              deps
                              (withReadyStep pool Nothing UnlocksWork)
                              [k | PlanNeedsWork k _ <- planResults']
                              mutate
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
                                  pure (Just (cfg, inner))
                        httpMgr <- newMetricsManager (pcMetrics pcfg)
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
                                { aeFetcher = usdFetcher deps,
                                  aeHttpLbs = httpLbsEither httpMgr,
                                  aeGitOps = usdGitOps deps,
                                  aeEbuildRunner = usdEbuildRunner deps,
                                  aeSeedDistfiles = \_ _ -> seedManagerDistfiles distDir,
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
                                  aePlanOps = toGoPlanOps (usdDepsPlanOps deps),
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
                                  aeWithDiskUnit = \_ _ action -> Right <$> action,
                                  aeInFlight = inFlight
                                }
                            overlapReady =
                              [ r
                              | r@(PlanNeedsWork k _) <- admittedAfter,
                                k `notElem` imageWaitKeys
                              ]
                            t0Ensure = runEnsure classifyResults planResults'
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
                              prepare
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
                                  prepare
                                  MutateEnsure
                                    { meFullPathKeys = imageWaitKeys,
                                      meImageEnsure = t0Ensure,
                                      meNodeGypBootstrap =
                                        if bootstrapNodeGyp
                                          then Just (usdEnsureNodeGypBootstrap deps treeLock emptyFloors {nfNode = nfNode t0Floors})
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
                                    else withStepProgress pcfg 1 $ \step ->
                                      runProgressStep step "Ensuring materialize image" $ do
                                        preLock <- newTreeLock
                                        withReadyStep pool Nothing UnlocksWork (usdEnsureImage deps preLock t0Floors) >>= \case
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
                                      prepare
                                      emptyMutate
                                  Left err ->
                                    applyOverlayFromPlan
                                      pool
                                      pcfg
                                      env
                                      overlayRoot
                                      entries
                                      planResults'
                                      prepare
                                      MutateEnsure
                                        { meFullPathKeys = t0FullKeys,
                                          meImageEnsure = \_ _ -> pure (Left err),
                                          meNodeGypBootstrap = Nothing,
                                          meImagePrerequisiteFailed = const (pure ()),
                                          meDelayCommit = Nothing,
                                          meGateEnsureOnFiles = [],
                                          meRunEnsure = True
                                        }
                  eDirtyQlot <-
                    if isJust (nfSbcl t0Floors)
                      then
                        runDirtyPreflight
                          pcfg
                          (usdGitOps deps)
                          overlayRoot
                          [qlotPackageKey]
                      else pure (Right ())
                  case eDirtyQlot of
                    Left err -> pure (Left err)
                    Right () -> do
                      eDirtyNodeGyp <-
                        if isJust (nfNodeGyp t0Floors)
                          then
                            runDirtyPreflight
                              pcfg
                              (usdGitOps deps)
                              overlayRoot
                              [nodeGypPackageKey]
                          else pure (Right ())
                      case eDirtyNodeGyp of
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
                                          Right sess -> teardownSshSession (usdSshOps deps) sess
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

-- | While mutating, SIGTERM interrupts this thread like Ctrl-C, so units in
-- flight are held before the program exits.
--
-- A terminal hangup (SIGHUP) does the same, unless SIGHUP is already ignored,
-- as it is under @nohup@. The first hangup runs @onHangup@, points standard
-- output and error at @hangupLog@ (or @\/dev\/null@) and standard input at
-- @\/dev\/null@, then interrupts this thread. Cleanup output, including that
-- of child processes started later, lands in the log. Later hangups do
-- nothing, here and, once one has fired, for the rest of the process.
termAsInterrupt :: Maybe FilePath -> IO () -> IO a -> IO a
termAsInterrupt hangupLog onHangup act = do
  tid <- myThreadId
  hupIgnored <- sighupIgnored
  fired <- newIORef False
  let hangup = do
        first <- atomicModifyIORef' fired (\f -> (True, not f))
        when first $ do
          void (try @IOException onHangup)
          redirectAfterHangup hangupLog
          throwTo tid UserInterrupt
      install = do
        oldTerm <- installHandler sigTERM (Catch (throwTo tid UserInterrupt)) Nothing
        oldHup <-
          if hupIgnored
            then pure Nothing
            else Just <$> installHandler sigHUP (Catch hangup) Nothing
        pure (oldTerm, oldHup)
      restore (oldTerm, oldHup) = do
        void (installHandler sigTERM oldTerm Nothing)
        for_ oldHup $ \old -> do
          hungUp <- readIORef fired
          void (installHandler sigHUP (if hungUp then Ignore else old) Nothing)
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

-- | Spine-level overlay dirty check on selected package dirs plus bun-bin.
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
