{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TupleSections #-}

-- | DepsAndAssets materialize: plan, distfile, reuse/full publish, step budgets.
module Update.Apply.Materialize
  ( applyDepsAndAssets,
    applyDepsAndAssetsFromPlan,
    contentFixNeeded,
    goPublishAndOverlay,
    markSuccessLinesReused,
    materializePlan,
    orderNeedPlannedUnits,
    fullPathMaterializeSteps,
    reusePathMaterializeSteps,
    materializeStepTotalUpper,
    reviseMaterializeStepTotal,
    harvestVsLaneCeiling,
  )
where

import CLI.Progress (MultiHandle (..), mhStatus)
import Control.Applicative ((<|>))
import Control.Monad (mfilter, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, throwE)
import Data.Bifunctor (bimap, first)
import Data.Containers.ListUtils (nubOrd)
import Data.Either (fromRight)
import Data.Foldable (for_)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.List (isSuffixOf, sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, listToMaybe, maybeToList)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Metrics.Container (productionCgroupRoots)
import Metrics.Core (Metrics)
import Overlay.Discovery (parseEbuildFileName)
import Overlay.Types (Ebuild (..))
import Overlay.Version
  ( EbuildVersion (..),
    comparePV,
    parseEbuildVersion,
    renderPV,
    renderPVNoRev,
    samePV,
  )
import System.Directory
  ( createDirectoryIfMissing,
    doesDirectoryExist,
    doesFileExist,
    listDirectory,
  )
import System.FilePath (takeDirectory, takeFileName, (</>))
import System.IO.Error (tryIOError)
import Update.Adequacy
  ( cargoReuseWriteFloor,
    lookupDirectTagFloor,
    plannedRuntimeReq,
    requiredAssetBasenames,
  )
import Update.Apply.Env (ApplyEnv (..), PublishControl (..), atUnitVersion)
import Update.Apply.Errors
  ( ApplyUnitError (..),
    applyUnitErrorMessage,
    applyUnitHardFail,
  )
import Update.Apply.GitMv (requirePackageMd5Cache)
import Update.Apply.OverlayWrite (CodexV8Overlay (..), WriteSource (..), findTemplate, overlayAfterAssets)
import Update.Apply.Plan (DepsWork (..))
import Update.Apply.Prune (addPruneOutcome, runPruneUnit)
import Update.Apply.Publish (AfterGateStop (..), UnitTail (..), publicationStages)
import Update.Architectures (EbuildArchitectures)
import Update.Architectures.Plan (withArchitectures)
import Update.Assets.Hash (FileDigests (..), hashFile, writeSidecars)
import Update.Assets.Layout
  ( AssetsPlan (..),
    SidecarPaths (..),
    assetVersion,
    commitMessage,
    localAssets,
    releaseName,
    releaseTag,
    rustyV8CommitMessage,
    rustyV8DirName,
    rustyV8ReleaseName,
    rustyV8ReleaseTag,
    rustyV8SidecarPaths,
    rustyV8SnapshotBasename,
    sidecarPaths,
  )
import Update.Assets.Release
  ( ReleaseAsset (..),
    ReleaseCleanup (..),
    ReleaseFailure (..),
    ReleaseMeta (..),
    ReleaseOps (..),
    TagCleanup (..),
    findAssetByName,
    lookupNamedAssets,
  )
import Update.Assets.Verify (assetsDownloadPrefix)
import Update.Bun.Cache (BunCacheOps (..), BunCacheProgress (..), BunProbe (..), buildBunDepsTarball, bunPackagingModeFor, isBunCompilePinPackage, mkBunCacheOps)
import Update.Cargo.Crates
  ( CargoOps (..),
    CargoProgress (..),
    CargoResult (..),
    buildCargoCratesTarball,
    checkReuseVendoredLayout,
    harvestRustyV8Snapshot,
    mkCargoOps,
    parseV8DepsGcsLinux,
    parseV8RegistryPin,
    readLanguageTags,
    reuseLanguageLocales,
    tarballMembers,
  )
import Update.Cargo.Msrv (rustMinVerTooLow)
import Update.Cargo.V8Deps
  ( V8GcsLinuxDists (..),
    extractV8DepsFromSnapshot,
  )
import Update.Check
  ( ContentAssessment (..),
    PackageEntry (..),
    architectureChanges,
    assessOverlayContent,
  )
import Update.CheckCache
  ( cachedDepsPlanUsable,
    computeFingerprintFromDir,
    lookupDeps,
    recordFetch,
    recordHit,
    storeDeps,
  )
import Update.Deps.Plan
  ( DepsPlanOps (..),
    discoverPythonSlots,
    planDepsPackageWithProgressDonor,
    readNpmDonorBody,
  )
import Update.DiskSpace
  ( checkTempNeedAtAdmit,
    estimateNeedBytes,
    materializeClassFullFor,
    resolveTempRoot,
  )
import Update.EbuildEdit
  ( bunAtomVersion,
    bunBdependAtomFor,
    cargoProvenanceMismatch,
    nodejsBdependAtom,
    parseSrcCompileCd,
    writeVersionForPlannedPV,
  )
import Update.EbuildText (ebuildRustMinVer, inEbuild, readVariable)
import Update.Gastown.Gates (gateFiles, isGastownKey)
import Update.Git (GitOps (..))
import Update.Go.Lanes
  ( GapLine (..),
    LaneTarget (..),
    PlanError (..),
    PlannedEbuild (..),
    RuntimeLanePlan (..),
    buildGapLines,
    lookupUvRawTag,
    missingTargets,
    planErrorMessage,
    planFromTargets,
    planNeedsWork,
    plannedArchitectures,
  )
import Update.Go.ModFetch (GoModKey (..), fetchGoReq)
import Update.Go.Plan
  ( PlanProgress (..),
    isLivePackageVersion,
  )
import Update.Go.Vendor
  ( VendorOps (..),
    VendorProgress (..),
    VendorResult (..),
    buildVendorTarball,
    mkVendorOps,
    versionTag,
  )
import Update.Hardcoded (isStorytoldCraftApp, lookupArches)
import Update.Held (ReleaseRecord (..))
import Update.Npm.Cache
  ( NpmCacheProgress (..),
    NpmEngines (..),
    buildNpmDepsTarball,
    mkNpmCacheOps,
  )
import Update.OverlayTree
  ( InTree,
    readEbuild,
    withOverlayTreeChecked,
  )
import Update.OverlayWaves
  ( bunBinPackageKey,
    computeOverlayProviderFingerprint,
    newestNonLivePv,
    overlayCeilingProvider,
    overlayProviderPvMismatchMessage,
  )
import Update.Pdm.Deps
  ( PdmDepsOps (..),
    PdmDepsProgress (..),
    buildPdmDepsTarball,
    mkPdmDepsOps,
  )
import Update.Process.Docker
  ( MaterializeUnitRef (..),
    withUnitMaterializeSession,
  )
import Update.Requirement (Requirement (..))
import Update.Runtime.Ceilings (discoverBunBinMetas)
import Update.Sbcl.Deps
  ( SbclDepsOps (..),
    SbclDepsProgress (..),
    buildSbclDepsTarball,
    mkSbclDepsOps,
    sbclRequirement,
  )
import Update.TagGuard (TagChange, ebuildTagChange, tagChangeRefusal)
import Update.TempWorkspace
  ( UnitDirs (..),
    UnitKind (..),
    deleteUnit,
    ensureUnit,
    retainUnitError,
  )
import Update.Types
  ( ApplyOutcome (..),
    ArchitectureChange (..),
    CargoSource (..),
    EcosystemSpec (..),
    PackageKey (..),
    SuccessLine (..),
    UpdateSource (..),
    UpdateTechnique (..),
    packageKeyText,
    splitPackageKey,
  )
import Update.UpstreamFile (UpstreamFile (..))
import Update.UpstreamTag (UpstreamTags)
import Update.Uv.Deps
  ( UvDepsOps (..),
    UvDepsProgress (..),
    buildUvDepsTarball,
    mkUvDepsOps,
  )

applyDepsAndAssets ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  UpdateSource ->
  EcosystemSpec ->
  IO [ApplyOutcome]
applyDepsAndAssets env overlayRoot entry src eco = do
  let key = peKey entry
      mh = aeMulti env
      pkgDir = takeDirectory (pePath entry)
      cache = aeCheckCache env
      pn = pePN entry
  planDoneRef <- newIORef (0 :: Int)
  let progress = depsApplyPlanProgress mh key eco planDoneRef
  localPVs <- listLocalNonLivePVs pkgDir pn
  eObserved <-
    underTree env $ \tree -> do
      fp <- computeFingerprintFromDir tree src pkgDir pn
      mProv <- computeOverlayProviderFingerprint tree overlayRoot (DepsAndAssets eco)
      pure (fp, mProv)
  case eObserved of
    Left err -> pure [ApplyHardFail key err False False]
    Right (fp, mProvFp) -> do
      mCached <-
        mfilter (cachedDepsPlanUsable eco src)
          <$> case (overlayCeilingProvider (DepsAndAssets eco), mProvFp) of
            (Just _, Nothing) -> pure Nothing
            (Just _, Just pfp) -> lookupDeps cache key fp (Just pfp)
            (Nothing, _) -> lookupDeps cache key fp Nothing
      planResult <- case mCached of
        Just plan -> do
          recordHit cache
          pure (Right plan)
        Nothing -> do
          recordFetch cache
          eDonor <- npmPlanDonor env eco key pn pkgDir
          case eDonor of
            Left err -> pure (Left (PlanFailed err))
            Right mDonor ->
              planDepsPackageWithProgressDonor
                (aeDepsPlanOps env)
                progress
                eco
                src
                localPVs
                (lookupArches key)
                mDonor
      case planResult of
        Left err ->
          pure
            [ ApplyHardFail
                key
                ("runtime-lane plan failed: " <> planErrorMessage err)
                False
                False
            ]
        Right lanePlan -> do
          -- Persist successful live plans; cache hits leave the existing entry.
          case mCached of
            Nothing -> storeDeps cache key fp mProvFp lanePlan
            Just _ -> pure ()
          locals <- listLocalEbuilds key pn pkgDir
          ruled <- withArchitectures (dpoReadEbuildRule (aeDepsPlanOps env)) key (pePath entry) locals lanePlan
          eAssessed <- case ruled of
            Left err -> pure (Left err)
            Right plan ->
              fmap (fmap (plan,))
                <$> underTree env (\tree -> assessOverlayContent tree eco key pn locals plan)
          case eAssessed of
            Left err -> pure [ApplyHardFail key err False False]
            Right assessed ->
              case assessed of
                Left err ->
                  pure [ApplyHardFail key err False False]
                Right (plan, (ca, _, _)) -> do
                  let missing = missingTargets localPVs plan
                      contentFix =
                        [ pv
                        | pv <- caNeedsWorkPVs ca,
                          not (any (samePV pv) missing)
                        ]
                      forceFull = caForceFullPVs ca
                  if not (planNeedsWork localPVs contentFix plan)
                    then pure [ApplySoftSkip key "already matches runtime-lane plan"]
                    else
                      applyDepsAndAssetsFromPlan
                        env
                        overlayRoot
                        entry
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
                        =<< readIORef planDoneRef

-- | Mutate using a plan-phase result (skip re-plan / re-content-fix). The
-- caller reports 'pdRefused'; the versions in it are not touched here.
applyDepsAndAssetsFromPlan ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  DepsWork ->
  Int ->
  IO [ApplyOutcome]
applyDepsAndAssetsFromPlan
  env
  overlayRoot
  entry
  DepsWork
    { pdEco = eco,
      pdSource = src,
      pdPlan = plan,
      pdLanePlan = lanePlan,
      pdLocalPVs = localPVs,
      pdContentFix = contentFix,
      pdArchitectureChanges = changes,
      pdForceFull = forceFull,
      pdAssets = assets,
      pdHypoProvider = mHypo
    }
  planDone = do
    let key = peKey entry
        pkgDir = takeDirectory (pePath entry)
        pn = pePN entry
    coherence <- cargoProvenanceGate env eco entry
    case coherence of
      Just msg -> pure [ApplyHardFail key msg False False]
      Nothing ->
        if not (planNeedsWork localPVs contentFix plan)
          then pure [ApplySoftSkip key "already matches runtime-lane plan"]
          else do
            asserted <- assertHypoProviderPv env overlayRoot key mHypo
            case asserted of
              Left msg ->
                pure [ApplyHardFail key msg False False]
              Right () -> do
                eGate <-
                  underTree env $ \tree ->
                    requirePackageMd5Cache tree overlayRoot key pkgDir
                case eGate of
                  Left err -> pure [ApplyHardFail key err False False]
                  Right (Left unitErr) ->
                    pure [applyUnitHardFail key unitErr False False]
                  Right (Right ()) -> do
                    outcomes <-
                      materializeDepsPlan
                        env
                        overlayRoot
                        entry
                        src
                        eco
                        plan
                        localPVs
                        contentFix
                        changes
                        forceFull
                        assets
                        planDone
                    -- A rebuild's plan leaves out newer upstream versions.
                    when (any isApplySuccess outcomes && not (aplRebuild assets)) $ do
                      eFp' <-
                        underTree env $ \tree -> do
                          fp' <- computeFingerprintFromDir tree src pkgDir pn
                          mProv <-
                            computeOverlayProviderFingerprint
                              tree
                              overlayRoot
                              (DepsAndAssets eco)
                          pure (fp', mProv)
                      case eFp' of
                        Left _ -> pure ()
                        Right (fp', mProvFp') ->
                          storeDeps (aeCheckCache env) key fp' mProvFp' lanePlan
                    pure outcomes
    where
      isApplySuccess ApplySuccess {} = True
      isApplySuccess _ = False

-- | Provenance coherence gate (apply-time, before any mutation): every present
-- non-live ebuild of the package must agree with the policy Cargo provenance
-- on the primary source-line form; a mismatch names expected vs observed.
cargoProvenanceGate :: ApplyEnv -> EcosystemSpec -> PackageEntry -> IO (Maybe Text)
cargoProvenanceGate env eco entry = case eco of
  Cargo {cargoSource = cargoSrc} -> do
    let pkgDir = takeDirectory (pePath entry)
    locals <- listLocalEbuilds (peKey entry) (pePN entry) pkgDir
    let nonLive =
          [ eb
          | eb <- locals,
            not (isLivePackageVersion (parseEbuildVersion (ebuildVersion eb)))
          ]
    eErrs <-
      underTree env $ \tree ->
        mapM (checkOne tree cargoSrc) nonLive
    pure $ case eErrs of
      Left err -> Just err
      Right errs -> listToMaybe (catMaybes errs)
  Go _ -> pure Nothing
  NpmEco -> pure Nothing
  Bun -> pure Nothing
  Sbcl -> pure Nothing
  Uv _ -> pure Nothing
  Pdm _ -> pure Nothing
  where
    checkOne tree cargoSrc eb = do
      exists <- doesFileExist (ebuildPath eb)
      if not exists
        then pure Nothing
        else do
          content <- readEbuild tree (ebuildPath eb)
          pure
            ( cargoProvenanceMismatch
                cargoSrc
                (T.pack (takeFileName (ebuildPath eb)))
                content
            )

-- | Overlay write of a hypo-planned consumer requires the provider PV to match.
assertHypoProviderPv ::
  ApplyEnv ->
  FilePath ->
  PackageKey ->
  Maybe (PackageKey, EbuildVersion) ->
  IO (Either Text ())
assertHypoProviderPv _ _ _ Nothing = pure (Right ())
assertHypoProviderPv env overlayRoot key (Just (provider, plannedPv)) = do
  eMetas <-
    if provider == bunBinPackageKey
      then underTree env $ \tree -> discoverBunBinMetas tree overlayRoot
      else pure (Right (Left "no overlay provider metas"))
  let overlayPv = case eMetas of
        Right (Right metas) -> newestNonLivePv metas
        _ -> Nothing
  pure $ case eMetas of
    Left err -> Left err
    _ ->
      case overlayPv of
        Just got
          | comparePV got plannedPv == Just EQ -> Right ()
          | otherwise ->
              Left (overlayProviderPvMismatchMessage key provider plannedPv got)
        Nothing ->
          Left
            ( packageKeyText key
                <> ": overlay ceiling provider "
                <> packageKeyText provider
                <> " has no newest non-live ebuild (plan assumed "
                <> renderPV plannedPv
                <> "); the provider bump did not land as planned and this package was not mutated. Restore or finish "
                <> packageKeyText provider
                <> " relative to git HEAD, then retry"
            )

-- | Planning progress during update apply (same 3-step model as outdated).
depsApplyPlanProgress ::
  MultiHandle PackageKey -> PackageKey -> EcosystemSpec -> IORef Int -> PlanProgress
depsApplyPlanProgress mh key eco doneRef =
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
          ppOnCeilingsDone = do
            atomicModifyIORef' doneRef (\n -> (n + 1, ()))
            mhComplete mh key ceilLabel,
          ppOnListStart = mhStatus mh key "listing versions",
          ppOnListDone = \_n -> do
            atomicModifyIORef' doneRef (\d -> (d + 1, ()))
            mhComplete mh key "listing versions",
          ppOnProbeStart = mhStatus mh key probeLabel,
          ppOnProbeDone = do
            atomicModifyIORef' doneRef (\n -> (n + 1, ()))
            mhComplete mh key probeLabel,
          -- Reported once, from the plan phase.
          ppOnUpstreamTags = \_ -> pure (),
          ppOnUnreadable = \_ -> pure (),
          ppOnRequirement = \_ _ -> pure ()
        }

listLocalNonLivePVs :: FilePath -> Text -> IO [EbuildVersion]
listLocalNonLivePVs pkgDir pn = do
  names <- listDirectory pkgDir
  let vers =
        [ parseEbuildVersion (T.pack verStr)
        | name <- names,
          Just (pkg, verStr) <- [parseEbuildFileName name],
          T.pack pkg == pn,
          let v = parseEbuildVersion (T.pack verStr),
          not (isLivePackageVersion v)
        ]
  pure vers

-- | Present planned PVs whose ebuild content, BDEPEND, or Manifest needs fix.
contentFixFromAssessment ::
  ApplyEnv ->
  EcosystemSpec ->
  PackageKey ->
  Text ->
  FilePath ->
  RuntimeLanePlan ->
  IO [EbuildVersion]
contentFixFromAssessment env eco key pn pkgDir plan = do
  locals <- listLocalEbuilds key pn pkgDir
  eAssessed <-
    underTree env $ \tree ->
      assessOverlayContent tree eco key pn locals plan
  let assessed = case eAssessed of
        Left _ -> Left "unreadable ebuild"
        Right a -> a
  pure $ case assessed of
    Left _ -> []
    Right (ca, _, _) ->
      let missing = missingTargets (map (parseEbuildVersion . ebuildVersion) locals) plan
       in [ pv
          | pv <- caNeedsWorkPVs ca,
            not (any (samePV pv) missing)
          ]

listLocalEbuilds :: PackageKey -> Text -> FilePath -> IO [Ebuild]
listLocalEbuilds key pn pkgDir = do
  names <- listDirectory pkgDir
  let cat = case splitPackageKey key of
        Just (c, _) -> c
        Nothing -> ""
  pure
    [ Ebuild cat pn (T.pack verStr) (pkgDir </> n)
    | n <- names,
      Just (pkg, verStr) <- [parseEbuildFileName n],
      T.pack pkg == pn
    ]

-- | Present planned PVs whose ebuild content, BDEPEND, or Manifest needs fix.
contentFixNeededEnv ::
  ApplyEnv ->
  EcosystemSpec ->
  UpdateSource ->
  FilePath ->
  Text ->
  PackageKey ->
  RuntimeLanePlan ->
  IO [EbuildVersion]
contentFixNeededEnv env eco _src pkgDir pn key =
  contentFixFromAssessment env eco key pn pkgDir

-- | A version that is being built or written fails when its requirement
-- cannot be read.
mustRead :: Text -> Requirement a -> Either Text a
mustRead pvNoRev = \case
  Readable req -> Right req
  Unreadable reason -> Left ("cannot read what " <> pvNoRev <> " needs: " <> reason)

-- | Required BDEPEND atom for a planned PV: 'Nothing' when the ecosystem or
-- its requirement file states none, an error when that could not be read.
fetchRequiredBdependAtom ::
  ApplyEnv ->
  EcosystemSpec ->
  UpdateSource ->
  PackageKey ->
  Text ->
  IO (Either Text (Maybe Text))
fetchRequiredBdependAtom env eco src key pvNoRev =
  case (eco, src) of
    (NpmEco, Npm npmPkg) -> do
      eres <- dpoFetchNpmEngines (aeDepsPlanOps env) npmPkg pvNoRev
      pure $
        eres >>= \case
          EnginesOmitted -> Right Nothing
          engines -> Just . nodejsBdependAtom <$> npmMinimum npmPkg pvNoRev engines
    (Bun, GitHub owner repo prefix) -> do
      eres <-
        dpoFetchBunEngines (aeDepsPlanOps env) owner repo prefix pvNoRev
      pure $ case eres >>= mustRead pvNoRev of
        Right probe ->
          let mVer =
                if isBunCompilePinPackage key
                  then bunProbeExactPin probe <|> Just (bunProbeMinimum probe)
                  else Just (bunProbeMinimum probe)
           in Right (bunBdependAtomFor key <$> mVer)
        Left err -> Left err
    _ -> pure (Right Nothing)

-- | @engines.node@ of a version that is being built or written.
npmMinimum :: Text -> Text -> NpmEngines -> Either Text Text
npmMinimum npmPkg pvNoRev = \case
  EnginesMinimum ver -> Right ver
  EnginesUnreadable reason -> mustRead pvNoRev (Unreadable reason)
  EnginesOmitted -> Left ("missing engines.node for " <> npmPkg <> "@" <> pvNoRev)

-- | Version token from a nodejs or bun-bin BDEPEND atom.
nodeOrBunAtomVersion :: Maybe Text -> Maybe Text
nodeOrBunAtomVersion mAtom =
  case mAtom of
    Just atom
      | "nodejs-" `T.isInfixOf` atom ->
          Just
            ( T.takeWhile
                (/= '[')
                ( T.drop
                    (T.length (">=net-libs/nodejs-" :: Text))
                    atom
                )
            )
      | "bun-bin-" `T.isInfixOf` atom -> bunAtomVersion atom
      | otherwise -> Nothing
    Nothing -> Nothing

-- | Legacy Go-only content fix (tests).
contentFixNeeded ::
  ApplyEnv ->
  Text ->
  Text ->
  Text ->
  Maybe FilePath ->
  FilePath ->
  Text ->
  RuntimeLanePlan ->
  IO [EbuildVersion]
contentFixNeeded env owner repo prefix mSub pkgDir pn =
  contentFixNeededEnv
    env
    (Go mSub)
    (GitHub owner repo prefix)
    pkgDir
    pn
    (PackageKey (T.pack "legacy/" <> pn))

materializeDepsPlan ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  UpdateSource ->
  EcosystemSpec ->
  RuntimeLanePlan ->
  [EbuildVersion] ->
  [EbuildVersion] ->
  [ArchitectureChange] ->
  [EbuildVersion] ->
  AssetsPlan ->
  Int ->
  IO [ApplyOutcome]
materializeDepsPlan env overlayRoot entry src eco plan localPVs contentFix changes forceFull assets planDone = do
  let key = peKey entry
      mh = aeMulti env
      needPVs =
        nubOrd
          ( missingTargets localPVs plan
              <> contentFix
          )
      planned = [pe | pe <- glpEbuilds plan, any (samePV (pePV pe)) needPVs]
      -- Missing PVs before pure content-fix; ascending PV within each group.
      sortedPlanned = orderNeedPlannedUnits localPVs planned
      nPVs = length sortedPlanned
  when (nPVs > 0) $
    mhSteps mh key (materializeStepTotalUpper planDone nPVs)
  stepsDoneRef <- newIORef planDone
  results <- materializeUntilFail stepsDoneRef sortedPlanned
  let failures = [o | o@ApplyHardFail {} <- results]
      successes = [o | o@ApplySuccess {} <- results]
  -- A rebuild leaves the versions it did not select alone.
  if not (null failures) || aplRebuild assets
    then pure (successes <> failures)
    else do
      mPrune <-
        runPruneUnit
          env
          overlayRoot
          entry
          (depsTechniqueText eco)
          (glpUniquePVs plan)
      pure $ case mPrune of
        Nothing | null successes -> [ApplySoftSkip key "already matches runtime-lane plan"]
        _ -> maybe id addPruneOutcome mPrune successes
  where
    materializeUntilFail _ [] = pure []
    materializeUntilFail stepsDoneRef remaining@(pe : rest) = do
      -- Everything from the unit's disk wait to its publication writes one version.
      let unitEnv = atUnitVersion (Just (renderPV (plannedWriteVersion localPVs pe))) env
      admitted <-
        aeWithDiskUnit unitEnv (peKey entry) (mhStatus (aeMulti unitEnv) (peKey entry)) $
          materializeOneDeps
            unitEnv
            overlayRoot
            entry
            src
            eco
            localPVs
            plan
            changes
            forceFull
            assets
            pe
            stepsDoneRef
            (length remaining)
      let r = either (\err -> ApplyHardFail (peKey entry) err False False) id admitted
      case r of
        ApplyHardFail {} -> pure [r]
        _ -> do
          more <- materializeUntilFail stepsDoneRef rest
          pure (r : more)

-- | Order planned units that need work: **missing** PVs first (no local
-- non-live same-PV ebuild), then pure **content-fix** PVs; ascending numeric
-- PV within each group. A missing PV is classified as missing even if also
-- content-related.
orderNeedPlannedUnits ::
  [EbuildVersion] ->
  [PlannedEbuild] ->
  [PlannedEbuild]
orderNeedPlannedUnits localPVs =
  sortOn
    ( \pe ->
        let missing = not (any (samePV (pePV pe)) localPVs)
            pvKey = case pePV pe of
              Numeric comps _ -> comps
              Raw _ -> []
         in (if missing then (0 :: Int) else 1, pvKey)
    )

-- | Legacy Go-only entry used by tests.
materializePlan ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  Text ->
  Text ->
  Text ->
  Maybe FilePath ->
  RuntimeLanePlan ->
  [EbuildVersion] ->
  [EbuildVersion] ->
  Int ->
  IO [ApplyOutcome]
materializePlan env overlayRoot entry owner repo prefix mSub plan localPVs contentFix =
  materializeDepsPlan
    env
    overlayRoot
    entry
    (GitHub owner repo prefix)
    (Go mSub)
    plan
    localPVs
    contentFix
    []
    []
    (localAssets [])

gapSuccessLines :: [EbuildVersion] -> [EbuildVersion] -> RuntimeLanePlan -> [SuccessLine]
gapSuccessLines localPVs needs plan =
  [ SuccessLine
      { slFrom = glFrom g,
        slTo = glTo g,
        slLabel = Just (glLabel g),
        slAssetsReused = Nothing
      }
  | g <- buildGapLines localPVs needs plan
  ]

-- | Mark success lines as completed from the assets of an existing release.
markSuccessLinesReused :: Text -> [SuccessLine] -> [SuccessLine]
markSuccessLinesReused release = map $ \case
  sl@SuccessLine {} -> sl {slAssetsReused = Just release}
  removal -> removal

materializeOneDeps ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  UpdateSource ->
  EcosystemSpec ->
  [EbuildVersion] ->
  RuntimeLanePlan ->
  [ArchitectureChange] ->
  [EbuildVersion] ->
  AssetsPlan ->
  PlannedEbuild ->
  IORef Int ->
  Int ->
  IO ApplyOutcome
materializeOneDeps env overlayRoot entry src eco localPVs plan changes forceFull assets pe stepsDoneRef remainingPVs = do
  let targetVer = plannedTargetVersion pe
      writeVer = plannedWriteVersion localPVs pe
      forced = any (samePV targetVer) forceFull
      lines_ = case [change | change <- changes, samePV (acFrom change) targetVer] of
        change : _ -> [SuccessArchitectures change]
        [] ->
          [ sl
          | sl@SuccessLine {slTo = to} <- gapSuccessLines localPVs [targetVer] plan,
            samePV to targetVer
          ]
  -- A new revision would publish whatever the tag names now. A rebuild was
  -- asked to do that.
  changed <- if aplRebuild assets then pure (Right Nothing) else localTagChange env entry localPVs plan targetVer
  case changed of
    Left err -> pure (ApplyHardFail (peKey entry) err False False)
    Right (Just change) ->
      pure (ApplyHardFail (peKey entry) (tagChangeRefusal (peKey entry) change) False False)
    Right Nothing ->
      depsPublishAndOverlay
        env
        overlayRoot
        entry
        src
        eco
        plan
        forced
        assets
        (plannedArchitectures pe)
        lines_
        writeVer
        stepsDoneRef
        remainingPVs

-- | Whether the upstream tag of a version that is already in the overlay has
-- changed since its ebuild was written.
localTagChange ::
  ApplyEnv ->
  PackageEntry ->
  [EbuildVersion] ->
  RuntimeLanePlan ->
  EbuildVersion ->
  IO (Either Text (Maybe TagChange))
localTagChange env entry localPVs plan targetVer
  | Just tags <- glpUpstreamTags plan,
    any (samePV targetVer) localPVs = do
      donor <- readDonorEbuild env (takeDirectory (pePath entry)) (pePN entry) targetVer (pePath entry)
      pure $ case donor of
        Left err -> Left err
        Right (Left _) -> Right Nothing
        Right (Right (_, body)) -> Right (ebuildTagChange tags (pePN entry) targetVer body)
  | otherwise = pure (Right Nothing)

-- | The upstream source facts of one version's plan.
writeSource :: RuntimeLanePlan -> AssetsPlan -> EbuildVersion -> WriteSource
writeSource plan assets ver =
  WriteSource
    { wsPythonTag = lookupUvRawTag plan ver,
      wsUpstreamTags = glpUpstreamTags plan,
      wsAssets = assets
    }

-- | A planned unit's version without its revision.
plannedTargetVersion :: PlannedEbuild -> EbuildVersion
plannedTargetVersion pe = case pePV pe of
  Numeric comps _ -> Numeric comps Nothing
  Raw t -> Raw t

-- | The exact version of the ebuild a planned unit writes.
plannedWriteVersion :: [EbuildVersion] -> PlannedEbuild -> EbuildVersion
plannedWriteVersion localPVs pe = writeVersionForPlannedPV (plannedTargetVersion pe) localPVs

underTree :: ApplyEnv -> (InTree -> IO a) -> IO (Either Text a)
underTree env = withOverlayTreeChecked (aeTreeLock env)

-- | Highest non-live ebuild body for npm donor-floor planning.
npmPlanDonor ::
  ApplyEnv ->
  EcosystemSpec ->
  PackageKey ->
  Text ->
  FilePath ->
  IO (Either Text (Maybe Text))
npmPlanDonor env eco key pn pkgDir =
  case eco of
    NpmEco -> do
      locals <- listLocalEbuilds key pn pkgDir
      nested <-
        underTree env $ \tree ->
          readNpmDonorBody locals (readEbuild tree)
      pure $ case nested of
        Left err -> Left err
        Right inner -> inner
    Go _ -> pure (Right Nothing)
    Bun -> pure (Right Nothing)
    Cargo {} -> pure (Right Nothing)
    Sbcl -> pure (Right Nothing)
    Uv _ -> pure (Right Nothing)
    Pdm _ -> pure (Right Nothing)

-- | Reuse of a Storytold craft app's crates release needs the vendored git
-- layout when the PV's lock records git packages, and the app's catalogs when
-- its tag has a @craft-i18n.rev@. Returns the @CRAFT_LANGS@ tags.
reuseCraftLayout :: ApplyEnv -> PackageKey -> Text -> Text -> Text -> [FilePath] -> IO (Either Text [Text])
reuseCraftLayout env key pn pvNoRev release localPaths
  | not (isStorytoldCraftApp pn) = pure (Right [])
  | not (hasGit || hasPin) = pure (Right [])
  | otherwise =
      case [p | p <- localPaths, "-crates.tar.xz" `isSuffixOf` p] of
        tarball : _ -> do
          listed <- tarballMembers (mhMetrics (aeMulti env)) tarball
          let checked = do
                members <- listed
                when hasGit (checkReuseVendoredLayout release tarball members)
                if hasPin then reuseLanguageLocales release pn tarball members else Right []
          either (pure . Left) (craftLanguageTags env) checked
        [] -> pure (Right [])
  where
    hasGit = (key, pvNoRev) `Set.member` aeCargoGitLocks env
    hasPin = (key, pvNoRev) `Set.member` aeCraftLanguagePins env

craftLanguageTags :: ApplyEnv -> [Text] -> IO (Either Text [Text])
craftLanguageTags env = readLanguageTags (dpoGentooTree (aeDepsPlanOps env))

-- | Template path and body. 'Left' path means the file is absent.
readDonorEbuild ::
  ApplyEnv ->
  FilePath ->
  Text ->
  EbuildVersion ->
  FilePath ->
  IO (Either Text (Either FilePath (FilePath, Text)))
readDonorEbuild env pkgDir pn ver fallback =
  underTree env $ \tree -> do
    path <- findTemplate tree pkgDir pn ver fallback
    exists <- doesFileExist path
    if not exists
      then pure (Left path)
      else do
        body <- readEbuild tree path
        pure (Right (path, body))

-- | Full materialize path: 9 discrete multi-progress steps (build three,
-- manifest, gate, assets commit, push, release, verification).
fullPathMaterializeSteps :: Int
fullPathMaterializeSteps = 9

-- | Reuse materialize path: 4 discrete multi-progress steps.
reusePathMaterializeSteps :: Int
reusePathMaterializeSteps = 4

-- | Upper-bound package step total after planning: @planDone + nPVs × 9@.
materializeStepTotalUpper :: Int -> Int -> Int
materializeStepTotalUpper planDone nPVs =
  planDone + nPVs * fullPathMaterializeSteps

-- | After path selection: @stepsDone + thisPath + remainingUnstarted × 9@.
reviseMaterializeStepTotal :: Int -> Int -> Int -> Int
reviseMaterializeStepTotal stepsDone thisPathSteps remainingUnstartedPVs =
  stepsDone + thisPathSteps + remainingUnstartedPVs * fullPathMaterializeSteps

markMaterializeStep :: IORef Int -> MultiHandle PackageKey -> PackageKey -> Text -> IO ()
markMaterializeStep stepsDoneRef mh key name = do
  atomicModifyIORef' stepsDoneRef (\n -> (n + 1, ()))
  mhComplete mh key name

goVendorProgress :: IORef Int -> MultiHandle PackageKey -> PackageKey -> VendorProgress
goVendorProgress stepsDoneRef mh key =
  VendorProgress
    { vpOnCloneStart = mhStatus mh key "cloning upstream",
      vpOnCloneDone = markMaterializeStep stepsDoneRef mh key "cloning upstream",
      vpOnDownloadStart = mhStatus mh key "go mod download",
      vpOnDownloadDone = markMaterializeStep stepsDoneRef mh key "go mod download",
      vpOnCompressStart = mhStatus mh key "compressing tarball",
      vpOnCompressDone = markMaterializeStep stepsDoneRef mh key "compressing tarball"
    }

depsPublishAndOverlay ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  UpdateSource ->
  EcosystemSpec ->
  RuntimeLanePlan ->
  Bool ->
  AssetsPlan ->
  EbuildArchitectures ->
  [SuccessLine] ->
  EbuildVersion ->
  IORef Int ->
  Int ->
  IO ApplyOutcome
depsPublishAndOverlay env overlayRoot entry src eco plan forced assets architectures lines_ targetVer stepsDoneRef remainingPVs = do
  let key = peKey entry
      pn = pePN entry
      pvNoRev = renderPVNoRev targetVer
      assetPv = assetVersion assets targetVer
      assetNames = requiredAssetBasenames key eco pn assetPv
      tag = releaseTag pn assetPv
      mh = aeMulti env
      remainingAfter = max 0 (remainingPVs - 1)
  case (aeAssetsRoot env, aeGitHubToken env) of
    (Nothing, _) ->
      pure $ applyUnitHardFail key ApplyMissingAssetsPath False False
    (_, Nothing) ->
      pure $ applyUnitHardFail key ApplyMissingGitHubToken False False
    (Just assetsRoot, Just _token) ->
      case splitPackageKey key of
        Nothing ->
          pure $
            applyUnitHardFail key (ApplyInvalidPackageKey Nothing) False False
        Just (category, _) -> do
          mhStatus mh key "probing release asset"
          looked <-
            lookupNamedAssets
              (aeReleaseOps env)
              (aeAssetsOwner env)
              (aeAssetsRepo env)
              tag
              (map T.pack assetNames)
          tagExists <-
            roGetReleaseByTag
              (aeReleaseOps env)
              (aeAssetsOwner env)
              (aeAssetsRepo env)
              tag
          let conflictMsg =
                "existing release "
                  <> aeAssetsOwner env
                  <> "/"
                  <> aeAssetsRepo env
                  <> " "
                  <> tag
                  <> " cannot be reused or fully published; remove or repair that \
                     \release externally before retrying"
          case (looked, tagExists, forced) of
            (Left err, _, _) ->
              pure $
                ApplyHardFail
                  key
                  ("release asset lookup failed: " <> err)
                  False
                  False
            (_, Left err, _) ->
              pure $
                ApplyHardFail
                  key
                  ("release asset lookup failed: " <> err)
                  False
                  False
            (Right (Just downloadUrls), Right (Just _), False) -> do
              done <- readIORef stepsDoneRef
              mhSteps
                mh
                key
                ( reviseMaterializeStepTotal
                    done
                    reusePathMaterializeSteps
                    remainingAfter
                )
              reuseDepsReleaseAsset
                env
                overlayRoot
                entry
                src
                eco
                plan
                assets
                architectures
                lines_
                targetVer
                assetsRoot
                category
                pn
                pvNoRev
                (zip assetNames downloadUrls)
                stepsDoneRef
            (Right Nothing, Right Nothing, _) -> do
              done <- readIORef stepsDoneRef
              mhSteps
                mh
                key
                ( reviseMaterializeStepTotal
                    done
                    fullPathMaterializeSteps
                    remainingAfter
                )
              fullDepsPublishAndOverlay
                env
                overlayRoot
                entry
                src
                eco
                plan
                assets
                architectures
                lines_
                targetVer
                assetsRoot
                category
                pn
                pvNoRev
                assetNames
                mh
                key
                stepsDoneRef
            _ ->
              pure $
                ApplyHardFail key conflictMsg False False

goPublishAndOverlay ::
  Maybe UpstreamTags ->
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  Text ->
  Text ->
  Text ->
  Maybe FilePath ->
  EbuildArchitectures ->
  [SuccessLine] ->
  EbuildVersion ->
  IORef Int ->
  Int ->
  IO ApplyOutcome
goPublishAndOverlay mTags env overlayRoot entry owner repo prefix mSub =
  depsPublishAndOverlay
    env
    overlayRoot
    entry
    (GitHub owner repo prefix)
    (Go mSub)
    (planFromTargets []) {glpUpstreamTags = mTags}
    False
    (localAssets [])

fullDepsPublishAndOverlay ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  UpdateSource ->
  EcosystemSpec ->
  RuntimeLanePlan ->
  AssetsPlan ->
  EbuildArchitectures ->
  [SuccessLine] ->
  EbuildVersion ->
  FilePath ->
  Text ->
  Text ->
  Text ->
  [FilePath] ->
  MultiHandle PackageKey ->
  PackageKey ->
  IORef Int ->
  IO ApplyOutcome
fullDepsPublishAndOverlay
  env
  overlayRoot
  entry
  src
  eco
  plan
  assets
  architectures
  lines_
  targetVer
  assetsRoot
  category
  pn
  pvNoRev
  assetNames
  mh
  key
  stepsDoneRef = do
    tempRoot <- resolveTempRoot
    let admitNeed = estimateNeedBytes (materializeClassFullFor key eco) Nothing
    admitOk <- checkTempNeedAtAdmit (aeFreeBytes env) tempRoot admitNeed
    case admitOk of
      Left err -> pure $ ApplyHardFail key err False False
      Right () -> do
        unit <-
          ensureUnit (aeTempRun env) category pn pvNoRev UnitFull
        built <-
          withFullPathMaterializeSession env unit category pn pvNoRev $ \env' ->
            materializeDistfiles
              env'
              eco
              src
              entry
              key
              plan
              pn
              pvNoRev
              (udWork unit)
              (udOut unit)
              assetNames
              stepsDoneRef
              mh
        case built of
          Left err ->
            pure $
              ApplyHardFail key (retainUnitError unit err) False False
          Right (paths, mReqVer, mCargo) -> do
            let mEbuildBody = fst <$> mCargo
            rusty <-
              prepareCodexRustyV8
                env
                overlayRoot
                entry
                eco
                pn
                pvNoRev
                assetsRoot
                (udWork unit)
                (udOut unit)
                mEbuildBody
            case rusty of
              Left err ->
                pure $
                  ApplyHardFail key (retainUnitError unit err) False False
              Right (mHarvestPath, mCodexV8) -> do
                let assetPv = assetVersion assets targetVer
                    cratesTag = releaseTag pn assetPv
                    rustyTag = rustyV8ReleaseTag . cvoVer <$> (mHarvestPath *> mCodexV8)
                    -- Without an assets revision, the ebuild revision that
                    -- first needed the release.
                    cratesMsg = commitMessage category pn (if assetPv == pvNoRev then renderPV targetVer else assetPv)
                    cratesRel =
                      [ T.unpack category </> T.unpack pn </> takeFileName p <> ext
                      | p <- paths,
                        ext <- [".sha256", ".sha512", ".b3"]
                      ]
                    cratesMeta sha =
                      ReleaseMeta
                        { rmOwner = aeAssetsOwner env,
                          rmRepo = aeAssetsRepo env,
                          rmTag = cratesTag,
                          rmName = releaseName category pn assetPv,
                          rmBody = cratesMsg,
                          rmTargetCommitish = sha
                        }
                    staged = paths <> maybe [] pure mHarvestPath
                    publishRusty = case (mHarvestPath, mCodexV8) of
                      (Nothing, _) -> pure (Right Nothing)
                      (Just harvestPath, Just ov) ->
                        let ver = cvoVer ov
                            base = takeFileName harvestPath
                            rel =
                              [ rustyV8DirName </> base <> ext
                              | ext <- [".sha256", ".sha512", ".b3"]
                              ]
                            msg = rustyV8CommitMessage ver
                            meta sha =
                              ReleaseMeta
                                { rmOwner = aeAssetsOwner env,
                                  rmRepo = aeAssetsRepo env,
                                  rmTag = rustyV8ReleaseTag ver,
                                  rmName = rustyV8ReleaseName ver,
                                  rmBody = msg,
                                  rmTargetCommitish = sha
                                }
                         in fmap Just
                              <$> publishAssetCycle
                                env
                                key
                                assetsRoot
                                [harvestPath]
                                (rustyV8SidecarPaths assetsRoot)
                                rel
                                msg
                                meta
                                stepsDoneRef
                                mh
                      (Just _, Nothing) ->
                        pure (Left (StopPublishFailed "internal: harvested rusty_v8 without pin" []))
                    -- Neither publish cycle starts before the gate passes.
                    afterGate = do
                      crates <-
                        publishAssetCycle
                          env
                          key
                          assetsRoot
                          paths
                          (sidecarPaths assetsRoot category pn)
                          cratesRel
                          cratesMsg
                          cratesMeta
                          stepsDoneRef
                          mh
                      case crates of
                        Left stop -> pure (Left stop)
                        Right primary -> do
                          rustyPub <- publishRusty
                          case rustyPub of
                            Left (StopPublishFailed err records) ->
                              pure (Left (StopPublishFailed err (primary : records)))
                            Left (StopHalted cause records) ->
                              pure (Left (StopHalted cause (primary : records)))
                            Left stop -> pure (Left stop)
                            Right _ ->
                              verifyPublishedAssets
                                env
                                overlayRoot
                                key
                                (renderPV targetVer)
                                (map takeFileName staged)
                                stepsDoneRef
                                mh
                    unitTail =
                      UnitTail
                        { utTechnique = depsTechniqueText eco,
                          utPath = Just "full",
                          utStaged = staged,
                          utPublishTags = cratesTag : maybeToList rustyTag,
                          utRelease = Just cratesTag,
                          utAssetNames = map (T.pack . takeFileName) staged,
                          utReleasePlans =
                            (cratesTag, releaseAssetNames paths)
                              : [(tag, releaseAssetNames [path]) | tag <- maybeToList rustyTag, path <- maybeToList mHarvestPath],
                          utPublishedBefore = False,
                          utAfterGate = afterGate,
                          utStepDone = markMaterializeStep stepsDoneRef mh key
                        }
                -- The Manifest is made from the locally built distfiles,
                -- seeded into DISTDIR since nothing is published yet.
                distDigests <- mapM (\p -> (takeFileName p,) <$> hashFile p) staged
                mhStatus mh key "regenerating manifest"
                seeded <- aeSeedDistfiles env key (mhStatus mh key) staged
                outcome <- case seeded of
                  Left err -> pure (ApplyHardFail key err False False)
                  Right () ->
                    overlayAfterAssets
                      env
                      overlayRoot
                      entry
                      eco
                      architectures
                      lines_
                      targetVer
                      distDigests
                      mReqVer
                      (writeSource plan assets targetVer)
                      mEbuildBody
                      (maybe [] snd mCargo)
                      mCodexV8
                      (gastownCheckout key (udWork unit </> "src"))
                      unitTail
                case outcome of
                  ApplySuccess {} -> do
                    deleteUnit unit
                    pure outcome
                  ApplySoftSkip {} -> do
                    deleteUnit unit
                    pure outcome
                  ApplyHardFail k failMsg half assetsPub ->
                    pure $
                      ApplyHardFail
                        k
                        (retainUnitError unit failMsg)
                        half
                        assetsPub

-- | @DepsAndAssets \<ecosystem\>@ for a held entry.
depsTechniqueText :: EcosystemSpec -> Text
depsTechniqueText eco = "DepsAndAssets " <> T.pack (takeWhile (/= ' ') (show eco))

-- | Verify every published asset at the URL the unit's ebuild names.
verifyPublishedAssets ::
  ApplyEnv ->
  FilePath ->
  PackageKey ->
  Text ->
  [FilePath] ->
  IORef Int ->
  MultiHandle PackageKey ->
  IO (Either AfterGateStop ())
verifyPublishedAssets env overlayRoot key pv names stepsDoneRef mh = do
  mhStatus mh key "verifying published asset"
  verified <-
    pcVerify
      (aePublish env)
      (assetsDownloadPrefix (aeAssetsOwner env) (aeAssetsRepo env))
      overlayRoot
      key
      pv
      (map T.pack names)
  case verified of
    Left (url, why) -> pure (Left (StopVerifyFailed url why))
    Right () -> do
      markMaterializeStep stepsDoneRef mh key "verifying published asset"
      pure (Right ())

-- | Build all required distfiles (primary + companions); paths in asset order.
materializeDistfiles ::
  ApplyEnv ->
  EcosystemSpec ->
  UpdateSource ->
  PackageEntry ->
  PackageKey ->
  RuntimeLanePlan ->
  Text ->
  Text ->
  -- | Unit @work/@.
  FilePath ->
  -- | Unit @out/@.
  FilePath ->
  [FilePath] ->
  IORef Int ->
  MultiHandle PackageKey ->
  -- | The last part is Cargo's ebuild body and @CRAFT_LANGS@ tags.
  IO (Either Text ([FilePath], Maybe Text, Maybe (Text, [Text])))
materializeDistfiles env eco src entry key plan pn pvNoRev workDir outDir assetNames stepsDoneRef mh =
  case assetNames of
    [] -> pure (Left "no required assets for materialize")
    (primaryName : companionNames) -> do
      primary <-
        materializePrimaryDistfile
          env
          eco
          src
          entry
          key
          plan
          pvNoRev
          workDir
          outDir
          primaryName
          stepsDoneRef
          mh
      case primary of
        Left err -> pure (Left err)
        Right (p, mReqVer, mCargo) -> do
          companions <-
            materializeCompanionAssets env key pn pvNoRev outDir companionNames
          pure $ case companions of
            Left err -> Left err
            Right extras -> Right (p : extras, mReqVer, mCargo)

-- | Build primary vendor/deps/crates tarball.
materializePrimaryDistfile ::
  ApplyEnv ->
  EcosystemSpec ->
  UpdateSource ->
  PackageEntry ->
  PackageKey ->
  RuntimeLanePlan ->
  Text ->
  FilePath ->
  FilePath ->
  FilePath ->
  IORef Int ->
  MultiHandle PackageKey ->
  IO (Either Text (FilePath, Maybe Text, Maybe (Text, [Text])))
materializePrimaryDistfile env eco src entry key plan pvNoRev workDir outDir tarballName stepsDoneRef mh =
  case (eco, src) of
    (Go mSub, GitHub owner repo prefix) -> do
      built <-
        buildVendorTarball
          (aeVendorOps env)
          (goVendorProgress stepsDoneRef mh key)
          owner
          repo
          prefix
          pvNoRev
          mSub
          workDir
          outDir
          tarballName
      pure $ case built of
        Left err -> Left err
        Right VendorResult {vrTarballPath = p, vrGoModVersion = mGo} ->
          Right (p, mGo, Nothing)
    (NpmEco, Npm npmPkg) -> do
      -- Lane selection already resolved engines.node or the donor atom.
      eng <- case plannedRuntimeReq plan (parseEbuildVersion pvNoRev) of
        Just req -> pure (Right req)
        Nothing -> (>>= npmMinimum npmPkg pvNoRev) <$> dpoFetchNpmEngines (aeDepsPlanOps env) npmPkg pvNoRev
      case eng of
        Left err -> pure (Left err)
        Right nodeReq -> do
          let progress = npmCacheProgress stepsDoneRef mh key
          built <-
            buildNpmDepsTarball
              (aeNpmCacheOps env)
              progress
              npmPkg
              pvNoRev
              nodeReq
              workDir
              outDir
              tarballName
          pure $ case built of
            Left err -> Left err
            Right p -> Right (p, Just nodeReq, Nothing)
    (Bun, GitHub owner repo prefix) -> do
      eng <-
        dpoFetchBunEngines (aeDepsPlanOps env) owner repo prefix pvNoRev
      case eng >>= mustRead pvNoRev of
        Left err -> pure (Left err)
        Right probe -> do
          let progress = bunCacheProgress stepsDoneRef mh key
              packMode = opencodeCompileFolder env entry pvNoRev <$ bunPackagingModeFor key
              bunMin = bunProbeMinimum probe
              bunEbuildVer =
                if isBunCompilePinPackage key
                  then fromMaybe bunMin (bunProbeExactPin probe)
                  else bunMin
          built <-
            buildBunDepsTarball
              (aeBunCacheOps env)
              progress
              packMode
              owner
              repo
              prefix
              pvNoRev
              bunMin
              workDir
              outDir
              tarballName
          pure ((,Just bunEbuildVer,Nothing) <$> built)
    (Cargo mLock mPkg mCargoSrc, GitHub owner repo prefix) -> do
      let plannedPv = parseEbuildVersion pvNoRev
      eDonor <-
        readDonorEbuild
          env
          (takeDirectory (pePath entry))
          (pePN entry)
          plannedPv
          (pePath entry)
      case eDonor of
        Left err -> pure (Left err)
        Right (Left donorPath) ->
          pure $
            Left $
              applyUnitErrorMessage $
                ApplyMissingDonorTemplate key (renderPV plannedPv) donorPath
        Right (Right (_donorPath, donorContent)) -> do
          let donorPath = _donorPath
          let progress = cargoCratesProgress stepsDoneRef mh key mCargoSrc
              plannedPv' = parseEbuildVersion pvNoRev
              tagFloor = fromMaybe Nothing (lookupDirectTagFloor plan plannedPv')
              samePv =
                case parseEbuildFileName (takeFileName donorPath) of
                  Just (_, verStr) ->
                    samePV (parseEbuildVersion (T.pack verStr)) plannedPv'
                  Nothing -> False
          built <-
            buildCargoCratesTarball
              (aeCargoOps env)
              progress
              owner
              repo
              prefix
              pvNoRev
              mLock
              mPkg
              mCargoSrc
              donorContent
              tagFloor
              samePv
              key
              (Map.lookup (key, pvNoRev) (aeCargoCommits env))
              (pePN entry)
              workDir
              outDir
              tarballName
          case built of
            Left err -> pure (Left err)
            Right
              CargoResult
                { crTarballPath = p,
                  crMsrv = msrv,
                  crEbuildBody = body,
                  crHarvestFloor = harvest,
                  crLocales = locales
                } ->
                case harvestVsLaneCeiling plan plannedPv' tagFloor harvest of
                  Left err -> pure (Left err)
                  Right () -> do
                    tags <- craftLanguageTags env locales
                    pure ((\langs -> (p, Just msrv, Just (body, langs))) <$> tags)
    (Sbcl, GitHub owner repo prefix) -> do
      eFloor <- fetchSbclFloor env owner repo prefix pvNoRev
      case eFloor of
        Left err -> pure (Left err)
        Right floorVer -> do
          let progress = sbclDepsProgress stepsDoneRef mh key
          built <-
            buildSbclDepsTarball
              (aeSbclDepsOps env)
              progress
              owner
              repo
              prefix
              pvNoRev
              workDir
              outDir
              tarballName
          pure $ case built of
            Left err -> Left err
            Right p -> Right (p, Just floorVer, Nothing)
    (Go _, _) -> pure (Left "DepsAndAssets Go requires a GitHub update source")
    (NpmEco, _) -> pure (Left "DepsAndAssets Npm requires an Npm update source")
    (Bun, _) -> pure (Left "DepsAndAssets Bun requires a GitHub update source")
    (Cargo {}, _) -> pure (Left "DepsAndAssets Cargo requires a GitHub update source")
    (Sbcl, _) -> pure (Left "DepsAndAssets Sbcl requires a GitHub update source")
    (Uv mSub, GitHub owner repo _prefix) -> do
      let plannedPv = parseEbuildVersion pvNoRev
          mSlot = plannedRuntimeReq plan plannedPv
          mTag = lookupUvRawTag plan plannedPv
      case (mSlot, mTag) of
        (Nothing, _) ->
          pure (Left "Uv plan is missing the python slot for this PV")
        (_, Nothing) ->
          pure (Left "Uv plan is missing the raw git tag for this PV")
        (Just slot, Just tag) -> do
          let progress = uvDepsProgress stepsDoneRef mh key
          built <-
            buildUvDepsTarball
              (aeUvDepsOps env)
              progress
              owner
              repo
              tag
              mSub
              slot
              workDir
              outDir
              tarballName
          pure $ case built of
            Left err -> Left err
            Right p -> Right (p, Just slot, Nothing)
    (Uv _, _) -> pure (Left "DepsAndAssets Uv requires a GitHub update source")
    (Pdm mSub, GitHub owner repo _prefix) -> do
      let plannedPv = parseEbuildVersion pvNoRev
          mSlot = plannedRuntimeReq plan plannedPv
          mTag = lookupUvRawTag plan plannedPv
      case (mSlot, mTag) of
        (Nothing, _) ->
          pure (Left "Pdm plan is missing the python slot for this PV")
        (_, Nothing) ->
          pure (Left "Pdm plan is missing the raw git tag for this PV")
        (Just slot, Just tag) -> do
          let progress = pdmDepsProgress stepsDoneRef mh key
          built <- runExceptT $ do
            inventory <- ExceptT (discoverPythonSlots (aeDepsPlanOps env))
            ExceptT $
              buildPdmDepsTarball
                (aePdmDepsOps env)
                inventory
                progress
                owner
                repo
                tag
                mSub
                slot
                workDir
                outDir
                tarballName
          pure $ case built of
            Left err -> Left err
            Right p -> Right (p, Just slot, Nothing)
    (Pdm _, _) -> pure (Left "DepsAndAssets Pdm requires a GitHub update source")

-- | After pack, fail closed if harvest exceeds any selecting rust ceiling.
harvestVsLaneCeiling ::
  RuntimeLanePlan ->
  EbuildVersion ->
  Maybe Text ->
  Maybe Text ->
  Either Text ()
harvestVsLaneCeiling plan pv tagFloor harvest =
  case harvest of
    Nothing -> Right ()
    Just h ->
      case bindingCeilings of
        [] -> Right ()
        (c : _) ->
          Left
            ( "Cargo harvest rust-version "
                <> h
                <> " exceeds rust ceiling "
                <> renderPVNoRev c
                <> " for "
                <> renderPVNoRev pv
                <> " (tag floor "
                <> fromMaybe "absent" tagFloor
                <> ")"
            )
  where
    bindingCeilings =
      [ c
      | lt <- glpLanes plan,
        Just lpv <- [ltPackagePV lt],
        samePV lpv pv,
        Just c <- [ltCeiling lt],
        rustMinVerTooLow (renderPVNoRev c) hNeed
      ]
    hNeed = fromMaybe "0.0.0" harvest

-- | Companion distfiles required beyond the primary tarball.
-- Opencode is deps-only; no package currently publishes companions.
materializeCompanionAssets ::
  ApplyEnv ->
  PackageKey ->
  Text ->
  Text ->
  FilePath ->
  [FilePath] ->
  IO (Either Text [FilePath])
materializeCompanionAssets _ _ _ _ _ [] = pure (Right [])
materializeCompanionAssets _ key _ _ _ names =
  pure $
    Left
      ( "unknown companion assets for "
          <> let PackageKey k = key
              in k
                   <> ": "
                   <> T.intercalate ", " (map T.pack names)
      )

-- | The folder that opencode's donor ebuild compiles in, relative to the
-- clone: its @src_compile@ @cd@ target, which must exist there and hold
-- @script/build.ts@. Does not rewrite the @cd@ path.
opencodeCompileFolder ::
  ApplyEnv ->
  PackageEntry ->
  Text ->
  -- | The clone.
  FilePath ->
  IO (Either Text FilePath)
opencodeCompileFolder env entry pvNoRev cloneDir = do
  let pkgDir = takeDirectory (pePath entry)
      plannedPv = parseEbuildVersion pvNoRev
  eDonor <-
    readDonorEbuild env pkgDir (pePN entry) plannedPv (pePath entry)
  case eDonor of
    Left err -> pure (Left err)
    Right (Left donorPath) ->
      pure $
        Left $
          applyUnitErrorMessage $
            ApplyMissingDonorTemplate (peKey entry) (renderPV plannedPv) donorPath
    Right (Right (donorPath, donorContent)) -> do
      case first (inEbuild donorPath) (parseSrcCompileCd donorContent) of
        Left err -> pure (Left err)
        Right Nothing ->
          pure $
            Left $
              "could not parse src_compile cd for opencode-" <> pvNoRev
        Right (Just rel) -> do
          let cwd = cloneDir </> T.unpack rel
              buildTs = cwd </> "script" </> "build.ts"
          cwdExists <- doesDirectoryExist cwd
          if not cwdExists
            then
              pure $
                Left $
                  "opencode-"
                    <> pvNoRev
                    <> " compile cwd missing: "
                    <> rel
            else do
              tsExists <- doesFileExist buildTs
              if not tsExists
                then
                  pure $
                    Left $
                      "opencode-"
                        <> pvNoRev
                        <> " missing script/build.ts under "
                        <> rel
                else pure (Right (T.unpack rel))

npmCacheProgress :: IORef Int -> MultiHandle PackageKey -> PackageKey -> NpmCacheProgress
npmCacheProgress stepsDoneRef mh key =
  NpmCacheProgress
    { ncpOnPackStart = mhStatus mh key "npm pack",
      ncpOnPackDone = markMaterializeStep stepsDoneRef mh key "npm pack",
      ncpOnInstallStart = mhStatus mh key "npm cache install",
      ncpOnInstallDone = markMaterializeStep stepsDoneRef mh key "npm cache install",
      ncpOnCompressStart = mhStatus mh key "compressing tarball",
      ncpOnCompressDone = markMaterializeStep stepsDoneRef mh key "compressing tarball"
    }

bunCacheProgress :: IORef Int -> MultiHandle PackageKey -> PackageKey -> BunCacheProgress
bunCacheProgress stepsDoneRef mh key =
  BunCacheProgress
    { bcpOnCloneStart = mhStatus mh key "cloning upstream",
      bcpOnCloneDone = markMaterializeStep stepsDoneRef mh key "cloning upstream",
      bcpOnInstallStart = mhStatus mh key "bun install",
      bcpOnArm64Start = mhStatus mh key "building for arm64",
      bcpOnInstallDone = markMaterializeStep stepsDoneRef mh key "bun install",
      bcpOnCompressStart = mhStatus mh key "compressing tarball",
      bcpOnCompressDone = markMaterializeStep stepsDoneRef mh key "compressing tarball"
    }

cargoCratesProgress :: IORef Int -> MultiHandle PackageKey -> PackageKey -> CargoSource -> CargoProgress
cargoCratesProgress stepsDoneRef mh key cargoSrc =
  let cloneLabel = case cargoSrc of
        CargoGitTag -> "cloning upstream"
        CargoGitTagGenerateLock -> "cloning upstream"
        CargoCratesIo -> "fetching published crate"
   in CargoProgress
        { cgpOnCloneStart = mhStatus mh key cloneLabel,
          cgpOnCloneDone = markMaterializeStep stepsDoneRef mh key cloneLabel,
          cgpOnPycargoStart = mhStatus mh key "pycargoebuild",
          cgpOnPycargoDone = markMaterializeStep stepsDoneRef mh key "pycargoebuild",
          cgpOnStageCrate = mhStatus mh key . crateStageStatus,
          cgpOnVendorStart = mhStatus mh key "vendoring git crates",
          cgpOnPackStart = mhStatus mh key "crates pack",
          cgpOnPackDone = markMaterializeStep stepsDoneRef mh key "crates pack"
        }

-- | Status text for one staging pass. Singular when the lock lists one crate.
crateStageStatus :: Int -> Text
crateStageStatus n =
  "staging " <> T.pack (show n) <> if n == 1 then " crate" else " crates"

-- | Open a per-unit Docker session when configured; otherwise keep injected ops.
withFullPathMaterializeSession ::
  ApplyEnv ->
  UnitDirs ->
  Text ->
  Text ->
  Text ->
  (ApplyEnv -> IO (Either Text a)) ->
  IO (Either Text a)
withFullPathMaterializeSession env unit category pn pv action =
  case aeMaterializeDocker env of
    Nothing -> action env
    Just (cfg, dockerRun) ->
      withUnitMaterializeSession
        (mhMetrics (aeMulti env))
        productionCgroupRoots
        dockerRun
        cfg
        MaterializeUnitRef
          { murCategory = category,
            murPackage = pn,
            murPV = pv
          }
        unit
        ( \runner ->
            action
              ( env
                  { aeVendorOps = (mkVendorOps (aeXzThreads env) (aePackSlot env) runner) {voFreeBytes = aeFreeBytes env},
                    aeNpmCacheOps = mkNpmCacheOps (aeXzThreads env) (aePackSlot env) runner,
                    aeBunCacheOps = (mkBunCacheOps (aeXzThreads env) (aePackSlot env) runner) {bcoFreeBytes = aeFreeBytes env},
                    aeCargoOps = (mkCargoOps (aeJobs env) (aeXzThreads env) (aePackSlot env) runner) {coFreeBytes = aeFreeBytes env},
                    aeSbclDepsOps = (mkSbclDepsOps (aeXzThreads env) (aePackSlot env) runner) {sdoFreeBytes = aeFreeBytes env},
                    aeUvDepsOps = (mkUvDepsOps (aeXzThreads env) (aePackSlot env) runner) {udoFreeBytes = aeFreeBytes env},
                    aePdmDepsOps = (mkPdmDepsOps (aeXzThreads env) (aePackSlot env) runner) {pdoFreeBytes = aeFreeBytes env}
                  }
              )
        )

-- | Full-path SBCL materialize has more host steps than the generic 7-slot
-- budget (clone, qlot, fff, compress); only clone/compress mark the shared
-- materialize counters so totals stay aligned with other ecosystems.
sbclDepsProgress :: IORef Int -> MultiHandle PackageKey -> PackageKey -> SbclDepsProgress
sbclDepsProgress stepsDoneRef mh key =
  SbclDepsProgress
    { sdpOnCloneStart = mhStatus mh key "cloning upstream",
      sdpOnCloneDone = markMaterializeStep stepsDoneRef mh key "cloning upstream",
      sdpOnQlotStart = mhStatus mh key "qlot install",
      sdpOnQlotDone = pure (),
      sdpOnFffStart = mhStatus mh key "vendoring fff",
      sdpOnFffDone = pure (),
      sdpOnCompressStart = mhStatus mh key "compressing tarball",
      sdpOnCompressDone = markMaterializeStep stepsDoneRef mh key "compressing tarball"
    }

-- | Full-path Uv materialize syncs inside the pack phase. Only clone and
-- pack mark the shared counter.
uvDepsProgress :: IORef Int -> MultiHandle PackageKey -> PackageKey -> UvDepsProgress
uvDepsProgress stepsDoneRef mh key =
  UvDepsProgress
    { udpOnCloneStart = mhStatus mh key "cloning upstream",
      udpOnCloneDone = markMaterializeStep stepsDoneRef mh key "cloning upstream",
      udpOnPackStart = mhStatus mh key "packing sdists",
      udpOnPackDone = markMaterializeStep stepsDoneRef mh key "packing sdists"
    }

-- | Full-path Pdm materialize syncs inside the pack phase. Only clone and
-- pack mark the shared counter.
pdmDepsProgress :: IORef Int -> MultiHandle PackageKey -> PackageKey -> PdmDepsProgress
pdmDepsProgress stepsDoneRef mh key =
  PdmDepsProgress
    { pdpOnCloneStart = mhStatus mh key "cloning upstream",
      pdpOnCloneDone = markMaterializeStep stepsDoneRef mh key "cloning upstream",
      pdpOnPackStart = mhStatus mh key "packing dists",
      pdpOnPackDone = markMaterializeStep stepsDoneRef mh key "packing dists"
    }

reuseDepsReleaseAsset ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  UpdateSource ->
  EcosystemSpec ->
  RuntimeLanePlan ->
  AssetsPlan ->
  EbuildArchitectures ->
  [SuccessLine] ->
  EbuildVersion ->
  FilePath ->
  Text ->
  Text ->
  Text ->
  -- | (basename, browser_download_url) for every required asset.
  [(FilePath, Text)] ->
  IORef Int ->
  IO ApplyOutcome
reuseDepsReleaseAsset
  env
  overlayRoot
  entry
  src
  eco
  plan
  assets
  architectures
  lines_
  targetVer
  assetsRoot
  category
  pn
  pvNoRev
  namedUrls
  stepsDoneRef = do
    let key = peKey entry
        mh = aeMulti env
        release = releaseTag pn (assetVersion assets targetVer)
        reusedLines = markSuccessLinesReused release lines_
        verifyLabel = case eco of
          Go _ -> "verifying vendor asset"
          Cargo {} -> "verifying crates asset"
          NpmEco -> "verifying deps asset"
          Bun -> "verifying deps asset"
          Sbcl -> "verifying deps asset"
          Uv _ -> "verifying deps asset"
          Pdm _ -> "verifying deps asset"
    unit <-
      ensureUnit (aeTempRun env) category pn pvNoRev UnitReuse
    mhStatus mh key "reusing release assets"
    dlResult <- downloadNamedAssets (aeReleaseOps env) (udOut unit) namedUrls
    case dlResult of
      Left err ->
        pure $
          ApplyHardFail
            key
            ( retainUnitError
                unit
                ("download of existing release asset failed: " <> err)
            )
            False
            True
      Right localPaths ->
        aeReserveDistFetch env key (mhStatus (aeMulti env) key) localPaths >>= \case
          Left err -> pure (ApplyHardFail key (retainUnitError unit err) False True)
          Right () -> do
            distDigests <- mapM (\p -> (takeFileName p,) <$> hashFile p) localPaths
            markMaterializeStep stepsDoneRef mh key "reusing release assets"
            mhStatus mh key verifyLabel
            sideCheck <- checkAllSidecars assetsRoot category pn distDigests
            case sideCheck of
              Left err ->
                pure $
                  ApplyHardFail key (retainUnitError unit err) False True
              Right () -> do
                craftLayout <- reuseCraftLayout env key pn pvNoRev release localPaths
                let lookupFailed err = ApplyHardFail key err False True
                reqResult <- case eco of
                  Go mSub ->
                    case src of
                      GitHub owner repo prefix ->
                        bimap lookupFailed Just <$> fetchGoModVersion env owner repo prefix pvNoRev mSub
                      _ -> pure (Right Nothing)
                  Cargo {} -> do
                    eDonor <- case craftLayout of
                      Left err -> pure (Left err)
                      Right _ ->
                        readDonorEbuild
                          env
                          (takeDirectory (pePath entry))
                          (pePN entry)
                          targetVer
                          (pePath entry)
                    case eDonor of
                      Left err -> pure (Left (ApplyHardFail key err False True))
                      Right (Left donorPath) ->
                        pure $
                          Left $
                            applyUnitHardFail
                              key
                              ( ApplyMissingDonorTemplate
                                  key
                                  (renderPV targetVer)
                                  donorPath
                              )
                              False
                              True
                      Right (Right (donorPath, donorContent)) -> do
                        let mTag = fromMaybe Nothing (lookupDirectTagFloor plan targetVer)
                        pure $
                          bimap
                            (\err -> ApplyHardFail key (inEbuild donorPath err) False True)
                            (cargoReuseWriteFloor mTag)
                            (ebuildRustMinVer donorContent)
                  Sbcl ->
                    case src of
                      GitHub owner repo prefix ->
                        bimap lookupFailed Just <$> fetchSbclFloor env owner repo prefix pvNoRev
                      _ -> pure (Right Nothing)
                  Uv _ ->
                    pure (Right (plannedRuntimeReq plan (parseEbuildVersion pvNoRev)))
                  Pdm _ ->
                    pure (Right (plannedRuntimeReq plan (parseEbuildVersion pvNoRev)))
                  NpmEco -> do
                    atom <-
                      case plannedRuntimeReq plan (parseEbuildVersion pvNoRev) of
                        Just ver -> pure (Right (Just (nodejsBdependAtom ver)))
                        Nothing -> fetchRequiredBdependAtom env eco src key pvNoRev
                    pure (bimap lookupFailed nodeOrBunAtomVersion atom)
                  Bun ->
                    bimap lookupFailed nodeOrBunAtomVersion
                      <$> fetchRequiredBdependAtom env eco src key pvNoRev
                case reqResult of
                  Left failOutcome -> do
                    -- Donor-template hard-fail is structured; attach unit path.
                    case failOutcome of
                      ApplyHardFail k failMsg half assetsPub ->
                        pure $
                          ApplyHardFail
                            k
                            (retainUnitError unit failMsg)
                            half
                            assetsPub
                      other -> pure other
                  Right mReq -> do
                    markMaterializeStep stepsDoneRef mh key verifyLabel
                    mhStatus mh key "regenerating manifest"
                    eCheckout <- gastownReuseCheckout env src key pvNoRev (udWork unit)
                    case eCheckout of
                      Left err ->
                        pure $
                          ApplyHardFail
                            key
                            (retainUnitError unit err)
                            False
                            True
                      Right mCheckout -> do
                        outcome <-
                          overlayAfterAssets
                            env
                            overlayRoot
                            entry
                            eco
                            architectures
                            reusedLines
                            targetVer
                            distDigests
                            mReq
                            (writeSource plan assets targetVer)
                            Nothing
                            (fromRight [] craftLayout)
                            Nothing
                            mCheckout
                            UnitTail
                              { utTechnique = depsTechniqueText eco,
                                utPath = Just "reuse",
                                utStaged = [],
                                utPublishTags = [],
                                utRelease = Just release,
                                utAssetNames = map (T.pack . fst) namedUrls,
                                utReleasePlans = [(release, map (T.pack . fst) namedUrls)],
                                utPublishedBefore = True,
                                utAfterGate = pure (Right ()),
                                utStepDone = markMaterializeStep stepsDoneRef mh key
                              }
                        case outcome of
                          ApplySuccess k sls paths -> do
                            deleteUnit unit
                            pure (ApplySuccess k sls paths)
                          ApplySoftSkip k reason -> do
                            deleteUnit unit
                            pure (ApplySoftSkip k reason)
                          ApplyHardFail k failMsg half assetsPub ->
                            pure $
                              ApplyHardFail
                                k
                                (retainUnitError unit failMsg)
                                half
                                assetsPub

downloadNamedAssets ::
  ReleaseOps ->
  FilePath ->
  [(FilePath, Text)] ->
  IO (Either Text [FilePath])
downloadNamedAssets _ _ [] = pure (Right [])
downloadNamedAssets ops tmpDir ((name, url) : rest) = do
  let dest = tmpDir </> name
  dl <- roDownloadAsset ops url dest
  case dl of
    Left err -> pure (Left err)
    Right () -> do
      more <- downloadNamedAssets ops tmpDir rest
      pure $ case more of
        Left err -> Left err
        Right ps -> Right (dest : ps)

checkAllSidecars ::
  FilePath ->
  Text ->
  Text ->
  [(FilePath, FileDigests)] ->
  IO (Either Text ())
checkAllSidecars _ _ _ [] = pure (Right ())
checkAllSidecars assetsRoot category pn ((name, digests) : rest) = do
  sideCheck <-
    checkSidecarSha512IfPresent
      assetsRoot
      category
      pn
      name
      (digestSHA512 digests)
  case sideCheck of
    Left err -> pure (Left err)
    Right () -> checkAllSidecars assetsRoot category pn rest

-- | Optional assets-repo sidecar SHA512 cross-check (only when file exists).
checkSidecarSha512IfPresent ::
  FilePath ->
  Text ->
  Text ->
  FilePath ->
  Text ->
  IO (Either Text ())
checkSidecarSha512IfPresent assetsRoot category pn tarballName expectedSha = do
  let sp = sidecarPaths assetsRoot category pn tarballName
      path = spSha512 sp
  exists <- doesFileExist path
  if not exists
    then pure (Right ())
    else do
      text <- TIO.readFile path -- allow-non-ebuild: sidecar
      case T.words (T.strip text) of
        (hex : _)
          | T.toLower hex == T.toLower expectedSha -> pure (Right ())
          | otherwise ->
              pure $
                Left
                  ( "assets-repo sidecar SHA512 disagrees with GitHub release asset for "
                      <> T.pack tarballName
                      <> " (assets repo and release are out of sync)"
                  )
        _ ->
          pure $
            Left
              ( "could not parse assets-repo SHA512 sidecar for "
                  <> T.pack tarballName
              )

-- | Full-path Gas Town already cloned under unit @work/src@.
gastownCheckout :: PackageKey -> FilePath -> Maybe FilePath
gastownCheckout key dir
  | isGastownKey key = Just dir
  | otherwise = Nothing

-- | The reuse path opens no container, so it has no clone. Gas Town's version
-- gates are fetched as single files into a directory of the unit.
gastownReuseCheckout ::
  ApplyEnv ->
  UpdateSource ->
  PackageKey ->
  Text ->
  FilePath ->
  IO (Either Text (Maybe FilePath))
gastownReuseCheckout env src key pv workDir
  | not (isGastownKey key) = pure (Right Nothing)
  | otherwise =
      case src of
        GitHub owner repo prefix -> runExceptT $ do
          for_ gateFiles $ \path ->
            lift (dpoFetchFile (aeDepsPlanOps env) owner repo (versionTag prefix pv) path) >>= \case
              FileBody body -> lift $ do
                createDirectoryIfMissing True (takeDirectory (dest </> path))
                TIO.writeFile (dest </> path) body -- allow-non-ebuild: gastown tag source
                -- The gate parser reports a file that is not there.
              FileMissing -> pure ()
              FileFailed err -> throwE ("dev-util/gastown: could not read the dependency gates: " <> err)
          pure (Just dest)
        _ ->
          pure
            ( Left
                "dev-util/gastown: GitHub source is required to read MinDoltVersion and the Beads version gate"
            )
  where
    dest = workDir </> "gate"

-- | go.mod @go@ directive for BDEPEND without a vendor clone (reuse path).
fetchGoModVersion ::
  ApplyEnv ->
  Text ->
  Text ->
  Text ->
  Text ->
  Maybe FilePath ->
  IO (Either Text Text)
fetchGoModVersion env owner repo prefix pvNoRev mSub = do
  let tag = versionTag prefix pvNoRev
      key =
        GoModKey
          { gmkOwner = owner,
            gmkRepo = repo,
            gmkTag = tag,
            gmkSubdir = mSub
          }
  (>>= mustRead pvNoRev) <$> fetchGoReq (dpoFetchGoMod (aeDepsPlanOps env)) key

-- | The SBCL floor of a version that is being built or written.
fetchSbclFloor :: ApplyEnv -> Text -> Text -> Text -> Text -> IO (Either Text Text)
fetchSbclFloor env owner repo prefix pvNoRev = do
  fetched <- dpoFetchSbclVersion (aeDepsPlanOps env) owner repo prefix pvNoRev
  pure (sbclRequirement (versionTag prefix pvNoRev) fetched >>= mustRead pvNoRev)

------------------------------------------------------------------------
-- Pin-keyed rusty-v8 harvest / publish (Codex only)
------------------------------------------------------------------------

isCodexKey :: PackageKey -> Bool
isCodexKey (PackageKey "dev-util/codex") = True
isCodexKey _ = False

cargoLockPath :: EcosystemSpec -> Text -> Text -> FilePath -> FilePath
cargoLockPath eco pn pv workDir =
  let srcDir = workDir </> "src"
      root = case eco of
        Cargo mLock _ CargoGitTag -> maybe srcDir (srcDir </>) mLock
        Cargo mLock _ CargoGitTagGenerateLock -> maybe srcDir (srcDir </>) mLock
        Cargo _ _ CargoCratesIo -> srcDir </> (T.unpack pn <> "-" <> T.unpack pv)
        Go _ -> srcDir
        NpmEco -> srcDir
        Bun -> srcDir
        Sbcl -> srcDir
        Uv mSub -> maybe srcDir (srcDir </>) mSub
        Pdm mSub -> maybe srcDir (srcDir </>) mSub
   in root </> "Cargo.lock"

-- | After crates exist: reuse or harvest rusty_v8 for Codex. Other packages skip.
prepareCodexRustyV8 ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  EcosystemSpec ->
  Text ->
  Text ->
  FilePath ->
  FilePath ->
  FilePath ->
  Maybe Text ->
  IO (Either Text (Maybe FilePath, Maybe CodexV8Overlay))
prepareCodexRustyV8 env _overlayRoot entry eco pn pv assetsRoot workDir outDir _mEbuildBody
  | not (isCodexKey (peKey entry)) = pure (Right (Nothing, Nothing))
  | otherwise = do
      let lockPath = cargoLockPath eco pn pv workDir
      hasLock <- doesFileExist lockPath
      if not hasLock
        then
          pure $
            Left
              ( "Cargo.lock not found for rusty_v8 harvest at "
                  <> T.pack lockPath
              )
        else do
          lockBody <- TIO.readFile lockPath -- allow-non-ebuild: Cargo.lock
          case parseV8RegistryPin lockBody of
            Nothing -> pure (Right (Nothing, Nothing))
            Just ver -> do
              eDonor <-
                readDonorEbuild
                  env
                  (takeDirectory (pePath entry))
                  pn
                  (parseEbuildVersion pv)
                  (pePath entry)
              let donorPin = case eDonor of
                    Right (Right (path, body)) -> first (inEbuild path) (readVariable "RUSTY_V8_VER" body)
                    _ -> Right Nothing
              case donorPin of
                Left err -> pure (Left err)
                Right pin ->
                  resolveCodexRustyV8
                    env
                    assetsRoot
                    workDir
                    outDir
                    ver
                    (pin == Just ver)

resolveCodexRustyV8 ::
  ApplyEnv ->
  FilePath ->
  FilePath ->
  FilePath ->
  Text ->
  -- | The donor ebuild has this version already.
  Bool ->
  IO (Either Text (Maybe FilePath, Maybe CodexV8Overlay))
resolveCodexRustyV8 env assetsRoot workDir outDir ver samePin = do
  let base = rustyV8SnapshotBasename ver
      tag = rustyV8ReleaseTag ver
      sp = rustyV8SidecarPaths assetsRoot base
      ops = aeReleaseOps env
      owner = aeAssetsOwner env
      repo = aeAssetsRepo env
  tagRes <- roGetReleaseByTag ops owner repo tag
  case tagRes of
    Left err -> pure (Left ("rusty-v8 release lookup failed: " <> err))
    Right mInfo -> do
      sidesOk <- rustyV8SidecarsPresent sp
      case (mInfo, sidesOk) of
        (Just info, True)
          | Just asset <- findAssetByName info (T.pack base) -> do
              let dest = outDir </> base
              dl <- roDownloadAsset ops (raBrowserDownloadUrl asset) dest
              case dl of
                Left err ->
                  pure (Left ("rusty-v8 asset download failed: " <> err))
                Right () -> do
                  digests <- hashFile dest
                  match <- sidecarsMatchDigests sp digests
                  case match of
                    Left err -> pure (Left err)
                    Right () -> do
                      gcs <-
                        if samePin
                          then pure (Right Nothing)
                          else fmap Just <$> gcsFromSnapshotOrTree (mhMetrics (aeMulti env)) dest workDir
                      pure $ case gcs of
                        Left err -> Left err
                        Right mGcs ->
                          Right
                            ( Nothing,
                              Just (codexOverlay ver mGcs)
                            )
          | otherwise ->
              pure $
                Left
                  ( "existing rusty-v8 release "
                      <> tag
                      <> " is missing "
                      <> T.pack base
                      <> "; remove or repair that release externally before retrying"
                  )
        (Just _, False) ->
          pure $
            Left
              ( "existing rusty-v8 release "
                  <> tag
                  <> " does not match assets-worktree checksums; remove or repair \
                     \that release externally before retrying"
              )
        (Nothing, _) -> do
          harvested <-
            harvestRustyV8Snapshot
              (coCloneRecursiveSubmodules (aeCargoOps env))
              (coPackTree (aeCargoOps env))
              Nothing
              ver
              workDir
              outDir
          case harvested of
            Left err -> pure (Left err)
            Right path -> do
              gcs <-
                if samePin
                  then pure (Right Nothing)
                  else fmap Just <$> gcsFromCloneTree workDir
              pure $ case gcs of
                Left err -> Left err
                Right mGcs ->
                  Right
                    ( Just path,
                      Just (codexOverlay ver mGcs)
                    )

codexOverlay :: Text -> Maybe V8GcsLinuxDists -> CodexV8Overlay
codexOverlay ver mGcs =
  CodexV8Overlay
    { cvoVer = ver,
      cvoClangDist = v8ClangDist <$> mGcs,
      cvoRustTcDist = v8RustTcDist <$> mGcs
    }

rustyV8SidecarsPresent :: SidecarPaths -> IO Bool
rustyV8SidecarsPresent sp = do
  a <- doesFileExist (spSha256 sp)
  b <- doesFileExist (spSha512 sp)
  c <- doesFileExist (spB3 sp)
  pure (a && b && c)

sidecarsMatchDigests :: SidecarPaths -> FileDigests -> IO (Either Text ())
sidecarsMatchDigests sp digests = do
  sha256 <- sidecarHex (spSha256 sp)
  sha512 <- sidecarHex (spSha512 sp)
  b3 <- sidecarHex (spB3 sp)
  pure $
    case (sha256, sha512, b3) of
      (Right h256, Right h512, Right hb3)
        | h256 == T.toLower (digestSHA256 digests)
            && h512 == T.toLower (digestSHA512 digests)
            && hb3 == T.toLower (digestBLAKE3 digests) ->
            Right ()
        | otherwise ->
            Left
              "rusty-v8 snapshot bytes do not match assets-worktree checksum sidecars"
      (Left err, _, _) -> Left err
      (_, Left err, _) -> Left err
      (_, _, Left err) -> Left err

sidecarHex :: FilePath -> IO (Either Text Text)
sidecarHex path = do
  text <- TIO.readFile path -- allow-non-ebuild: sidecar
  pure $
    case T.words (T.strip text) of
      (hex : _) -> Right (T.toLower hex)
      _ -> Left ("could not parse rusty-v8 sidecar " <> T.pack path)

gcsFromCloneTree :: FilePath -> IO (Either Text V8GcsLinuxDists)
gcsFromCloneTree workDir = do
  let depsPath = workDir </> "rusty_v8" </> "v8" </> "DEPS"
  exists <- doesFileExist depsPath
  if not exists
    then pure (Left ("v8/DEPS missing after rusty_v8 clone at " <> T.pack depsPath))
    else parseV8DepsGcsLinux <$> TIO.readFile depsPath -- allow-non-ebuild: work-tree

gcsFromSnapshotOrTree :: Metrics -> FilePath -> FilePath -> IO (Either Text V8GcsLinuxDists)
gcsFromSnapshotOrTree m tarball workDir = do
  let depsPath = workDir </> "rusty_v8" </> "v8" </> "DEPS"
  exists <- doesFileExist depsPath
  if exists
    then parseV8DepsGcsLinux <$> TIO.readFile depsPath -- allow-non-ebuild: work-tree
    else do
      extracted <- extractV8DepsFromSnapshot m tarball
      pure $ case extracted of
        Left err -> Left err
        Right body -> parseV8DepsGcsLinux body

releaseAssetNames :: [FilePath] -> [Text]
releaseAssetNames = map (T.pack . takeFileName)

publishAssetCycle ::
  ApplyEnv ->
  PackageKey ->
  FilePath ->
  [FilePath] ->
  (FilePath -> SidecarPaths) ->
  [FilePath] ->
  Text ->
  (Text -> ReleaseMeta) ->
  IORef Int ->
  MultiHandle PackageKey ->
  IO (Either AfterGateStop ReleaseRecord)
publishAssetCycle env key assetsRoot paths sidecarFn relSidecars msg mkMeta stepsDoneRef mh =
  pcWithRepoLock (aePublish env) (aeAssetsLock env) $
    stage "sidecars" (Right <$> writeChecksums) $ \() ->
      stage "commit" commitSidecars $ \() ->
        stage "commit-head" (goLastCommit git assetsRoot relSidecars) $ \commitSha -> do
          markMaterializeStep stepsDoneRef mh key "committing assets"
          mhStatus mh key "pushing assets"
          stage "push" pushAssets $ \() -> do
            markMaterializeStep stepsDoneRef mh key "pushing assets"
            mhStatus mh key "uploading release asset"
            whilePublishing $ do
              released <- roCreateReleaseWithAssets (aeReleaseOps env) (mkMeta commitSha) paths
              case released of
                Left (ReleaseTagRejected err) ->
                  pure (failed "create" Nothing False err)
                Left (ReleaseCreateFailed err) ->
                  pure (failed "create" Nothing True err)
                Left (ReleaseUploadFailed err cleanup) ->
                  pure (failed "upload" (Just cleanup) (cleanup `notElem` map ReleaseDeleted [TagDeleted, TagKept]) (err <> leftover cleanup))
                Right () -> do
                  markMaterializeStep stepsDoneRef mh key "uploading release asset"
                  pure (Right (ReleaseRecord tag names "completed" publicationStages Nothing Nothing False))
  where
    git = aeGitOps env
    tag = rmTag (mkMeta "")
    names = releaseAssetNames paths
    leftover = \case
      ReleaseCleanupUnconfirmed err -> "; the release may still exist, because deleting it failed: " <> err
      ReleaseDeleted (TagUnconfirmed err) -> "; the tag may still exist, because deleting it failed: " <> err
      ReleaseDeleted _ -> ""
    failed name cleanup uncertain err =
      let record = ReleaseRecord tag names "failed" (takeWhile (/= name) publicationStages) (Just name) cleanup uncertain
       in Left (StopPublishFailed (tag <> " (" <> name <> "): " <> err) [record])
    whilePublishing action =
      readIORef (pcHalted (aePublish env)) >>= \case
        Just cause -> pure (Left (StopHalted cause []))
        Nothing -> action
    stage :: Text -> IO (Either Text a) -> (a -> IO (Either AfterGateStop ReleaseRecord)) -> IO (Either AfterGateStop ReleaseRecord)
    stage name action next = whilePublishing $ do
      result <- tryIOError action
      case result of
        Left err -> pure (failed name Nothing (name == "push") (T.pack (show err)))
        Right (Left err) -> pure (failed name Nothing (name == "push") err)
        Right (Right value) -> next value
    -- An earlier attempt may have committed the same checksums.
    commitSidecars =
      goPathsDirty git assetsRoot relSidecars >>= \case
        Left err -> pure (Left err)
        Right False -> pure (Right ())
        Right True -> goAddAndCommit git assetsRoot relSidecars msg
    pushAssets =
      aeGitOperationsHealth env >>= \case
        Left err -> pure (Left err)
        Right () -> goPush git assetsRoot
    writeChecksums = do
      mhStatus mh key "committing assets"
      mapM_
        ( \p -> do
            digests <- hashFile p
            let sp = sidecarFn (takeFileName p)
            createDirectoryIfMissing True (takeDirectory (spSha256 sp))
            writeSidecars (takeFileName p) digests (spSha256 sp) (spSha512 sp) (spB3 sp)
        )
        paths
