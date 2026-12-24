{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- | Ensure the prefix smoke image: architecture support, the stale-pin
-- check, the bootstrap and refresh rebuild decisions, the builds, the
-- sidecar, and removal of replaced images.
module Smoke.Prefix.Image
  ( -- * Tags and paths
    prefixImageTag,
    prefixBootstrapTag,
    prefixSidecarPath,
    prefixRecipeDir,
    prefixCachesDir,

    -- * Sidecar
    PrefixSidecar (..),
    Toolchain (..),
    StalePin (..),
    PinCheck (..),
    prefixSidecarSchemaVersion,
    encodePrefixSidecar,
    decodePrefixSidecar,
    parseToolchainFile,
    readPrefixToolchain,

    -- * Architecture
    prefixArchFor,

    -- * Stale pin
    UpstreamCommit (..),
    pinCheckDue,
    stalePinAfter,
    stalePinWarning,
    upstreamBootstrapCommitsUrl,
    fetchUpstreamBootstrapHead,
    githubUpstreamBootstrapHead,

    -- * Ensure
    PrefixImageConfig (..),
    PrefixImageOutcome (..),
    bootstrapIdentityFor,
    ensurePrefixImage,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Exception (IOException, try)
import Control.Monad (forM_, forever, unless, when)
import Data.Aeson
  ( FromJSON (..),
    ToJSON (..),
    Value,
    eitherDecodeStrict',
    encode,
    object,
    withArray,
    withObject,
    (.:),
    (.:?),
    (.=),
  )
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.Foldable (toList)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (NominalDiffTime, UTCTime, diffUTCTime)
import Data.Time.Format.ISO8601 (iso8601ParseM, iso8601Show)
import Process.Owner (Owner, labelFlags)
import Smoke.Image (overlaySccacheVersion)
import Smoke.Prefix.Data
  ( BootstrapIdentity (..),
    BootstrapPin (..),
    bootstrapPin,
    centosDigestFor,
    currentBootstrapIdentity,
    parsePinFile,
  )
import Smoke.Prefix.Recipe
  ( ContextFile (..),
    PrefixArch (..),
    lookupPrefixArch,
    prefixBootstrapContext,
    prefixBootstrapGeneratorId,
    prefixRefreshContext,
    prefixRefreshGeneratorId,
    prefixToolchainFile,
    renderPrefixBootstrapDockerfile,
    renderPrefixCachesExportDockerfile,
    renderPrefixRefreshDockerfile,
  )
import System.Directory
  ( createDirectoryIfMissing,
    doesDirectoryExist,
    doesFileExist,
    getPermissions,
    listDirectory,
    removeDirectoryRecursive,
    renameDirectory,
    setOwnerExecutable,
    setPermissions,
  )
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import Update.DiskSpace (DiskSpaceProbe)
import Update.GitHub (GitHubLatch, githubGetJson)
import Update.Http (HttpLbs)
import Update.Materialize.ImageOps (DiskBounds (..), docker, imageDiskGate, inspectImageId, removePreviousImage)
import Update.Process (CommandRunner, Measure (..), ProcessMode (..), ProcessRequest (..), ProcessResult (..))

-- | The image prefix runs start from. Not affected by @MNDZ_MATERIALIZE_IMAGE@.
prefixImageTag :: String
prefixImageTag = "mndz-overlay-manager/smoke-prefix:local"

-- | The bootstrapped prefix the refresh layer builds on.
prefixBootstrapTag :: String
prefixBootstrapTag = "mndz-overlay-manager/smoke-prefix-bootstrap:local"

-- | @\<smoke cache\>/prefix-image.json@.
prefixSidecarPath :: FilePath -> FilePath
prefixSidecarPath dir = dir </> "prefix-image.json"

-- | @\<smoke cache\>/prefix@: the last recipes, their contexts, and build logs.
prefixRecipeDir :: FilePath -> FilePath
prefixRecipeDir dir = dir </> "prefix"

-- | @\<smoke cache\>/prefix/caches@: the durable copy of the prefix build
-- caches (@ccache/@ from the bootstrap, @binpkgs/@ keyed by toolchain).
-- BuildKit's garbage collector evicts its cache mounts, so every bootstrap
-- and refresh seeds them from here and copies them back afterwards.
prefixCachesDir :: FilePath -> FilePath
prefixCachesDir dir = prefixRecipeDir dir </> "caches"

-- | The parts of 'prefixCachesDir'.
prefixCacheParts :: [FilePath]
prefixCacheParts = ["ccache", "binpkgs"]

prefixSidecarSchemaVersion :: Int
prefixSidecarSchemaVersion = 1

-- | The prefix toolchain the binary packages are keyed by.
data Toolchain = Toolchain
  { tcKey :: Text,
    tcGlibc :: Text,
    tcGcc :: Text
  }
  deriving (Eq, Show)

-- | A newer upstream commit of @bootstrap-prefix.sh@ than the pin.
data StalePin = StalePin
  { spCommit :: Text,
    spDate :: UTCTime
  }
  deriving (Eq, Show)

-- | The last stale-pin check: when it succeeded and what it found.
data PinCheck = PinCheck
  { pcCheckedAt :: Maybe UTCTime,
    pcStale :: Maybe StalePin
  }
  deriving (Eq, Show)

-- | Record of the prefix images (@smoke/prefix-image.json@).
data PrefixSidecar = PrefixSidecar
  { psVersion :: Int,
    psBootstrapId :: Text,
    psBootstrapTag :: Text,
    psBootstrap :: BootstrapIdentity,
    psBootstrappedAt :: UTCTime,
    psRefreshId :: Text,
    psRefreshTag :: Text,
    psRefreshGenerator :: Text,
    -- | Bootstrap image id the refresh image was built from.
    psRefreshBase :: Text,
    psRefreshedAt :: UTCTime,
    psToolchain :: Toolchain,
    -- | Managed tree commit of the last refresh. Informational.
    psTreeCommit :: Text,
    -- | Highest @dev-util/sccache@ PVR at overlay @HEAD@ when refreshed.
    psSccacheOverlayVersion :: Maybe Text,
    psPinCheck :: PinCheck
  }
  deriving (Eq, Show)

instance ToJSON PrefixSidecar where
  toJSON s =
    object
      [ "version" .= psVersion s,
        "bootstrap"
          .= object
            [ "id" .= psBootstrapId s,
              "tag" .= psBootstrapTag s,
              "generator" .= biGenerator (psBootstrap s),
              "base_digest" .= biBaseDigest (psBootstrap s),
              "commit" .= biCommit (psBootstrap s),
              "script_sha256" .= biScriptSha256 (psBootstrap s),
              "patch_series" .= biPatchSeries (psBootstrap s),
              "ccache" .= biCcache (psBootstrap s),
              "built_at" .= iso8601Show (psBootstrappedAt s)
            ],
        "refresh"
          .= object
            [ "id" .= psRefreshId s,
              "tag" .= psRefreshTag s,
              "generator" .= psRefreshGenerator s,
              "base" .= psRefreshBase s,
              "built_at" .= iso8601Show (psRefreshedAt s),
              "tree_commit" .= psTreeCommit s,
              "sccache_overlay_version" .= psSccacheOverlayVersion s
            ],
        "toolchain"
          .= object
            [ "key" .= tcKey (psToolchain s),
              "glibc" .= tcGlibc (psToolchain s),
              "gcc" .= tcGcc (psToolchain s)
            ],
        "pin_check"
          .= object
            ( ["checked_at" .= iso8601Show t | Just t <- [pcCheckedAt (psPinCheck s)]]
                <> case pcStale (psPinCheck s) of
                  Nothing -> []
                  Just sp -> ["stale_commit" .= spCommit sp, "stale_date" .= iso8601Show (spDate sp)]
            )
      ]

instance FromJSON PrefixSidecar where
  parseJSON = withObject "smoke prefix-image.json" $ \o -> do
    ver <- o .: "version"
    b <- o .: "bootstrap"
    r <- o .: "refresh"
    t <- o .: "toolchain"
    p <- o .: "pin_check"
    (bid, btag, bident, bat) <-
      withObject
        "bootstrap"
        ( \x -> do
            ident <-
              BootstrapIdentity
                <$> x .: "generator"
                <*> x .: "base_digest"
                <*> x .: "commit"
                <*> x .: "script_sha256"
                <*> x .: "patch_series"
                <*> x .: "ccache"
            (,,,) <$> x .: "id" <*> x .: "tag" <*> pure ident <*> (x .: "built_at" >>= time)
        )
        b
    (rid, rtag, rgen, rbase, rat, tree, sccache) <-
      withObject
        "refresh"
        ( \x ->
            (,,,,,,)
              <$> x .: "id"
              <*> x .: "tag"
              <*> x .: "generator"
              <*> x .: "base"
              <*> (x .: "built_at" >>= time)
              <*> x .: "tree_commit"
              <*> x .: "sccache_overlay_version"
        )
        r
    tc <- withObject "toolchain" (\x -> Toolchain <$> x .: "key" <*> x .: "glibc" <*> x .: "gcc") t
    pc <-
      withObject
        "pin_check"
        ( \x -> do
            at <- x .:? "checked_at" >>= traverse time
            sc <- x .:? "stale_commit"
            sd <- x .:? "stale_date" >>= traverse time
            pure (PinCheck at (StalePin <$> sc <*> sd))
        )
        p
    pure (PrefixSidecar ver bid btag bident bat rid rtag rgen rbase rat tc tree sccache pc)
    where
      time :: Text -> Parser UTCTime
      time raw = maybe (fail "unparseable time") pure (iso8601ParseM (T.unpack raw))

encodePrefixSidecar :: PrefixSidecar -> LBS.ByteString
encodePrefixSidecar = encode

-- | Bad JSON, a missing field, or another schema version is a miss.
decodePrefixSidecar :: BS.ByteString -> Either String PrefixSidecar
decodePrefixSidecar bs = do
  doc <- eitherDecodeStrict' bs
  if psVersion doc /= prefixSidecarSchemaVersion
    then Left ("unsupported smoke prefix-image.json version: " <> show (psVersion doc))
    else Right doc

-- | The refresh layer's @key=@, @glibc=@, @gcc=@ file.
parseToolchainFile :: Text -> Either Text Toolchain
parseToolchainFile body =
  let fields = parsePinFile body
   in case (Map.lookup "key" fields, Map.lookup "glibc" fields, Map.lookup "gcc" fields) of
        (Just k, Just g, Just c) | not (T.null k) -> Right (Toolchain k g c)
        _ -> Left ("unreadable prefix toolchain record: " <> T.strip body)

------------------------------------------------------------------------
-- Architecture

-- | The prefix layout of the host architecture: it needs an official
-- @centos:7@ image and the managed tree's RAP @kernel-3.2+@ profile.
prefixArchFor :: FilePath -> String -> IO (Either Text (PrefixArch, Text))
prefixArchFor tree uname = case (lookupPrefixArch uname, centosDigestFor (maybe uname paUname (lookupPrefixArch uname))) of
  (Just arch, Just digest) -> do
    hasProfile <- doesDirectoryExist (tree </> "profiles" </> T.unpack (paProfile arch))
    pure $
      if hasProfile
        then Right (arch, digest)
        else Left (unsupported ("the managed Gentoo tree has no " <> paProfile arch <> " profile"))
  _ -> pure (Left (unsupported "no official centos:7 image or RAP kernel-3.2+ prefix profile"))
  where
    unsupported why = "the prefix smoke type does not support host architecture " <> T.pack uname <> " (" <> why <> ")"

------------------------------------------------------------------------
-- Stale pin

-- | The newest upstream commit touching @scripts/bootstrap-prefix.sh@.
data UpstreamCommit = UpstreamCommit
  { ucSha :: Text,
    ucDate :: UTCTime
  }
  deriving (Eq, Show)

upstreamBootstrapCommitsUrl :: String
upstreamBootstrapCommitsUrl = "https://api.github.com/repos/gentoo/prefix/commits?path=scripts/bootstrap-prefix.sh&per_page=1"

-- | Read the newest commit from the commits API through @getJson@ (the
-- GitHub client, with or without a token).
fetchUpstreamBootstrapHead :: (String -> IO (Either Text Value)) -> IO (Either Text UpstreamCommit)
fetchUpstreamBootstrapHead getJson = do
  r <- getJson upstreamBootstrapCommitsUrl
  pure $ r >>= either (Left . T.pack) Right . parseEither parseHead
  where
    parseHead = withArray "commits" $ \arr -> case toList arr of
      [] -> fail "no commits touch scripts/bootstrap-prefix.sh"
      first : _ ->
        withObject
          "commit"
          ( \o -> do
              sha <- o .: "sha"
              c <- o .: "commit"
              date <- withObject "commit" (\x -> x .: "committer" >>= withObject "committer" (.: "date")) c
              UpstreamCommit sha <$> maybe (fail "unparseable commit date") pure (iso8601ParseM (T.unpack date))
          )
          first

-- | 'fetchUpstreamBootstrapHead' through the GitHub client. The token is
-- sent only when the command has one (@update@); @smoke@ passes 'Nothing'.
githubUpstreamBootstrapHead :: GitHubLatch -> HttpLbs -> Maybe Text -> IO (Either Text UpstreamCommit)
githubUpstreamBootstrapHead latch http token = fetchUpstreamBootstrapHead (githubGetJson latch http token)

-- | Due when never checked or the interval passed since the last success.
pinCheckDue :: NominalDiffTime -> UTCTime -> PinCheck -> Bool
pinCheckDue interval now pc = maybe True (\at -> diffUTCTime now at >= interval) (pcCheckedAt pc)

-- | Stale when upstream's newest commit is not the pin and has been quiet
-- for at least 14 days.
stalePinAfter :: Text -> UTCTime -> UpstreamCommit -> Maybe StalePin
stalePinAfter pin now uc
  | ucSha uc /= pin && diffUTCTime now (ucDate uc) >= 14 * 24 * 60 * 60 = Just (StalePin (ucSha uc) (ucDate uc))
  | otherwise = Nothing

stalePinWarning :: Text -> StalePin -> Text
stalePinWarning pin sp =
  "the prefix bootstrap pin "
    <> T.take 12 pin
    <> " is stale: upstream bootstrap-prefix.sh moved to "
    <> T.take 12 (spCommit sp)
    <> " ("
    <> T.pack (take 10 (iso8601Show (spDate sp)))
    <> "); bumping the pin is a contributor change (see CONTRIBUTING.md)"

------------------------------------------------------------------------
-- Ensure

data PrefixImageConfig = PrefixImageConfig
  { picRun :: CommandRunner,
    picRunId :: String,
    -- | This command, recorded on the owner labels.
    picOwner :: Owner,
    picProbe :: DiskSpaceProbe,
    -- | @smoke/@ cache directory.
    picCacheDir :: FilePath,
    -- | Host @uname -m@.
    picUname :: String,
    -- | Managed tree root, the builds' @gentoo@ context.
    picGentooTree :: FilePath,
    picGentooCommit :: Text,
    -- | Overlay worktree; its committed @HEAD@ is the sccache build's
    -- @mndz@ context.
    picOverlay :: FilePath,
    -- | The prefix owner's uid.
    picOwnerUid :: Int,
    picNow :: IO UTCTime,
    -- | @smoke-image-refresh-interval@.
    picRefreshInterval :: NominalDiffTime,
    -- | @materialize-base-check-interval@, also the stale-pin interval.
    picPinCheckInterval :: NominalDiffTime,
    -- | The newest upstream commit of the bootstrap script.
    picUpstreamHead :: IO (Either Text UpstreamCommit),
    -- | @--reset-prefix-image@.
    picReset :: Bool,
    picWarn :: Text -> IO (),
    -- | Progress: build start and the bootstrap's stage markers.
    picProgress :: Text -> IO ()
  }

data PrefixImageOutcome
  = PrefixReused
  | PrefixRefreshed
  | PrefixBootstrapped
  deriving (Eq, Show)

failed :: Text -> Either Text a
failed = Left . ("failed to ensure the prefix smoke image: " <>)

-- | The bootstrap identity for this host: the generator (with the owner's
-- uid) and the base digest. The managed tree commit is not part of it.
bootstrapIdentityFor :: Int -> Text -> BootstrapIdentity
bootstrapIdentityFor uid = currentBootstrapIdentity (prefixBootstrapGeneratorId <> ":uid=" <> T.pack (show uid))

-- | Reuse or build the prefix image.
--
-- The bootstrap image is built when none is recorded or exists, its
-- identity changed, or a reset was asked for. The refresh image is built
-- when the bootstrap was, when the refresh interval passed, its generator
-- changed, or the @dev-util/sccache@ version at overlay @HEAD@ changed. A
-- failed refresh keeps the previous images and suggests a reset. A moved
-- managed tree alone builds nothing.
ensurePrefixImage :: PrefixImageConfig -> IO (Either Text PrefixImageOutcome)
ensurePrefixImage cfg = do
  supported <- prefixArchFor (picGentooTree cfg) (picUname cfg)
  case supported of
    Left err -> pure (Left err)
    Right (arch, digest) -> do
      eVer <- overlaySccacheVersion (picRun cfg) (picOverlay cfg)
      case eVer of
        Left err -> pure (failed ("could not read dev-util/sccache at overlay HEAD for the sccache build: " <> err))
        Right sccacheVer -> do
          mSide <- readSidecar (picCacheDir cfg)
          pinCheck <- checkPin cfg (maybe (PinCheck Nothing Nothing) psPinCheck mSide)
          forM_ mSide $ \side -> unless (pinCheck == psPinCheck side) (writeSidecar (picCacheDir cfg) side {psPinCheck = pinCheck})
          ensureWith cfg arch digest sccacheVer pinCheck

-- | Run a due stale-pin check and warn while the result says stale.
checkPin :: PrefixImageConfig -> PinCheck -> IO PinCheck
checkPin cfg prev = do
  now <- picNow cfg
  pc <-
    if not (pinCheckDue (picPinCheckInterval cfg) now prev)
      then pure prev
      else do
        r <- picUpstreamHead cfg
        case r of
          Left err -> do
            picWarn cfg ("could not check whether the prefix bootstrap pin is stale (" <> err <> "); will retry on the next command")
            pure prev
          Right uc -> pure (PinCheck (Just now) (stalePinAfter (bpCommit bootstrapPin) now uc))
  forM_ (pcStale pc) (picWarn cfg . stalePinWarning (bpCommit bootstrapPin))
  pure pc

ensureWith :: PrefixImageConfig -> PrefixArch -> Text -> Maybe Text -> PinCheck -> IO (Either Text PrefixImageOutcome)
ensureWith cfg arch digest sccacheVer pinCheck = do
  let dir = picCacheDir cfg
      identity = bootstrapIdentityFor (picOwnerUid cfg) digest
  mSide <- readSidecar dir
  eBoot <- inspectImageId (picRun cfg) prefixBootstrapTag
  eRef <- inspectImageId (picRun cfg) prefixImageTag
  now <- picNow cfg
  let bootOk = case (mSide, eBoot) of
        (Just side, Right bid) -> T.unpack (psBootstrapId side) == bid && psBootstrap side == identity && not (picReset cfg)
        _ -> False
      refreshOk side = case eRef of
        Right rid ->
          T.unpack (psRefreshId side) == rid
            && psRefreshBase side == psBootstrapId side
            && psRefreshGenerator side == prefixRefreshGeneratorId
            && psSccacheOverlayVersion side == sccacheVer
            && diffUTCTime now (psRefreshedAt side) < picRefreshInterval cfg
        Left _ -> False
  case mSide of
    Just side | bootOk, refreshOk side -> pure (Right PrefixReused)
    Just side | bootOk -> refresh cfg arch digest side {psPinCheck = pinCheck} sccacheVer eRef PrefixRefreshed
    _ -> do
      eDisk <- imageDiskGate (picRun cfg) (picProbe cfg) "smoke prefix" prefixBootstrapBounds
      case eDisk of
        Left err -> pure (failed err)
        Right () -> do
          picWarn cfg "bootstrapping the prefix smoke image; this takes several hours (about 4 to 5 hours on 8 cores)"
          built <- bootstrap cfg arch digest
          case built of
            Left err -> pure (failed err)
            Right newBoot -> do
              forM_ eBoot $ \old -> when (old /= newBoot) (removePreviousImage (picRun cfg) prefixBootstrapTag old)
              bootAt <- picNow cfg
              let base =
                    PrefixSidecar
                      { psVersion = prefixSidecarSchemaVersion,
                        psBootstrapId = T.pack newBoot,
                        psBootstrapTag = T.pack prefixBootstrapTag,
                        psBootstrap = identity,
                        psBootstrappedAt = bootAt,
                        -- The previous refresh stays recorded until a new one succeeds.
                        psRefreshId = maybe "" psRefreshId mSide,
                        psRefreshTag = T.pack prefixImageTag,
                        psRefreshGenerator = maybe "" psRefreshGenerator mSide,
                        psRefreshBase = "",
                        psRefreshedAt = maybe bootAt psRefreshedAt mSide,
                        psToolchain = maybe (Toolchain "" "" "") psToolchain mSide,
                        psTreeCommit = maybe "" psTreeCommit mSide,
                        psSccacheOverlayVersion = mSide >>= psSccacheOverlayVersion,
                        psPinCheck = pinCheck
                      }
              writeSidecar dir base
              refresh cfg arch digest base sccacheVer eRef PrefixBootstrapped

-- | Build the refresh image on the recorded bootstrap and record it.
refresh :: PrefixImageConfig -> PrefixArch -> Text -> PrefixSidecar -> Maybe Text -> Either Text String -> PrefixImageOutcome -> IO (Either Text PrefixImageOutcome)
refresh cfg arch digest side sccacheVer eOld outcome = do
  let dir = picCacheDir cfg
      rdir = prefixRecipeDir dir
      ctx = rdir </> "refresh-context"
      overlayCtx = rdir </> "overlay-context"
      dfPath = rdir </> "refresh.Dockerfile"
      logPath = rdir </> "refresh.log"
  eDisk <- imageDiskGate (picRun cfg) (picProbe cfg) "smoke prefix" prefixRefreshBounds
  case eDisk of
    Left err -> pure (failed err)
    Right () -> do
      writeContext ctx prefixRefreshContext
      TIO.writeFile dfPath (renderPrefixRefreshDockerfile arch (T.pack prefixBootstrapTag))
      exported <- exportOverlayHead (picRun cfg) (picOverlay cfg) overlayCtx
      case exported of
        Left err -> pure (failed ("could not export the overlay's committed HEAD for the sccache build: " <> err))
        Right () -> do
          picProgress cfg "refreshing the prefix smoke image against the managed tree"
          caches <- prepareCaches cfg
          res <-
            dockerBuildLogged
              cfg
              logPath
              [ "build",
                "--progress=plain",
                "-t",
                prefixImageTag,
                "-f",
                dfPath,
                "--build-context",
                "gentoo=" <> picGentooTree cfg,
                "--build-context",
                "mndz=" <> overlayCtx,
                "--build-context",
                "caches=" <> caches,
                ctx
              ]
          exportCaches cfg digest False
          if prExitCode res /= ExitSuccess
            then
              pure . failed $
                "the prefix image refresh failed (log: "
                  <> T.pack logPath
                  <> "); the previous prefix image is kept. If it keeps failing, run smoke --type prefix --reset-prefix-image to bootstrap a new prefix"
            else do
              eNew <- inspectImageId (picRun cfg) prefixImageTag
              tc <- readToolchain cfg
              case (eNew, tc) of
                (Left err, _) -> pure (failed err)
                (_, Left err) -> pure (failed err)
                (Right newId, Right toolchain) -> do
                  now <- picNow cfg
                  writeSidecar
                    dir
                    side
                      { psRefreshId = T.pack newId,
                        psRefreshTag = T.pack prefixImageTag,
                        psRefreshGenerator = prefixRefreshGeneratorId,
                        psRefreshBase = psBootstrapId side,
                        psRefreshedAt = now,
                        psToolchain = toolchain,
                        psTreeCommit = picGentooCommit cfg,
                        psSccacheOverlayVersion = sccacheVer
                      }
                  forM_ eOld $ \old -> when (old /= newId) (removePreviousImage (picRun cfg) prefixImageTag old)
                  pure (Right outcome)

-- | Build the bootstrap image; its new id.
bootstrap :: PrefixImageConfig -> PrefixArch -> Text -> IO (Either Text String)
bootstrap cfg arch digest = do
  let rdir = prefixRecipeDir (picCacheDir cfg)
      ctx = rdir </> "bootstrap-context"
      dfPath = rdir </> "bootstrap.Dockerfile"
      logPath = rdir </> "bootstrap.log"
  writeContext ctx (prefixBootstrapContext arch)
  TIO.writeFile dfPath (renderPrefixBootstrapDockerfile arch digest (picOwnerUid cfg))
  caches <- prepareCaches cfg
  res <-
    dockerBuildLogged
      cfg
      logPath
      $ [ "build",
          "--progress=plain"
        ]
        -- A reset bootstraps afresh instead of reusing cached layers.
        <> ["--no-cache" | picReset cfg]
        <> [ "-t",
             prefixBootstrapTag,
             "-f",
             dfPath,
             "--build-context",
             "gentoo=" <> picGentooTree cfg,
             "--build-context",
             "caches=" <> caches,
             ctx
           ]
  -- Also after a failure: the next attempt then starts with its ccache.
  exportCaches cfg digest True
  if prExitCode res /= ExitSuccess
    then pure (Left ("the prefix bootstrap failed" <> bootstrapCause res <> " (log: " <> T.pack logPath <> ")"))
    else inspectImageId (picRun cfg) prefixBootstrapTag

-- | Create the durable cache directories; the @caches@ build context.
prepareCaches :: PrefixImageConfig -> IO FilePath
prepareCaches cfg = do
  let cdir = prefixCachesDir (picCacheDir cfg)
  forM_ prefixCacheParts (createDirectoryIfMissing True . (cdir </>))
  pure cdir

-- | Copy the BuildKit cache mounts back to 'prefixCachesDir': @binpkgs@, and
-- @ccache@ when @withCcache@. Each part is replaced only by a non-empty
-- export, so a cache evicted mid-build never wipes the durable copy. A
-- failure only warns: the previous copy stays.
exportCaches :: PrefixImageConfig -> Text -> Bool -> IO ()
exportCaches cfg digest withCcache = do
  let rdir = prefixRecipeDir (picCacheDir cfg)
      cdir = prefixCachesDir (picCacheDir cfg)
      staging = rdir </> "caches.new"
      ctx = rdir </> "export-context"
      dfPath = rdir </> "export.Dockerfile"
      logPath = rdir </> "export.log"
      parts = [p | p <- prefixCacheParts, withCcache || p /= "ccache"]
  removeIfPresent staging
  writeContext ctx []
  createDirectoryIfMissing True ctx
  TIO.writeFile dfPath (renderPrefixCachesExportDockerfile digest withCcache)
  caches <- prepareCaches cfg
  nonce <- picNow cfg
  res <-
    dockerBuildLogged
      cfg
      logPath
      [ "build",
        "--progress=plain",
        "--build-arg",
        "MNDZ_EXPORT=" <> show nonce,
        "-f",
        dfPath,
        "--build-context",
        "caches=" <> caches,
        "--output",
        "type=local,dest=" <> staging,
        ctx
      ]
  if prExitCode res /= ExitSuccess
    then picWarn cfg ("could not save the prefix build caches (log: " <> T.pack logPath <> "); the previous copy in " <> T.pack cdir <> " is kept")
    else forM_ parts $ \part -> do
      let new = staging </> part
      exists <- doesDirectoryExist new
      entries <- if exists then listDirectory new else pure []
      if null entries
        then picWarn cfg ("the prefix build cache " <> T.pack part <> " came back empty; the previous copy in " <> T.pack cdir <> " is kept")
        else do
          removeIfPresent (cdir </> part)
          renameDirectory new (cdir </> part)
  removeIfPresent staging
  where
    removeIfPresent path = doesDirectoryExist path >>= (`when` removeDirectoryRecursive path)

-- | Names a failed pin or patch check, which never runs the bootstrap.
bootstrapCause :: ProcessResult -> Text
bootstrapCause res
  | "sha256 mismatch" `T.isInfixOf` out = ": bootstrap-prefix.sh does not match its pinned sha256"
  | "does not apply" `T.isInfixOf` out = ": a bootstrap-prefix.sh patch does not apply"
  | otherwise = ""
  where
    out = T.pack (prStdout res <> prStderr res)

-- | @docker build@ with its output in @logPath@; lines carrying the
-- recipe's @mndz:@ stage markers go to the progress callback as they
-- appear.
dockerBuildLogged :: PrefixImageConfig -> FilePath -> [String] -> IO ProcessResult
dockerBuildLogged cfg logPath args = do
  createDirectoryIfMissing True (takeDirectory logPath)
  TIO.writeFile logPath ""
  seen <- newIORef (0 :: Int)
  let poll = forever $ do
        threadDelay 5000000
        body <- try @IOException (TIO.readFile logPath)
        forM_ body $ \b -> do
          let marks = [T.strip (snd (T.breakOn "mndz: " l)) | l <- T.lines b, "mndz: " `T.isInfixOf` l, not ("echo" `T.isInfixOf` l)]
          n <- readIORef seen
          mapM_ (picProgress cfg) (drop n marks)
          writeIORef seen (length marks)
  withAsync poll $ \_ ->
    picRun
      cfg
      ProcessRequest
        { prMode = ExecCmd "sh" (["-c", "exec docker \"$@\" >\"$0\" 2>&1", logPath] <> args),
          prCwd = Nothing,
          prEnv = Nothing,
          prStdin = "",
          prMeasure = Timed
        }
      >>= \res -> do
        tailed <- try @IOException (TIO.readFile logPath)
        pure $ case tailed of
          Right b | prExitCode res /= ExitSuccess -> res {prStderr = prStderr res <> T.unpack (T.unlines (lastN 40 (T.lines b)))}
          _ -> res
  where
    lastN n xs = drop (length xs - n) xs

readToolchain :: PrefixImageConfig -> IO (Either Text Toolchain)
readToolchain cfg = do
  res <-
    docker (picRun cfg) $
      ["run", "--rm"]
        <> labelFlags (picRunId cfg) (picOwner cfg)
        <> ["--network", "none", "--entrypoint", "cat", prefixImageTag, T.unpack prefixToolchainFile]
  pure $
    if prExitCode res /= ExitSuccess
      then Left ("could not read the prefix toolchain record: " <> T.strip (T.pack (prStderr res)))
      else parseToolchainFile (T.pack (prStdout res))

writeContext :: FilePath -> [ContextFile] -> IO ()
writeContext root files = do
  exists <- doesDirectoryExist root
  when exists (removeDirectoryRecursive root)
  forM_ files $ \f -> do
    let path = root </> cfPath f
    createDirectoryIfMissing True (takeDirectory path)
    TIO.writeFile path (cfBody f)
    when (cfExecutable f) $ getPermissions path >>= setPermissions path . setOwnerExecutable True

-- | Recreate @dest@ from @git archive HEAD@.
exportOverlayHead :: CommandRunner -> FilePath -> FilePath -> IO (Either Text ())
exportOverlayHead run overlay dest = do
  exists <- doesDirectoryExist dest
  when exists (removeDirectoryRecursive dest)
  createDirectoryIfMissing True dest
  res <- run (request (ExecCmd "sh" ["-c", "git -C \"$0\" archive --format=tar HEAD | tar -x -C \"$1\"", overlay, dest]))
  pure $
    if prExitCode res == ExitSuccess
      then Right ()
      else Left (T.strip (T.pack (prStderr res)))
  where
    request mode = ProcessRequest {prMode = mode, prCwd = Nothing, prEnv = Nothing, prStdin = "", prMeasure = Timed}

-- | A bootstrap needs room for the prefix (about 3 GB), its build trees,
-- and the compile and binary-package caches.
prefixBootstrapBounds :: DiskBounds
prefixBootstrapBounds = DiskBounds (24 * gib) (16 * gib) (8 * gib)

prefixRefreshBounds :: DiskBounds
prefixRefreshBounds = DiskBounds (12 * gib) (8 * gib) (4 * gib)

gib :: Integer
gib = 1024 * 1024 * 1024

-- | The recorded prefix toolchain key, for prefix runs' binary packages.
readPrefixToolchain :: FilePath -> IO (Either Text Text)
readPrefixToolchain dir = do
  side <- readSidecar dir
  pure $ case side of
    Just s | not (T.null (tcKey (psToolchain s))) -> Right (tcKey (psToolchain s))
    _ -> Left "no prefix image is recorded (its toolchain is unknown)"

readSidecar :: FilePath -> IO (Maybe PrefixSidecar)
readSidecar dir = do
  let path = prefixSidecarPath dir
  exists <- doesFileExist path
  if not exists
    then pure Nothing
    else either (const Nothing) Just . decodePrefixSidecar <$> BS.readFile path

writeSidecar :: FilePath -> PrefixSidecar -> IO ()
writeSidecar dir side = do
  createDirectoryIfMissing True dir
  BS.writeFile (prefixSidecarPath dir) (LBS.toStrict (encodePrefixSidecar side))
