{-# LANGUAGE OverloadedStrings #-}

-- | The one step between a planner's versions and the architectures of their
-- ebuilds.
module Update.Architectures.Plan
  ( EbuildRule (..),
    ReadEbuildRule,
    newReadEbuildRule,
    ruledPlan,
    withArchitectures,
    ListedArchitectures (..),
    listedArchitectures,
  )
where

import Control.Monad (unless, when)
import Control.Monad.Trans.Except (ExceptT (..), except, runExceptT, throwE)
import Data.Bifunctor (first)
import Data.List (partition)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Discovery (parseEbuildFileName)
import Overlay.Types (Ebuild)
import Overlay.Version (EbuildVersion)
import System.FilePath (takeFileName)
import Update.Architectures
import Update.Architectures.Rule (architecturesOf, neededPackages, withoutDownload)
import Update.CacheEntry (PackageVersions, newPackageVersions, readCacheEntry, versionsOf)
import Update.EbuildSelection (InventoryFile (..), inventoryFromEbuild, selectCanonicalSamePV, selectHighestNonLive)
import Update.OverlayTree (withNewTreeLock)
import Update.Runtime.Ceilings (Arch, normalizeArchToken)
import Update.Runtime.Lanes (LaneId (..), LaneTarget (..), PlannedEbuild (..), RuntimeLanePlan (..))
import Update.Types (PackageKey)

-- | The rule with the dependencies and downloads of one ebuild filled in.
data EbuildRule = EbuildRule
  { erArchitectures :: Set Arch -> Architectures,
    -- | The architectures that the ebuild names no download for.
    erWithoutDownload :: Set Arch -> Set Arch
  }

-- | Read what the rule needs to know about an ebuild of the overlay.
type ReadEbuildRule = PackageKey -> FilePath -> IO (Either Text EbuildRule)

-- | A reader for one run: the versions of every package that a dependency
-- names are read once. Takes the managed Gentoo tree and the overlay.
newReadEbuildRule :: FilePath -> FilePath -> IO ReadEbuildRule
newReadEbuildRule gentooTree overlayRoot = readEbuildRule overlayRoot <$> newPackageVersions gentooTree (Just overlayRoot)

readEbuildRule :: FilePath -> PackageVersions -> ReadEbuildRule
readEbuildRule overlayRoot versions key path = runExceptT $ do
  version <- except (maybe (Left ("not an ebuild: " <> T.pack path)) (Right . T.pack . snd) (parseEbuildFileName (takeFileName path)))
  entry <- ExceptT (withNewTreeLock $ \tree -> readCacheEntry tree overlayRoot key version path)
  known <- Map.traverseWithKey (\package () -> ExceptT (versionsOf versions package)) (Map.fromSet (const ()) (neededPackages entry))
  pure
    EbuildRule
      { erArchitectures = architecturesOf (\package -> Map.findWithDefault [] package known) entry,
        erWithoutDownload = withoutDownload entry
      }

-- | Take the lanes out of a plan whose architecture lacks a dependency of the
-- version. A version that is left without an architecture is not planned; it
-- comes back with the reason. A version that is not in the overlay yet has the
-- dependencies of the ebuild that it is made from, which is the given path
-- when the overlay has only a live one.
ruledPlan :: ReadEbuildRule -> PackageKey -> FilePath -> [Ebuild] -> RuntimeLanePlan -> IO (Either Text (RuntimeLanePlan, [(EbuildVersion, Architectures)]))
ruledPlan readRule key onlyPath locals plan = runExceptT $ do
  template <- except (maybe onlyPath invPath <$> selectHighestNonLive inventory)
  ruled <- traverse (ruledEbuild template) (rlpEbuilds plan)
  let (kept, without) = partition (not . Set.null . arStaying . snd) ruled
      missingFor pv = Set.unions [Map.keysSet (arMissing result) | (pe, result) <- ruled, pePV pe == pv]
      stays lane = all (Set.notMember (liArch (ltLane lane)) . missingFor) (ltPackagePV lane)
  pure
    ( plan
        { rlpLanes = filter stays (rlpLanes plan),
          rlpEbuilds = map fst kept,
          rlpUniquePVs = filter (`notElem` map (pePV . fst) without) (rlpUniquePVs plan)
        },
      map (first pePV) without
    )
  where
    inventory = map inventoryFromEbuild locals
    ruledEbuild template pe = do
      own <- except (selectCanonicalSamePV (pePV pe) inventory)
      rule <- ExceptT (readRule key (maybe template invPath own))
      let result = erArchitectures rule (keywordArches (peKeywords pe))
          lacksNothing arch = Map.notMember arch (arMissing result)
      pure
        ( pe
            { peKeywords = filter (all lacksNothing . normalizeArchToken) (peKeywords pe),
              peLanes = filter (lacksNothing . liArch) (peLanes pe),
              peArchitectures = Just result
            },
          result
        )

-- | 'ruledPlan' for a package that has to have a version left.
withArchitectures :: ReadEbuildRule -> PackageKey -> FilePath -> [Ebuild] -> RuntimeLanePlan -> IO (Either Text RuntimeLanePlan)
withArchitectures readRule key onlyPath locals plan = (>>= checked) <$> ruledPlan readRule key onlyPath locals plan
  where
    checked (ruled, without)
      | null (rlpEbuilds ruled), not (null without) = Left (noArchitectureError (map snd without))
      | otherwise = Right ruled

-- | What an ebuild has to say about the architectures that its policy lists.
data ListedArchitectures = ListedArchitectures
  { laWanted :: EbuildArchitectures,
    -- | What changes from the ebuild as it is; empty when nothing does.
    laChanges :: Text
  }
  deriving (Eq, Show)

-- | Apply the rule to the policy's list for an ebuild with this text.
listedArchitectures :: ReadEbuildRule -> PackageKey -> [Arch] -> FilePath -> Text -> IO (Either Text ListedArchitectures)
listedArchitectures readRule key listed path content = runExceptT $ do
  own <- except (ebuildArchitectures content)
  rule <- ExceptT (readRule key path)
  let lacking = erWithoutDownload rule arches
      result = erArchitectures rule arches
  unless (Set.null lacking) $
    throwE ("SRC_URI has no download for " <> T.intercalate ", " (Set.toList lacking))
  when (Set.null (arStaying result)) $
    throwE (noArchitectureError [result])
  pure
    ListedArchitectures
      { laWanted =
          EbuildArchitectures
            { eaKeywords = ["-*" | "-*" `elem` eaKeywords own] <> map ("~" <>) (Set.toList (arStaying result)),
              eaRules = arRules result
            },
        laChanges = describeChanges result own
      }
  where
    arches = Set.fromList listed
