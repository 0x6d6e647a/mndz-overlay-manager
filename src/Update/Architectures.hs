{-# LANGUAGE OverloadedStrings #-}

-- | What an ebuild says about architectures: its @KEYWORDS@, and the flags
-- that it refuses on one. "Update.Architectures.Rule" decides both.
module Update.Architectures
  ( -- * The rule's answer
    Architectures (..),
    FlagRule (..),
    noArchitectureError,

    -- * In an ebuild
    EbuildArchitectures (..),
    ebuildArchitectures,
    setEbuildArchitectures,

    -- * Changes
    describeChanges,
    keywordArches,
  )
where

import Data.Bifunctor (first)
import Data.List (sort, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Update.DependText (Depend (..), cachedTree)
import Update.EbuildText
  ( AssignOp (..),
    Assignment (..),
    assignedValue,
    assignmentsTo,
    dropAssignments,
    ebuildKeywords,
    insertBelow,
    replaceValue,
    setKeywords,
  )
import Update.Runtime.Ceilings (Arch, normalizeArchToken)

-- | What is left of a version's architectures.
data Architectures = Architectures
  { arStaying :: Set Arch,
    -- | The packages that are missing on each architecture that does not stay.
    arMissing :: Map Arch (Set Text),
    -- | For the architectures that stay.
    arRules :: Set FlagRule
  }
  deriving (Eq, Show)

-- | A flag that cannot have the other setting than its default on an
-- architecture.
data FlagRule = FlagRule
  { frFlag :: Text,
    -- | Whether the flag has to be on.
    frOn :: Bool,
    frArch :: Arch
  }
  deriving (Eq, Ord, Show)

-- | For a package whose versions have no architecture left.
noArchitectureError :: [Architectures] -> Text
noArchitectureError results =
  "no architecture has every dependency; missing: " <> commas (Set.unions (concatMap (Map.elems . arMissing) results))

------------------------------------------------------------------------
-- In an ebuild
------------------------------------------------------------------------

data EbuildArchitectures = EbuildArchitectures
  { eaKeywords :: [Text],
    eaRules :: Set FlagRule
  }
  deriving (Eq, Show)

ebuildArchitectures :: Text -> Either Text EbuildArchitectures
ebuildArchitectures content = EbuildArchitectures <$> ebuildKeywords content <*> flagRules content

-- | The same keywords in another order stay as they are.
setEbuildArchitectures :: EbuildArchitectures -> Text -> Either Text Text
setEbuildArchitectures wanted content = do
  current <- ebuildKeywords content
  aligned <- if sort current == sort (eaKeywords wanted) then Right content else setKeywords (eaKeywords wanted) content
  setFlagRules (eaRules wanted) aligned

-- | The line above the @REQUIRED_USE+=@ that the manager owns.
flagRulesMarker :: Text
flagRulesMarker = "# Flags without their dependencies on an architecture"

-- | The assignment below the marker. An ebuild without the marker has none.
flagRulesBlock :: Text -> Either Text (Maybe Assignment)
flagRulesBlock content = case [n | (n, line) <- zip [1 ..] (T.lines content), T.strip line == flagRulesMarker] of
  [] -> Right Nothing
  [marker] -> do
    assignments <- assignmentsTo "REQUIRED_USE" content
    case [a | a <- assignments, asLine a == marker + 1, asOp a == AssignAppend] of
      a : _ -> Right (Just a)
      [] -> Left (T.pack (show (marker + 1)) <> ": no REQUIRED_USE+= below " <> quoted)
  _ : again : _ -> Left (T.pack (show again) <> ": a second " <> quoted)
  where
    quoted = "\"" <> flagRulesMarker <> "\""

flagRules :: Text -> Either Text (Set FlagRule)
flagRules content = maybe (Right Set.empty) rules =<< flagRulesBlock content
  where
    rules a = maybe (Left (unknown a)) (Right . Set.fromList . concat) $ do
      items <- either (const Nothing) Just (cachedTree (assignedValue a))
      traverse itemRules items
    unknown a = T.pack (show (asLine a)) <> ": cannot read the flags in REQUIRED_USE: " <> assignedValue a
    itemRules = \case
      WhenUse arch inner | Just arch' <- normalizeArchToken arch -> traverse (flagRule arch') inner
      _ -> Nothing
    flagRule arch = \case
      DependsOn w -> Just (maybe (FlagRule w True arch) (\flag -> FlagRule flag False arch) (T.stripPrefix "!" w))
      _ -> Nothing

-- | Write the block below the other @REQUIRED_USE@, or below @IUSE@ in an
-- ebuild without one. No rules remove it.
setFlagRules :: Set FlagRule -> Text -> Either Text Text
setFlagRules wanted content = do
  current <- flagRules content
  block <- flagRulesBlock content
  case block of
    _ | current == wanted -> Right content
    Just a
      | Set.null wanted -> T.unlines . filter ((/= flagRulesMarker) . T.strip) . T.lines <$> dropAssignments [a] content
      | otherwise -> Right (replaceValue a value content)
    Nothing -> do
      above <- traverse (`assignmentsTo` content) ["REQUIRED_USE", "IUSE", "KEYWORDS"]
      case concatMap (take 1 . reverse) above of
        a : _ -> insertBelow a ([flagRulesMarker, "REQUIRED_USE+=\"" <> value <> "\""] <>) content
        [] -> Left "no place for the flags of REQUIRED_USE: the ebuild has no IUSE and no KEYWORDS"
  where
    value = T.concat [" " <> frArch rule <> "? ( " <> (if frOn rule then "" else "!") <> frFlag rule <> " )" | rule <- Set.toList wanted]

------------------------------------------------------------------------
-- Changes
------------------------------------------------------------------------

-- | What changes from the ebuild as it is, for the operator. Empty when only
-- something else differs, such as a @-*@ or a stable keyword.
describeChanges :: Architectures -> EbuildArchitectures -> Text
describeChanges new old =
  T.intercalate "; " $
    [ "drops " <> commas arches <> (if Set.null packages then "" else ": no " <> commas packages)
    | (packages, arches) <- sortOn (first Set.null) (Map.toList (invert reason (before `Set.difference` arStaying new)))
    ]
      <> ["adds " <> commas added | let added = arStaying new `Set.difference` before, not (Set.null added)]
      <> flagChanges ruleVerb (arRules new `Set.difference` eaRules old)
      <> flagChanges (const "frees") (eaRules old `Set.difference` arRules new)
  where
    before = keywordArches (eaKeywords old)
    reason arch = Map.findWithDefault Set.empty arch (arMissing new)
    ruleVerb rule = if frOn rule then "requires" else "refuses"
    flagChanges verb rules =
      [ word <> " " <> flag <> " on " <> commas (Set.map frArch same)
      | ((word, flag), same) <- Map.toList (invert (\rule -> (verb rule, frFlag rule)) rules)
      ]

-- | The architectures of @KEYWORDS@, stable or testing.
keywordArches :: [Text] -> Set Arch
keywordArches = Set.fromList . mapMaybe normalizeArchToken

invert :: (Ord a, Ord b) => (a -> b) -> Set a -> Map b (Set a)
invert f = Map.fromListWith Set.union . map (\a -> (f a, Set.singleton a)) . Set.toList

commas :: Set Text -> Text
commas = T.intercalate ", " . Set.toList
