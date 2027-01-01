{-# LANGUAGE OverloadedStrings #-}

module Update.Bun.Cache
  ( BunCacheOps (..),
    BunCacheProgress (..),
    BunPackagingMode (..),
    productionBunCacheOps,
    mkBunCacheOps,
    buildBunDepsTarball,
    bunPackagingModeFor,
    collectInstallTreeEntries,
    BunProbe (..),
    isBunCompilePinPackage,
    minimumBunProbe,
    parseBunProbeFromPackageJson,
    parseEnginesBunFromPackageJson,
    parsePackageManagerBun,
    hostBunVersion,
    hostMeetsBunRequirement,
    bunVersionTooOldMessage,
    rewriteBunCacheSymlinks,
  )
where

import CLI.Jobs (PackSlot)
import Control.Applicative ((<|>))
import Control.Exception (IOException, finally, try)
import Control.Monad (foldM, forM, unless)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, throwE)
import Data.Aeson (Value, eitherDecode, withObject, (.:?))
import Data.Aeson.Types (Parser, parseMaybe)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Char (isDigit)
import Data.Either (fromRight)
import Data.Foldable (for_)
import Data.List (isPrefixOf, sort)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory
  ( Permissions (executable),
    createDirectoryIfMissing,
    createFileLink,
    doesDirectoryExist,
    doesFileExist,
    doesPathExist,
    getPermissions,
    getSymbolicLinkTarget,
    listDirectory,
    makeAbsolute,
    pathIsSymbolicLink,
    removeFile,
    removePathForcibly,
  )
import System.Exit (ExitCode (..))
import System.FilePath
  ( addTrailingPathSeparator,
    equalFilePath,
    isAbsolute,
    joinPath,
    normalise,
    splitDirectories,
    takeDirectory,
    takeFileName,
    (</>),
  )
import System.IO (IOMode (ReadMode), withBinaryFile)
import Update.DiskSpace
  ( MaterializeClass (FullInstallTree, FullNpmBun),
    ReadFreeBytes,
    checkPostCloneForClass,
    getFreeBytes,
  )
import Update.GitHub (githubCloneUrl, versionTag)
import Update.Hardcoded (isInstallTreePackage)
import Update.Pack.XzTar (packTarXz)
import Update.Process
  ( CommandRunner,
    Measure (..),
    ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
    productionCommandRunner,
  )
import Update.Runtime.Version (compareRuntimeVersions, parseRuntimeVersion)
import Update.Types (PackageKey)

-- | How the Bun deps tarball is packaged for Portage. @folder@ is what is
-- known about the folder that the ebuild compiles in: nothing, how to find it
-- in the clone, or its path relative to the clone.
data BunPackagingMode folder
  = -- | Top-level @bun-cache/@ only (e.g. ralph-tui). Ebuild re-runs
    -- @bun install --cache-dir@ at compile time.
    BunCache
  | -- | Repo-relative install tree (@node_modules@ layout) so Portage can
    -- skip @bun install@ entirely (e.g. opencode under network-sandbox).
    InstallTree folder
  deriving (Eq, Show, Functor, Foldable, Traversable)

-- | Package-specific packaging mode. @dev-util/opencode@ uses InstallTree;
-- other Bun packages keep BunCache.
bunPackagingModeFor :: PackageKey -> BunPackagingMode ()
bunPackagingModeFor key
  | isInstallTreePackage key = InstallTree ()
  | otherwise = BunCache

-- | InstallTree / @build.ts --compile@ packages (today opencode).
isBunCompilePinPackage :: PackageKey -> Bool
isBunCompilePinPackage = isInstallTreePackage

-- | Probed Bun minimum (ceilings, image gate, floor atoms) and optional
-- compile-pin exact version.
data BunProbe = BunProbe
  { bunProbeMinimum :: Text,
    bunProbeExactPin :: Maybe Text
  }
  deriving (Eq, Show)

