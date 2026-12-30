{-# LANGUAGE OverloadedStrings #-}

-- | Which architectures an ebuild can name, and which of its flags cannot
-- work on one: both follow from its dependencies.
module Update.Architectures.Rule
  ( architecturesOf,
    neededPackages,
    withoutDownload,
  )
where

import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Update.Architectures (Architectures (..), FlagRule (..))
import Update.CacheEntry (CacheEntry (..), PackageVersion (..), satisfiesAtom)
import Update.DependText (AtomParts (..), Depend (..), atomParts)
import Update.Runtime.Ceilings (Arch)

-- | The rule for one version: what is left of its architectures.
architecturesOf :: (Text -> [PackageVersion]) -> CacheEntry -> Set Arch -> Architectures
architecturesOf versions entry arches =
  Architectures
    { arStaying = staying,
      arMissing = missing,
      arRules =
        Set.fromList
          [ FlagRule {frFlag = flag, frOn = isDefault, frArch = arch}
          | (flag, isDefault) <- Map.toList (ceFlags entry),
            arch <- Set.toList staying,
            not (Set.null (missingWith (Map.insert flag (not isDefault) (ceFlags entry)) arch))
          ]
    }
  where
    missing = Map.filter (not . Set.null) (Map.fromSet (missingWith (ceFlags entry)) arches)
    staying = arches `Set.difference` Map.keysSet missing
    missingWith flags arch = missingPackages versions arch (applying flags arch (ceDepends entry))

-- | The dependencies that apply with these flags on an architecture, on Linux
-- with glibc. A group of alternatives without one that applies needs nothing.
applying :: Map Text Bool -> Arch -> [Depend] -> [Depend]
applying flags arch = concatMap $ \case
  DependsOn w -> [DependsOn w]
  WhenUse condition inner
    | isOn condition -> applying flags arch inner
    | otherwise -> []
  AllOf inner -> [AllOf (applying flags arch inner)]
  AnyOf inner -> [AnyOf alternatives | alternatives@(_ : _) <- [applying flags arch inner]]
  where
    isOn condition = case T.stripPrefix "!" condition of
      Just flag -> not (flagIsOn flag)
      Nothing -> flagIsOn condition
    flagIsOn flag = flag `elem` [arch, "elibc_glibc", "kernel_linux"] || Map.findWithDefault False flag flags

-- | The packages without a version that fits and names the architecture. For
-- alternatives it is those of every one, unless one alternative exists.
missingPackages :: (Text -> [PackageVersion]) -> Arch -> [Depend] -> Set Text
missingPackages versions arch = foldMap missing
  where
    missing = \case
      DependsOn w | Just atom <- neededAtom w, not (any (provides atom) (versions (apPackage atom))) -> Set.singleton (apPackage atom)
      DependsOn _ -> Set.empty
      WhenUse _ inner -> foldMap missing inner
      AllOf inner -> foldMap missing inner
      AnyOf inner
        | any Set.null alternatives -> Set.empty
        | otherwise -> Set.unions alternatives
        where
          alternatives = map missing inner
    provides atom v = arch `Set.member` pkArches v && satisfiesAtom atom v

-- | Blockers and words that name no package need nothing.
neededAtom :: Text -> Maybe AtomParts
neededAtom w = case atomParts w of
  Just atom | T.null (apBlocker atom) -> Just atom
  _ -> Nothing

-- | Every package that a dependency of the ebuild names, whatever its flags.
neededPackages :: CacheEntry -> Set Text
neededPackages = foldMap named . ceDepends
  where
    named = \case
      DependsOn w -> maybe Set.empty (Set.singleton . apPackage) (neededAtom w)
      WhenUse _ inner -> foldMap named inner
      AnyOf inner -> foldMap named inner
      AllOf inner -> foldMap named inner

-- | The architectures that the ebuild has no download for. A file that is not
-- for one architecture only counts when no file is.
withoutDownload :: CacheEntry -> Set Arch -> Set Arch
withoutDownload entry arches
  | any null own, not (all null own) = Map.keysSet (Map.filter null own)
  | otherwise = Map.keysSet (Map.filter null files)
  where
    files = Map.fromSet (\arch -> Set.fromList [w | DependsOn w <- concatMap flat (applying (ceFlags entry) arch (ceDownloads entry))]) arches
    own = Map.map (`Set.difference` shared) files
    shared = case Map.elems files of
      [] -> Set.empty
      some : more -> foldl' Set.intersection some more
    flat = \case
      AllOf inner -> concatMap flat inner
      item -> [item]
