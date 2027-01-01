{-# LANGUAGE OverloadedStrings #-}

-- | Pure smoke run planning: which runs exist for each on-disk ebuild, in
-- what order, from host-arch runtime ceilings and the ebuilds' own floors.
module Smoke.Plan
  ( LaneRuntime (..),
    laneRuntimeFor,
    smokeTechnique,
    runtimeLabelAtom,
    runtimeCapPackages,
    HostCeilings (..),
    RunLanguages (..),
    RuntimeCap (..),
    SmokeRun (..),
    PlannedItem (..),
    PackageInput (..),
    planSmokeRuns,
    planPvRuns,
    expandTypes,
    hasLanguageFlags,
    readPackageInput,
    runLabel,
    runAtom,
    itemAtom,
    itemEbuild,
    ebuildPV,
  )
where

import Control.Exception (IOException, try)
import Data.Bifunctor (first)
import Data.Either (fromRight)
import Data.List (isSuffixOf, nubBy, sort, sortBy)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isNothing)
import Data.Ord (comparing)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Overlay.Discovery (parseEbuildFileName)
import Overlay.Types (Ebuild (..), ebuildAtom)
import Overlay.Version (EbuildVersion (..), comparePV, parseEbuildVersion, renderPV)
import Smoke.Floors (codeLines, ecosystemFloor, pythonSlot)
import Smoke.Type (SmokeType (..))
import System.Directory (listDirectory)
import System.FilePath ((</>))
import Update.AtomClosure (DepNeed (..), OverlayAtom (..), VersionOp (..), parseConsumerNeeds, prettyOverlayAtom)
import Update.EbuildText (ebuildKeywords, hasCraftLangs, inEbuild)
import Update.Hardcoded (isAccountPackage, lookupPolicy)
import Update.Runtime.Ceilings
  ( ArchCeilings (..),
    KeywordTier (..),
    bunBinRuntimeAtom,
    goRuntimeAtom,
    isLiveRuntimeVersion,
    keywordsHasTildeOrBare,
    nodejsRuntimeAtom,
    runtimeOrder,
    rustUnionRuntimeAtom,
    sbclRuntimeAtom,
  )
import Update.Runtime.Lanes (LaneId (..), laneLabelWith)
import Update.Types (EcosystemSpec (..), PackageKey (..), PackagePolicy (..), UpdateTechnique (..), packageKeyText, splitPackageKey)

-- | Runtime a lane-gated ecosystem is capped on. One per ecosystem.
data LaneRuntime
  = RuntimeGo
  | RuntimeNodejs
  | RuntimeBun
  | RuntimeRust
  | RuntimeSbcl
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | Lane-gated runtime of a technique; 'Nothing' for packages outside
-- runtime lanes (GitMv, Unsupported, Uv, Pdm).
laneRuntimeFor :: UpdateTechnique -> Maybe LaneRuntime
laneRuntimeFor = \case
  DepsAndAssets eco -> case eco of
    Go _ -> Just RuntimeGo
    NpmEco -> Just RuntimeNodejs
    Bun -> Just RuntimeBun
    Cargo {} -> Just RuntimeRust
    Sbcl -> Just RuntimeSbcl
    Uv _ -> Nothing
    Pdm _ -> Nothing
  _ -> Nothing

-- | The technique @smoke@ plans a package with: its policy's, or a laneless
-- one for an account package, which has no policy. 'Nothing' refuses any
-- other package without a policy.
smokeTechnique :: PackageKey -> Maybe UpdateTechnique
smokeTechnique key
  | isAccountPackage key = Just (Unsupported "account package")
  | otherwise = policyTechnique <$> lookupPolicy key

-- | Atom in lane labels, as @runtime-lanes@ prints it.
runtimeLabelAtom :: LaneRuntime -> Text
runtimeLabelAtom = \case
  RuntimeGo -> goRuntimeAtom
  RuntimeNodejs -> nodejsRuntimeAtom
  RuntimeBun -> bunBinRuntimeAtom
  RuntimeRust -> rustUnionRuntimeAtom
  RuntimeSbcl -> sbclRuntimeAtom

-- | Packages masked above a run's ceiling.
runtimeCapPackages :: LaneRuntime -> [Text]
runtimeCapPackages = \case
  RuntimeRust -> ["dev-lang/rust", "dev-lang/rust-bin"]
  rt -> [runtimeLabelAtom rt]

-- | Plain and tilde ceilings of one runtime on the host architecture.
data HostCeilings = HostCeilings
  { hcProviders :: [(Text, ArchCeilings)],
    hcPlain :: Maybe EbuildVersion,
    hcTilde :: Maybe EbuildVersion
  }
  deriving (Eq, Show)

