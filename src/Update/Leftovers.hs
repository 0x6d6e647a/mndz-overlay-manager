{-# LANGUAGE OverloadedStrings #-}

-- | Which versions of a package nothing needs any more: every non-live
-- version that is neither the newest nor held by the overlay keep-set.
-- Pure: the caller lists the versions and reads the keep-set.
module Update.Leftovers
  ( hasLeftoverRule,
    newestOfSeveral,
    beyondKeep,
    ascendingPVs,
    LeftoverPlan,
    leftoverWork,
  )
where

import Data.List (sortBy)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Version (EbuildVersion (..), comparePV, renderPV, samePV)
import Update.Channels (newestLocalFirst)
import Update.Types (PackageKey, PackagePolicy (..), UpdateTechnique (..))

-- | For each package whose leftovers this run may remove, those it has at
-- the start, or why they are unknown. Empty for @rebuild@.
type LeftoverPlan = Map PackageKey (Either Text [EbuildVersion])

-- | The packages whose leftovers alone are reason enough to do work. Unknown
-- leftovers count, so that the last step reports why.
leftoverWork :: LeftoverPlan -> Set PackageKey
leftoverWork = Map.keysSet . Map.filter (either (const True) (not . null))

-- | Whether the last step of @update@ removes the package's leftovers.
-- Runtime-lane plans and release channels decide for themselves what they
-- prune.
hasLeftoverRule :: PackagePolicy -> Bool
hasLeftoverRule policy =
  policyTechnique policy == GitMvAndManifest && null (policyChannels policy)

-- | The newest of a package's non-live versions, when there is another one
-- to judge beside it. Revisions of one version are one version. Versions
-- that cannot be ordered have no newest one.
newestOfSeveral :: [EbuildVersion] -> Either Text (Maybe EbuildVersion)
newestOfSeveral locals =
  case (locals, [v | v@Raw {} <- locals]) of
    (_ : _ : _, raw@(_ : _)) ->
      Left ("incomparable local version: " <> T.intercalate ", " (map renderPV raw))
    _ -> Right $ case sortBy newestLocalFirst locals of
      newest : rest | not (all (samePV newest) rest) -> Just newest
      _ -> Nothing

-- | The versions outside the planned ones that the keep-set does not hold.
beyondKeep :: [EbuildVersion] -> [EbuildVersion] -> [EbuildVersion] -> [EbuildVersion]
beyondKeep planned keep =
  filter (\v -> not (any (samePV v) planned) && v `notElem` keep)

-- | Distinct versions without their revisions, oldest first.
ascendingPVs :: [EbuildVersion] -> [EbuildVersion]
ascendingPVs = go . sortBy pvOrd
  where
    go [] = []
    go (v : rest) = stripRevision v : go (dropWhile (samePV v) rest)
    stripRevision (Numeric comps _) = Numeric comps Nothing
    stripRevision raw = raw
    pvOrd a b = case comparePV a b of
      Just o -> o
      Nothing -> compare (show a) (show b)
