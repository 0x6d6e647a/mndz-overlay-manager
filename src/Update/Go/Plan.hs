{-# LANGUAGE OverloadedStrings #-}

module Update.Go.Plan
  ( PlanOps (..),
    PlanProgress (..),
    noopPlanProgress,
    PassedOver,
    passUnreleased,
    passUnreadable,
    finishPlan,
    newestFirst,
    planGoPackage,
    planGoPackageWithProgress,
    planGoPackageWithLocalsProgress,
    localNonLivePVs,
    isLivePackageVersion,
  )
where

import CLI.Jobs (WorkBudget, withWorkSlot)
import Control.Concurrent.MVar (MVar, modifyMVar_, readMVar)
import Data.Containers.ListUtils (nubOrd)
import Data.List (sortBy)
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Types (Ebuild (..))
import Overlay.Version (EbuildVersion (..), comparePV, parseEbuildVersion, renderPVNoRev, samePV)
import Update.Go.Lanes
  ( LaneTarget (..),
    PlanError (..),
    RuntimeLanePlan (..),
    VersionCandidate (..),
    filterCandidateVersions,
    planFromTargetsWithAtom,
    selectAllLaneTargets,
  )
import Update.Go.ModFetch
  ( GoModFetcher,
    GoModKey (..),
    fetchGoReq,
  )
import Update.Go.Vendor (versionTag)
import Update.Requirement (Requirement (..), UnreadableVersion (..))
import Update.Runtime.Ceilings
  ( RuntimeCeilings (..),
    discoverGoCeilingsWith,
  )
import Update.TagGuard (VersionGate (..), collectUpstreamTags, gateVersion, newestLocalDate)
import Update.Types (UpdateSource (..))
import Update.UpstreamTag
  ( ReleaseLookup,
    SkippedVersion,
    UpstreamTags,
    UpstreamVersion (..),
  )

-- | Injectable dependencies for Go tree-lane planning.
data PlanOps = PlanOps
  { -- | Managed Gentoo tree root (ceiling discovery).
    poGentooTree :: FilePath,
    poListVersions :: UpdateSource -> IO (Either Text [UpstreamVersion]),
    poReleases :: ReleaseLookup,
    poFetchGoMod :: GoModFetcher,
    poWorkBudget :: WorkBudget,
    -- | See 'Update.Deps.Plan.dpoUnreadableLocalFails'.
    poUnreadableLocalFails :: Bool,
    -- | See 'Update.Deps.Plan.dpoOnSkippedEbuilds'.
    poOnSkippedEbuilds :: [Text] -> IO (),
    -- | Process-wide successful ceiling cache for one command run.
    -- 'Nothing' = uncached; failures are not stored as success.
    poCeilingsCache :: MVar (Maybe RuntimeCeilings)
  }

-- | Optional progress hooks for long Go planning pipelines.
data PlanProgress = PlanProgress
  { ppOnCeilingsStart :: IO (),
    ppOnCeilingsDone :: IO (),
    ppOnListStart :: IO (),
    -- | Called after version list succeeds. The @Int@ is the listed version
    -- count (for tests/diagnostics); step total is no longer @2 + n@.
    ppOnListDone :: Int -> IO (),
    ppOnProbeStart :: IO (),
    -- | Called once when the go.mod probe walk finishes (early exit or end).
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
          planned = either (const []) glpUniquePVs result
      localDate <- if null skipped then pure Nothing else newestLocalDate releases src locals listed
      let tags = collectUpstreamTags (locals <> planned) listed skipped localDate
      ppOnUpstreamTags progress tags
      pure (Just tags)
    _ -> pure Nothing
  ppOnUnreadable progress (psUnreadable passed)
  pure (fmap (\plan -> plan {glpUpstreamTags = mTags, glpUnreadable = Just (psUnreadable passed)}) result)

isLivePackageVersion :: EbuildVersion -> Bool
isLivePackageVersion (Numeric [9999] _) = True
isLivePackageVersion (Raw t) = T.strip t == "9999"
isLivePackageVersion _ = False

-- | Non-live numeric (or raw non-9999) PVs from package ebuilds.
localNonLivePVs :: [Ebuild] -> [EbuildVersion]
localNonLivePVs es =
  [ parseEbuildVersion (ebuildVersion e)
  | e <- es,
    let v = parseEbuildVersion (ebuildVersion e),
    not (isLivePackageVersion v)
  ]

-- | Discover ceilings with process cache; work slot only on real discovery.
discoverCeilingsCached :: PlanOps -> IO (Either Text RuntimeCeilings)
discoverCeilingsCached ops = do
  cached <- readMVar (poCeilingsCache ops)
  case cached of
    Just c -> pure (Right c)
    Nothing -> do
      result <-
        withWorkSlot (poWorkBudget ops) $
          discoverGoCeilingsWith (poGentooTree ops)
      case result of
        Left err -> pure (Left err)
        Right (skipped, c) -> do
          poOnSkippedEbuilds ops skipped
          modifyMVar_ (poCeilingsCache ops) $ \m ->
            pure $ case m of
              Just existing -> Just existing
              Nothing -> Just c
          final <- readMVar (poCeilingsCache ops)
          pure $ case final of
            Just c' -> Right c'
            Nothing -> Right c

-- | Full plan without progress hooks (no local-PV filter; all listed versions).
planGoPackage ::
  PlanOps ->
  UpdateSource ->
  Maybe FilePath ->
  IO (Either PlanError RuntimeLanePlan)
planGoPackage ops = planGoPackageWithProgress ops noopPlanProgress

planGoPackageWithProgress ::
  PlanOps ->
  PlanProgress ->
  UpdateSource ->
  Maybe FilePath ->
  IO (Either PlanError RuntimeLanePlan)
planGoPackageWithProgress ops progress src mSub =
  -- Without local PVs, treat listed upstream as the full candidate set
  -- (tests that mock listVersions only). Production apply/check pass locals.
  planGoPackageWithLocalsProgress ops progress src mSub Nothing

-- | Plan with optional local non-live PVs for the candidate-set rule.
-- When @Just locals@ is empty, hard-fails (first import not supported).
-- When @Nothing@, does not apply the local∪newer filter (test/legacy path).
planGoPackageWithLocalsProgress ::
  PlanOps ->
  PlanProgress ->
  UpdateSource ->
  Maybe FilePath ->
  Maybe [EbuildVersion] ->
  IO (Either PlanError RuntimeLanePlan)
planGoPackageWithLocalsProgress ops progress src mSub mLocals =
  case src of
    GitHub owner repo prefix -> do
      ppOnCeilingsStart progress
      ceilingsResult <- discoverCeilingsCached ops
      case ceilingsResult of
        Left err -> pure (Left (PlanCeilingFailed err))
        Right ceilings -> do
          ppOnCeilingsDone progress
          ppOnListStart progress
          versResult <-
            withWorkSlot (poWorkBudget ops) $
              poListVersions ops src
          case versResult of
            Left err -> pure (Left (PlanListVersionsFailed err))
            Right listed -> do
              let versions = nubOrd (map upVersion listed)
                  locals = fromMaybe [] mLocals
              ppOnListDone progress (length versions)
              let candidateFilter = case mLocals of
                    Nothing -> Right versions
                    Just _ -> filterCandidateVersions locals versions
              case candidateFilter of
                Left err -> pure (Left err)
                Right candidatePVs -> do
                  -- Newest-first for early-exit probing.
                  let ordered = sortBy newestFirst candidatePVs
                  (passed, candidates) <-
                    buildVersionCandidatesWithProgress
                      ops
                      progress
                      ceilings
                      (gateVersion (poReleases ops) src locals listed)
                      locals
                      owner
                      repo
                      prefix
                      mSub
                      ordered
                  finishPlan (poReleases ops) progress src locals listed . (passed,) $ do
                    targets <- selectAllLaneTargets ceilings <$> candidates
                    let plan = planFromTargetsWithAtom (rcAtom ceilings) targets
                    if null (glpUniquePVs plan)
                      then Left PlanZeroPlannedPVs
                      else Right plan
    _ ->
      pure
        ( Left
            ( PlanFailed
                "DepsAndAssets Go planning requires a GitHub update source"
            )
        )

-- | Order versions from newest to oldest.
newestFirst :: EbuildVersion -> EbuildVersion -> Ordering
newestFirst a b =
  case comparePV a b of
    Just LT -> GT
    Just GT -> LT
    Just EQ -> EQ
    Nothing -> compare (show b) (show a)

-- | True when every lane that has a runtime ceiling already has a package target.
allCeilingedLanesFilled :: RuntimeCeilings -> [VersionCandidate] -> Bool
allCeilingedLanesFilled ceilings candidates =
  all laneOk (selectAllLaneTargets ceilings candidates)
  where
    laneOk t = case ltCeiling t of
      Nothing -> True
      Just _ -> isJust (ltPackagePV t)

-- | Newest-first sequential go.mod probes with early exit when all ceilinged
-- lanes have targets. Each probe is gated by the work budget. The versions
-- passed over are returned with the result.
buildVersionCandidatesWithProgress ::
  PlanOps ->
  PlanProgress ->
  RuntimeCeilings ->
  (EbuildVersion -> IO (Either Text VersionGate)) ->
  -- | Local non-live versions.
  [EbuildVersion] ->
  Text ->
  Text ->
  Text ->
  Maybe FilePath ->
  [EbuildVersion] ->
  IO (PassedOver, Either PlanError [VersionCandidate])
buildVersionCandidatesWithProgress ops progress ceilings gate locals owner repo prefix mSub versions = do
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
              fetched <- withWorkSlot (poWorkBudget ops) (one pv)
              case fetched of
                Left err -> pure (passed, Left (PlanProbeFailed err))
                Right (Readable req) -> do
                  ppOnRequirement progress pv (Just (rcAtom ceilings <> " " <> req))
                  walk passed (VersionCandidate (stripRev pv) (Just req) : acc) rest
                Right (Unreadable reason) -> do
                  ppOnRequirement progress pv Nothing
                  case passUnreadable (poUnreadableLocalFails ops) locals pv reason of
                    Left err -> pure (passed, Left err)
                    Right more -> walk (passed <> more) (VersionCandidate (stripRev pv) Nothing : acc) rest
    one pv = do
      let tag = versionTag prefix (renderPVNoRev pv)
          key =
            GoModKey
              { gmkOwner = owner,
                gmkRepo = repo,
                gmkTag = tag,
                gmkSubdir = mSub
              }
      fetchGoReq (poFetchGoMod ops) key
    stripRev (Numeric comps _) = Numeric comps Nothing
    stripRev r = r

-- Silence unused export of atom constant if needed.
