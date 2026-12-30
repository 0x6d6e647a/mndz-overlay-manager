{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- | On-disk check cache for successful outdated/plan network results.
--
-- Layout: @${XDG_CACHE_HOME}/mndz/overlay-manager/check-cache/<friendly>-<hash12>.json@
-- (or @~/.cache/...@). Exclusive flock on a sibling @.lock@ file; atomic
-- write via temp + rename. Schema @version: 1@.
module Update.CheckCache
  ( -- * Path helpers
    defaultCheckCacheDirFromEnv,
    defaultCheckCacheDir,
    friendlyOverlayName,
    overlayPathHash12,
    checkCacheFileName,
    checkCacheFilePath,

    -- * Source id + fingerprint
    updateSourceId,
    channelsSourceId,
    CacheFingerprint (..),
    computeFingerprint,
    computeFingerprintFromDir,
    computeChannelsFingerprint,
    computeChannelsFingerprintFromDir,

    -- * Document / entries
    CachePayload (..),
    CacheEntry (..),
    CheckCacheDoc (..),
    encodeCheckCacheDoc,
    decodeCheckCacheDoc,

    -- * Handle
    CheckCacheHandle,
    openCheckCache,
    openCheckCacheAt,
    lookupLatest,
    lookupChannelTargets,
    lookupDeps,
    withCheckCacheTreeCommit,
    cachedDepsPlanUsable,
    latestUpstream,
    storeLatest,
    storeChannelTargets,
    storeDeps,
    recordHit,
    recordFetch,
    flushCheckCache,
    cacheSummaryLine,
    cacheStats,
    recordCacheCounters,
    CacheStats (..),
  )
where

import Config.Types (CheckCacheTtl (..))
import Control.Concurrent.MVar (MVar, modifyMVar_, newMVar, readMVar)
import Control.Exception (try)
import Crypto.Hash (Digest, SHA256 (..), hash, hashFinalize, hashInit, hashUpdate)
import Data.Aeson
  ( FromJSON (..),
    ToJSON (..),
    Value (..),
    eitherDecodeStrict',
    encode,
    object,
    withObject,
    (.!=),
    (.:),
    (.:?),
    (.=),
  )
import Data.Aeson.Types (Pair, Parser, parseEither)
import Data.ByteArray.Encoding (Base (Base16), convertToBase)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.List (sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8, encodeUtf8)
import Data.Time (UTCTime, diffUTCTime, getCurrentTime)
import Data.Time.Format.ISO8601 (iso8601ParseM, iso8601Show)
import Metrics.Core (Metrics (..))
import Overlay.Discovery (parseEbuildFileName)
import Overlay.Types (Ebuild (..))
import Overlay.Version
  ( EbuildVersion,
    parseEbuildVersion,
    renderPV,
    samePV,
  )
import System.Directory
  ( createDirectoryIfMissing,
    doesFileExist,
    getHomeDirectory,
    makeAbsolute,
    renameFile,
  )
import System.Environment (lookupEnv)
import System.FilePath (takeBaseName, takeDirectory, (</>))
import Update.Cargo.Msrv (cargoFloorPolicyKey)
import Update.FileLock (LockMode (..), withFileLock)
import Update.Go.Lanes
  ( CargoFloorCoverage (..),
    CargoPathProvenance (..),
    CargoTagFloorSnapshot (..),
    LaneId (..),
    LaneTarget (..),
    PlannedEbuild (..),
    RuntimeLanePlan (..),
  )
import Update.Go.Plan (isLivePackageVersion)
import Update.OverlayTree (InTree, listEbuildNames, readEbuildBytes)
import Update.Requirement (UnreadableVersion (..))
import Update.Runtime.Ceilings (KeywordTier (..))
import Update.Types
  ( EcosystemSpec (..),
    Feed (..),
    Fetched (..),
    Fetcher,
    PackageKey (..),
    ReleaseChannel (..),
    UpdateSource (..),
    fetched,
    packageKeyText,
  )
import Update.UpstreamTag
  ( SkippedVersion (..),
    UpstreamTags (..),
    UpstreamVersion (..),
  )

------------------------------------------------------------------------
-- Path helpers
------------------------------------------------------------------------

-- | Pure XDG check-cache directory from env values.
defaultCheckCacheDirFromEnv :: Maybe FilePath -> FilePath -> FilePath
defaultCheckCacheDirFromEnv mXdgCache home =
  case mXdgCache of
    Just dir
      | not (null dir) ->
          dir </> "mndz" </> "overlay-manager" </> "check-cache"
    _ ->
      home </> ".cache" </> "mndz" </> "overlay-manager" </> "check-cache"

defaultCheckCacheDir :: IO FilePath
defaultCheckCacheDir = do
  xdg <- lookupEnv "XDG_CACHE_HOME"
  defaultCheckCacheDirFromEnv xdg <$> getHomeDirectory

-- | Sanitize basename of absolute overlay path for the friendly filename prefix.
friendlyOverlayName :: FilePath -> Text
friendlyOverlayName absPath =
  let base = T.pack (takeBaseName absPath)
      mapped =
        T.pack $
          map
            ( \c ->
                if c `elem` (['A' .. 'Z'] ++ ['a' .. 'z'] ++ ['0' .. '9'] ++ "._-")
                  then c
                  else '-'
            )
            (T.unpack base)
      collapsed = T.intercalate "-" . filter (not . T.null) $ T.splitOn "-" mapped
      trimmed = T.dropWhile (== '-') . T.dropWhileEnd (== '-') $ collapsed
      capped =
        if T.length trimmed > 64
          then T.take 64 trimmed
          else trimmed
   in if T.null capped then "overlay" else capped

-- | First 12 lowercase hex chars of SHA-256 of the absolute overlay path.
overlayPathHash12 :: FilePath -> Text
overlayPathHash12 absPath =
  T.take 12 $ sha256HexText (T.pack absPath)

checkCacheFileName :: FilePath -> FilePath
checkCacheFileName absPath =
  T.unpack (friendlyOverlayName absPath)
    <> "-"
    <> T.unpack (overlayPathHash12 absPath)
    <> ".json"

checkCacheFilePath :: FilePath -> FilePath -> FilePath
checkCacheFilePath cacheDir absOverlay =
  cacheDir </> checkCacheFileName absOverlay

sha256HexText :: Text -> Text
sha256HexText t =
  T.toLower . decodeUtf8 $
    convertToBase Base16 (hash (encodeUtf8 t) :: Digest SHA256)

------------------------------------------------------------------------
-- Source id + fingerprint
------------------------------------------------------------------------

-- | Stable update-source identifier for fingerprinting.
updateSourceId :: UpdateSource -> Text
updateSourceId = \case
  GitHub owner repo _prefix -> "github:" <> owner <> "/" <> repo
  Npm pkg -> "npm:" <> pkg
  Http primary _fb -> "http:" <> primary
  HttpJson feeds field ->
    "httpjson:" <> field <> ":" <> T.intercalate "," (map feedUrl feeds)
  AptIndex package feeds ->
    "apt:" <> package <> ":" <> T.intercalate "," (map feedUrl feeds)

-- | Stable identifier of a package's release channels: every channel's
-- label and source, in policy order.
channelsSourceId :: [ReleaseChannel] -> Text
channelsSourceId chans =
  "channels:"
    <> T.intercalate
      ";"
      [rcLabel c <> "=" <> updateSourceId (rcSource c) | c <- chans]

data CacheFingerprint = CacheFingerprint
  { cfLocalPvs :: [Text],
    cfSourceId :: Text,
    cfContentHash :: Text
  }
  deriving (Eq, Show)

instance ToJSON CacheFingerprint where
  toJSON fp =
    object
      [ "local_pvs" .= cfLocalPvs fp,
        "source_id" .= cfSourceId fp,
        "content_hash" .= cfContentHash fp
      ]

instance FromJSON CacheFingerprint where
  parseJSON = withObject "CacheFingerprint" $ \o ->
    CacheFingerprint
      <$> o .: "local_pvs"
      <*> o .: "source_id"
      <*> o .: "content_hash"

-- | Fingerprint from discovered ebuild records for a package.
computeFingerprint :: InTree -> UpdateSource -> [Ebuild] -> IO CacheFingerprint
computeFingerprint tree src = fingerprintWithId tree (updateSourceId src)

-- | 'computeFingerprint' for a package whose policy names release channels.
computeChannelsFingerprint :: InTree -> [ReleaseChannel] -> [Ebuild] -> IO CacheFingerprint
computeChannelsFingerprint tree chans = fingerprintWithId tree (channelsSourceId chans)

fingerprintWithId :: InTree -> Text -> [Ebuild] -> IO CacheFingerprint
fingerprintWithId tree sourceId ebuilds = do
  let nonLive =
        [ e
        | e <- ebuilds,
          not (isLivePackageVersion (parseEbuildVersion (ebuildVersion e)))
        ]
      pvs =
        sort
          [ renderPV (parseEbuildVersion (ebuildVersion e))
          | e <- nonLive
          ]
      paths = sort (map ebuildPath nonLive)
  ebuildBodies <- mapM (readIfPresent tree) paths
  let pkgDir =
        case ebuilds of
          (e : _) -> takeDirectory (ebuildPath e)
          [] -> "."
      manPath = pkgDir </> "Manifest"
  manBody <- do
    exists <- doesFileExist manPath
    if exists
      then Just <$> BS.readFile manPath -- allow-non-ebuild: Manifest
      else pure Nothing
  pure
    CacheFingerprint
      { cfLocalPvs = pvs,
        cfSourceId = sourceId,
        cfContentHash = hashPackageContents ebuildBodies manBody
      }

-- | Fingerprint by scanning a package directory for non-live ebuilds + Manifest.
computeFingerprintFromDir ::
  InTree ->
  UpdateSource ->
  FilePath ->
  Text ->
  IO CacheFingerprint
computeFingerprintFromDir tree src = fingerprintFromDirWithId tree (updateSourceId src)

-- | 'computeFingerprintFromDir' for a package whose policy names release channels.
computeChannelsFingerprintFromDir ::
  InTree ->
  [ReleaseChannel] ->
  FilePath ->
  Text ->
  IO CacheFingerprint
computeChannelsFingerprintFromDir tree chans = fingerprintFromDirWithId tree (channelsSourceId chans)

fingerprintFromDirWithId :: InTree -> Text -> FilePath -> Text -> IO CacheFingerprint
fingerprintFromDirWithId tree sourceId pkgDir pn = do
  names <- listEbuildNames tree pkgDir
  let ebuildNames =
        sort
          [ name
          | name <- names,
            Just (pkg, verStr) <- [parseEbuildFileName name],
            T.pack pkg == pn,
            let v = parseEbuildVersion (T.pack verStr),
            not (isLivePackageVersion v)
          ]
      pvs =
        [ renderPV (parseEbuildVersion (T.pack verStr))
        | name <- ebuildNames,
          Just (_pkg, verStr) <- [parseEbuildFileName name]
        ]
  ebuildBodies <- mapM (\n -> readIfPresent tree (pkgDir </> n)) ebuildNames
  manBody <- do
    let manPath = pkgDir </> "Manifest"
    exists <- doesFileExist manPath
    if exists
      then Just <$> BS.readFile manPath -- allow-non-ebuild: Manifest
      else pure Nothing
  pure
    CacheFingerprint
      { cfLocalPvs = pvs,
        cfSourceId = sourceId,
        cfContentHash = hashPackageContents ebuildBodies manBody
      }

readIfPresent :: InTree -> FilePath -> IO BS.ByteString
readIfPresent tree path = do
  exists <- doesFileExist path
  if exists then readEbuildBytes tree path else pure BS.empty

hashPackageContents :: [BS.ByteString] -> Maybe BS.ByteString -> Text
hashPackageContents ebuildBodies mMan =
  let ctx0 = hashInit @SHA256
      ctx1 = foldl' hashUpdate ctx0 ebuildBodies
      ctx2 = case mMan of
        Nothing -> ctx1
        Just man -> hashUpdate ctx1 man
   in T.toLower . decodeUtf8 $
        convertToBase Base16 (hashFinalize ctx2)

------------------------------------------------------------------------
-- Document / entries (JSON schema version 1)
------------------------------------------------------------------------

data CachePayload
  = LatestPayload {cpRemotePv :: Text}
  | -- | Remote PV per release channel label, in policy order.
    ChannelsPayload {cpChannelPvs :: [(Text, Text)]}
  | DepsPayload {cpPlan :: RuntimeLanePlan}
  deriving (Eq, Show)

data CacheEntry = CacheEntry
  { ceCheckedAt :: UTCTime,
    ceFingerprint :: CacheFingerprint,
    -- | Overlay ceiling-provider fingerprint for DepsAndAssets Bun entries.
    -- Missing on a deps entry that requires it is a miss at lookup.
    ceOverlayProviderFp :: Maybe CacheFingerprint,
    -- | Managed Gentoo tree commit a deps plan was made against. A deps
    -- entry whose commit differs from the run's (or is missing) is a miss.
    ceTreeCommit :: Maybe Text,
    cePayload :: CachePayload
  }
  deriving (Eq, Show)

-- | Version of the stored document. Raise it when plans made by the old rules
-- must not be used: 2 compares whole Python versions and reads three more
-- forms of Cargo conditions.
checkCacheVersion :: Int
checkCacheVersion = 2

data CheckCacheDoc = CheckCacheDoc
  { ccdVersion :: Int,
    ccdOverlay :: FilePath,
    ccdPackages :: Map Text CacheEntry
  }
  deriving (Eq, Show)

instance ToJSON CacheEntry where
  toJSON e =
    case cePayload e of
      LatestPayload remote ->
        object $
          [ "checked_at" .= iso8601Show (ceCheckedAt e),
            "fingerprint" .= ceFingerprint e,
            "kind" .= ("latest" :: Text),
            "remote_pv" .= remote
          ]
            <> overlayProviderFields e
      ChannelsPayload pvs ->
        object
          [ "checked_at" .= iso8601Show (ceCheckedAt e),
            "fingerprint" .= ceFingerprint e,
            "kind" .= ("channels" :: Text),
            "channels"
              .= [ object ["label" .= lab, "remote_pv" .= pv]
                 | (lab, pv) <- pvs
                 ]
          ]
      DepsPayload plan ->
        object $
          [ "checked_at" .= iso8601Show (ceCheckedAt e),
            "fingerprint" .= ceFingerprint e,
            "kind" .= ("deps" :: Text),
            "plan" .= planToJSON plan
          ]
            <> overlayProviderFields e
            <> ["gentoo_tree_commit" .= c | Just c <- [ceTreeCommit e]]

overlayProviderFields :: CacheEntry -> [Pair]
overlayProviderFields e =
  case ceOverlayProviderFp e of
    Nothing -> []
    Just fp -> ["overlay_provider_fingerprint" .= fp]

instance FromJSON CacheEntry where
  parseJSON = withObject "CacheEntry" $ \o -> do
    checkedAtTxt <- o .: "checked_at"
    checkedAt <-
      case iso8601ParseM checkedAtTxt of
        Just t -> pure t
        Nothing -> fail $ "invalid checked_at: " <> checkedAtTxt
    fp <- o .: "fingerprint"
    mProv <- o .:? "overlay_provider_fingerprint"
    mTree <- o .:? "gentoo_tree_commit"
    kind <- o .: "kind" :: Parser Text
    payload <- case kind of
      "latest" -> LatestPayload <$> o .: "remote_pv"
      "channels" -> do
        vals <- o .: "channels"
        ChannelsPayload <$> mapM channelPvFromJSON vals
      "deps" -> do
        planVal <- o .: "plan"
        case parseEither planFromJSON planVal of
          Left err -> fail err
          Right plan -> pure (DepsPayload plan)
      other -> fail $ "unknown cache entry kind: " <> T.unpack other
    pure
      CacheEntry
        { ceCheckedAt = checkedAt,
          ceFingerprint = fp,
          ceOverlayProviderFp = mProv,
          ceTreeCommit = mTree,
          cePayload = payload
        }

channelPvFromJSON :: Value -> Parser (Text, Text)
channelPvFromJSON = withObject "channel" $ \o -> (,) <$> o .: "label" <*> o .: "remote_pv"

instance ToJSON CheckCacheDoc where
  toJSON doc =
    object
      [ "version" .= ccdVersion doc,
        "overlay" .= ccdOverlay doc,
        "packages" .= ccdPackages doc
      ]

instance FromJSON CheckCacheDoc where
  parseJSON = withObject "CheckCacheDoc" $ \o -> do
    ver <- o .: "version" :: Parser Int
    overlay <- o .: "overlay"
    pkgs <- o .:? "packages" .!= Map.empty
    pure
      CheckCacheDoc
        { ccdVersion = ver,
          ccdOverlay = overlay,
          ccdPackages = pkgs
        }

encodeCheckCacheDoc :: CheckCacheDoc -> LBS.ByteString
encodeCheckCacheDoc = encode

decodeCheckCacheDoc :: BS.ByteString -> Either String CheckCacheDoc
decodeCheckCacheDoc bs = do
  doc <- eitherDecodeStrict' bs
  if ccdVersion doc /= checkCacheVersion
    then Left $ "unsupported check-cache version: " <> show (ccdVersion doc)
    else Right doc

------------------------------------------------------------------------
-- RuntimeLanePlan JSON (schema-local, not a public API)
------------------------------------------------------------------------

planToJSON :: RuntimeLanePlan -> Value
planToJSON plan =
  object $
    [ "lanes" .= map laneTargetToJSON (glpLanes plan),
      "ebuilds" .= map plannedEbuildToJSON (glpEbuilds plan),
      "unique_pvs" .= map renderPV (glpUniquePVs plan),
      "runtime_atom" .= glpRuntimeAtom plan
    ]
      <> cargoPlanFields plan
      <> uvPlanFields plan
      <> ["upstream_tags" .= upstreamTagsToJSON tags | Just tags <- [glpUpstreamTags plan]]
      <> ["unreadable_versions" .= map unreadableToJSON versions | Just versions <- [glpUnreadable plan]]

unreadableToJSON :: UnreadableVersion -> Value
unreadableToJSON version =
  object
    [ "pv" .= renderPV (urVersion version),
      "reason" .= urReason version
    ]

unreadableFromJSON :: Value -> Parser UnreadableVersion
unreadableFromJSON = withObject "unreadable_version" $ \o ->
  UnreadableVersion . parseEbuildVersion <$> o .: "pv" <*> o .: "reason"

upstreamTagsToJSON :: UpstreamTags -> Value
upstreamTagsToJSON tags =
  object
    [ "skipped"
        .= [ object
               [ "pv" .= renderPV (svVersion skip),
                 "tag" .= svTag skip,
                 "commit_date" .= fmap iso8601Show (svCommitDate skip)
               ]
           | skip <- utSkipped tags
           ],
      "known"
        .= [ object
               [ "pv" .= renderPV (upVersion entry),
                 "tag" .= upTag entry,
                 "commit" .= upCommit entry
               ]
           | entry <- utKnown tags
           ],
      "local_commit_date" .= fmap iso8601Show (utLocalDate tags)
    ]

upstreamTagsFromJSON :: Value -> Parser UpstreamTags
upstreamTagsFromJSON = withObject "upstream_tags" $ \o ->
  UpstreamTags
    <$> (o .: "skipped" >>= mapM skippedFromJSON)
    <*> (o .: "known" >>= mapM knownFromJSON)
    <*> (o .:? "local_commit_date" >>= traverse parseDate)
  where
    skippedFromJSON = withObject "skipped" $ \o -> do
      dateTxt <- o .:? "commit_date"
      SkippedVersion . parseEbuildVersion
        <$> o .: "pv"
        <*> o .: "tag"
        <*> traverse parseDate dateTxt
    parseDate txt = maybe (fail ("invalid commit_date: " <> txt)) pure (iso8601ParseM txt)
    knownFromJSON = withObject "known" $ \o ->
      UpstreamVersion . parseEbuildVersion
        <$> o .: "pv"
        <*> o .:? "tag"
        <*> o .:? "commit"

uvPlanFields :: RuntimeLanePlan -> [Pair]
uvPlanFields plan
  | null (glpUvTags plan) = []
  | otherwise = ["uv_tags" .= map uvTagToJSON (glpUvTags plan)]

uvTagToJSON :: (EbuildVersion, Text) -> Value
uvTagToJSON (pv, tag) =
  object
    [ "pv" .= renderPV pv,
      "tag" .= tag
    ]

uvTagFromJSON :: Value -> Parser (EbuildVersion, Text)
uvTagFromJSON = withObject "uv_tag" $ \o -> do
  pvTxt <- o .: "pv"
  tag <- o .: "tag"
  pure (parseEbuildVersion pvTxt, tag)

cargoPlanFields :: RuntimeLanePlan -> [Pair]
cargoPlanFields plan =
  case glpFloorPolicy plan of
    Nothing -> []
    Just pol ->
      [ "direct_tag_floors" .= map tagFloorToJSON (glpDirectTagFloors plan),
        "cargo_floor_policy" .= pol
      ]

tagFloorToJSON :: CargoTagFloorSnapshot -> Value
tagFloorToJSON snap =
  object $
    [ "pv" .= renderPV (ctfsPV snap),
      "floor" .= ctfsFloor snap,
      "reasons" .= ctfsReasons snap,
      "provenance" .= map provenanceToJSON (ctfsProvenance snap)
    ]
      <> coveragePairs (ctfsCoverage snap)

coveragePairs :: Maybe CargoFloorCoverage -> [Pair]
coveragePairs = \case
  Nothing -> []
  Just CargoCoverageComplete -> ["coverage" .= ("complete" :: Text)]
  Just CargoCoverageIncomplete -> ["coverage" .= ("incomplete" :: Text)]

provenanceToJSON :: CargoPathProvenance -> Value
provenanceToJSON p =
  object
    [ "path" .= cppPath p,
      "floor" .= cppFloor p
    ]

planFromJSON :: Value -> Parser RuntimeLanePlan
planFromJSON = withObject "RuntimeLanePlan" $ \o -> do
  lanes <- o .: "lanes" >>= mapM laneTargetFromJSON
  ebuilds <- o .: "ebuilds" >>= mapM plannedEbuildFromJSON
  uniqueTxt <- o .: "unique_pvs" :: Parser [Text]
  atom <- o .: "runtime_atom"
  mPolicy <- o .:? "cargo_floor_policy"
  mFloors <- o .:? "direct_tag_floors"
  floors <- case mFloors of
    Nothing -> pure []
    Just vs -> mapM tagFloorFromJSON vs
  tagVals <- o .:? "uv_tags" .!= []
  uvTags <- mapM uvTagFromJSON tagVals
  upstreamTags <- o .:? "upstream_tags" >>= traverse upstreamTagsFromJSON
  unreadable <- o .:? "unreadable_versions" >>= traverse (mapM unreadableFromJSON)
  pure
    RuntimeLanePlan
      { glpLanes = lanes,
        glpEbuilds = ebuilds,
        glpUniquePVs = map parseEbuildVersion uniqueTxt,
        glpRuntimeAtom = atom,
        glpDirectTagFloors = floors,
        glpFloorPolicy = mPolicy,
        glpUvTags = uvTags,
        glpUpstreamTags = upstreamTags,
        glpUnreadable = unreadable
      }

tagFloorFromJSON :: Value -> Parser CargoTagFloorSnapshot
tagFloorFromJSON = withObject "direct_tag_floor" $ \o -> do
  pvTxt <- o .: "pv"
  mFloor <- o .:? "floor"
  mCovTxt <- o .:? "coverage"
  reasons <- o .:? "reasons" .!= []
  mProv <- o .:? "provenance"
  prov <- case mProv of
    Nothing -> pure []
    Just vs -> mapM provenanceFromJSON vs
  cov <- case mCovTxt of
    Nothing -> pure Nothing
    Just ("complete" :: Text) -> pure (Just CargoCoverageComplete)
    Just "incomplete" -> pure (Just CargoCoverageIncomplete)
    Just other -> fail ("unknown coverage: " <> T.unpack other)
  pure
    CargoTagFloorSnapshot
      { ctfsPV = parseEbuildVersion pvTxt,
        ctfsFloor = mFloor,
        ctfsCoverage = cov,
        ctfsReasons = reasons,
        ctfsProvenance = prov
      }

provenanceFromJSON :: Value -> Parser CargoPathProvenance
provenanceFromJSON = withObject "cargo_path_provenance" $ \o -> do
  path <- o .: "path"
  mFloor <- o .:? "floor"
  pure
    CargoPathProvenance
      { cppPath = path,
        cppFloor = mFloor
      }

laneTargetToJSON :: LaneTarget -> Value
laneTargetToJSON lt =
  object
    [ "lane" .= laneIdToJSON (ltLane lt),
      "ceiling" .= fmap renderPV (ltCeiling lt),
      "package_pv" .= fmap renderPV (ltPackagePV lt),
      "go_req" .= ltGoReq lt
    ]

laneTargetFromJSON :: Value -> Parser LaneTarget
laneTargetFromJSON = withObject "LaneTarget" $ \o -> do
  lane <- o .: "lane" >>= laneIdFromJSON
  mCeil <- o .:? "ceiling"
  mPkg <- o .:? "package_pv"
  goReq <- o .:? "go_req"
  pure
    LaneTarget
      { ltLane = lane,
        ltCeiling = parseEbuildVersion <$> mCeil,
        ltPackagePV = parseEbuildVersion <$> mPkg,
        ltGoReq = goReq
      }

plannedEbuildToJSON :: PlannedEbuild -> Value
plannedEbuildToJSON pe =
  object
    [ "pv" .= renderPV (pePV pe),
      "keywords" .= peKeywords pe,
      "lanes" .= map laneIdToJSON (peLanes pe)
    ]

plannedEbuildFromJSON :: Value -> Parser PlannedEbuild
plannedEbuildFromJSON = withObject "PlannedEbuild" $ \o -> do
  pvTxt <- o .: "pv"
  kws <- o .: "keywords"
  lanes <- o .: "lanes" >>= mapM laneIdFromJSON
  pure
    PlannedEbuild
      { pePV = parseEbuildVersion pvTxt,
        peKeywords = kws,
        peLanes = lanes,
        peArchitectures = Nothing
      }

laneIdToJSON :: LaneId -> Value
laneIdToJSON (LaneId arch tier) =
  object
    [ "arch" .= arch,
      "tier" .= tierToText tier
    ]

laneIdFromJSON :: Value -> Parser LaneId
laneIdFromJSON = withObject "LaneId" $ \o -> do
  arch <- o .: "arch"
  tierTxt <- o .: "tier"
  tier <- tierFromText tierTxt
  pure (LaneId arch tier)

tierToText :: KeywordTier -> Text
tierToText Plain = "plain"
tierToText Tilde = "tilde"

tierFromText :: Text -> Parser KeywordTier
tierFromText "plain" = pure Plain
tierFromText "tilde" = pure Tilde
tierFromText t = fail $ "unknown keyword tier: " <> T.unpack t

------------------------------------------------------------------------
-- Handle
------------------------------------------------------------------------

data CacheStats = CacheStats
  { csHits :: !Int,
    csFetches :: !Int
  }
  deriving (Eq, Show)

data HandleState = HandleState
  { hsPackages :: !(Map Text CacheEntry),
    -- | Keys written or rewritten this run (for merge on flush).
    hsTouched :: !(Map Text CacheEntry),
    hsHits :: !Int,
    hsFetches :: !Int,
    hsDirty :: !Bool
  }

data CheckCacheHandle = CheckCacheHandle
  { cchTtl :: CheckCacheTtl,
    cchRefresh :: Bool,
    cchEnabled :: Bool,
    cchPath :: FilePath,
    cchOverlayAbs :: FilePath,
    cchClock :: IO UTCTime,
    -- | Managed Gentoo tree commit for this run (see 'withCheckCacheTreeCommit').
    cchTreeCommit :: Maybe Text,
    cchState :: MVar HandleState
  }

-- | Bind the run's managed Gentoo tree commit: deps entries record it and
-- only deps entries recorded against it hit.
withCheckCacheTreeCommit :: Text -> CheckCacheHandle -> CheckCacheHandle
withCheckCacheTreeCommit commit h = h {cchTreeCommit = Just commit}

emptyState :: HandleState
emptyState =
  HandleState
    { hsPackages = Map.empty,
      hsTouched = Map.empty,
      hsHits = 0,
      hsFetches = 0,
      hsDirty = False
    }

-- | Open cache for an overlay; returns handle and optional load warning.
openCheckCache ::
  CheckCacheTtl ->
  Bool ->
  FilePath ->
  IO (CheckCacheHandle, Maybe Text)
openCheckCache = openCheckCacheAt getCurrentTime Nothing

-- | Full open: injectable clock and optional cache directory override (tests).
openCheckCacheAt ::
  IO UTCTime ->
  Maybe FilePath ->
  CheckCacheTtl ->
  Bool ->
  FilePath ->
  IO (CheckCacheHandle, Maybe Text)
openCheckCacheAt clock mCacheDir ttl refresh overlayPath = do
  absOverlay <- makeAbsolute overlayPath
  case ttl of
    CacheDisabled -> do
      st <- newMVar emptyState
      pure
        ( CheckCacheHandle
            { cchTtl = CacheDisabled,
              cchRefresh = refresh,
              cchEnabled = False,
              cchPath = "",
              cchOverlayAbs = absOverlay,
              cchClock = clock,
              cchTreeCommit = Nothing,
              cchState = st
            },
          Nothing
        )
    CacheTtl _ -> do
      cacheDir <- maybe defaultCheckCacheDir pure mCacheDir
      createDirectoryIfMissing True cacheDir
      let path = checkCacheFilePath cacheDir absOverlay
      (pkgs, warn) <- loadPackagesSoft path
      st <-
        newMVar
          emptyState
            { hsPackages = pkgs
            }
      pure
        ( CheckCacheHandle
            { cchTtl = ttl,
              cchRefresh = refresh,
              cchEnabled = True,
              cchPath = path,
              cchOverlayAbs = absOverlay,
              cchClock = clock,
              cchTreeCommit = Nothing,
              cchState = st
            },
          warn
        )

loadPackagesSoft :: FilePath -> IO (Map Text CacheEntry, Maybe Text)
loadPackagesSoft path = do
  exists <- doesFileExist path
  if not exists
    then pure (Map.empty, Nothing)
    else do
      result <- try @IOError (BS.readFile path) -- allow-non-ebuild: check-cache
      case result of
        Left e ->
          pure
            ( Map.empty,
              Just $
                "check cache unreadable ("
                  <> T.pack path
                  <> "): "
                  <> T.pack (show e)
                  <> "; treating as empty"
            )
        Right bs ->
          case decodeCheckCacheDoc bs of
            Left err ->
              pure
                ( Map.empty,
                  Just $
                    "check cache corrupt or unknown version ("
                      <> T.pack path
                      <> "): "
                      <> T.pack err
                      <> "; treating as empty"
                )
            Right doc -> pure (ccdPackages doc, Nothing)

entryValid ::
  CheckCacheTtl ->
  Bool ->
  UTCTime ->
  CacheFingerprint ->
  CacheEntry ->
  Bool
entryValid ttl refresh now wantFp entry
  | refresh = False
  | ceFingerprint entry /= wantFp = False
  | otherwise =
      case ttl of
        CacheDisabled -> False
        CacheTtl maxAge ->
          let age = diffUTCTime now (ceCheckedAt entry)
           in age >= 0 && age <= maxAge

lookupLatest ::
  CheckCacheHandle ->
  PackageKey ->
  CacheFingerprint ->
  IO (Maybe EbuildVersion)
lookupLatest h key fp = do
  if not (cchEnabled h) || cchRefresh h
    then pure Nothing
    else do
      now <- cchClock h
      st <- readMVar (cchState h)
      pure $ case Map.lookup (packageKeyText key) (hsPackages st) of
        Just e
          | entryValid (cchTtl h) False now fp e,
            LatestPayload remote <- cePayload e ->
              Just (parseEbuildVersion remote)
        _ -> Nothing

-- | Remote PV per release channel, in policy order, from a valid entry.
lookupChannelTargets ::
  CheckCacheHandle ->
  PackageKey ->
  CacheFingerprint ->
  IO (Maybe [(Text, EbuildVersion)])
lookupChannelTargets h key fp = do
  if not (cchEnabled h) || cchRefresh h
    then pure Nothing
    else do
      now <- cchClock h
      st <- readMVar (cchState h)
      pure $ case Map.lookup (packageKeyText key) (hsPackages st) of
        Just e
          | entryValid (cchTtl h) False now fp e,
            ChannelsPayload pvs <- cePayload e ->
              Just [(lab, parseEbuildVersion pv) | (lab, pv) <- pvs]
        _ -> Nothing

-- | Whether a cached deps plan is usable for this ecosystem and source.
-- Pre-change Cargo entries without snapshots, plans produced under a different
-- probe policy, GitHub entries without upstream tags, and entries that do not
-- say which versions were unreadable are misses.
cachedDepsPlanUsable :: EcosystemSpec -> UpdateSource -> RuntimeLanePlan -> Bool
cachedDepsPlanUsable eco src plan =
  hasUpstreamTags && isJust (glpUnreadable plan) && case (eco, src) of
    (Cargo mLock mPkg _, GitHub _ _ prefix) ->
      glpFloorPolicy plan == Just (cargoFloorPolicyKey prefix mPkg mLock)
        && snapshotsCover (glpUniquePVs plan) (glpDirectTagFloors plan)
        && all (isJust . ctfsCoverage) (glpDirectTagFloors plan)
    (Cargo {}, _) -> False
    (Uv _, _) -> True
    (Pdm _, _) -> True
    (Go _, _) -> True
    (NpmEco, _) -> True
    (Bun, _) -> True
    (Sbcl, _) -> True
  where
    hasUpstreamTags = case src of
      GitHub {} -> isJust (glpUpstreamTags plan)
      _ -> True
    snapshotsCover uniquePVs floors =
      all (\pv -> any (\s -> samePV (ctfsPV s) pv) floors) uniquePVs

lookupDeps ::
  CheckCacheHandle ->
  PackageKey ->
  CacheFingerprint ->
  -- | Expected overlay-provider fingerprint. @Just@ requires a matching
  -- stored field (missing field is a miss). @Nothing@ does not require it.
  Maybe CacheFingerprint ->
  IO (Maybe RuntimeLanePlan)
lookupDeps h key fp mWantProv = do
  if not (cchEnabled h) || cchRefresh h
    then pure Nothing
    else do
      now <- cchClock h
      st <- readMVar (cchState h)
      pure $ case Map.lookup (packageKeyText key) (hsPackages st) of
        Just e
          | entryValid (cchTtl h) False now fp e,
            overlayProviderMatches mWantProv (ceOverlayProviderFp e),
            ceTreeCommit e == cchTreeCommit h,
            DepsPayload plan <- cePayload e ->
              Just plan
        _ -> Nothing

-- | When a provider fingerprint is required, the stored field must be present
-- and equal. GitMv / gentoo-runtime deps entries do not require the field.
overlayProviderMatches :: Maybe CacheFingerprint -> Maybe CacheFingerprint -> Bool
overlayProviderMatches Nothing _ = True
overlayProviderMatches (Just want) (Just have) = want == have
overlayProviderMatches (Just _) Nothing = False

bumpHit :: CheckCacheHandle -> IO ()
bumpHit h =
  modifyMVar_ (cchState h) $ \st ->
    pure st {hsHits = hsHits st + 1}

bumpFetch :: CheckCacheHandle -> IO ()
bumpFetch h =
  modifyMVar_ (cchState h) $ \st ->
    pure st {hsFetches = hsFetches st + 1}

-- | Record a cache hit (valid entry used). Call after successful 'lookup*'.
recordHit :: CheckCacheHandle -> IO ()
recordHit = bumpHit

-- | Record a live fetch/plan (miss, refresh, or disabled path that still did work).
recordFetch :: CheckCacheHandle -> IO ()
recordFetch = bumpFetch

-- | A source's newest version: the stored one, or else a fetched one, which is
-- stored. A version that waits for an architecture is not, because the others
-- usually follow within minutes.
latestUpstream :: Fetcher -> CheckCacheHandle -> PackageKey -> CacheFingerprint -> UpdateSource -> IO (Either Text Fetched)
latestUpstream fetch h key fp src =
  lookupLatest h key fp >>= \case
    Just remote -> Right (fetched remote) <$ recordHit h
    Nothing -> do
      recordFetch h
      result <- fetch src
      result <$ case result of
        Right (Fetched remote []) -> storeLatest h key fp remote
        _ -> pure ()

storeLatest ::
  CheckCacheHandle ->
  PackageKey ->
  CacheFingerprint ->
  EbuildVersion ->
  IO ()
storeLatest h key fp remote =
  storeEntry h key fp Nothing Nothing (LatestPayload (renderPV remote))

-- | Store every channel's remote PV. Call only when every channel fetch
-- succeeded.
storeChannelTargets ::
  CheckCacheHandle ->
  PackageKey ->
  CacheFingerprint ->
  [(Text, EbuildVersion)] ->
  IO ()
storeChannelTargets h key fp pvs =
  storeEntry h key fp Nothing Nothing (ChannelsPayload [(lab, renderPV pv) | (lab, pv) <- pvs])

storeDeps ::
  CheckCacheHandle ->
  PackageKey ->
  CacheFingerprint ->
  Maybe CacheFingerprint ->
  RuntimeLanePlan ->
  IO ()
storeDeps h key fp mProv plan =
  storeEntry h key fp mProv (cchTreeCommit h) (DepsPayload plan)

storeEntry ::
  CheckCacheHandle ->
  PackageKey ->
  CacheFingerprint ->
  Maybe CacheFingerprint ->
  Maybe Text ->
  CachePayload ->
  IO ()
storeEntry h key fp mProv mTree payload
  | not (cchEnabled h) = pure ()
  | otherwise = do
      now <- cchClock h
      let k = packageKeyText key
          entry =
            CacheEntry
              { ceCheckedAt = now,
                ceFingerprint = fp,
                ceOverlayProviderFp = mProv,
                ceTreeCommit = mTree,
                cePayload = payload
              }
      modifyMVar_ (cchState h) $ \st ->
        pure
          st
            { hsPackages = Map.insert k entry (hsPackages st),
              hsTouched = Map.insert k entry (hsTouched st),
              hsDirty = True
            }

-- | Flush dirty entries under exclusive lock with atomic rename.
flushCheckCache :: CheckCacheHandle -> IO ()
flushCheckCache h
  | not (cchEnabled h) = pure ()
  | otherwise = do
      st <- readMVar (cchState h)
      if not (hsDirty st) || Map.null (hsTouched st)
        then pure ()
        else withFileLock ExclusiveLock (cchPath h <> ".lock") $ do
          (diskPkgs, _) <- loadPackagesSoft (cchPath h)
          st' <- readMVar (cchState h)
          let merged = Map.union (hsTouched st') diskPkgs
              doc =
                CheckCacheDoc
                  { ccdVersion = checkCacheVersion,
                    ccdOverlay = cchOverlayAbs h,
                    ccdPackages = merged
                  }
          atomicWriteDoc (cchPath h) doc
          modifyMVar_ (cchState h) $ \s ->
            pure
              s
                { hsPackages = merged,
                  hsTouched = Map.empty,
                  hsDirty = False
                }

atomicWriteDoc :: FilePath -> CheckCacheDoc -> IO ()
atomicWriteDoc path doc = do
  createDirectoryIfMissing True (takeDirectory path)
  let tmp = path <> ".tmp"
      body = LBS.toStrict (encodeCheckCacheDoc doc)
  BS.writeFile tmp body -- allow-non-ebuild: check-cache
  renameFile tmp path -- allow-non-ebuild: check-cache

cacheStats :: CheckCacheHandle -> IO CacheStats
cacheStats h = do
  st <- readMVar (cchState h)
  pure CacheStats {csHits = hsHits st, csFetches = hsFetches st}

-- | Run metrics footer counters @check_cache.hits@ and @check_cache.misses@
-- (live fetches), the same numbers as 'cacheSummaryLine'.
recordCacheCounters :: Metrics -> CheckCacheHandle -> IO ()
recordCacheCounters m h = do
  st <- cacheStats h
  mSetCounter m "check_cache.hits" (Number (fromIntegral (csHits st)))
  mSetCounter m "check_cache.misses" (Number (fromIntegral (csFetches st)))

-- | Info summary line: @check cache: N hit, M fetch@.
cacheSummaryLine :: CheckCacheHandle -> IO (Maybe Text)
cacheSummaryLine h
  | not (cchEnabled h) && not (cchRefresh h) = pure Nothing
  | otherwise = do
      st <- cacheStats h
      pure $
        Just $
          "check cache: "
            <> T.pack (show (csHits st))
            <> " hit, "
            <> T.pack (show (csFetches st))
            <> " fetch"
