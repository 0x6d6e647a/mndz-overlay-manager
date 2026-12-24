{-# LANGUAGE OverloadedStrings #-}

module Update.Deps.Plan
  ( DepsPlanOps (..),
    UvFetch (..),
    BunProbe (..),
    minimumBunProbe,
    productionDepsPlanOps,
    productionDepsPlanOpsWithLatch,
    planDepsPackageWithProgress,
    planDepsPackageWithProgressFor,
    planDepsPackageWithProgressDonor,
    planDepsPackageWithCeilingsFor,
    readNpmDonorBody,
    listUpstreamVersions,
    toGoPlanOps,
    withListVersionsSuccessCache,
    withBunEnginesSuccessCache,
  )
where

import CLI.Jobs (WorkBudget, newWorkBudget, withWorkSlot, workBudgetWithMetrics)
import Control.Concurrent.MVar (MVar, modifyMVar, modifyMVar_, newMVar, readMVar, withMVar)
import Control.Exception (SomeException, catch)
import Data.ByteString.Lazy qualified as BL
import Data.Containers.ListUtils (nubOrd)
import Data.List (sortBy)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Metrics.Core (Metrics, noopMetrics)
import Network.HTTP.Client (Manager, httpLbs, method, parseRequest, requestHeaders, responseBody, responseStatus)
import Network.HTTP.Types.Status (statusCode)
import Overlay.Types (Ebuild)
import Overlay.Version (EbuildVersion (..), comparePV, renderPV, renderPVNoRev, samePV)
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import Update.Bun.Cache
  ( BunProbe (..),
    minimumBunProbe,
    parseBunProbeFromPackageJson,
  )
import Update.Cargo.Msrv
  ( CargoTomlFetch (..),
    TagFloorResult (..),
    applyRustToolchainFloor,
    cargoFloorPolicyKey,
    probePolicyTagFloor,
  )
import Update.EbuildSelection
  ( InventoryFile (..),
    inventoryFromEbuild,
    selectHighestNonLive,
  )
import Update.GitHub
  ( GitHubLatch,
    collateVersionTags,
    githubReleaseLookup,
    listGitHubVersionsWithHttpLbsOn,
    newGitHubLatch,
  )
import Update.Go.Lanes
  ( CargoFloorCoverage (..),
    CargoPathProvenance (..),
    CargoTagFloorSnapshot (..),
    LaneTarget (..),
    PlanError (..),
    RuntimeLanePlan (..),
    VersionCandidate (..),
    filterCandidateVersions,
    planFromTargetsWithAtomFor,
    restrictCeilings,
    selectAllLaneTargets,
    withCargoTagFloors,
  )
import Update.Go.ModFetch
  ( GoModFetcher,
    GoModKey (..),
    parseGoReqFromMod,
    productionGoModFetcher,
    withGoModCache,
  )
import Update.Go.Plan
  ( PlanOps (..),
    PlanProgress (..),
    withUpstreamTags,
  )
import Update.Go.Vendor (versionTag)
import Update.Http (HttpLbs, httpLbsEither, newMetricsManager)
import Update.Npm.Cache
  ( fetchNpmEnginesNode,
    listNpmVersionsHttpLbs,
    resolveNpmNodeRequirement,
  )
import Update.OverlayTree (withNewTreeLock)
import Update.Pdm.Lock (parsePdmLock, pdmLockRequiresPython)
import Update.Runtime.Ceilings
  ( RuntimeCeilings (..),
    discoverBunBinCeilings,
    discoverGoCeilingsWith,
    discoverNodejsCeilingsWith,
    discoverRustUnionCeilingsWith,
    discoverSbclCeilingsWith,
  )
import Update.Sbcl.Deps (parseSbclVersionFloor)
import Update.TagGuard (VersionGate (..), gateVersion)
import Update.Types (EcosystemSpec (..), PackageKey, UpdateSource (..))
import Update.UpstreamTag
  ( ReleaseLookup (..),
    SkippedVersion,
    UpstreamTags,
    UpstreamVersion (..),
    untaggedVersion,
  )
import Update.Uv.Deps (productionProbeUvSync)
import Update.Uv.Lock
  ( lockRequiresPython,
    parsePyprojectRequiresPython,
    parseUvLock,
  )
import Update.Uv.Python
  ( PythonSlotInventory,
    UvCandidate (..),
    discoverPythonSlotInventory,
    parseRequiresPython,
    pdmRecordedSync,
    planUvFromCandidates,
    slotsInProbeOrder,
  )

-- | Injectable ops for multi-ecosystem deps planning.
data DepsPlanOps = DepsPlanOps
  { -- | Managed Gentoo tree root (ceilings and Python slot inventory).
    dpoGentooTree :: FilePath,
    -- | Every version an update source offers, newest first. Two git tags that
    -- parse to one PV are both listed.
    dpoListVersions :: UpdateSource -> IO (Either Text [UpstreamVersion]),
    dpoReleases :: ReleaseLookup,
    -- | Told of a package's upstream tags, and whether they come from the check
    -- cache, each time a check or plan sees them.
    dpoOnUpstreamTags :: PackageKey -> Bool -> UpstreamTags -> IO (),
    dpoFetchGoMod :: GoModFetcher,
    dpoFetchNpmEngines :: Text -> Text -> IO (Either Text Text),
    dpoFetchBunEngines :: Text -> Text -> Text -> Text -> IO (Either Text BunProbe),
    -- | Fetch package Cargo.toml body at tag for rust-version probe.
    dpoFetchCargoToml :: Text -> Text -> Text -> Text -> Maybe FilePath -> IO CargoTomlFetch,
    -- | Fetch rust-toolchain.toml at tag (lock subdir then repository root).
    dpoFetchRustToolchain :: Text -> Text -> Text -> Text -> Maybe FilePath -> IO CargoTomlFetch,
    -- | Fetch @sbcl.version@ body at tag for SBCL floor probe.
    dpoFetchSbclVersion :: Text -> Text -> Text -> Text -> IO (Either Text Text),
    dpoWorkBudget :: WorkBudget,
    dpoGoCeilingsCache :: MVar (Maybe RuntimeCeilings),
    dpoNodeCeilingsCache :: MVar (Maybe RuntimeCeilings),
    dpoBunCeilingsCache :: MVar (Maybe RuntimeCeilings),
    dpoRustCeilingsCache :: MVar (Maybe RuntimeCeilings),
    dpoSbclCeilingsCache :: MVar (Maybe RuntimeCeilings),
    dpoOverlayRoot :: Maybe FilePath,
    -- | Fetch a file of a Uv or Pdm source tree: owner, repo, raw tag, path.
    dpoFetchUvFile :: Text -> Text -> Text -> FilePath -> IO UvFetch,
    -- | Frozen @uv sync@ on slots in probe order. 'Left' is a missing interpreter
    -- or another probe failure. 'Right' is the winning slot, or empty when every
    -- present interpreter rejected the lock.
    dpoProbeUvSync ::
      Text ->
      Text ->
      Text ->
      Maybe FilePath ->
      [Text] ->
      IO (Either Text (Set Text))
  }

-- | View as Go PlanOps (shared go.mod / tree / list for GitHub).
toGoPlanOps :: DepsPlanOps -> PlanOps
toGoPlanOps d =
  PlanOps
    { poGentooTree = dpoGentooTree d,
      poListVersions = dpoListVersions d,
      poReleases = dpoReleases d,
      poFetchGoMod = dpoFetchGoMod d,
      poWorkBudget = dpoWorkBudget d,
      poCeilingsCache = dpoGoCeilingsCache d
    }

-- | Process-lifetime memo of successful version lists. Failures are not stored.
--
-- The cache lock is not held across the network fetch on miss. First successful
-- insert wins on same-key races.
withListVersionsSuccessCache ::
  (UpdateSource -> IO (Either Text [UpstreamVersion])) ->
  IO (UpdateSource -> IO (Either Text [UpstreamVersion]))
withListVersionsSuccessCache = withSuccessCache

-- | Process-lifetime memo of successful bun engine probes. Failures are not stored.
withBunEnginesSuccessCache ::
  (Text -> Text -> Text -> Text -> IO (Either Text BunProbe)) ->
  IO (Text -> Text -> Text -> Text -> IO (Either Text BunProbe))
withBunEnginesSuccessCache base = do
  cached <- withSuccessCache $ \(owner, repo, prefix, pv) -> base owner repo prefix pv
  pure $ \owner repo prefix pv -> cached (owner, repo, prefix, pv)

withSuccessCache ::
  (Ord k) =>
  (k -> IO (Either Text v)) ->
  IO (k -> IO (Either Text v))
withSuccessCache base = do
  cacheVar <- newMVar Map.empty
  pure $ \key -> do
    mHit <- withMVar cacheVar (pure . Map.lookup key)
    case mHit of
      Just hit -> pure (Right hit)
      Nothing -> do
        result <- base key
        case result of
          Left err -> pure (Left err)
          Right val ->
            modifyMVar cacheVar $ \cache ->
              case Map.lookup key cache of
                Just hit -> pure (cache, Right hit)
                Nothing -> pure (Map.insert key val cache, Right val)

productionDepsPlanOps :: FilePath -> Maybe Text -> Int -> Maybe FilePath -> IO DepsPlanOps
productionDepsPlanOps gentooTree mToken netJobs mOverlay = do
  latch <- newGitHubLatch
  productionDepsPlanOpsWithLatch noopMetrics latch gentooTree mToken netJobs mOverlay

productionDepsPlanOpsWithLatch ::
  Metrics ->
  GitHubLatch ->
  -- | Managed Gentoo tree root.
  FilePath ->
  Maybe Text ->
  Int ->
  Maybe FilePath ->
  IO DepsPlanOps
productionDepsPlanOpsWithLatch m latch gentooTree mToken netJobs mOverlay = do
  mgr <- newMetricsManager m
  baseMod <- productionGoModFetcher m mToken
  cachedMod <- withGoModCache baseMod
  cachedList <- withListVersionsSuccessCache (listUpstreamVersions latch (httpLbsEither mgr) mToken)
  cachedBun <- withBunEnginesSuccessCache (fetchBunEnginesAtTag mgr mToken)
  budget <- workBudgetWithMetrics m <$> newWorkBudget netJobs
  goCache <- newMVar Nothing
  nodeCache <- newMVar Nothing
  bunCache <- newMVar Nothing
  rustCache <- newMVar Nothing
  sbclCache <- newMVar Nothing
  pure
    DepsPlanOps
      { dpoGentooTree = gentooTree,
        dpoListVersions = cachedList,
        dpoOnUpstreamTags = \_ _ _ -> pure (),
        dpoReleases = slottedReleases budget (githubReleaseLookup latch (httpLbsEither mgr) mToken),
        dpoFetchGoMod = cachedMod,
        dpoFetchNpmEngines = fetchNpmEnginesNode mgr,
        dpoFetchBunEngines = cachedBun,
        dpoFetchCargoToml = fetchCargoTomlAtTag mgr mToken,
        dpoFetchRustToolchain = fetchRustToolchainAtTag mgr mToken,
        dpoFetchSbclVersion = fetchSbclVersionAtTag mgr mToken,
        dpoWorkBudget = budget,
        dpoGoCeilingsCache = goCache,
        dpoNodeCeilingsCache = nodeCache,
        dpoBunCeilingsCache = bunCache,
        dpoRustCeilingsCache = rustCache,
        dpoSbclCeilingsCache = sbclCache,
        dpoOverlayRoot = mOverlay,
        dpoFetchUvFile = fetchUvFileAtTag mgr mToken,
        dpoProbeUvSync = productionProbeUvSync m
      }

-- | Every version a deps source offers, newest first.
listUpstreamVersions :: GitHubLatch -> HttpLbs -> Maybe Text -> UpdateSource -> IO (Either Text [UpstreamVersion])
listUpstreamVersions latch http mToken src = case src of
  GitHub {} -> listGitHubVersionsWithHttpLbsOn latch http mToken src
  Npm pkg -> fmap (map untaggedVersion) <$> listNpmVersionsHttpLbs http pkg
  _ -> pure (Left "unsupported update source for deps planning")

-- | Take a work slot for each lookup.
slottedReleases :: WorkBudget -> ReleaseLookup -> ReleaseLookup
slottedReleases budget lookups =
  ReleaseLookup
    { rlFullRelease = \owner repo -> withWorkSlot budget . rlFullRelease lookups owner repo,
      rlCommitDate = \owner repo -> withWorkSlot budget . rlCommitDate lookups owner repo
    }

planDepsPackageWithProgress ::
  DepsPlanOps ->
  PlanProgress ->
  EcosystemSpec ->
  UpdateSource ->
  [EbuildVersion] ->
  IO (Either PlanError RuntimeLanePlan)
planDepsPackageWithProgress ops progress eco src locals =
  planDepsPackageWithProgressFor ops progress eco src locals []

-- | Like 'planDepsPackageWithProgress' with a policy runtime-lane arch allowlist.
planDepsPackageWithProgressFor ::
  DepsPlanOps ->
  PlanProgress ->
  EcosystemSpec ->
  UpdateSource ->
  [EbuildVersion] ->
  [Text] ->
  IO (Either PlanError RuntimeLanePlan)
planDepsPackageWithProgressFor ops progress eco src locals allowlist =
  planDepsPackageWithProgressDonor ops progress eco src locals allowlist Nothing

-- | Like 'planDepsPackageWithProgressFor' with the highest non-live ebuild
-- body. Npm planning uses that body when @engines.node@ is omitted.
planDepsPackageWithProgressDonor ::
  DepsPlanOps ->
  PlanProgress ->
  EcosystemSpec ->
  UpdateSource ->
  [EbuildVersion] ->
  [Text] ->
  Maybe Text ->
  IO (Either PlanError RuntimeLanePlan)
planDepsPackageWithProgressDonor ops progress eco src locals allowlist mDonor =
  case eco of
    Go mSub -> planGo ops progress src mSub locals allowlist
    NpmEco -> planNpm ops progress src locals allowlist mDonor
    Bun -> planBun ops progress src locals Nothing allowlist
    Cargo mLock mPkg _src -> planCargo ops progress src mLock mPkg locals allowlist
    Sbcl -> planSbcl ops progress src locals allowlist
    Uv mSub -> planUv ops progress src mSub locals allowlist
    Pdm mSub -> planPdm ops progress src mSub locals allowlist

-- | Plan against caller-supplied ceilings (hypothetical overlay bun-bin)
-- with a policy runtime-lane arch allowlist.
-- Does not read or write the process-lifetime bun ceiling cache.
planDepsPackageWithCeilingsFor ::
  DepsPlanOps ->
  PlanProgress ->
  EcosystemSpec ->
  UpdateSource ->
  [EbuildVersion] ->
  RuntimeCeilings ->
  [Text] ->
  IO (Either PlanError RuntimeLanePlan)
planDepsPackageWithCeilingsFor ops progress eco src locals ceilings allowlist =
  case eco of
    Bun -> planBun ops progress src locals (Just ceilings) allowlist
    Go mSub -> planGo ops progress src mSub locals allowlist
    NpmEco -> planNpm ops progress src locals allowlist Nothing
    Cargo mLock mPkg _src -> planCargo ops progress src mLock mPkg locals allowlist
    Sbcl -> planSbcl ops progress src locals allowlist
    Uv mSub -> planUv ops progress src mSub locals allowlist
    Pdm mSub -> planPdm ops progress src mSub locals allowlist

------------------------------------------------------------------------
-- Go
------------------------------------------------------------------------

planGo ::
  DepsPlanOps ->
  PlanProgress ->
  UpdateSource ->
  Maybe FilePath ->
  [EbuildVersion] ->
  [Text] ->
  IO (Either PlanError RuntimeLanePlan)
planGo ops progress src mSub locals allowlist =
  case src of
    GitHub owner repo prefix ->
      planWith
        ops
        progress
        src
        locals
        allowlist
        (discoverCeilingsCached (dpoGoCeilingsCache ops) (discoverGoCeilingsWith (dpoGentooTree ops)))
        ( \pv -> do
            let tag = versionTag prefix (renderPVNoRev pv)
                key =
                  GoModKey
                    { gmkOwner = owner,
                      gmkRepo = repo,
                      gmkTag = tag,
                      gmkSubdir = mSub
                    }
            body <- dpoFetchGoMod ops key
            pure $ case body of
              Left _ -> Right Nothing
              Right txt -> Right (parseGoReqFromMod txt)
        )
    _ -> pure (Left (PlanFailed "DepsAndAssets Go requires a GitHub update source"))

------------------------------------------------------------------------
-- Npm
------------------------------------------------------------------------

planNpm ::
  DepsPlanOps ->
  PlanProgress ->
  UpdateSource ->
  [EbuildVersion] ->
  [Text] ->
  -- | Highest non-live ebuild body. Used only when @engines.node@ is omitted.
  Maybe Text ->
  IO (Either PlanError RuntimeLanePlan)
planNpm ops progress src locals allowlist mDonor =
  case src of
    Npm npmPkg ->
      planWith
        ops
        progress
        src
        locals
        allowlist
        ( discoverCeilingsCached
            (dpoNodeCeilingsCache ops)
            (discoverNodejsCeilingsWith (dpoGentooTree ops))
        )
        ( \pv -> do
            eres <- dpoFetchNpmEngines ops npmPkg (renderPVNoRev pv)
            pure $ case resolveNpmNodeRequirement eres mDonor of
              Left err -> Left (PlanProbeFailed err)
              Right ver -> Right (Just ver)
        )
    _ -> pure (Left (PlanFailed "DepsAndAssets Npm requires an Npm update source"))

-- | Body of the highest non-live local ebuild, when that file exists.
readNpmDonorBody ::
  [Ebuild] ->
  (FilePath -> IO Text) ->
  IO (Either Text (Maybe Text))
readNpmDonorBody ebuilds readBody =
  case selectHighestNonLive (map inventoryFromEbuild ebuilds) of
    Left err -> pure (Left err)
    Right Nothing -> pure (Right Nothing)
    Right (Just f) -> do
      exists <- doesFileExist (invPath f)
      if exists
        then Right . Just <$> readBody (invPath f)
        else pure (Right Nothing)

------------------------------------------------------------------------
-- Bun
------------------------------------------------------------------------

planBun ::
  DepsPlanOps ->
  PlanProgress ->
  UpdateSource ->
  [EbuildVersion] ->
  -- | Override ceilings (hypothetical plan-delta). @Nothing@ discovers from overlay.
  Maybe RuntimeCeilings ->
  [Text] ->
  IO (Either PlanError RuntimeLanePlan)
planBun ops progress src locals mCeilings allowlist =
  case src of
    GitHub owner repo prefix ->
      case mCeilings of
        Just ceilings ->
          planWith
            ops
            progress
            src
            locals
            allowlist
            (pure (Right ceilings))
            (bunProbe ops owner repo prefix)
        Nothing ->
          case dpoOverlayRoot ops of
            Nothing ->
              pure
                ( Left
                    ( PlanFailed
                        "overlay path required for bun-bin runtime ceilings"
                    )
                )
            Just overlayRoot ->
              planWith
                ops
                progress
                src
                locals
                allowlist
                ( discoverCeilingsCached
                    (dpoBunCeilingsCache ops)
                    ( withNewTreeLock $ \tree ->
                        discoverBunBinCeilings tree overlayRoot
                    )
                )
                (bunProbe ops owner repo prefix)
    _ -> pure (Left (PlanFailed "DepsAndAssets Bun requires a GitHub update source"))

bunProbe ::
  DepsPlanOps ->
  Text ->
  Text ->
  Text ->
  EbuildVersion ->
  IO (Either PlanError (Maybe Text))
bunProbe ops owner repo prefix pv = do
  eres <-
    dpoFetchBunEngines
      ops
      owner
      repo
      prefix
      (renderPVNoRev pv)
  pure $ case eres of
    Left err -> Left (PlanProbeFailed err)
    Right probe -> Right (Just (bunProbeMinimum probe))

------------------------------------------------------------------------
-- Cargo
------------------------------------------------------------------------

planCargo ::
  DepsPlanOps ->
  PlanProgress ->
  UpdateSource ->
  Maybe FilePath ->
  Maybe FilePath ->
  [EbuildVersion] ->
  [Text] ->
  IO (Either PlanError RuntimeLanePlan)
planCargo ops progress src mLockSub mPkgSub locals allowlist =
  case src of
    GitHub owner repo prefix -> do
      snapsVar <- newMVar []
      memoVar <- newMVar Map.empty
      result <-
        planWith
          ops
          progress
          src
          locals
          allowlist
          ( discoverCeilingsCached
              (dpoRustCeilingsCache ops)
              (discoverRustUnionCeilingsWith (dpoGentooTree ops))
          )
          ( \pv -> do
              let pvText = renderPVNoRev pv
                  fetchMemo = memoFetchCargo memoVar ops owner repo prefix pvText
              probed <-
                probePolicyTagFloor mPkgSub mLockSub Nothing fetchMemo
              case probed of
                TagFloorFailed err -> pure (Left (PlanProbeFailed err))
                TagFloorIncomplete _ _ ->
                  -- Incomplete is not a parseable requirement; skip, do not persist.
                  pure (Right Nothing)
                TagFloorComplete mFloor prov -> do
                  applied <-
                    applyRustToolchainFloor
                      mLockSub
                      (memoFetchToolchain memoVar ops owner repo prefix pvText)
                      mFloor
                  case applied of
                    Left err -> pure (Left (PlanProbeFailed err))
                    Right mFloor' -> do
                      let snap =
                            CargoTagFloorSnapshot
                              { ctfsPV = stripRev pv,
                                ctfsFloor = mFloor',
                                ctfsCoverage = Just CargoCoverageComplete,
                                ctfsReasons = [],
                                ctfsProvenance =
                                  [ CargoPathProvenance p f
                                  | (p, f) <- prov
                                  ]
                              }
                      modifyMVar_ snapsVar $ \xs -> pure (snap : xs)
                      pure (Right (Just (fromMaybe "0.0.0" mFloor')))
          )
      case result of
        Left err -> pure (Left err)
        Right plan -> do
          snaps <- readMVar snapsVar
          let selected = mapMaybe (`lookupSnap` snaps) (glpUniquePVs plan)
              policy = cargoFloorPolicyKey prefix mPkgSub mLockSub
          pure (Right (withCargoTagFloors selected policy plan))
    _ -> pure (Left (PlanFailed "DepsAndAssets Cargo requires a GitHub update source"))

memoFetchCargo ::
  MVar (Map.Map (Text, Maybe FilePath) CargoTomlFetch) ->
  DepsPlanOps ->
  Text ->
  Text ->
  Text ->
  Text ->
  Maybe FilePath ->
  IO CargoTomlFetch
memoFetchCargo memoVar ops owner repo prefix pvText mSub = do
  let tag = versionTag prefix pvText
      key = (tag, mSub)
  modifyMVar memoVar $ \m ->
    case Map.lookup key m of
      Just v -> pure (m, v)
      Nothing -> do
        v <- dpoFetchCargoToml ops owner repo prefix pvText mSub
        pure (Map.insert key v m, v)

memoFetchToolchain ::
  MVar (Map.Map (Text, Maybe FilePath) CargoTomlFetch) ->
  DepsPlanOps ->
  Text ->
  Text ->
  Text ->
  Text ->
  Maybe FilePath ->
  IO CargoTomlFetch
memoFetchToolchain memoVar ops owner repo prefix pvText mSub = do
  let tag = versionTag prefix pvText
      key = (tag <> "#rust-toolchain", mSub)
  modifyMVar memoVar $ \m ->
    case Map.lookup key m of
      Just v -> pure (m, v)
      Nothing -> do
        v <- dpoFetchRustToolchain ops owner repo prefix pvText mSub
        pure (Map.insert key v m, v)

lookupSnap :: EbuildVersion -> [CargoTagFloorSnapshot] -> Maybe CargoTagFloorSnapshot
lookupSnap pv snaps =
  case [s | s <- snaps, samePV (ctfsPV s) pv || ctfsPV s == pv] of
    (s : _) -> Just s
    [] -> Nothing

------------------------------------------------------------------------
-- Sbcl
------------------------------------------------------------------------

planSbcl ::
  DepsPlanOps ->
  PlanProgress ->
  UpdateSource ->
  [EbuildVersion] ->
  [Text] ->
  IO (Either PlanError RuntimeLanePlan)
planSbcl ops progress src locals allowlist =
  case src of
    GitHub owner repo prefix ->
      planWith
        ops
        progress
        src
        locals
        allowlist
        ( discoverCeilingsCached
            (dpoSbclCeilingsCache ops)
            (discoverSbclCeilingsWith (dpoGentooTree ops))
        )
        ( \pv -> do
            eres <-
              dpoFetchSbclVersion
                ops
                owner
                repo
                prefix
                (renderPVNoRev pv)
            pure $ case eres of
              Left _ -> Right Nothing
              Right body -> Right (parseSbclVersionFloor body)
        )
    _ -> pure (Left (PlanFailed "DepsAndAssets Sbcl requires a GitHub update source"))

------------------------------------------------------------------------
-- Uv
------------------------------------------------------------------------

planUv ::
  DepsPlanOps ->
  PlanProgress ->
  UpdateSource ->
  Maybe FilePath ->
  [EbuildVersion] ->
  [Text] ->
  IO (Either PlanError RuntimeLanePlan)
planUv ops progress src mSub =
  planPythonTags ops progress src "Uv" probeOne
  where
    probeOne inv owner repo pv tag = do
      lockRes <- fetchUvFile ops owner repo tag mSub "uv.lock"
      case lockRes of
        UvMissing ->
          pure (Left (PlanProbeFailed ("uv.lock is missing at tag " <> tag)))
        UvFailed err -> pure (Left (PlanProbeFailed err))
        UvBody body ->
          case parseUvLock body of
            Left err ->
              pure (Left (PlanProbeFailed (err <> " at tag " <> tag)))
            Right lock -> do
              spec <- requiresPythonOf ops owner repo tag mSub (lockRequiresPython lock)
              synced <- syncedSlots inv owner repo tag spec
              pure $ case synced of
                Left err -> Left (PlanProbeFailed err)
                Right ok ->
                  Right
                    UvCandidate
                      { ucPV = pv,
                        ucTag = tag,
                        ucRequires = spec,
                        ucSynced = ok
                      }
    syncedSlots inv owner repo tag mSpec =
      case mSpec >>= either (const Nothing) Just . parseRequiresPython of
        Nothing -> pure (Right Set.empty)
        Just clauses ->
          let slots = slotsInProbeOrder inv clauses
           in if null slots
                then pure (Right Set.empty)
                else dpoProbeUvSync ops owner repo tag mSub slots

-- | Newest-first walk over a Python source's raw tags, shared by Uv and Pdm.
planPythonTags ::
  DepsPlanOps ->
  PlanProgress ->
  UpdateSource ->
  -- | Ecosystem name for error messages.
  Text ->
  -- | Probe one version: inventory, owner, repo, PV, raw tag.
  (PythonSlotInventory -> Text -> Text -> EbuildVersion -> Text -> IO (Either PlanError UvCandidate)) ->
  [EbuildVersion] ->
  [Text] ->
  IO (Either PlanError RuntimeLanePlan)
planPythonTags ops progress src ecoName probeOne locals allowlist =
  case src of
    GitHub owner repo _prefix -> do
      ppOnCeilingsStart progress
      invE <- discoverPythonSlotInventory (dpoGentooTree ops)
      case invE of
        Left err -> pure (Left (PlanCeilingFailed err))
        Right inv -> do
          ppOnCeilingsDone progress
          ppOnListStart progress
          listedE <- withWorkSlot (dpoWorkBudget ops) (dpoListVersions ops src)
          case listedE of
            Left err -> pure (Left (PlanListVersionsFailed err))
            Right listed -> do
              ppOnListDone progress (length listed)
              walked <- case orderedTags listed of
                Left err -> pure ([], Left err)
                Right ordered -> do
                  ppOnProbeStart progress
                  (skipped, result) <- walk inv owner repo listed [] [] ordered
                  (skipped,) <$> traverse (\plan -> plan <$ ppOnProbeDone progress) result
              withUpstreamTags (dpoReleases ops) progress src locals listed walked
    _ -> pure (Left (PlanFailed ("DepsAndAssets " <> ecoName <> " requires a GitHub update source")))
  where
    orderedTags listed = do
      pairs <- either (Left . PlanFailed) Right (collateVersionTags listed)
      wanted <- filterCandidateVersions locals (map fst pairs)
      case missingTag wanted pairs of
        Just pv -> Left (PlanFailed ("no git tag parses to PV " <> renderPV pv))
        Nothing -> Right (sortNewestFirstPairs pairs wanted)
    planSoFar inv acc = planUvFromCandidates inv allowlist locals (reverse acc)
    walk inv _ _ _ skipped acc [] = pure (reverse skipped, planSoFar inv acc)
    walk inv owner repo listed skipped acc ((pv, tag) : rest) = do
      gated <- gateVersion (dpoReleases ops) src locals listed pv
      case gated of
        Left err -> pure (reverse skipped, Left (PlanProbeFailed err))
        Right (SkipVersion skip) -> walk inv owner repo listed (skip : skipped) acc rest
        Right TryVersion -> do
          one <- withWorkSlot (dpoWorkBudget ops) (probeOne inv owner repo pv tag)
          case one of
            Left err -> pure (reverse skipped, Left err)
            Right cand -> do
              ppOnRequirement progress pv (("Python " <>) <$> ucRequires cand)
              let acc' = cand : acc
              case planSoFar inv acc' of
                Right plan
                  | all (isJust . ltPackagePV) (glpLanes plan) ->
                      pure (reverse skipped, Right plan)
                _ -> walk inv owner repo listed skipped acc' rest

-- | The lock's Python requirement, else the one in @pyproject.toml@. One that
-- does not parse counts as none.
requiresPythonOf ::
  DepsPlanOps -> Text -> Text -> Text -> Maybe FilePath -> Maybe Text -> IO (Maybe Text)
requiresPythonOf ops owner repo tag mSub = \case
  Just req -> pure (acceptSpec req)
  Nothing -> do
    py <- fetchUvFile ops owner repo tag mSub "pyproject.toml"
    pure $ case py of
      UvBody body ->
        case parsePyprojectRequiresPython body of
          Right (Just req) -> acceptSpec req
          _ -> Nothing
      _ -> Nothing
  where
    acceptSpec req = either (const Nothing) (const (Just req)) (parseRequiresPython req)

missingTag :: [EbuildVersion] -> [(EbuildVersion, Text)] -> Maybe EbuildVersion
missingTag wanted pairs =
  case [pv | pv <- wanted, not (any (\(p, _) -> samePV p pv) pairs)] of
    (pv : _) -> Just pv
    [] -> Nothing

sortNewestFirstPairs ::
  [(EbuildVersion, Text)] ->
  [EbuildVersion] ->
  [(EbuildVersion, Text)]
sortNewestFirstPairs pairs wanted =
  [ (pv, tag)
  | pv <- sortNewestFirst wanted,
    (p, tag) <- pairs,
    samePV p pv
  ]

-- | Body of a fetched source file, or why there is none.
data UvFetch = UvMissing | UvFailed Text | UvBody Text

fetchUvFile ::
  DepsPlanOps ->
  Text ->
  Text ->
  Text ->
  Maybe FilePath ->
  FilePath ->
  IO UvFetch
fetchUvFile ops owner repo tag mSub file =
  dpoFetchUvFile ops owner repo tag (maybe file (</> file) mSub)

fetchUvFileAtTag :: Manager -> Maybe Text -> Text -> Text -> Text -> FilePath -> IO UvFetch
fetchUvFileAtTag mgr mToken owner repo tag rel =
  fetchUvUrl mgr mToken $
    "https://raw.githubusercontent.com/"
      <> T.unpack owner
      <> "/"
      <> T.unpack repo
      <> "/"
      <> T.unpack tag
      <> "/"
      <> rel

fetchUvUrl :: Manager -> Maybe Text -> String -> IO UvFetch
fetchUvUrl mgr mToken url = do
  req0 <- parseRequest url
  let req =
        req0
          { method = "GET",
            requestHeaders =
              [ ("User-Agent", "mndz-overlay-manager"),
                ("Accept", "text/plain")
              ]
                <> case mToken of
                  Just t -> [("Authorization", "Bearer " <> TE.encodeUtf8 t)]
                  Nothing -> []
          }
  eres <-
    (Right <$> httpLbs req mgr)
      `catch` \(e :: SomeException) -> pure (Left (T.pack (show e)))
  pure $ case eres of
    Left err -> UvFailed err
    Right resp ->
      let code = statusCode (responseStatus resp)
       in if code >= 200 && code < 300
            then UvBody (TE.decodeUtf8 (BL.toStrict (responseBody resp)))
            else
              if code == 404
                then UvMissing
                else UvFailed ("HTTP " <> T.pack (show code) <> " from " <> T.pack url)

------------------------------------------------------------------------
-- Pdm
------------------------------------------------------------------------

-- | Same tag walk as Uv. The recorded slot is the head of the probe order
-- for @requires-python@. This does not call @uv python find@ or @pdm@.
planPdm ::
  DepsPlanOps ->
  PlanProgress ->
  UpdateSource ->
  Maybe FilePath ->
  [EbuildVersion] ->
  [Text] ->
  IO (Either PlanError RuntimeLanePlan)
planPdm ops progress src mSub =
  planPythonTags ops progress src "Pdm" probeOne
  where
    probeOne inv owner repo pv tag = do
      lockRes <- fetchUvFile ops owner repo tag mSub "pdm.lock"
      case lockRes of
        UvMissing ->
          pure (Left (PlanProbeFailed ("pdm.lock is missing at tag " <> tag)))
        UvFailed err -> pure (Left (PlanProbeFailed err))
        UvBody body ->
          case parsePdmLock body of
            Left err ->
              pure (Left (PlanProbeFailed (err <> " at tag " <> tag)))
            Right lock -> do
              spec <- requiresPythonOf ops owner repo tag mSub (pdmLockRequiresPython lock)
              pure . Right $
                UvCandidate
                  { ucPV = pv,
                    ucTag = tag,
                    ucRequires = spec,
                    ucSynced = pdmRecordedSync inv spec
                  }

------------------------------------------------------------------------
-- Shared spine
------------------------------------------------------------------------

planWith ::
  DepsPlanOps ->
  PlanProgress ->
  UpdateSource ->
  [EbuildVersion] ->
  [Text] ->
  IO (Either Text RuntimeCeilings) ->
  (EbuildVersion -> IO (Either PlanError (Maybe Text))) ->
  IO (Either PlanError RuntimeLanePlan)
planWith ops progress src locals allowlist discoverCeilings fetchReq = do
  ppOnCeilingsStart progress
  ceilingsResult <- discoverCeilings
  case ceilingsResult of
    Left err -> pure (Left (PlanCeilingFailed err))
    Right ceilings -> do
      ppOnCeilingsDone progress
      ppOnListStart progress
      versResult <-
        withWorkSlot (dpoWorkBudget ops) $
          dpoListVersions ops src
      case versResult of
        Left err -> pure (Left (PlanListVersionsFailed err))
        Right listed -> do
          let versions = nubOrd (map upVersion listed)
          ppOnListDone progress (length versions)
          case filterCandidateVersions locals versions of
            Left err -> pure (Left err)
            Right candidatePVs -> do
              let ordered = sortNewestFirst candidatePVs
                  restricted = restrictCeilings allowlist ceilings
              (skipped, candResult) <-
                buildCandidates
                  ops
                  progress
                  restricted
                  (gateVersion (dpoReleases ops) src locals listed)
                  ordered
                  fetchReq
              withUpstreamTags (dpoReleases ops) progress src locals listed . (skipped,) $ do
                targets <- selectAllLaneTargets restricted <$> candResult
                let plan =
                      planFromTargetsWithAtomFor
                        allowlist
                        (rcAtom ceilings)
                        targets
                if null (glpUniquePVs plan)
                  then Left PlanZeroPlannedPVs
                  else Right plan

discoverCeilingsCached ::
  MVar (Maybe RuntimeCeilings) ->
  IO (Either Text RuntimeCeilings) ->
  IO (Either Text RuntimeCeilings)
discoverCeilingsCached cacheVar discover = do
  cached <- readMVar cacheVar
  case cached of
    Just c -> pure (Right c)
    Nothing -> do
      result <- discover
      case result of
        Left err -> pure (Left err)
        Right c -> do
          modifyMVar_ cacheVar $ \m ->
            pure $ case m of
              Just existing -> Just existing
              Nothing -> Just c
          final <- readMVar cacheVar
          pure $ case final of
            Just c' -> Right c'
            Nothing -> Right c

-- | Newest-first probes until every ceilinged lane has a target. The versions
-- the release gate skipped are returned with the result.
buildCandidates ::
  DepsPlanOps ->
  PlanProgress ->
  RuntimeCeilings ->
  (EbuildVersion -> IO (Either Text VersionGate)) ->
  [EbuildVersion] ->
  (EbuildVersion -> IO (Either PlanError (Maybe Text))) ->
  IO ([SkippedVersion], Either PlanError [VersionCandidate])
buildCandidates ops progress ceilings gate versions fetchReq = do
  ppOnProbeStart progress
  (skipped, result) <- walk [] [] versions
  (skipped,) <$> traverse (\candidates -> candidates <$ ppOnProbeDone progress) result
  where
    walk skipped acc [] = pure (reverse skipped, Right (reverse acc))
    walk skipped acc (pv : rest)
      | allCeilingedLanesFilled ceilings acc = pure (reverse skipped, Right (reverse acc))
      | otherwise = do
          gated <- gate pv
          case gated of
            Left err -> pure (reverse skipped, Left (PlanProbeFailed err))
            Right (SkipVersion skip) -> walk (skip : skipped) acc rest
            Right TryVersion -> do
              oneResult <- withWorkSlot (dpoWorkBudget ops) (fetchReq pv)
              case oneResult of
                Left err -> pure (reverse skipped, Left err)
                Right mReq -> do
                  ppOnRequirement progress pv (((rcAtom ceilings <> " ") <>) <$> mReq)
                  walk
                    skipped
                    ( VersionCandidate
                        { vcPV = stripRev pv,
                          vcGoReq = mReq
                        }
                        : acc
                    )
                    rest

allCeilingedLanesFilled :: RuntimeCeilings -> [VersionCandidate] -> Bool
allCeilingedLanesFilled ceilings candidates =
  all laneOk (selectAllLaneTargets ceilings candidates)
  where
    laneOk t = case ltCeiling t of
      Nothing -> True
      Just _ -> isJust (ltPackagePV t)

sortNewestFirst :: [EbuildVersion] -> [EbuildVersion]
sortNewestFirst =
  sortBy
    ( \a b ->
        case comparePV a b of
          Just LT -> GT
          Just GT -> LT
          Just EQ -> EQ
          Nothing -> compare (show b) (show a)
    )

stripRev :: EbuildVersion -> EbuildVersion
stripRev (Numeric comps _) = Numeric comps Nothing
stripRev r = r

fetchBunEnginesAtTag ::
  Manager ->
  Maybe Text ->
  Text ->
  Text ->
  Text ->
  Text ->
  IO (Either Text BunProbe)
fetchBunEnginesAtTag mgr mToken owner repo prefix pv = do
  let tag = versionTag prefix pv
      url =
        "https://raw.githubusercontent.com/"
          <> T.unpack owner
          <> "/"
          <> T.unpack repo
          <> "/"
          <> T.unpack tag
          <> "/package.json"
  req0 <- parseRequest url
  let req =
        req0
          { method = "GET",
            requestHeaders =
              [ ("User-Agent", "mndz-overlay-manager"),
                ("Accept", "application/json")
              ]
                <> case mToken of
                  Just t -> [("Authorization", "Bearer " <> TE.encodeUtf8 t)]
                  Nothing -> []
          }
  eres <-
    (Right <$> httpLbs req mgr)
      `catch` \(e :: SomeException) -> pure (Left (T.pack (show e)))
  pure $ case eres of
    Left err -> Left err
    Right resp ->
      let code = statusCode (responseStatus resp)
       in if code >= 200 && code < 300
            then
              let txt = TE.decodeUtf8 (BL.toStrict (responseBody resp))
               in case parseBunProbeFromPackageJson txt of
                    Just p -> Right p
                    Nothing ->
                      Left
                        ( "missing or unparseable engines.bun / packageManager bun@ for "
                            <> owner
                            <> "/"
                            <> repo
                            <> "@"
                            <> tag
                        )
            else Left ("HTTP " <> T.pack (show code) <> " from " <> T.pack url)

fetchCargoTomlAtTag ::
  Manager ->
  Maybe Text ->
  Text ->
  Text ->
  Text ->
  Text ->
  Maybe FilePath ->
  IO CargoTomlFetch
fetchCargoTomlAtTag mgr mToken owner repo prefix pv mSub = do
  let tag = versionTag prefix pv
      subPath = case mSub of
        Nothing -> "Cargo.toml"
        Just sub -> sub </> "Cargo.toml"
      url =
        "https://raw.githubusercontent.com/"
          <> T.unpack owner
          <> "/"
          <> T.unpack repo
          <> "/"
          <> T.unpack tag
          <> "/"
          <> subPath
  fetchCargoTomlUrl mgr mToken url

fetchRustToolchainAtTag ::
  Manager ->
  Maybe Text ->
  Text ->
  Text ->
  Text ->
  Text ->
  Maybe FilePath ->
  IO CargoTomlFetch
fetchRustToolchainAtTag mgr mToken owner repo prefix pv mSub = do
  let tag = versionTag prefix pv
      subPath = case mSub of
        Nothing -> "rust-toolchain.toml"
        Just sub -> sub </> "rust-toolchain.toml"
      url =
        "https://raw.githubusercontent.com/"
          <> T.unpack owner
          <> "/"
          <> T.unpack repo
          <> "/"
          <> T.unpack tag
          <> "/"
          <> subPath
  fetchCargoTomlUrl mgr mToken url

fetchCargoTomlUrl :: Manager -> Maybe Text -> String -> IO CargoTomlFetch
fetchCargoTomlUrl mgr mToken url = do
  req0 <- parseRequest url
  let req =
        req0
          { method = "GET",
            requestHeaders =
              [ ("User-Agent", "mndz-overlay-manager"),
                ("Accept", "text/plain")
              ]
                <> case mToken of
                  Just t -> [("Authorization", "Bearer " <> TE.encodeUtf8 t)]
                  Nothing -> []
          }
  eres <-
    (Right <$> httpLbs req mgr)
      `catch` \(e :: SomeException) -> pure (Left (T.pack (show e)))
  pure $ case eres of
    Left err -> CargoTomlError err
    Right resp ->
      let code = statusCode (responseStatus resp)
       in if code >= 200 && code < 300
            then CargoTomlBody (TE.decodeUtf8 (BL.toStrict (responseBody resp)))
            else
              if code == 404
                then CargoTomlMissing
                else CargoTomlError ("HTTP " <> T.pack (show code) <> " from " <> T.pack url)

fetchSbclVersionAtTag ::
  Manager ->
  Maybe Text ->
  Text ->
  Text ->
  Text ->
  Text ->
  IO (Either Text Text)
fetchSbclVersionAtTag mgr mToken owner repo prefix pv = do
  let tag = versionTag prefix pv
      url =
        "https://raw.githubusercontent.com/"
          <> T.unpack owner
          <> "/"
          <> T.unpack repo
          <> "/"
          <> T.unpack tag
          <> "/sbcl.version"
  fetchRawGithubFile mgr mToken url

fetchRawGithubFile ::
  Manager ->
  Maybe Text ->
  String ->
  IO (Either Text Text)
fetchRawGithubFile mgr mToken url = do
  req0 <- parseRequest url
  let req =
        req0
          { method = "GET",
            requestHeaders =
              [ ("User-Agent", "mndz-overlay-manager"),
                ("Accept", "text/plain")
              ]
                <> case mToken of
                  Just t -> [("Authorization", "Bearer " <> TE.encodeUtf8 t)]
                  Nothing -> []
          }
  eres <-
    (Right <$> httpLbs req mgr)
      `catch` \(e :: SomeException) -> pure (Left (T.pack (show e)))
  pure $ case eres of
    Left err -> Left err
    Right resp ->
      let code = statusCode (responseStatus resp)
       in if code >= 200 && code < 300
            then Right (TE.decodeUtf8 (BL.toStrict (responseBody resp)))
            else Left ("HTTP " <> T.pack (show code) <> " from " <> T.pack url)
