{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

-- | Vendor the Cargo git packages of a Storytold craft app into the crates
-- tarball stage, one directory source per locked git revision.
--
-- Each locked git source (URL, reference kind, reference, commit) gets its own
-- throwaway project whose dependencies are that source's packages. A
-- @cargo vendor@ run of the throwaway normalizes their manifests, and the
-- output is pruned to that source's packages under
-- @cargo_home/git/<repo>-<commit8>/@. @cargo_home/git/sources.toml@ replaces
-- each git source with its directory.
--
-- A package in 'repoFileTable' builds from files elsewhere in its repository.
-- Its source keeps the repository layout, with those files beside it.
module Update.Cargo.GitVendor
  ( GitRefKind (..),
    GitSource (..),
    GitPackage (..),
    SourceGroup (..),
    parseGitSourceGroups,
    sourceDirName,
    renderSourcesToml,
    throwawayManifest,
    duplicateReport,
    outsideLiterals,
    vendorGitSources,
    checkVendoredOffline,
    tarballMembers,
    checkReuseVendoredLayout,
    gitVendorLogName,
    copyPath,
  )
where

import Control.Applicative ((<|>))
import Control.Exception (IOException, try)
import Control.Monad (filterM, forM, forM_, unless, when)
import Data.Bifunctor (first)
import Data.ByteString qualified as BS
import Data.Char (chr, digitToInt, isAlphaNum, isHexDigit)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.List (isPrefixOf, sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, listToMaybe, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Metrics.Core (Metrics)
import Metrics.Process (wallClockProc)
import System.Directory
  ( copyFile,
    createDirectoryIfMissing,
    doesDirectoryExist,
    doesFileExist,
    doesPathExist,
    listDirectory,
    makeAbsolute,
    removeDirectoryRecursive,
    removeFile,
    renameDirectory,
  )
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath (isRelative, normalise, splitDirectories, takeDirectory, takeFileName, (</>))
import System.Process (readProcessWithExitCode)
import Toml (Table, Value, forgetTableAnns, parse)
import Toml.Pretty (prettyToml)
import Toml.Semantics.Types (Table' (MkTable), pattern Bool, pattern List, pattern Table, pattern Text)
import Update.Cargo.Lock (isGitCommit)
import Update.Process
  ( CommandRunner,
    Measure (..),
    ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
  )

-- | How a lock git source selects its commit.
data GitRefKind = RefRev | RefBranch | RefTag | RefDefault
  deriving (Eq, Ord, Show)

-- | One locked git source: URL, reference kind and text as the lock records
-- them, and the resolved commit.
data GitSource = GitSource
  { gsUrl :: Text,
    gsKind :: GitRefKind,
    gsRef :: Text,
    gsCommit :: Text
  }
  deriving (Eq, Ord, Show)

data GitPackage = GitPackage
  { gpName :: Text,
    gpVersion :: Text
  }
  deriving (Eq, Ord, Show)

-- | A git source with its locked packages and its @[[patch.unused]]@ targets.
data SourceGroup = SourceGroup
  { sgSource :: GitSource,
    sgLocked :: [GitPackage],
    sgUnused :: [GitPackage]
  }
  deriving (Eq, Show)

------------------------------------------------------------------------
-- Lock parsing

-- | Group lock git packages, and @[[patch.unused]]@ git entries, by source.
-- Groups come in sorted source order; packages are sorted within a group.
parseGitSourceGroups :: Text -> Either Text [SourceGroup]
parseGitSourceGroups body = do
  lock <- first (const "invalid Cargo.lock TOML") (forgetTableAnns <$> parse body)
  locked <- entriesAt "package" (tableLookup "package" lock)
  unused <- case tableLookup "patch" lock of
    Nothing -> Right []
    Just (Table patch) -> entriesAt "patch.unused" (tableLookup "unused" patch)
    Just _ -> Left "invalid Cargo.lock patch table"
  let groups =
        Map.fromListWith
          (\(a, b) (c, d) -> (Set.union a c, Set.union b d))
          ( [(src, (Set.singleton pkg, Set.empty)) | (src, pkg) <- locked]
              <> [(src, (Set.empty, Set.singleton pkg)) | (src, pkg) <- unused]
          )
  Right
    [ SourceGroup src (Set.toAscList ls) (Set.toAscList (Set.difference us ls))
    | (src, (ls, us)) <- Map.toAscList groups
    ]
  where
    entriesAt label value = case value of
      Nothing -> Right []
      Just (List entries) -> catMaybes <$> traverse (readEntry label) entries
      Just _ -> Left ("invalid Cargo.lock " <> label <> " array")
    readEntry label (Table fields) =
      case (tableLookup "name" fields, tableLookup "version" fields, tableLookup "source" fields) of
        (Just (Text name), Just (Text version), Just (Text source))
          | "git+" `T.isPrefixOf` source -> do
              src <- parseGitSourceId source
              Right (Just (src, GitPackage name version))
        (Just (Text _), Just (Text _), _) -> Right Nothing
        _ -> Left ("invalid Cargo.lock " <> label <> " entry")
    readEntry label _ = Left ("invalid Cargo.lock " <> label <> " entry")

-- | @git+<url>[?rev=|branch=|tag=<ref>]#<commit>@ from a lock @source@.
parseGitSourceId :: Text -> Either Text GitSource
parseGitSourceId source = do
  let git = T.drop (T.length ("git+" :: Text)) source
      (location, fragment) = T.breakOn "#" git
      (url, query) = T.breakOn "?" location
      commit = T.drop 1 fragment
  unless (not (T.null url) && isGitCommit commit) $
    Left ("invalid Cargo.lock git source " <> source)
  (kind, ref) <- case T.breakOn "=" (T.drop 1 query) of
    ("", "") -> Right (RefDefault, "")
    ("rev", value) -> Right (RefRev, percentDecode (T.drop 1 value))
    ("branch", value) -> Right (RefBranch, percentDecode (T.drop 1 value))
    ("tag", value) -> Right (RefTag, percentDecode (T.drop 1 value))
    _ -> Left ("unsupported Cargo.lock git reference in " <> source)
  Right (GitSource url kind ref commit)

percentDecode :: Text -> Text
percentDecode = T.pack . go . T.unpack
  where
    go ('%' : a : b : rest)
      | isHexDigit a && isHexDigit b = chr (digitToInt a * 16 + digitToInt b) : go rest
    go (c : rest) = c : go rest
    go [] = []

-- | @<repo>-<commit8>@: the last URL path segment without @.git@, then the
-- first eight hex digits of the commit.
sourceDirName :: GitSource -> Text
sourceDirName src =
  let segments = filter (not . T.null) (T.splitOn "/" (gsUrl src))
      repo = maybe "git" (\s -> fromMaybe s (T.stripSuffix ".git" s)) (lastMaybe segments)
   in repo <> "-" <> T.take 8 (gsCommit src)
  where
    lastMaybe xs = if null xs then Nothing else Just (last xs)

------------------------------------------------------------------------
-- Repository files

-- | Files a git package builds from outside its own directory. Paths are
-- relative to the repository root.
data RepoFiles = RepoFiles
  { rfPackagePath :: FilePath,
    rfExtraPaths :: [FilePath]
  }

-- | Packages vendored in their repository's layout, by package name.
repoFileTable :: Map.Map Text RepoFiles
repoFileTable =
  Map.fromList
    [ -- Its build script compiles ../../src/harfbuzz-subset.cc.
      ("harfbuzz-subset-sys", RepoFiles "rust/harfbuzz-subset-sys" ["src", "COPYING"])
    ]

groupRepoFiles :: SourceGroup -> Maybe RepoFiles
groupRepoFiles group =
  listToMaybe (mapMaybe ((`Map.lookup` repoFileTable) . gpName) (sgLocked group <> sgUnused group))

-- | The source's package directory under @cargo_home/git/@: its revision
-- directory, or the listed package's parent directory below that.
sourcePackageDir :: SourceGroup -> FilePath
sourcePackageDir group =
  let base = T.unpack (sourceDirName (sgSource group))
   in maybe base ((base </>) . takeDirectory . rfPackagePath) (groupRepoFiles group)

------------------------------------------------------------------------
-- Rendering

-- | The @cargo_home/git/sources.toml@ fragment, one replacement pair per
-- source in sorted order. Directories use the @\@ECARGO_HOME\@@ placeholder.
renderSourcesToml :: [SourceGroup] -> Text
renderSourcesToml groups =
  T.intercalate "\n" (zipWith entry [0 :: Int ..] (sortOn sgSource groups))
  where
    entry i group =
      let name = "mndz-git-" <> T.pack (show i)
          src = sgSource group
       in T.unlines
            ( ["[source." <> name <> "]", "git = " <> tomlString (gsUrl src)]
                <> [key <> " = " <> tomlString (gsRef src) | Just key <- [refKey (gsKind src)]]
                <> [ "replace-with = " <> tomlString (name <> "-dir"),
                     "",
                     "[source." <> name <> "-dir]",
                     "directory = " <> tomlString ("@ECARGO_HOME@/git/" <> T.pack (sourcePackageDir group))
                   ]
            )

refKey :: GitRefKind -> Maybe Text
refKey RefRev = Just "rev"
refKey RefBranch = Just "branch"
refKey RefTag = Just "tag"
refKey RefDefault = Nothing

tomlString :: Text -> Text
tomlString t = "\"" <> T.concatMap escape t <> "\""
  where
    escape '"' = "\\\""
    escape '\\' = "\\\\"
    escape '\n' = "\\n"
    escape '\t' = "\\t"
    escape '\r' = "\\r"
    escape c = T.singleton c

-- | Throwaway manifest for one source: each package as an exact-version,
-- no-default-features git dependency, an empty @[workspace]@, and the root
-- manifest's @[patch]@ table with relative @path@ values made absolute
-- against @lockRoot@.
throwawayManifest :: FilePath -> Maybe Table -> GitSource -> [GitPackage] -> Text
throwawayManifest lockRoot rootPatch src pkgs =
  T.pack (show (prettyToml manifest)) <> "\n"
  where
    manifest =
      table $
        [ ( "package",
            Table
              ( table
                  [ ("name", Text "mndz-git-vendor"),
                    ("version", Text "0.0.0"),
                    ("edition", Text "2021"),
                    ("publish", Bool False)
                  ]
              )
          ),
          ("dependencies", Table (table (zipWith dep [0 :: Int ..] pkgs))),
          ("workspace", Table (table []))
        ]
          <> [("patch", Table (absolutizePaths lockRoot patch)) | Just patch <- [rootPatch]]
    dep i pkg =
      ( "d" <> T.pack (show i),
        Table
          ( table $
              [ ("package", Text (gpName pkg)),
                ("version", Text ("=" <> gpVersion pkg)),
                ("default-features", Bool False),
                ("git", Text (gsUrl src))
              ]
                <> [(key, Text (gsRef src)) | Just key <- [refKey (gsKind src)]]
          )
      )

absolutizePaths :: FilePath -> Table -> Table
absolutizePaths lockRoot (MkTable sources) = MkTable (Map.map (fmap perSource) sources)
  where
    perSource (Table (MkTable deps)) = Table (MkTable (Map.map (fmap perDep) deps))
    perSource v = v
    perDep (Table (MkTable fields)) = Table (MkTable (Map.adjust (fmap absPath) "path" fields))
    perDep v = v
    absPath (Text p)
      | isRelative (T.unpack p) = Text (T.pack (normalise (lockRoot </> T.unpack p)))
    absPath v = v

table :: [(Text, Value)] -> Table
table kvs = MkTable (Map.fromList [(k, ((), v)) | (k, v) <- kvs])

tableLookup :: Text -> Table -> Maybe Value
tableLookup key (MkTable fields) = snd <$> Map.lookup key fields

------------------------------------------------------------------------
-- Failure reports

-- | Cargo's "found duplicate version of package" error, as package, version,
-- and the two sources it names.
duplicateReport :: Text -> Maybe (Text, Text, Text, Text)
duplicateReport stderr = do
  (_, rest) <- breakOnMaybe "found duplicate version of package `" stderr
  let (pkgVer, _) = T.breakOn "`" rest
  (name, version) <- case T.words pkgVer of
    [n, v] -> Just (n, fromMaybe v (T.stripPrefix "v" v))
    _ -> Nothing
  let sourceLine n =
        listToMaybe
          [ T.strip s
          | ln <- T.lines rest,
            Just s <- [T.stripPrefix ("source " <> n <> ":") (T.strip ln)]
          ]
  s1 <- sourceLine "1"
  s2 <- sourceLine "2"
  Just (name, version, s1, s2)
  where
    breakOnMaybe needle hay =
      let (pre, post) = T.breakOn needle hay
       in if T.null post then Nothing else Just (pre, T.drop (T.length needle) post)

-- | Log basename in the unit directory, beside @work/@ and @out/@.
gitVendorLogName :: FilePath
gitVendorLogName = "git-vendor.log"

firstErrorLine :: Text -> Text
firstErrorLine err =
  let ls = filter (not . T.null) (map T.strip (T.lines err))
   in fromMaybe "no error output" $
        listToMaybe [l | l <- ls, "error" `T.isInfixOf` T.toCaseFold l] <|> listToMaybe ls

describeSource :: GitSource -> Text
describeSource src =
  gsUrl src <> case refKey (gsKind src) of
    Just key -> " " <> key <> " " <> gsRef src
    Nothing -> " default branch at " <> gsCommit src

------------------------------------------------------------------------
-- Vendoring

data Paths = Paths
  { pLockRoot :: FilePath,
    pGentoo :: FilePath,
    pGitOut :: FilePath,
    pWork :: FilePath,
    pLog :: FilePath
  }

-- | One cargo run kept for @git-vendor.log@.
data Transcript = Transcript Text ProcessResult

-- | Vendor every git source in @lockRoot/Cargo.lock@ into
-- @stageDir/cargo_home/git/@ and write @sources.toml@ there. The registry
-- crates must already be staged under @stageDir/cargo_home/gentoo/@. A lock
-- with no git package leaves no @cargo_home/git/@. A failure writes
-- @git-vendor.log@ in the unit directory; success leaves none.
vendorGitSources :: CommandRunner -> FilePath -> FilePath -> IO (Either Text ())
vendorGitSources run lockRoot0 stageDir0 = do
  lockRoot <- makeAbsolute lockRoot0
  stageDir <- makeAbsolute stageDir0
  let unitDir = takeDirectory (takeDirectory stageDir)
      paths =
        Paths
          { pLockRoot = lockRoot,
            pGentoo = stageDir </> "cargo_home" </> "gentoo",
            pGitOut = stageDir </> "cargo_home" </> "git",
            pWork = takeDirectory stageDir </> "git-vendor",
            pLog = unitDir </> gitVendorLogName
          }
  removeIfExists (pLog paths)
  lockBody <- TIO.readFile (lockRoot </> "Cargo.lock")
  case parseGitSourceGroups lockBody of
    Left err -> pure (Left ("cargo git vendor failed: " <> err))
    Right [] -> pure (Right ())
    Right groups -> do
      rootBody <- TIO.readFile (lockRoot </> "Cargo.toml")
      case rootPatchTable rootBody of
        Left err -> pure (Left ("cargo git vendor failed: " <> err))
        Right rootPatch -> do
          case dirNameClash groups of
            Just err -> pure (Left ("cargo git vendor failed: " <> err))
            Nothing -> do
              transcripts <- newIORef []
              resetDir (pWork paths)
              writeHomes paths
              env <- vendorEnv
              -- Stop at the first failing source.
              let loop [] = pure (Right ())
                  loop ((i, group) : rest) = do
                    vendored <- vendorGroup run env transcripts paths rootPatch i group
                    res <- case vendored of
                      Left err -> pure (Left err)
                      Right () -> completeGroup paths group
                    case res of
                      Left err -> pure (Left err)
                      Right () -> loop rest
              result <- loop (zip [0 :: Int ..] groups)
              case result of
                Left err -> do
                  logged <- readIORef transcripts
                  Left <$> failWithLog (pLog paths) (reverse logged) err
                Right () -> do
                  TIO.writeFile
                    (pGitOut paths </> "sources.toml")
                    (renderSourcesToml groups)
                  removeIfExistsDir (pWork paths)
                  pure (Right ())

-- | Two sources whose directory names match must share a commit.
dirNameClash :: [SourceGroup] -> Maybe Text
dirNameClash groups =
  listToMaybe
    [ "sources " <> describeSource a <> " and " <> describeSource b <> " map to directory " <> sourceDirName a
    | (i, a) <- indexed,
      (j, b) <- indexed,
      i < j,
      sourceDirName a == sourceDirName b,
      gsCommit a /= gsCommit b
    ]
  where
    indexed = zip [0 :: Int ..] (map sgSource groups)

rootPatchTable :: Text -> Either Text (Maybe Table)
rootPatchTable body = do
  root <- first (const "invalid root Cargo.toml TOML") (forgetTableAnns <$> parse body)
  case tableLookup "patch" root of
    Nothing -> Right Nothing
    Just (Table patch) -> Right (Just patch)
    Just _ -> Left "invalid root Cargo.toml patch table"

-- | Cargo homes: @staged@ replaces crates-io with the staged registry crates;
-- @online@ resolves registry crates from crates.io.
writeHomes :: Paths -> IO ()
writeHomes paths = do
  let staged = pWork paths </> "home-staged"
      online = pWork paths </> "home-online"
  createDirectoryIfMissing True staged
  createDirectoryIfMissing True online
  TIO.writeFile (staged </> "config.toml") (stagedRegistryConfig (pGentoo paths) <> gitCliConfig)
  TIO.writeFile (online </> "config.toml") gitCliConfig

stagedRegistryConfig :: FilePath -> Text
stagedRegistryConfig gentoo =
  T.unlines
    [ "[source.crates-io]",
      "replace-with = \"mndz-staged\"",
      "",
      "[source.mndz-staged]",
      "directory = " <> tomlString (T.pack gentoo),
      ""
    ]

gitCliConfig :: Text
gitCliConfig = T.unlines ["[net]", "git-fetch-with-cli = true"]

vendorEnv :: IO [(String, String)]
vendorEnv = do
  env0 <- getEnvironment
  pure (("RUSTC_BOOTSTRAP", "1") : filter ((`notElem` ["RUSTC_BOOTSTRAP", "CARGO_HOME"]) . fst) env0)

data Attempt = WithStagedLock | Online

vendorGroup ::
  CommandRunner ->
  [(String, String)] ->
  IORef [Transcript] ->
  Paths ->
  Maybe Table ->
  Int ->
  SourceGroup ->
  IO (Either Text ())
vendorGroup run env transcripts paths rootPatch i group = do
  let src = sgSource group
      locked = sgLocked group
      unused = sgUnused group
      target = pGitOut paths </> sourcePackageDir group
      attempt name kind pkgs = do
        let dir = pWork paths </> ("t" <> show i <> "-" <> name)
        res <- runThrowaway run env transcripts paths rootPatch dir kind src pkgs
        case res of
          Left r -> pure (Left r)
          Right () -> Right <$> pruneInto (dir </> "vendor") target pkgs <* removeIfExistsDir dir
  createDirectoryIfMissing True target
  firstTry <- attempt "all" WithStagedLock (locked <> unused)
  case firstTry of
    Right pruned -> pure pruned
    Left r
      | null unused -> pure (Left (vendorFailure src r))
      | otherwise -> do
          lockedTry <-
            if null locked
              then pure (Right (Right ()))
              else attempt "locked" WithStagedLock locked
          case lockedTry of
            Left r2 -> pure (Left (vendorFailure src r2))
            Right (Left err) -> pure (Left err)
            Right (Right ()) -> do
              onlineTry <- attempt "unused" Online unused
              pure $ case onlineTry of
                Left r3 -> Left (vendorFailure src r3)
                Right pruned -> pruned

vendorFailure :: GitSource -> ProcessResult -> Text
vendorFailure src r =
  let err = T.pack (prStderr r)
   in case duplicateReport err of
        Just (name, version, s1, s2) ->
          "cargo git vendor failed: duplicate package "
            <> name
            <> " "
            <> version
            <> " from two sources: "
            <> s1
            <> " and "
            <> s2
        Nothing ->
          "cargo git vendor failed: " <> describeSource src <> ": " <> firstErrorLine err

runThrowaway ::
  CommandRunner ->
  [(String, String)] ->
  IORef [Transcript] ->
  Paths ->
  Maybe Table ->
  FilePath ->
  Attempt ->
  GitSource ->
  [GitPackage] ->
  IO (Either ProcessResult ())
runThrowaway run env transcripts paths rootPatch dir kind src pkgs = do
  resetDir dir
  createDirectoryIfMissing True (dir </> "src")
  TIO.writeFile (dir </> "src" </> "lib.rs") ""
  TIO.writeFile (dir </> "Cargo.toml") (throwawayManifest (pLockRoot paths) rootPatch src pkgs)
  home <- case kind of
    WithStagedLock -> do
      BS.readFile (pLockRoot paths </> "Cargo.lock") >>= BS.writeFile (dir </> "Cargo.lock")
      pure (pWork paths </> "home-staged")
    Online -> pure (pWork paths </> "home-online")
  let args = ["vendor", "--respect-source-config", "-Zgit=shallow-deps", "vendor"]
  res <-
    run
      ProcessRequest
        { prMode = ExecCmd "cargo" args,
          prCwd = Just dir,
          prEnv = Just (("CARGO_HOME", home) : env),
          prStdin = "",
          prMeasure = Timed
        }
  modifyIORef'
    transcripts
    (Transcript (describeSource src <> ": cargo " <> T.unwords (map T.pack args) <> " in " <> T.pack dir) res :)
  pure $ case prExitCode res of
    ExitSuccess -> Right ()
    ExitFailure _ -> Left res

-- | Move the vendor output directories of @pkgs@ into @target@ and fail when
-- one is missing. A directory already in @target@ (an identical package from
-- a source with the same commit) is kept.
pruneInto :: FilePath -> FilePath -> [GitPackage] -> IO (Either Text ())
pruneInto vendorDir target pkgs = do
  exists <- doesDirectoryExist vendorDir
  entries <- if exists then listDirectory vendorDir else pure []
  found <- fmap catMaybes . forM (sortOn id entries) $ \entry -> do
    mPkg <- readPackageId (vendorDir </> entry </> "Cargo.toml")
    case mPkg of
      Just pkg | pkg `Set.member` wanted -> do
        let dest = target </> entry
        already <- doesDirectoryExist dest
        unless already $ renameDirectory (vendorDir </> entry) dest
        pure (Just pkg)
      _ -> pure Nothing
  let missing = Set.toAscList (wanted `Set.difference` Set.fromList found)
  pure $ case missing of
    [] -> Right ()
    _ ->
      Left
        ( "cargo git vendor failed: vendor output lacks "
            <> T.intercalate ", " [gpName p <> " " <> gpVersion p | p <- missing]
        )
  where
    wanted :: Set GitPackage
    wanted = Set.fromList pkgs

-- | Copy a listed package's repository files, then check that every build
-- script path outside its package is staged.
completeGroup :: Paths -> SourceGroup -> IO (Either Text ())
completeGroup paths group = do
  copied <- maybe (pure (Right ())) (copyRepoFiles paths (sgSource group)) (groupRepoFiles group)
  case copied of
    Left err -> pure (Left err)
    Right () -> checkBuildScripts paths group

copyRepoFiles :: Paths -> GitSource -> RepoFiles -> IO (Either Text ())
copyRepoFiles paths src files = do
  checkouts <- concat <$> mapM commitCheckouts ["home-staged", "home-online"]
  case checkouts of
    [] -> failure ("no Cargo checkout of " <> gsCommit src)
    checkout : _ -> do
      let needed = rfPackagePath files : rfExtraPaths files
      present <- mapM (doesPathExist . (checkout </>)) needed
      case [path | (path, False) <- zip needed present] of
        path : _ -> failure ("the repository has no " <> T.pack path)
        [] -> do
          forM_ (rfExtraPaths files) $ \path ->
            copyPath (checkout </> path) (pGitOut paths </> T.unpack (sourceDirName src) </> path)
          pure (Right ())
  where
    failure why = pure (Left ("cargo git vendor failed: " <> describeSource src <> ": " <> why))
    -- <home>/git/checkouts/<repo>-<hash>/<abbreviated commit>/
    commitCheckouts home = do
      let root = pWork paths </> home </> "git" </> "checkouts"
      repos <- listDirIfExists root
      fmap concat . forM repos $ \repo -> do
        names <- listDirIfExists (root </> repo)
        pure
          [ root </> repo </> name
          | name <- names,
            length name >= 7,
            name `isPrefixOf` T.unpack (gsCommit src)
          ]

-- | Copy a file or a directory tree.
copyPath :: FilePath -> FilePath -> IO ()
copyPath src dst = do
  isDir <- doesDirectoryExist src
  if isDir
    then do
      createDirectoryIfMissing True dst
      names <- listDirectory src
      forM_ names $ \name -> copyPath (src </> name) (dst </> name)
    else copyFile src dst

-- | Fail when a build script of the group's packages names a path outside its
-- package that the stage lacks.
checkBuildScripts :: Paths -> SourceGroup -> IO (Either Text ())
checkBuildScripts paths group = do
  let rel = sourcePackageDir group
      dir = pGitOut paths </> rel
      wanted = Set.fromList (sgLocked group <> sgUnused group)
  entries <- sortOn id <$> listDirectory dir
  missing <- fmap concat . forM entries $ \entry -> do
    mManifest <- readPackageManifest (dir </> entry </> "Cargo.toml")
    case mManifest of
      Just (pkg, fields) | pkg `Set.member` wanted -> do
        scripts <- filterM (doesFileExist . ((dir </> entry) </>)) (buildScripts fields)
        bodies <- mapM (TIO.readFile . ((dir </> entry) </>)) scripts
        absent <- filterM (fmap not . staged dir (rel </> entry) entry) (concatMap outsideLiterals bodies)
        pure [(pkg, path) | path <- absent]
      _ -> pure []
  pure $ case missing of
    [] -> Right ()
    (pkg, path) : _ ->
      Left
        ( "cargo git vendor failed: "
            <> describeSource (sgSource group)
            <> ": the build script of "
            <> gpName pkg
            <> " "
            <> gpVersion pkg
            <> " reads "
            <> path
            <> ", which the crates tarball lacks"
        )
  where
    -- A path that climbs out of cargo_home/git/ is never in the tarball, even
    -- when it exists in the unit's work directory.
    staged dir rel entry path
      | climbsOut (splitDirectories rel) (splitDirectories (T.unpack path)) = pure False
      | otherwise = doesPathExist (dir </> entry </> T.unpack path)
    climbsOut base = go (length base)
      where
        go :: Int -> [FilePath] -> Bool
        go depth _ | depth < 0 = True
        go _ [] = False
        go depth (".." : rest) = go (depth - 1) rest
        go depth ("." : rest) = go depth rest
        go depth (_ : rest) = go (depth + 1) rest

-- | Build script paths from a @[package]@ table. @build.rs@ is the default.
buildScripts :: Table -> [FilePath]
buildScripts fields = case tableLookup "build" fields of
  Nothing -> ["build.rs"]
  Just (Text path) -> [T.unpack path]
  Just (Bool True) -> ["build.rs"]
  Just (List paths) -> [T.unpack path | Text path <- paths]
  Just _ -> []

-- | String literals in Rust source that begin with @../@, without comments.
outsideLiterals :: Text -> [Text]
outsideLiterals = filter ("../" `T.isPrefixOf`) . map T.pack . code . T.unpack
  where
    code ('/' : '/' : rest) = code (dropWhile (/= '\n') rest)
    code ('/' : '*' : rest) = comment (1 :: Int) rest
    code ('"' : rest) = string "" rest
    code ('r' : rest)
      | (hashes, '"' : body) <- span (== '#') rest = raw ('"' : hashes) "" body
    -- A character literal may hold a quote. A lifetime has no closing one.
    code ('\'' : '\\' : _ : rest) = code (drop 1 (dropWhile (/= '\'') rest))
    code ('\'' : _ : '\'' : rest) = code rest
    code (c : rest)
      -- An identifier that ends in r is not a raw string prefix.
      | isIdent c && c /= 'b' && c /= 'c' = code (dropWhile isIdent rest)
      | otherwise = code rest
    code [] = []

    comment 0 rest = code rest
    comment n ('/' : '*' : rest) = comment (n + 1) rest
    comment n ('*' : '/' : rest) = comment (n - 1) rest
    comment n (_ : rest) = comment n rest
    comment _ [] = []

    string acc ('"' : rest) = reverse acc : code rest
    string acc ('\\' : c : rest) = string (c : acc) rest
    string acc (c : rest) = string (c : acc) rest
    string _ [] = []

    raw close acc body
      | close `isPrefixOf` body = reverse acc : code (drop (length close) body)
      | c : rest <- body = raw close (c : acc) rest
      | otherwise = []

    isIdent c = isAlphaNum c || c == '_'

readPackageId :: FilePath -> IO (Maybe GitPackage)
readPackageId path = fmap fst <$> readPackageManifest path

-- | A manifest's package id and its @[package]@ table.
readPackageManifest :: FilePath -> IO (Maybe (GitPackage, Table))
readPackageManifest path = do
  exists <- doesFileExist path
  if not exists
    then pure Nothing
    else do
      body <- TIO.readFile path
      pure $ case forgetTableAnns <$> parse body of
        Right root
          | Just (Table pkg) <- tableLookup "package" root,
            Just (Text name) <- tableLookup "name" pkg,
            Just (Text version) <- tableLookup "version" pkg ->
              Just (GitPackage name version, pkg)
        _ -> Nothing

failWithLog :: FilePath -> [Transcript] -> Text -> IO Text
failWithLog logPath transcripts err = do
  written <- try @IOException (TIO.writeFile logPath (renderTranscripts err transcripts))
  pure $
    err <> case written of
      Right () -> "; see " <> T.pack logPath
      Left ex -> "; " <> T.pack logPath <> " was not written: " <> T.pack (show ex)

renderTranscripts :: Text -> [Transcript] -> Text
renderTranscripts err transcripts =
  T.unlines (err : "" : concatMap block transcripts)
  where
    block (Transcript label res) =
      [ "== " <> label,
        "exit: " <> exitText (prExitCode res),
        "stderr:",
        T.stripEnd (T.pack (prStderr res)),
        "stdout:",
        T.stripEnd (T.pack (prStdout res)),
        ""
      ]
    exitText ExitSuccess = "0"
    exitText (ExitFailure c) = T.pack (show c)

------------------------------------------------------------------------
-- Offline resolve check

-- | Resolve @lockRoot@'s unchanged manifest and lock offline and locked,
-- against only the staged registry crates and the staged git sources. A no-op
-- when the stage holds no @cargo_home/git/sources.toml@. A failure carries
-- Cargo's error; a changed @Cargo.lock@ is also a failure.
checkVendoredOffline :: CommandRunner -> FilePath -> FilePath -> IO (Either Text ())
checkVendoredOffline run lockRoot0 stageDir0 = do
  lockRoot <- makeAbsolute lockRoot0
  stageDir <- makeAbsolute stageDir0
  let cargoHome = stageDir </> "cargo_home"
      fragment = cargoHome </> "git" </> "sources.toml"
      home = takeDirectory stageDir </> "git-vendor-check"
      lockPath = lockRoot </> "Cargo.lock"
  hasFragment <- doesFileExist fragment
  if not hasFragment
    then pure (Right ())
    else do
      body <- TIO.readFile fragment
      resetDir home
      TIO.writeFile
        (home </> "config.toml")
        ( stagedRegistryConfig (cargoHome </> "gentoo")
            <> T.unlines ["[net]", "offline = true", ""]
            <> T.replace "@ECARGO_HOME@" (T.pack cargoHome) body
        )
      before <- BS.readFile lockPath
      env0 <- getEnvironment
      res <-
        run
          ProcessRequest
            { prMode = ExecCmd "cargo" ["metadata", "--format-version", "1", "--offline", "--locked"],
              prCwd = Just lockRoot,
              prEnv = Just (("CARGO_HOME", home) : filter ((/= "CARGO_HOME") . fst) env0),
              prStdin = "",
              prMeasure = Timed
            }
      after <- BS.readFile lockPath
      removeIfExistsDir home
      pure $ case prExitCode res of
        ExitFailure _ ->
          Left
            ( "cargo offline resolve of vendored git sources failed: "
                <> T.strip (T.pack (prStderr res))
            )
        ExitSuccess
          | before /= after -> Left "cargo offline resolve of vendored git sources changed Cargo.lock"
          | otherwise -> Right ()

------------------------------------------------------------------------
-- Reuse layout check

-- | Member names of a @.tar.xz@, from host @tar -tJf@, without a leading @./@.
tarballMembers :: Metrics -> FilePath -> IO (Either Text [FilePath])
tarballMembers m tarball = do
  let args = ["-tJf", tarball]
  (code, out, err) <-
    wallClockProc m "tar" args Nothing [] (\(c, _, _) -> Just c) $
      readProcessWithExitCode "tar" args ""
  pure $ case code of
    ExitFailure _ ->
      Left ("could not list " <> T.pack tarball <> ": " <> T.strip (T.pack err))
    ExitSuccess -> Right (map stripDot (lines out))
  where
    stripDot member = fromMaybe member (stripPrefixS "./" member)
    stripPrefixS pre s = if take (length pre) s == pre then Just (drop (length pre) s) else Nothing

-- | A reused crates tarball must carry @cargo_home/git/sources.toml@ when the
-- PV's lock records git packages. Takes the tarball's member names. A release
-- packed before vendored git sources is an error naming @release@.
checkReuseVendoredLayout :: Text -> FilePath -> [FilePath] -> Either Text ()
checkReuseVendoredLayout release tarball members
  | "cargo_home/git/sources.toml" `elem` members = Right ()
  | otherwise =
      Left
        ( "assets release "
            <> release
            <> " predates vendored git sources: "
            <> T.pack (takeFileName tarball)
            <> " has no cargo_home/git/sources.toml; remove the release "
            <> release
            <> " so the full path can republish it"
        )

------------------------------------------------------------------------
-- Filesystem helpers

resetDir :: FilePath -> IO ()
resetDir dir = do
  removeIfExistsDir dir
  createDirectoryIfMissing True dir

listDirIfExists :: FilePath -> IO [FilePath]
listDirIfExists dir = do
  exists <- doesDirectoryExist dir
  if exists then listDirectory dir else pure []

removeIfExistsDir :: FilePath -> IO ()
removeIfExistsDir dir = do
  exists <- doesDirectoryExist dir
  when exists (removeDirectoryRecursive dir)

removeIfExists :: FilePath -> IO ()
removeIfExists path = do
  exists <- doesFileExist path
  when exists (removeFile path)