-- | The runtime cap of one run.
data RuntimeCap = RuntimeCap
  { capTargets :: [Text],
    capRuntime :: LaneRuntime,
    capTier :: KeywordTier,
    capCeiling :: EbuildVersion
  }
  deriving (Eq, Show)

-- | How a run sets the package's language flags. The planner marks the runs
-- of an ebuild that has them, and 'expandTypes' resolves each mark per smoke
-- type, so a run that is performed has 'LanguagesDefault' or 'LanguagesOff'.
data RunLanguages
  = -- | The flags' defaults.
    LanguagesDefault
  | -- | Planned: off in the native run.
    LanguagesOffInNative
  | -- | Planned: a second native run has them off.
    LanguagesOffInExtraNative
  | -- | Every language flag off.
    LanguagesOff
  deriving (Eq, Show)

-- | One install-and-check run.
data SmokeRun = SmokeRun
  { srKey :: PackageKey,
    srEbuild :: Ebuild,
    srVersion :: EbuildVersion,
    -- | Host @KEYWORDS@ token (@amd64@), for lane labels and accept lines.
    srArch :: Text,
    srCap :: Maybe RuntimeCap,
    -- | Python slot of a Uv or Pdm ebuild.
    srPythonSlot :: Maybe Text,
    srLanguages :: RunLanguages
  }
  deriving (Eq, Show)

data PlannedItem
  = PlannedRun SmokeRun
  | -- | Not installed; the reason names the missing keyword.
    PlannedSkip Ebuild Text
  | -- | Failed at stage @plan@ without a container.
    PlannedFail Ebuild Text
  deriving (Eq, Show)

-- | One selected package with its policy technique and on-disk ebuild texts.
data PackageInput = PackageInput
  { piKey :: PackageKey,
    piTechnique :: UpdateTechnique,
    piEbuilds :: [(Ebuild, Text)]
  }
  deriving (Eq, Show)

-- | Plan every package, ordered by package key, then ascending version, then
-- plain before tilde. @arch@ is the host @KEYWORDS@ token.
planSmokeRuns :: Text -> Map LaneRuntime HostCeilings -> [PackageInput] -> [PlannedItem]
planSmokeRuns arch ceilings inputs =
  concatMap (planPackage arch ceilings) (sortBy (comparing piKey) inputs)

-- | The items 'planSmokeRuns' gives one package's ebuild at version @pvr@,
-- in plan order. Lanes are derived from every ebuild in the input, so the
-- result is what @smoke@ would run for that version alone.
planPvRuns :: Text -> Map LaneRuntime HostCeilings -> PackageInput -> Text -> [PlannedItem]
planPvRuns arch ceilings pkg pvr =
  filter ((== pvr) . ebuildVersion . itemEbuild) (planPackage arch ceilings pkg)

-- | Each planned item once per selected type, in plan order, with the types
-- of one item adjacent and in the given order (native before prefix). An added
-- languages-off run directly follows the native run it repeats.
expandTypes :: [SmokeType] -> [PlannedItem] -> [(SmokeType, PlannedItem)]
expandTypes types items =
  [(ty, typed) | item <- items, ty <- types, typed <- typedRuns ty item]
  where
    typedRuns ty = \case
      PlannedRun run -> [PlannedRun run {srLanguages = languages} | languages <- resolve ty (srLanguages run)]
      item -> [item]
    resolve Native LanguagesOffInNative = [LanguagesOff]
    resolve Native LanguagesOffInExtraNative = [LanguagesDefault, LanguagesOff]
    resolve _ _ = [LanguagesDefault]

itemEbuild :: PlannedItem -> Ebuild
itemEbuild = \case
  PlannedRun run -> srEbuild run
  PlannedSkip e _ -> e
  PlannedFail e _ -> e

-- | One package's ebuilds and their texts under the overlay @root@.
readPackageInput :: FilePath -> PackageKey -> UpdateTechnique -> IO (Either Text PackageInput)
readPackageInput root key technique = case splitPackageKey key of
  Nothing -> pure (Left ("invalid package key " <> packageKeyText key))
  Just (cat, pn) -> do
    let dir = root </> T.unpack cat </> T.unpack pn
    listed <- try @IOException (listDirectory dir)
    case listed of
      Left err -> pure (Left ("could not list " <> T.pack dir <> ": " <> T.pack (show err)))
      Right names -> do
        let ebuilds =
              [ Ebuild {ebuildCategory = cat, ebuildPackage = pn, ebuildVersion = T.pack ver, ebuildPath = dir </> name}
              | name <- sort names,
                ".ebuild" `isSuffixOf` name,
                Just (n, ver) <- [parseEbuildFileName name],
                n == T.unpack pn
              ]
        bodies <- try @IOException (traverse (TIO.readFile . ebuildPath) ebuilds)
        pure $ case bodies of
          Left err -> Left ("could not read the ebuilds of " <> packageKeyText key <> ": " <> T.pack (show err))
          Right texts -> Right PackageInput {piKey = key, piTechnique = technique, piEbuilds = zip ebuilds texts}

