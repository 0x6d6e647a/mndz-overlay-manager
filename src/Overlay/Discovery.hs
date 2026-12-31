{-# LANGUAGE OverloadedStrings #-}

module Overlay.Discovery
  ( DiscoveryError (..),
    discoveryErrorMessage,
    UnreadablePackage (..),
    unreadableName,
    packageNames,
    collectOverlay,
    parseEbuildFileName,
  )
where

import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT (..), except, runExceptT, withExceptT)
import Data.Bifunctor (bimap)
import Data.Char (isDigit)
import Data.List (isPrefixOf, isSuffixOf, sort)
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Directory (directoryEntries)
import Overlay.Types (Ebuild (..))
import System.FilePath (takeFileName, (</>))
import System.IO.Error (tryIOError)

data DiscoveryError
  = MalformedEbuildName FilePath
  | PackageNameMismatch FilePath String String
  | -- | The overlay itself or a category. The text names the directory.
    UnreadableDirectory Text
  deriving (Eq, Show)

discoveryErrorMessage :: DiscoveryError -> String
discoveryErrorMessage = \case
  MalformedEbuildName path ->
    "malformed ebuild filename (expected package-version.ebuild): " <> path
  PackageNameMismatch path expected got ->
    "package name mismatch in "
      <> path
      <> ": directory is "
      <> expected
      <> " but filename has package "
      <> got
  UnreadableDirectory reason -> "cannot read the overlay: " <> T.unpack reason

-- | Split @package-version.ebuild@ into package and version.
-- Version starts at the last @-@ followed by a digit.
parseEbuildFileName :: String -> Maybe (String, String)
parseEbuildFileName name = do
  base <- stripSuffix ".ebuild" name
  splitPkgVer base

stripSuffix :: String -> String -> Maybe String
stripSuffix sfx s
  | sfx `isSuffixOf` s = Just (take (length s - length sfx) s)
  | otherwise = Nothing

splitPkgVer :: String -> Maybe (String, String)
splitPkgVer s = do
  i <- listToMaybe (reverse versionHyphenIndices)
  let (pkg, rest) = splitAt i s
  case rest of
    '-' : ver | not (null pkg) && not (null ver) -> Just (pkg, ver)
    _ -> Nothing
  where
    versionHyphenIndices =
      [ i
      | (i, c) <- zip [0 ..] s,
        c == '-',
        i + 1 < length s,
        isDigit (s !! (i + 1))
      ]

-- | A package whose directory cannot be read.
data UnreadablePackage = UnreadablePackage
  { upCategory :: Text,
    upPackage :: Text,
    -- | Names the directory.
    upReason :: Text
  }
  deriving (Eq, Show)

-- | @category/package@.
unreadableName :: UnreadablePackage -> Text
unreadableName u = upCategory u <> "/" <> upPackage u

-- | @category/package@ of every package that 'collectOverlay' found, readable
-- or not.
packageNames :: [Ebuild] -> [UnreadablePackage] -> [Text]
packageNames ebuilds unreadable =
  Set.toAscList (Set.fromList ([ebuildCategory e <> "/" <> ebuildPackage e | e <- ebuilds] <> map unreadableName unreadable))

-- | The ebuilds of the overlay, and the packages whose directory cannot be
-- read. A category that cannot be read is an error, since its packages are
-- unknown.
collectOverlay :: FilePath -> IO (Either DiscoveryError ([Ebuild], [UnreadablePackage]))
collectOverlay root = runExceptT $ do
  entries <- readOrFail root
  mconcat <$> mapM (collectCategory root) (sort (filter (not . skipped) entries))
  where
    skipped name = hidden name || name `elem` ["eclass", "licenses", "metadata", "profiles"]

-- | Editors create broken links with such names as lock files.
hidden :: FilePath -> Bool
hidden = ("." `isPrefixOf`)

-- | A directory without any package directory is not a category.
collectCategory :: FilePath -> FilePath -> ExceptT DiscoveryError IO ([Ebuild], [UnreadablePackage])
collectCategory root cat = do
  children <- sort . filter (not . hidden) <$> readOrFail (root </> cat)
  packages <- mapM (\pkg -> (pkg,) <$> liftIO (readDirectory (root </> cat </> pkg))) children
  if any (either (const True) (any isEbuild) . snd) packages
    then mconcat <$> mapM package packages
    else pure mempty
  where
    isEbuild = (".ebuild" `isSuffixOf`)
    package (pkg, contents) = case contents of
      Left reason -> pure ([], [UnreadablePackage (T.pack cat) (T.pack pkg) reason])
      Right files -> (,[]) <$> except (mapM (toEbuild cat pkg (root </> cat </> pkg)) (sort (filter isEbuild files)))

readOrFail :: FilePath -> ExceptT DiscoveryError IO [FilePath]
readOrFail = withExceptT UnreadableDirectory . ExceptT . readDirectory

-- | The names in a directory, none when there is no such directory, or why it
-- cannot be read.
readDirectory :: FilePath -> IO (Either Text [FilePath])
readDirectory path = bimap (T.pack . show) (fromMaybe []) <$> tryIOError (directoryEntries path)

toEbuild :: FilePath -> FilePath -> FilePath -> FilePath -> Either DiscoveryError Ebuild
toEbuild cat pkg pkgPath file =
  let full = pkgPath </> file
   in case parseEbuildFileName (takeFileName file) of
        Nothing -> Left (MalformedEbuildName full)
        Just (name, ver)
          | name /= pkg -> Left (PackageNameMismatch full pkg name)
          | otherwise ->
              Right
                Ebuild
                  { ebuildCategory = T.pack cat,
                    ebuildPackage = T.pack pkg,
                    ebuildVersion = T.pack ver,
                    ebuildPath = full
                  }
