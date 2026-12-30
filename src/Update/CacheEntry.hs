{-# LANGUAGE OverloadedStrings #-}

-- | What the metadata cache says about ebuilds: the final dependencies, flags
-- and downloads of one, with everything that eclasses add, and the versions
-- that a package has in Gentoo and in the overlay.
module Update.CacheEntry
  ( -- * One ebuild
    CacheEntry (..),
    parseCacheEntry,
    readCacheEntry,

    -- * The versions of a package
    PackageVersion (..),
    parsePackageVersion,
    PackageVersions,
    newPackageVersions,
    versionsOf,
    satisfiesAtom,
  )
where

import Control.Concurrent.MVar (MVar, modifyMVar, newMVar)
import Data.ByteString qualified as BS
import Data.Char (isDigit)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8Lenient)
import Overlay.PortageVersion (PortageVersion, parsePortageVersion, withoutRevision)
import System.FilePath ((</>))
import Update.DependText (AtomParts (..), Depend, cachedTree, dependVars, slotParts)
import Update.Md5Cache
  ( PackageCacheIssue (..),
    VersionCacheStatus (..),
    cacheFilePath,
    classifyVersionCache,
    listNonLiveEbuildVersions,
    packageCacheGateError,
  )
import Update.OverlayTree (InTree, tryEbuild, withNewTreeLock)
import Update.Runtime.Ceilings (Arch, normalizeArchToken)
import Update.Types (PackageKey, mkPackageKey, packageKeyText)

------------------------------------------------------------------------
-- One ebuild
------------------------------------------------------------------------

data CacheEntry = CacheEntry
  { ceDepends :: [Depend],
    ceDownloads :: [Depend],
    -- | The flags of @IUSE@ and whether each one is on by default.
    ceFlags :: Map Text Bool
  }
  deriving (Eq, Show)

parseCacheEntry :: Text -> Either Text CacheEntry
parseCacheEntry body = do
  depends <- cachedTree (T.unwords (map field dependVars))
  downloads <- cachedTree (field "SRC_URI")
  pure CacheEntry {ceDepends = depends, ceDownloads = downloads, ceFlags = Map.fromListWith (||) (map flag (T.words (field "IUSE")))}
  where
    field = cacheField body
    flag w = case T.uncons w of
      Just ('+', name) -> (name, True)
      Just ('-', name) -> (name, False)
      _ -> (w, False)

-- | The value of a variable, or nothing when the entry does not have it.
cacheField :: Text -> Text -> Text
cacheField body name = T.concat (take 1 (mapMaybe (T.stripPrefix (name <> "=")) (T.lines body)))

-- | The entry of an ebuild in the overlay. One that is missing or does not
-- match the ebuild is an error that names the command to run.
readCacheEntry :: InTree -> FilePath -> PackageKey -> Text -> FilePath -> IO (Either Text CacheEntry)
readCacheEntry tree overlayRoot key version path = (>>= parseCacheEntry) <$> readMatchingEntry tree overlayRoot key (version, path)

readMatchingEntry :: InTree -> FilePath -> PackageKey -> (Text, FilePath) -> IO (Either Text Text)
readMatchingEntry tree overlayRoot key (version, path) = do
  status <- tryEbuild path (classifyVersionCache tree overlayRoot category pn version path)
  case status of
    Left err -> pure (Left err)
    Right VersionCacheMatch -> readEntryFile overlayRoot key version
    Right VersionCacheMissing -> pure (Left (packageCacheGateError key (PackageCacheMissing [version])))
    Right VersionCacheMismatch -> pure (Left (packageCacheGateError key (PackageCacheMismatch [version])))
  where
    (category, pn) = categoryAndName (packageKeyText key)

readEntryFile :: FilePath -> PackageKey -> Text -> IO (Either Text Text)
readEntryFile root key version = tryEbuild path (decodeUtf8Lenient <$> BS.readFile path) -- allow-non-ebuild: md5-cache
  where
    path = uncurry (cacheFilePath root) (categoryAndName (packageKeyText key)) version

