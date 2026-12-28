{-# LANGUAGE OverloadedStrings #-}

-- | Manager private Portage distfiles cache: path resolution, ensure/probe,
-- system-DISTDIR detection, ebuild env, sticky/EPERM messaging, and eclean.
module Update.Distfiles
  ( defaultDistfilesPathFromEnv,
    defaultDistfilesPath,
    resolveDistfilesPath,
    ensureDistfilesDir,
    isSystemDistfilesPath,
    isSystemDistfilesPathWith,
    lookupPortageDistDirWith,
    probeDistfilesDir,
    cleanManagerDistfiles,
    cleanManagerDistfilesWith,
    cleanManagerDistfilesKeeping,
    ebuildManifestEnv,
    seedManagerDistfiles,
    looksLikeStickyDistfilesError,
    stickyDistfilesGuidance,
    enrichEbuildManifestError,
    systemDistfilesFallback,
  )
where

import Control.Exception (try)
import Data.List (isPrefixOf)
import Data.Text (Text)
import Data.Text qualified as T
import Metrics.Core (Metrics (..))
import Metrics.Process (wallClockProc)
import System.Directory
  ( copyFile,
    createDirectoryIfMissing,
    doesDirectoryExist,
    getHomeDirectory,
    listDirectory,
    makeAbsolute,
    removeFile,
    removePathForcibly,
    renameFile,
  )
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..))
import System.FilePath (addTrailingPathSeparator, normalise, splitDirectories, takeFileName, (</>))
import System.Posix.Files (setFileMode)
import System.Process (readProcessWithExitCode)
import Update.Held (defaultHeldRoot)
import Update.UpstreamStore (defaultUpstreamStoreDir)

-- | Canonical system Portage DISTDIR when Portage is not queryable.
systemDistfilesFallback :: FilePath
systemDistfilesFallback = "/var/cache/distfiles"

-- | Pure default under XDG cache: @${XDG_CACHE_HOME}/mndz/overlay-manager/distfiles@
-- when @XDG_CACHE_HOME@ is set and non-empty; else
-- @${HOME}/.cache/mndz/overlay-manager/distfiles@.
defaultDistfilesPathFromEnv :: Maybe FilePath -> FilePath -> FilePath
defaultDistfilesPathFromEnv mXdgCache home =
  case mXdgCache of
    Just dir
      | not (null dir) ->
          dir </> "mndz" </> "overlay-manager" </> "distfiles"
    _ ->
      home </> ".cache" </> "mndz" </> "overlay-manager" </> "distfiles"

-- | Resolve default manager distfiles path from the live environment.
defaultDistfilesPath :: IO FilePath
defaultDistfilesPath = do
  xdg <- lookupEnv "XDG_CACHE_HOME"
  defaultDistfilesPathFromEnv xdg <$> getHomeDirectory

-- | Effective path: CLI override, else config @distfiles-path@, else XDG default.
resolveDistfilesPath :: Maybe FilePath -> Maybe FilePath -> IO FilePath
resolveDistfilesPath mCli mConfig =
  case mCli of
    Just p -> pure p
    Nothing -> maybe defaultDistfilesPath pure mConfig

-- | Create the directory if missing with mode @0700@. Existing dirs are left as-is.
ensureDistfilesDir :: FilePath -> IO (Either Text ())
ensureDistfilesDir path = do
  exists <- doesDirectoryExist path
  if exists
    then pure (Right ())
    else do
      result <- try @IOError $ do
        createDirectoryIfMissing True path
        setFileMode path 0o700
      pure $ case result of
        Left e ->
          Left $
            "failed to create distfiles directory "
              <> T.pack path
              <> ": "
              <> T.pack (show e)
        Right () -> Right ()

-- | Query live Portage @DISTDIR@ via @portageq envvar DISTDIR@ (best-effort)
-- over an injectable process reader. Only the @eclean@ system-DISTDIR guard
-- asks. The call is a wall-clock @proc@ span (no GNU time).
lookupPortageDistDirWith ::
  Metrics ->
  (FilePath -> [String] -> String -> IO (ExitCode, String, String)) ->
  IO (Maybe FilePath)
