{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- | Toolchain floors for the materialize image: needed set, satisfy, union.
module Update.Materialize.Floors
  ( NeededFloors (..),
    emptyFloors,
    floorsIsEmpty,
    maxFloor,
    unionFloors,
    floorsSatisfy,
    imageOverlayTools,
    neededFloorsFromClassified,
    fullPathKeysFromClassify,
    overlayBunFloorFromMetas,
    newestOverlayAtoms,
    withoutFailedProviders,
    plannedGitMvVersion,
    plannedNewestVersion,
  )
where

import Control.Applicative ((<|>))
import Data.Aeson (FromJSON (..), ToJSON (..), object, withObject, (.!=), (.:?), (.=))
import Data.Containers.ListUtils (nubOrd)
import Data.List (sort)
import Data.Maybe (catMaybes, isJust, listToMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Overlay.Version (EbuildVersion, comparePV, renderPV, renderPVNoRev, samePV)
import Update.Apply.Plan
  ( ChannelsWork (..),
    ClassifiedPvUnit (..),
    ClassifyPackageResult (..),
    DepsWork (..),
    PackagePlanResult (..),
    PlannedWork (..),
    planResultKey,
  )
import Update.Channels (ChannelPlan (..))
import Update.Check (RenameWork (..))
import Update.DiskSpace (MaterializeClass (..))
import Update.OverlayWaves (bunBinPackageKey, nodeGypPackageKey, qlotPackageKey)
import Update.Runtime.Ceilings (Arch, RuntimeEbuildMeta (..), keywordsHasTildeOrBare)
import Update.Runtime.Lanes
  ( CargoTagFloorSnapshot (..),
    LaneTarget (..),
    RuntimeLanePlan (..),
  )
import Update.Runtime.Version (compareRuntimeVersions)
import Update.Types
  ( EcosystemSpec (..),
    PackageKey,
    ecosystemIsBun,
  )

-- | Per-toolchain minimum versions this prepare needs in the image.
-- 'Nothing' means that toolchain is not required. @Just \"0\"@ means the
-- toolchain is required at any version (probe missing).
data NeededFloors = NeededFloors
  { nfGo :: Maybe Text,
    nfNode :: Maybe Text,
    nfBun :: Maybe Text,
    nfRust :: Maybe Text,
    nfSbcl :: Maybe Text,
    -- | Overlay qlot PV the recipe will emerge when SBCL is needed.
    nfQlot :: Maybe Text,
    -- | Overlay node-gyp PV the recipe will emerge when bun or node is needed.
    nfNodeGyp :: Maybe Text,
    -- | Python slots this prepare must emerge (@dev-lang/python:3.14@).
    -- Exact membership: a 3.15-only image does not satisfy a 3.14 pack.
    nfPythonSlots :: [Text],
    -- | @dev-python/uv@ floor. @Just \"0\"@ means any version.
    nfUv :: Maybe Text,
    -- | @dev-python/pdm@ floor. @Just \"0\"@ means any version.
    nfPdm :: Maybe Text
  }
  deriving (Eq, Show)

instance ToJSON NeededFloors where
  toJSON f =
    let pythonSlotsField = case nfPythonSlots f of
          [] -> Nothing
          slots -> Just ("pythonSlots" .= slots)
     in object $
          catMaybes
            [ ("go" .=) <$> nfGo f,
              ("node" .=) <$> nfNode f,
              ("bun" .=) <$> nfBun f,
              ("rust" .=) <$> nfRust f,
              ("sbcl" .=) <$> nfSbcl f,
              ("qlot" .=) <$> nfQlot f,
              ("nodeGyp" .=) <$> nfNodeGyp f,
              pythonSlotsField,
              ("uv" .=) <$> nfUv f,
              ("pdm" .=) <$> nfPdm f
            ]

instance FromJSON NeededFloors where
  parseJSON = withObject "satisfies" $ \o ->
    NeededFloors
      <$> o .:? "go"
      <*> o .:? "node"
      <*> o .:? "bun"
      <*> o .:? "rust"
      <*> o .:? "sbcl"
      <*> o .:? "qlot"
      <*> o .:? "nodeGyp"
      <*> o .:? "pythonSlots" .!= []
      <*> o .:? "uv"
      <*> o .:? "pdm"

emptyFloors :: NeededFloors
emptyFloors =
  NeededFloors
    { nfGo = Nothing,
      nfNode = Nothing,
      nfBun = Nothing,
      nfRust = Nothing,
      nfSbcl = Nothing,
      nfQlot = Nothing,
      nfNodeGyp = Nothing,
      nfPythonSlots = [],
      nfUv = Nothing,
      nfPdm = Nothing
    }

floorsIsEmpty :: NeededFloors -> Bool
floorsIsEmpty f =
  null (nfPythonSlots f)
    && all
      (== Nothing)
      [nfGo f, nfNode f, nfBun f, nfRust f, nfSbcl f, nfQlot f, nfNodeGyp f, nfUv f, nfPdm f]

-- | Monotonic max of two version tokens ('Nothing' loses).
maxFloor :: Maybe Text -> Maybe Text -> Maybe Text
maxFloor Nothing x = x
maxFloor x Nothing = x
maxFloor (Just a) (Just b) =
  case compareRuntimeVersions a b of
    Just LT -> Just b
    Just _ -> Just a
    Nothing -> Just a

unionFloors :: NeededFloors -> NeededFloors -> NeededFloors
unionFloors a b =
  NeededFloors
    { nfGo = maxFloor (nfGo a) (nfGo b),
      nfNode = maxFloor (nfNode a) (nfNode b),
      nfBun = maxFloor (nfBun a) (nfBun b),
      nfRust = maxFloor (nfRust a) (nfRust b),
      nfSbcl = maxFloor (nfSbcl a) (nfSbcl b),
      nfQlot = maxFloor (nfQlot a) (nfQlot b),
      nfNodeGyp = maxFloor (nfNodeGyp a) (nfNodeGyp b),
      nfPythonSlots = sort (nubOrd (nfPythonSlots a ++ nfPythonSlots b)),
      nfUv = maxFloor (nfUv a) (nfUv b),
      nfPdm = maxFloor (nfPdm a) (nfPdm b)
    }

-- | Recorded image satisfies this prepare when every needed toolchain is
-- present at a version greater than or equal to the needed floor.
floorsSatisfy :: NeededFloors -> NeededFloors -> Bool
floorsSatisfy recorded needed =
  fieldOk (nfGo recorded) (nfGo needed)
    && fieldOk (nfNode recorded) (nfNode needed)
    && fieldOk (nfBun recorded) (nfBun needed)
    && fieldOk (nfRust recorded) (nfRust needed)
    && fieldOk (nfSbcl recorded) (nfSbcl needed)
    && fieldOk (nfQlot recorded) (nfQlot needed)
    && fieldOk (nfNodeGyp recorded) (nfNodeGyp needed)
    && all (`elem` nfPythonSlots recorded) (nfPythonSlots needed)
    && fieldOk (nfUv recorded) (nfUv needed)
    && fieldOk (nfPdm recorded) (nfPdm needed)
  where
    fieldOk _ Nothing = True
    fieldOk Nothing (Just _) = False
    fieldOk (Just recV) (Just needV) =
      case compareRuntimeVersions recV needV of
        Just LT -> False
        Just _ -> True
        Nothing -> False

-- | Overlay packages that an image with these toolchains installs.
imageOverlayTools :: NeededFloors -> [PackageKey]
imageOverlayTools f =
  [ key
  | (True, key) <-
      [ (isJust (nfBun f), bunBinPackageKey),
        (isJust (nfSbcl f) || isJust (nfQlot f), qlotPackageKey),
        (isJust (nfNodeGyp f), nodeGypPackageKey)
      ]
  ]

-- | Floors from classified full-path units plus overlay bun-bin PV when Bun
-- is needed, overlay qlot PV when SBCL is needed, and overlay node-gyp PV
-- when bun or node is needed. GitMv / reuse-path units do not contribute.
neededFloorsFromClassified ::
  [ClassifyPackageResult] ->
  [PackagePlanResult] ->
  Maybe Text ->
  Maybe Text ->
  Maybe Text ->
  NeededFloors
neededFloorsFromClassified classifyResults planResults mOverlayBun mOverlayQlot mOverlayNodeGyp =
  let plansByKey =
        [ (planResultKey r, r)
        | r <- planResults
        ]
      fromUnits =
        foldl'
          unionFloors
          emptyFloors
          [ floorsForFullUnit plansByKey u
          | ClassifyOk _ us <- classifyResults,
            u <- us,
            isFull u
          ]
      withBun =
        if any bunFull classifyResults
          then fromUnits {nfBun = maxFloor (nfBun fromUnits) mOverlayBun}
          else fromUnits
      withQlot =
        if isJust (nfSbcl withBun)
          then withBun {nfQlot = needAtLeast mOverlayQlot}
          else withBun
      withNodeGyp =
        if isJust (nfBun withQlot) || isJust (nfNode withQlot)
          then withQlot {nfNodeGyp = needAtLeast mOverlayNodeGyp}
          else withQlot
   in withNodeGyp
  where
    bunFull (ClassifyOk _ us) = any (ecosystemIsBun . cpuEco) (filter isFull us)
    bunFull _ = False

-- | Classify and plan results that can still use the image once these image
-- providers have failed: the providers' own results and those of consumers
-- withheld on them are dropped. An empty set keeps every result.
withoutFailedProviders ::
  -- | Withheld consumer and the provider it waits on.
  [(PackageKey, PackageKey)] ->
  Set PackageKey ->
  [ClassifyPackageResult] ->
  [PackagePlanResult] ->
  ([ClassifyPackageResult], [PackagePlanResult])
withoutFailedProviders withheld failed classifyResults planResults =
  ( [r | r <- classifyResults, usable (classifyKey r)],
    [r | r <- planResults, usable (planResultKey r)]
  )
  where
    usable k =
      not (Set.member k failed || maybe False (`Set.member` failed) (lookup k withheld))
    classifyKey = \case
      ClassifyOk k _ -> k
      ClassifyHardFail k _ -> k

-- | The version a planned GitMv moves this package to, if it has one.
plannedGitMvVersion :: PackageKey -> [PackagePlanResult] -> Maybe Text
plannedGitMvVersion key planResults =
  listToMaybe
    [ renderPVNoRev (rwTarget work)
    | PlanNeedsWork k (PlannedGitMv work) <- planResults,
      k == key
    ]

-- | The newest version this package's plan writes, if it needs work.
plannedNewestVersion :: PackageKey -> [PackagePlanResult] -> Maybe Text
plannedNewestVersion key planResults =
  listToMaybe
    [ v
    | PlanNeedsWork k work <- planResults,
      k == key,
      Just v <- [newest work]
    ]
  where
    newest = \case
      PlannedGitMv work -> Just (renderPVNoRev (rwTarget work))
      PlannedDeps DepsWork {pdPlan = plan} -> newestOf (rlpUniquePVs plan)
      PlannedChannels ChannelsWork {pchPlan = plan} -> newestOf (cpPlanned plan)
    newestOf = \case
      [] -> Nothing
      (p : ps) -> Just (renderPV (foldl' newer p ps))
    newer a b = case comparePV a b of
      Just LT -> b
      _ -> a

fullPathKeysFromClassify :: [ClassifyPackageResult] -> [PackageKey]
fullPathKeysFromClassify =
  concatMap $ \case
    ClassifyOk k us | any isFull us -> [k]
    _ -> []

isFull :: ClassifiedPvUnit -> Bool
isFull u = case cpuClass u of
  ReusePath -> False
  GitMvFetch -> False
  FullGo -> True
  FullCargo -> True
  FullCargoGitVendor -> True
  FullNpmBun -> True
  FullInstallTree -> True
  FullSbcl -> True
  FullUv -> True
  FullPdm -> True

-- | This-prepare floor from one classified full-path PV: that PV’s lane req,
-- not the max over unused / reuse sibling lanes.
floorsForFullUnit ::
  [(PackageKey, PackagePlanResult)] ->
  ClassifiedPvUnit ->
  NeededFloors
floorsForFullUnit plansByKey u =
  case lookup (cpuKey u) plansByKey of
    Just (PlanNeedsWork _ (PlannedDeps DepsWork {pdEco = eco, pdPlan = plan})) ->
      let req = needAtLeast (reqForPv plan (cpuPV u))
       in case eco of
            Go _ -> emptyFloors {nfGo = req}
            NpmEco -> emptyFloors {nfNode = req}
            Bun -> emptyFloors {nfBun = req}
            Cargo {} -> emptyFloors {nfRust = req}
            Sbcl -> emptyFloors {nfSbcl = req}
            Uv _ ->
              emptyFloors
                { nfPythonSlots = case req of
                    Just slot | slot /= "0" -> [slot]
                    _ -> [],
                  nfRust = Just "0",
                  nfUv = Just "0"
                }
            Pdm _ ->
              emptyFloors
                { nfPythonSlots = case req of
                    Just slot | slot /= "0" -> [slot]
                    _ -> [],
                  nfPdm = Just "0"
                }
    _ -> emptyFloors

reqForPv :: RuntimeLanePlan -> EbuildVersion -> Maybe Text
reqForPv plan pv =
  case rlpDirectTagFloors plan of
    [] ->
      case [ltRuntimeReq lt | lt <- rlpLanes plan, ltPackagePV lt == Just pv] of
        (r : _) -> r
        [] -> Nothing
    floors ->
      case [ctfsFloor s | s <- floors, ctfsPV s == pv] of
        (Just v : _) -> Just v
        (Nothing : _) -> Nothing
        [] ->
          case [ctfsFloor s | s <- floors, samePV (ctfsPV s) pv] of
            (Just v : _) -> Just v
            _ -> Nothing

-- | Any-version floor when the probe did not yield a token.
needAtLeast :: Maybe Text -> Maybe Text
needAtLeast Nothing = Just "0"
needAtLeast (Just v) = Just v

-- | Highest overlay bun-bin PV as a floor token.
overlayBunFloorFromMetas :: [RuntimeEbuildMeta] -> Maybe Text
overlayBunFloorFromMetas metas =
  case map remPV metas of
    [] -> Nothing
    (p : ps) -> Just (renderPV (foldl' maxPV p ps))
  where
    maxPV a b = case comparePV a b of
      Just LT -> b
      _ -> a

-- | Replace recorded overlay bun-bin, qlot and node-gyp versions with the
-- newest non-live version of each atom that has a KEYWORDS token for the
-- host. That is the version a rebuild installs, so a version that was rolled
-- back cannot make the rebuild unsatisfiable, and the new record names what
-- the image has. An atom without such a version keeps its recorded value.
newestOverlayAtoms ::
  -- | Host KEYWORDS token.
  Arch ->
  -- | Overlay bun-bin metas.
  [RuntimeEbuildMeta] ->
  -- | Overlay qlot metas.
  [RuntimeEbuildMeta] ->
  -- | Overlay node-gyp metas.
  [RuntimeEbuildMeta] ->
  NeededFloors ->
  NeededFloors
newestOverlayAtoms arch bunMetas qlotMetas nodeGypMetas f =
  f
    { nfBun = newest bunMetas =<< nfBun f,
      nfQlot = newest qlotMetas =<< nfQlot f,
      nfNodeGyp = newest nodeGypMetas =<< nfNodeGyp f
    }
  where
    newest metas recorded =
      overlayBunFloorFromMetas [m | m <- metas, keywordsHasTildeOrBare arch (remKeywords m)] <|> Just recorded