categoryAndName :: Text -> (Text, Text)
categoryAndName package = T.drop 1 <$> T.breakOn "/" package

------------------------------------------------------------------------
-- The versions of a package
------------------------------------------------------------------------

-- | A version that can provide a package.
data PackageVersion = PackageVersion
  { pkText :: Text,
    pkVersion :: PortageVersion,
    -- | With the subslot, if it has one.
    pkSlot :: Text,
    -- | Stable or testing.
    pkArches :: Set Arch
  }
  deriving (Eq, Show)

-- | 'Nothing' for a live ebuild.
parsePackageVersion :: Text -> Text -> Maybe PackageVersion
parsePackageVersion version body
  | "live" `elem` T.words (field "PROPERTIES") = Nothing
  | otherwise = do
      parsed <- parsePortageVersion version
      pure
        PackageVersion
          { pkText = version,
            pkVersion = parsed,
            pkSlot = field "SLOT",
            pkArches = Set.fromList (mapMaybe normalizeArchToken (T.words (field "KEYWORDS")))
          }
  where
    field = cacheField body

-- | The versions of every package in the managed Gentoo tree and the overlay.
-- Each package is read once and kept for the run.
data PackageVersions = PackageVersions FilePath (Maybe FilePath) (MVar (Map Text (Either Text [PackageVersion])))

newPackageVersions :: FilePath -> Maybe FilePath -> IO PackageVersions
newPackageVersions gentooTree mOverlay = PackageVersions gentooTree mOverlay <$> newMVar Map.empty

-- | The non-live versions of a package, by category and name. None when no
-- repository has it.
versionsOf :: PackageVersions -> Text -> IO (Either Text [PackageVersion])
versionsOf (PackageVersions gentooTree mOverlay known) package = modifyMVar known $ \cache ->
  case Map.lookup package cache of
    Just found -> pure (cache, found)
    Nothing -> do
      found <- withNewTreeLock $ \tree -> do
        gentoo <- readVersions tree gentooTree (readEntryFile gentooTree key . fst)
        overlay <- maybe (pure (Right [])) (\root -> readVersions tree root (readMatchingEntry tree root key)) mOverlay
        pure ((<>) <$> gentoo <*> overlay)
      pure (Map.insert package found cache, found)
  where
    (category, pn) = categoryAndName package
    key = mkPackageKey category pn
    readVersions tree root readEntry = do
      listed <- tryEbuild root (listNonLiveEbuildVersions tree (root </> T.unpack category </> T.unpack pn) pn)
      case listed of
        Left err -> pure (Left err)
        Right ebuilds -> fmap catMaybes . sequence <$> traverse (\ebuild -> fmap (parsePackageVersion (fst ebuild)) <$> readEntry ebuild) ebuilds

-- | Whether the version fits the version and the slot of an atom. The caller
-- has compared the package.
satisfiesAtom :: AtomParts -> PackageVersion -> Bool
satisfiesAtom atom v = maybe True versionFits (apVersion atom) && slotFits
  where
    versionFits wanted = case T.stripSuffix "*" wanted of
      Just start -> apOperator atom == "=" && maybe False (endsNumber start) (T.stripPrefix start (pkText v))
      Nothing -> maybe False compared (parsePortageVersion wanted)
    -- @=1.2*@ is no 1.20.
    endsNumber start rest = not (T.any isDigit (T.takeEnd 1 start) && T.any isDigit (T.take 1 rest))
    compared wanted = case apOperator atom of
      ">=" -> pkVersion v >= wanted
      "<=" -> pkVersion v <= wanted
      ">" -> pkVersion v > wanted
      "<" -> pkVersion v < wanted
      "~" -> withoutRevision (pkVersion v) == withoutRevision wanted
      _ -> pkVersion v == wanted
    (slot, behind) = slotParts atom
    (ownSlot, ownSubslot) = T.breakOn "/" (pkSlot v)
    slotFits = slot `elem` ["", "*", ownSlot] && T.dropWhileEnd (== '=') behind `elem` ["", if T.null ownSubslot then "/" <> ownSlot else ownSubslot]