lookupPortageDistDirWith m readProc = do
  let args = ["envvar", "DISTDIR"]
  result <-
    try @IOError $
      wallClockProc m "portageq" args Nothing [] (\(c, _, _) -> Just c) $
        readProc "portageq" args ""
  pure $ case result of
    Left _ -> Nothing
    Right (ExitSuccess, out, _) ->
      let trimmed = dropWhileEnd isSpaceAscii (dropWhile isSpaceAscii out)
       in if null trimmed then Nothing else Just trimmed
    Right _ -> Nothing
  where
    isSpaceAscii c = c == ' ' || c == '\n' || c == '\r' || c == '\t'
    dropWhileEnd p = reverse . dropWhile p . reverse

-- | Whether @path@ is the system Portage DISTDIR (canonical fallback and/or
-- live, read with @readProc@).
isSystemDistfilesPath ::
  Metrics ->
  (FilePath -> [String] -> String -> IO (ExitCode, String, String)) ->
  FilePath ->
  IO Bool
isSystemDistfilesPath m readProc path = do
  mLive <- lookupPortageDistDirWith m readProc
  let systems = case mLive of
        Just live | live /= systemDistfilesFallback -> [systemDistfilesFallback, live]
        _ -> [systemDistfilesFallback]
  isSystemDistfilesPathWith systems path

-- | Compare @path@ to known system DISTDIR candidates after absolute form.
isSystemDistfilesPathWith :: [FilePath] -> FilePath -> IO Bool
isSystemDistfilesPathWith systemPaths path = do
  pathNorm <- normalizeForCompare path
  sysNorms <- mapM normalizeForCompare systemPaths
  pure (pathNorm `elem` sysNorms)

normalizeForCompare :: FilePath -> IO FilePath
normalizeForCompare = makeAbsolute

-- | Create-then-rename probe modeling Portage atomic distfile placement.
probeDistfilesDir :: FilePath -> IO (Either Text ())
probeDistfilesDir dir = do
  ensured <- ensureDistfilesDir dir
  case ensured of
    Left err -> pure (Left err)
    Right () -> do
      let probeA = dir </> ".mndz-om-distfiles-probe.tmp"
          probeB = dir </> ".mndz-om-distfiles-probe.renamed"
      result <- try @IOError $ do
        writeFile probeA ""
        renameFile probeA probeB
        removeFile probeB
      pure $ case result of
        Left e ->
          Left $
            "distfiles directory is not usable for ebuild manifest fetch (create-then-rename failed): "
              <> T.pack dir
              <> " ("
              <> T.pack (show e)
              <> "). Sticky or foreign-owned files under system DISTDIR often cause this; "
              <> "use the default private path under XDG cache or a user-owned "
              <> "distfiles-path / --distfiles-path."
        Right () -> Right ()

-- | Delete manager distfiles cache contents. Refuses system Portage DISTDIR.
-- Missing path is success (nothing to clean). Touches no Docker object (the
-- smoke volumes are never cleaned here).
cleanManagerDistfiles :: Metrics -> FilePath -> IO (Either Text ())
cleanManagerDistfiles m = cleanManagerDistfilesWith m readProcessWithExitCode

-- | 'cleanManagerDistfiles' over an injectable process reader (its only
-- process is @portageq@).
cleanManagerDistfilesWith ::
  Metrics ->
  (FilePath -> [String] -> String -> IO (ExitCode, String, String)) ->
  FilePath ->
  IO (Either Text ())
cleanManagerDistfilesWith m readProc path = do
  keeps <- sequence [defaultHeldRoot, defaultUpstreamStoreDir]
  cleanManagerDistfilesKeeping m readProc keeps path

-- | 'cleanManagerDistfilesWith' that never removes anything under the
-- @keep@ paths (held entries, stored upstream files): a top-level entry leading to one is left in
-- place, and a distfiles path inside one is refused.
cleanManagerDistfilesKeeping ::
  Metrics ->
  (FilePath -> [String] -> String -> IO (ExitCode, String, String)) ->
  [FilePath] ->
  FilePath ->
  IO (Either Text ())
