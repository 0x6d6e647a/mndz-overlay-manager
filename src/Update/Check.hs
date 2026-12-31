{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

module Update.Check
  ( groupNewest,
    groupByPackage,
    PackageEntry (..),
    checkOverlayWithDepsPlan,
    checkPackage,
    unreadableReport,
    findLeftovers,
    checkPackageDeps,
    ChannelCheck (..),
    ChannelWork (..),
    channelWork,
    checkChannels,
    readKeepPVs,
    contentFixPVs,
    architectureChanges,
    RenameWork (..),
    checkRename,
    CheckError (..),
    checkErrorMessage,
    LatestCheck (..),
    checkLatest,
    waitingNote,
    aheadNote,
    assessOverlayContent,
    productionFetcherWithLatch,
    LiveGitHubMode (..),
    needsLiveGitHubApi,
    finishOutdatedReports,
    statusFromCompare,
    renderPVNoRev,
    selectCanonicalSamePV,
    selectHighestNonLive,
    InventoryFile (..),
    inventoryFromEbuild,
    ContentAssessment (..),
    PresentPvOutcome (..),
    requiredAssetBasenames,
  )
where

import CLI.Jobs (mapConcurrentlyKind)
import CLI.Progress (MultiHandle (..), mhStatus)
import Control.Monad.Trans.Except (ExceptT (..), except, runExceptT, throwE)
import Data.Bifunctor (first)
import Data.Functor ((<&>))
import Data.List (sortBy, sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing, maybeToList)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Traversable (for)
import Overlay.Discovery (UnreadablePackage (..), unreadableName)
import Overlay.Types (Ebuild (..))
import Overlay.Version (EbuildVersion (..), comparePV, parseEbuildVersion, prettyVersion, renderPVNoRev, samePV)
import System.Directory (doesDirectoryExist, doesFileExist)
import System.FilePath (takeDirectory, (</>))
import Update.Adequacy
  ( ContentAssessment (..),
    PlannedPvFacts (..),
    PresentPvOutcome (..),
    assessPlannedFacts,
    lookupDirectTagFloor,
    plannedRuntimeReq,
    requiredAssetBasenames,
  )
import Update.Architectures (EbuildArchitectures)
import Update.Architectures.Plan (ListedArchitectures (..), ReadEbuildRule, listedArchitectures, withArchitectures)
import Update.Assets.Layout (AssetsPlan, localAssets)
import Update.AtomClosure (committedKeepPVs, keepPVsForProvider)
import Update.Channels
  ( ChannelLine (..),
    ChannelPlan (..),
    ChannelTarget (..),
    ChannelUnit (..),
    channelAheadWarning,
    channelLabelText,
    channelRemovals,
    newestLocalFirst,
    planChannels,
    presentVersions,
  )
import Update.CheckCache
  ( CheckCacheHandle,
    cachedDepsPlanUsable,
    computeChannelsFingerprint,
    computeFingerprint,
    computeFingerprintFromDir,
    latestUpstream,
    lookupChannelTargets,
    lookupDeps,
    lookupLatest,
    recordFetch,
    recordHit,
    storeChannelTargets,
    storeDeps,
  )
import Update.Deps.Plan
  ( DepsPlanOps (..),
    planDepsPackageWithCeilingsFor,
    planDepsPackageWithProgressDonor,
    readNpmDonorBody,
  )
import Update.EbuildEdit (defaultAssetsHost, nextRevisionVersion, writeVersionForPlannedPV)
import Update.EbuildSelection
  ( InventoryFile (..),
    inventoryFromEbuild,
    selectCanonicalSamePV,
    selectHighestNonLive,
  )
import Update.EbuildText (ebuildRustMinVer, inEbuild)
import Update.Git (isGitWorkTree)
import Update.GitHub
  ( GitHubLatch,
    fetchGitHubWithHttpLbsOn,
    formatGitHubHttpError,
    gitHubAbortLog,
    githubLatchAbortedMessage,
    peekGitHubLatch,
  )
import Update.Go.Lanes
  ( GapLine (..),
    PlannedEbuild (..),
    RuntimeLanePlan (..),
    buildGapLines,
    extrasToDelete,
    lookupUvRawTag,
    missingTargets,
    planErrorMessage,
    planNeedsWork,
  )
import Update.Go.Plan
  ( PlanProgress (..),
    localNonLivePVs,
  )
import Update.Hardcoded (isAccountPackage, lookupArches, lookupPolicy)
import Update.Http (HttpLbs, fetchAptIndexWithHttp, fetchHttpJsonWithHttp, fetchHttpWithHttp)
import Update.Leftovers (ascendingPVs, beyondKeep, hasLeftoverRule, newestOfSeveral)
import Update.Npm (fetchNpmWithHttp)
import Update.OverlayTree (InTree, ObserveOverlay, orUnreadable, readEbuild, readEbuildEither, withNewTreeLock)
import Update.OverlayWaves
  ( OverlayCeilingPlan (..),
    computeOverlayProviderFingerprint,
    fetchOverlayProviderLatest,
    newestNonLivePv,
    overlayCeilingPlan,
    overlayCeilingProvider,
    overlayFailClosedMessage,
    overlayRefuseMessage,
    planDeltaHolds,
  )
import Update.Process (productionCommandRunner)
import Update.Resolve (resolveSource)
import Update.Runtime.Ceilings
  ( RuntimeCeilings,
    RuntimeEbuildMeta,
    discoverBunBinMetas,
  )
import Update.Types
  ( ArchitectureChange (..),
    EcosystemSpec (..),
    Fetched (..),
    Fetcher,
    OutdatedLine (..),
    PackageKey (..),
    PackagePolicy (..),
    ReleaseChannel (..),
    UpdateReport (..),
    UpdateSource (..),
    UpdateStatus (..),
    UpdateTechnique (..),
    fetched,
    mkPackageKey,
    packageKeyText,
    reportFailure,
    splitPackageKey,
  )
import Update.UpstreamTag (UpstreamTags (..))

-- | One package's newest local ebuild used for checks / apply entry.
data PackageEntry = PackageEntry
  { peKey :: PackageKey,
    pePN :: Text,
    peLocal :: EbuildVersion,
    pePath :: FilePath
  }
  deriving (Eq, Show)

-- | Group ebuilds by category/package; keep newest PV (revision as tiebreak).
groupNewest :: [Ebuild] -> [PackageEntry]
groupNewest ebuilds =
  Map.elems $ foldl' insert Map.empty ebuilds
  where
    insert acc e =
      let key = mkPackageKey (ebuildCategory e) (ebuildPackage e)
          local = parseEbuildVersion (ebuildVersion e)
          entry =
            PackageEntry
              { peKey = key,
                pePN = ebuildPackage e,
                peLocal = local,
                pePath = ebuildPath e
              }
       in Map.insertWith preferNewer key entry acc

    preferNewer new old =
      case compareForNewest (peLocal new) (peLocal old) of
        GT -> new
        LT -> old
        EQ ->
          case (peLocal new, peLocal old) of
            (Numeric _ (Just r1), Numeric _ (Just r2))
              | r1 > r2 -> new
              | otherwise -> old
            (Numeric _ (Just _), Numeric _ Nothing) -> new
            _ -> old

-- | All ebuilds grouped by package key.
groupByPackage :: [Ebuild] -> Map.Map PackageKey [Ebuild]
groupByPackage =
  foldl' insert Map.empty
  where
    insert acc e =
      let key = mkPackageKey (ebuildCategory e) (ebuildPackage e)
       in Map.insertWith (<>) key [e] acc

compareForNewest :: EbuildVersion -> EbuildVersion -> Ordering
compareForNewest a b =
  case comparePV a b of
    Just o -> o
    Nothing -> compare (show a) (show b)

checkOverlayWithDepsPlan ::
  Int ->
  MultiHandle PackageKey ->
  Fetcher ->
  DepsPlanOps ->
  CheckCacheHandle ->
  [Ebuild] ->
  IO [UpdateReport]
checkOverlayWithDepsPlan netJobs mh fetch depsOps cache ebuilds = do
  let entries = sortOn (packageKeyText . peKey) (groupNewest ebuilds)
      byPkg = groupByPackage ebuilds
      checkSet = Set.fromList (map peKey entries)
  mapConcurrentlyKind "net" (mhMetrics mh) netJobs (checkOne mh fetch depsOps cache byPkg checkSet) entries

checkOne ::
  MultiHandle PackageKey ->
  Fetcher ->
  DepsPlanOps ->
  CheckCacheHandle ->
  Map.Map PackageKey [Ebuild] ->
  Set.Set PackageKey ->
  PackageEntry ->
  IO UpdateReport
checkOne mh fetch depsOps cache byPkg checkSet entry = do
  let key = peKey entry
  mhStart mh key
  let locals = Map.findWithDefault [] key byPkg
  report <- orUnreadable (mkReport key . FetchError) $ case lookupPolicy key of
    _
      | isAccountPackage key ->
          pure (mkReport key (SkippedUnsupported "account package"))
    Just PackagePolicy {policyTechnique = Unsupported reason} ->
      pure (mkReport key (SkippedUnsupported reason))
    Just (PackagePolicy src (DepsAndAssets eco) _ _) ->
      checkPackageDeps mh fetch depsOps cache entry locals src eco checkSet
    Just PackagePolicy {policyTechnique = GitMvAndManifest, policyChannels = chans@(_ : _)} -> do
      mhStatus mh key "fetching"
      reportFromChannelCheck key
        <$> checkChannels withNewTreeLock (dpoReadEbuildRule depsOps) fetch (dpoOverlayRoot depsOps) cache entry locals chans
    _ -> do
      mhStatus mh key "fetching"
      report <- checkPackage (dpoReadEbuildRule depsOps) fetch cache entry locals
      reportWithLeftovers report <$> findLeftovers (dpoOverlayRoot depsOps) key locals
  case reportStatus report of
    _ | Just err <- reportFailure report -> mhFail mh key err
    Outdated _ -> mhSuccess mh key
    Ok _
      | null (reportWarnings report) -> mhSuccess mh key
      | Just policy <- lookupPolicy key, not (null (policyChannels policy)) -> mhFail mh key "ahead of upstream"
      | otherwise -> mhSkip mh key "waiting for an architecture"
    Ahead _ _ -> mhFail mh key "ahead of upstream"
    Unconfigured -> mhFail mh key "unconfigured"
    SkippedUnsupported _ -> mhSkip mh key "unsupported"
    FetchError err -> mhFail mh key err
  pure report

-- | The report of a package whose directory cannot be read.
unreadableReport :: UnreadablePackage -> UpdateReport
unreadableReport u = mkReport (PackageKey (unreadableName u)) (FetchError (upReason u))

-- | The versions of a package that the last step of @update@ would remove,
-- oldest first. The keep-set is read only when there is more than one
-- version: that read takes in every ebuild of the overlay.
findLeftovers :: Maybe FilePath -> PackageKey -> [Ebuild] -> IO (Either Text [EbuildVersion])
findLeftovers overlayRoot key ebuilds
  | not (any hasLeftoverRule (lookupPolicy key)) = pure (Right [])
  | otherwise = case newestOfSeveral locals of
      Left err -> pure (Left err)
      Right Nothing -> pure (Right [])
      Right (Just newest) ->
        fmap (\keep -> ascendingPVs (beyondKeep [newest] keep locals))
          <$> readKeepPVs overlayRoot key [newest]
  where
    locals = localNonLivePVs ebuilds

-- | Add the leftovers, or the reason they are unknown, to a report.
reportWithLeftovers :: UpdateReport -> Either Text [EbuildVersion] -> UpdateReport
reportWithLeftovers report = \case
  Right leftovers -> report {reportLeftovers = leftovers}
  Left err
    | Ok _ <- reportStatus report -> report {reportStatus = FetchError err}
    | otherwise -> report {reportPartialFailure = Just err}

-- | The ebuild that @update@ writes for a renamed package.
data RenameWork = RenameWork
  { -- | With its revision.
    rwTarget :: EbuildVersion,
    rwArchitectures :: EbuildArchitectures,
    -- | For the next revision of the version that the overlay has.
    rwChange :: Maybe ArchitectureChange,
    -- | An architecture already has a newer version.
    rwWaits :: Bool
  }
  deriving (Eq, Show)

-- | What a renamed package needs when upstream has this version. 'Nothing'
-- when the overlay has it as it should be, has a newer one, or cannot tell.
checkRename :: ReadEbuildRule -> PackageEntry -> Fetched -> IO (Either Text (Maybe RenameWork))
checkRename readRule entry remote = case comparePV local (ftVersion remote) of
  Just LT -> fmap (Just . rename (ftVersion remote) Nothing) <$> listedInEbuild readRule key (pePath entry)
  Just EQ -> fmap (\listed -> (\change -> rename (acTo change) (Just change) listed) <$> listedChange local listed) <$> listedInEbuild readRule key (pePath entry)
  _ -> pure (Right Nothing)
  where
    key = peKey entry
    local = peLocal entry
    rename target change listed = RenameWork target (laWanted listed) change (not (null (ftWaiting remote)))

-- | What the ebuild of a renamed package has to say about its architectures.
listedInEbuild :: ReadEbuildRule -> PackageKey -> FilePath -> IO (Either Text ListedArchitectures)
listedInEbuild readRule key path =
  withNewTreeLock (`readEbuildEither` path) >>= \case
    Left err -> pure (Left err)
    Right content -> listedArchitectures readRule key (lookupArches key) path content

-- | The next revision of a version, when its architectures change.
listedChange :: EbuildVersion -> ListedArchitectures -> Maybe ArchitectureChange
listedChange local listed
  | T.null (laChanges listed) = Nothing
  | otherwise = Just (ArchitectureChange local (nextRevisionVersion local) (laChanges listed))

-- | Why a check has no answer.
data CheckError
  = -- | Upstream did not give a version.
    FetchFailed Text
  | -- | The overlay's ebuilds cannot follow upstream.
    CheckFailed Text
  deriving (Eq, Show)

checkErrorReason :: CheckError -> Text
checkErrorReason = \case
  FetchFailed err -> err
  CheckFailed err -> err

-- | As @update@ words it.
checkErrorMessage :: CheckError -> Text
checkErrorMessage = \case
  FetchFailed err -> "fetch failed: " <> err
  CheckFailed err -> err

-- | What the check of a package with one latest version found.
data LatestCheck
  = LatestUnconfigured
  | LatestUnfetched CheckError
  | -- | The version, and what the package needs.
    LatestChecked Fetched (Either CheckError (Maybe RenameWork))

-- | Resolve, fetch, and compare one package (latest-only path).
checkLatest ::
  ReadEbuildRule ->
  Fetcher ->
  CheckCacheHandle ->
  PackageEntry ->
  [Ebuild] ->
  IO LatestCheck
checkLatest readRule fetch cache entry locals =
  case resolveSource key of
    Nothing -> pure LatestUnconfigured
    Just src -> do
      let ebuilds = if null locals then syntheticLocals entry else locals
      fp <- withNewTreeLock $ \tree -> computeFingerprint tree src ebuilds
      latestUpstream fetch cache key fp src >>= \case
        Left err -> pure (LatestUnfetched (FetchFailed err))
        Right remote -> LatestChecked remote . first CheckFailed <$> checkRename readRule entry remote
  where
    key = peKey entry

-- | 'checkLatest' as @outdated@ reports it.
checkPackage ::
  ReadEbuildRule ->
  Fetcher ->
  CheckCacheHandle ->
  PackageEntry ->
  [Ebuild] ->
  IO UpdateReport
checkPackage readRule fetch cache entry locals =
  checkLatest readRule fetch cache entry locals <&> \case
    LatestUnconfigured -> mkReport key Unconfigured
    LatestUnfetched err -> mkReport key (FetchError (checkErrorReason err))
    LatestChecked remote work ->
      let status = case work of
            Left err -> FetchError (checkErrorReason err)
            Right (Just RenameWork {rwChange = Just change}) -> Outdated [OutdatedArchitectures change]
            Right _ -> statusFromCompare (peLocal entry) (ftVersion remote)
       in (mkReport key status) {reportWarnings = maybe [] pure (waitingNote remote)}
  where
    key = peKey entry

-- | Why a package does not get the newest version that an architecture has.
waitingNote :: Fetched -> Maybe Text
waitingNote remote
  | null (ftWaiting remote) = Nothing
  | otherwise =
      Just $
        "using "
          <> prettyVersion (ftVersion remote)
          <> " until every architecture has a newer version ("
          <> T.intercalate ", " [arch <> " " <> prettyVersion newest | (arch, newest) <- ftWaiting remote]
          <> ")"

-- | Why @update@ skips a package that is newer than upstream's latest version.
aheadNote :: EbuildVersion -> EbuildVersion -> Text
aheadNote local upstream =
  "local version is ahead of upstream (" <> prettyVersion local <> " > " <> prettyVersion upstream <> ")"

-- | A channel package's fetched targets, plan and removal versions.
data ChannelCheck = ChannelCheck
  { chkTargets :: [ChannelTarget],
    chkPlan :: ChannelPlan,
    -- | New versions in policy order, then new revisions.
    chkUnits :: [ChannelUnit],
    -- | Extras the overlay keep-set does not hold, ascending.
    chkRemovals :: [EbuildVersion],
    -- | The keep-set could not be read; no removal is listed.
    chkKeepError :: Maybe Text
  }

-- | What @update@ makes of a channel check.
data ChannelWork
  = ChannelsCurrent
  | -- | Nothing else to do and the keep-set could not be read.
    ChannelsKeepFailed Text
  | -- | A unit or a removal.
    ChannelsNeedWork
  deriving (Eq, Show)

channelWork :: ChannelCheck -> ChannelWork
channelWork chk
  | not (null (chkUnits chk)) || not (null (chkRemovals chk)) = ChannelsNeedWork
  | Just err <- chkKeepError chk = ChannelsKeepFailed err
  | otherwise = ChannelsCurrent

-- | Fetch (or reuse from the check cache) every channel's target and plan
-- the package. A failed channel fails the whole package; nothing is
-- stored then.
checkChannels ::
  ObserveOverlay ->
  ReadEbuildRule ->
  Fetcher ->
  -- | Overlay root for the keep-set read.
  Maybe FilePath ->
  CheckCacheHandle ->
  PackageEntry ->
  [Ebuild] ->
  [ReleaseChannel] ->
  IO (Either CheckError ChannelCheck)
checkChannels observe readRule fetch mOverlayRoot cache entry locals chans = do
  let key = peKey entry
      ebuilds = if null locals then syntheticLocals entry else locals
  fp <- observe $ \tree -> computeChannelsFingerprint tree chans ebuilds
  mCached <- lookupChannelTargets cache key fp
  eTargets <- case mCached of
    Just pvs
      | map fst pvs == map rcLabel chans -> do
          recordHit cache
          pure (Right [ChannelTarget lab pv | (lab, pv) <- pvs])
    _ -> do
      recordFetch cache
      results <- mapM fetchOne chans
      case sequence results of
        Left err -> pure (Left err)
        Right ts -> do
          storeChannelTargets cache key fp [(ctLabel t, ctTarget t) | t <- ts]
          pure (Right ts)
  case eTargets of
    Left err -> pure (Left (FetchFailed err))
    Right ts ->
      case planChannels ts (localNonLivePVs ebuilds) of
        Left err -> pure (Left (CheckFailed err))
        Right plan ->
          channelUnits readRule key ebuilds plan >>= \case
            Left err -> pure (Left (CheckFailed err))
            Right units
              | null (cpExtras plan) -> pure (Right (ChannelCheck ts plan units [] Nothing))
              | otherwise -> do
                  eKeep <- readKeepPVs mOverlayRoot key (cpPlanned plan)
                  pure . Right $ case eKeep of
                    Left err -> ChannelCheck ts plan units [] (Just err)
                    Right keep -> ChannelCheck ts plan units (channelRemovals plan keep) Nothing
  where
    fetchOne c = do
      r <- fetch (rcSource c)
      pure $ case r of
        Left err -> Left (rcLabel c <> " channel: " <> err)
        Right found -> Right (ChannelTarget (rcLabel c) (ftVersion found))

-- | A unit for each channel line, whose ebuild is made from the newest local
-- one, and for each planned version whose architectures change.
channelUnits :: ReadEbuildRule -> PackageKey -> [Ebuild] -> ChannelPlan -> IO (Either Text [ChannelUnit])
channelUnits readRule key ebuilds plan = runExceptT $ do
  newest <- except (selectHighestNonLive inventory)
  versions <- case (cpLines plan, newest) of
    ([], _) -> pure []
    (lines_, Just template) -> do
      listed <- listedIn template
      pure [ChannelVersion line (laWanted listed) | line <- lines_]
    (_, Nothing) -> throwE "no non-live ebuild to copy"
  revisions <- for [file | pv <- presentVersions plan (map invVersion inventory), file <- inventory, invVersion file == pv] $ \file -> do
    listed <- listedIn file
    pure [ChannelRevision change (laWanted listed) | change <- maybeToList (listedChange (invVersion file) listed)]
  pure (versions <> concat revisions)
  where
    inventory = map inventoryFromEbuild ebuilds
    listedIn = ExceptT . listedInEbuild readRule key . invPath

-- | Labelled lines, then removal lines; one warning per ahead channel.
reportFromChannelCheck :: PackageKey -> Either CheckError ChannelCheck -> UpdateReport
reportFromChannelCheck key = \case
  Left err -> mkReport key (FetchError (checkErrorReason err))
  Right chk ->
    let plan = chkPlan chk
        gaps =
          [ case unit of
              ChannelVersion line _ ->
                OutdatedLine
                  { olFrom = clFrom line,
                    olTo = clTo line,
                    olLabel = Just (channelLabelText (clLabel line)),
                    olAssetsReusable = False
                  }
              ChannelRevision change _ -> OutdatedArchitectures change
          | unit <- chkUnits chk
          ]
        lines_ = gaps <> map OutdatedRemoval (chkRemovals chk)
        warnings = map channelAheadWarning (cpAhead plan)
        newest = case cpServing plan of
          (_, pv) : _ -> pv
          [] -> Raw ""
     in case (lines_, chkKeepError chk) of
          ([], Just err) -> mkReport key (FetchError err)
          ([], Nothing) -> (mkReport key (Ok newest)) {reportWarnings = warnings}
          (ls, mErr) ->
            (mkReport key (Outdated ls)) {reportWarnings = warnings, reportPartialFailure = mErr}

-- | Runtime-lane outdated check for DepsAndAssets packages.
-- @checkSet@ is this @outdated@ invocation's package keys. A ceiling
-- provider omitted from the set is the left-out refuse case.
checkPackageDeps ::
  MultiHandle PackageKey ->
  Fetcher ->
  DepsPlanOps ->
  CheckCacheHandle ->
  PackageEntry ->
  [Ebuild] ->
  UpdateSource ->
  EcosystemSpec ->
  Set.Set PackageKey ->
  IO UpdateReport
checkPackageDeps mh fetch depsOps cache entry locals src eco checkSet = do
  let key = peKey entry
      progress = depsPlanProgress depsOps mh key eco
      localPVs = localNonLivePVs locals
      tech = DepsAndAssets eco
  fp <- withNewTreeLock $ \tree -> computeFingerprint tree src locals
  mProvFp <-
    case dpoOverlayRoot depsOps of
      Just overlayRoot ->
        withNewTreeLock $ \tree ->
          computeOverlayProviderFingerprint tree overlayRoot tech
      Nothing -> pure Nothing
  mCached <-
    case (overlayCeilingProvider tech, mProvFp) of
      (Just _, Nothing) -> pure Nothing
      (Just _, Just pfp) -> lookupDeps cache key fp (Just pfp)
      (Nothing, _) -> lookupDeps cache key fp Nothing
  case mCached of
    Just plan
      | cachedDepsPlanUsable eco src plan -> do
          recordHit cache
          mapM_ (dpoOnUpstreamTags depsOps key True) (glpUpstreamTags plan)
          mapM_ (dpoOnCachedTags depsOps src . utKnown) (glpUpstreamTags plan)
          mapM_ (dpoOnUnreadable depsOps key True) (glpUnreadable plan)
          reportFromDepsPlan mh fetch depsOps cache eco src entry locals localPVs plan checkSet
    _ -> do
      recordFetch cache
      eDonor <- npmDonorBody eco locals
      case eDonor of
        Left err ->
          pure (mkReport key (FetchError err))
        Right mDonor -> do
          planResult <-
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
              pure (mkReport key (FetchError (planErrorMessage err)))
            Right plan -> do
              storeDeps cache key fp mProvFp plan
              reportFromDepsPlan mh fetch depsOps cache eco src entry locals localPVs plan checkSet

-- | Donor ebuild body for npm planning. Other ecosystems skip the read.
npmDonorBody :: EcosystemSpec -> [Ebuild] -> IO (Either Text (Maybe Text))
npmDonorBody eco locals =
  case eco of
    NpmEco ->
      withNewTreeLock $ \tree ->
        readNpmDonorBody locals (readEbuild tree)
    Go _ -> pure (Right Nothing)
    Bun -> pure (Right Nothing)
    Cargo {} -> pure (Right Nothing)
    Sbcl -> pure (Right Nothing)
    Uv _ -> pure (Right Nothing)
    Pdm _ -> pure (Right Nothing)

reportFromDepsPlan ::
  MultiHandle PackageKey ->
  Fetcher ->
  DepsPlanOps ->
  CheckCacheHandle ->
  EcosystemSpec ->
  UpdateSource ->
  PackageEntry ->
  [Ebuild] ->
  [EbuildVersion] ->
  RuntimeLanePlan ->
  Set.Set PackageKey ->
  IO UpdateReport
reportFromDepsPlan mh fetch depsOps cache eco src entry locals localPVs lanePlan checkSet = do
  displayed <- displayForPlan depsOps eco entry locals localPVs lanePlan
  case displayed of
    Left err ->
      pure (mkReport (peKey entry) (FetchError err))
    Right (plan, gaps, onDiskNeed) -> do
      let base = reportFromGaps (peKey entry) localPVs (peLocal entry) gaps
      applyOverlayBlockIndication
        mh
        fetch
        depsOps
        cache
        eco
        src
        entry
        locals
        localPVs
        plan
        onDiskNeed
        checkSet
        base

-- | A planner's versions with their architectures, and the lane gaps, without
-- re-entering overlay plan-delta.
displayForPlan ::
  DepsPlanOps ->
  EcosystemSpec ->
  PackageEntry ->
  [Ebuild] ->
  [EbuildVersion] ->
  RuntimeLanePlan ->
  IO (Either Text (RuntimeLanePlan, [OutdatedLine], Bool))
displayForPlan depsOps eco entry locals localPVs lanePlan = do
  let key = peKey entry
      pn = pePN entry
  ruled <- withArchitectures (dpoReadEbuildRule depsOps) key (pePath entry) locals lanePlan
  assessed <- case ruled of
    Left err -> pure (Left err)
    Right plan ->
      fmap (plan,)
        <$> withNewTreeLock (\tree -> assessOverlayContent tree eco key pn locals plan)
  pure $ case assessed of
    Left err -> Left err
    Right (plan, (ca, _, _)) ->
      let missing = missingTargets localPVs plan
          contentFix =
            [ pv
            | pv <- caNeedsWorkPVs ca,
              not (any (samePV pv) missing)
            ]
          forceFull = caForceFullPVs ca
          need = planNeedsWork localPVs contentFix plan
          changes = architectureChanges localPVs ca
          needsWork = missing <> filter (\pv -> not (any (samePV pv . acFrom) changes)) contentFix
          gapLines =
            if need
              then buildGapLines localPVs needsWork plan
              else []
          isContentOnly toPV =
            any (samePV toPV) contentFix
              && not (any (samePV toPV) missing)
          -- Marker is conservative until release lookup is plumbed: never
          -- claim reusable for forced-full PVs.
          mayReuse toPV =
            isContentOnly toPV && not (any (samePV toPV) forceFull)
          lines_ =
            [ OutdatedLine
                { olFrom = glFrom g,
                  olTo = glTo g,
                  olLabel = Just (glLabel g),
                  olAssetsReusable = mayReuse (glTo g)
                }
            | g <- gapLines
            ]
       in Right (plan, lines_ <> map OutdatedArchitectures changes, need)

-- | Overlay wait-edge consumers: hypothetical preview or refuse, else on-disk.
applyOverlayBlockIndication ::
  MultiHandle PackageKey ->
  Fetcher ->
  DepsPlanOps ->
  CheckCacheHandle ->
  EcosystemSpec ->
  UpdateSource ->
  PackageEntry ->
  [Ebuild] ->
  [EbuildVersion] ->
  RuntimeLanePlan ->
  Bool ->
  Set.Set PackageKey ->
  UpdateReport ->
  IO UpdateReport
applyOverlayBlockIndication mh fetch depsOps cache eco src entry locals localPVs onDiskPlan onDiskNeed checkSet base =
  case overlayCeilingProvider (DepsAndAssets eco) of
    Nothing ->
      attachDisplayed depsOps localPVs onDiskPlan Nothing base
    Just provider ->
      case dpoOverlayRoot depsOps of
        Nothing ->
          pure (failClosed (peKey entry) provider)
        Just overlayRoot -> do
          eRemote <-
            fetchOverlayProviderLatest withNewTreeLock fetch cache overlayRoot provider
          case eRemote of
            Left _ ->
              pure (failClosed (peKey entry) provider)
            Right remote -> do
              eMetas <-
                withNewTreeLock $ \tree -> discoverBunBinMetas tree overlayRoot
              case eMetas of
                Left _ ->
                  pure (failClosed (peKey entry) provider)
                Right metas ->
                  case hypotheticalPreviewCeilings provider checkSet remote metas of
                    Nothing ->
                      attachDisplayed depsOps localPVs onDiskPlan Nothing base
                    Just hypoCeil ->
                      previewHypothetical
                        mh
                        depsOps
                        eco
                        src
                        entry
                        locals
                        localPVs
                        onDiskPlan
                        onDiskNeed
                        checkSet
                        provider
                        hypoCeil
                        base

-- | Fetched remote latest is strictly greater than the newest non-live on-disk PV.
providerIsGitMvOutdated :: EbuildVersion -> [RuntimeEbuildMeta] -> Bool
providerIsGitMvOutdated remote metas =
  case newestNonLivePv metas of
    Just local -> comparePV local remote == Just LT
    Nothing -> False

-- | Ceilings for 'previewHypothetical', or 'Nothing' when the check stays on
-- the on-disk plan. Unchanged ceilings stay on disk. So does a ceiling change
-- while the provider is selected and is not itself GitMv-outdated.
hypotheticalPreviewCeilings ::
  PackageKey ->
  Set.Set PackageKey ->
  EbuildVersion ->
  [RuntimeEbuildMeta] ->
  Maybe RuntimeCeilings
hypotheticalPreviewCeilings provider checkSet remote metas =
  case overlayCeilingPlan metas remote of
    CeilingsUnchanged -> Nothing
    CeilingsChanged hypoCeil
      | provider `Set.member` checkSet
          && not (providerIsGitMvOutdated remote metas) ->
          Nothing
      | otherwise ->
          Just hypoCeil

previewHypothetical ::
  MultiHandle PackageKey ->
  DepsPlanOps ->
  EcosystemSpec ->
  UpdateSource ->
  PackageEntry ->
  [Ebuild] ->
  [EbuildVersion] ->
  RuntimeLanePlan ->
  Bool ->
  Set.Set PackageKey ->
  PackageKey ->
  RuntimeCeilings ->
  UpdateReport ->
  IO UpdateReport
previewHypothetical mh depsOps eco src entry locals localPVs onDiskPlan onDiskNeed checkSet provider hypoCeil base = do
  let key = peKey entry
  hypoResult <-
    planDepsPackageWithCeilingsFor
      depsOps
      (depsPlanProgress depsOps mh key eco)
      eco
      src
      localPVs
      hypoCeil
      (lookupArches key)
  case hypoResult of
    Left _ -> pure (failClosed key provider)
    Right hypoLanePlan -> do
      displayed <- displayForPlan depsOps eco entry locals localPVs hypoLanePlan
      case displayed of
        Left _ -> pure (failClosed key provider)
        Right (hypoPlan, gaps, hypoNeed) ->
          if not
            ( planDeltaHolds
                (glpUniquePVs onDiskPlan)
                onDiskNeed
                (glpUniquePVs hypoPlan)
                hypoNeed
            )
            then attachDisplayed depsOps localPVs onDiskPlan Nothing base
            else
              let mNote =
                    if provider `Set.member` checkSet
                      then Nothing
                      else Just (overlayRefuseMessage provider)
                  hypoBase = reportFromGaps key localPVs (peLocal entry) gaps
               in attachDisplayed depsOps localPVs hypoPlan mNote hypoBase

-- | Gap lines, or Ok when this plan has nothing to print yet.
reportFromGaps ::
  PackageKey ->
  [EbuildVersion] ->
  EbuildVersion ->
  [OutdatedLine] ->
  UpdateReport
reportFromGaps key localPVs fallback gaps =
  mkReport key $
    if null gaps
      then Ok $ case localPVs of
        (v : _) -> v
        [] -> fallback
      else Outdated gaps

attachDisplayed ::
  DepsPlanOps ->
  [EbuildVersion] ->
  RuntimeLanePlan ->
  Maybe Text ->
  UpdateReport ->
  IO UpdateReport
attachDisplayed depsOps localPVs plan mNote base = do
  outcome <- removalOutcome depsOps (reportKey base) localPVs plan
  pure (applyRemovalOutcome base outcome mNote)

-- | Removal lines for @extrasToDelete@, skipping the keep read when empty.
removalOutcome ::
  DepsPlanOps ->
  PackageKey ->
  [EbuildVersion] ->
  RuntimeLanePlan ->
  IO (Either Text [OutdatedLine])
removalOutcome depsOps key localPVs plan =
  let extras = extrasToDelete localPVs plan
   in if null extras
        then pure (Right [])
        else do
          eKeep <- readKeepPVs (dpoOverlayRoot depsOps) key (glpUniquePVs plan)
          pure $ case eKeep of
            Left err -> Left err
            Right keep ->
              Right (map OutdatedRemoval (ascendingPVs (beyondKeep [] keep extras)))

-- | The package's on-disk versions the overlay keeps beside the planned
-- set: committed overlay atoms in a Git work tree, else the work tree's.
readKeepPVs :: Maybe FilePath -> PackageKey -> [EbuildVersion] -> IO (Either Text [EbuildVersion])
readKeepPVs mOverlayRoot key planned =
  case mOverlayRoot of
    Nothing ->
      pure (Left "could not read ebuild keep-set: overlay root is not configured")
    Just overlayRoot -> do
      let run = productionCommandRunner
      committed <- isGitWorkTree run overlayRoot
      if committed
        then committedKeepPVs run overlayRoot key planned
        else withNewTreeLock $ \tree -> keepPVsForProvider Nothing tree overlayRoot key planned

applyRemovalOutcome ::
  UpdateReport ->
  Either Text [OutdatedLine] ->
  Maybe Text ->
  UpdateReport
applyRemovalOutcome base outcome mNote =
  let key = reportKey base
      gaps = case reportStatus base of
        Outdated ls -> ls
        _ -> []
      (removals, mErr) = case outcome of
        Right rs -> (rs, Nothing)
        Left err -> ([], Just err)
      notes = case mNote of
        Nothing -> []
        Just t -> [OutdatedNote t]
      lines_ = gaps ++ removals ++ notes
   in case (lines_, mErr) of
        ([], Just err) -> mkReport key (FetchError err)
        ([], Nothing) -> base
        (ls, _) -> (mkReport key (Outdated ls)) {reportPartialFailure = mErr}

failClosed :: PackageKey -> PackageKey -> UpdateReport
failClosed key provider =
  mkReport key (FetchError (overlayFailClosedMessage provider))

mkReport :: PackageKey -> UpdateStatus -> UpdateReport
mkReport key status =
  UpdateReport
    { reportKey = key,
      reportStatus = status,
      reportWarnings = [],
      reportPartialFailure = Nothing,
      reportLeftovers = []
    }

depsPlanProgress :: DepsPlanOps -> MultiHandle PackageKey -> PackageKey -> EcosystemSpec -> PlanProgress
depsPlanProgress depsOps mh key eco =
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
          ppOnUpstreamTags = dpoOnUpstreamTags depsOps key False,
          ppOnUnreadable = dpoOnUnreadable depsOps key False,
          ppOnRequirement = \_ _ -> pure ()
        }