-- | Minimum-only probe (no compile-pin exact).
minimumBunProbe :: Text -> BunProbe
minimumBunProbe ver = BunProbe {bunProbeMinimum = ver, bunProbeExactPin = Nothing}

-- | Injectable process steps for bun cache / install-tree construction.
data BunCacheOps = BunCacheOps
  { bcoClone :: Text -> Text -> FilePath -> IO (Either Text ()),
    bcoHostBunVersion :: IO (Either Text Text),
    -- | Packaging mode, clone directory, cache directory.
    bcoBunInstall :: BunPackagingMode FilePath -> FilePath -> FilePath -> IO (Either Text ()),
    -- | 'checkArm64Build': PV, compile folder, cache directory, scratch
    -- directory for the program.
    bcoCheckArm64 :: Text -> FilePath -> FilePath -> FilePath -> IO (Either Text ()),
    -- | @workDir@, relative entry paths, output tarball path.
    bcoTarXz :: FilePath -> [FilePath] -> FilePath -> IO (Either Text ()),
    -- | Free space on the temp filesystem, read after the clone.
    bcoFreeBytes :: ReadFreeBytes
  }

data BunCacheProgress = BunCacheProgress
  { bcpOnCloneStart :: IO (),
    bcpOnCloneDone :: IO (),
    bcpOnInstallStart :: IO (),
    -- | The arm64 build check starts. It is part of the install step.
    bcpOnArm64Start :: IO (),
    bcpOnInstallDone :: IO (),
    bcpOnCompressStart :: IO (),
    bcpOnCompressDone :: IO ()
  }

-- | Build bun cache ops over an injectable command runner (Unit heat surface).
--
-- @threads@ is the xz thread count @N@ for the deps pack (@xzOptValue@:
-- block size when @N > 1@).
-- @slot@ is the update's shared compress lock.
mkBunCacheOps :: Int -> PackSlot -> CommandRunner -> BunCacheOps
mkBunCacheOps threads slot run =
  BunCacheOps
    { bcoClone = gitCloneTag run,
      bcoHostBunVersion = hostBunVersion run,
      bcoBunInstall = bunInstallCache run,
      bcoCheckArm64 = checkArm64Build run,
      bcoTarXz = tarXzEntries threads slot run,
      bcoFreeBytes = getFreeBytes
    }

-- | Fallback ops. An update passes the resolved @--jobs@ count and its slot.
productionBunCacheOps :: PackSlot -> BunCacheOps
productionBunCacheOps slot = mkBunCacheOps 1 slot productionCommandRunner

hostBunVersion :: CommandRunner -> IO (Either Text Text)
hostBunVersion run = do
  res <-
    run
      ProcessRequest
        { prMode = ExecCmd "bun" ["--version"],
          prCwd = Nothing,
          prEnv = Nothing,
          prStdin = "",
          prMeasure = Timed
        }
  pure $
    if prExitCode res /= ExitSuccess
      then Left ("could not determine materialize image Bun version: " <> T.pack (prStderr res))
      else case parseBunVersionOutput (T.pack (prStdout res)) of
        Just v -> Right v
        Nothing ->
          Left
            ( "could not parse materialize image Bun version from: "
                <> T.strip (T.pack (prStdout res))
            )

parseBunVersionOutput :: Text -> Maybe Text
parseBunVersionOutput out =
  case [v | w <- T.words out, Just v <- [tok w]] of
    (v : _) -> Just v
    [] -> Nothing
  where
    tok w =
      let t = if "v" `T.isPrefixOf` w then T.drop 1 w else w
          core = T.takeWhile (\c -> c == '.' || isDigit c) t
       in case parseRuntimeVersion core of
            Just _ -> Just core
            Nothing -> Nothing

hostMeetsBunRequirement :: Text -> Text -> Maybe Bool
hostMeetsBunRequirement host required =
  case compareRuntimeVersions host required of
    Just LT -> Just False
    Just _ -> Just True
    Nothing -> Nothing