cleanManagerDistfilesKeeping m readProc keepPaths path = do
  system <- isSystemDistfilesPath m readProc path
  absPath <- normalise <$> makeAbsolute path
  keeps <- mapM (fmap normalise . makeAbsolute) keepPaths
  let within a b = a == b || addTrailingPathSeparator b `isPrefixOf` a
  if system
    then
      pure $
        Left $
          "eclean refuses to delete the system Portage DISTDIR: "
            <> T.pack path
            <> ". Use the manager private cache (default under XDG cache "
            <> "mndz/overlay-manager/distfiles) or a non-system distfiles-path."
    else case [k | k <- keeps, absPath `within` k] of
      k : _ ->
        pure . Left $
          "eclean refuses to clean "
            <> T.pack path
            <> ": it is inside "
            <> T.pack k
            <> ", which eclean never cleans"
      [] -> do
        exists <- doesDirectoryExist path
        if not exists
          then pure (Right ())
          else do
            -- Remove contents then leave an empty 0700 directory, keeping
            -- any entry that leads to a held root.
            entries <- listDirectory path
            let leadsToKeep name = any (\k -> (absPath </> name) `isAncestorOrSelf` k) keeps
                isAncestorOrSelf a b = splitDirectories a `isPrefixOf` splitDirectories b
            mWorkStarted m
            mapM_ (\name -> removePathForcibly (path </> name)) (filter (not . leadsToKeep) entries)
            setFileMode path 0o700
            pure (Right ())

-- | @DISTDIR@ and empty @GENTOO_MIRRORS@ for ebuild manifest, set on top of
-- the tools container's own environment.
ebuildManifestEnv :: FilePath -> [(String, String)]
ebuildManifestEnv distDir =
  [("DISTDIR", distDir), ("GENTOO_MIRRORS", "")]

-- | Copy a unit's locally built distfiles into the manager @DISTDIR@ by
-- basename, so @ebuild … manifest@ hashes them instead of fetching URLs
-- that are not published yet. Each copy replaces any older file of that
-- name in one rename.
seedManagerDistfiles :: FilePath -> [FilePath] -> IO (Either Text ())
seedManagerDistfiles distDir files = do
  r <- try @IOError (mapM_ (\src -> copyFile src (distDir </> takeFileName src)) files)
  pure $ case r of
    Right () -> Right ()
    Left err -> Left ("could not copy built distfiles into " <> T.pack distDir <> ": " <> T.pack (show err))

-- | Detect sticky/EPERM/distfiles rename failure signatures in ebuild stderr.
looksLikeStickyDistfilesError :: Text -> Bool
looksLikeStickyDistfilesError err =
  let lower = T.toLower err
      hasEperm =
        "operation not permitted" `T.isInfixOf` lower
          || "eperm" `T.isInfixOf` lower
      hasDistfilesHint =
        "distfiles" `T.isInfixOf` lower
          || ".__download__" `T.isInfixOf` lower
          || ".layout.conf" `T.isInfixOf` lower
      failedMove =
        "failed to move" `T.isInfixOf` lower
          && ( "distfiles" `T.isInfixOf` lower
                 || ".__download__" `T.isInfixOf` lower
             )
   in (hasEperm && hasDistfilesHint) || failedMove

-- | Operator guidance for sticky / ownership DISTDIR failures.
stickyDistfilesGuidance :: FilePath -> Text
stickyDistfilesGuidance distDir =
  "DISTDIR may be sticky or not owned by the operator (path in use: "
    <> T.pack distDir
    <> "). Use the default private manager distfiles path under XDG cache "
    <> "(mndz/overlay-manager/distfiles) or set distfiles-path / --distfiles-path "
    <> "to a user-owned directory; do not share system sticky /var/cache/distfiles "
    <> "without fixing ownership."

-- | Prefix ebuild failure with sticky guidance when stderr matches known patterns.
enrichEbuildManifestError :: FilePath -> Text -> Text
enrichEbuildManifestError distDir stderrRaw =
  let base = "ebuild manifest failed: " <> stderrRaw
   in if looksLikeStickyDistfilesError stderrRaw
        then base <> " — " <> stickyDistfilesGuidance distDir
        else base