-- | The new revisions that only change architectures or flag rules.
architectureChanges :: [EbuildVersion] -> ContentAssessment -> [ArchitectureChange]
architectureChanges localPVs ca =
  [ ArchitectureChange local (writeVersionForPlannedPV pv localPVs) changes
  | (pv, changes) <- caArchitectureChanges ca,
    local <- take 1 (sortBy newestLocalFirst (filter (samePV pv) localPVs))
  ]

-- | Present PVs that need a content fix (missing PVs are excluded), those of
-- them that only change architectures, and the assets revisions of the planned
-- versions.
contentFixPVs ::
  InTree ->
  DepsPlanOps ->
  EcosystemSpec ->
  UpdateSource ->
  [Ebuild] ->
  RuntimeLanePlan ->
  IO (Either Text ([EbuildVersion], [ArchitectureChange], AssetsPlan))
contentFixPVs tree _depsOps eco _src locals plan = do
  let pn =
        case locals of
          (e : _) -> ebuildPackage e
          [] -> ""
      key =
        case locals of
          (e : _) -> mkPackageKey (ebuildCategory e) (ebuildPackage e)
          [] -> PackageKey ""
  assessed <- assessOverlayContent tree eco key pn locals plan
  pure $ case assessed of
    Left err -> Left err
    Right (ca, _, _) ->
      let missing = missingTargets (localNonLivePVs locals) plan
       in Right
            ( [ pv
              | pv <- caNeedsWorkPVs ca,
                not (any (samePV pv) missing)
              ],
              architectureChanges (localNonLivePVs locals) ca,
              localAssets (caAssetsRevs ca)
            )