bunVersionTooOldMessage :: Text -> Text -> Text
bunVersionTooOldMessage host required =
  "materialize image Bun "
    <> host
    <> " is older than Bun requirement "
    <> required
    <> "; rebuild the materialize image with Bun at least "
    <> required

-- | Bun minimum from @package.json@: parseable @engines.bun@ wins; else
-- @packageManager@ form @bun@X.Y.Z@ (optional build metadata ignored).
parseEnginesBunFromPackageJson :: Text -> Maybe Text
parseEnginesBunFromPackageJson = fmap bunProbeMinimum . parseBunProbeFromPackageJson

-- | Minimum plus compile-pin exact from @package.json@.
parseBunProbeFromPackageJson :: Text -> Maybe BunProbe
parseBunProbeFromPackageJson body =
  case eitherDecode (BL.fromStrict (TE.encodeUtf8 body)) of
    Right val -> parseMaybe parseBunProbe val
    Left _ -> Nothing

-- | Parse @packageManager@ value @bun@X.Y.Z@ (optional leading @v@; strip
-- build metadata after @+@).
parsePackageManagerBun :: Text -> Maybe Text
parsePackageManagerBun raw =
  let t0 = T.strip raw
   in case T.stripPrefix "bun@" t0 of
        Nothing -> Nothing
        Just rest ->
          let noMeta = T.takeWhile (/= '+') rest
              noV =
                if "v" `T.isPrefixOf` noMeta
                  && T.length noMeta > 1
                  && isDigit (T.index noMeta 1)
                  then T.drop 1 noMeta
                  else noMeta
              core = T.takeWhile (\c -> c == '.' || isDigit c) noV
           in if isBunVersionToken core then Just core else Nothing

parseBunProbe :: Value -> Parser BunProbe
parseBunProbe =
  withObject "package.json" $ \o -> do
    mEngines <- o .:? "engines"
    mBunField <- case mEngines of
      Nothing -> pure Nothing
      Just eng -> withObject "engines" (.:? "bun") eng
    let mMin = parseBunEnginesMinimum =<< mBunField
        mBare = parseBareBunVersion =<< mBunField
    mPm <- o .:? "packageManager"
    let mPmVer = parsePackageManagerBun =<< mPm
        mMinimum = mMin <|> mPmVer
        mExact = mPmVer <|> mBare
    case mMinimum of
      Just v ->
        pure
          BunProbe
            { bunProbeMinimum = v,
              bunProbeExactPin = mExact
            }
      Nothing -> fail "no parseable engines.bun or packageManager bun@X.Y.Z"

-- | Bun @engines.bun@ minimum: bare @X.Y.Z@, optional leading @v@, or
-- @>=X.Y.Z@. Complex ranges (@^@, @||@, @<@, @*@) are unparseable.
parseBunEnginesMinimum :: Text -> Maybe Text
parseBunEnginesMinimum raw =
  let t0 = T.strip raw
   in if T.null t0
        then Nothing
        else
          let t1
                | ">=" `T.isPrefixOf` t0 = T.strip (T.drop 2 t0)
                | otherwise = t0
              t2 = stripLeadingV t1
           in if isBunVersionToken t2 then Just t2 else Nothing

-- | Bare @X.Y.Z@ (optional leading @v@) with no range operator.
parseBareBunVersion :: Text -> Maybe Text
parseBareBunVersion raw =
  let t0 = T.strip raw
   in if T.null t0
        || any (`T.isInfixOf` t0) [">=", "^", "<", "*", "||", "~"]
        || " " `T.isInfixOf` t0
        then Nothing
        else
          let t1 = stripLeadingV t0
           in if isBunVersionToken t1 then Just t1 else Nothing

stripLeadingV :: Text -> Text
stripLeadingV t1 =
  if "v" `T.isPrefixOf` t1
    && T.length t1 > 1
    && isDigit (T.index t1 1)
    then T.drop 1 t1
    else t1

