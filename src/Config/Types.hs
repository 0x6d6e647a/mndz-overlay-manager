{-# LANGUAGE OverloadedStrings #-}

module Config.Types
  ( OverlayConfig (..),
    CheckCacheTtl (..),
    defaultCheckCacheTtl,
    parseCheckCacheTtl,
    defaultGentooTreeMaxAge,
    defaultMaterializeBaseCheckInterval,
    CacheMaxSize (..),
    defaultSmokeCompileCacheMaxSize,
    defaultSmokeImageRefreshInterval,
    parseByteSizeFor,
    CountSettings (..),
    noCountSettings,
  )
where

import Control.Applicative ((<|>))
import Control.Monad ((>=>))
import Data.Char (isDigit, toLower)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (NominalDiffTime)
import GHC.Generics (Generic)
import Process.Priority (PriorityRequest, SettingSource (..), checkIoLevel, checkNice, parseIoClass, priorityRequest)
import Toml.Schema (FromValue (..), ParseTable, optKey, optKeyOf, parseTableFromValue, reqKey)

-- | Effective check-cache TTL after config load.
--
-- Omitted key → 'defaultCheckCacheTtl' (5 minutes). Zero duration disables
-- read and write for the run.
data CheckCacheTtl
  = CacheDisabled
  | CacheTtl NominalDiffTime
  deriving (Eq, Show)

-- | Default when @check-cache-ttl@ is omitted: five minutes.
defaultCheckCacheTtl :: CheckCacheTtl
defaultCheckCacheTtl = CacheTtl (5 * 60)

-- | Pure single-unit duration parser for @check-cache-ttl@.
--
-- Accepts a non-negative integer coefficient and one case-insensitive unit
-- among @s@ / @m@ / @h@ / @d@ (for example @30s@, @5m@, @1h@, @2d@). Bare
-- @0@ (no unit) and any zero coefficient disable the cache. Rejects empty
-- strings, bare non-zero integers, multi-unit strings, and unknown units.
parseCheckCacheTtl :: Text -> Either String CheckCacheTtl
parseCheckCacheTtl raw = toTtl <$> parseDurationFor "check-cache-ttl" raw
  where
    toTtl d
      | d == 0 = CacheDisabled
      | otherwise = CacheTtl d

-- | Default when @gentoo-tree-max-age@ is omitted: six hours.
defaultGentooTreeMaxAge :: NominalDiffTime
defaultGentooTreeMaxAge = 6 * 60 * 60

-- | Default when @materialize-base-check-interval@ is omitted: three days.
defaultMaterializeBaseCheckInterval :: NominalDiffTime
defaultMaterializeBaseCheckInterval = 3 * 24 * 60 * 60

-- | Default when @smoke-image-refresh-interval@ is omitted: seven days.
defaultSmokeImageRefreshInterval :: NominalDiffTime
defaultSmokeImageRefreshInterval = 7 * 24 * 60 * 60

data CacheMaxSize = CacheAuto | CacheBytes Integer
  deriving (Eq, Show)

defaultSmokeCompileCacheMaxSize :: CacheMaxSize
defaultSmokeCompileCacheMaxSize = CacheAuto

parseCacheMaxSize :: Text -> Either String CacheMaxSize
parseCacheMaxSize "auto" = Right CacheAuto
parseCacheMaxSize raw = CacheBytes <$> parseByteSizeFor "smoke-compile-cache-max-size" raw

-- | Byte-size parser: a non-negative integer with an optional
-- case-insensitive @KiB@, @MiB@, or @GiB@ suffix (for example @3GiB@,
-- @512MiB@, @1073741824@). Errors name @key@.
parseByteSizeFor :: String -> Text -> Either String Integer
parseByteSizeFor key raw =
  let t = T.unpack (T.strip raw)
      (digits, unitStr) = span isDigit t
      invalid = Left $ key <> ": invalid size " <> show t <> " (expected e.g. 3GiB, 512MiB, or a byte count)"
   in case (t, digits) of
        ([], _) -> Left $ key <> ": empty size"
        ('-' : _, _) -> Left $ key <> ": negative size " <> show t
        (_, []) -> invalid
        _ -> case map toLower unitStr of
          "" -> Right (read digits)
          "kib" -> Right (read digits * 1024)
          "mib" -> Right (read digits * 1024 * 1024)
          "gib" -> Right (read digits * 1024 * 1024 * 1024)
          _ -> invalid

-- | Single-unit duration parser shared by every duration key. Same syntax as
-- 'parseCheckCacheTtl'; bare @0@ and zero coefficients parse as zero. Errors
-- name @key@.
parseDurationFor :: String -> Text -> Either String NominalDiffTime
parseDurationFor key raw =
  let t = T.strip raw
   in if T.null t
        then Left $ key <> ": empty duration"
        else
          if t == "0"
            then Right 0
            else parseWithUnit key t

parseWithUnit :: String -> Text -> Either String NominalDiffTime
parseWithUnit key t =
  let s = T.unpack t
      (digits, unitStr) = span isDigit s
   in if null digits
        then Left $ key <> ": invalid duration " <> show (T.unpack t)
        else case unitStr of
          [] ->
            Left $
              key
                <> ": bare integer without unit "
                <> show (T.unpack t)
                <> " (use e.g. 5m, or 0 / 0s for zero)"
          [u] ->
            case toLower u of
              's' -> finish (read digits :: Integer) 1
              'm' -> finish (read digits :: Integer) 60
              'h' -> finish (read digits :: Integer) (60 * 60)
              'd' -> finish (read digits :: Integer) (24 * 60 * 60)
              _ ->
                Left $
                  key
                    <> ": unknown unit in "
                    <> show (T.unpack t)
                    <> " (expected s, m, h, or d)"
          _ ->
            Left $
              key
                <> ": multi-unit or invalid duration "
                <> show (T.unpack t)
                <> " (single unit only, e.g. 1h not 1h30m)"
  where
    finish n mult
      | n < 0 =
          Left $ key <> ": negative duration " <> show (T.unpack t)
      | otherwise =
          Right (fromInteger (n * mult) :: NominalDiffTime)

instance FromValue CheckCacheTtl where
  fromValue v = do
    txt <- fromValue v
    case parseCheckCacheTtl txt of
      Left err -> fail err
      Right ttl -> pure ttl

data OverlayConfig = OverlayConfig
  { overlayPath :: FilePath,
    assetsPath :: Maybe FilePath,
    githubToken :: Maybe Text,
    -- | Optional private Portage DISTDIR for @ebuild … manifest@ (see @--distfiles-path@).
    distfilesPath :: Maybe FilePath,
    -- | Check-cache TTL (default 5m when omitted; zero disables).
    checkCacheTtl :: CheckCacheTtl,
    -- | Private key for an assets git push. Stored as written: no @~@ expansion
    -- and no disk access at parse. Omitted stays 'Nothing'.
    sshIdentity :: Maybe FilePath,
    -- | Managed Gentoo tree max age (default 6h). Zero makes every run sync.
    gentooTreeMaxAge :: NominalDiffTime,
    -- | Materialize stage3 base check interval (default 3d).
    materializeBaseCheckInterval :: NominalDiffTime,
    -- | Smoke compile cache size policy across both volumes.
    smokeCompileCacheMaxSize :: CacheMaxSize,
    -- | Longest use of a smoke image before it is refreshed against the
    -- current tree (default 7d): the native smoke image and the prefix
    -- image's refresh layer.
    smokeImageRefreshInterval :: NominalDiffTime,
    -- | @nice@, @ionice-class@ and @ionice-level@ (each optional).
    configPriority :: PriorityRequest,
    -- | @jobs@, @net-jobs@, @make-jobs@ and @xz-threads@ (each optional).
    configCounts :: CountSettings
  }
  deriving (Eq, Show, Generic)

-- | Parallelism counts set in the config; 'Nothing' leaves the command default.
data CountSettings = CountSettings
  { csJobs :: Maybe Int,
    csNetJobs :: Maybe Int,
    csMakeJobs :: Maybe Int,
    csXzThreads :: Maybe Int
  }
  deriving (Eq, Show)

-- | No count set in the config.
noCountSettings :: CountSettings
noCountSettings = CountSettings Nothing Nothing Nothing Nothing

instance FromValue OverlayConfig where
  fromValue =
    parseTableFromValue $
      OverlayConfig
        <$> reqKey "overlay-path"
        <*> optKey "assets-path"
        <*> optKey "github-token"
        <*> optKey "distfiles-path"
        <*> (fromMaybe defaultCheckCacheTtl <$> optKey "check-cache-ttl")
        <*> optKey "ssh-identity"
        <*> durationKey "gentoo-tree-max-age" defaultGentooTreeMaxAge
        <*> durationKey "materialize-base-check-interval" defaultMaterializeBaseCheckInterval
        <*> ( fromMaybe defaultSmokeCompileCacheMaxSize
                <$> optKeyOf "smoke-compile-cache-max-size" (fromValue >=> either fail pure . parseCacheMaxSize)
            )
        <*> durationKey "smoke-image-refresh-interval" defaultSmokeImageRefreshInterval
        <*> priorityKeys
        <*> countKeys
    where
      durationKey key def =
        fromMaybe def
          <$> optKeyOf key (fromValue >=> either fail pure . parseDurationFor (T.unpack key))

-- | The priority keys, validated like the matching options.
priorityKeys :: ParseTable l PriorityRequest
priorityKeys = do
  nice <- optKeyOf "nice" (fromValue >=> either fail pure . checkNice FromConfig)
  cls <- optKeyOf "ionice-class" (fromValue >=> either fail pure . parseIoClass FromConfig)
  level <- optKeyOf "ionice-level" (fromValue >=> either fail pure . checkIoLevel FromConfig)
  either fail pure (priorityRequest FromConfig nice cls level)

-- | The count keys: each a positive integer, errors name the key.
countKeys :: ParseTable l CountSettings
countKeys =
  CountSettings
    <$> countKey "jobs"
    <*> countKey "net-jobs"
    <*> countKey "make-jobs"
    <*> countKey "xz-threads"
  where
    countKey key =
      optKeyOf key $ \v -> do
        n <- fromValue v <|> fail (T.unpack key <> " must be a positive integer")
        checkPositive (T.unpack key) n

-- | A count is a positive integer that fits an 'Int'.
checkPositive :: (MonadFail m) => String -> Integer -> m Int
checkPositive key n
  | n >= 1 && n <= toInteger (maxBound :: Int) = pure (fromInteger n)
  | otherwise = fail (key <> " must be a positive integer")