-- | Shared overlay content assessment: canonical same-PV selection, planned
-- requirement snapshots, no upstream fetch.
assessOverlayContent ::
  InTree ->
  EcosystemSpec ->
  PackageKey ->
  Text ->
  [Ebuild] ->
  RuntimeLanePlan ->
  IO
    ( Either
        Text
        ( ContentAssessment,
          [(EbuildVersion, FilePath)],
          Maybe FilePath
        )
    )
assessOverlayContent tree eco key pn locals plan = do
  let inv = map inventoryFromEbuild locals
  case selectHighestNonLive inv of
    Left err -> pure (Left err)
    Right mFallback ->
      case mapM (\pe -> selectCanonicalSamePV (pePV pe) inv) (glpEbuilds plan) of
        Left err -> pure (Left err)
        Right sameSels -> do
          let pkgDir =
                case locals of
                  (e : _) -> takeDirectory (ebuildPath e)
                  [] -> "."
              manPath = pkgDir </> "Manifest"
          manExists <- doesFileExist manPath
          mMan <-
            if manExists
              then Just <$> readEbuild tree manPath
              else pure Nothing
          fallbackFloor <- templateFloor mFallback
          facts <- case fallbackFloor of
            Left err -> pure (Left err)
            Right mFloor -> sequence <$> mapM (mkFacts mMan mFloor) (zip (glpEbuilds plan) sameSels)
          let samePaths =
                [ (pePV pe, invPath f)
                | (pe, Just f) <- zip (glpEbuilds plan) sameSels
                ]
          case facts >>= assessPlannedFacts key eco pn of
            Left err -> pure (Left err)
            Right ca ->
              pure (Right (ca, samePaths, invPath <$> mFallback))
  where
    templateFloor Nothing = pure (Right Nothing)
    templateFloor (Just f) = do
      exists <- doesFileExist (invPath f)
      if not exists
        then pure (Right Nothing)
        else writtenFloor (invPath f) <$> readEbuild tree (invPath f)
    writtenFloor path body = case eco of
      Cargo {} -> first (inEbuild path) (ebuildRustMinVer body)
      Go _ -> Right Nothing
      NpmEco -> Right Nothing
      Bun -> Right Nothing
      Sbcl -> Right Nothing
      Uv _ -> Right Nothing
      Pdm _ -> Right Nothing
    mkFacts mMan mFallbackFloor (pe, mSame) = do
      mPresent <- case mSame of
        Nothing -> pure Nothing
        Just f -> do
          exists <- doesFileExist (invPath f)
          if exists then Just . (invPath f,) <$> readEbuild tree (invPath f) else pure Nothing
      let mTag =
            case eco of
              Cargo {} -> fromMaybe Nothing (lookupDirectTagFloor plan (pePV pe))
              Go _ -> Nothing
              NpmEco -> Nothing
              Bun -> Nothing
              Sbcl -> Nothing
              Uv _ -> Nothing
              Pdm _ -> Nothing
          mUvTag =
            case eco of
              Uv _ -> lookupUvRawTag plan (pePV pe)
              Pdm _ -> lookupUvRawTag plan (pePV pe)
              Go _ -> Nothing
              NpmEco -> Nothing
              Bun -> Nothing
              Cargo {} -> Nothing
              Sbcl -> Nothing
      pure $
        maybe (Right mFallbackFloor) (uncurry writtenFloor) mPresent <&> \mTemplate ->
          PlannedPvFacts
            { ppfPV = pePV pe,
              ppfKeywords = peKeywords pe,
              ppfArchitectures = peArchitectures pe,
              ppfPresent = mPresent,
              ppfManifest = mMan,
              ppfTagFloor = mTag,
              ppfRuntimeReq = plannedRuntimeReq plan (pePV pe),
              ppfTemplateFloor = mTemplate,
              ppfAssetsHost = defaultAssetsHost,
              ppfUvTag = mUvTag
            }