isBunVersionToken :: Text -> Bool
isBunVersionToken t =
  let parts = T.splitOn "." t
   in not (null parts)
        && all (\p -> not (T.null p) && T.all isDigit p) parts
        && length parts <= 3

-- | Clone tag → require bun.lock → find the compile folder → bun install →
-- pack per 'BunPackagingMode'. An 'InstallTree' must also build for arm64
-- before it is packed. Clone and bun-cache live under unit @workDir@; tarball
-- under @outDir@.
buildBunDepsTarball ::
  BunCacheOps ->
  BunCacheProgress ->
  -- | An 'InstallTree' looks for its compile folder in the clone.
  BunPackagingMode (FilePath -> IO (Either Text FilePath)) ->
  Text ->
  Text ->
  Text ->
  Text ->
  Text ->
  -- | Unit @work/@ (clone + bun-cache).
  FilePath ->
  -- | Unit @out/@ (staged tarball).
  FilePath ->
  FilePath ->
  IO (Either Text FilePath)
buildBunDepsTarball ops progress mode owner repo prefix pv bunReq workDir outDir tarballName = do
  hostResult <- bcoHostBunVersion ops
  case hostResult of
    Left err -> pure (Left err)
    Right host ->
      case hostMeetsBunRequirement host bunReq of
        Just False -> pure (Left (bunVersionTooOldMessage host bunReq))
        Nothing ->
          pure $
            Left
              ( "could not compare materialize image Bun "
                  <> host
                  <> " to engines.bun "
                  <> bunReq
              )
        Just True -> do
          createDirectoryIfMissing True workDir
          createDirectoryIfMissing True outDir
          let cloneDir = workDir </> "src"
              cacheDir = workDir </> "bun-cache"
              tag = versionTag prefix pv
              url = githubCloneUrl owner repo
          createDirectoryIfMissing True cacheDir
          bcpOnCloneStart progress
          cloned <- bcoClone ops url tag cloneDir
          case cloned of
            Left err -> pure (Left err)
            Right () -> do
              bcpOnCloneDone progress
              runExceptT $ do
                ExceptT $ checkPostCloneForClass (bcoFreeBytes ops) spaceClass cloneDir
                hasLock <- lift $ doesFileExist (cloneDir </> "bun.lock")
                unless hasLock $
                  throwE
                    "bun.lock missing at repository root; \
                    \DepsAndAssets Bun requires a root bun.lock"
                located <- ExceptT $ sequenceA <$> traverse ($ cloneDir) mode
                lift $ bcpOnInstallStart progress
                ExceptT $ bcoBunInstall ops located cloneDir cacheDir
                for_ located $ \folder -> do
                  lift $ bcpOnArm64Start progress
                  ExceptT $ bcoCheckArm64 ops pv (cloneDir </> folder) cacheDir (workDir </> "arm64-check")
                lift $ bcpOnInstallDone progress
                (tarWorkDir, entries) <- ExceptT $ packAfterInstall located workDir cloneDir cacheDir
                let outPath = outDir </> tarballName
                lift $ bcpOnCompressStart progress
                ExceptT $ bcoTarXz ops tarWorkDir entries outPath
                lift $ bcpOnCompressDone progress
                pure outPath
  where
    spaceClass = case mode of
      BunCache -> FullNpmBun
      InstallTree _ -> FullInstallTree

-- | Resolve tar work directory and relative members after a successful install.
packAfterInstall ::
  BunPackagingMode folder ->
  FilePath ->
  FilePath ->
  FilePath ->
  IO (Either Text (FilePath, [FilePath]))
packAfterInstall BunCache tmp _cloneDir cacheDir = do
  rewritten <- rewriteBunCacheSymlinks cacheDir
  pure $ case rewritten of
    Left err -> Left err
    Right () -> Right (tmp, ["bun-cache"])
-- InstallTree uses the shared hermetic tar only (no bun-cache alias rewrite).
packAfterInstall (InstallTree _) _tmp cloneDir _cacheDir = do
  entries <- collectInstallTreeEntries cloneDir
  pure $
    case entries of
      [] ->
        Left
          "InstallTree packaging found no node_modules under the clone; \
          \bun install may have produced an empty tree"
      _ -> Right (cloneDir, entries)

