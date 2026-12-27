{-# LANGUAGE OverloadedStrings #-}

module Update.Runtime.Ceilings
  ( Arch,
    KeywordTier (..),
    CeilingLane (..),
    ArchCeilings (..),
    RuntimeCeilings (..),
    RuntimeEbuildMeta (..),
    goPackageDir,
    goBinPackageDir,
    nodejsPackageDir,
    nodejsBinPackageDir,
    bunBinPackageDir,
    qlotPackageDir,
    nodeGypPackageDir,
    normalizeArchToken,
    keywordsHasBare,
    keywordsHasTildeOrBare,
    isLiveRuntimeVersion,
    parseRuntimeEbuildMeta,
    Skipping,
    readGentooEbuilds,
    discoverArches,
    runtimeOrder,
    discoverRustProviders,
    computeCeilings,
    emptyCeilings,
    ceilingFor,
    allCeilingLanes,
    discoverRuntimeCeilingsInDir,
    discoverRuntimeMetasInDir,
    discoverBunBinMetas,
    discoverQlotMetas,
    discoverNodeGypMetas,
    discoverGoCeilingsWith,
    discoverNodejsCeilingsWith,
    discoverBunBinCeilings,
    discoverRustUnionCeilingsWith,
    discoverSbclCeilingsWith,
    mergeCeilingsMax,
    goRuntimeAtom,
    nodejsRuntimeAtom,
    bunBinRuntimeAtom,
    rustUnionRuntimeAtom,
    sbclRuntimeAtom,
    rustPackageDir,
    rustBinPackageDir,
    sbclPackageDir,
    sbclBinPackageDir,
    pythonPackageDir,
    uvPackageDir,
    uvBinPackageDir,
    pdmPackageDir,
  )
where

import Data.Bifunctor (bimap, first)
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.Containers.ListUtils (nubOrd)
import Data.Either (partitionEithers)
import Data.List (sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, maybeToList)
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Discovery (parseEbuildFileName)
import Overlay.Version (EbuildVersion (..), comparePV, parseEbuildVersion)
import System.Directory (doesDirectoryExist, listDirectory)
import System.FilePath (takeFileName, (</>))
import Update.EbuildText (ebuildKeywords, inEbuild, parseEbuildSlot)
import Update.OverlayTree
  ( InTree,
    listEbuildNames,
    readEbuildEither,
    readGentooEbuild,
    tryEbuild,
    tryReason,
  )

-- | Architecture token without leading @~@ (e.g. @"amd64"@, @"loong"@).
type Arch = Text

-- | Plain (stable) vs tilde (~) keyword tier.
data KeywordTier = Plain | Tilde
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | One runtime ceiling lane: arch × tier.
data CeilingLane = CeilingLane
  { clArch :: Arch,
    clTier :: KeywordTier
  }
  deriving (Eq, Ord, Show)

-- | Plain and tilde ceilings for one arch.
data ArchCeilings = ArchCeilings
  { acPlain :: Maybe EbuildVersion,
    acTilde :: Maybe EbuildVersion
  }
  deriving (Eq, Show)

-- | Runtime ceilings discovered from a runtime package's KEYWORDS (all arches).
data RuntimeCeilings = RuntimeCeilings
  { -- | Runtime package atom for labels, e.g. @"dev-lang/go"@.
    rcAtom :: Text,
    -- | Per-arch plain/tilde ceilings.
    rcByArch :: Map Arch ArchCeilings
  }
  deriving (Eq, Show)

goRuntimeAtom :: Text
goRuntimeAtom = "dev-lang/go"

nodejsRuntimeAtom :: Text
nodejsRuntimeAtom = "net-libs/nodejs"

bunBinRuntimeAtom :: Text
bunBinRuntimeAtom = "dev-lang/bun-bin"

-- | Fixed union id for cargo lane labels (rust || rust-bin).
rustUnionRuntimeAtom :: Text
rustUnionRuntimeAtom = "dev-lang/rust|rust-bin"

sbclRuntimeAtom :: Text
sbclRuntimeAtom = "dev-lisp/sbcl"

emptyCeilings :: Text -> RuntimeCeilings
emptyCeilings atom = RuntimeCeilings {rcAtom = atom, rcByArch = Map.empty}

ceilingFor :: RuntimeCeilings -> CeilingLane -> Maybe EbuildVersion
ceilingFor c (CeilingLane arch tier) =
  case Map.lookup arch (rcByArch c) of
    Nothing -> Nothing
    Just ac -> case tier of
      Plain -> acPlain ac
      Tilde -> acTilde ac

-- | All lanes that have a defined ceiling (non-Nothing).
allCeilingLanes :: RuntimeCeilings -> [CeilingLane]
allCeilingLanes c =
  concatMap lanesFor (Map.toAscList (rcByArch c))
  where
    lanesFor (arch, ac) =
      [CeilingLane arch Plain | Just _ <- [acPlain ac]]
        <> [CeilingLane arch Tilde | Just _ <- [acTilde ac]]

-- | Parsed non-live runtime ebuild metadata.
data RuntimeEbuildMeta = RuntimeEbuildMeta
  { remPV :: EbuildVersion,
    remKeywords :: [Text]
  }
  deriving (Eq, Show)

goPackageDir :: FilePath -> FilePath
goPackageDir gentooRoot = gentooRoot </> "dev-lang" </> "go"

goBinPackageDir :: FilePath -> FilePath
goBinPackageDir gentooRoot = gentooRoot </> "dev-lang" </> "go-bin"

nodejsPackageDir :: FilePath -> FilePath
nodejsPackageDir gentooRoot = gentooRoot </> "net-libs" </> "nodejs"

nodejsBinPackageDir :: FilePath -> FilePath
nodejsBinPackageDir gentooRoot = gentooRoot </> "net-libs" </> "nodejs-bin"

bunBinPackageDir :: FilePath -> FilePath
bunBinPackageDir overlayRoot = overlayRoot </> "dev-lang" </> "bun-bin"

qlotPackageDir :: FilePath -> FilePath
qlotPackageDir overlayRoot = overlayRoot </> "dev-lisp" </> "qlot"

nodeGypPackageDir :: FilePath -> FilePath
nodeGypPackageDir overlayRoot = overlayRoot </> "dev-build" </> "node-gyp"

rustPackageDir :: FilePath -> FilePath
rustPackageDir gentooRoot = gentooRoot </> "dev-lang" </> "rust"

rustBinPackageDir :: FilePath -> FilePath
rustBinPackageDir gentooRoot = gentooRoot </> "dev-lang" </> "rust-bin"

sbclPackageDir :: FilePath -> FilePath
sbclPackageDir gentooRoot = gentooRoot </> "dev-lisp" </> "sbcl"

sbclBinPackageDir :: FilePath -> FilePath
sbclBinPackageDir gentooRoot = gentooRoot </> "dev-lisp" </> "sbcl-bin"

pythonPackageDir :: FilePath -> FilePath
pythonPackageDir gentooRoot = gentooRoot </> "dev-lang" </> "python"

uvPackageDir :: FilePath -> FilePath
uvPackageDir gentooRoot = gentooRoot </> "dev-python" </> "uv"

uvBinPackageDir :: FilePath -> FilePath
uvBinPackageDir gentooRoot = gentooRoot </> "dev-python" </> "uv-bin"

pdmPackageDir :: FilePath -> FilePath
pdmPackageDir gentooRoot = gentooRoot </> "dev-python" </> "pdm"

-- | True when KEYWORDS contain the bare arch token (exact word, not @~arch@).
keywordsHasBare :: Arch -> [Text] -> Bool
keywordsHasBare arch toks = arch `elem` toks

-- | True when KEYWORDS contain @~arch@ or bare @arch@.
keywordsHasTildeOrBare :: Arch -> [Text] -> Bool
keywordsHasTildeOrBare arch toks =
  let tilde = "~" <> arch
   in arch `elem` toks || tilde `elem` toks

-- | Live / unversioned ebuilds are ignored for ceilings.
isLiveRuntimeVersion :: EbuildVersion -> Bool
isLiveRuntimeVersion (Numeric [n] _) = n == 9999 || n == 99999999
isLiveRuntimeVersion Numeric {} = False
isLiveRuntimeVersion (Raw t) =
  T.strip t == "9999" || "9999" `T.isPrefixOf` t

-- | Discover arch names from KEYWORDS (strip @~@; ignore @-*@).
discoverArches :: [RuntimeEbuildMeta] -> [Arch]
discoverArches metas =
  sort $
    nubOrd
      [ arch
      | m <- metas,
        tok <- remKeywords m,
        Just arch <- [normalizeArchToken tok]
      ]

normalizeArchToken :: Text -> Maybe Arch
normalizeArchToken tok
  | tok == "-*" = Nothing
  | tok == "*" = Nothing
  | tok == "#" = Nothing
  | "-" `T.isPrefixOf` tok = Nothing
  | "~" `T.isPrefixOf` tok =
      let arch = T.drop 1 tok
       in validArchName arch
  | otherwise = validArchName tok

-- | Gentoo arch token: letters, digits, @-@, @_@ only (reject @#@, quotes, etc.).
validArchName :: Text -> Maybe Arch
validArchName a
  | T.null a = Nothing
  | T.all isArchChar a = Just a
  | otherwise = Nothing
  where
    isArchChar c =
      isAsciiLower c
        || isAsciiUpper c
        || isDigit c
        || c == '-'
        || c == '_'

-- | PV and KEYWORDS of a runtime ebuild. 'Nothing' for a live one.
parseRuntimeEbuildMeta :: FilePath -> Text -> Either Text (Maybe RuntimeEbuildMeta)
parseRuntimeEbuildMeta path content =
  case parseEbuildFileName (takeFileName path) of
    Just (_pn, verStr)
      | pv <- parseEbuildVersion (T.pack verStr),
        not (isLiveRuntimeVersion pv) ->
          bimap (inEbuild path) (Just . RuntimeEbuildMeta pv) (ebuildKeywords content)
    _ -> Right Nothing

-- | Compute ceilings from already-parsed runtime ebuild metadata.
computeCeilings :: Text -> [RuntimeEbuildMeta] -> RuntimeCeilings
computeCeilings atom metas =
  let arches = discoverArches metas
      byArch =
        Map.fromList
          [ (arch, ceilingsForArch arch metas)
          | arch <- arches
          ]
   in RuntimeCeilings {rcAtom = atom, rcByArch = byArch}

ceilingsForArch :: Arch -> [RuntimeEbuildMeta] -> ArchCeilings
ceilingsForArch arch metas =
  ArchCeilings
    { acPlain = maxPV [remPV m | m <- metas, keywordsHasBare arch (remKeywords m)],
      acTilde = maxPV [remPV m | m <- metas, keywordsHasTildeOrBare arch (remKeywords m)]
    }

runtimeOrder :: EbuildVersion -> EbuildVersion -> Ordering
runtimeOrder a b = case comparePV a b of
  Just EQ -> compare (revision a) (revision b)
  Just o -> o
  Nothing -> compare a b
  where
    revision (Numeric _ (Just r)) = r
    revision _ = 0

-- Structural Ord puts Raw after Numeric. An unparsed old patch release
-- (e.g. rust-1.92.0_p1-r1) must not displace a comparable ceiling.
higherCeiling :: EbuildVersion -> EbuildVersion -> EbuildVersion
higherCeiling (Raw _) b@Numeric {} = b
higherCeiling a@Numeric {} (Raw _) = a
higherCeiling a b = if runtimeOrder a b == LT then b else a

maxPV :: [EbuildVersion] -> Maybe EbuildVersion
maxPV [] = Nothing
maxPV (x : xs) = Just (foldl' higherCeiling x xs)

-- | What was found in the managed Gentoo tree, after an error for each ebuild
-- that was left out because the file or an assignment in it cannot be read.
type Skipping a = ([Text], a)

-- | Scan a package directory of @*.ebuild@ files for parsed non-live metadata.
discoverRuntimeMetasInDir ::
  FilePath ->
  -- | Optional filename prefix filter (e.g. @"go-"@); Nothing = all ebuilds.
  Maybe Text ->
  IO (Either Text (Skipping [RuntimeEbuildMeta]))
discoverRuntimeMetasInDir pkgDir mPrefix =
  fmap (fmap catMaybes) <$> readGentooEbuilds pkgDir mPrefix parseRuntimeEbuildMeta

-- | Read the ebuilds of a Gentoo package, and leave out those that the
-- function cannot read.
readGentooEbuilds ::
  FilePath ->
  Maybe Text ->
  (FilePath -> Text -> Either Text a) ->
  IO (Either Text (Skipping [a]))
readGentooEbuilds pkgDir mPrefix parse = do
  exists <- doesDirectoryExist pkgDir
  if not exists
    then pure (Left ("directory not found: " <> T.pack pkgDir))
    else
      tryReason pkgDir (listDirectory pkgDir) >>= \case
        Left reason -> pure (Left ("cannot list directory " <> T.pack pkgDir <> ": " <> reason))
        Right names -> Right . partitionEithers <$> mapM readOne (filter wanted names)
  where
    wanted n =
      ".ebuild" `T.isSuffixOf` T.pack n
        && maybe True (`T.isPrefixOf` T.pack n) mPrefix
    readOne name = do
      let path = pkgDir </> name
      body <- readGentooEbuild path
      pure (first (inEbuild path) body >>= parse path)

-- | Overlay bun-bin non-live @SLOT=0@ ebuild metadata (pin slots are ignored).
discoverBunBinMetas :: InTree -> FilePath -> IO (Either Text [RuntimeEbuildMeta])
discoverBunBinMetas tree overlayRoot =
  readOverlayMetas
    tree
    (bunBinPackageDir overlayRoot)
    (Just "bun-bin-")
    (Just (fmap (== "0") . parseEbuildSlot))

-- | Overlay qlot non-live ebuild metadata.
discoverQlotMetas :: InTree -> FilePath -> IO (Either Text [RuntimeEbuildMeta])
discoverQlotMetas tree overlayRoot =
  readOverlayMetas tree (qlotPackageDir overlayRoot) (Just "qlot-") Nothing

-- | Overlay node-gyp non-live ebuild metadata.
discoverNodeGypMetas :: InTree -> FilePath -> IO (Either Text [RuntimeEbuildMeta])
discoverNodeGypMetas tree overlayRoot =
  readOverlayMetas tree (nodeGypPackageDir overlayRoot) (Just "node-gyp-") Nothing

readOverlayMetas ::
  InTree ->
  FilePath ->
  Maybe Text ->
  Maybe (Text -> Either Text Bool) ->
  IO (Either Text [RuntimeEbuildMeta])
readOverlayMetas tree pkgDir mPrefix mPred = do
  exists <- doesDirectoryExist pkgDir
  if not exists
    then pure $ Left ("directory not found: " <> T.pack pkgDir)
    else do
      eNames <- tryEbuild pkgDir (listEbuildNames tree pkgDir)
      case eNames of
        Left err -> pure (Left err)
        Right names -> do
          let ebuildNames =
                [ n
                | n <- names,
                  ".ebuild" `T.isSuffixOf` T.pack n,
                  case mPrefix of
                    Nothing -> True
                    Just p -> p `T.isPrefixOf` T.pack n
                ]
          foldOverlayMetas tree pkgDir mPred [] ebuildNames

foldOverlayMetas ::
  InTree ->
  FilePath ->
  Maybe (Text -> Either Text Bool) ->
  [RuntimeEbuildMeta] ->
  [FilePath] ->
  IO (Either Text [RuntimeEbuildMeta])
foldOverlayMetas _ _ _ acc [] = pure (Right (reverse acc))
foldOverlayMetas tree pkgDir mPred acc (name : rest) = do
  let path = pkgDir </> name
  eContent <- readEbuildEither tree path
  case eContent of
    Left err -> pure (Left err)
    Right content ->
      case wantedMeta path content of
        Left err -> pure (Left err)
        Right mMeta -> foldOverlayMetas tree pkgDir mPred (maybeToList mMeta <> acc) rest
  where
    wantedMeta path content = do
      ok <- maybe (Right True) (first (inEbuild path) . ($ content)) mPred
      if ok then parseRuntimeEbuildMeta path content else Right Nothing

-- | Scan a package directory of @*.ebuild@ files for ceilings.
discoverRuntimeCeilingsInDir ::
  Text ->
  FilePath ->
  -- | Optional filename prefix filter (e.g. @"go-"@); Nothing = all ebuilds.
  Maybe Text ->
  IO (Either Text (Skipping RuntimeCeilings))
discoverRuntimeCeilingsInDir atom pkgDir mPrefix =
  bimap ((atom <> " ") <>) (fmap (computeCeilings atom)) <$> discoverRuntimeMetasInDir pkgDir mPrefix

-- | Discover Go ceilings from the managed tree root; scans @dev-lang/go@.
discoverGoCeilingsWith :: FilePath -> IO (Either Text (Skipping RuntimeCeilings))
discoverGoCeilingsWith gentooRoot =
  discoverRuntimeCeilingsInDir goRuntimeAtom (goPackageDir gentooRoot) (Just "go-")

-- | Discover nodejs ceilings from gentoo @net-libs/nodejs@.
discoverNodejsCeilingsWith :: FilePath -> IO (Either Text (Skipping RuntimeCeilings))
discoverNodejsCeilingsWith gentooRoot =
  discoverRuntimeCeilingsInDir
    nodejsRuntimeAtom
    (nodejsPackageDir gentooRoot)
    (Just "nodejs-")

-- | Discover bun-bin ceilings from the overlay package directory.
discoverBunBinCeilings :: InTree -> FilePath -> IO (Either Text RuntimeCeilings)
discoverBunBinCeilings tree overlayRoot = do
  result <-
    readOverlayMetas tree (bunBinPackageDir overlayRoot) (Just "bun-bin-") Nothing
  pure $ case result of
    Left err -> Left (bunBinRuntimeAtom <> " " <> err)
    Right metas -> Right (computeCeilings bunBinRuntimeAtom metas)

-- | Discover SBCL ceilings from gentoo @dev-lisp/sbcl@.
discoverSbclCeilingsWith :: FilePath -> IO (Either Text (Skipping RuntimeCeilings))
discoverSbclCeilingsWith gentooRoot =
  discoverRuntimeCeilingsInDir
    sbclRuntimeAtom
    (sbclPackageDir gentooRoot)
    (Just "sbcl-")

-- | Discover cargo ceilings: U1 max of gentoo @dev-lang/rust@ ∪ @dev-lang/rust-bin@.
-- Missing side is ignored; both missing is an error.
discoverRustUnionCeilingsWith :: FilePath -> IO (Either Text (Skipping RuntimeCeilings))
discoverRustUnionCeilingsWith root =
  fmap (fmap (uncurry (mergeCeilingsMax rustUnionRuntimeAtom))) <$> discoverRustProviders root

discoverRustProviders :: FilePath -> IO (Either Text (Skipping (RuntimeCeilings, RuntimeCeilings)))
discoverRustProviders gentooRoot = do
  rustExists <- doesDirectoryExist (rustPackageDir gentooRoot)
  binExists <- doesDirectoryExist (rustBinPackageDir gentooRoot)
  if not rustExists && not binExists
    then
      pure $
        Left
          ( "neither "
              <> "dev-lang/rust"
              <> " nor "
              <> "dev-lang/rust-bin"
              <> " found under "
              <> T.pack gentooRoot
          )
    else do
      rustC <-
        if rustExists
          then
            discoverRuntimeCeilingsInDir
              "dev-lang/rust"
              (rustPackageDir gentooRoot)
              (Just "rust-")
          else pure (Right ([], emptyCeilings "dev-lang/rust"))
      binC <-
        if binExists
          then
            discoverRuntimeCeilingsInDir
              "dev-lang/rust-bin"
              (rustBinPackageDir gentooRoot)
              (Just "rust-bin-")
          else pure (Right ([], emptyCeilings "dev-lang/rust-bin"))
      pure (liftA2 (liftA2 (,)) rustC binC)

-- | Per arch×tier ceiling = max of the two inputs (U1).
mergeCeilingsMax :: Text -> RuntimeCeilings -> RuntimeCeilings -> RuntimeCeilings
mergeCeilingsMax atom a b =
  let arches = sort $ nubOrd (Map.keys (rcByArch a) <> Map.keys (rcByArch b))
      byArch =
        Map.fromList
          [ (arch, mergeArch (lookupArch a arch) (lookupArch b arch))
          | arch <- arches
          ]
   in RuntimeCeilings {rcAtom = atom, rcByArch = byArch}
  where
    lookupArch c arch =
      Map.findWithDefault (ArchCeilings Nothing Nothing) arch (rcByArch c)
    mergeArch x y =
      ArchCeilings
        { acPlain = maxMaybe (acPlain x) (acPlain y),
          acTilde = maxMaybe (acTilde x) (acTilde y)
        }
    maxMaybe Nothing o = o
    maxMaybe o Nothing = o
    maxMaybe (Just x) (Just y) = Just (higherCeiling x y)