statusFromCompare :: EbuildVersion -> EbuildVersion -> UpdateStatus
statusFromCompare local remote =
  case comparePV local remote of
    Just LT ->
      Outdated
        [ OutdatedLine
            { olFrom = local,
              olTo = remote,
              olLabel = Nothing,
              olAssetsReusable = False
            }
        ]
    Just EQ -> Ok local
    Just GT -> Ahead local remote
    Nothing ->
      FetchError
        ( "incomparable versions: local="
            <> T.pack (show local)
            <> " remote="
            <> T.pack (show remote)
        )

-- | Production fetcher dispatching to Http / GitHub / npm clients.
productionFetcherWithLatch :: HttpLbs -> GitHubLatch -> Maybe T.Text -> Fetcher
productionFetcherWithLatch http latch mToken src = case src of
  Http {} -> fmap fetched <$> fetchHttpWithHttp http src
  HttpJson {} -> fetchHttpJsonWithHttp http src
  AptIndex {} -> fetchAptIndexWithHttp http src
  GitHub {} -> fmap fetched <$> fetchGitHubWithHttpLbsOn latch http mToken src
  Npm {} -> fmap fetched <$> fetchNpmWithHttp http src

-- | Which command is deciding whether this run calls @api.github.com@.
--
-- 'LiveForOutdated' is not live for a usable deps-plan hit, even when that
-- plan still needs work or local content assessment fails. It is live for a
-- miss, @--refresh@, a cold overlay-provider latest, or a hypothetical
-- consumer plan ('hypotheticalPreviewCeilings').
--
-- 'LiveForUpdate' is live for those misses and also when a usable plan still
-- needs work or content assessment fails. A hypothetical consumer plan does
-- not by itself make an update live.
data LiveGitHubMode
  = LiveForOutdated
  | LiveForUpdate
  deriving (Eq, Show)

