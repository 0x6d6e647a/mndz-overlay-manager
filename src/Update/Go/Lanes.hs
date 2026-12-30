{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE StrictData #-}

module Update.Go.Lanes
  ( LaneId (..),
    pattern LaneAmd64Plain,
    pattern LaneAmd64Tilde,
    pattern LaneArm64Plain,
    pattern LaneArm64Tilde,
    allLaneIds,
    lanesFromCeilings,
    restrictCeilings,
    laneLabel,
    laneLabelWith,
    laneCeilingLane,
    LaneTarget (..),
    PlannedEbuild (..),
    plannedArchitectures,
    RuntimeLanePlan (..),
    GapLine (..),
    VersionCandidate (..),
    selectLaneTarget,
    selectAllLaneTargets,
    selectAllLaneTargetsFor,
    collapsePlannedEbuilds,
    assembleKeywords,
    assembleKeywordsFor,
    planFromTargets,
    planFromTargetsWithAtom,
    planFromTargetsWithAtomFor,
    withCargoTagFloors,
    CargoFloorCoverage (..),
    CargoPathProvenance (..),
    CargoTagFloorSnapshot (..),
    planNeedsWork,
    extrasToDelete,
    missingTargets,
    buildGapLines,
    goReqMeetsCeiling,
    maxVersionUnder,
    filterCandidateVersions,
    PlanError (..),
    planErrorMessage,
    zeroPlannedPVsError,
    lookupUvRawTag,
  )
where

import Data.Containers.ListUtils (nubOrd)
import Data.List (sort, sortBy)
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Version (EbuildVersion (..), comparePV, parseEbuildVersion, samePV)
import Update.Architectures (Architectures (..), EbuildArchitectures (..))
import Update.Go.Version (compareGoVersions)
import Update.Requirement (UnreadableVersion)
import Update.Runtime.Ceilings
  ( Arch,
    CeilingLane (..),
    KeywordTier (..),
    RuntimeCeilings (..),
    allCeilingLanes,
    ceilingFor,
  )
import Update.UpstreamTag (UpstreamTags)

-- | Structured failures from runtime-lane / deps planning.
-- Convert to operator 'Text' with 'planErrorMessage' at CLI / report edges.
data PlanError
  = -- | No non-live local ebuilds (first import / empty package dirs).
    PlanNoNonLiveLocal
  | -- | Selection produced zero unique planned PVs.
    PlanZeroPlannedPVs
  | -- | Runtime ceiling discovery failed (message already operator-facing).
    PlanCeilingFailed Text
  | -- | Listing upstream versions failed.
    PlanListVersionsFailed Text
  | -- | Per-version probe (go.mod / engines / rust-version) hard-failed.
    PlanProbeFailed Text
  | -- | Other plan preconditions (wrong source type, missing overlay path, …).
    PlanFailed Text
  deriving (Eq, Show)

planErrorMessage :: PlanError -> Text
planErrorMessage = \case
  PlanNoNonLiveLocal ->
    "DepsAndAssets requires at least one non-live local ebuild \
    \(first import / empty package dirs are not supported)"
  PlanZeroPlannedPVs ->
    "runtime-lane planning produced no ebuild targets \
    \(no candidate satisfies any runtime ceiling)"
  PlanCeilingFailed err -> err
  PlanListVersionsFailed err -> "list versions failed: " <> err
  PlanProbeFailed err -> err
  PlanFailed msg -> msg

-- | Logical lane id: arch × plain/tilde.
data LaneId = LaneId
  { liArch :: Arch,
    liTier :: KeywordTier
  }
  deriving (Eq, Ord, Show)

-- | Pattern synonyms for dual-arch Go tests and fixtures.
pattern LaneAmd64Plain :: LaneId
pattern LaneAmd64Plain = LaneId "amd64" Plain

pattern LaneAmd64Tilde :: LaneId
pattern LaneAmd64Tilde = LaneId "amd64" Tilde

pattern LaneArm64Plain :: LaneId
pattern LaneArm64Plain = LaneId "arm64" Plain

pattern LaneArm64Tilde :: LaneId
pattern LaneArm64Tilde = LaneId "arm64" Tilde

-- | Default four dual-arch lanes (legacy helper; prefer 'lanesFromCeilings').
allLaneIds :: [LaneId]
allLaneIds =
  [ LaneAmd64Plain,
    LaneAmd64Tilde,
    LaneArm64Plain,
    LaneArm64Tilde
  ]

-- | Lanes derived from discovered ceilings (only arches/tiers with a ceiling).
-- When no ceilings are present, falls back to the four dual-arch lanes so empty
-- discovery still yields lane slots (selection will leave them empty).
lanesFromCeilings :: RuntimeCeilings -> [LaneId]
lanesFromCeilings ceilings =
  case allCeilingLanes ceilings of
    [] -> allLaneIds
    cls -> map (\(CeilingLane a t) -> LaneId a t) cls

-- | Drop arches outside a policy allowlist. Empty allowlist is a no-op.
restrictCeilings :: [Arch] -> RuntimeCeilings -> RuntimeCeilings
restrictCeilings [] c = c
restrictCeilings allowed c =
  c {rcByArch = Map.filterWithKey (\arch _ -> arch `elem` allowed) (rcByArch c)}

laneLabel :: LaneId -> Text
laneLabel = laneLabelWith "dev-lang/go"

laneLabelWith :: Text -> LaneId -> Text
laneLabelWith atom (LaneId arch tier) =
  case tier of
    Plain -> "(" <> atom <> " " <> arch <> ")"
    Tilde -> "(" <> atom <> " ~" <> arch <> ")"

laneCeilingLane :: LaneId -> CeilingLane
laneCeilingLane (LaneId arch tier) = CeilingLane arch tier

-- | Per-lane selection result.
data LaneTarget = LaneTarget
  { ltLane :: LaneId,
    ltCeiling :: Maybe EbuildVersion,
    ltPackagePV :: Maybe EbuildVersion,
    ltGoReq :: Maybe Text
  }
  deriving (Eq, Show)

-- | Unique ebuild PV with assembled KEYWORDS membership.
data PlannedEbuild = PlannedEbuild
  { pePV :: EbuildVersion,
    peKeywords :: [Text],
    peLanes :: [LaneId],
    -- | What "Update.Architectures.Plan" left of the lanes' architectures.
    -- 'Nothing' as the planner made it, and in the check cache.
    peArchitectures :: Maybe Architectures
  }
  deriving (Eq, Show)

-- | What the ebuild has to say about its architectures.
plannedArchitectures :: PlannedEbuild -> EbuildArchitectures
plannedArchitectures pe =
  EbuildArchitectures {eaKeywords = peKeywords pe, eaRules = maybe Set.empty arRules (peArchitectures pe)}

-- | Full plan for one DepsAndAssets package (runtime lanes).
data RuntimeLanePlan = RuntimeLanePlan
  { glpLanes :: [LaneTarget],
    glpEbuilds :: [PlannedEbuild],
    glpUniquePVs :: [EbuildVersion],
    -- | Runtime package atom for labels (e.g. @dev-lang/go@).
    glpRuntimeAtom :: Text,
    -- | Selected-PV tag-floor snapshots (Cargo). Empty for non-Cargo plans.
    glpDirectTagFloors :: [CargoTagFloorSnapshot],
    -- | Cargo floor-policy key; 'Nothing' for non-Cargo plans and old cache
    -- entries that lack snapshots.
    glpFloorPolicy :: Maybe Text,
    -- | Raw git tag that parsed to each probed PV. Empty for non-Uv plans
    -- and for cache entries written before Uv tags were stored.
    glpUvTags :: [(EbuildVersion, Text)],
    -- | Skipped versions and tag commits of a GitHub source. 'Nothing' for
    -- other sources and for cache entries written before these were stored.
    glpUpstreamTags :: Maybe UpstreamTags,
    -- | Versions passed over because their runtime requirement cannot be read,
    -- newest first. 'Nothing' for cache entries written before these were
    -- stored.
    glpUnreadable :: Maybe [UnreadableVersion]
  }
  deriving (Eq, Show)

-- | One outdated/success report line.
data GapLine = GapLine
  { glFrom :: EbuildVersion,
    glTo :: EbuildVersion,
    glLabel :: Text
  }
  deriving (Eq, Show)

-- | Upstream version with optional runtime req (Nothing = unparseable / skip for selection).
data VersionCandidate = VersionCandidate
  { vcPV :: EbuildVersion,
    vcGoReq :: Maybe Text
  }
  deriving (Eq, Show)

-- | Whether package runtime req is ≤ ceiling (same rules as host gate).
goReqMeetsCeiling :: Text -> EbuildVersion -> Maybe Bool
goReqMeetsCeiling goReq ceilingPV =
  let ceilingTok = renderRuntimeCeiling ceilingPV
   in case compareGoVersions goReq ceilingTok of
        Just GT -> Just False
        Just _ -> Just True
        Nothing -> Nothing

renderRuntimeCeiling :: EbuildVersion -> Text
renderRuntimeCeiling (Numeric comps _) =
  T.intercalate "." (map (T.pack . show) comps)
renderRuntimeCeiling (Raw t) = t

-- | Max package PV among candidates with parseable req ≤ ceiling.
maxVersionUnder :: EbuildVersion -> [VersionCandidate] -> Maybe (EbuildVersion, Text)
maxVersionUnder goCeiling candidates =
  let eligible =
        [ (vcPV c, req)
        | c <- candidates,
          Just req <- [vcGoReq c],
          goReqMeetsCeiling req goCeiling == Just True
        ]
   in case eligible of
        [] -> Nothing
        (x : xs) -> Just (foldl' maxPair x xs)
  where
    maxPair (pa, ra) (pb, rb) =
      case comparePV pa pb of
        Just LT -> (pb, rb)
        _ -> (pa, ra)

-- | Select target for one lane.
selectLaneTarget :: RuntimeCeilings -> [VersionCandidate] -> LaneId -> LaneTarget
selectLaneTarget ceilings candidates lid =
  let mCeiling = ceilingFor ceilings (laneCeilingLane lid)
      mPick = case mCeiling of
        Nothing -> Nothing
        Just c -> maxVersionUnder c candidates
   in LaneTarget
        { ltLane = lid,
          ltCeiling = mCeiling,
          ltPackagePV = fst <$> mPick,
          ltGoReq = snd <$> mPick
        }

selectAllLaneTargets :: RuntimeCeilings -> [VersionCandidate] -> [LaneTarget]
selectAllLaneTargets = selectAllLaneTargetsFor []

-- | Like 'selectAllLaneTargets' after 'restrictCeilings'.
selectAllLaneTargetsFor :: [Arch] -> RuntimeCeilings -> [VersionCandidate] -> [LaneTarget]
selectAllLaneTargetsFor allowlist ceilings candidates =
  let restricted = restrictCeilings allowlist ceilings
   in map (selectLaneTarget restricted candidates) (lanesFromCeilings restricted)

-- | KEYWORDS tokens from lane membership: any plain or tilde lane for an arch
-- emits @~arch@ (never bare). Plain vs tilde lanes still select PVs and arch set;
-- overlay packages are testing-only (GURU-aligned tilde-only policy).
assembleKeywords :: [LaneId] -> [Text]
assembleKeywords = assembleKeywordsFor []

-- | Like 'assembleKeywords', prepending @-*@ when an allowlist is set.
assembleKeywordsFor :: [Arch] -> [LaneId] -> [Text]
assembleKeywordsFor allowlist lanes =
  let toks =
        [ "~" <> arch
        | arch <- arches,
          any (\l -> liArch l == arch) lanes
        ]
   in if null allowlist then toks else "-*" : toks
  where
    arches = sort (nubOrd (map liArch lanes))

-- | Collapse lane targets to unique planned ebuilds with KEYWORDS.
collapsePlannedEbuilds :: [LaneTarget] -> [PlannedEbuild]
collapsePlannedEbuilds = collapsePlannedEbuildsFor []

collapsePlannedEbuildsFor :: [Arch] -> [LaneTarget] -> [PlannedEbuild]
collapsePlannedEbuildsFor allowlist targets =
  let withPV =
        [ (ltPackagePV t, ltLane t)
        | t <- targets,
          Just _ <- [ltPackagePV t]
        ]
      pvs = nubOrd [pv | (Just pv, _) <- withPV]
   in map (buildEbuild withPV) pvs
  where
    buildEbuild withPV pv =
      let lanes = [lid | (Just p, lid) <- withPV, samePV p pv || p == pv]
       in PlannedEbuild
            { pePV = pv,
              peKeywords = assembleKeywordsFor allowlist lanes,
              peLanes = lanes,
              peArchitectures = Nothing
            }

planFromTargets :: [LaneTarget] -> RuntimeLanePlan
planFromTargets = planFromTargetsWithAtom "dev-lang/go"

planFromTargetsWithAtom :: Text -> [LaneTarget] -> RuntimeLanePlan
planFromTargetsWithAtom = planFromTargetsWithAtomFor []

-- | Like 'planFromTargetsWithAtom' with a policy arch allowlist.
planFromTargetsWithAtomFor :: [Arch] -> Text -> [LaneTarget] -> RuntimeLanePlan
planFromTargetsWithAtomFor allowlist atom targets =
  let ebuilds = collapsePlannedEbuildsFor allowlist targets
   in RuntimeLanePlan
        { glpLanes = targets,
          glpEbuilds = ebuilds,
          glpUniquePVs = map pePV ebuilds,
          glpRuntimeAtom = atom,
          glpDirectTagFloors = [],
          glpFloorPolicy = Nothing,
          glpUvTags = [],
          glpUpstreamTags = Nothing,
          glpUnreadable = Nothing
        }

-- | Coverage recorded with a selected Cargo tag-floor snapshot.
data CargoFloorCoverage
  = CargoCoverageComplete
  | CargoCoverageIncomplete
  deriving (Eq, Show)

-- | One resolved path in a Cargo tag-floor walk.
data CargoPathProvenance = CargoPathProvenance
  { cppPath :: FilePath,
    cppFloor :: Maybe Text
  }
  deriving (Eq, Show)

-- | Selected-PV Cargo tag-floor snapshot persisted in the deps plan.
data CargoTagFloorSnapshot = CargoTagFloorSnapshot
  { ctfsPV :: EbuildVersion,
    ctfsFloor :: Maybe Text,
    -- | 'Nothing' means a v1 payload that omitted coverage.
    ctfsCoverage :: Maybe CargoFloorCoverage,
    ctfsReasons :: [Text],
    ctfsProvenance :: [CargoPathProvenance]
  }
  deriving (Eq, Show)

-- | Attach selected Cargo tag-floor snapshots and the policy key that produced them.
withCargoTagFloors ::
  [CargoTagFloorSnapshot] ->
  Text ->
  RuntimeLanePlan ->
  RuntimeLanePlan
withCargoTagFloors snaps policy plan =
  plan
    { glpDirectTagFloors = snaps,
      glpFloorPolicy = Just policy
    }

-- | True when local set differs from planned unique PVs or content needs work.
planNeedsWork ::
  [EbuildVersion] ->
  [EbuildVersion] ->
  RuntimeLanePlan ->
  Bool
planNeedsWork localPVs contentFixPVs plan =
  not (null (missingTargets localPVs plan))
    || not (null (extrasToDelete localPVs plan))
    || not (null contentFixPVs)

missingTargets :: [EbuildVersion] -> RuntimeLanePlan -> [EbuildVersion]
missingTargets localPVs plan =
  [ pv
  | pv <- glpUniquePVs plan,
    not (any (samePV pv) localPVs)
  ]

extrasToDelete :: [EbuildVersion] -> RuntimeLanePlan -> [EbuildVersion]
extrasToDelete localPVs plan =
  [ loc
  | loc <- localPVs,
    not (any (samePV loc) (glpUniquePVs plan))
  ]

buildGapLines ::
  [EbuildVersion] ->
  [EbuildVersion] ->
  RuntimeLanePlan ->
  [GapLine]
buildGapLines localPVs needsWorkPVs plan =
  let unsatisfied =
        [ t
        | t <- glpLanes plan,
          Just pv <- [ltPackagePV t],
          any (samePV pv) needsWorkPVs
        ]
      newSet = glpUniquePVs plan
      removed =
        [ loc
        | loc <- localPVs,
          not (any (samePV loc) newSet)
        ]
      fromPool =
        if null removed
          then localPVs
          else removed
      sortedPool = sortPVs fromPool
      atom = glpRuntimeAtom plan
   in zipWith (mkLine atom sortedPool) [0 ..] unsatisfied
  where
    mkLine atom pool idx t =
      let toPV = case ltPackagePV t of
            Just p -> p
            Nothing -> parseEbuildVersion "0"
          fromPV =
            if any (samePV toPV) localPVs
              then toPV
              else case NE.nonEmpty pool of
                Nothing -> toPV
                Just ne -> ne NE.!! (idx `mod` NE.length ne)
          labelAtom =
            if atom == "dev-lang/python"
              then atom <> ":" <> fromMaybe "" (ltGoReq t)
              else atom
       in GapLine
            { glFrom = stripRev fromPV,
              glTo = stripRev toPV,
              glLabel = laneLabelWith labelAtom (ltLane t)
            }
    stripRev (Numeric comps _) = Numeric comps Nothing
    stripRev r = r
    sortPVs =
      sortBy
        ( \a b ->
            case comparePV a b of
              Just o -> o
              Nothing -> compare (show a) (show b)
        )

-- | Candidate PVs = non-live local ∪ upstream strictly greater than max local.
filterCandidateVersions ::
  [EbuildVersion] ->
  [EbuildVersion] ->
  Either PlanError [EbuildVersion]
filterCandidateVersions localPVs upstream =
  case localPVs of
    [] -> Left PlanNoNonLiveLocal
    _ ->
      let maxLocal = foldl1 maxVer localPVs
          newer =
            [ u
            | u <- upstream,
              case comparePV maxLocal u of
                Just LT -> True
                _ -> False
            ]
          localsBare = map stripRev localPVs
          combined = nubOrd (localsBare <> map stripRev newer)
       in Right combined
  where
    stripRev (Numeric comps _) = Numeric comps Nothing
    stripRev r = r
    maxVer a b =
      case comparePV a b of
        Just LT -> b
        _ -> a

-- | Stable pretty string for 'PlanZeroPlannedPVs' (tests / legacy call sites).
zeroPlannedPVsError :: Text
zeroPlannedPVsError = planErrorMessage PlanZeroPlannedPVs

-- | Raw git tag stored for a Uv PV. 'Nothing' when the plan has no tag for it.
lookupUvRawTag :: RuntimeLanePlan -> EbuildVersion -> Maybe Text
lookupUvRawTag plan pv =
  case [tag | (p, tag) <- glpUvTags plan, samePV p pv || p == pv] of
    (tag : _) -> Just tag
    [] -> Nothing
