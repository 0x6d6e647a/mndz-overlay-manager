{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- | Plan phase for @update@: needs-work determination, reuse/full classify,
-- and pure disk-unit builders for the free-space gate.
module Update.Apply.Plan
  ( -- * Plan results
    PackagePlanResult (..),
    PlannedWork (..),
    DepsWork (..),
    ChannelsWork (..),
    planResultKey,
    planResultToOutcome,
    needsWorkDepsAssets,
    needsWorkCargo,

    -- * Plan phase
    PlanEnv (..),
    planPackages,
    planLeftovers,
    planPackage,
    planEach,
    trackedPlan,
    planProgress,
    loadNpmDonor,

    -- * Classify
    ClassifiedPvUnit (..),
    ClassifyPackageResult (..),
    classifyNeedsWorkPackages,
    classifyPackageUnits,

    -- * Pure disk units
    PvDiskEstimate (..),
    estimateReuseTempNeed,
    estimateFullTempNeed,
    buildUnitPlanFromPvEstimates,
    buildUnitPlansFromClassified,
    unitPlansFromClassifyResults,
  )
where

import CLI.Jobs (mapConcurrentlyKind)
import CLI.Progress
  ( MultiHandle (..),
    ProgressConfig,
    mhStatus,
    withMultiProgress,
  )
import Control.Monad (mfilter)
import Data.Containers.ListUtils (nubOrd)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Metrics.Core (Metrics)
import Overlay.Types (Ebuild (..))
import Overlay.Version
  ( EbuildVersion,
    comparePV,
    renderPV,
    renderPVNoRev,
    samePV,
  )
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import Update.Adequacy (requiredAssetBasenames)
import Update.Architectures.Plan (withArchitectures)
import Update.Assets.Layout
  ( AssetsPlan (..),
    assetVersion,
    localAssets,
    releaseTag,
  )
import Update.Assets.Release
  ( ReleaseAsset (..),
    ReleaseOps (..),
    findAssetByName,
  )
import Update.Assets.Verify (assetsDownloadPrefix)
import Update.Channels (ChannelPlan, ChannelTarget, ChannelUnit)
import Update.Check
  ( ChannelCheck (..),
    ChannelWork (..),
    ContentAssessment (..),
    LatestCheck (..),
    PackageEntry (..),
    RenameWork,
    aheadNote,
    architectureChanges,
    assessOverlayContent,
    channelWork,
    checkChannels,
    checkErrorMessage,
    checkLatest,
    contentFixPVs,
    findLeftovers,
    statusFromCompare,
    waitingNote,
  )
import Update.CheckCache
  ( CheckCacheHandle,
    cachedDepsPlanUsable,
    computeFingerprint,
    lookupDeps,
    recordFetch,
    recordHit,
    storeDeps,
  )
import Update.Deps.Plan
  ( DepsPlanOps (..),
    planDepsPackageWithCeilingsFor,
    planDepsPackageWithProgressDonor,
    readNpmDonorBody,
  )
import Update.DiskSpace
  ( FetchEstimate (..),
    FetchFile (..),
    MaterializeClass (..),
    UnitDiskPlan (..),
    estimateManifestFetch,
    estimateNeedBytes,
    floorReuseTemp,
    lookupManifestBaselineForClass,
    manifestFetchFiles,
    materializeClassFull,
    materializeClassFullFor,
    parseManifestDistEntries,
    readManifestMaybe,
    readMd5CacheSrcUri,
    safetyMarginBytes,
  )
import Update.Go.Lanes
  ( PlanError (..),
    RuntimeLanePlan (..),
    missingTargets,
    planErrorMessage,
    planNeedsWork,
  )
import Update.Go.Plan (PlanProgress (..), localNonLivePVs)
import Update.Hardcoded (lookupArches, lookupPolicy)
import Update.Leftovers (LeftoverPlan, hasLeftoverRule)
import Update.Manifest.Dist (exactDistSize)
import Update.OverlayTree (ObserveOverlay, orUnreadable, readEbuild)
import Update.OverlayWaves
  ( OverlayCeilingPlan (..),
    bunBinPackageKey,
    computeOverlayProviderFingerprint,
    fetchOverlayProviderLatest,
    hypotheticalCeilings,
    newestNonLivePv,
    overlayCeilingPlan,
    overlayCeilingProvider,
    overlayFailClosedMessage,
    overlayRefuseMessage,
    planDeltaHolds,
  )
import Update.Runtime.Ceilings
  ( discoverBunBinMetas,
  )
import Update.Types
  ( ApplyOutcome (..),
    ArchitectureChange,
    EcosystemSpec (..),
    Fetched (..),
    Fetcher,
    PackageKey (..),
    PackagePolicy (..),
    ReleaseChannel,
    UpdateSource (..),
    UpdateStatus (..),
    UpdateTechnique (..),
    ecosystemIsCargo,
    splitPackageKey,
  )
import Update.UpstreamTag (UpstreamTags (..))

------------------------------------------------------------------------
-- Plan result types
------------------------------------------------------------------------

-- | Per-package outcome of the update plan phase (no mutation).
data PackagePlanResult
  = PlanSoftSkip PackageKey Text
  | PlanHardFail PackageKey Text
  | PlanNeedsWork PackageKey PlannedWork
  deriving (Eq, Show)

-- | Work that mutate will perform for a needs-work package.
data PlannedWork
  = -- | Rename the newest ebuild to a new version or revision.
    PlannedGitMv RenameWork
  | PlannedDeps DepsWork
  | -- | A GitMvAndManifest package with release channels.
    PlannedChannels ChannelsWork
  deriving (Eq, Show)

-- | Planned work of a DepsAndAssets package.
data DepsWork = DepsWork
  { pdEco :: EcosystemSpec,
    pdSource :: UpdateSource,
    pdPlan :: RuntimeLanePlan,
    -- | The plan as the planner made it, before anything decided the
    -- architectures. The check cache gets this one.
    pdLanePlan :: RuntimeLanePlan,
    pdLocalPVs :: [EbuildVersion],
    pdContentFix :: [EbuildVersion],
    -- | Those of 'pdContentFix' that only change architectures.
    pdArchitectureChanges :: [ArchitectureChange],
    -- | PVs that must take the full path (no reuse-write floor).
    pdForceFull :: [EbuildVersion],
    pdAssets :: AssetsPlan,
    -- | Versions that @rebuild@ selected but cannot build, each with a
    -- message. They fail; the package's other versions go on.
    pdRefused :: [(EbuildVersion, Text)],
    -- | Working plan used hypothetical provider-at-remote ceilings.
    pdHypoProvider :: Maybe (PackageKey, EbuildVersion)
  }
  deriving (Eq, Show)

-- | Planned work of a package with release channels.
data ChannelsWork = ChannelsWork
  { pchTargets :: [ChannelTarget],
    pchPlan :: ChannelPlan,
    pchUnits :: [ChannelUnit],
    pchLocalPVs :: [EbuildVersion]
  }
  deriving (Eq, Show)

planResultKey :: PackagePlanResult -> PackageKey
planResultKey = \case
  PlanSoftSkip k _ -> k
  PlanHardFail k _ -> k
  PlanNeedsWork k _ -> k

-- | Carry plan soft-skip / hard-fail into apply outcomes (no re-plan).
planResultToOutcome :: PackagePlanResult -> Maybe ApplyOutcome
planResultToOutcome = \case
  PlanSoftSkip k r -> Just (ApplySoftSkip k r)
  PlanHardFail k m -> Just (ApplyHardFail k m False False)
  PlanNeedsWork {} -> Nothing

needsWorkDepsAssets :: PackagePlanResult -> Bool
needsWorkDepsAssets = \case
  PlanNeedsWork _ PlannedDeps {} -> True
  _ -> False

needsWorkCargo :: PackagePlanResult -> Bool
needsWorkCargo = \case
  PlanNeedsWork _ (PlannedDeps DepsWork {pdEco = eco}) -> ecosystemIsCargo eco
  _ -> False

------------------------------------------------------------------------
-- Plan environment + concurrent plan
------------------------------------------------------------------------

data PlanEnv = PlanEnv
  { peFetcher :: Fetcher,
    peDepsPlanOps :: DepsPlanOps,
    peCheckCache :: CheckCacheHandle,
    peNetJobs :: Int,
    peMulti :: MultiHandle PackageKey,
    -- | Full @update@ selection (for unselected-provider plan-delta).
    peSelectedKeys :: [PackageKey],
    -- | Fresh lock per ebuild observation. Not the apply lock.
    peObserveTree :: ObserveOverlay
  }

-- | Concurrent plan over selected packages with multi-progress.
planPackages ::
  ProgressConfig ->
  Fetcher ->
  DepsPlanOps ->
  CheckCacheHandle ->
  Int ->
  ObserveOverlay ->
  [PackageEntry] ->
  Map.Map PackageKey [Ebuild] ->
  IO [PackagePlanResult]
planPackages pcfg fetch depsOps cache netJobs observe selected byPkg =
  planEach pcfg netJobs peKey (\mh -> planPackage (env mh) byPkg) selected
  where
    env mh =
      PlanEnv
        { peFetcher = fetch,
          peDepsPlanOps = depsOps,
          peCheckCache = cache,
          peNetJobs = netJobs,
          peMulti = mh,
          peSelectedKeys = map peKey selected,
          peObserveTree = observe
        }

-- | The leftovers of every planned package that the last step covers. A
-- package whose own check failed keeps its versions in this run.
planLeftovers :: Metrics -> Int -> FilePath -> Map.Map PackageKey [Ebuild] -> [PackagePlanResult] -> IO LeftoverPlan
planLeftovers metrics netJobs overlayRoot byPkg results =
  Map.fromList <$> mapConcurrentlyKind "net" metrics netJobs leftoversOf covered
  where
    covered = [key | r <- results, not (planFailed r), let key = planResultKey r, any hasLeftoverRule (lookupPolicy key)]
    planFailed = \case
      PlanHardFail {} -> True
      _ -> False
    leftoversOf key = (key,) <$> findLeftovers (Just overlayRoot) key (Map.findWithDefault [] key byPkg)

-- | Plan packages concurrently, each with its line of progress.
planEach ::
  ProgressConfig ->
  Int ->
  (a -> PackageKey) ->
  (MultiHandle PackageKey -> a -> IO PackagePlanResult) ->
  [a] ->
  IO [PackagePlanResult]
planEach pcfg netJobs keyOf plan selected =
  withMultiProgress pcfg "Planning packages" (length selected) $ \mh ->
    mapConcurrentlyKind "net" (mhMetrics mh) netJobs (\item -> trackedPlan mh (keyOf item) (plan mh item)) selected

-- | Plan a package in its line of progress, which ends as the plan came out.
-- A plan that cannot read the overlay fails only its package.
trackedPlan :: MultiHandle PackageKey -> PackageKey -> IO PackagePlanResult -> IO PackagePlanResult
trackedPlan mh key plan = do
  mhStart mh key
  result <- orUnreadable (PlanHardFail key) plan
  case result of
    PlanSoftSkip _ reason -> mhSkip mh key reason
    PlanHardFail _ msg -> mhFail mh key msg
    PlanNeedsWork _ _ -> mhSuccess mh key
  pure result

planPackage ::
  PlanEnv ->
  Map.Map PackageKey [Ebuild] ->
  PackageEntry ->
  IO PackagePlanResult
planPackage env byPkg entry =
  case lookupPolicy (peKey entry) of
    Nothing ->
      pure $ PlanSoftSkip (peKey entry) "no hardcoded policy for package"
    Just policy ->
      case policyTechnique policy of
        Unsupported reason ->
          pure $
            PlanSoftSkip
              (peKey entry)
              ("unsupported update technique: " <> reason)
        GitMvAndManifest
          | chans@(_ : _) <- policyChannels policy ->
              planChannelPackage env entry (Map.findWithDefault [] (peKey entry) byPkg) chans
          | otherwise ->
              planGitMv env entry (Map.findWithDefault [] (peKey entry) byPkg)
        DepsAndAssets eco ->
          planDeps
            env
            entry
            (Map.findWithDefault [] (peKey entry) byPkg)
            (policySource policy)
            eco

planGitMv :: PlanEnv -> PackageEntry -> [Ebuild] -> IO PackagePlanResult
planGitMv env entry locals = do
  let key = peKey entry
      mh = peMulti env
  mhStatus mh key "fetching"
  checkLatest (dpoReadEbuildRule (peDepsPlanOps env)) (peFetcher env) (peCheckCache env) entry locals >>= \case
    LatestUnconfigured -> pure (PlanSoftSkip key "no hardcoded policy for package")
    LatestUnfetched err -> pure (PlanHardFail key (checkErrorMessage err))
    LatestChecked remote work -> do
      let waiting = waitingNote remote
          tell result = result <$ mapM_ (dpoOnWaiting (peDepsPlanOps env) key) waiting
      case (work, statusFromCompare (peLocal entry) (ftVersion remote)) of
        (Left err, _) -> tell (PlanHardFail key (checkErrorMessage err))
        (Right (Just rename), _) -> tell (PlanNeedsWork key (PlannedGitMv rename))
        (_, FetchError err) -> tell (PlanHardFail key err)
        (_, Ahead local upstream) -> tell (PlanSoftSkip key (aheadNote local upstream))
        _ -> pure (PlanSoftSkip key (fromMaybe "already at latest upstream version" waiting))

-- | Check every channel (check cache first). Needs work when the plan has
-- a channel line or a removal.
planChannelPackage :: PlanEnv -> PackageEntry -> [Ebuild] -> [ReleaseChannel] -> IO PackagePlanResult
planChannelPackage env entry locals chans = do
  let key = peKey entry
  mhStatus (peMulti env) key "fetching"
  checked <-
    checkChannels
      (peObserveTree env)
      (dpoReadEbuildRule (peDepsPlanOps env))
      (peFetcher env)
      (dpoOverlayRoot (peDepsPlanOps env))
      (peCheckCache env)
      entry
      locals
      chans
  pure $ case checked of
    Left err -> PlanHardFail key (checkErrorMessage err)
    Right chk -> case channelWork chk of
      ChannelsCurrent -> PlanSoftSkip key "already at every release channel's version"
      ChannelsKeepFailed err -> PlanHardFail key err
      ChannelsNeedWork ->
        PlanNeedsWork key $
          PlannedChannels
            ChannelsWork
              { pchTargets = chkTargets chk,
                pchPlan = chkPlan chk,
                pchUnits = chkUnits chk,
                pchLocalPVs = localNonLivePVs locals
              }

planDeps ::
  PlanEnv ->
  PackageEntry ->
  [Ebuild] ->
  UpdateSource ->
  EcosystemSpec ->
  IO PackagePlanResult
planDeps env entry locals src eco = do
  let key = peKey entry
      cache = peCheckCache env
      depsOps = peDepsPlanOps env
      progress = planProgress (peMulti env) (peDepsPlanOps env) key eco
      localPVs = localNonLivePVs locals
      tech = DepsAndAssets eco
      provider = overlayCeilingProvider tech
      providerSelected =
        maybe False (`elem` peSelectedKeys env) provider
  useHypo <-
    case (provider, providerSelected, dpoOverlayRoot depsOps) of
      (Just p, True, Just overlayRoot) ->
        selectedProviderNeedsWork env overlayRoot p
      _ -> pure False
  if useHypo
    then planDepsHypo env entry locals src eco localPVs
    else do
      fp <- peObserveTree env $ \tree -> computeFingerprint tree src locals
      mProvFp <-
        case dpoOverlayRoot depsOps of
          Just overlayRoot ->
            peObserveTree env $ \tree ->
              computeOverlayProviderFingerprint tree overlayRoot tech
          Nothing -> pure Nothing
      let requireProv = overlayCeilingProvider tech
          lookupProv =
            case requireProv of
              Nothing -> Nothing
              Just _
                | Just pfp <- mProvFp -> Just pfp
                | otherwise ->
                    -- Required but unreadable: force a miss.
                    Nothing
      mCached <-
        case (requireProv, mProvFp) of
          (Just _, Nothing) -> pure Nothing
          _ -> mfilter (cachedDepsPlanUsable eco src) <$> lookupDeps cache key fp lookupProv
      planResult <- case mCached of
        Just plan -> do
          recordHit cache
          mapM_ (dpoOnUpstreamTags depsOps key True) (glpUpstreamTags plan)
          mapM_ (dpoOnCachedTags depsOps src . utKnown) (glpUpstreamTags plan)
          mapM_ (dpoOnUnreadable depsOps key True) (glpUnreadable plan)
          pure (Right plan)
        Nothing -> do
          recordFetch cache
          eDonor <- loadNpmDonor (peObserveTree env) eco locals
          case eDonor of
            Left err -> pure (Left (PlanFailed err))
            Right mDonor ->
              planDepsPackageWithProgressDonor
                depsOps
                progress
                eco
                src
                localPVs
                (lookupArches key)
                mDonor
      case planResult of
        Left err ->
          pure $
            PlanHardFail
              key
              ("runtime-lane plan failed: " <> planErrorMessage err)
        Right lanePlan -> do
          case mCached of
            Nothing -> storeDeps cache key fp mProvFp lanePlan
            Just _ -> pure ()
          ruled <- entryArchitectures env entry locals lanePlan
          assessed <- case ruled of
            Left err -> pure (Left err)
            Right plan ->
              fmap (plan,)
                <$> peObserveTree env (\tree -> assessOverlayContent tree eco key (pePN entry) locals plan)
          case assessed of
            Left err -> pure $ PlanHardFail key err
            Right (plan, (ca, _, _)) -> do
              let missing = missingTargets localPVs plan
                  contentFix =
                    [ pv
                    | pv <- caNeedsWorkPVs ca,
                      not (any (samePV pv) missing)
                    ]
                  forceFull = caForceFullPVs ca
                  onDiskNeed = planNeedsWork localPVs contentFix plan
              refuse <- refuseUnselectedProvider env entry eco src localPVs locals plan onDiskNeed
              case refuse of
                Just failMsg -> pure $ PlanHardFail key failMsg
                Nothing ->
                  if not onDiskNeed
                    then pure $ PlanSoftSkip key "already matches runtime-lane plan"
                    else
                      pure $
                        PlanNeedsWork key $
                          PlannedDeps
                            DepsWork
                              { pdEco = eco,
                                pdSource = src,
                                pdPlan = plan,
                                pdLanePlan = lanePlan,
                                pdLocalPVs = localPVs,
                                pdContentFix = contentFix,
                                pdArchitectureChanges = architectureChanges localPVs ca,
                                pdForceFull = forceFull,
                                pdAssets = localAssets (caAssetsRevs ca),
                                pdRefused = [],
                                pdHypoProvider = Nothing
                              }

-- | Selected overlay provider is needs-work (GitMv local PV < remote latest).
selectedProviderNeedsWork ::
  PlanEnv ->
  FilePath ->
  PackageKey ->
  IO Bool
selectedProviderNeedsWork env overlayRoot provider = do
  eRemote <-
    fetchOverlayProviderLatest
      (peObserveTree env)
      (peFetcher env)
      (peCheckCache env)
      overlayRoot
      provider
  eMetas <-
    if provider == bunBinPackageKey
      then peObserveTree env $ \tree -> discoverBunBinMetas tree overlayRoot
      else pure (Left "no overlay metas")
  pure $ case (eRemote, eMetas) of
    (Right remote, Right metas) ->
      case newestNonLivePv metas of
        Just local -> comparePV local remote == Just LT
        Nothing -> False
    _ -> False

-- | Working plan against hypothetical provider-at-remote ceilings (not stored).
planDepsHypo ::
  PlanEnv ->
  PackageEntry ->
  [Ebuild] ->
  UpdateSource ->
  EcosystemSpec ->
  [EbuildVersion] ->
  IO PackagePlanResult
planDepsHypo env entry locals src eco localPVs =
  case (overlayCeilingProvider (DepsAndAssets eco), dpoOverlayRoot (peDepsPlanOps env)) of
    (Just provider, Just overlayRoot) -> do
      let key = peKey entry
          depsOps = peDepsPlanOps env
          progress = planProgress (peMulti env) (peDepsPlanOps env) key eco
      eRemote <-
        fetchOverlayProviderLatest
          (peObserveTree env)
          (peFetcher env)
          (peCheckCache env)
          overlayRoot
          provider
      eMetas <- peObserveTree env $ \tree -> discoverBunBinMetas tree overlayRoot
      case (eRemote, eMetas) of
        (Right remote, Right metas) -> do
          recordFetch (peCheckCache env)
          let hypoCeil = hypotheticalCeilings metas remote
          hypoResult <-
            planDepsPackageWithCeilingsFor
              depsOps
              progress
              eco
              src
              localPVs
              hypoCeil
              (lookupArches key)
          case hypoResult of
            Left err ->
              pure $
                PlanHardFail
                  key
                  ("runtime-lane plan failed: " <> planErrorMessage err)
            Right hypoLanePlan -> do
              -- Hypothetical-ceiling plans are not stored (check-cache option A).
              fixes <- ruledContentFixes env entry locals src eco hypoLanePlan
              pure $ case fixes of
                Left err -> PlanHardFail key err
                Right (hypoPlan, (contentFix, changes, assets))
                  | not (planNeedsWork localPVs contentFix hypoPlan) ->
                      PlanSoftSkip key "already matches runtime-lane plan"
                  | otherwise ->
                      PlanNeedsWork key $
                        PlannedDeps
                          DepsWork
                            { pdEco = eco,
                              pdSource = src,
                              pdPlan = hypoPlan,
                              pdLanePlan = hypoLanePlan,
                              pdLocalPVs = localPVs,
                              pdContentFix = contentFix,
                              pdArchitectureChanges = changes,
                              pdForceFull = [],
                              pdAssets = assets,
                              pdRefused = [],
                              pdHypoProvider = Just (provider, remote)
                            }
        _ ->
          -- Provider is selected; fall back to on-disk planning if latest/metas fail.
          -- The provider's own GitMv plan will hard-fail and cascade.
          planDepsOnDiskFallback env entry locals src eco localPVs
    _ -> planDepsOnDiskFallback env entry locals src eco localPVs

-- | A planner's versions with their architectures.
entryArchitectures :: PlanEnv -> PackageEntry -> [Ebuild] -> RuntimeLanePlan -> IO (Either Text RuntimeLanePlan)
entryArchitectures env entry =
  withArchitectures (dpoReadEbuildRule (peDepsPlanOps env)) (peKey entry) (pePath entry)

-- | 'entryArchitectures' with what 'contentFixPVs' finds for the result.
ruledContentFixes ::
  PlanEnv ->
  PackageEntry ->
  [Ebuild] ->
  UpdateSource ->
  EcosystemSpec ->
  RuntimeLanePlan ->
  IO (Either Text (RuntimeLanePlan, ([EbuildVersion], [ArchitectureChange], AssetsPlan)))
ruledContentFixes env entry locals src eco lanePlan =
  entryArchitectures env entry locals lanePlan >>= \case
    Left err -> pure (Left err)
    Right plan ->
      fmap (plan,)
        <$> peObserveTree env (\tree -> contentFixPVs tree (peDepsPlanOps env) eco src locals plan)

-- | Highest non-live ebuild body for npm donor-floor planning.
loadNpmDonor ::
  ObserveOverlay ->
  EcosystemSpec ->
  [Ebuild] ->
  IO (Either Text (Maybe Text))
loadNpmDonor observe eco locals =
  case eco of
    NpmEco ->
      observe $ \tree ->
        readNpmDonorBody locals (readEbuild tree)
    Go _ -> pure (Right Nothing)
    Bun -> pure (Right Nothing)
    Cargo {} -> pure (Right Nothing)
    Sbcl -> pure (Right Nothing)
    Uv _ -> pure (Right Nothing)
    Pdm _ -> pure (Right Nothing)

-- | On-disk plan without cache store (hypo-path fallback only).
planDepsOnDiskFallback ::
  PlanEnv ->
  PackageEntry ->
  [Ebuild] ->
  UpdateSource ->
  EcosystemSpec ->
  [EbuildVersion] ->
  IO PackagePlanResult
planDepsOnDiskFallback env entry locals src eco localPVs = do
  let key = peKey entry
      depsOps = peDepsPlanOps env
      progress = planProgress (peMulti env) (peDepsPlanOps env) key eco
  recordFetch (peCheckCache env)
  eDonor <- loadNpmDonor (peObserveTree env) eco locals
  planResult <- case eDonor of
    Left err -> pure (Left (PlanFailed err))
    Right mDonor ->
      planDepsPackageWithProgressDonor
        depsOps
        progress
        eco
        src
        localPVs
        (lookupArches key)
        mDonor
  case planResult of
    Left err ->
      pure $
        PlanHardFail
          key
          ("runtime-lane plan failed: " <> planErrorMessage err)
    Right lanePlan -> do
      fixes <- ruledContentFixes env entry locals src eco lanePlan
      pure $ case fixes of
        Left err -> PlanHardFail key err
        Right (plan, (contentFix, changes, assets))
          | not (planNeedsWork localPVs contentFix plan) ->
              PlanSoftSkip key "already matches runtime-lane plan"
          | otherwise ->
              PlanNeedsWork key $
                PlannedDeps
                  DepsWork
                    { pdEco = eco,
                      pdSource = src,
                      pdPlan = plan,
                      pdLanePlan = lanePlan,
                      pdLocalPVs = localPVs,
                      pdContentFix = contentFix,
                      pdArchitectureChanges = changes,
                      pdForceFull = [],
                      pdAssets = assets,
                      pdRefused = [],
                      pdHypoProvider = Nothing
                    }

-- | When the overlay ceiling provider is not in this selection, refuse on
-- plan-delta or fail-closed if its GitMv latest cannot be fetched.
refuseUnselectedProvider ::
  PlanEnv ->
  PackageEntry ->
  EcosystemSpec ->
  UpdateSource ->
  [EbuildVersion] ->
  [Ebuild] ->
  RuntimeLanePlan ->
  Bool ->
  IO (Maybe Text)
refuseUnselectedProvider env entry eco src localPVs locals onDiskPlan onDiskNeed =
  case overlayCeilingProvider (DepsAndAssets eco) of
    Nothing -> pure Nothing
    Just provider
      | provider `elem` peSelectedKeys env ->
          pure Nothing
      | otherwise ->
          case dpoOverlayRoot (peDepsPlanOps env) of
            Nothing ->
              pure $ Just (overlayFailClosedMessage provider)
            Just overlayRoot -> do
              eRemote <-
                fetchOverlayProviderLatest
                  (peObserveTree env)
                  (peFetcher env)
                  (peCheckCache env)
                  overlayRoot
                  provider
              case eRemote of
                Left _ ->
                  pure $ Just (overlayFailClosedMessage provider)
                Right remote -> do
                  eMetas <- peObserveTree env $ \tree -> discoverBunBinMetas tree overlayRoot
                  case eMetas of
                    Left _ ->
                      pure $ Just (overlayFailClosedMessage provider)
                    Right metas ->
                      case overlayCeilingPlan metas remote of
                        CeilingsUnchanged ->
                          pure Nothing
                        CeilingsChanged hypoCeil -> do
                          let key = peKey entry
                          hypoResult <-
                            planDepsPackageWithCeilingsFor
                              (peDepsPlanOps env)
                              (planProgress (peMulti env) (peDepsPlanOps env) key eco)
                              eco
                              src
                              localPVs
                              hypoCeil
                              (lookupArches key)
                          hypoFix <- case hypoResult of
                            Left err -> pure (Left (planErrorMessage err))
                            Right hypoLanePlan -> ruledContentFixes env entry locals src eco hypoLanePlan
                          pure $ case hypoFix of
                            Left _ -> Just (overlayFailClosedMessage provider)
                            Right (hypoPlan, (contentFix, _, _))
                              | planDeltaHolds
                                  (glpUniquePVs onDiskPlan)
                                  onDiskNeed
                                  (glpUniquePVs hypoPlan)
                                  (planNeedsWork localPVs contentFix hypoPlan) ->
                                  Just (overlayRefuseMessage provider)
                              | otherwise -> Nothing

planProgress :: MultiHandle PackageKey -> DepsPlanOps -> PackageKey -> EcosystemSpec -> PlanProgress
planProgress mh depsOps key eco =
  let ceilLabel = case eco of
        Go _ -> "discovering go ceilings"
        NpmEco -> "discovering nodejs ceilings"
        Bun -> "discovering bun-bin ceilings"
        Cargo {} -> "discovering rust ceilings"
        Sbcl -> "discovering sbcl ceilings"
        Uv _ -> "discovering python slot ceilings"
        Pdm _ -> "discovering python slot ceilings"
      probeLabel = case eco of
        Go _ -> "probing go.mod"
        NpmEco -> "probing engines.node"
        Bun -> "probing engines.bun"
        Cargo {} -> "probing rust-version"
        Sbcl -> "probing sbcl.version"
        Uv _ -> "probing requires-python"
        Pdm _ -> "probing requires-python"
   in PlanProgress
        { ppOnCeilingsStart = do
            mhSteps mh key 3
            mhStatus mh key ceilLabel,
          ppOnCeilingsDone = mhComplete mh key ceilLabel,
          ppOnListStart = mhStatus mh key "listing versions",
          ppOnListDone = \_n -> mhComplete mh key "listing versions",
          ppOnProbeStart = mhStatus mh key probeLabel,
          ppOnProbeDone = mhComplete mh key probeLabel,
          ppOnRequirement = \_ _ -> pure (),
          ppOnUpstreamTags = dpoOnUpstreamTags depsOps key False,
          ppOnUnreadable = dpoOnUnreadable depsOps key False
        }

------------------------------------------------------------------------
-- Classify reuse vs full
------------------------------------------------------------------------

-- | One heavy PV unit after release probe classification.
data ClassifiedPvUnit = ClassifiedPvUnit
  { cpuKey :: PackageKey,
    cpuPN :: Text,
    cpuPV :: EbuildVersion,
    cpuEco :: EcosystemSpec,
    cpuClass :: MaterializeClass,
    -- | Baseline compressed size for temp estimate (reuse size or full Manifest/floor).
    cpuTempBaseline :: Maybe Integer,
    -- | Upstream distfile bytes the manifest run is expected to fetch
    -- (scaled, without the gate's margin).
    cpuDistFetch :: Integer,
    -- | Fallbacks the fetch estimate used.
    cpuFetchWarnings :: [Text]
  }
  deriving (Eq, Show)

data ClassifyPackageResult
  = ClassifyOk PackageKey [ClassifiedPvUnit]
  | -- | Probe/API error — hard-fail package; exclude from gate units.
    ClassifyHardFail PackageKey Text
  deriving (Eq, Show)

classifyNeedsWorkPackages ::
  ReleaseOps ->
  Text ->
  Text ->
  FilePath ->
  FilePath ->
  [PackagePlanResult] ->
  IO [ClassifyPackageResult]
classifyNeedsWorkPackages releaseOps owner repo overlayRoot distDir results =
  mapM (classifyOne releaseOps owner repo overlayRoot distDir) needs
  where
    needs = [r | r@PlanNeedsWork {} <- results]

classifyOne ::
  ReleaseOps ->
  Text ->
  Text ->
  FilePath ->
  FilePath ->
  PackagePlanResult ->
  IO ClassifyPackageResult
classifyOne releaseOps owner repo overlayRoot distDir = \case
  PlanNeedsWork key (PlannedGitMv {}) ->
    -- GitMv is not release-classified; pure dist estimate is applied later.
    pure (ClassifyOk key [])
  PlanNeedsWork key (PlannedChannels {}) -> pure (ClassifyOk key [])
  PlanNeedsWork key (PlannedDeps work) ->
    case splitPackageKey key of
      Just (_cat, pn) ->
        classifyPackageUnits
          releaseOps
          owner
          repo
          overlayRoot
          distDir
          key
          pn
          work
      Nothing ->
        pure $
          ClassifyHardFail key "invalid package key"
  other -> pure (ClassifyOk (planResultKey other) [])

classifyPackageUnits ::
  ReleaseOps ->
  Text ->
  Text ->
  FilePath ->
  FilePath ->
  PackageKey ->
  Text ->
  DepsWork ->
  IO ClassifyPackageResult
classifyPackageUnits
  releaseOps
  owner
  repo
  overlayRoot
  distDir
  key
  pn
  DepsWork {pdEco = eco, pdPlan = plan, pdLocalPVs = localPVs, pdContentFix = contentFix, pdForceFull = forceFull, pdAssets = assets} = do
    let needPVs = missingTargets localPVs plan <> contentFix
        pkgDir = case splitPackageKey key of
          Just (cat, p) -> overlayRoot </> T.unpack cat </> T.unpack p
          Nothing -> overlayRoot
    if null needPVs
      then pure (ClassifyOk key []) -- prune-only: no heavy unit
      else do
        mMan <- readManifestMaybe pkgDir
        let fetchFor = manifestFetchForPv (assetsDownloadPrefix owner repo) overlayRoot distDir key mMan localPVs (aplRebuild assets)
        classified <- mapM (classifyPv releaseOps owner repo eco key pn mMan forceFull assets fetchFor) needPVs
        pure $ case sequence classified of
          Left err -> ClassifyHardFail key err
          Right units -> ClassifyOk key units

classifyPv ::
  ReleaseOps ->
  Text ->
  Text ->
  EcosystemSpec ->
  PackageKey ->
  Text ->
  Maybe Text ->
  [EbuildVersion] ->
  AssetsPlan ->
  (EbuildVersion -> IO FetchEstimate) ->
  EbuildVersion ->
  IO (Either Text ClassifiedPvUnit)
classifyPv releaseOps owner repo eco key pn mMan forceFull assetsPlan fetchFor pv = do
  let assetPv = assetVersion assetsPlan pv
      assetNames = map T.pack (requiredAssetBasenames key eco pn assetPv)
      tag = releaseTag pn assetPv
      fullCls = materializeClassFullFor key eco
      forced = any (samePV pv) forceFull
  eres <- roGetReleaseByTag releaseOps owner repo tag
  case eres of
    Left err -> pure (Left ("release asset lookup failed: " <> err))
    Right Nothing -> do
      fetch <- fetchFor pv
      pure . Right $ withFetch fetch (fullUnit key pn pv eco fullCls mMan)
    Right (Just info) ->
      let assets = mapMaybe (findAssetByName info) assetNames
          complete = length assets == length assetNames
       in if not complete || forced
            then pure (Left (existingReleaseConflictMsg owner repo tag))
            else do
              let baseline = reuseBaseline assets mMan assetNames
              fetch <- fetchFor pv
              pure . Right . withFetch fetch $
                ClassifiedPvUnit
                  { cpuKey = key,
                    cpuPN = pn,
                    cpuPV = pv,
                    cpuEco = eco,
                    cpuClass = ReusePath,
                    cpuTempBaseline = Just baseline,
                    cpuDistFetch = 0,
                    cpuFetchWarnings = []
                  }

withFetch :: FetchEstimate -> ClassifiedPvUnit -> ClassifiedPvUnit
withFetch est unit =
  unit
    { cpuDistFetch = feBytes est,
      cpuFetchWarnings = maybe [] (\why -> ["manifest fetch estimate for " <> unPackageKey (cpuKey unit) <> " used a fallback: " <> why]) (feFallback est)
    }

-- | What @ebuild … manifest@ will fetch into the manager distfiles for one
-- target PV: the upstream files of the newest local PV's md5-cache @SRC_URI@,
-- sized by the Manifest, with names already present counted as zero.
manifestFetchForPv ::
  Text ->
  FilePath ->
  FilePath ->
  PackageKey ->
  Maybe Text ->
  [EbuildVersion] ->
  -- | Files already present are downloaded again (@rebuild@).
  Bool ->
  EbuildVersion ->
  IO FetchEstimate
manifestFetchForPv assetsPrefix overlayRoot distDir key mMan localPVs refetch target = do
  let entries = maybe [] parseManifestDistEntries mMan
  files <- case (newestPV localPVs, splitPackageKey key) of
    (Just newest, Just (cat, pn)) -> do
      let cacheFile = overlayRoot </> "metadata" </> "md5-cache" </> T.unpack cat </> T.unpack (pn <> "-" <> renderPV newest)
      fmap (manifestFetchFiles assetsPrefix (renderPVNoRev newest) (renderPVNoRev target)) <$> readMd5CacheSrcUri cacheFile
    _ -> pure Nothing
  checked <- traverse (traverse (\f -> (f,) . (&& not refetch) <$> doesFileExist (distDir </> T.unpack (ffNew f)))) files
  pure (estimateManifestFetch entries checked)

-- | The newest local PV by numeric components; incomparable versions never win.
newestPV :: [EbuildVersion] -> Maybe EbuildVersion
newestPV = \case
  [] -> Nothing
  (v : vs) -> Just (foldl' (\best c -> if comparePV c best == Just GT then c else best) v vs)

existingReleaseConflictMsg :: Text -> Text -> Text -> Text
existingReleaseConflictMsg owner repo tag =
  "existing release "
    <> owner
    <> "/"
    <> repo
    <> " "
    <> tag
    <> " cannot be reused or fully published; remove or repair that release \
       \externally before retrying"

-- | Sum per-basename API size, else exact Manifest size, else reuse floor.
reuseBaseline :: [ReleaseAsset] -> Maybe Text -> [Text] -> Integer
reuseBaseline assets mMan names =
  sum (map one names)
  where
    one name =
      case [s | a <- assets, raName a == name, Just s <- [raSize a], s > 0] of
        (s : _) -> s
        [] ->
          case mMan of
            Just man -> fromMaybe floorReuseTemp (exactDistSize man (T.unpack name))
            Nothing -> floorReuseTemp

fullUnit ::
  PackageKey ->
  Text ->
  EbuildVersion ->
  EcosystemSpec ->
  MaterializeClass ->
  Maybe Text ->
  ClassifiedPvUnit
fullUnit key pn pv eco fullCls mMan =
  let mBase = mMan >>= (`lookupManifestBaselineForClass` fullCls)
   in ClassifiedPvUnit
        { cpuKey = key,
          cpuPN = pn,
          cpuPV = pv,
          cpuEco = eco,
          cpuClass = fullCls,
          cpuTempBaseline = mBase,
          cpuDistFetch = 0,
          cpuFetchWarnings = []
        }

------------------------------------------------------------------------
-- Pure disk unit builders
------------------------------------------------------------------------

-- | Per-PV estimated needs before package-level max collapse.
data PvDiskEstimate = PvDiskEstimate
  { pveClass :: MaterializeClass,
    pveTempNeed :: Integer,
    pveDistNeed :: Integer,
    pveDistFetch :: Integer,
    pveWarnings :: [Text]
  }
  deriving (Eq, Show)

estimateReuseTempNeed :: Maybe Integer -> Integer
estimateReuseTempNeed = estimateNeedBytes ReusePath

estimateFullTempNeed :: EcosystemSpec -> Maybe Integer -> Integer
estimateFullTempNeed eco = estimateNeedBytes (materializeClassFull eco)

-- | Collapse sequential multi-PV estimates into one concurrent unit (max needs).
buildUnitPlanFromPvEstimates ::
  PackageKey ->
  [PvDiskEstimate] ->
  Maybe UnitDiskPlan
buildUnitPlanFromPvEstimates _ [] = Nothing
buildUnitPlanFromPvEstimates key estimates@(e0 : _) =
  let tempNeed = maximum (map pveTempNeed estimates)
      distNeed = maximum (map pveDistNeed estimates)
      distFetch = maximum (map pveDistFetch estimates)
      cls =
        case [pveClass e | e <- estimates, pveTempNeed e == tempNeed] of
          (c : _) -> c
          [] -> pveClass e0
   in if tempNeed <= 0 && distNeed <= 0
        then Nothing
        else
          Just
            UnitDiskPlan
              { udpKey = key,
                udpClass = cls,
                udpTempNeed = tempNeed,
                udpDistNeed = distNeed,
                udpDistFetch = distFetch,
                udpWarnings = nubOrd (concatMap pveWarnings estimates)
              }

-- | Pure: classified PV units → package-level @[UnitDiskPlan]@ (max-PV, omit empty).
buildUnitPlansFromClassified :: [ClassifiedPvUnit] -> [UnitDiskPlan]
buildUnitPlansFromClassified units =
  let byKey = foldl' insert [] units
   in mapMaybe (\(k, us) -> buildUnitPlanFromPvEstimates k (map toEst us)) byKey
  where
    insert acc u =
      case lookup (cpuKey u) acc of
        Nothing -> (cpuKey u, [u]) : acc
        Just us ->
          (cpuKey u, u : us) : filter ((/= cpuKey u) . fst) acc
    toEst u =
      PvDiskEstimate
        { pveClass = cpuClass u,
          pveTempNeed = estimateNeedBytes (cpuClass u) (cpuTempBaseline u),
          -- One margin per unit on the distfiles side; admission reserves
          -- the fetch without it.
          pveDistNeed = cpuDistFetch u + safetyMarginBytes,
          pveDistFetch = cpuDistFetch u,
          pveWarnings = cpuFetchWarnings u
        }

-- | Combine classify results + GitMv dist plans into gate units.
unitPlansFromClassifyResults ::
  [ClassifyPackageResult] ->
  [UnitDiskPlan] ->
  [UnitDiskPlan]
unitPlansFromClassifyResults classifyResults gitMvUnits =
  let fromClassified =
        buildUnitPlansFromClassified
          [ u
          | ClassifyOk _ us <- classifyResults,
            u <- us
          ]
   in fromClassified <> gitMvUnits