-- | True when selected GitHub sources will live-call @api.github.com@. A
-- package that cannot be read needs no call: its check or plan fails.
needsLiveGitHubApi ::
  ReadEbuildRule ->
  LiveGitHubMode ->
  CheckCacheHandle ->
  FilePath ->
  [PackageEntry] ->
  Map.Map PackageKey [Ebuild] ->
  IO Bool
needsLiveGitHubApi readRule mode cache overlayRoot entries byPkg =
  go entries
  where
    checkSet = Set.fromList (map peKey entries)
    go [] = pure False
    go (e : es) = do
      live <- orUnreadable (const False) $ packageNeedsLiveGitHub readRule mode cache overlayRoot byPkg checkSet e
      if live then pure True else go es

packageNeedsLiveGitHub ::
  ReadEbuildRule ->
  LiveGitHubMode ->
  CheckCacheHandle ->
  FilePath ->
  Map.Map PackageKey [Ebuild] ->
  Set.Set PackageKey ->
  PackageEntry ->
  IO Bool
packageNeedsLiveGitHub readRule mode cache overlayRoot byPkg checkSet entry =
  case lookupPolicy (peKey entry) of
    Nothing -> pure False
    Just policy ->
      case policySource policy of
        GitHub {} ->
          let locals = Map.findWithDefault [] (peKey entry) byPkg
           in case policyTechnique policy of
                GitMvAndManifest -> gitMvNeedsLive cache entry locals (policySource policy)
                DepsAndAssets eco ->
                  depsNeedsLive
                    readRule
                    mode
                    cache
                    overlayRoot
                    entry
                    locals
                    (policySource policy)
                    eco
                    checkSet
                Unsupported _ -> pure False
        _ -> pure False

