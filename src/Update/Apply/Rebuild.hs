{-# LANGUAGE OverloadedStrings #-}

-- | Plan phase of @rebuild@: the overlay's own versions of named packages,
-- each as a new revision with newly built assets.
module Update.Apply.Rebuild
  ( RebuildSelection,
    rebuildEntries,
    selectRebuild,
    planRebuild,
    rebuildFindingMessage,
  )
where

import CLI.Progress (MultiHandle, ProgressConfig, mhStatus)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, withExceptT)
import Data.Either (partitionEithers)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (nubBy)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Types (Ebuild (..))
import Overlay.Version (EbuildVersion (..), renderPV, renderPVNoRev, samePV)
import Update.Apply.Plan
  ( DepsWork (..),
    PackagePlanResult (..),
    PlannedWork (..),
    loadNpmDonor,
    planEach,
    planProgress,
  )
import Update.Architectures (noArchitectureError)
import Update.Architectures.Plan (ruledPlan)
import Update.Assets.Layout (AssetsPlan (..))
import Update.Check (PackageEntry (..))
import Update.Deps.Plan (DepsPlanOps (..), planDepsPackageWithProgressDonor)
import Update.EbuildEdit (TagArchive (..), ebuildTagArchive, writeVersionForPlannedPV)
import Update.EbuildSelection (InventoryFile (..), inventoryFromEbuild, selectCanonicalSamePV)
import Update.EbuildText (ebuildAssetsRev)
import Update.Go.Lanes (PlanError (..), RuntimeLanePlan (..), planErrorMessage)
import Update.Go.Plan (PlanProgress (..), localNonLivePVs)
import Update.Hardcoded (lookupArches, lookupPolicy)
import Update.OverlayTree (ObserveOverlay, readEbuild)
import Update.TagGuard (TagChange (..), collectUpstreamTags, ebuildTagChange, tagFindingMessage)
import Update.Types
  ( EcosystemSpec,
    PackageKey,
    PackagePolicy (..),
    UpdateSource (..),
    UpdateTechnique (..),
    packageKeyText,
  )
import Update.UpstreamTag
  ( ReleaseLookup (..),
    TagFinding (..),
    TagReason (..),
    UpstreamVersion (..),
    untaggedVersion,
  )

-- | Packages that @rebuild@ can work on: each publishes dependency assets
-- and has a non-live version in the overlay.
newtype RebuildSelection = RebuildSelection [RebuildPackage]

data RebuildPackage = RebuildPackage
  { rpEntry :: PackageEntry,
    rpSource :: UpdateSource,
    rpEco :: EcosystemSpec,
    rpEbuilds :: [Ebuild]
  }

rebuildEntries :: RebuildSelection -> [PackageEntry]
rebuildEntries (RebuildSelection packages) = map rpEntry packages

-- | 'Left' has a message for every package that cannot be rebuilt.
selectRebuild :: Map.Map PackageKey [Ebuild] -> [PackageEntry] -> Either [Text] RebuildSelection
selectRebuild byPkg entries =
  case partitionEithers (map check entries) of
    ([], packages) -> Right (RebuildSelection packages)
    (refused, _) -> Left refused
  where
    check entry =
      case lookupPolicy key of
        Just PackagePolicy {policySource = src, policyTechnique = DepsAndAssets eco}
          | null (localNonLivePVs ebuilds) -> refuse "it has no non-live version in the overlay"
          | otherwise -> Right (RebuildPackage entry src eco ebuilds)
        _ -> refuse "it publishes no dependency assets"
      where
        key = peKey entry
        ebuilds = Map.findWithDefault [] key byPkg
        refuse why = Left ("cannot rebuild " <> packageKeyText key <> ": " <> why)

-- | Plan every selected package live, without the check cache.
planRebuild ::
  ProgressConfig ->
  DepsPlanOps ->
  Int ->
  ObserveOverlay ->
  RebuildSelection ->
  IO [PackagePlanResult]