-- | Repo-relative @node_modules@ directories (not nested under another
-- @node_modules@). Sorted for stable tar member order.
collectInstallTreeEntries :: FilePath -> IO [FilePath]
collectInstallTreeEntries root = sort <$> findNodeModules root ""
  where
    skipName n =
      n `elem` [".git", ".hg", ".svn", "dist", "coverage", ".turbo", ".cache"]

    findNodeModules :: FilePath -> FilePath -> IO [FilePath]
    findNodeModules base rel = do
      let absDir = if null rel then base else base </> rel
      names <- listDirectory absDir
      let nmRel =
            [ if null rel then "node_modules" else rel </> "node_modules"
            | "node_modules" `elem` names
            ]
      children <-
        forM [n | n <- names, n /= "node_modules", not (skipName n)] $ \n -> do
          let childRel = if null rel then n else rel </> n
          isDir <- doesDirectoryExist (base </> childRel)
          if isDir
            then findNodeModules base childRel
            else pure []
      pure (nmRel ++ concat children)

-- | Rewrite absolute @bun-cache/@ alias symlinks to posix-relative in-tree
-- targets. Hard-fails if any absolute link remains or a rewritten target is
-- missing from the tree.
rewriteBunCacheSymlinks :: FilePath -> IO (Either Text ())
rewriteBunCacheSymlinks cacheRoot = do
  exists <- doesDirectoryExist cacheRoot
  if not exists
    then
      pure $
        Left
          ( "bun-cache directory missing at "
              <> T.pack cacheRoot
          )
    else do
      absRoot <- makeAbsolute cacheRoot
      rewritten <- rewriteWalk absRoot absRoot
      case rewritten of
        Left err -> pure (Left err)
        Right () -> verifyNoAbsolute absRoot absRoot

rewriteWalk :: FilePath -> FilePath -> IO (Either Text ())
rewriteWalk root dir = do
  names <- listDirectory dir
  foldM
    ( \acc name ->
        case acc of
          Left err -> pure (Left err)
          Right () -> do
            let p = dir </> name
            isLink <- pathIsSymbolicLink p
            if isLink
              then rewriteOne root p
              else do
                isDir <- doesDirectoryExist p
                if isDir then rewriteWalk root p else pure (Right ())
    )
    (Right ())
    names

rewriteOne :: FilePath -> FilePath -> IO (Either Text ())
rewriteOne root linkPath = do
  target <- getSymbolicLinkTarget linkPath
  if not (isAbsolute target)
    then pure (Right ())
    else do
      mDest <- resolveInTree root target
      case mDest of
        Nothing ->
          pure $
            Left
              ( "bun-cache symlink "
                  <> T.pack linkPath
                  <> " points at "
                  <> T.pack target
                  <> " which is not in the bun-cache tree"
              )
        Just dest -> do
          present <- pathPresent dest
          if not present
            then
              pure $
                Left
                  ( "bun-cache rewritten target missing: "
                      <> T.pack dest
                      <> " (from "
                      <> T.pack linkPath
                      <> ")"
                  )
            else do
              let rel = relativeUnder (takeDirectory linkPath) dest
              if isAbsolute rel || null rel
                then
                  pure $
                    Left
                      ( "bun-cache could not compute a relative target for "
                          <> T.pack linkPath
                      )
                else do
                  removeFile linkPath
                  createFileLink rel linkPath
                  pure (Right ())

resolveInTree :: FilePath -> FilePath -> IO (Maybe FilePath)
resolveInTree root target = do
  let under = if pathIsUnder root target then Just (normalise target) else Nothing
  case under of
    Just dest -> do
      ok <- pathPresent dest
      if ok then pure (Just dest) else trySuffix
    Nothing -> trySuffix
  where
    trySuffix = do
      let rel = dropBunCachePrefix target
          dest = normalise (root </> rel)
      ok <- pathPresent dest
      if ok && pathIsUnder root dest
        then pure (Just dest)
        else pure Nothing

