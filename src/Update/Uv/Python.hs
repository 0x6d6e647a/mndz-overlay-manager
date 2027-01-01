{-# LANGUAGE OverloadedStrings #-}

-- | Python slot ceilings and Uv runtime-lane selection.
--
-- Ceilings are @dev-lang/python@ slots (major.minor), not package versions.
-- The tree-wide ceiling is the newest slot on an arch. A candidate's lane
-- ceiling is the newest of those slots its @requires-python@ still admits.
-- The version of an ebuild in the slot decides that: the newest one with the
-- lane's keyword on the lane's arch.
-- A plain lane accepts the candidate only when that admitted slot synced.
-- The ebuild slot is the newest bare-keyworded synced slot, else the newest
-- tilde-keyworded synced slot.
module Update.Uv.Python
  ( PyVer,
    pyVer,
    parseFinalPyVer,
    renderPyVer,
    PythonSlotInventory,
    UvCandidate (..),
    ProbeStep (..),
    discoverPythonSlotInventory,
    inventoryFromRows,
    pythonEbuildRows,
    pythonEbuildSlot,
    plainCeilingSlot,
    tildeCeilingSlot,
    parseRequiresPython,
    versionSatisfies,
    slotsInProbeOrder,
    chooseSlot,
    slotPythonVersion,
    probeOrdered,
    classifyPythonFind,
    planUvFromCandidates,
    pdmRecordedSync,
    pythonRuntimeAtom,
  )
where

import Control.Applicative ((<|>))
import Data.Bifunctor (first)
import Data.Char (isDigit, isSpace)
import Data.Containers.ListUtils (nubOrd)
import Data.List (dropWhileEnd, find, sort, sortBy, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, isJust, listToMaybe)
import Data.Ord (Down (..))
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Version
  ( EbuildVersion (..),
    comparePV,
    parseEbuildVersion,
    samePV,
  )
import System.Exit (ExitCode (..))
import System.FilePath (takeFileName)
import Text.Read (readMaybe)
import Update.EbuildText (ebuildKeywords, inEbuild, parseEbuildSlot, readVariable)
import Update.Runtime.Ceilings
  ( Arch,
    KeywordTier (..),
    Skipping,
    isLiveRuntimeVersion,
    keywordsHasBare,
    keywordsHasTildeOrBare,
    pythonPackageDir,
    readGentooEbuilds,
  )
import Update.Runtime.Lanes
  ( LaneId (..),
    LaneTarget (..),
    PlanError (..),
    PlannedEbuild (..),
    RuntimeLanePlan (..),
    filterCandidateVersions,
  )

pythonRuntimeAtom :: Text
pythonRuntimeAtom = "dev-lang/python"

-- | Release numbers of a final Python version, without trailing zeros: @3.13@
-- and @3.13.0@ are the same version.
newtype PyVer = PyVer [Integer]
  deriving (Eq, Ord, Show)

pyVer :: [Integer] -> PyVer
pyVer = PyVer . dropWhileEnd (== 0)

renderPyVer :: PyVer -> Text
renderPyVer (PyVer numbers) = T.intercalate "." (map (T.pack . show) numbers)

-- | The version of a @dev-lang/python@ ebuild, without the Gentoo patch level
-- and revision, which PEP 440 does not know. 'Nothing' for a pre-release.
parseFinalPyVer :: Text -> Maybe PyVer
parseFinalPyVer pv
  | any (`T.isInfixOf` pv) ["_alpha", "_beta", "_pre", "_rc"] = Nothing
  | otherwise = pyVer <$> releaseNumbers (T.takeWhile (`notElem` ("_-" :: String)) pv)

data PythonSlot = PythonSlot
  { psSlot :: Text,
    psOrder :: PyVer,
    -- | The newest version with a bare keyword, for each arch.
    psStable :: Map Arch PyVer,
    -- | The newest version with a bare or a tilde keyword, for each arch.
    psKeyworded :: Map Arch PyVer
  }
  deriving (Eq, Show)

newtype PythonSlotInventory = PythonSlotInventory
  { psiSlots :: [PythonSlot]
  }
  deriving (Eq, Show)

-- | One probed upstream (or local) PV.
data UvCandidate = UvCandidate
  { ucPV :: EbuildVersion,
    ucTag :: Text,
    -- | 'Nothing' means the specifier is missing or unrecognized.
    ucRequires :: Maybe Text,
    -- | Slots whose frozen sync succeeded. Production records the first success only.
    ucSynced :: Set Text
  }
  deriving (Eq, Show)

-- | One slot attempt. A hard failure stops the probe. A rejection tries the next slot.
data ProbeStep
  = ProbeHardFail Text
  | ProbeReject
  | ProbeOk
  deriving (Eq, Show)

-- | Final @dev-lang/python@ versions grouped by SLOT.
discoverPythonSlotInventory :: FilePath -> IO (Either Text (Skipping PythonSlotInventory))
discoverPythonSlotInventory gentooRoot =
  fmap (fmap (inventoryFromRows . concat)) <$> readGentooEbuilds (pythonPackageDir gentooRoot) (Just "python-") rows
  where
    rows path content = case rawPythonPv path of
      Nothing -> Right []
      Just pv -> first (inEbuild path) (pythonEbuildRows pv content)

rawPythonPv :: FilePath -> Maybe Text
rawPythonPv name =
  case T.stripSuffix ".ebuild" (T.pack (takeFileName name)) of
    Just rest
      | "python-" `T.isPrefixOf` rest ->
          Just (T.drop (T.length "python-") rest)
    _ -> Nothing

-- | Slot, version and keywords of one @dev-lang/python@ ebuild. Pre-releases
-- and @9999@ contribute nothing.
-- Gentoo sets @SLOT=\"${PYVER}\"@. Regular ebuilds use @PYVER=$(ver_cut 1-2)@.
-- Free-threaded ebuilds use @PYVER=\"$(ver_cut 2-3)t\"@ and are not ceiling slots.
pythonEbuildRows :: Text -> Text -> Either Text [(Text, PyVer, [Text])]
pythonEbuildRows pv content = case parseFinalPyVer pv of
  Just ver
    | "9999" `notElem` versionComponents pv,
      not (isLiveRuntimeVersion (parseEbuildVersion pv)) ->
        pythonEbuildSlot pv content >>= \case
          Nothing -> Right []
          Just slot -> (\kws -> [(slot, ver, kws)]) <$> ebuildKeywords content
  _ -> Right []

-- | Resolved slot, when this ebuild is a ceiling candidate.
pythonEbuildSlot :: Text -> Text -> Either Text (Maybe Text)
pythonEbuildSlot pv content = do
  pyver <- readVariable "PYVER" content
  case T.filter (not . isSpace) <$> pyver of
    Just "$(ver_cut1-2)" -> Right (verCut 1 2 pv)
    Just "$(ver_cut2-3)t" -> Right Nothing
    _ -> literalSlot <$> parseEbuildSlot content
  where
    literalSlot slot = slot <$ parseSlotVer slot

verCut :: Int -> Int -> Text -> Maybe Text
verCut start end pv
  | start >= 1 && end >= start =
      let comps = versionComponents pv
          slice = take (end - start + 1) (drop (start - 1) comps)
       in if length slice == end - start + 1
            then Just (T.intercalate "." slice)
            else Nothing
  | otherwise = Nothing

versionComponents :: Text -> [Text]
versionComponents pv =
  let lead = T.takeWhile (\c -> isDigit c || c == '.') pv
   in filter (not . T.null) (T.splitOn "." lead)

-- | Build an inventory from slot, version and @KEYWORDS@ tokens.
inventoryFromRows :: [(Text, PyVer, [Text])] -> PythonSlotInventory
inventoryFromRows rows =
  PythonSlotInventory
    { psiSlots =
        [ PythonSlot
            { psSlot = slot,
              psOrder = order,
              psStable = stable,
              psKeyworded = keyworded
            }
        | (slot, (stable, keyworded)) <- Map.toList (Map.fromListWith newer (map versions rows)),
          Just order <- [parseSlotVer slot]
        ]
    }
  where
    newer (a, b) (c, d) = (Map.unionWith max a c, Map.unionWith max b d)
    versions (slot, ver, kws) =
      (slot, (Map.fromList (map (,ver) (bareArches kws)), Map.fromList (map (,ver) (anyArches kws))))

bareArches :: [Text] -> [Arch]
bareArches kws =
  [ arch
  | arch <- keywordArches kws,
    keywordsHasBare arch kws
  ]

anyArches :: [Text] -> [Arch]
anyArches kws =
  [ arch
  | arch <- keywordArches kws,
    keywordsHasTildeOrBare arch kws
  ]

keywordArches :: [Text] -> [Arch]
keywordArches kws =
  nubOrd
    [ if "~" `T.isPrefixOf` tok then T.drop 1 tok else tok
    | tok <- kws,
      not ("-" `T.isPrefixOf` tok),
      not ("*" `T.isInfixOf` tok)
    ]

plainCeilingSlot :: Arch -> PythonSlotInventory -> Maybe Text
plainCeilingSlot = ceilingSlot Plain

tildeCeilingSlot :: Arch -> PythonSlotInventory -> Maybe Text
tildeCeilingSlot = ceilingSlot Tilde

ceilingSlot :: KeywordTier -> Arch -> PythonSlotInventory -> Maybe Text
ceilingSlot tier arch inv =
  psSlot <$> maxSlot [s | s <- psiSlots inv, isJust (laneVersion arch tier s)]

-- | The version that stands for the slot on a lane.
laneVersion :: Arch -> KeywordTier -> PythonSlot -> Maybe PyVer
laneVersion arch tier s = Map.lookup arch (tierVersions tier s)

-- | The version that stands for the slot where no arch is named.
anyArchVersion :: KeywordTier -> PythonSlot -> Maybe PyVer
anyArchVersion tier s = listToMaybe (sortOn Down (Map.elems (tierVersions tier s)))

tierVersions :: KeywordTier -> PythonSlot -> Map Arch PyVer
tierVersions = \case
  Plain -> psStable
  Tilde -> psKeyworded

maxSlot :: [PythonSlot] -> Maybe PythonSlot
maxSlot = listToMaybe . sortOn (Down . psOrder)

parseSlotVer :: Text -> Maybe PyVer
parseSlotVer raw =
  case releaseNumbers (T.strip raw) of
    Just numbers@[_, _] -> Just (pyVer numbers)
    _ -> Nothing

releaseNumbers :: Text -> Maybe [Integer]
releaseNumbers = traverse number . T.splitOn "."
  where
    number t
      | not (T.null t), T.all isDigit t = readMaybe (T.unpack t)
      | otherwise = Nothing

-- | The clauses of a @requires-python@ specifier, by the rules of PEP 440.
-- Unrecognized syntax is 'Left'.
parseRequiresPython :: Text -> Either Text [PyClause]
parseRequiresPython raw =
  let parts = filter (not . T.null) (map T.strip (T.splitOn "," raw))
   in if null parts
        then Left "empty requires-python"
        else mapM parseClause parts

-- | A condition on a final version.
data PyClause
  = -- | How the version may compare with a bound.
    Compares [Ordering] Bound
  | -- | The first release numbers, and whether they must be these or must not.
    StartsWith Bool [Integer]
  | Both PyClause PyClause
  deriving (Eq, Show)

-- | A version in a specifier. A final version is above a pre-release and below
-- a post-release of the same numbers.
data Bound = Bound PyVer Ordering
  deriving (Eq, Show)

parseClause :: Text -> Either Text PyClause
parseClause raw = maybe (Left ("unrecognized requires-python clause: " <> raw)) Right $ do
  let (operator, rest) = T.span (`elem` ("~<>=!" :: String)) raw
      operand = T.strip rest
      prefix = T.stripSuffix ".*" operand >>= releaseNumbers
  (numbers, suffix) <- (,EQ) <$> prefix <|> splitBound operand
  let compares orderings = Compares orderings (Bound (pyVer numbers) suffix)
      isPrefix = isJust prefix
  case operator of
    "=="
      | isPrefix -> Just (StartsWith True numbers)
      | otherwise -> Just (compares [EQ])
    "!="
      | isPrefix -> Just (StartsWith False numbers)
      | otherwise -> Just (compares [LT, GT])
    -- PEP 440 has no wildcard for these two, but published packages have it,
    -- and uv reads it like this.
    ">=" -> Just (compares [EQ, GT])
    "<" -> Just (compares [LT])
    "<=" | not isPrefix -> Just (compares [LT, EQ])
    ">" | not isPrefix -> Just (compares [GT])
    "~="
      | not isPrefix,
        _ : _ : _ <- numbers ->
          Just (Both (compares [EQ, GT]) (StartsWith True (init numbers)))
    _ -> Nothing

-- | Release numbers, and how a final version of the same numbers compares
-- with it. No epoch and no local version.
splitBound :: Text -> Maybe ([Integer], Ordering)
splitBound operand = (,) <$> releaseNumbers release <*> suffixOrder (T.toLower (T.drop (T.length release) operand))
  where
    release = T.dropWhileEnd (== '.') (T.takeWhile (\c -> isDigit c || c == '.') operand)

-- | 'GT' for a suffix of a pre-release or a development release, 'LT' for one
-- of a post-release.
suffixOrder :: Text -> Maybe Ordering
suffixOrder "" = Just EQ
suffixOrder suffix = do
  let separators = T.dropWhile (`elem` ("._-" :: String))
      word = separators suffix
  (order, rest) <- listToMaybe [(order, rest) | (name, order) <- kinds, Just rest <- [T.stripPrefix name word]]
  order <$ suffixOrder (T.dropWhile isDigit (separators rest))
  where
    kinds =
      map (,GT) ["alpha", "beta", "preview", "pre", "rc", "dev", "a", "b", "c"]
        <> map (,LT) ["post", "rev", "r"]

versionSatisfies :: PyVer -> [PyClause] -> Bool
versionSatisfies ver@(PyVer numbers) = all clauseOk
  where
    clauseOk = \case
      Compares orderings (Bound bound suffix) -> (compare ver bound <> suffix) `elem` orderings
      StartsWith wanted start -> (take (length start) (numbers <> repeat 0) == start) == wanted
      Both a b -> clauseOk a && clauseOk b

-- | Slots whose stable version satisfies the specifier, newest first, then
-- slots where only the newest keyworded version does.
-- The production probe stops at the first success; this list is the order.
slotsInProbeOrder :: PythonSlotInventory -> [PyClause] -> [Text]
slotsInProbeOrder inv clauses =
  map psSlot (newestFirst (admitted Plain) <> newestFirst [s | s <- admitted Tilde, s `notElem` admitted Plain])
  where
    admitted tier = [s | s <- psiSlots inv, any (`versionSatisfies` clauses) (anyArchVersion tier s)]
    newestFirst = sortOn (Down . psOrder)

-- | The Python version that stands for a chosen slot of a candidate with this
-- specifier: the stable one, unless only the newest keyworded one satisfies
-- it. 'Nothing' for a slot that is not in the inventory.
slotPythonVersion :: PythonSlotInventory -> [PyClause] -> Text -> Maybe PyVer
slotPythonVersion inv clauses slot = do
  s <- find ((== slot) . psSlot) (psiSlots inv)
  let stable = anyArchVersion Plain s
      keyworded = anyArchVersion Tilde s
  find (`versionSatisfies` clauses) (catMaybes [stable, keyworded]) <|> stable <|> keyworded

-- | Slot recorded for a Pdm candidate: the head of 'slotsInProbeOrder', or
-- empty when the specifier is missing, unrecognized, or matches no slot.
-- Does not probe a host interpreter.
pdmRecordedSync :: PythonSlotInventory -> Maybe Text -> Set Text
pdmRecordedSync inv mSpec =
  case mSpec >>= eitherToMaybe . parseRequiresPython of
    Nothing -> Set.empty
    Just clauses ->
      case slotsInProbeOrder inv clauses of
        (slot : _) -> Set.singleton slot
        [] -> Set.empty

-- | Newest synced slot whose stable version satisfies the specifier, else the
-- newest one where only the newest keyworded version does.
chooseSlot :: PythonSlotInventory -> Set Text -> [PyClause] -> Maybe Text
chooseSlot inv synced = find (`Set.member` synced) . slotsInProbeOrder inv

-- | Plain eligibility is the admitted ceiling slot itself. Tilde eligibility
-- is any synced slot at or below that ceiling. The ceiling is already clipped
-- to slots the candidate specifier admits.
laneEligible ::
  PythonSlotInventory ->
  LaneId ->
  PythonSlot ->
  Set Text ->
  [PyClause] ->
  Bool
laneEligible inv (LaneId arch tier) ceil synced clauses =
  case tier of
    Plain -> psSlot ceil `Set.member` synced
    Tilde -> any (\s -> psOrder s <= psOrder ceil && psSlot s `Set.member` synced) (admittedSlots inv arch tier clauses)

-- | Walk slots until the first success. A hard failure does not try the next slot.
probeOrdered ::
  (Monad m) =>
  (Text -> m ProbeStep) ->
  [Text] ->
  m (Either Text (Set Text))
probeOrdered step = go
  where
    go [] = pure (Right Set.empty)
    go (slot : rest) = do
      result <- step slot
      case result of
        ProbeHardFail msg -> pure (Left msg)
        ProbeOk -> pure (Right (Set.singleton slot))
        ProbeReject -> go rest

-- | @uv python find@ success means the interpreter is installed.
-- A missing-interpreter failure is distinct from any other failure text.
classifyPythonFind :: Text -> ExitCode -> Text -> Text -> Either Text ()
classifyPythonFind _ ExitSuccess _ _ = Right ()
classifyPythonFind slot _ out err
  | interpreterMissing combined || T.null combined =
      Left ("python slot " <> slot <> " is not installed")
  | otherwise = Left combined
  where
    combined = T.strip (out <> "\n" <> err)

interpreterMissing :: Text -> Bool
interpreterMissing msg =
  let low = T.toLower msg
   in "no interpreter found" `T.isInfixOf` low
        || "failed to find python" `T.isInfixOf` low

-- | Select Uv lanes from already-probed candidates.
planUvFromCandidates ::
  PythonSlotInventory ->
  [Arch] ->
  [EbuildVersion] ->
  [UvCandidate] ->
  Either PlanError RuntimeLanePlan
planUvFromCandidates inv allowlist locals candidates =
  case filterCandidateVersions locals (map ucPV candidates) of
    Left err -> Left err
    Right wanted ->
      let usable =
            [ c
            | c <- candidates,
              any (\pv -> samePV pv (ucPV c)) wanted
            ]
          lanes = inventoryLanes allowlist inv
          targets = map (selectLane inv usable) lanes
          ebuilds = collapseUv allowlist inv targets
       in if null ebuilds
            then Left PlanZeroPlannedPVs
            else
              Right
                RuntimeLanePlan
                  { rlpLanes = targets,
                    rlpEbuilds = ebuilds,
                    rlpUniquePVs = map pePV ebuilds,
                    rlpRuntimeAtom = pythonRuntimeAtom,
                    rlpDirectTagFloors = [],
                    rlpFloorPolicy = Nothing,
                    rlpUvTags =
                      [ (ucPV c, ucTag c)
                      | c <- usable,
                        not (T.null (ucTag c))
                      ],
                    rlpUpstreamTags = Nothing,
                    rlpUnreadable = Nothing
                  }

inventoryLanes :: [Arch] -> PythonSlotInventory -> [LaneId]
inventoryLanes allowlist inv =
  let arches =
        sort
          ( nubOrd
              [ arch
              | slot <- psiSlots inv,
                arch <- Map.keys (psKeyworded slot),
                null allowlist || arch `elem` allowlist
              ]
          )
   in [ LaneId arch tier
      | arch <- arches,
        tier <- [Plain, Tilde],
        isJust (ceilingSlot tier arch inv)
      ]

-- | Newest slot the specifier admits on this arch for this tier.
admittedCeiling :: PythonSlotInventory -> Arch -> KeywordTier -> [PyClause] -> Maybe PythonSlot
admittedCeiling inv arch tier = maxSlot . admittedSlots inv arch tier

admittedSlots :: PythonSlotInventory -> Arch -> KeywordTier -> [PyClause] -> [PythonSlot]
admittedSlots inv arch tier clauses =
  [s | s <- psiSlots inv, any (`versionSatisfies` clauses) (laneVersion arch tier s)]

selectLane :: PythonSlotInventory -> [UvCandidate] -> LaneId -> LaneTarget
selectLane inv candidates lid =
  let arch = liArch lid
      tier = liTier lid
      treeCeil = ceilingSlot tier arch inv
      eligible =
        [ c
        | c <- candidates,
          Just spec <- [ucRequires c],
          Right clauses <- [parseRequiresPython spec],
          Just ceil <- [admittedCeiling inv arch tier clauses],
          laneEligible inv lid ceil (ucSynced c) clauses
        ]
      best = newest eligible
      chosen = best >>= \c -> chooseParsed inv (ucSynced c) (ucRequires c)
      mCeil = case best >>= candidateClauses of
        Just clauses -> psSlot <$> admittedCeiling inv arch tier clauses
        Nothing -> treeCeil
   in LaneTarget
        { ltLane = lid,
          ltCeiling = parseEbuildVersion <$> mCeil,
          ltPackagePV = ucPV <$> best,
          ltRuntimeReq = chosen
        }
  where
    candidateClauses c = ucRequires c >>= eitherToMaybe . parseRequiresPython

chooseParsed :: PythonSlotInventory -> Set Text -> Maybe Text -> Maybe Text
chooseParsed inv synced mSpec =
  case mSpec >>= eitherToMaybe . parseRequiresPython of
    Nothing -> Nothing
    Just clauses -> chooseSlot inv synced clauses

eitherToMaybe :: Either a b -> Maybe b
eitherToMaybe = either (const Nothing) Just

newest :: [UvCandidate] -> Maybe UvCandidate
newest [] = Nothing
newest (c : cs) = Just (foldl' newer c cs)
  where
    newer a b =
      case comparePV (ucPV a) (ucPV b) of
        Just LT -> b
        _ -> a

collapseUv :: [Arch] -> PythonSlotInventory -> [LaneTarget] -> [PlannedEbuild]
collapseUv allowlist inv targets =
  let pvs =
        sortBy
          cmpPV
          ( nubOrd
              [ pv
              | t <- targets,
                Just pv <- [ltPackagePV t]
              ]
          )
   in map (oneEbuild inv allowlist targets) pvs
  where
    cmpPV a b =
      case comparePV a b of
        Just o -> o
        Nothing -> compare (show a) (show b)

oneEbuild ::
  PythonSlotInventory ->
  [Arch] ->
  [LaneTarget] ->
  EbuildVersion ->
  PlannedEbuild
oneEbuild inv allowlist targets pv =
  let lanes = [t | t <- targets, maybe False (`samePV` pv) (ltPackagePV t)]
      slot = case [s | t <- lanes, Just s <- [ltRuntimeReq t]] of
        (s : _) -> s
        [] -> ""
      slotArches = case [s | s <- psiSlots inv, psSlot s == slot] of
        (s : _) -> Map.keysSet (psKeyworded s)
        [] -> Set.empty
      laneArches = nubOrd (map (liArch . ltLane) lanes)
      arches = sort [a | a <- laneArches, a `Set.member` slotArches]
      toks = map ("~" <>) arches
   in PlannedEbuild
        { pePV = pv,
          peKeywords = if null allowlist then toks else "-*" : toks,
          peLanes = map ltLane lanes,
          peArchitectures = Nothing
        }
