{-# LANGUAGE OverloadedStrings #-}

-- | Shared content assessment over a planned requirement snapshot and one
-- canonical local ebuild. Performs no upstream fetch.
module Update.Adequacy
  ( ContentAssessment (..),
    PresentPvOutcome (..),
    PlannedPvFacts (..),
    assessPlannedFacts,
    assessPresentFacts,
    requiredAssetBasenames,
    cargoDecisionFloor,
    cargoReuseWriteFloor,
    lookupDirectTagFloor,
    plannedRuntimeReq,
  )
where

import Control.Monad (mfilter)
import Data.Bifunctor (first)
import Data.Either (fromRight)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Version (EbuildVersion, samePV)
import Update.Architectures (Architectures (..), EbuildArchitectures (..), describeChanges, ebuildArchitectures)
import Update.Assets.Layout
  ( assetVersion,
    distfileKindForEcosystem,
    distfileTarballName,
    localAssets,
  )
import Update.Cargo.Msrv
  ( maxMaybeRustVersions,
    rustMinVerTooLow,
  )
import Update.DependText (dependsOnSlot)
import Update.EbuildEdit
  ( AssetsHost (..),
    anyNeeded,
    assetsOwnedTagCollisionFor,
    assetsSrcUriParameterizedFor,
    bunBdependAtomFor,
    ebuildNeedsCargoBodyFixFor,
    ebuildNeedsContentFixAtomFor,
    ebuildNeedsContentFixFor,
    hasUvArchiveTag,
    keywordsMatch,
    nodejsBdependAtom,
    sbclBdependAtom,
  )
import Update.EbuildText (ebuildAssetsRev, ebuildRustMinVer, inEbuild, pythonCompatSlots)
import Update.Manifest.Dist (manifestHasExactDist)
import Update.Runtime.Lanes
  ( CargoTagFloorSnapshot (..),
    LaneTarget (..),
    RuntimeLanePlan (..),
  )
import Update.Types (EcosystemSpec (..), PackageKey (..))

-- | Shared assessment sets consumed by outdated, update planning, and apply.
data ContentAssessment = ContentAssessment
  { caNeedsWorkPVs :: [EbuildVersion],
    caForceFullPVs :: [EbuildVersion],
    -- | The versions among 'caNeedsWorkPVs' that need nothing but other
    -- architectures or flag rules, with what changes.
    caArchitectureChanges :: [(EbuildVersion, Text)],
    -- | @ASSETS_REV@ of the planned versions whose ebuild has one.
    caAssetsRevs :: [(EbuildVersion, Text)]
  }
  deriving (Eq, Show)

-- | Outcome for one present or missing planned PV.
data PresentPvOutcome
  = Adequate
  | NeedsRewrite
  | NeedsFull
  deriving (Eq, Show)

-- | Pure facts for one planned PV. Missing PV has 'ppfPresent' = Nothing.
data PlannedPvFacts = PlannedPvFacts
  { ppfPV :: EbuildVersion,
    ppfKeywords :: [Text],
    -- | Unknown when nothing decided the architectures of the plan.
    ppfArchitectures :: Maybe Architectures,
    -- | Path and body of the canonical same-PV ebuild when the PV is present.
    ppfPresent :: Maybe (FilePath, Text),
    ppfManifest :: Maybe Text,
    -- | Planned direct tag floor (Cargo). 'Nothing' is explicit absence.
    ppfTagFloor :: Maybe Text,
    -- | Lane runtime requirement from the plan (go/npm/bun/sbcl).
    ppfRuntimeReq :: Maybe Text,
    -- | RUST_MIN_VER of the canonical selected template (same-PV or fallback).
    ppfTemplateFloor :: Maybe Text,
    -- | Assets GitHub host used for SRC_URI ownership (origin-derived).
    ppfAssetsHost :: AssetsHost,
    -- | Raw git tag for a Uv PV. 'Nothing' for every other ecosystem.
    ppfUvTag :: Maybe Text
  }
  deriving (Eq, Show)

-- | Required release/Manifest basenames (primary + companions).
-- Opencode is deps-only: models.json is not a required companion.
requiredAssetBasenames :: PackageKey -> EcosystemSpec -> Text -> Text -> [FilePath]
requiredAssetBasenames _key eco pn assetPv =
  [distfileTarballName (distfileKindForEcosystem eco) pn assetPv]

lookupDirectTagFloor :: RuntimeLanePlan -> EbuildVersion -> Maybe (Maybe Text)
lookupDirectTagFloor plan pv =
  case [ctfsFloor s | s <- rlpDirectTagFloors plan, samePV (ctfsPV s) pv] of
    (f : _) -> Just f
    [] -> Nothing

plannedRuntimeReq :: RuntimeLanePlan -> EbuildVersion -> Maybe Text
plannedRuntimeReq plan pv =
  case [ltRuntimeReq lt | lt <- rlpLanes plan, ltPackagePV lt == Just pv] of
    (r : _) -> r
    [] -> Nothing

-- | Decision floor: numeric max of planned tag floor and canonical same-PV
-- written floor.
cargoDecisionFloor :: Maybe Text -> Maybe Text -> Maybe Text
cargoDecisionFloor tag donor = maxMaybeRustVersions [tag, donor]

-- | Reuse-write floor: numeric max of planned tag floor and selected template.
cargoReuseWriteFloor :: Maybe Text -> Maybe Text -> Maybe Text
cargoReuseWriteFloor = cargoDecisionFloor

assessPlannedFacts ::
  PackageKey ->
  EcosystemSpec ->
  Text ->
  [PlannedPvFacts] ->
  Either Text ContentAssessment
assessPlannedFacts key eco pn facts = do
  outcomes <- traverse (assessPresentFacts key eco pn) facts
  changes <- traverse (uncurry (architecturesOnly key eco pn)) (zip facts outcomes)
  pure
    ContentAssessment
      { caNeedsWorkPVs =
          [ppfPV f | (f, o) <- zip facts outcomes, o /= Adequate],
        caForceFullPVs =
          [ppfPV f | (f, o) <- zip facts outcomes, o == NeedsFull],
        caArchitectureChanges =
          [(ppfPV f, change) | (f, Just change) <- zip facts changes],
        caAssetsRevs =
          [(ppfPV f, rev) | f <- facts, Just rev <- [factsAssetsRev f]]
      }

-- | What changes in an ebuild that is adequate with the architectures and flag
-- rules that it has.
architecturesOnly :: PackageKey -> EcosystemSpec -> Text -> PlannedPvFacts -> PresentPvOutcome -> Either Text (Maybe Text)
architecturesOnly key eco pn facts outcome = case (ppfPresent facts, ppfArchitectures facts) of
  (Just (path, content), Just planned) | outcome == NeedsRewrite -> do
    own <- first (inEbuild path) (ebuildArchitectures content)
    unchanged <- assessPresentFacts key eco pn facts {ppfKeywords = eaKeywords own, ppfArchitectures = Just planned {arRules = eaRules own}}
    pure (mfilter (\_ -> unchanged == Adequate) (mfilter (not . T.null) (Just (describeChanges planned own))))
  _ -> Right Nothing

assessPresentFacts ::
  PackageKey ->
  EcosystemSpec ->
  Text ->
  PlannedPvFacts ->
  Either Text PresentPvOutcome
assessPresentFacts key eco pn facts =
  case ppfPresent facts of
    Nothing -> Right (assessMissing eco facts)
    Just (path, content) ->
      case assetsOwnedTagCollisionFor (ppfAssetsHost facts) pn content of
        Just err -> Left err
        Nothing -> first (inEbuild path) (ebuildAssetsRev content >> assessPresent key eco pn facts content)

-- | A malformed revision fails the assessment, so it counts as none here.
factsAssetsRev :: PlannedPvFacts -> Maybe Text
factsAssetsRev facts = ppfPresent facts >>= fromRight Nothing . ebuildAssetsRev . snd

assessMissing :: EcosystemSpec -> PlannedPvFacts -> PresentPvOutcome
assessMissing eco facts =
  case eco of
    Cargo {} ->
      case cargoReuseWriteFloor (ppfTagFloor facts) (ppfTemplateFloor facts) of
        Nothing -> NeedsFull
        Just _ -> NeedsRewrite
    Go _ -> NeedsRewrite
    NpmEco -> NeedsRewrite
    Bun -> NeedsRewrite
    Sbcl -> NeedsRewrite
    Uv _ -> NeedsRewrite
    Pdm _ -> NeedsRewrite

assessPresent ::
  PackageKey ->
  EcosystemSpec ->
  Text ->
  PlannedPvFacts ->
  Text ->
  Either Text PresentPvOutcome
assessPresent key eco pn facts content = do
  bodyBad <-
    anyNeeded
      [ ebuildBodyNeedsWork key eco pn facts content,
        (/= maybe Set.empty arRules (ppfArchitectures facts)) . eaRules <$> ebuildArchitectures content
      ]
  let plain = if manifestNeedsWork key eco pn facts || bodyBad then NeedsRewrite else Adequate
      withFloor = \case
        Adequate -> plain
        outcome -> outcome
  case eco of
    Cargo {} -> withFloor . cargoFloorOutcome (ppfTagFloor facts) <$> ebuildRustMinVer content
    Go _ -> pure plain
    NpmEco -> pure plain
    Bun -> pure plain
    Sbcl -> pure plain
    Uv _ -> pure plain
    Pdm _ -> pure plain

-- | Compare the tag's floor with the written one.
cargoFloorOutcome :: Maybe Text -> Maybe Text -> PresentPvOutcome
cargoFloorOutcome mTag mWritten =
  case (mTag, mWritten) of
    (Nothing, Nothing) -> NeedsFull
    (_, Nothing) -> NeedsRewrite
    (Nothing, Just _) -> Adequate
    (Just tag, Just written) ->
      if rustMinVerTooLow written tag then NeedsRewrite else Adequate

ebuildBodyNeedsWork :: PackageKey -> EcosystemSpec -> Text -> PlannedPvFacts -> Text -> Either Text Bool
ebuildBodyNeedsWork key eco pn facts content =
  let kws = ppfKeywords facts
      host = ppfAssetsHost facts
   in case eco of
        Go _ ->
          ebuildNeedsContentFixFor host pn kws content (ppfRuntimeReq facts)
        NpmEco ->
          ebuildNeedsContentFixAtomFor host pn kws content (nodejsBdependAtom <$> ppfRuntimeReq facts)
        Bun ->
          ebuildNeedsContentFixAtomFor host pn kws content (bunBdependAtomFor key <$> ppfRuntimeReq facts)
        Sbcl ->
          ebuildNeedsContentFixAtomFor host pn kws content (sbclBdependAtom <$> ppfRuntimeReq facts)
        Uv _ ->
          ebuildNeedsUvBody host pn kws content (ppfRuntimeReq facts) (ppfUvTag facts)
        Pdm _ ->
          ebuildNeedsUvBody host pn kws content (ppfRuntimeReq facts) (ppfUvTag facts)
        Cargo {} ->
          ebuildNeedsCargoBodyFixFor host (cargoSource eco) pn kws content

ebuildNeedsUvBody ::
  AssetsHost ->
  Text ->
  [Text] ->
  Text ->
  Maybe Text ->
  Maybe Text ->
  Either Text Bool
ebuildNeedsUvBody host pn keywords content mSlot mTag =
  anyNeeded
    [ pure (not (assetsSrcUriParameterizedFor host pn content)),
      not <$> keywordsMatch keywords content,
      maybe (pure True) (\slot -> not <$> dependsOnSlot "dev-lang/python" slot content) mSlot,
      maybe (pure True) (\slot -> notElem slot <$> pythonCompatSlots content) mSlot,
      maybe (pure True) (\tag -> not <$> hasUvArchiveTag tag content) mTag
    ]

manifestNeedsWork :: PackageKey -> EcosystemSpec -> Text -> PlannedPvFacts -> Bool
manifestNeedsWork key eco pn facts =
  let assets = localAssets [(ppfPV facts, rev) | Just rev <- [factsAssetsRev facts]]
      required = requiredAssetBasenames key eco pn (assetVersion assets (ppfPV facts))
   in case ppfManifest facts of
        Nothing -> True
        Just man -> not (all (manifestHasExactDist man) required)