-- | What planning needs to know from an ebuild's text.
data EbuildFacts = EbuildFacts
  { -- | Has the host architecture, plain or testing.
    efKeyworded :: Bool,
    efFloor :: Maybe EbuildVersion,
    -- | The exact Bun compiler it needs.
    efPin :: Either Text (Maybe OverlayAtom),
    efPythonSlot :: Maybe Text,
    efLanguageFlags :: Bool
  }

planPackage :: Text -> Map LaneRuntime HostCeilings -> PackageInput -> [PlannedItem]
planPackage arch ceilings pkg = concatMap planEbuild ordered
  where
    planEbuild (eb, facts) = case facts of
      Left err -> [PlannedFail eb err]
      Right known -> markLanguages (efLanguageFlags known) (itemsFor eb known)
    factsOf eb body = first (inEbuild (ebuildPath eb)) $ do
      keywords <- ebuildKeywords body
      floor' <- floorOf body
      slot <- if needsSlot then pythonSlot body else Right Nothing
      languageFlags <- hasLanguageFlags body
      pure
        EbuildFacts
          { efKeyworded = keywordsHasTildeOrBare arch keywords,
            efFloor = floor',
            efPin = pins body,
            efPythonSlot = slot,
            efLanguageFlags = languageFlags
          }
    ordered =
      sortBy
        (\(a, _) (b, _) -> runtimeOrder (ebuildPV a) (ebuildPV b))
        [(eb, factsOf eb body) | (eb, body) <- piEbuilds pkg, not (isLiveRuntimeVersion (ebuildPV eb))]
    keyworded = [(eb, facts) | (eb, Right facts) <- ordered, efKeyworded facts]
    mRuntime = laneRuntimeFor (piTechnique pkg)
    host = fromMaybe (HostCeilings [] Nothing Nothing) (mRuntime >>= (`Map.lookup` ceilings))
    floorOf body = case piTechnique pkg of
      DepsAndAssets eco -> ecosystemFloor eco body
      _ -> Right Nothing
    lanes = [(t, c) | (t, Just c) <- [(Plain, hcPlain host), (Tilde, hcTilde host)]]
    servers =
      [ (tier, ceil', eb)
      | (tier, ceil') <- lanes,
        (eb, _) : _ <-
          [ reverse
              [ e
              | e@(_, facts) <- keyworded,
                fits facts ceil'
              ]
          ]
      ]
    itemsFor eb facts
      | not (efKeyworded facts) =
          [ PlannedSkip eb $
              "KEYWORDS has neither "
                <> arch
                <> " nor ~"
                <> arch
          ]
      | otherwise = case mRuntime of
          Nothing
            | needsSlot && isNothing (efPythonSlot facts) -> [PlannedFail eb "missing Python slot"]
            | otherwise -> [PlannedRun (mkRun eb Nothing (efPythonSlot facts))]
          Just RuntimeBun | Left err <- efPin facts -> [PlannedFail eb err]
          Just rt -> laneItems rt eb facts
    needsSlot = case piTechnique pkg of
      DepsAndAssets (Uv _) -> True
      DepsAndAssets (Pdm _) -> True
      _ -> False
    mkRun eb cap slot =
      SmokeRun
        { srKey = piKey pkg,
          srEbuild = eb,
          srVersion = ebuildPV eb,
          srArch = arch,
          srCap = cap,
          srPythonSlot = slot,
          srLanguages = LanguagesDefault
        }
    pins body
      | mRuntime /= Just RuntimeBun = Right Nothing
      | otherwise = do
          needs <- parseConsumerNeeds (Set.singleton (PackageKey bunBinRuntimeAtom)) (piKey pkg) body
          case [a | NeedAtom a <- needs, oaOp a `elem` [OpEq, OpApprox]] of
            [] -> Right Nothing
            a : rest | all (== a) rest -> Right (Just a)
            _ -> Left "conflicting Bun compiler pins"
    pin = fromRight Nothing . efPin
    fits facts c =
      floorAtOrBelow (efFloor facts) c && case pin facts of
        Just OverlayAtom {oaOp = OpEq, oaVersion = Just v} -> runtimeOrder v c /= GT
        _ -> True
    targets rt facts t c = case pin facts of
      Just atom -> [prettyOverlayAtom atom]
      Nothing -> ["=" <> name <> "-" <> renderPV c | name <- providers]
      where
        providers
          | rt == RuntimeRust = [name | (name, ac) <- hcProviders host, Just v <- [if t == Plain then acPlain ac else acTilde ac], runtimeOrder v c == EQ]
          | otherwise = [runtimeLabelAtom rt]
    laneItems rt eb facts =
      case distinctCeilings [(t, c) | (t, c, e) <- servers, ebuildPath e == ebuildPath eb] of
        [] -> case [(t, c) | (t, c) <- lanes, fits facts c] of
          (t, c) : _ -> [PlannedRun (mkRun eb (Just (RuntimeCap (targets rt facts t c) rt t c)) Nothing)]
          [] -> [PlannedFail eb (noCeilingReason rt (maybe (efFloor facts) oaVersion (pin facts)))]
        served ->
          [PlannedRun (mkRun eb (Just (RuntimeCap (targets rt facts t c) rt t c)) Nothing) | (t, c) <- served]
    noCeilingReason rt mFloor =
      case lanes of
        [] -> "no " <> runtimeLabelAtom rt <> " ceiling for " <> arch
        _ ->
          runtimeLabelAtom rt
            <> " floor "
            <> maybe "none" renderPV mFloor
            <> " is above every "
            <> arch
            <> " ceiling ("
            <> T.intercalate ", " [tierName t <> " " <> renderPV c | (t, c) <- lanes]
            <> ")"
    tierName = \case
      Plain -> "plain"
      Tilde -> "tilde"

-- | Mark one ebuild's runs when it has language flags: the tilde run of two is
-- the native run with languages off, and an only run gets a second one.
markLanguages :: Bool -> [PlannedItem] -> [PlannedItem]
markLanguages languageFlags items
  | not languageFlags = items
  | otherwise = case items of
      [PlannedRun run] -> [PlannedRun run {srLanguages = LanguagesOffInExtraNative}]
      _ -> map markTilde items
  where
    markTilde = \case
      PlannedRun run
        | fmap capTier (srCap run) == Just Tilde -> PlannedRun run {srLanguages = LanguagesOffInNative}
      item -> item

-- | Whether an ebuild has language flags: outside comments, it assigns a
-- non-empty @CRAFT_LANGS@, which @mndz-cargo@ turns into flags, or contains
-- @l10n_@.
hasLanguageFlags :: Text -> Either Text Bool
hasLanguageFlags body = (namesFlag ||) <$> hasCraftLangs body
  where
    namesFlag = any (("l10n_" `T.isInfixOf`) . fst . T.breakOn " #" . T.replace "\t" " ") (codeLines body)

-- | Lanes served by one ebuild, collapsed by equal ceiling (plain kept).
distinctCeilings :: [(KeywordTier, EbuildVersion)] -> [(KeywordTier, EbuildVersion)]
distinctCeilings = nubBy (\(_, a) (_, b) -> runtimeOrder a b == EQ) . sortBy (comparing fst)

floorAtOrBelow :: Maybe EbuildVersion -> EbuildVersion -> Bool
floorAtOrBelow mFloor ceil' = case mFloor of
  Nothing -> True
  Just f -> comparePV f ceil' `elem` [Just LT, Just EQ]

ebuildPV :: Ebuild -> EbuildVersion
ebuildPV = parseEbuildVersion . ebuildVersion

-- | Label of a run: its lane (@(dev-lang/go ~amd64)@), then
-- @(languages off)@ when it has languages off. 'Nothing' when it has neither.
runLabel :: SmokeRun -> Maybe Text
runLabel run = case lane <> languages of
  [] -> Nothing
  labels -> Just (T.unwords labels)
  where
    lane = [laneLabelWith (runtimeLabelAtom (capRuntime cap)) (LaneId (srArch run) (capTier cap)) | Just cap <- [srCap run]]
    languages = ["(languages off)" | srLanguages run == LanguagesOff]

-- | @category/package-PVR@ plus the run's label when present.
runAtom :: SmokeRun -> Text
runAtom run = ebuildAtom (srEbuild run) <> maybe "" (" " <>) (runLabel run)

-- | Result-line prefix of any planned item.
itemAtom :: PlannedItem -> Text
itemAtom = \case
  PlannedRun run -> runAtom run
  PlannedSkip eb _ -> ebuildAtom eb
  PlannedFail eb _ -> ebuildAtom eb