gitMvNeedsLive ::
  CheckCacheHandle ->
  PackageEntry ->
  [Ebuild] ->
  UpdateSource ->
  IO Bool
gitMvNeedsLive cache entry locals src = do
  let ebuilds = if null locals then syntheticLocals entry else locals
  fp <- withNewTreeLock $ \tree -> computeFingerprint tree src ebuilds
  mCached <- lookupLatest cache (peKey entry) fp
  pure (isNothing mCached)

depsNeedsLive ::
  ReadEbuildRule ->
  LiveGitHubMode ->
  CheckCacheHandle ->
  FilePath ->
  PackageEntry ->
  [Ebuild] ->
  UpdateSource ->
  EcosystemSpec ->
  Set.Set PackageKey ->
  IO Bool
depsNeedsLive readRule mode cache overlayRoot entry locals src eco checkSet = do
  let tech = DepsAndAssets eco
      localPVs = localNonLivePVs locals
  fp <- withNewTreeLock $ \tree -> computeFingerprint tree src locals
  mProvFp <-
    withNewTreeLock $ \tree ->
      computeOverlayProviderFingerprint tree overlayRoot tech
  mCached <-
    case (overlayCeilingProvider tech, mProvFp) of
      (Just _, Nothing) -> pure Nothing
      (Just _, Just pfp) -> lookupDeps cache (peKey entry) fp (Just pfp)
      (Nothing, _) -> lookupDeps cache (peKey entry) fp Nothing
  let usablePlan = case mCached of
        Just plan | cachedDepsPlanUsable eco src plan -> Just plan
        _ -> Nothing
  planLive <- case (mode, usablePlan) of
    (LiveForOutdated, Just _) -> pure False
    (_, Nothing) -> pure True
    (LiveForUpdate, Just lanePlan) -> do
      ruled <- withArchitectures readRule (peKey entry) (pePath entry) locals lanePlan
      assessed <- case ruled of
        Left err -> pure (Left err)
        Right plan ->
          fmap (plan,)
            <$> withNewTreeLock (\tree -> assessOverlayContent tree eco (peKey entry) (pePN entry) locals plan)
      pure $ case assessed of
        Left _ -> True
        Right (plan, (ca, _, _)) ->
          let missing = missingTargets localPVs plan
              contentFix =
                [ pv
                | pv <- caNeedsWorkPVs ca,
                  not (any (samePV pv) missing)
                ]
           in planNeedsWork localPVs contentFix plan
  prov <- case overlayCeilingProvider tech of
    Nothing -> pure ProviderLatestQuiet
    Just provider -> providerLatestCache cache overlayRoot provider
  let providerLive = case prov of
        ProviderLatestMiss -> True
        _ -> False
  hypoLive <- case mode of
    LiveForUpdate -> pure False
    LiveForOutdated
      | planLive -> pure False
      | otherwise ->
          case prov of
            ProviderLatestHit provider remote ->
              outdatedHypotheticalIsLive overlayRoot provider remote checkSet
            _ -> pure False
  pure (planLive || providerLive || hypoLive)

