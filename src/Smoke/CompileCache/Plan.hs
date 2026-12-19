{-# LANGUAGE OverloadedStrings #-}

-- | A single inspection drives cleanup, operator messages and run metrics.
module Smoke.CompileCache.Plan where

import Config.Types (CacheMaxSize (..))
import Data.List (partition, sortOn)
import Data.Maybe (mapMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Smoke.Type (SmokeType (..))

gib, day :: Integer
gib = 1024 * 1024 * 1024
day = 24 * 60 * 60

type CacheKey = (SmokeType, Text)

entryLabel :: CacheKey -> Text
entryLabel (Native, k) = k
entryLabel (Prefix, k) = "prefix:" <> k

-- | A marker remembers the old size but stores no live cache bytes.
data Contents = Live Integer | Evicted Integer Integer
  deriving (Eq, Show)

data CacheEntry = CacheEntry
  { ceType :: SmokeType,
    ceKey :: Text,
    ceContents :: Contents,
    ceLastUsed :: Maybe Integer,
    cePrepared :: Maybe Integer
  }
  deriving (Eq, Show)

cacheKey :: CacheEntry -> CacheKey
cacheKey e = (ceType e, ceKey e)

liveSize :: CacheEntry -> Integer
liveSize e = case ceContents e of
  Live n -> n
  Evicted {} -> 0

data Inspection = Inspection
  { inEntries :: [CacheEntry],
    inAvailable :: Integer,
    inTotal :: Integer
  }
  deriving (Eq, Show)

data CleanupInput = CleanupInput
  { ciTypes :: [SmokeType],
    ciInventory :: [Text],
    ciSelected :: [Text],
    ciReset :: [Text],
    ciNow :: Integer,
    ciMaxSize :: CacheMaxSize,
    ciInspection :: Inspection
  }
  deriving (Eq, Show)

data Budget = Budget
  { bConfigured :: Maybe Integer,
    bCapacity :: Integer,
    bAvailable :: Integer,
    bReserve :: Integer,
    bDemand :: Integer,
    bTarget :: Integer,
    bAutoReserve :: Integer,
    bAutoCeiling :: Integer,
    bAuto :: Integer,
    bBound :: Text,
    bEffective :: Integer
  }
  deriving (Eq, Show)

budgetFor :: CleanupInput -> Integer -> Integer -> Budget
budgetFor ci before demand =
  Budget
    { bConfigured = configured,
      bCapacity = total,
      bAvailable = available,
      bReserve = reserve,
      bDemand = demand,
      bTarget = target,
      bAutoReserve = autoReserve,
      bAutoCeiling = autoCeiling,
      bAuto = auto,
      bBound = bound,
      bEffective = effective
    }
  where
    total = inTotal (ciInspection ci)
    available = inAvailable (ciInspection ci)
    space r = max 0 (before + available - r)
    baseline = total `div` 2
    target = (11 * demand + 9) `div` 10
    autoReserve = max (24 * gib) ((total + 9) `div` 10)
    autoCeiling = space autoReserve
    autoTarget = max baseline target
    auto = min autoTarget autoCeiling
    (configured, reserve, limit, source) = case ciMaxSize ci of
      CacheAuto -> (Nothing, autoReserve, autoTarget, if baseline >= target then "half-filesystem" else "recent-use")
      CacheBytes n -> (Just n, 2 * gib, n, "size")
    effective = min limit (space reserve)
    bound = if effective < limit then "free-space" else source

data RemovalReason = RemovedReset | RemovedNotInInventory | RemovedIdle | RemovedOverBudget
  deriving (Eq, Show)

reasonLabel :: RemovalReason -> Text
reasonLabel = \case
  RemovedReset -> "reset"
  RemovedNotInInventory -> "outside inventory"
  RemovedIdle -> "idle"
  RemovedOverBudget -> "budget"

data Removal = Removal
  {rmCache :: Text, rmReason :: RemovalReason, rmBytes :: Integer, rmAge :: Maybe Integer}
  deriving (Eq, Show)

-- | Expired history is deleted outright. Only budget evictions leave a marker.
data Apply = Apply
  { apRemove :: [CacheKey],
    -- | Key, original last use, removal time and former bytes.
    apEvict :: [(CacheKey, Integer, Integer, Integer)],
    apCreate :: [CacheKey],
    apStamp :: [CacheKey],
    apPrune :: [SmokeType]
  }
  deriving (Eq, Show)

data CleanupPlan = CleanupPlan
  { cpDetails :: [Removal],
    cpApply :: Apply,
    cpDecision :: Budget,
    cpSizeBefore :: Integer,
    cpSizeAfter :: Integer,
    cpProtected :: [Text],
    cpCandidates :: [Text],
    cpWarning :: Maybe Text
  }
  deriving (Eq, Show)

cpBudget :: CleanupPlan -> Integer
cpBudget = bEffective . cpDecision

cpRemoved :: CleanupPlan -> [(Text, RemovalReason)]
cpRemoved plan = [(rmCache r, rmReason r) | r <- cpDetails plan]

planCleanup :: CleanupInput -> CleanupPlan
planCleanup ci =
  CleanupPlan
    { cpDetails = [Removal (label e) why n (age <$> ceLastUsed e) | (e, why) <- removed, Live n <- [ceContents e]],
      cpApply =
        Apply
          { apRemove = map cacheKey (reset <> gone <> expired),
            apEvict = [(cacheKey e, used, now, liveSize e) | e <- evicted, Just used <- [ceLastUsed e]],
            apCreate = filter (`Set.notMember` keptKeys) planned,
            apStamp = planned,
            apPrune = ciTypes ci
          },
      cpDecision = decision,
      cpSizeBefore = before,
      cpSizeAfter = after,
      cpProtected = [label e | e <- kept, selected e, Live _ <- [ceContents e]],
      cpCandidates = [label e | e <- kept, selected e, Evicted t _ <- [ceContents e], age t <= 14 * day],
      cpWarning = if after > budget then Just excess else Nothing
    }
  where
    now = ciNow ci
    age t = max 0 (now - t)
    label = entryLabel . cacheKey
    inventory = Set.fromList (ciInventory ci)
    planned = [(t, k) | t <- ciTypes ci, k <- ciSelected ci]
    plannedKeys = Set.fromList planned
    selected e = cacheKey e `Set.member` plannedKeys
    (entries, fixed) = partition ((`elem` ciTypes ci) . ceType) (inEntries (ciInspection ci))
    total = sum . map liveSize
    before = total entries + total fixed
    decision = budgetFor ci before demand
    budget = bEffective decision
    (reset, rest) = partition ((`elem` ciReset ci) . ceKey) entries
    (gone, current) = partition ((`Set.notMember` inventory) . ceKey) rest
    demand = sum [size (ceContents e) | e <- current <> fixed, ceKey e `Set.member` inventory, Just t <- [ceLastUsed e], age t <= 14 * day]
    size (Live n) = n
    size (Evicted _ n) = n
    fresh = maybe False ((< day) . age)
    recent e = fresh (ceLastUsed e)
    pending e = fresh (cePrepared e)
    idle e = not (pending e) && maybe True ((> 30 * day) . age) (ceLastUsed e)
    (expired, retained) = partition idle current
    lru =
      sortOn
        (\e -> (ceLastUsed e, ceKey e))
        [e | e <- retained, not (selected e || recent e || pending e), Live _ <- [ceContents e]]
    evicted = evict (total retained + total fixed) lru
    evict _ [] = []
    evict n (e : es)
      | n <= budget = []
      | otherwise = e : evict (n - liveSize e) es
    removed = [(e, why) | (es, why) <- [(reset, RemovedReset), (gone, RemovedNotInInventory), (expired, RemovedIdle), (evicted, RemovedOverBudget)], e <- es]
    evictedKeys = Set.fromList (map cacheKey evicted)
    kept = filter ((`Set.notMember` evictedKeys) . cacheKey) retained
    keptKeys = Set.fromList (map cacheKey kept)
    after = total kept + total fixed
    contributes f = any (\e -> liveSize e > 0 && f e) kept
    excess =
      "compile cache uses "
        <> human after
        <> ", over its budget of "
        <> human budget
        <> " due to "
        <> T.intercalate
          ", "
          ( ["use within 24 hours" | contributes recent]
              <> ["preparation within 24 hours" | contributes pending]
              <> ["caches protected for this command" | contributes selected]
              <> ["an unselected volume" | total fixed > 0]
          )

budgetRemovals :: CleanupPlan -> [Removal]
budgetRemovals = filter ((== RemovedOverBudget) . rmReason) . cpDetails

newestAge :: [Removal] -> Maybe Integer
newestAge rs = case mapMaybe rmAge rs of
  [] -> Nothing
  a : as -> Just (foldr min a as)

human :: Integer -> Text
human n
  | n >= gib = unit gib " GiB"
  | n >= 1024 * 1024 = unit (1024 * 1024) " MiB"
  | n >= 1024 = unit 1024 " KiB"
  | otherwise = tshow n <> " B"
  where
    unit scale suffix =
      let (whole, decimal) = (n * 10 `div` scale) `divMod` 10
       in tshow whole <> (if decimal == 0 then "" else "." <> tshow decimal) <> suffix

ageText :: Maybe Integer -> Text
ageText Nothing = "unknown"
ageText (Just n)
  | n >= day = tshow (n `div` day) <> "d ago"
  | n >= 3600 = tshow (n `div` 3600) <> "h ago"
  | otherwise = tshow n <> "s ago"

removalSummary :: CleanupPlan -> Maybe Text
removalSummary plan
  | null rs = Nothing
  | otherwise =
      Just $
        "compile cache removed "
          <> tshow (length rs)
          <> (if length rs == 1 then " cache (" else " caches (")
          <> human (sum (map rmBytes rs))
          <> "), "
          <> T.intercalate ", " (ordinary <> budget)
          <> ", kept "
          <> human (cpSizeAfter plan)
  where
    rs = cpDetails plan
    ordinary = [tshow n <> " " <> reasonLabel why | why <- [RemovedReset, RemovedNotInInventory, RemovedIdle], let n = length (filter ((== why) . rmReason) rs), n > 0]
    over = budgetRemovals plan
    budget = [tshow (length over) <> " for budget (" <> human (sum (map rmBytes over)) <> ", budget " <> human (cpBudget plan) <> ", newest last used " <> ageText (newestAge over) <> ")" | not (null over)]

overrideWarning :: Budget -> Maybe Text
overrideWarning b = do
  n <- bConfigured b
  if n <= bAuto b
    then Nothing
    else
      Just $
        "smoke-compile-cache-max-size "
          <> human n
          <> " exceeds automatic budget "
          <> human (bAuto b)
          <> " (explicit reserve "
          <> human (bReserve b)
          <> (if bEffective b < n then ", effective budget " <> human (bEffective b) else "")
          <> "). To use automatic sizing set smoke-compile-cache-max-size = \"auto\""

tshow :: (Show a) => a -> Text
tshow = T.pack . show

data Recommendation = Automatic | Increase Integer | FreeSpace
  deriving (Eq, Show)

-- | Compare before rounding. Only a partial increase has a numeric config value.
recommend :: Budget -> Recommendation
recommend b
  | bAuto b >= bTarget b = Automatic
  | rounded > bEffective b = Increase rounded
  | otherwise = FreeSpace
  where
    step = 4 * gib
    rounded = step * min ((bTarget b + step - 1) `div` step) (bAutoCeiling b `div` step)

suggestedSize :: Budget -> Maybe Integer
suggestedSize b = case recommend b of
  Increase n -> Just n
  _ -> Nothing

recommendationText :: Recommendation -> Text
recommendationText Automatic = "auto"
recommendationText (Increase n) = tshow (n `div` gib) <> "GiB"
recommendationText FreeSpace = "free-space"

-- | Raw demand is the threshold. Headroom only affects the recommendation.
adviceFor :: CleanupPlan -> Int -> Maybe Recommendation
adviceFor plan count
  | bDemand b > bEffective b && (count > 0 || recentBytes plan >= gib) = Just (recommend b)
  | otherwise = Nothing
  where
    b = cpDecision plan

recentBytes :: CleanupPlan -> Integer
recentBytes plan = sum [rmBytes r | r <- budgetRemovals plan, Just age <- [rmAge r], age <= 7 * day]

adviceLine :: CleanupPlan -> Int -> Recommendation -> Text
adviceLine plan count choice =
  "compile cache budget "
    <> human (bEffective b)
    <> " is below 14-day demand "
    <> human (bDemand b)
    <> ", removed "
    <> human (recentBytes plan)
    <> " used within 7 days"
    <> maybe "" (\age -> ", newest last used " <> ageText (Just age)) (newestAge (budgetRemovals plan))
    <> ", recent re-creations "
    <> tshow count
    <> ". "
    <> guidance
  where
    b = cpDecision plan
    guidance = case choice of
      FreeSpace -> "Free space on the volume filesystem limits growth with a " <> human (bAutoReserve b) <> " reserve. Free space or move Docker data."
      _ -> "Consider smoke-compile-cache-max-size = \"" <> recommendationText choice <> "\""
