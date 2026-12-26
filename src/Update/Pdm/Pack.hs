{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TupleSections #-}

-- | Pure pack plan for a PDM deps tarball.
--
-- The closure authority is the name set from @pdm sync -G dev --dry-run@. pdm
-- has already applied every marker for the interpreter that @pdm use@ chose.
-- This module does not run @pdm lock@, @pdm export@, or a PyPI @pdm sync@.
module Update.Pdm.Pack
  ( PackedFile (..),
    BackendOffer (..),
    pdmUseArgs,
    pdmDryRunArgs,
    pdmArgsAvoidFetch,
    parsePdmDryRun,
    chooseLockedFile,
    finalizePack,
  )
where

import Data.Char (isDigit, isSpace)
import Data.List (dropWhileEnd, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (listToMaybe)
import Data.Ord (Down (..))
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import System.FilePath (takeFileName, (</>))
import Update.Pdm.Lock
  ( PdmFile (..),
    PdmLock (..),
    PdmPackage (..),
  )
import Update.Uv.Pack (normalizeName, requirementName)
import Update.Uv.Python
  ( PyVer (..),
    parseRequiresPython,
    slotSatisfies,
  )

-- | One file staged at @dists/\<file\>@.
data PackedFile = PackedFile
  { pkName :: Text,
    pkFile :: Text,
    pkHash :: Text,
    pkPath :: FilePath
  }
  deriving (Eq, Show)

-- | One PyPI release offered for an unpinned build backend.
data BackendOffer = BackendOffer
  { boVersion :: Text,
    boRequiresPython :: Maybe Text,
    boFiles :: [PdmFile]
  }
  deriving (Eq, Show)

-- | @pdm use -f@ aimed at the image interpreter. No @--auto-install-*@.
pdmUseArgs :: Text -> [Text]
pdmUseArgs slot = ["use", "-f", "/usr/bin/python" <> slot]

-- | Closure authority. Default group plus @dev@. Not @-d@.
pdmDryRunArgs :: [Text]
pdmDryRunArgs = ["sync", "-G", "dev", "--dry-run"]

-- | True when the argument list does not fetch or refresh a lock.
pdmArgsAvoidFetch :: [Text] -> Bool
pdmArgsAvoidFetch args =
  not (any forbidden args)
  where
    forbidden a =
      a `elem` ["lock", "export", "-d"]
        || "--auto-install" `T.isPrefixOf` a

-- | Names and versions from a non-tty @pdm sync --dry-run@ summary.
-- Removals are ignored. An update line keeps the new version.
-- An empty summary (everything already synced) fails: the dev set was not listed.
parsePdmDryRun :: Text -> Either Text [(Text, Text)]
parsePdmDryRun body =
  case go Nothing [] (T.lines body) of
    [] -> Left "pdm sync -G dev did not list the dev set"
    names -> Right (reverse names)
  where
    go _ acc [] = acc
    go section acc (raw : rest) =
      let line = T.strip (stripRich raw)
       in case sectionOf line of
            Just next -> go (Just next) acc rest
            Nothing ->
              case section of
                Just Remove -> go section acc rest
                Just kind ->
                  case parseItem kind line of
                    Just item -> go section (item : acc) rest
                    Nothing -> go section acc rest
                Nothing -> go section acc rest

data SummaryKind = Add | Update | Remove
  deriving (Eq, Show)

sectionOf :: Text -> Maybe SummaryKind
sectionOf line
  | "Packages to add" `T.isPrefixOf` line = Just Add
  | "Packages to update" `T.isPrefixOf` line = Just Update
  | "Packages to remove" `T.isPrefixOf` line = Just Remove
  | otherwise = Nothing

parseItem :: SummaryKind -> Text -> Maybe (Text, Text)
parseItem Remove _ = Nothing
parseItem Add line =
  case T.words (T.dropWhile isBullet line) of
    (name : ver : _)
      | name /= "->" ->
          Just (cleanName name, ver)
    _ -> Nothing
parseItem Update line =
  case break (== "->") (T.words (T.dropWhile isBullet line)) of
    (name : _, "->" : ver : _) -> Just (cleanName name, ver)
    _ -> Nothing

isBullet :: Char -> Bool
isBullet c = isSpace c || c == '-'

cleanName :: Text -> Text
cleanName = T.takeWhile (\c -> c /= '[' && c /= ',')

stripRich :: Text -> Text
stripRich t =
  case T.breakOn "[" t of
    (before, rest)
      | T.null rest -> t
      | otherwise ->
          case T.breakOn "]" (T.drop 1 rest) of
            (_, more)
              | T.null more -> t
              | otherwise -> before <> stripRich (T.drop 1 more)

-- | Pure wheel when the lock has one, otherwise the sdist and no wheel.
-- A @pp*@ wheel is not a pure wheel.
chooseLockedFile :: PdmPackage -> Either Text PdmFile
chooseLockedFile pkg =
  case firstMatch ["-py3-none-any.whl"] of
    Just f -> Right f
    Nothing ->
      case firstMatch ["-py2.py3-none-any.whl"] of
        Just f -> Right f
        Nothing ->
          case [f | f <- ppFiles pkg, ".tar.gz" `T.isSuffixOf` T.toLower (pfFile f)] of
            (f : _) -> Right f
            [] ->
              Left
                ( "locked distribution "
                    <> ppName pkg
                    <> " has no pure wheel or sdist"
                )
  where
    firstMatch suffixes =
      case [f | f <- ppFiles pkg, any (\s -> s `T.isSuffixOf` T.toLower (pfFile f)) suffixes] of
        (f : _) -> Just f
        [] -> Nothing

-- | Files for the dry-run set, then one artifact for each direct
-- @build-system.requires@ of a packed sdist and for the project backends.
-- A wheel does not enqueue its own build requires.
finalizePack ::
  PdmLock ->
  -- | Project name. A dry-run line for this name is skipped.
  Text ->
  -- | @(name, version)@ from 'parsePdmDryRun'.
  [(Text, Text)] ->
  -- | Chosen slot, used to filter unpinned backend releases.
  Text ->
  -- | Direct build requires of a packed sdist, keyed by 'normalizeName'.
  Map Text [Text] ->
  -- | Project @build-system.requires@.
  [Text] ->
  -- | Unpinned backends absent from the lock, keyed by 'normalizeName'.
  Map Text [BackendOffer] ->
  Either Text [PackedFile]
finalizePack lock project selected slot sdistRequires projectRequires catalog = do
  locked <-
    mapM
      (selectLocked lock)
      [item | item@(name, _) <- selected, normalizeName name /= normalizeName project]
  let seeds =
        [ requirementName req
        | pk <- locked,
          ".tar.gz" `T.isSuffixOf` T.toLower (pkFile pk),
          req <- Map.findWithDefault [] (normalizeName (pkName pk)) sdistRequires
        ]
          ++ map requirementName projectRequires
  extras <- walkBackends lock slot sdistRequires catalog (packedNames locked) seeds []
  pure (locked ++ reverse extras)

selectLocked :: PdmLock -> (Text, Text) -> Either Text PackedFile
selectLocked lock (name, ver) =
  case preferBase
    [ pkg
    | pkg <- plPackages lock,
      normalizeName (ppName pkg) == normalizeName name,
      ppVersion pkg == ver
    ] of
    Nothing ->
      Left ("pdm.lock has no distribution " <> name <> " " <> ver)
    Just pkg -> do
      file <- chooseLockedFile pkg
      pure (packed (ppName pkg) file)

preferBase :: [PdmPackage] -> Maybe PdmPackage
preferBase pkgs =
  case [pkg | pkg <- pkgs, null (ppExtras pkg)] of
    (pkg : _) -> Just pkg
    [] ->
      case pkgs of
        (pkg : _) -> Just pkg
        [] -> Nothing

-- | Resolve the queued backends, whose names are already normalized.
walkBackends ::
  PdmLock ->
  Text ->
  Map Text [Text] ->
  Map Text [BackendOffer] ->
  Set Text ->
  [Text] ->
  [PackedFile] ->
  Either Text [PackedFile]
walkBackends _ _ _ _ _ [] acc = Right acc
walkBackends lock slot sdistRequires catalog seen (name : rest) acc
  | name `Set.member` seen =
      walkBackends lock slot sdistRequires catalog seen rest acc
  | otherwise = do
      file <- resolveBackend lock slot catalog name
      let seen' = Set.insert name seen
          more =
            if ".tar.gz" `T.isSuffixOf` T.toLower (pkFile file)
              then map requirementName (Map.findWithDefault [] name sdistRequires)
              else []
      walkBackends lock slot sdistRequires catalog seen' (rest ++ more) (file : acc)

resolveBackend ::
  PdmLock ->
  Text ->
  Map Text [BackendOffer] ->
  Text ->
  Either Text PackedFile
resolveBackend lock slot catalog name =
  case preferBase
    [ pkg
    | pkg <- plPackages lock,
      normalizeName (ppName pkg) == name
    ] of
    Just pkg -> do
      file <- chooseLockedFile pkg
      pure (packed (ppName pkg) file)
    Nothing ->
      case newestPure slot (Map.findWithDefault [] name catalog) of
        Nothing ->
          Left ("build backend " <> name <> " has no final release with a pure wheel for python " <> slot)
        Just file -> pure (packed name file)

-- | Pure wheel of the newest final release that has one for this slot.
newestPure :: Text -> [BackendOffer] -> Maybe PdmFile
newestPure slot offers =
  listToMaybe
    [ file
    | (_, offer) <- sortOn (Down . fst) [(key, offer) | offer <- offers, Just key <- [finalVersion (boVersion offer)]],
      offerAllows slot offer,
      Right file <- [pureWheel (boFiles offer)]
    ]

-- | Sort key of a final release: digits and dots, with an optional @.postN@.
-- 'Nothing' for every other version, such as a pre-release.
finalVersion :: Text -> Maybe ([Int], Maybe Int)
finalVersion version =
  case T.breakOn ".post" version of
    (release, "") -> (,Nothing) <$> numbers release
    (release, post) -> (,) <$> numbers release <*> (Just <$> number (T.drop (T.length ".post") post))
  where
    numbers = fmap (dropWhileEnd (== 0)) . traverse number . T.splitOn "."
    number digits
      | T.all isDigit digits = readInt digits
      | otherwise = Nothing

offerAllows :: Text -> BackendOffer -> Bool
offerAllows slot offer =
  case boRequiresPython offer of
    Nothing -> True
    Just spec -> slotAllows slot spec

slotAllows :: Text -> Text -> Bool
slotAllows slot spec =
  case (parseSlot slot, parseRequiresPython spec) of
    (Just ver, Right clauses) -> slotSatisfies ver clauses
    _ -> False

parseSlot :: Text -> Maybe PyVer
parseSlot slot =
  case T.splitOn "." slot of
    [maj, mn]
      | Just major <- readInt maj,
        Just minor <- readInt mn ->
          Just (PyVer major minor)
    _ -> Nothing

readInt :: Text -> Maybe Int
readInt t =
  case reads (T.unpack t) of
    [(n, "")] -> Just n
    _ -> Nothing

pureWheel :: [PdmFile] -> Either Text PdmFile
pureWheel files =
  chooseLockedFile
    PdmPackage
      { ppName = "",
        ppVersion = "",
        ppRequiresPython = Nothing,
        ppExtras = [],
        ppGroups = [],
        ppFiles = files
      }
    >>= \file ->
      if ".whl" `T.isSuffixOf` T.toLower (pfFile file)
        then Right file
        else Left "sdist"

packed :: Text -> PdmFile -> PackedFile
packed name file =
  PackedFile
    { pkName = name,
      pkFile = pfFile file,
      pkHash = pfHash file,
      pkPath = "dists" </> takeFileName (T.unpack (pfFile file))
    }

packedNames :: [PackedFile] -> Set Text
packedNames files = Set.fromList (map (normalizeName . pkName) files)