-- | Cached GitMv latest for an overlay ceiling provider.
-- A missing directory or policy is quiet: the check fail-closes without a
-- GitHub call. A present directory with no valid latest entry is a miss.
data ProviderLatestCache
  = ProviderLatestQuiet
  | ProviderLatestMiss
  | ProviderLatestHit PackageKey EbuildVersion

providerLatestCache ::
  CheckCacheHandle ->
  FilePath ->
  PackageKey ->
  IO ProviderLatestCache
providerLatestCache cache overlayRoot providerKey =
  case (splitPackageKey providerKey, lookupPolicy providerKey) of
    (Just (cat, pn), Just policy) -> do
      let dir = overlayRoot </> T.unpack cat </> T.unpack pn
      exists <- doesDirectoryExist dir
      if not exists
        then pure ProviderLatestQuiet
        else do
          fp <-
            withNewTreeLock $ \tree ->
              computeFingerprintFromDir tree (policySource policy) dir pn
          mCached <- lookupLatest cache providerKey fp
          pure $ case mCached of
            Nothing -> ProviderLatestMiss
            Just remote -> ProviderLatestHit providerKey remote
    _ -> pure ProviderLatestQuiet

-- | True when cached ceilings would enter 'previewHypothetical'.
-- An unreadable provider tree is not live: the check fail-closes locally.
outdatedHypotheticalIsLive ::
  FilePath ->
  PackageKey ->
  EbuildVersion ->
  Set.Set PackageKey ->
  IO Bool
