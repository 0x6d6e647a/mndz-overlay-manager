{-# LANGUAGE OverloadedStrings #-}

module Update.EbuildEdit
  ( -- * Assignments and dependencies, for the tests
    AssignOp (..),
    Assignment (..),
    assignmentsTo,
    assignedValue,
    inEbuild,
    dependTokens,
    renderDependTokens,

    -- * Rewrites and checks
    AssetsHost (..),
    defaultAssetsHost,
    assetsDownloadMarker,
    assetsSrcUriParameterized,
    assetsSrcUriParameterizedFor,
    assetsOwnedTagCollision,
    assetsOwnedTagCollisionFor,
    parameterizeAssetsSrcUri,
    parameterizeAssetsSrcUriFor,
    pnCollidesWithPinIdentity,
    rustyV8PinIdentity,
    nextRevisionVersion,
    writeVersionForPlannedPV,
    ebuildFileNameWithRev,
    parseManifestVendorSHA512,
    manifestHasVendorDist,
    ebuildNeedsContentFix,
    ebuildNeedsContentFixFor,
    ebuildNeedsContentFixAtom,
    ebuildNeedsContentFixAtomFor,
    anyNeeded,
    ebuildNeedsCargoContentFix,
    ebuildNeedsCargoBodyFix,
    ebuildNeedsCargoBodyFixFor,
    cargoProvenanceMismatch,
    CargoSourceForm (..),
    goBdependAtom,
    nodejsBdependAtom,
    bunCompilePinBdependAtom,
    bunFloorBdependAtom,
    bunBdependAtomFor,
    bunAtomVersion,
    ebuildHasDevLangGoBdepend,
    goBdependMatches,
    nodejsBdependMatches,
    ensureGoBdepend,
    ensureNodejsBdepend,
    ensureBunBdepend,
    ensureBunBdependFor,
    parseSrcCompileCd,
    rewriteBunExactInvocations,
    TagArchive (..),
    ebuildTagArchive,
    ebuildUpstreamCommit,
    setUpstreamCommit,
    ebuildAssetsRev,
    setAssetsRev,
    parseEbuildSlot,
    setSlotField,
    ensureSbclAtom,
    ensurePythonSlot,
    ensureUvArchiveTag,
    pythonCompatToken,
    ebuildRustMinVer,
    ensureRustMinVer,
    readVariable,
    replaceVariable,
    ensureCodexV8Overlay,
    ensureCodexV8OverlayFor,
    ensureCargoAssetsSrcUri,
    ensureCargoAssetsSrcUriFor,
    ensureCargoAssetsSrcUriForHost,
    ensureStorytoldGitSourcesHook,
    ensureCraftLanguageData,
    storytoldCraftAppNames,
    isStorytoldCraftApp,
    stripWindowsOnlyGitCrates,
    gitCratesConflict,
    hasCleanCratesIoSourceLine,
    cargoCratesIoSrcUriLine,
    ensureEmptyCrates,
    cargoCratesSrcUriLine,
    cargoCratesSrcUriLineFor,
    sbclBdependAtom,
    sbclBdependMatches,
    ebuildCrates,
    ebuildKeywords,
    setKeywords,
    keywordsMatch,
  )
where

import Control.Applicative ((<|>))
import Data.Char (isAlphaNum, isDigit, isSpace)
import Data.List (dropWhileEnd, findIndex, sort)
import Data.Maybe (fromMaybe)
import Data.Maybe qualified as Maybe
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Version (EbuildVersion (..), renderPV, samePV)
import Update.Bun.Cache (isBunCompilePinPackage)
import Update.Cargo.Lock (GitCheckout (..), gitLiteralConflict, isGitCommit, parseGitPackageNames)
import Update.Cargo.Msrv
  ( rustMinVerTooLow,
    windowsOnlyDepNames,
  )
import Update.DependText (alignDependency, alignDependencySlot, dependTokens, dependencyAligned, dependsOn, renderDependTokens)
import Update.EbuildText
import Update.Hardcoded (isStorytoldCraftApp, storytoldCraftAppNames)
import Update.Manifest.Dist (exactDistSHA512, manifestHasExactDist)
import Update.Types
  ( CargoSource (..),
    PackageKey,
  )

-- | GitHub owner/repo for assets-repository SRC_URI (from @assets-path@ origin).
data AssetsHost = AssetsHost
  { ahOwner :: Text,
    ahRepo :: Text
  }
  deriving (Eq, Show)

-- | Historical mndz overlay assets host; tests and wrappers default here.
defaultAssetsHost :: AssetsHost
defaultAssetsHost =
  AssetsHost
    { ahOwner = "0x6d6e647a",
      ahRepo = "mndz-overlay-assets"
    }

-- | @{repo}/releases/download/@ marker that identifies assets-host URLs.
assetsDownloadMarker :: AssetsHost -> Text
assetsDownloadMarker host = ahRepo host <> "/releases/download/"

assetsReleasePrefix :: AssetsHost -> Text
assetsReleasePrefix host =
  "https://github.com/"
    <> ahOwner host
    <> "/"
    <> ahRepo host
    <> "/releases/download/"

-- | Reserved pin-keyed assets identity for the rusty_v8 snapshot.
rustyV8PinIdentity :: Text
rustyV8PinIdentity = "rusty-v8"

-- | True when overlay PN prefix-collides with a reserved pin identity.
--
-- Collision is any of: equal names; @{pn}-@ is a prefix of @{identity}-@;
-- @{identity}-@ is a prefix of @{pn}-@.
pnCollidesWithPinIdentity :: Text -> Text -> Bool
pnCollidesWithPinIdentity pn identity =
  pn == identity
    || (pn <> "-") `T.isPrefixOf` (identity <> "-")
    || (identity <> "-") `T.isPrefixOf` (pn <> "-")

-- | True when this assets-host release tag belongs to the overlay package.
packageAssetsTag :: Text -> Text -> Bool
packageAssetsTag pkgName tag =
  "${PV}" `T.isInfixOf` tag
    || (pkgName <> "-") `T.isPrefixOf` tag

reservedPinIdentityTag :: Text -> Bool
reservedPinIdentityTag tag =
  tag == rustyV8PinIdentity
    || (rustyV8PinIdentity <> "-") `T.isPrefixOf` tag

ownedTagCollides :: Text -> Text -> Bool
ownedTagCollides pkgName tag =
  packageAssetsTag pkgName tag
    && pnCollidesWithPinIdentity pkgName rustyV8PinIdentity
    && reservedPinIdentityTag tag

assetsPathOf :: Text -> Text
assetsPathOf = T.takeWhile (\c -> c /= ' ' && c /= '"' && c /= '\n')

assetsTagOf :: Text -> Text
assetsTagOf seg = fst (T.breakOn "/" (assetsPathOf seg))

-- | Hard-fail reason when a reserved pin-identity tag would be treated as
-- package-owned (for example PN @rusty@ vs tag @rusty-v8-150.4.0@).
assetsOwnedTagCollision :: Text -> Text -> Maybe Text
assetsOwnedTagCollision = assetsOwnedTagCollisionFor defaultAssetsHost

assetsOwnedTagCollisionFor :: AssetsHost -> Text -> Text -> Maybe Text
assetsOwnedTagCollisionFor host pn content =
  case colliding of
    (tag : _) ->
      Just $
        "overlay PN "
          <> pn
          <> " prefix-collides with reserved pin identity "
          <> rustyV8PinIdentity
          <> " (assets tag "
          <> tag
          <> ")"
    [] -> Nothing
  where
    marker = assetsDownloadMarker host
    colliding =
      [ tag
      | tag <- tags,
        ownedTagCollides pn tag
      ]
    tags =
      case T.splitOn marker content of
        [] -> []
        [_] -> []
        _ : segs -> map assetsTagOf segs

-- | True when every *package-owned* assets-repo release download URL
-- already uses @${PV}@. Non-owned tags (a different version axis) are ignored.
assetsSrcUriParameterized :: Text -> Text -> Bool
assetsSrcUriParameterized = assetsSrcUriParameterizedFor defaultAssetsHost

--
-- With an @ASSETS_REV@, every use of the package's asset names must include it.
assetsSrcUriParameterizedFor :: AssetsHost -> Text -> Text -> Bool
assetsSrcUriParameterizedFor host pn content =
  revisionUsed && case T.splitOn (assetsDownloadMarker host) bare of
    [] -> True
    [_] -> True
    _ : segs -> all (segmentParameterized pn) segs
  where
    bare = T.replace assetsRevUse "" content
    revisionUsed = case ebuildAssetsRev content of
      Right (Just _) -> useAssetsRev host pn (T.lines bare) == T.lines content
      _ -> bare == content
    segmentParameterized pkgName seg =
      let path = assetsPathOf seg
          tag = fst (T.breakOn "/" path)
       in not (packageAssetsTag pkgName tag) || "${PV}" `T.isInfixOf` path

-- | Rewrite frozen version components in assets release URLs to @${PV}@.
--
-- Important: rejoin with 'T.intercalate' on the full parts list (prefix plus
-- rewritten segments). Using @prefix <> intercalate marker segs@ drops the
-- marker when there is only one segment (intercalate on a singleton never
-- inserts the separator), which produced broken URLs like
-- @https:\/\/github.com\/0x6d6e647a\/dolt-${PV}\/…@ instead of
-- @…\/{repo}\/releases\/download\/dolt-${PV}\/…@.
parameterizeAssetsSrcUri :: Text -> Text -> Text
parameterizeAssetsSrcUri = parameterizeAssetsSrcUriFor defaultAssetsHost

parameterizeAssetsSrcUriFor :: AssetsHost -> Text -> Text -> Text
parameterizeAssetsSrcUriFor host pn content =
  case T.splitOn marker content of
    [] -> content
    prefix : rest ->
      T.intercalate marker (prefix : map (fixSeg pn) rest)
  where
    marker = assetsDownloadMarker host
    fixSeg pkgName seg =
      let (tagPart, rest0) = T.breakOn "/" seg
       in case T.uncons rest0 of
            Just ('/', afterSlash) ->
              let (filePart, rest1) =
                    T.break (\c -> c == ' ' || c == '"' || c == '\n') afterSlash
                  -- Only rewrite this package's release tag. rusty_v8 is keyed
                  -- by crate version (rusty-v8-150.4.0), not {pn}-${PV}. A PN
                  -- that would own that tag via prefix collision is left
                  -- unrewritten here; rewrite/adequacy hard-fail separately.
                  colliding = ownedTagCollides pkgName tagPart
                  newTag =
                    if packageAssetsTag pkgName tagPart && not colliding
                      then pkgName <> "-${PV}"
                      else tagPart
                  newFile =
                    if colliding then filePart else rewriteFile pkgName filePart
               in newTag <> "/" <> newFile <> rest1
            _ -> seg

    rewriteFile pkgName filePart
      | not (T.isPrefixOf (pkgName <> "-") filePart) = filePart
      | otherwise =
          let afterPn = T.drop (T.length pkgName + 1) filePart
              suffix =
                firstSuffix
                  afterPn
                  ["-vendor", "-deps", "-crates", "-models", ".tar"]
           in pkgName <> "-${PV}" <> suffix

    firstSuffix t markers =
      case [s | m <- markers, let (_, s) = T.breakOn m t, not (T.null s)] of
        (s : _) -> s
        [] -> t

-- | Give the package's asset names a revision: @ASSETS_REV@ above @SRC_URI@,
-- and its use in the package-owned release URLs and wherever else the ebuild
-- names their files. 'Nothing' removes the variable and every use.
setAssetsRev :: AssetsHost -> Text -> Maybe Text -> Text -> Either Text Text
setAssetsRev host pn mRev content = do
  assigned <- assignmentsTo "ASSETS_REV" content
  case (mRev, assigned) of
    (Nothing, _) -> withoutUses <$> dropAssignments assigned content
    (Just rev, _ : _) -> ensureVariable "ASSETS_REV" [] rev used
    (Just rev, []) ->
      firstAssignment "SRC_URI" used >>= \case
        Just uri -> Right (insertAbove uri ["ASSETS_REV=\"" <> rev <> "\""] used)
        Nothing -> addVariable "ASSETS_REV" rev used
  where
    withoutUses = T.replace assetsRevUse ""
    used = T.unlines (useAssetsRev host pn (T.lines (withoutUses content)))

assetsRevUse :: Text
assetsRevUse = "${ASSETS_REV}"

-- | Add the revision to asset names that have none. A line whose URLs are all
-- on other hosts names other files.
useAssetsRev :: AssetsHost -> Text -> [Text] -> [Text]
useAssetsRev host pn = map fixLine
  where
    marker = assetsDownloadMarker host
    fixLine ln
      | "://" `T.isInfixOf` ln && not (marker `T.isInfixOf` ln) = ln
      | otherwise = foldl' addRev ln names
    addRev ln (before, after) = T.replace (before <> after) (before <> assetsRevUse <> after) ln
    names =
      [ name
      | stem <- [pn <> "-${PV}", "${PN}-${PV}", "${P}"],
        name <-
          (marker <> stem, "/")
            : [(stem, ending) | ending <- ["-vendor.tar.xz", "-deps.tar.xz", "-crates.tar.xz", "-models.json"]]
      ]

nextRevisionVersion :: EbuildVersion -> EbuildVersion
nextRevisionVersion (Numeric comps Nothing) = Numeric comps (Just 1)
nextRevisionVersion (Numeric comps (Just r)) = Numeric comps (Just (r + 1))
nextRevisionVersion (Raw t) = Raw (t <> "-r1")

-- | Filename version for a planned PV given local non-live versions.
--
-- When no local ebuild shares the planned PV (@comparePV@ EQ), return the
-- bare planned PV (new materialization). When one or more locals match,
-- return @nextRevisionVersion@ of the highest local revision (bare \< @-r1@
-- \< @-r2@ \< …). Planned revision, if any, is ignored in favor of local max.
writeVersionForPlannedPV :: EbuildVersion -> [EbuildVersion] -> EbuildVersion
writeVersionForPlannedPV planned localPVs =
  let target = barePV planned
      same = filter (samePV target) localPVs
   in case same of
        [] -> target
        (v : vs) -> nextRevisionVersion (foldl' maxRevision v vs)
  where
    barePV (Numeric comps _) = Numeric comps Nothing
    barePV (Raw t) = Raw t

-- | Higher Gentoo revision wins; bare is lower than any @-rN@.
maxRevision :: EbuildVersion -> EbuildVersion -> EbuildVersion
maxRevision a b =
  case compareRevision a b of
    GT -> a
    LT -> b
    EQ -> a

compareRevision :: EbuildVersion -> EbuildVersion -> Ordering
compareRevision (Numeric _ ra) (Numeric _ rb) = compare (revRank ra) (revRank rb)
compareRevision a b = compare (renderPV a) (renderPV b)

revRank :: Maybe Word -> Word
revRank Nothing = 0
revRank (Just r) = r

ebuildFileNameWithRev :: Text -> EbuildVersion -> FilePath
ebuildFileNameWithRev pn ver =
  T.unpack pn <> "-" <> T.unpack (renderPV ver) <> ".ebuild"

parseManifestVendorSHA512 :: Text -> FilePath -> Maybe Text
parseManifestVendorSHA512 manifestContent distfile =
  case exactDistSHA512 manifestContent distfile of
    Right m -> m
    Left _ -> Nothing

-- | True when Manifest has an exact DIST record for the basename.
manifestHasVendorDist :: Text -> FilePath -> Bool
manifestHasVendorDist = manifestHasExactDist

-- | True when ebuild content needs overlay fix (SRC_URI / BDEPEND / KEYWORDS).
--
-- When @mRequiredGo@ is @Just ver@, BDEPEND adequacy requires the exact atom
-- @>=dev-lang\/go-\<ver\>:@= (not mere presence of @dev-lang\/go@), with
-- any further USE flags. When
-- unknown (@Nothing@), only a missing @dev-lang\/go@ atom counts as needs-work.
ebuildNeedsContentFix :: Text -> [Text] -> Text -> Maybe Text -> Either Text Bool
ebuildNeedsContentFix = ebuildNeedsContentFixFor defaultAssetsHost

ebuildNeedsContentFixFor :: AssetsHost -> Text -> [Text] -> Text -> Maybe Text -> Either Text Bool
ebuildNeedsContentFixFor host pn keywords content mRequiredGo =
  anyNeeded
    [ pure (not (assetsSrcUriParameterizedFor host pn content)),
      not <$> keywordsMatch keywords content,
      bdependNeedsFix mRequiredGo content
    ]

-- | Every check runs, so an assignment that cannot be read is always an error.
anyNeeded :: [Either Text Bool] -> Either Text Bool
anyNeeded = fmap or . sequence

-- | Content fix when the full required BDEPEND atom string is known.
-- @Nothing@ means no BDEPEND check (KEYWORDS / SRC_URI only).
ebuildNeedsContentFixAtom :: Text -> [Text] -> Text -> Maybe Text -> Either Text Bool
ebuildNeedsContentFixAtom = ebuildNeedsContentFixAtomFor defaultAssetsHost

ebuildNeedsContentFixAtomFor ::
  AssetsHost -> Text -> [Text] -> Text -> Maybe Text -> Either Text Bool
ebuildNeedsContentFixAtomFor host pn keywords content mAtom =
  anyNeeded
    [ pure (not (assetsSrcUriParameterizedFor host pn content)),
      not <$> keywordsMatch keywords content,
      maybe (pure False) (\atom -> not <$> dependencyAligned atom content) mAtom
    ]

-- | Cargo body fix excluding RUST_MIN_VER (SRC_URI, KEYWORDS, CRATES, list-era).
-- CratesIo provenance additionally requires the canonical crates.io primary
-- source line; GitTag requirements are unchanged.
ebuildNeedsCargoBodyFix :: CargoSource -> Text -> [Text] -> Text -> Either Text Bool
ebuildNeedsCargoBodyFix = ebuildNeedsCargoBodyFixFor defaultAssetsHost

ebuildNeedsCargoBodyFixFor ::
  AssetsHost -> CargoSource -> Text -> [Text] -> Text -> Either Text Bool
ebuildNeedsCargoBodyFixFor host CargoCratesIo pn keywords content =
  anyNeeded
    [ pure (not (assetsSrcUriParameterizedFor host pn content)),
      not <$> keywordsMatch keywords content,
      pure (not (hasCratesAssetsSrcUriFor host content)),
      not <$> hasCleanCratesIoSourceLine content,
      hasListEraCargoDepsFor CargoCratesIo content,
      cratesFieldNonEmpty content
    ]
ebuildNeedsCargoBodyFixFor host CargoGitTag pn keywords content =
  cargoGitTagBodyNeedsFix host pn keywords content
ebuildNeedsCargoBodyFixFor host CargoGitTagGenerateLock pn keywords content =
  cargoGitTagBodyNeedsFix host pn keywords content

-- | GitHub-archive Cargo body: parameterized assets URL, planned KEYWORDS,
-- crates tarball line, no list-era registry URIs, and an empty @CRATES@.
cargoGitTagBodyNeedsFix :: AssetsHost -> Text -> [Text] -> Text -> Either Text Bool
cargoGitTagBodyNeedsFix host pn keywords content =
  anyNeeded
    [ pure (not (assetsSrcUriParameterizedFor host pn content)),
      not <$> keywordsMatch keywords content,
      pure (not (hasCratesAssetsSrcUriFor host content)),
      hasListEraCargoDeps content,
      cratesFieldNonEmpty content
    ]

-- | Cargo content fix: body plus too-low-only RUST_MIN_VER vs the decision floor.
ebuildNeedsCargoContentFix :: CargoSource -> Text -> [Text] -> Text -> Maybe Text -> Either Text Bool
ebuildNeedsCargoContentFix cargoSrc pn keywords content mRequiredMsrv =
  anyNeeded
    [ ebuildNeedsCargoBodyFix cargoSrc pn keywords content,
      case mRequiredMsrv of
        Just ver -> maybe True (`rustMinVerTooLow` ver) <$> ebuildRustMinVer content
        Nothing -> pure False
    ]

hasCratesAssetsSrcUriFor :: AssetsHost -> Text -> Bool
hasCratesAssetsSrcUriFor host content =
  assetsDownloadMarker host `T.isInfixOf` content
    && "-crates.tar.xz" `T.isInfixOf` content

-- | List-era crate deps via @CARGO_CRATE_URIS@ or crates.io crate dist URLs.
-- @${CARGO_CRATE_URIS}@ is list-era registry URIs only when @CRATES@ is
-- non-empty. Empty @CRATES@ plus @CARGO_CRATE_URIS@ is the git-crates form.
-- For CratesIo provenance the canonical crates.io download line is manager-owned,
-- so only @CARGO_CRATE_URIS@ is list-era (still gated on non-empty @CRATES@).
hasListEraCargoDeps :: Text -> Either Text Bool
hasListEraCargoDeps content =
  (|| "crates.io/api/v1/crates" `T.isInfixOf` content) <$> hasListEraCrates content

hasListEraCargoDepsFor :: CargoSource -> Text -> Either Text Bool
hasListEraCargoDepsFor CargoGitTag = hasListEraCargoDeps
hasListEraCargoDepsFor CargoGitTagGenerateLock = hasListEraCargoDeps
hasListEraCargoDepsFor CargoCratesIo = hasListEraCrates

hasListEraCrates :: Text -> Either Text Bool
hasListEraCrates content = (&& "CARGO_CRATE_URIS" `T.isInfixOf` content) <$> cratesFieldNonEmpty content

-- | True when @CRATES=@ is present and not empty (quoted empty is OK).
-- Multiline @CRATES="\\n"@ (pycargoebuild empty list) is empty, not list-era.
cratesFieldNonEmpty :: Text -> Either Text Bool
cratesFieldNonEmpty = fmap (not . null) . ebuildCrates

-- | Assets crates SRC_URI line (parameterized).
cargoCratesSrcUriLine :: Text -> Text
cargoCratesSrcUriLine = cargoCratesSrcUriLineFor defaultAssetsHost

cargoCratesSrcUriLineFor :: AssetsHost -> Text -> Text
cargoCratesSrcUriLineFor host pn =
  "SRC_URI+=\" "
    <> assetsReleasePrefix host
    <> pn
    <> "-${PV}/"
    <> pn
    <> "-${PV}-crates.tar.xz\""

-- | Canonical crates.io primary source distfile line (CratesIo provenance).
cargoCratesIoSrcUriLine :: Text -> Text
cargoCratesIoSrcUriLine pn =
  "SRC_URI=\"https://crates.io/api/v1/crates/"
    <> pn
    <> "/${PV}/download -> "
    <> pn
    <> "-${PV}.crate\""

-- | Where a line of a @SRC_URI@ value is: on the line of @SRC_URI=@, on the
-- line of @SRC_URI+=@, or below one of them.
data SrcUriLine = SetLine Text | AppendLine Text | InnerLine Text

srcUriLines :: Text -> Either Text [SrcUriLine]
srcUriLines content = concatMap valueLines <$> assignmentsTo "SRC_URI" content
  where
    valueLines a = case T.lines (assignedValue a) of
      [] -> []
      start : inner -> (if asOp a == AssignSet then SetLine start else AppendLine start) : map InnerLine inner

-- | True when some @SRC_URI=@ line is the clean crates.io download form.
hasCleanCratesIoSourceLine :: Text -> Either Text Bool
hasCleanCratesIoSourceLine content = any clean <$> srcUriLines content
  where
    clean = \case
      SetLine ln -> "crates.io/api/v1/crates/" `T.isInfixOf` ln && "/download" `T.isInfixOf` ln
      _ -> False

-- | Ensure the provenance-appropriate SRC_URI form (GitTag: github archive;
-- CratesIo: canonical crates.io download distfile) plus the assets crates line.
ensureCargoAssetsSrcUriFor :: CargoSource -> Text -> Text -> Either Text Text
ensureCargoAssetsSrcUriFor =
  ensureCargoAssetsSrcUriForHost defaultAssetsHost

ensureCargoAssetsSrcUriForHost ::
  AssetsHost -> CargoSource -> Text -> Text -> Either Text Text
ensureCargoAssetsSrcUriForHost host cargoSrc pn content = case cargoSrc of
  CargoGitTag -> ensureCargoAssetsSrcUriHost host pn content
  CargoGitTagGenerateLock -> ensureCargoAssetsSrcUriHost host pn content
  CargoCratesIo -> do
    cleanSource <- hasCleanCratesIoSourceLine content
    listEra <- hasListEraCargoDepsFor CargoCratesIo content
    -- Already in clean single-line crates.io + crates form: only parameterize.
    parameterizeAssetsSrcUriFor host pn
      <$> if hasCratesAssetsSrcUriFor host content && cleanSource && not listEra
        then Right content
        else replaceSrcUri (const [cargoCratesIoSrcUriLine pn, cargoCratesSrcUriLineFor host pn]) content

-- | Write other lines in place of the @SRC_URI@ block. The function gets the
-- lines of its values. An ebuild without a @SRC_URI@ gets them after @inherit@.
replaceSrcUri :: ([Text] -> [Text]) -> Text -> Either Text Text
replaceSrcUri new content =
  splitSrcUri content >>= \case
    Just block -> Right (joinSrcUri block (new (suValues block)))
    Nothing -> addLines "SRC_URI" (new []) content

------------------------------------------------------------------------
-- Provenance coherence (policy provenance <-> ebuild source-line form)
------------------------------------------------------------------------

-- | Observed primary source-line form of an ebuild.
data CargoSourceForm
  = -- | @github.com/…/archive/@ primary source line.
    SourceFormGithubArchive
  | -- | canonical @crates.io/api/v1/crates/…/download@ primary source line.
    SourceFormCratesIo
  | -- | Neither manager-written form (left alone to avoid false positives).
    SourceFormOther
  deriving (Eq, Show)

-- | Primary source-line form of an ebuild body: crates.io download beats
-- github archive when both appear; assets release URLs are never primary.
ebuildCargoSourceForm :: Text -> Either Text CargoSourceForm
ebuildCargoSourceForm content = do
  cratesIo <- hasCleanCratesIoSourceLine content
  github <- hasCleanGithubSourceLineFor defaultAssetsHost content
  pure $
    if cratesIo
      then SourceFormCratesIo
      else if github then SourceFormGithubArchive else SourceFormOther

-- | Provenance coherence error for one ebuild body: 'Nothing' when the
-- observed primary source form agrees with the policy provenance (or is
-- unrecognizable); @Just@ names the expected and observed forms otherwise, or
-- says why the sources cannot be read.
cargoProvenanceMismatch :: CargoSource -> Text -> Text -> Maybe Text
cargoProvenanceMismatch cargoSrc name content =
  case ebuildCargoSourceForm content of
    Left err -> Just (name <> ": " <> err)
    Right observed
      | observed == expected || observed == SourceFormOther -> Nothing
      | otherwise ->
          Just $
            "cargo provenance mismatch for "
              <> name
              <> ": policy provenance "
              <> cargoSourceName cargoSrc
              <> " requires primary source line "
              <> expectedForm
              <> " but observed "
              <> observedForm observed
  where
    expected = case cargoSrc of
      CargoGitTag -> SourceFormGithubArchive
      CargoGitTagGenerateLock -> SourceFormGithubArchive
      CargoCratesIo -> SourceFormCratesIo
    expectedForm = case cargoSrc of
      CargoGitTag -> githubArchiveForm
      CargoGitTagGenerateLock -> githubArchiveForm
      CargoCratesIo ->
        "the canonical crates.io download distfile \
        \(crates.io/api/v1/crates/<crate>/<pv>/download)"
    githubArchiveForm =
      "the upstream GitHub source archive (github.com/.../archive/)"
    observedForm = \case
      SourceFormGithubArchive -> "a GitHub archive source line"
      SourceFormCratesIo -> "a crates.io download source line"
      SourceFormOther -> "an unrecognized primary source line"

cargoSourceName :: CargoSource -> Text
cargoSourceName CargoGitTag = "CargoGitTag"
cargoSourceName CargoGitTagGenerateLock = "CargoGitTagGenerateLock"
cargoSourceName CargoCratesIo = "CargoCratesIo"

-- | Ensure assets crates SRC_URI form; strip list-era crate URI patterns.
--
-- Rewrites the whole @SRC_URI@ assignment to a clean two-line form:
--
-- @
-- SRC_URI=\"\<github source archive\>\"
-- SRC_URI+=\" https://…\/mndz-overlay-assets\/…\/{pn}-${PV}-crates.tar.xz\"
-- @
--
-- so multi-line donor\/pycargoebuild blocks (with @${CARGO_CRATE_URIS}@) cannot
-- swallow the @SRC_URI+=@ line inside the quoted string.
ensureCargoAssetsSrcUri :: Text -> Text -> Either Text Text
ensureCargoAssetsSrcUri = ensureCargoAssetsSrcUriHost defaultAssetsHost

ensureCargoAssetsSrcUriHost :: AssetsHost -> Text -> Text -> Either Text Text
ensureCargoAssetsSrcUriHost host pn content0 = do
  cleanSource <- hasCleanGithubSourceLineFor host content
  listEra <- hasListEraCargoDeps content
  mSource <- extractGithubSourceArchiveUriFor host content
  let sourceLine = "SRC_URI=\"" <> fromMaybe "" mSource <> "\""
      cratesLine = cargoCratesSrcUriLineFor host pn
      dropCrateUris = listEra || isStorytoldCraftApp pn
      rebuilt values = [sourceLine, cratesLine] <> extraCargoSrcUriLines host pn dropCrateUris values
  -- Already in clean single-line source + crates form: only parameterize.
  -- Extra companion SRC_URI+= lines (V8 snapshot, GCS clang, git-crate URIs)
  -- are part of the assignment block; skip rewrite when the primary+crates
  -- pair is already present and this is not list-era.
  written <-
    if hasCratesAssetsSrcUriFor host content && cleanSource && not listEra
      then Right content
      else replaceSrcUri rebuilt content
  ensureGitCrateSrcUri pn (parameterizeAssetsSrcUriFor host pn written)
  where
    content
      | isStorytoldCraftApp pn = stripCraftGitCrates content0
      | otherwise = content0

-- | Empty @CRATES@ plus a @GIT_CRATES@ block needs @${CARGO_CRATE_URIS}@ so
-- cargo.eclass fetches the git archive tarballs. A donor that already has the
-- clean source and crates-tarball lines does not otherwise grow that line.
-- Storytold craft apps take git crates from the crates tarball instead, so
-- they never gain the line.
ensureGitCrateSrcUri :: Text -> Text -> Either Text Text
ensureGitCrateSrcUri pn content
  | isStorytoldCraftApp pn || not (hasGitCratesDecl content) || "CARGO_CRATE_URIS" `T.isInfixOf` content = Right content
  | otherwise = do
      listEra <- hasListEraCargoDeps content
      uris <- assignmentsTo "SRC_URI" content
      case filter (("-crates.tar.xz" `T.isInfixOf`) . assignedValue) uris of
        a : _ | not listEra -> insertBelow a (["SRC_URI+=\" ${CARGO_CRATE_URIS}\""] <>) content
        _ -> Right content

hasGitCratesDecl :: Text -> Bool
hasGitCratesDecl content =
  any
    ( \ln ->
        let s = T.stripStart ln
         in "GIT_CRATES=" `T.isPrefixOf` s
              || "declare -A GIT_CRATES=" `T.isPrefixOf` s
    )
    (T.lines content)

-- | Remove the @GIT_CRATES@ declaration and any @SRC_URI+=" ${CARGO_CRATE_URIS}"@
-- line. One blank line that followed the declaration goes with it.
stripCraftGitCrates :: Text -> Text
stripCraftGitCrates content =
  let lns = filter (not . isGitCrateUriLine) (T.lines content)
      stripped = dropGitCratesDecl lns
   in if stripped == T.lines content then content else T.unlines stripped
  where
    isGitCrateUriLine ln =
      T.filter (not . isSpace) ln == "SRC_URI+=\"${CARGO_CRATE_URIS}\""
    dropGitCratesDecl lns =
      case break isGitCratesStart lns of
        (_, []) -> lns
        (pre, first : rest0) ->
          let rest1 = dropDeclBody first rest0
              rest2 = case (reverse pre, rest1) of
                (prev : _, next : more)
                  | T.null (T.strip prev) && T.null (T.strip next) -> more
                _ -> rest1
           in pre <> rest2
    dropDeclBody first rest =
      case T.uncons (rhs first) of
        Just ('(', _)
          | ")" `T.isSuffixOf` rhs first -> rest
          | otherwise -> drop 1 (dropWhile ((/= ")") . T.strip) rest)
        Just (q, body)
          | q == '"' || q == '\'', T.singleton q `T.isInfixOf` body -> rest
          | q == '"' || q == '\'' -> drop 1 (dropWhile (not . closesQuote) rest)
        _ -> rest
    rhs ln = T.strip (T.drop 1 (T.dropWhile (/= '=') ln))
    closesQuote ln =
      let t = T.stripEnd ln
       in not (T.null t) && (T.last t == '"' || T.last t == '\'')

-- | Eclass helper a Storytold craft @src_prepare@ calls after @default@.
gitSourcesHookCall :: Text
gitSourcesHookCall = "mndz-cargo_git_sources"

-- | Helper older craft ebuilds call; replaced by 'gitSourcesHookCall'.
patchPinHookCall :: Text
patchPinHookCall = "mndz-cargo_rewrite_patch_git_pins"

mndzCargoEclass :: Text
mndzCargoEclass = "mndz-cargo"

-- | Make a Storytold craft ebuild inherit @mndz-cargo@ after @cargo@ and call
-- 'gitSourcesHookCall' right after @default@ in @src_prepare@, replacing any
-- 'patchPinHookCall'. Other packages are returned unchanged, and so is a craft
-- ebuild that declares no @GIT_CRATES@ and calls neither hook, since its lock
-- has no git package to vendor. An @inherit@ line with no @cargo@ token, or a
-- @src_prepare@ with no @default@ call, is an error and does not rewrite the
-- body. Run it before the @SRC_URI@ rewrite strips @GIT_CRATES@.
ensureStorytoldGitSourcesHook :: Text -> Text -> Either Text Text
ensureStorytoldGitSourcesHook pn content
  | not (isStorytoldCraftApp pn) = Right content
  | not (hasGitCratesDecl content || any isAnyHookCall (T.lines content)) = Right content
  | otherwise =
      case ensureMndzCargoInherit "git-sources" (T.lines content) of
        Left err -> Left err
        Right inherited ->
          case ensureGitSourcesPrepare inherited of
            Left err -> Left err
            Right prepared ->
              Right
                ( if prepared == T.lines content
                    then content
                    else T.unlines prepared
                )

-- | Eclass helper that selects a craft app's compiled-in languages.
languageDataHookCall :: Text
languageDataHookCall = "mndz-cargo_language_data"

-- | Write a Storytold craft ebuild's languages: one @CRAFT_LANGS@ assignment
-- before @inherit@, which @mndz-cargo@ reads at global scope, and a
-- 'languageDataHookCall' after 'gitSourcesHookCall' in @src_prepare@, or after
-- @default@ when there is none. No tags removes both. Other packages are
-- returned unchanged. Run it after 'ensureStorytoldGitSourcesHook'.
ensureCraftLanguageData :: Text -> [Text] -> Text -> Either Text Text
ensureCraftLanguageData pn tags content
  | not (isStorytoldCraftApp pn) = Right content
  | null tags =
      finish . filter (not . isLanguageDataCall) . T.lines <$> dropCraftLangs content
  | otherwise = do
      inherited <- dropCraftLangs content >>= ensureMndzCargoInherit hook . T.lines
      finish <$> ensurePrepareCall hook languageDataHookCall isLanguageDataCall anchor (insertCraftLangs inherited)
  where
    hook = "language-data"
    lns = T.lines content
    finish new = if new == lns then content else T.unlines new
    anchor body = findIndex isGitSourcesCall body <|> firstDefault body
    isGitSourcesCall = (== [gitSourcesHookCall]) . take 1 . T.words
    isLanguageDataCall = (== [languageDataHookCall]) . take 1 . T.words
    insertCraftLangs body =
      let (pre, post) = break isCargoInheritLine body
          before = dropWhileEnd T.null pre
       in before
            <> ["" | not (null before)]
            <> ["CRAFT_LANGS=\"" <> T.unwords (sort tags) <> "\"", ""]
            <> post

ensureMndzCargoInherit :: Text -> [Text] -> Either Text [Text]
ensureMndzCargoInherit hook lns =
  case break isCargoInheritLine lns of
    (_, []) -> Left ("cannot insert the " <> hook <> " hook: the inherit line has no cargo token")
    (pre, line : post) ->
      Right (pre <> [rewriteInheritLine line] <> post)

isCargoInheritLine :: Text -> Bool
isCargoInheritLine ln =
  case T.words ln of
    "inherit" : toks -> "cargo" `elem` toks
    _ -> False

rewriteInheritLine :: Text -> Text
rewriteInheritLine line =
  let (indent, rest) = T.span isSpace line
      toks = insertMndzCargo (T.words rest)
      rewritten = T.unwords toks
   in if rewritten == T.strip rest then line else indent <> rewritten

insertMndzCargo :: [Text] -> [Text]
insertMndzCargo toks = go (filter (/= mndzCargoEclass) toks)
  where
    go [] = []
    go (t : ts)
      | t == "cargo" = t : mndzCargoEclass : ts
      | otherwise = t : go ts

ensureGitSourcesPrepare :: [Text] -> Either Text [Text]
ensureGitSourcesPrepare =
  ensurePrepareCall "git-sources" gitSourcesHookCall isAnyHookCall firstDefault

-- | Put @call@ right after the line @anchor@ finds in the @src_prepare@ body,
-- dropping the lines @isOld@ accepts. Adds the phase when it is missing.
ensurePrepareCall ::
  Text ->
  Text ->
  (Text -> Bool) ->
  ([Text] -> Maybe Int) ->
  [Text] ->
  Either Text [Text]
ensurePrepareCall hook call isOld anchor lns =
  case findSrcPrepare lns of
    Nothing -> Right (insertPreparePhase call lns)
    Just start ->
      case functionEnd lns start of
        Nothing ->
          Left ("cannot insert the " <> hook <> " hook: src_prepare is not closed")
        Just end ->
          let (before, rest) = splitAt (start + 1) lns
              (body, after) = splitAt (end - start - 1) rest
           in case anchor body of
                Nothing ->
                  Left ("cannot insert the " <> hook <> " hook: src_prepare has no default call")
                Just rel ->
                  let (upTo, beyond) = splitAt (rel + 1) body
                      body' =
                        filter (not . isOld) upTo
                          <> ["\t" <> call]
                          <> filter (not . isOld) beyond
                   in Right (before <> body' <> after)

findSrcPrepare :: [Text] -> Maybe Int
findSrcPrepare = go 0
  where
    go _ [] = Nothing
    go i (ln : rest)
      | isSrcPrepareDef ln = Just i
      | otherwise = go (i + 1) rest

isSrcPrepareDef :: Text -> Bool
isSrcPrepareDef ln =
  "src_prepare()" `T.isPrefixOf` T.filter (not . isSpace) ln

functionEnd :: [Text] -> Int -> Maybe Int
functionEnd lns start = go 0 False (drop start (zip [start ..] lns))
  where
    go _ _ [] = Nothing
    go depth seen ((i, ln) : rest) =
      let depth' = depth + T.count "{" ln - T.count "}" ln
          seen' = seen || "{" `T.isInfixOf` ln
       in if seen' && depth' <= 0
            then Just i
            else go depth' seen' rest

firstDefault :: [Text] -> Maybe Int
firstDefault = go 0
  where
    go _ [] = Nothing
    go i (ln : rest)
      | isDefaultCall ln = Just i
      | otherwise = go (i + 1) rest

isDefaultCall :: Text -> Bool
isDefaultCall ln =
  case T.words (T.stripEnd (fst (T.breakOn "#" (T.strip ln)))) of
    "default" : _ -> True
    _ -> False

isAnyHookCall :: Text -> Bool
isAnyHookCall ln =
  case T.words ln of
    call : _ -> call == gitSourcesHookCall || call == patchPinHookCall
    _ -> False

insertPreparePhase :: Text -> [Text] -> [Text]
insertPreparePhase call lns =
  let (pre, post) = break isPhaseDef lns
      block =
        [ "src_prepare() {",
          "\tdefault",
          "\t" <> call,
          "}"
        ]
      trimmed = dropWhileEnd T.null pre
   in trimmed
        <> [""]
        <> block
        <> ["" | not (null post)]
        <> post

isPhaseDef :: Text -> Bool
isPhaseDef ln =
  let compact = T.filter (not . isSpace) ln
   in "src_" `T.isPrefixOf` compact && "()" `T.isInfixOf` compact

-- | Companion @SRC_URI+=@ lines that are neither the GitHub/crates.io primary
-- source nor the assets crates tarball. List-era drops @CARGO_CRATE_URIS@;
-- empty-@CRATES@ git-crate form keeps it.
extraCargoSrcUriLines :: AssetsHost -> Text -> Bool -> [Text] -> [Text]
extraCargoSrcUriLines host pn dropCrateUris values =
  [ "SRC_URI+=\" " <> uri <> "\""
  | uri <- map T.strip values,
    not (T.null uri),
    keepCompanion host pn dropCrateUris uri
  ]

keepCompanion :: AssetsHost -> Text -> Bool -> Text -> Bool
keepCompanion host pn dropCrateUris body
  | "->" `T.isPrefixOf` T.strip body = False
  | "/archive/" `T.isInfixOf` body && "github.com/" `T.isInfixOf` body = False
  | ahRepo host `T.isInfixOf` body
      && (pn <> "-${PV}-crates.tar.xz") `T.isInfixOf` body =
      False
  | ahRepo host `T.isInfixOf` body
      && "-crates.tar.xz" `T.isInfixOf` body =
      False
  | dropCrateUris && "CARGO_CRATE_URIS" `T.isInfixOf` body = False
  | "crates.io/api/v1/crates" `T.isInfixOf` body = False
  | otherwise = True

hasCleanGithubSourceLineFor :: AssetsHost -> Text -> Either Text Bool
hasCleanGithubSourceLineFor host content = any clean <$> srcUriLines content
  where
    clean = \case
      SetLine ln -> archive ln && not ("SRC_URI=" `T.isPrefixOf` ln)
      InnerLine ln -> archive ln && "https://github.com/" `T.isPrefixOf` T.stripStart ln
      AppendLine _ -> False
    archive ln = "/archive/" `T.isInfixOf` ln && not (ahRepo host `T.isInfixOf` ln)

-- | Prefer the GitHub source archive URI (including @-> ${P}.tar.gz@ rename)
-- among the lines of @SRC_URI@.
extractGithubSourceArchiveUriFor :: AssetsHost -> Text -> Either Text (Maybe Text)
extractGithubSourceArchiveUriFor host content =
  go . concatMap (map T.strip . T.lines . assignedValue) <$> assignmentsTo "SRC_URI" content
  where
    go = \case
      [] -> Nothing
      uri : rest
        | not (isArchive uri) -> go rest
        | next : _ <- rest, "->" `T.isPrefixOf` next, not ("->" `T.isInfixOf` uri) -> Just (uri <> " " <> next)
        | otherwise -> Just uri
    isArchive uri =
      "github.com/" `T.isInfixOf` uri
        && "/archive/" `T.isInfixOf` uri
        && not (ahRepo host `T.isInfixOf` uri)
        && not ("crates.io" `T.isInfixOf` uri)

-- | Drop @GIT_CRATES@ entries for @dev-util/codex@ whose lock git package is
-- reached only through windows-only or wasm-only edges. Every other package
-- keeps a git crate that any manifest edge names, including those target
-- tables, because Cargo resolves them on Linux. Dev-dependencies are not
-- edges. A name that any non-ignored edge names stays for Codex too.
stripWindowsOnlyGitCrates :: Text -> Text -> [Text] -> Text -> Text
stripWindowsOnlyGitCrates pn lockBody tomlBodies ebuild =
  let winNames = windowsOnlyDepNames tomlBodies
      gitNames = parseGitPackageNames lockBody
      dropNames =
        [ n
        | pn == "codex",
          n <- gitNames,
          n `elem` winNames
        ]
   in if null dropNames
        then ebuild
        else filterGitCratesNames dropNames ebuild

filterGitCratesNames :: [Text] -> Text -> Text
filterGitCratesNames dropNames content =
  let lns = T.lines content
      (pre, post) = break isGitCratesStart lns
   in case post of
        [] -> content
        (first : rest0)
          | isAssocArrayStart first ->
              let (mid, rest1) = break isAssocArrayEnd rest0
               in case rest1 of
                    (closeLn : rest2) ->
                      let kept = filterGitCratesBlock dropNames (first : mid <> [closeLn])
                       in T.unlines (pre <> kept <> rest2)
                    [] -> content
          | isCompleteAssignment first ->
              T.unlines (pre <> [rewriteGitCratesLine dropNames first] <> rest0)
          | otherwise ->
              let (mid, rest1) = break lineClosesQuote rest0
               in case rest1 of
                    (closeLn : rest2) ->
                      let kept = filterGitCratesBlock dropNames (first : mid <> [closeLn])
                       in T.unlines (pre <> kept <> rest2)
                    [] -> content
  where
    isAssocArrayStart ln =
      "declare -A GIT_CRATES=" `T.isPrefixOf` T.stripStart ln
        || "GIT_CRATES=(" `T.isPrefixOf` T.stripStart ln
    isAssocArrayEnd ln = T.strip ln == ")"
    isCompleteAssignment ln =
      let s = T.strip ln
          afterEq = T.drop 1 (T.dropWhile (/= '=') s)
       in T.length afterEq >= 2 && T.head afterEq == '"' && T.count "\"" afterEq >= 2
    lineClosesQuote ln =
      let t = T.stripEnd ln
       in not (T.null t) && T.last t == '"'

isGitCratesStart :: Text -> Bool
isGitCratesStart ln =
  let s = T.stripStart ln
   in "GIT_CRATES=" `T.isPrefixOf` s || "declare -A GIT_CRATES=" `T.isPrefixOf` s

-- | Inspect the assignment as text, before Bash can collapse repeated keys.
gitCratesConflict :: PackageKey -> Text -> Text -> Maybe Text
gitCratesConflict key pv = gitLiteralConflict key pv . gitCratesEntries

gitCratesEntries :: Text -> [(Text, GitCheckout)]
gitCratesEntries body =
  case dropWhile (not . isGitCratesStart) (T.lines body) of
    [] -> []
    first : rest ->
      let rhs = T.strip (T.drop 1 (T.dropWhile (/= '=') first))
          assignment = T.unlines (rhs : rest)
       in case T.uncons assignment of
            Just ('(', rows) -> arrayEntries rows
            Just (quote, rows)
              | quote == '"' || quote == '\'' ->
                  Maybe.mapMaybe stringEntry (T.words (T.takeWhile (/= quote) rows))
            _ -> []
  where
    arrayEntries input =
      case T.uncons (T.stripStart input) of
        Nothing -> []
        Just (')', _) -> []
        Just ('#', rest) -> arrayEntries (T.dropWhile (/= '\n') rest)
        Just ('[', rest) ->
          let (name, suffix) = T.breakOn "]" rest
           in case T.stripPrefix "=" (T.stripStart (T.drop 1 suffix)) of
                Nothing -> []
                Just value ->
                  let (raw, remaining) = arrayValue (T.stripStart value)
                      entries = arrayEntries remaining
                   in case checkout (unquote name) (T.splitOn ";" raw) of
                        Nothing -> entries
                        Just entry -> entry : entries
        _ -> []
    arrayValue input =
      case T.uncons input of
        Just (quote, rest)
          | quote == '"' || quote == '\'' ->
              let (value, suffix) = T.break (== quote) rest
               in (value, T.drop 1 suffix)
        _ -> T.break (\c -> c == ')' || isSpace c) input
    stringEntry token = case T.splitOn ";" token of
      name : values -> checkout name values
      [] -> Nothing
    checkout name [url, rev] = Just (name, GitCheckout url rev "")
    checkout name [url, rev, path] = Just (name, GitCheckout url rev path)
    checkout _ _ = Nothing
    unquote = T.dropAround (\c -> c == '"' || c == '\'')

rewriteGitCratesLine :: [Text] -> Text -> Text
rewriteGitCratesLine dropNames ln =
  T.unlines (filterGitCratesBlock dropNames [ln])

filterGitCratesBlock :: [Text] -> [Text] -> [Text]
filterGitCratesBlock dropNames block =
  [ ln
  | ln <- block,
    let stripped = T.strip ln
     in not (any (`gitCratesEntryName` stripped) dropNames)
  ]

gitCratesEntryName :: Text -> Text -> Bool
gitCratesEntryName name ln =
  let t = T.dropWhile (\c -> c == '\t' || c == ' ') ln
   in (name <> ";") `T.isPrefixOf` t
        || ("[" <> name <> "]=") `T.isPrefixOf` t
        || ("[" <> name <> "] =") `T.isPrefixOf` t

-- | Write @RUSTY_V8_VER@ and rusty-v8 SRC_URI tag from the lock pin.
-- When clang/rust-toolchain names are @Just@, rewrite those assignments too.
ensureCodexV8Overlay :: Text -> Maybe Text -> Maybe Text -> Text -> Either Text Text
ensureCodexV8Overlay = ensureCodexV8OverlayFor defaultAssetsHost

ensureCodexV8OverlayFor ::
  AssetsHost -> Text -> Maybe Text -> Maybe Text -> Text -> Either Text Text
ensureCodexV8OverlayFor host ver mClang mRust content =
  ensurePin "RUSTY_V8_VER" ver content
    >>= maybe Right (ensurePin "CLANG_DIST") mClang . rewriteRustyV8AssetsTagFor host
    >>= maybe Right (ensurePin "RUST_TC_DIST") mRust
  where
    ensurePin var = ensureVariable var ["RUSTY_V8_VER", "RUST_MIN_VER"]

-- | Keep rusty-v8 download tags on @${RUSTY_V8_VER}@ (never @{pn}-${PV}@).
rewriteRustyV8AssetsTagFor :: AssetsHost -> Text -> Text
rewriteRustyV8AssetsTagFor host content =
  case T.splitOn rustyMarker content of
    [] -> content
    prefix : rest -> T.intercalate rustyMarker (prefix : map fixSeg rest)
  where
    rustyMarker = assetsDownloadMarker host <> "rusty-v8-"
    fixSeg seg =
      let newTag = "${RUSTY_V8_VER}"
       in case T.uncons (snd (T.breakOn "/" seg)) of
            Just ('/', afterSlash) ->
              let (filePart, rest1) =
                    T.break (\c -> c == ' ' || c == '"' || c == '\n') afterSlash
                  newFile =
                    if "rusty-v8-" `T.isPrefixOf` filePart
                      then "rusty-v8-${RUSTY_V8_VER}-with-submodules.tar.xz"
                      else filePart
               in newTag <> "/" <> newFile <> rest1
            _ -> newTag <> snd (T.breakOn "/" seg)

-- | BDEPEND adequacy vs optional known go.mod language version.
bdependNeedsFix :: Maybe Text -> Text -> Either Text Bool
bdependNeedsFix (Just ver) content = not <$> goBdependMatches ver content
bdependNeedsFix Nothing content = not <$> ebuildHasDevLangGoBdepend content

-- | Portage atom for a go.mod language version (e.g. @"1.26.5"@).
goBdependAtom :: Text -> Text
goBdependAtom goVer = ">=dev-lang/go-" <> goVer <> ":="

-- | Portage atom for engines.node minimum with npm USE.
nodejsBdependAtom :: Text -> Text
nodejsBdependAtom ver = ">=net-libs/nodejs-" <> ver <> "[npm]"

-- | Floor consumer atom: @>=dev-lang/bun-bin-\<min\>:0@.
bunFloorBdependAtom :: Text -> Text
bunFloorBdependAtom ver = ">=dev-lang/bun-bin-" <> ver <> ":0"

-- | Compile-pin atom: @~dev-lang/bun-bin-\<exact\>@ (this PV, any revision).
bunCompilePinBdependAtom :: Text -> Text
bunCompilePinBdependAtom ver = "~dev-lang/bun-bin-" <> ver

-- | BDEPEND atom for a Bun package key at the given version (min or exact).
bunBdependAtomFor :: PackageKey -> Text -> Text
bunBdependAtomFor key ver
  | isBunCompilePinPackage key = bunCompilePinBdependAtom ver
  | otherwise = bunFloorBdependAtom ver

-- | Version token from a bun-bin BDEPEND atom (@>=…:0@, @=…@, or @~…@).
bunAtomVersion :: Text -> Maybe Text
bunAtomVersion raw =
  let t0 = T.dropWhile (\c -> c == '>' || c == '=' || c == '<' || c == '~') (T.strip raw)
      rest = T.drop (T.length ("dev-lang/bun-bin-" :: Text)) t0
      ver = T.takeWhile (\c -> isDigit c || c == '.') rest
   in if T.null ver then Nothing else Just ver

-- | Portage atom for SBCL floor with subslot and source USE (seed template form).
sbclBdependAtom :: Text -> Text
sbclBdependAtom ver = ">=dev-lisp/sbcl-" <> ver <> ":=[source]"

-- | True when a dependency variable has a @dev-lang/go@ atom.
ebuildHasDevLangGoBdepend :: Text -> Either Text Bool
ebuildHasDevLangGoBdepend = dependsOn "dev-lang/go"

-- | True when a dependency variable has the required go atom.
goBdependMatches :: Text -> Text -> Either Text Bool
goBdependMatches = dependencyAligned . goBdependAtom

nodejsBdependMatches :: Text -> Text -> Either Text Bool
nodejsBdependMatches = dependencyAligned . nodejsBdependAtom

sbclBdependMatches :: Text -> Text -> Either Text Bool
sbclBdependMatches = dependencyAligned . sbclBdependAtom

-- | Ensure the ebuild depends on @>=dev-lang/go-<ver>:=@.
ensureGoBdepend :: Text -> Text -> Either Text Text
ensureGoBdepend = ensureRuntimeAtom "go" goBdependAtom

-- | Ensure @>=net-libs/nodejs-<ver>[npm]@.
ensureNodejsBdepend :: Text -> Text -> Either Text Text
ensureNodejsBdepend = ensureRuntimeAtom "nodejs" nodejsBdependAtom

-- | Ensure floor @>=dev-lang/bun-bin-\<ver\>:0@.
ensureBunBdepend :: Text -> Text -> Either Text Text
ensureBunBdepend = ensureRuntimeAtom "bun-bin" bunFloorBdependAtom

-- | Ensure the packaging-mode bun-bin atom for @key@.
ensureBunBdependFor :: PackageKey -> Text -> Text -> Either Text Text
ensureBunBdependFor key = ensureRuntimeAtom "bun-bin" (bunBdependAtomFor key)

-- | Ensure @>=dev-lisp/sbcl-<floor>:=[source]@.
ensureSbclAtom :: Text -> Text -> Either Text Text
ensureSbclAtom = ensureRuntimeAtom "sbcl" sbclBdependAtom

-- | Align the atoms of a runtime package, or add one to @BDEPEND@.
ensureRuntimeAtom :: Text -> (Text -> Text) -> Text -> Text -> Either Text Text
ensureRuntimeAtom label atomFor ver content
  | T.null (T.strip ver) = Left ("empty " <> label <> " version for BDEPEND")
  | not (all (\p -> not (T.null p) && T.all isDigit p) (T.splitOn "." ver)) =
      Left ("invalid " <> label <> " version for BDEPEND: " <> ver)
  | otherwise = alignDependency (atomFor ver) content

-- | First @cd@ target in @src_compile@, with @${S}/@ stripped.
-- Comment lines are ignored. Does not rewrite the ebuild.
parseSrcCompileCd :: Text -> Maybe Text
parseSrcCompileCd content = do
  body <- ebuildFunctionBody "src_compile" content
  cdLine <-
    firstJust
      [ T.strip code
      | ln <- T.lines body,
        let stripped = T.strip ln,
        not (T.null stripped),
        not ("#" `T.isPrefixOf` stripped),
        let code = T.takeWhile (/= '#') stripped,
        "cd " `T.isPrefixOf` T.strip code || T.strip code == "cd"
      ]
  let afterCd = T.strip (T.drop 2 (T.strip cdLine))
      token = T.takeWhile (\c -> c /= ' ' && c /= ';' && c /= '&' && c /= '|') afterCd
      unquoted = T.dropAround (\c -> c == '"' || c == '\'') token
      strippedS = fromMaybe unquoted (T.stripPrefix "${S}/" unquoted <|> T.stripPrefix "$S/" unquoted)
  if T.null strippedS then Nothing else Just strippedS
  where
    firstJust [] = Nothing
    firstJust (x : xs)
      | T.null x = firstJust xs
      | otherwise = Just x

-- | Rewrite versioned @bun-\<X.Y.Z\>@ and unversioned command @bun@ in
-- @src_compile@ / @src_test@ to @bun-\<exact\>. Comment text is left unchanged.
rewriteBunExactInvocations :: Text -> Text -> Text
rewriteBunExactInvocations exact content
  | T.null (T.strip exact) = content
  | otherwise =
      mapEbuildFunctionBody "src_compile" rewritePhase $
        mapEbuildFunctionBody "src_test" rewritePhase content
  where
    rewritePhase =
      T.intercalate "\n" . map (rewritePhaseLine exact) . T.splitOn "\n"

rewritePhaseLine :: Text -> Text -> Text
rewritePhaseLine exact ln =
  let stripped = T.dropWhile (\c -> c == ' ' || c == '\t') ln
   in if "#" `T.isPrefixOf` stripped
        then ln
        else
          let (code, hashAndComment) = T.break (== '#') ln
           in rewriteBunCommandTokens exact code <> hashAndComment

-- | A @bun@ after a hyphen is an option such as @--bun@, not a command.
rewriteBunCommandTokens :: Text -> Text -> Text
rewriteBunCommandTokens exact = go
  where
    needle = "bun" :: Text
    go t =
      case T.breakOn needle t of
        (before, rest)
          | T.null rest -> t
          | otherwise ->
              let after = T.drop (T.length needle) rest
                  leftOk = case T.unsnoc before of
                    Nothing -> True
                    Just (_, c) -> not (isIdentChar c || c == '-')
               in if not leftOk
                    then before <> needle <> go after
                    else case parseAfterBun after of
                      (Versioned leftover) ->
                        before <> "bun-" <> exact <> go leftover
                      Bare leftover ->
                        before <> "bun-" <> exact <> go leftover
                      Skip ->
                        before <> needle <> go after

data AfterBun
  = Versioned Text
  | Bare Text
  | Skip

parseAfterBun :: Text -> AfterBun
parseAfterBun rest =
  case T.uncons rest of
    Just ('-', more) ->
      case T.uncons more of
        Just (c, _)
          | isDigit c ->
              let (ver, leftover) = T.span (\x -> isDigit x || x == '.') more
               in if T.null ver then Skip else Versioned leftover
        _ -> Skip
    Just (c, _)
      | isIdentChar c || c == '.' -> Skip
    _ -> Bare rest

isIdentChar :: Char -> Bool
isIdentChar c = isAlphaNum c || c == '_'

ebuildFunctionBody :: Text -> Text -> Maybe Text
ebuildFunctionBody name content =
  case T.breakOn (name <> "()") content of
    (_, rest)
      | T.null rest -> Nothing
      | otherwise ->
          let afterSig = T.drop (T.length name + 2) rest
              afterWs = T.dropWhile (`elem` [' ', '\t', '\n', '\r']) afterSig
           in case T.uncons afterWs of
                Just ('{', bodyAndRest) -> fst <$> splitMatchingBrace bodyAndRest
                _ -> Nothing

mapEbuildFunctionBody :: Text -> (Text -> Text) -> Text -> Text
mapEbuildFunctionBody name f content =
  case T.breakOn (name <> "()") content of
    (before, rest)
      | T.null rest -> content
      | otherwise ->
          let sig = name <> "()"
              afterSig = T.drop (T.length sig) rest
              (ws, afterWs) =
                T.span (`elem` [' ', '\t', '\n', '\r']) afterSig
           in case T.uncons afterWs of
                Just ('{', bodyAndRest) ->
                  case splitMatchingBrace bodyAndRest of
                    Just (body, after) ->
                      before <> sig <> ws <> "{" <> f body <> "}" <> after
                    Nothing -> content
                _ -> content

splitMatchingBrace :: Text -> Maybe (Text, Text)
splitMatchingBrace = go (1 :: Int) []
  where
    go n acc rest
      | n == 0 = Just (T.concat (reverse acc), rest)
      | T.null rest = Nothing
      | otherwise =
          case T.uncons rest of
            Nothing -> Nothing
            Just ('{', xs) -> go (n + 1) (T.singleton '{' : acc) xs
            Just ('}', xs)
              | n == 1 -> Just (T.concat (reverse acc), xs)
              | otherwise -> go (n - 1) (T.singleton '}' : acc) xs
            Just (c, xs) ->
              let (chunk, more) = T.break (\x -> x == '{' || x == '}') xs
               in go n (T.cons c chunk : acc) more

-- | @PYTHON_COMPAT@ token for a major.minor slot (@3.14@ → @python3_14@).
pythonCompatToken :: Text -> Maybe Text
pythonCompatToken slot =
  case T.splitOn "." slot of
    [maj, mn]
      | not (T.null maj),
        not (T.null mn),
        T.all isDigit maj,
        T.all isDigit mn ->
          Just ("python" <> maj <> "_" <> mn)
    _ -> Nothing

-- | Rewrite the slot of the @dev-lang/python@ atoms, the two-part
-- @PYTHON_COMPAT@ token, and @/usr/bin/python<major>.<minor>@. @python3_14t@
-- stays. The rest of @src_install@ stays.
ensurePythonSlot :: Text -> Text -> Either Text Text
ensurePythonSlot slot content =
  case pythonCompatToken slot of
    Nothing -> Right content
    Just token ->
      rewritePythonBinPath slot . rewritePythonCompatToken token
        <$> alignDependencySlot "dev-lang/python" slot content

-- | Point each @/usr/bin/python<major>.<minor>@ at @slot@.
rewritePythonBinPath :: Text -> Text -> Text
rewritePythonBinPath slot = go
  where
    marker = "/usr/bin/python"
    go t =
      case T.breakOn marker t of
        (before, rest)
          | T.null rest -> t
          | otherwise ->
              let after = T.drop (T.length marker) rest
                  (ver, more) = T.span (\c -> c == '.' || isDigit c) after
               in case T.splitOn "." ver of
                    [maj, mn]
                      | not (T.null maj),
                        not (T.null mn),
                        T.all isDigit maj,
                        T.all isDigit mn ->
                          before <> marker <> slot <> go more
                    _ -> before <> marker <> ver <> go more

rewritePythonCompatToken :: Text -> Text -> Text
rewritePythonCompatToken token = go
  where
    go t
      | T.null t = t
      | otherwise =
          let (pre, rest) = T.span (not . isTokChar) t
              (tok, more) = T.span isTokChar rest
              replaced = if isPyCompatToken tok then token else tok
           in pre <> replaced <> go more
    isTokChar c = isAlphaNum c || c == '_'

isPyCompatToken :: Text -> Bool
isPyCompatToken tok =
  case T.stripPrefix "python" tok of
    Nothing -> False
    Just rest ->
      case T.breakOn "_" rest of
        (maj, mn0) ->
          case T.uncons mn0 of
            Just ('_', mn) ->
              not (T.null maj)
                && T.all isDigit maj
                && not (T.null mn)
                && T.all isDigit mn
            _ -> False

-- | A GitHub tag archive that an ebuild downloads.
data TagArchive = TagArchive
  { taTag :: Text,
    -- | Name in @DISTDIR@ and the Manifest.
    taDistfile :: FilePath
  }
  deriving (Eq, Show)

-- | The GitHub tag archive among an ebuild's downloads, with @${PV}@,
-- @${PN}@ and @${P}@ expanded for the given package name and bare PV.
ebuildTagArchive :: Text -> Text -> Text -> Maybe TagArchive
ebuildTagArchive pn pv content = go (concatMap urlWords (T.lines content))
  where
    urlWords ln
      | "#" `T.isPrefixOf` T.stripStart ln = []
      | otherwise = T.words (T.map (\c -> if c == '"' then ' ' else c) (expand ln))
    expand = T.replace "${PV}" pv . T.replace "${PN}" pn . T.replace "${P}" (pn <> "-" <> pv)
    go [] = Nothing
    go (url : rest) =
      case tagOf url of
        Nothing -> go rest
        Just tag ->
          Just
            TagArchive
              { taTag = tag,
                taDistfile = T.unpack $ case rest of
                  "->" : name : _ -> name
                  _ -> T.takeWhileEnd (/= '/') url
              }
    tagOf url = do
      afterHost <- T.stripPrefix "https://github.com/" url
      let (_, marked) = T.breakOn archiveTagMarker afterHost
      T.stripPrefix archiveTagMarker marked >>= T.stripSuffix ".tar.gz"

archiveTagMarker :: Text
archiveTagMarker = "/archive/refs/tags/"

upstreamCommitMarker :: Text
upstreamCommitMarker = "# Upstream commit: "

-- | The commit an ebuild records for its upstream tag archive.
ebuildUpstreamCommit :: Text -> Maybe Text
ebuildUpstreamCommit content =
  Maybe.listToMaybe
    [ commit
    | ln <- T.lines content,
      Just commit <- [T.strip <$> T.stripPrefix upstreamCommitMarker ln],
      isGitCommit commit
    ]

-- | Record @commit@ on one line directly above @SRC_URI=@, replacing any
-- earlier record. 'Nothing' only removes the record.
setUpstreamCommit :: Maybe Text -> Text -> Either Text Text
setUpstreamCommit mCommit content =
  case mCommit of
    Nothing -> Right unrecorded
    Just commit -> maybe content (record commit) <$> firstAssignment "SRC_URI" unrecorded
  where
    record commit uri = insertAbove uri [upstreamCommitMarker <> commit] unrecorded
    lns = T.lines content
    kept = filter (not . (T.stripEnd upstreamCommitMarker `T.isPrefixOf`)) lns
    unrecorded
      | length kept == length lns = content
      | otherwise = T.unlines kept

-- | Point the first GitHub @archive/refs/tags/<old>.tar.gz@ at @tag@.
ensureUvArchiveTag :: Text -> Text -> Text
ensureUvArchiveTag tag content =
  let marker = "archive/refs/tags/"
   in case T.breakOn marker content of
        (before, rest)
          | T.null rest -> content
          | otherwise ->
              let after = T.drop (T.length marker) rest
                  (_old, tail') = T.breakOn ".tar.gz" after
               in if T.null tail'
                    then content
                    else before <> marker <> tag <> tail'

-- | True when KEYWORDS tokens match exactly (order-insensitive multiset).
keywordsMatch :: [Text] -> Text -> Either Text Bool
keywordsMatch expected content = do
  actual <- ebuildKeywords content
  pure $
    length expected == length actual
      && all (`elem` actual) expected
      && all (`elem` expected) actual
