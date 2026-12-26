{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

-- | Parser for committed @uv.lock@ documents (version 1).
--
-- Does not run @uv lock@. A document this module cannot read is an error
-- for the caller to turn into a package hard-fail.
module Update.Uv.Lock
  ( UvLock (..),
    UvPackage (..),
    UvSource (..),
    UvFile (..),
    parseUvLock,
    parsePyprojectRequiresPython,
    lockRequiresPython,
    tableLookup,
  )
where

import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Toml (Table, Value, forgetTableAnns, parse)
import Toml.Semantics.Types
  ( Table' (MkTable),
    pattern Integer,
    pattern List,
    pattern Table,
    pattern Text,
  )

-- | One locked distribution.
data UvPackage = UvPackage
  { upName :: Text,
    -- | Absent for a project that computes its version at build time.
    upVersion :: Maybe Text,
    upSource :: UvSource,
    upSdist :: Maybe UvFile,
    upWheels :: [UvFile]
  }
  deriving (Eq, Show)

-- | Where a locked distribution comes from, as @uv lock@ records it.
data UvSource
  = -- | Package index URL, or the path of a local index.
    UvRegistry Text
  | -- | Repository URL. uv puts the locked commit after its @#@.
    UvGit Text
  | UvDirectory Text
  | -- | A local source archive or wheel.
    UvArchive Text
  | -- | A file at a URL outside any package index.
    UvUrl Text
  | UvEditable Text
  | UvSourceOther
  deriving (Eq, Show)

-- | A file of a distribution. A local archive has no URL, and a file may have
-- no hash. Packing asks for both, and only for the files it selects.
data UvFile = UvFile
  { ufUrl :: Maybe Text,
    ufHash :: Maybe Text
  }
  deriving (Eq, Show)

data UvLock = UvLock
  { ulVersion :: Int,
    ulRevision :: Maybe Int,
    ulRequiresPython :: Maybe Text,
    ulPackages :: [UvPackage]
  }
  deriving (Eq, Show)

lockRequiresPython :: UvLock -> Maybe Text
lockRequiresPython = ulRequiresPython

-- | Parse a version-1 lock of any revision that uses the package-table shape.
--
-- Planning parses a lock before anyone knows which entries will be installed.
-- A form that only matters for a selected entry is therefore not an error here.
parseUvLock :: Text -> Either Text UvLock
parseUvLock body =
  case parse body of
    Left _ -> Left "unreadable uv.lock"
    Right tab' -> lockFromTable (forgetTableAnns tab')

lockFromTable :: Table -> Either Text UvLock
lockFromTable tab = do
  ver <- case tableLookup "version" tab of
    Just (Integer n)
      | n >= 1 && n <= fromIntegral (maxBound :: Int) ->
          Right (fromIntegral n)
    Just (Integer _) -> Left "unsupported uv.lock version"
    _ -> Left "uv.lock is missing version"
  whenLeft (ver /= 1) (Left "unsupported uv.lock version")
  let rev = case tableLookup "revision" tab of
        Just (Integer n)
          | n >= 0 && n <= fromIntegral (maxBound :: Int) ->
              Just (fromIntegral n)
        _ -> Nothing
      req = case tableLookup "requires-python" tab of
        Just (Text t) -> Just t
        _ -> Nothing
  pkgs <- case tableLookup "package" tab of
    Nothing -> Right []
    Just (List vs) -> mapM parsePackage vs
    Just _ -> Left "uv.lock package array is unreadable"
  pure
    UvLock
      { ulVersion = ver,
        ulRevision = rev,
        ulRequiresPython = req,
        ulPackages = pkgs
      }

whenLeft :: Bool -> Either Text () -> Either Text ()
whenLeft True err = err
whenLeft False _ = Right ()

parsePackage :: Value -> Either Text UvPackage
parsePackage (Table tab) = do
  name <- requireText "package name" (tableLookup "name" tab)
  let source = case tableLookup "source" tab of
        Just (Table s) -> parseSource s
        _ -> UvSourceOther
  ver <- case (tableLookup "version" tab, source) of
    (Nothing, UvRegistry _) -> Left ("uv.lock is missing package version for " <> name)
    (Nothing, _) -> Right Nothing
    (value, _) -> Just <$> requireText "package version" value
  sdist <- parseMaybeFile (tableLookup "sdist" tab)
  wheels <- parseFileList (tableLookup "wheels" tab)
  pure
    UvPackage
      { upName = name,
        upVersion = ver,
        upSource = source,
        upSdist = sdist,
        upWheels = wheels
      }
parsePackage _ = Left "uv.lock package entry is not a table"

parseSource :: Table -> UvSource
parseSource tab =
  case mapMaybe known kinds of
    (source : _) -> source
    [] -> UvSourceOther
  where
    known (key, source) = case tableLookup key tab of
      Just (Text value) -> Just (source value)
      _ -> Nothing
    kinds =
      [ ("registry", UvRegistry),
        ("git", UvGit),
        ("directory", UvDirectory),
        ("path", UvArchive),
        ("url", UvUrl),
        ("editable", UvEditable)
      ]

parseMaybeFile :: Maybe Value -> Either Text (Maybe UvFile)
parseMaybeFile Nothing = Right Nothing
parseMaybeFile (Just v) = Just <$> parseFile v

parseFileList :: Maybe Value -> Either Text [UvFile]
parseFileList Nothing = Right []
parseFileList (Just (List vs)) = mapM parseFile vs
parseFileList (Just _) = Left "uv.lock file list is unreadable"

parseFile :: Value -> Either Text UvFile
parseFile (Table tab) = do
  url <- optionalText "distribution url" (tableLookup "url" tab)
  hash <- optionalText "distribution hash" (tableLookup "hash" tab)
  pure UvFile {ufUrl = url, ufHash = hash}
parseFile _ = Left "uv.lock distribution file is unreadable"

requireText :: Text -> Maybe Value -> Either Text Text
requireText label = \case
  Just (Text t) | not (T.null t) -> Right t
  _ -> Left ("uv.lock is missing " <> label)

optionalText :: Text -> Maybe Value -> Either Text (Maybe Text)
optionalText _ Nothing = Right Nothing
optionalText label value = Just <$> requireText label value

-- | @[project].requires-python@ from a pyproject document.
parsePyprojectRequiresPython :: Text -> Either Text (Maybe Text)
parsePyprojectRequiresPython body =
  case parse body of
    Left _ -> Left "unreadable pyproject.toml"
    Right tab' ->
      case tableLookup "project" (forgetTableAnns tab') of
        Just (Table proj) ->
          case tableLookup "requires-python" proj of
            Just (Text t) -> Right (Just t)
            _ -> Right Nothing
        _ -> Right Nothing

-- | The value under a key of this table.
tableLookup :: Text -> Table -> Maybe Value
tableLookup key (MkTable m) = snd <$> Map.lookup key m