planRebuild pcfg depsOps netJobs observe (RebuildSelection packages) =
  planEach pcfg netJobs (peKey . rpEntry) (planOne depsOps observe) packages

-- | One local version with its ebuild text.
data LocalVersion = LocalVersion
  { lvVersion :: EbuildVersion,
    lvBody :: Text
  }

planOne :: DepsPlanOps -> ObserveOverlay -> MultiHandle PackageKey -> RebuildPackage -> IO PackagePlanResult
planOne depsOps observe mh RebuildPackage {rpEntry = entry, rpSource = src, rpEco = eco, rpEbuilds = ebuilds} =
  either (PlanHardFail key) id <$> runExceptT plan
  where
    key = peKey entry
    pn = pePN entry
    localPVs = localNonLivePVs ebuilds
    plan = do
      locals <- ExceptT (observe (readLocals . readEbuild))
      listed <- upstreamVersions
      let tags = collectUpstreamTags localPVs listed [] Nothing
          changed = [(local, change) | local <- locals, Just change <- [tagChange tags local]]
          selected = if null changed then [(local, Nothing) | local <- locals] else map (fmap Just) changed
          present = filter (not . tagGone listed) locals
      case src of
        GitHub {} -> lift (dpoOnUpstreamTags depsOps key False tags)
        _ -> pure ()
      checked <- lift (mapM (\(local, change) -> (,) local <$> refusal listed local change) selected)
      let refused = [(lvVersion local, why) | (local, Just why) <- checked]
          wanted = [lvVersion local | (local, Nothing) <- checked]
      (lanes, laneless) <-
        if null wanted then pure (Nothing, []) else planLanes listed (map lvVersion present) wanted
      let buildable = [ver | ver <- wanted, not (any (samePV ver . fst) laneless)]
          failures = [(ver, renderPV ver <> ": " <> why) | (ver, why) <- refused <> laneless]
      pure $ case lanes of
        Just (lanePlan, ruled)
          | not (null buildable) ->
              PlanNeedsWork key $
                PlannedDeps
                  DepsWork
                    { pdEco = eco,
                      pdSource = src,
                      pdPlan = ruled,
                      pdLanePlan = lanePlan,
                      pdLocalPVs = localPVs,
                      pdContentFix = buildable,
                      pdArchitectureChanges = [],
                      pdForceFull = buildable,
                      pdAssets = AssetsPlan {aplRevisions = [(ver, newRevision ver) | ver <- buildable], aplRebuild = True},
                      pdRefused = failures,
                      pdHypoProvider = Nothing
                    }
        _ -> PlanHardFail key (T.intercalate "\n" (map snd failures))

    -- The highest revision of each version is the one that is replaced.
    readLocals readBody = runExceptT $ do
      let inventory = map inventoryFromEbuild ebuilds
      files <- mapM (\pv -> ExceptT (pure (selectCanonicalSamePV pv inventory))) (nubBy samePV localPVs)
      mapM (\file -> LocalVersion (invVersion file) <$> lift (readBody (invPath file))) (catMaybes files)

    upstreamVersions = case src of
      GitHub {} -> do
        lift (mhStatus mh key "listing versions")
        withExceptT ("list versions failed: " <>) (ExceptT (dpoListVersions depsOps src))
      _ -> pure []

    tagChange tags local = case src of
      GitHub {} -> ebuildTagChange tags pn (lvVersion local) (lvBody local)
      _ -> Nothing

    localTag local = taTag <$> ebuildTagArchive pn (renderPVNoRev (lvVersion local)) (lvBody local)

    tagGone listed local = case (src, lvVersion local) of
      (GitHub {}, Numeric _ _) -> not (any names listed)
      _ -> False
      where
        names upstream = case localTag local of
          Just tag -> upTag upstream == Just tag
          Nothing -> samePV (upVersion upstream) (lvVersion local)

    -- Why a selected version cannot be rebuilt, before its lanes are known.
    refusal listed local change
      | Left err <- ebuildAssetsRev (lvBody local) = pure (Just err)
      | tagGone listed local = pure (Just (maybe "its upstream tag" ("upstream tag " <>) (localTag local) <> " no longer exists"))
      | Just moved <- change,
        GitHub owner repo _ <- src = do
          found <- rlFullRelease (dpoReleases depsOps) owner repo (tcTag moved)
          pure $ case found of
            Left err -> Just err
            Right True -> Nothing
            Right False -> Just ("upstream tag " <> tcTag moved <> " moved and has no full GitHub release")
      | otherwise = pure Nothing

    -- Lanes for the versions in the overlay only, and the wanted ones that
    -- got none.
    planLanes listed candidates wanted = do
      requirements <- lift (newIORef [])
      donor <- ExceptT (loadNpmDonor observe eco ebuilds)
      let known = case src of
            GitHub {} -> [upstream | upstream <- listed, any (samePV (upVersion upstream)) candidates]
            _ -> map untaggedVersion candidates
          progress =
            (planProgress mh depsOps key eco)
              { ppOnRequirement = \ver req -> atomicModifyIORef' requirements (\reqs -> ((ver, req) : reqs, ())),
                -- Reported above, with the versions whose tag is gone.
                ppOnUpstreamTags = \_ -> pure (),
                -- 'noLane' explains each of them.
                ppOnUnreadable = \_ -> pure ()
              }
      result <-
        lift $
          planDepsPackageWithProgressDonor
            depsOps
              { dpoListVersions = \_ -> pure (Right known),
                dpoUnreadableLocalFails = False
              }
            progress
            eco
            src
            candidates
            (lookupArches key)
            donor
      reqs <- lift (readIORef requirements)
      let noLane ver = (ver, "no runtime lane takes it" <> laneReason ver)
          laneReason ver = case [req | (pv, req) <- reqs, samePV pv ver] of
            Just req : _ -> " (it needs " <> req <> ")"
            Nothing : _ -> " (its runtime requirement could not be read)"
            [] -> " (newer versions in the overlay take them all)"
      case result of
        Left PlanZeroPlannedPVs -> pure (Nothing, map noLane wanted)
        Left err -> ExceptT (pure (Left ("runtime-lane plan failed: " <> planErrorMessage err)))
        Right lanePlan -> do
          (ruled, without) <- ExceptT (ruledPlan (dpoReadEbuildRule depsOps) key (pePath entry) ebuilds lanePlan)
          let refusalOf ver
                | any (samePV ver) (glpUniquePVs ruled) = Nothing
                | lost : _ <- [left | (pv, left) <- without, samePV pv ver] = Just (ver, noArchitectureError [lost])
                | otherwise = Just (noLane ver)
          pure (Just (lanePlan, ruled), mapMaybe refusalOf wanted)

    newRevision ver = case writeVersionForPlannedPV ver localPVs of
      written -> T.drop (T.length (renderPVNoRev ver)) (renderPV written)

-- | How @rebuild@ words a tag finding: running it accepts a moved tag, so the
-- message shows what is accepted.
rebuildFindingMessage :: PackageKey -> TagFinding -> Text
rebuildFindingMessage key finding =
  case (tfReason finding, policySource <$> lookupPolicy key) of
    (TagMoved recorded current, Just (GitHub owner repo _)) ->
      packageKeyText key
        <> ": upstream tag "
        <> tfTag finding
        <> " of "
        <> renderPV (tfVersion finding)
        <> " moved from commit "
        <> recorded
        <> " to "
        <> current
        <> "; compare them at https://github.com/"
        <> owner
        <> "/"
        <> repo
        <> "/compare/"
        <> recorded
        <> "..."
        <> current
    _ -> tagFindingMessage key finding