dropBunCachePrefix :: FilePath -> FilePath
dropBunCachePrefix target =
  case break (== "bun-cache") (splitDirectories target) of
    (_, "bun-cache" : rest@(_ : _)) -> joinPath rest
    _ -> takeFileName target

pathIsUnder :: FilePath -> FilePath -> Bool
pathIsUnder root path =
  let nRoot = addTrailingPathSeparator (normalise root)
      nPath = normalise path
   in nRoot `isPrefixOf` nPath || equalFilePath root path

-- | Relative path from @fromDir@ to @dest@ using path components.
-- 'makeRelative' is not safe here: @gifwrap@ is a string prefix of
-- @gifwrap@0.10.1@@@1@ without a trailing separator.
relativeUnder :: FilePath -> FilePath -> FilePath
relativeUnder fromDir dest =
  let fromParts = splitDirectories (normalise fromDir)
      destParts = splitDirectories (normalise dest)
      common = length (takeWhile id (zipWith equalFilePath fromParts destParts))
      ups = replicate (length fromParts - common) ".."
      downs = drop common destParts
   in case ups ++ downs of
        [] -> "."
        parts -> joinPath parts

pathPresent :: FilePath -> IO Bool
pathPresent p = do
  exists <- doesPathExist p
  if exists
    then pure True
    else do
      eLink <- try (pathIsSymbolicLink p) :: IO (Either IOException Bool)
      pure (fromRight False eLink)

verifyNoAbsolute :: FilePath -> FilePath -> IO (Either Text ())
verifyNoAbsolute root dir = do
  names <- listDirectory dir
  foldM
    ( \acc name ->
        case acc of
          Left err -> pure (Left err)
          Right () -> do
            let p = dir </> name
            isLink <- pathIsSymbolicLink p
            if isLink
              then do
                target <- getSymbolicLinkTarget p
                if isAbsolute target
                  then
                    pure $
                      Left
                        ( "bun-cache symlink still absolute after rewrite: "
                            <> T.pack p
                            <> " -> "
                            <> T.pack target
                        )
                  else do
                    let dest = normalise (takeDirectory p </> target)
                    present <- pathPresent dest
                    if not present
                      then
                        pure $
                          Left
                            ( "bun-cache relative symlink target missing: "
                                <> T.pack p
                                <> " -> "
                                <> T.pack target
                            )
                      else pure (Right ())
              else do
                isDir <- doesDirectoryExist p
                if isDir then verifyNoAbsolute root p else pure (Right ())
    )
    (Right ())
    names

gitCloneTag :: CommandRunner -> Text -> Text -> FilePath -> IO (Either Text ())
gitCloneTag run url tag dest = do
  res <-
    run
      ProcessRequest
        { prMode =
            ExecCmd
              "git"
              [ "clone",
                "--depth",
                "1",
                "--branch",
                T.unpack tag,
                T.unpack url,
                dest
              ],
          prCwd = Nothing,
          prEnv = Nothing,
          prStdin = "",
          prMeasure = Timed
        }
  pure $
    if prExitCode res == ExitSuccess
      then Right ()
      else Left ("git clone failed: " <> T.pack (prStderr res))

-- | Either install covers more than the building machine, so that one asset
-- serves every architecture. A 'BunCache' holds the lockfile's Linux packages
-- for every CPU. An 'InstallTree' holds those for amd64 and arm64, and only
-- what the repository root and the compile folder need; Bun follows
-- dependencies into other workspace folders by itself.
bunInstallCache :: CommandRunner -> BunPackagingMode FilePath -> FilePath -> FilePath -> IO (Either Text ())
bunInstallCache run mode cloneDir cacheDir = do
  res <-
    run
      ProcessRequest
        { prMode =
            ExecCmd
              "bun"
              ( [ "install",
                  "--frozen-lockfile",
                  "--cache-dir",
                  cacheDir
                ]
                  <> scope
              ),
          prCwd = Just cloneDir,
          prEnv = Nothing,
          prStdin = "",
          prMeasure = Timed
        }
  pure $
    if prExitCode res == ExitSuccess
      then Right ()
      else Left ("bun install failed: " <> T.pack (prStderr res))
  where
    scope = case mode of
      BunCache -> ["--os", "linux", "--cpu", "*"]
      InstallTree folder ->
        ["--os", "linux", "--cpu", "x64", "--cpu", "arm64", "--filter", "./", "--filter", "./" <> folder]

