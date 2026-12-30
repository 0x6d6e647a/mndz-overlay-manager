{-# LANGUAGE OverloadedStrings #-}

module Update.Go.Plan
  ( PlanProgress (..),
    noopPlanProgress,
    PassedOver,
    passUnreleased,
    passUnreadable,
    finishPlan,
    newestFirst,
    localNonLivePVs,
    isLivePackageVersion,
  )
where

import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Types (Ebuild (..))
import Overlay.Version (EbuildVersion (..), comparePV, parseEbuildVersion, renderPVNoRev, samePV)
import Update.Go.Lanes
  ( PlanError (..),
    RuntimeLanePlan (..),
  )
import Update.Requirement (UnreadableVersion (..))
import Update.TagGuard (collectUpstreamTags, newestLocalDate)
import Update.Types (UpdateSource (..))
import Update.UpstreamTag
  ( ReleaseLookup,
    SkippedVersion,
    UpstreamTags,
    UpstreamVersion (..),
  )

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

-- | Order versions from newest to oldest.
newestFirst :: EbuildVersion -> EbuildVersion -> Ordering
newestFirst a b =
  case comparePV a b of
    Just LT -> GT
    Just GT -> LT
    Just EQ -> EQ
    Nothing -> compare (show b) (show a)