outdatedHypotheticalIsLive overlayRoot provider remote checkSet = do
  eMetas <- withNewTreeLock $ \tree -> discoverBunBinMetas tree overlayRoot
  pure $ case eMetas of
    Left _ -> False
    Right metas ->
      isJust (hypotheticalPreviewCeilings provider checkSet remote metas)

syntheticLocals :: PackageEntry -> [Ebuild]
syntheticLocals entry =
  [ Ebuild
      { ebuildCategory = "",
        ebuildPackage = pePN entry,
        ebuildVersion = renderPVNoRev (peLocal entry),
        ebuildPath = pePath entry
      }
  ]

-- | Drop latch-class fetch errors; return command abort text when tripped.
finishOutdatedReports ::
  GitHubLatch ->
  [UpdateReport] ->
  IO ([UpdateReport], Maybe Text)
finishOutdatedReports latch reports = do
  mErr <- peekGitHubLatch latch
  case mErr of
    Nothing -> pure (reports, Nothing)
    Just err ->
      let formatted = formatGitHubHttpError err
          keep =
            [ r
            | r <- reports,
              case reportStatus r of
                FetchError t ->
                  -- A failed read of a file adds the tag at the end.
                  t /= githubLatchAbortedMessage && not (formatted `T.isPrefixOf` t)
                _ -> True
            ]
       in pure (keep, Just (gitHubAbortLog err))
