{-# LANGUAGE OverloadedStrings #-}

module Update.Deps.Plan
  ( DepsPlanOps (..),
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
    discoverPythonSlots,
    withListVersionsSuccessCache,
    PlanProgress (..),
    noopPlanProgress,
  )
where

import Control.Concurrent.MVar (MVar, modifyMVar, modifyMVar_, newMVar, readMVar, withMVar)
import Data.Bifunctor (bimap, first)
import Data.Containers.ListUtils (nubOrd)
import Data.Foldable (for_)
import Data.Functor ((<&>))
import Data.List (sortBy)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, listToMaybe, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Metrics.Core (Metrics, noopMetrics)
import Metrics.Process (timedRunner)
import Overlay.Types (Ebuild)
import Overlay.Version (EbuildVersion (..), newestFirst, renderPV, renderPVNoRev, samePV)
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import Update.Architectures.Plan (ReadEbuildRule)
import Update.Bun.Cache
  ( BunProbe (..),
    minimumBunProbe,
    parseBunProbeFromPackageJson,
  )
import Update.Cargo.Msrv
  ( TagFloorResult (..),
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
    versionTag,
  )
import Update.Go.ModFetch
  ( GoModFetcher,
    GoModKey (..),
    fetchGoModAtTag,
    fetchGoReq,
  )
import Update.Http (HttpLbs, httpLbsEither, newHttpClient)
import Update.Npm.Cache
  ( NpmEngines,
    fetchNpmEnginesNodeHttpLbs,
    listNpmVersionsHttpLbs,
    resolveNpmNodeRequirement,
  )
import Update.OverlayTree (withNewTreeLock)
import Update.Pdm.Lock (parsePdmLock, pdmLockRequiresPython)
import Update.Process (productionCommandRunner)
import Update.Requirement (Requirement (..), UnreadableVersion (..))
import Update.Runtime.Ceilings
  ( RuntimeCeilings (..),
    Skipping,
    discoverBunBinCeilings,
    discoverGoCeilingsWith,
    discoverNodejsCeilingsWith,
    discoverRustUnionCeilingsWith,
    discoverSbclCeilingsWith,
  )
import Update.Runtime.Lanes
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
import Update.Sbcl.Deps (sbclRequirement)
import Update.TagGuard (VersionGate (..), collectUpstreamTags, gateVersion, newestLocalDate)
import Update.Types (EcosystemSpec (..), PackageKey, UpdateSource (..))
import Update.UpstreamFile (UpstreamFile (..), fetchFileAtTag, newUpstreamFiles, noteCachedTags, noteListedTags)
import Update.UpstreamStore (UpstreamStore)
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
    -- | Told of the tags in a cached plan, so that its files are read at the
    -- commits it was made from.
    dpoOnCachedTags :: UpdateSource -> [UpstreamVersion] -> IO (),
    -- | The same for the versions that planning passed over because their
    -- requirement cannot be read.
    dpoOnUnreadable :: PackageKey -> Bool -> [UnreadableVersion] -> IO (),
    -- | Told why a package that needs work, or fails, does not get the newest
    -- version that an architecture has.
    dpoOnWaiting :: PackageKey -> Text -> IO (),
    -- | Told of the ebuilds in the managed Gentoo tree that ceiling discovery
    -- left out because they cannot be read. One file can come up more than once
    -- in a run.
    dpoOnSkippedEbuilds :: [Text] -> IO (),
    -- | Whether an unreadable version in the overlay fails the plan. Off only
    -- for @rebuild@, which plans nothing else and explains each version itself.
    dpoUnreadableLocalFails :: Bool,
    dpoFetchGoMod :: GoModFetcher,
    dpoFetchNpmEngines :: Text -> Text -> IO (Either Text NpmEngines),
    dpoFetchBunEngines :: Text -> Text -> Text -> Text -> IO (Either Text (Requirement BunProbe)),
    -- | Fetch package Cargo.toml body at tag for rust-version probe.
    dpoFetchCargoToml :: Text -> Text -> Text -> Text -> Maybe FilePath -> IO UpstreamFile,
    -- | Fetch rust-toolchain.toml at tag (lock subdir then repository root).
    dpoFetchRustToolchain :: Text -> Text -> Text -> Text -> Maybe FilePath -> IO UpstreamFile,
    -- | Fetch @sbcl.version@ body at tag for SBCL floor probe.
    dpoFetchSbclVersion :: Text -> Text -> Text -> Text -> IO UpstreamFile,
    dpoGoCeilingsCache :: MVar (Maybe RuntimeCeilings),
    dpoNodeCeilingsCache :: MVar (Maybe RuntimeCeilings),
    dpoBunCeilingsCache :: MVar (Maybe RuntimeCeilings),
    dpoRustCeilingsCache :: MVar (Maybe RuntimeCeilings),
    dpoSbclCeilingsCache :: MVar (Maybe RuntimeCeilings),
    dpoOverlayRoot :: Maybe FilePath,
    -- | Reads what decides the architectures of an ebuild.
    dpoReadEbuildRule :: ReadEbuildRule,
    -- | Fetch a repository file: owner, repo, raw tag, path.
    dpoFetchFile :: Text -> Text -> Text -> FilePath -> IO UpstreamFile,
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

-- | Progress hooks for planning a @DepsAndAssets@ package.
data PlanProgress = PlanProgress
  { ppOnCeilingsStart :: IO (),
    ppOnCeilingsDone :: IO (),
    ppOnListStart :: IO (),
    -- | Called with the number of listed versions once listing succeeded.
    ppOnListDone :: Int -> IO (),
    ppOnProbeStart :: IO (),
    -- | Called once when the walk over the versions' requirements succeeded,
    -- also when it stopped early.
    ppOnProbeDone :: IO (),
    -- | Called once for a GitHub source after its tags were listed, also when
    -- planning then fails and there is no plan to carry them.
    ppOnUpstreamTags :: UpstreamTags -> IO (),
    -- | Called once with the versions passed over because their requirement
    -- cannot be read, newest first, also when planning then fails.
    ppOnUnreadable :: [UnreadableVersion] -> IO (),
    -- | Called for each probed version with what it needs, such as
    -- @dev-lang\/go 1.26.5@, or 'Nothing' when that could not be read.
    ppOnRequirement :: EbuildVersion -> Maybe Text -> IO ()
  }

noopPlanProgress :: PlanProgress
noopPlanProgress =
  PlanProgress
    { ppOnCeilingsStart = pure (),
      ppOnCeilingsDone = pure (),
      ppOnListStart = pure (),
      ppOnListDone = \_ -> pure (),
      ppOnProbeStart = pure (),
      ppOnProbeDone = pure (),
      ppOnUpstreamTags = \_ -> pure (),
      ppOnUnreadable = \_ -> pure (),
      ppOnRequirement = \_ _ -> pure ()
    }

-- | Process-lifetime memo of successful version lists. Failures are not stored.
--
-- The cache lock is not held across the network fetch on miss. First successful
-- insert wins on same-key races.
withListVersionsSuccessCache ::
  (UpdateSource -> IO (Either Text [UpstreamVersion])) ->
  IO (UpdateSource -> IO (Either Text [UpstreamVersion]))
withListVersionsSuccessCache base = do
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

productionDepsPlanOps :: ReadEbuildRule -> UpstreamStore -> FilePath -> Maybe Text -> Maybe FilePath -> IO DepsPlanOps
productionDepsPlanOps readRule store gentooTree mToken mOverlay = do
  latch <- newGitHubLatch
  client <- newHttpClient noopMetrics
  productionDepsPlanOpsWithLatch noopMetrics (httpLbsEither client) latch readRule store gentooTree mToken mOverlay

productionDepsPlanOpsWithLatch ::
  Metrics ->
  HttpLbs ->
  GitHubLatch ->
  ReadEbuildRule ->
  UpstreamStore ->
  -- | Managed Gentoo tree root.
  FilePath ->
  Maybe Text ->
  Maybe FilePath ->
  IO DepsPlanOps
productionDepsPlanOpsWithLatch m http latch readRule store gentooTree mToken mOverlay = do
  files <- newUpstreamFiles m http latch mToken store
  let atVersion owner repo prefix = fetchFileAtTag files owner repo . versionTag prefix
  cachedList <- withListVersionsSuccessCache $ \src -> do
    listed <- listUpstreamVersions latch http mToken src
    listed <$ for_ listed (noteListedTags files src)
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
        dpoOnCachedTags = noteCachedTags files,
        dpoOnUnreadable = \_ _ _ -> pure (),
        dpoOnWaiting = \_ _ -> pure (),
        dpoOnSkippedEbuilds = \_ -> pure (),
        dpoUnreadableLocalFails = True,
        dpoReleases = githubReleaseLookup latch http mToken,
        dpoFetchGoMod = fetchGoModAtTag files,
        dpoFetchNpmEngines = fetchNpmEnginesNodeHttpLbs http,
        dpoFetchBunEngines = fetchBunEnginesAtTag atVersion,
        dpoFetchCargoToml = \owner repo prefix pv -> atVersion owner repo prefix pv . inSub "Cargo.toml",
        dpoFetchRustToolchain = \owner repo prefix pv -> atVersion owner repo prefix pv . inSub "rust-toolchain.toml",
        dpoFetchSbclVersion = \owner repo prefix pv -> atVersion owner repo prefix pv "sbcl.version",
        dpoGoCeilingsCache = goCache,
        dpoNodeCeilingsCache = nodeCache,
        dpoBunCeilingsCache = bunCache,
        dpoRustCeilingsCache = rustCache,
        dpoSbclCeilingsCache = sbclCache,
        dpoOverlayRoot = mOverlay,
        dpoReadEbuildRule = readRule,
        dpoFetchFile = fetchFileAtTag files,
        dpoProbeUvSync = productionProbeUvSync (timedRunner m productionCommandRunner)
      }