-- | Build opencode's arm64 program from the installed packages, to find
-- packages that only arm64 needs and the asset lacks. The program is not run,
-- and the scratch directory is gone afterwards. Bun downloads its own arm64
-- program into the cache directory for this.
--
-- This check is temporary: 'Smoke.Type.testsArm64OnAmd64' ends it.
checkArm64Build :: CommandRunner -> Text -> FilePath -> FilePath -> FilePath -> IO (Either Text ())
checkArm64Build run pv compileDir cacheDir scratchDir =
  build `finally` removePathForcibly scratchDir
  where
    build = do
      res <-
        run
          ProcessRequest
            { prMode =
                ExecCmd
                  "bun"
                  [ "--bun",
                    "./script/build.ts",
                    "--skip-install",
                    "--skip-ripgrep",
                    "--skip-web-ui",
                    "--outdir=" <> scratchDir
                  ],
              prCwd = Just compileDir,
              prEnv =
                Just
                  [ ("OPENCODE_TARGET", "linux-arm64"),
                    ("OPENCODE_VERSION", T.unpack pv),
                    ("OPENCODE_CHANNEL", "prod"),
                    ("OPENCODE_DISABLE_MODELS_FETCH", "1"),
                    ("NODE_OPTIONS", "--max-old-space-size=4096"),
                    ("BUN_INSTALL_CACHE_DIR", cacheDir)
                  ],
              prStdin = "",
              prMeasure = Timed
            }
      let failure reason = Left ("arm64 build failed: " <> reason <> "; end of its output:\n" <> endOf res)
      case prExitCode res of
        ExitFailure n -> pure (failure ("exit code " <> T.pack (show n)))
        ExitSuccess -> do
          built <- hasArm64Program scratchDir
          pure (if built then Right () else failure "it wrote no arm64 program")
    -- The script's errors go to stderr, so they come last.
    endOf res =
      let output = filter (not . T.null) (map T.stripEnd (T.lines (T.pack (prStdout res <> "\n" <> prStderr res))))
       in T.takeEnd 2000 (T.intercalate "\n" (drop (length output - 12) output))

-- | Whether @path@ is an arm64 program or a directory with one below it.
hasArm64Program :: FilePath -> IO Bool
hasArm64Program path = do
  isDir <- doesDirectoryExist path
  if isDir
    then or <$> (mapM (hasArm64Program . (path </>)) =<< listDirectory path)
    else do
      isFile <- doesFileExist path
      mayRun <- if isFile then executable <$> getPermissions path else pure False
      if mayRun
        then isArm64Program <$> withBinaryFile path ReadMode (`BS.hGet` 20)
        else pure False

-- | A 64-bit little-endian ELF header with an executable type (fixed or
-- position-independent) for the AArch64 machine.
isArm64Program :: BS.ByteString -> Bool
isArm64Program header =
  BS.take 6 header == BS.pack [0x7f, 0x45, 0x4c, 0x46, 2, 1]
    && BS.drop 16 header `elem` [BS.pack [kind, 0, 0xb7, 0] | kind <- [2, 3]]

tarXzEntries :: Int -> PackSlot -> CommandRunner -> FilePath -> [FilePath] -> FilePath -> IO (Either Text ())
tarXzEntries threads slot run workDir =
  packTarXz run slot threads "tar xz bun deps failed" (Just workDir) Nothing