-- | Every version a deps source offers, newest first.
listUpstreamVersions :: GitHubLatch -> HttpLbs -> Maybe Text -> UpdateSource -> IO (Either Text [UpstreamVersion])
listUpstreamVersions latch http mToken src = case src of
  GitHub {} -> listGitHubVersionsWithHttpLbsOn latch http mToken src
  Npm pkg -> fmap (map untaggedVersion) <$> listNpmVersionsHttpLbs http pkg
  _ -> pure (Left "unsupported update source for deps planning")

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
        (discoverCeilingsCached (dpoGoCeilingsCache ops) (gentooCeilings ops discoverGoCeilingsWith))
        ( \pv -> do
            let tag = versionTag prefix (renderPVNoRev pv)
                key =
                  GoModKey
                    { gmkOwner = owner,
                      gmkRepo = repo,
                      gmkTag = tag,
                      gmkSubdir = mSub
                    }
            first PlanProbeFailed <$> fetchGoReq (dpoFetchGoMod ops) key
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
            (gentooCeilings ops discoverNodejsCeilingsWith)
        )
        ( \pv -> do
            eres <- dpoFetchNpmEngines ops npmPkg (renderPVNoRev pv)
            pure (first PlanProbeFailed (eres >>= (`resolveNpmNodeRequirement` mDonor)))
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
  IO (Either PlanError (Requirement Text))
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
    Right (Readable probe) -> Right (Readable (bunProbeMinimum probe))
    Right (Unreadable reason) -> Right (Unreadable reason)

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
      result <-
        planWith
          ops
          progress
          src
          locals
          allowlist
          ( discoverCeilingsCached
              (dpoRustCeilingsCache ops)
              (gentooCeilings ops discoverRustUnionCeilingsWith)
          )
          ( \pv -> do
              let pvText = renderPVNoRev pv
              probed <-
                probePolicyTagFloor mPkgSub mLockSub Nothing (dpoFetchCargoToml ops owner repo prefix pvText)
              case probed of
                TagFloorFailed err -> pure (Left (PlanProbeFailed err))
                TagFloorIncomplete reasons _ ->
                  -- Incomplete is not a parseable requirement; do not persist.
                  pure (Right (Unreadable (fromMaybe "incomplete Cargo.toml tree" (listToMaybe reasons))))
                TagFloorComplete mFloor prov -> do
                  applied <-
                    applyRustToolchainFloor
                      mLockSub
                      (dpoFetchRustToolchain ops owner repo prefix pvText)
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
                      pure (Right (Readable (fromMaybe "0.0.0" mFloor')))
          )
      case result of
        Left err -> pure (Left err)
        Right plan -> do
          snaps <- readMVar snapsVar
          let selected = mapMaybe (`lookupSnap` snaps) (rlpUniquePVs plan)
              policy = cargoFloorPolicyKey prefix mPkgSub mLockSub
          pure (Right (withCargoTagFloors selected policy plan))
    _ -> pure (Left (PlanFailed "DepsAndAssets Cargo requires a GitHub update source"))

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
            (gentooCeilings ops discoverSbclCeilingsWith)
        )
        ( \pv -> do
            fetched <-
              dpoFetchSbclVersion
                ops
                owner
                repo
                prefix
                (renderPVNoRev pv)
            pure (first PlanProbeFailed (sbclRequirement (versionTag prefix (renderPVNoRev pv)) fetched))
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
      lockRes <- fetchSubFile ops owner repo tag mSub "uv.lock"
      case lockRes of
        FileMissing ->
          pure (Left (PlanProbeFailed ("uv.lock is missing at tag " <> tag)))
        FileFailed err -> pure (Left (PlanProbeFailed err))
        FileBody body ->
          case parseUvLock body of
            Left err ->
              pure (Left (PlanProbeFailed (err <> " at tag " <> tag)))
            Right lock ->
              requiresPythonOf ops owner repo tag mSub "uv.lock" (lockRequiresPython lock) >>= \case
                Left err -> pure (Left err)
                Right (Unreadable reason) -> pure (Right (Unreadable reason))
                Right (Readable spec) -> do
                  synced <- syncedSlots inv owner repo tag spec
                  pure (bimap PlanProbeFailed (Readable . UvCandidate pv tag (Just spec)) synced)
    syncedSlots inv owner repo tag spec =
      case slotsInProbeOrder inv <$> parseRequiresPython spec of
        Right slots@(_ : _) -> dpoProbeUvSync ops owner repo tag mSub slots
        _ -> pure (Right Set.empty)

-- | Versions a walk did not plan, newest first.
data PassedOver = PassedOver
  { psUnreleased :: [SkippedVersion],
    psUnreadable :: [UnreadableVersion]
  }

instance Semigroup PassedOver where
  PassedOver a b <> PassedOver c d = PassedOver (a <> c) (b <> d)

instance Monoid PassedOver where
  mempty = PassedOver [] []

passUnreleased :: SkippedVersion -> PassedOver
passUnreleased skip = mempty {psUnreleased = [skip]}

-- | What a walk does with a version whose requirement cannot be read, and why
-- it cannot: pass over a new version, but fail on one in the overlay, since
-- planning without it would remove its ebuild.
passUnreadable ::
  -- | Whether an unreadable local version fails the plan.
  Bool ->
  -- | Local non-live versions.
  [EbuildVersion] ->
  EbuildVersion ->
  Text ->
  Either PlanError PassedOver
passUnreadable localFails locals pv reason
  | localFails, any (\local -> local == pv || samePV local pv) locals = Left (PlanProbeFailed ("cannot read what " <> renderPVNoRev pv <> " in the overlay needs: " <> reason))
  | otherwise = Right mempty {psUnreadable = [UnreadableVersion {urVersion = pv, urReason = reason}]}

-- | Finish planning a source whose versions were listed: report the versions
-- that were passed over and what was learned about its tags, and store both in
-- the plan. Sources other than GitHub have no tags.
finishPlan ::
  ReleaseLookup ->
  PlanProgress ->
  UpdateSource ->
  -- | Local non-live versions.
  [EbuildVersion] ->
  [UpstreamVersion] ->
  (PassedOver, Either PlanError RuntimeLanePlan) ->
  IO (Either PlanError RuntimeLanePlan)
finishPlan releases progress src locals listed (passed, result) = do
  mTags <- case src of
    GitHub {} -> do
      let skipped = psUnreleased passed
          planned = either (const []) rlpUniquePVs result
      localDate <- if null skipped then pure Nothing else newestLocalDate releases src locals listed
      let tags = collectUpstreamTags (locals <> planned) listed skipped localDate
      ppOnUpstreamTags progress tags
      pure (Just tags)
    _ -> pure Nothing
  ppOnUnreadable progress (psUnreadable passed)
  pure (fmap (\plan -> plan {rlpUpstreamTags = mTags, rlpUnreadable = Just (psUnreadable passed)}) result)

-- | Newest-first walk over a Python source's raw tags, shared by Uv and Pdm.
planPythonTags ::
  DepsPlanOps ->
  PlanProgress ->
  UpdateSource ->
  -- | Ecosystem name for error messages.
  Text ->
  -- | Probe one version: inventory, owner, repo, PV, raw tag.
  (PythonSlotInventory -> Text -> Text -> EbuildVersion -> Text -> IO (Either PlanError (Requirement UvCandidate))) ->
  [EbuildVersion] ->
  [Text] ->
  IO (Either PlanError RuntimeLanePlan)
planPythonTags ops progress src ecoName probeOne locals allowlist =
  case src of
    GitHub owner repo _prefix -> do
      ppOnCeilingsStart progress
      invE <- discoverPythonSlots ops
      case invE of
        Left err -> pure (Left (PlanCeilingFailed err))
        Right inv -> do
          ppOnCeilingsDone progress
          ppOnListStart progress
          listedE <- dpoListVersions ops src
          case listedE of
            Left err -> pure (Left (PlanListVersionsFailed err))
            Right listed -> do
              ppOnListDone progress (length listed)
              walked <- case orderedTags listed of
                Left err -> pure (mempty, Left err)
                Right ordered -> do
                  ppOnProbeStart progress
                  (passed, result) <- walk inv owner repo listed mempty [] ordered
                  (passed,) <$> traverse (\plan -> plan <$ ppOnProbeDone progress) result
              finishPlan (dpoReleases ops) progress src locals listed walked
    _ -> pure (Left (PlanFailed ("DepsAndAssets " <> ecoName <> " requires a GitHub update source")))
  where
    orderedTags listed = do
      pairs <- either (Left . PlanFailed) Right (collateVersionTags listed)
      wanted <- filterCandidateVersions locals (map fst pairs)
      case missingTag wanted pairs of
        Just pv -> Left (PlanFailed ("no git tag parses to PV " <> renderPV pv))
        Nothing -> Right (sortNewestFirstPairs pairs wanted)
    planSoFar inv acc = planUvFromCandidates inv allowlist locals (reverse acc)
    walk inv _ _ _ passed acc [] = pure (passed, planSoFar inv acc)
    walk inv owner repo listed passed acc ((pv, tag) : rest) = do
      gated <- gateVersion (dpoReleases ops) src locals listed pv
      case gated of
        Left err -> pure (passed, Left (PlanProbeFailed err))
        Right (SkipVersion skip) -> walk inv owner repo listed (passed <> passUnreleased skip) acc rest
        Right TryVersion -> do
          one <- probeOne inv owner repo pv tag
          case one of
            Left err -> pure (passed, Left err)
            Right (Unreadable reason) -> do
              ppOnRequirement progress pv Nothing
              case passUnreadable (dpoUnreadableLocalFails ops) locals pv reason of
                Left err -> pure (passed, Left err)
                Right more ->
                  walk inv owner repo listed (passed <> more) (UvCandidate pv tag Nothing Set.empty : acc) rest
            Right (Readable cand) -> do
              ppOnRequirement progress pv (("Python " <>) <$> ucRequires cand)
              let acc' = cand : acc
              case planSoFar inv acc' of
                Right plan
                  | all (isJust . ltPackagePV) (rlpLanes plan) ->
                      pure (passed, Right plan)
                _ -> walk inv owner repo listed passed acc' rest

-- | The lock's Python requirement, else the one in @pyproject.toml@. A
-- @pyproject.toml@ that could not be fetched is an error.
requiresPythonOf ::
  DepsPlanOps ->
  Text ->
  Text ->
  Text ->
  Maybe FilePath ->
  -- | Name of the lock file.
  Text ->
  Maybe Text ->
  IO (Either PlanError (Requirement Text))
requiresPythonOf ops owner repo tag mSub lockName = \case
  Just req -> pure (Right (checked req))
  Nothing -> do
    py <- fetchSubFile ops owner repo tag mSub "pyproject.toml"
    pure $ case py of
      FileMissing -> Right absent
      FileFailed err -> Left (PlanProbeFailed err)
      FileBody body -> Right (either Unreadable (maybe absent checked) (parsePyprojectRequiresPython body))
  where
    checked req = either (const (Unreadable ("cannot read requires-python \"" <> req <> "\""))) (const (Readable req)) (parseRequiresPython req)
    absent = Unreadable ("no requires-python in " <> lockName <> " or pyproject.toml")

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
  | pv <- sortBy newestFirst wanted,
    (p, tag) <- pairs,
    samePV p pv
  ]

fetchSubFile ::
  DepsPlanOps ->
  Text ->
  Text ->
  Text ->
  Maybe FilePath ->
  FilePath ->
  IO UpstreamFile
fetchSubFile ops owner repo tag mSub file =
  dpoFetchFile ops owner repo tag (inSub file mSub)

-- | A file name under an optional source subdirectory.
inSub :: FilePath -> Maybe FilePath -> FilePath
inSub file = maybe file (</> file)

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
      lockRes <- fetchSubFile ops owner repo tag mSub "pdm.lock"
      case lockRes of
        FileMissing ->
          pure (Left (PlanProbeFailed ("pdm.lock is missing at tag " <> tag)))
        FileFailed err -> pure (Left (PlanProbeFailed err))
        FileBody body ->
          case parsePdmLock body of
            Left err ->
              pure (Left (PlanProbeFailed (err <> " at tag " <> tag)))
            Right lock -> do
              required <- requiresPythonOf ops owner repo tag mSub "pdm.lock" (pdmLockRequiresPython lock)
              pure $
                required <&> \case
                  Unreadable reason -> Unreadable reason
                  Readable spec -> Readable (UvCandidate pv tag (Just spec) (pdmRecordedSync inv (Just spec)))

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
  (EbuildVersion -> IO (Either PlanError (Requirement Text))) ->
  IO (Either PlanError RuntimeLanePlan)
planWith ops progress src locals allowlist discoverCeilings fetchReq = do
  ppOnCeilingsStart progress
  ceilingsResult <- discoverCeilings
  case ceilingsResult of
    Left err -> pure (Left (PlanCeilingFailed err))
    Right ceilings -> do
      ppOnCeilingsDone progress
      ppOnListStart progress
      versResult <- dpoListVersions ops src
      case versResult of
        Left err -> pure (Left (PlanListVersionsFailed err))
        Right listed -> do
          let versions = nubOrd (map upVersion listed)
          ppOnListDone progress (length versions)
          case filterCandidateVersions locals versions of
            Left err -> pure (Left err)
            Right candidatePVs -> do
              let ordered = sortBy newestFirst candidatePVs
                  restricted = restrictCeilings allowlist ceilings
              (passed, candResult) <-
                buildCandidates
                  ops
                  progress
                  restricted
                  (gateVersion (dpoReleases ops) src locals listed)
                  locals
                  ordered
                  fetchReq
              finishPlan (dpoReleases ops) progress src locals listed . (passed,) $ do
                targets <- selectAllLaneTargets restricted <$> candResult
                let plan =
                      planFromTargetsWithAtomFor
                        allowlist
                        (rcAtom ceilings)
                        targets
                if null (rlpUniquePVs plan)
                  then Left PlanZeroPlannedPVs
                  else Right plan

-- | Discover something in the managed Gentoo tree and tell which ebuilds were
-- left out.
-- | The Python slots of the managed Gentoo tree.
discoverPythonSlots :: DepsPlanOps -> IO (Either Text PythonSlotInventory)
discoverPythonSlots ops = gentooCeilings ops discoverPythonSlotInventory

gentooCeilings :: DepsPlanOps -> (FilePath -> IO (Either Text (Skipping a))) -> IO (Either Text a)
gentooCeilings ops discover =
  discover (dpoGentooTree ops) >>= traverse (\(skipped, found) -> found <$ dpoOnSkippedEbuilds ops skipped)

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
-- passed over are returned with the result.
buildCandidates ::
  DepsPlanOps ->
  PlanProgress ->
  RuntimeCeilings ->
  (EbuildVersion -> IO (Either Text VersionGate)) ->
  -- | Local non-live versions.
  [EbuildVersion] ->
  [EbuildVersion] ->
  (EbuildVersion -> IO (Either PlanError (Requirement Text))) ->
  IO (PassedOver, Either PlanError [VersionCandidate])
buildCandidates ops progress ceilings gate locals versions fetchReq = do
  ppOnProbeStart progress
  (passed, result) <- walk mempty [] versions
  (passed,) <$> traverse (\candidates -> candidates <$ ppOnProbeDone progress) result
  where
    walk passed acc [] = pure (passed, Right (reverse acc))
    walk passed acc (pv : rest)
      | allCeilingedLanesFilled ceilings acc = pure (passed, Right (reverse acc))
      | otherwise = do
          gated <- gate pv
          case gated of
            Left err -> pure (passed, Left (PlanProbeFailed err))
            Right (SkipVersion skip) -> walk (passed <> passUnreleased skip) acc rest
            Right TryVersion -> do
              oneResult <- fetchReq pv
              case oneResult of
                Left err -> pure (passed, Left err)
                Right (Readable req) -> do
                  ppOnRequirement progress pv (Just (rcAtom ceilings <> " " <> req))
                  walk passed (candidate pv (Just req) : acc) rest
                Right (Unreadable reason) -> do
                  ppOnRequirement progress pv Nothing
                  case passUnreadable (dpoUnreadableLocalFails ops) locals pv reason of
                    Left err -> pure (passed, Left err)
                    Right more -> walk (passed <> more) (candidate pv Nothing : acc) rest
    candidate pv mReq = VersionCandidate {vcPV = stripRev pv, vcRuntimeReq = mReq}

allCeilingedLanesFilled :: RuntimeCeilings -> [VersionCandidate] -> Bool
allCeilingedLanesFilled ceilings candidates =
  all laneOk (selectAllLaneTargets ceilings candidates)
  where
    laneOk t = case ltCeiling t of
      Nothing -> True
      Just _ -> isJust (ltPackagePV t)

stripRev :: EbuildVersion -> EbuildVersion
stripRev (Numeric comps _) = Numeric comps Nothing
stripRev r = r

-- | Read the Bun requirement from @package.json@ with this file fetcher
-- (owner, repo, tag prefix, version, path).
fetchBunEnginesAtTag ::
  (Text -> Text -> Text -> Text -> FilePath -> IO UpstreamFile) ->
  Text ->
  Text ->
  Text ->
  Text ->
  IO (Either Text (Requirement BunProbe))
fetchBunEnginesAtTag fetchFile owner repo prefix pv = do
  fetched <- fetchFile owner repo prefix pv "package.json"
  pure $ case fetched of
    FileMissing -> Right (Unreadable ("tag " <> versionTag prefix pv <> " has no package.json"))
    FileFailed err -> Left err
    FileBody body ->
      Right $
        maybe
          (Unreadable "package.json has no readable engines.bun or packageManager bun@X.Y.Z")
          Readable
          (parseBunProbeFromPackageJson body)
