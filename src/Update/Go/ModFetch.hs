{-# LANGUAGE OverloadedStrings #-}

module Update.Go.ModFetch
  ( GoModKey (..),
    GoModFetcher,
    fetchGoModAtTag,
    parseGoReqFromMod,
    fetchGoReq,
    withGoModCache,
  )
where

import Control.Concurrent.MVar (MVar, modifyMVar, newMVar, withMVar)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import System.FilePath (normalise)
import Update.Go.Version (parseGoModGoDirective)
import Update.Http (HttpLbs)
import Update.Requirement (Requirement (..))
import Update.UpstreamFile (UpstreamFile (..), fetchFileAtTag)

-- | Cache key for go.mod at a repository ref.
data GoModKey = GoModKey
  { gmkOwner :: Text,
    gmkRepo :: Text,
    gmkTag :: Text,
    gmkSubdir :: Maybe FilePath
  }
  deriving (Eq, Ord, Show)

-- | Fetch a go.mod. Injectable for tests.
type GoModFetcher = GoModKey -> IO UpstreamFile

-- | Parse @go@ directive version from go.mod body.
parseGoReqFromMod :: Text -> Maybe Text
parseGoReqFromMod = parseGoModGoDirective

-- | The @go@ directive of a go.mod. A failed fetch is an error.
fetchGoReq :: GoModFetcher -> GoModKey -> IO (Either Text (Requirement Text))
fetchGoReq fetch key = do
  fetched <- fetch key
  pure $ case fetched of
    FileMissing -> Right (Unreadable ("tag " <> gmkTag key <> " has no " <> path))
    FileFailed err -> Left err
    FileBody body ->
      Right (maybe (Unreadable (path <> " has no readable go version")) Readable (parseGoReqFromMod body))
  where
    path = T.pack (goModPath key)

-- | Path of the go.mod in the repository.
goModPath :: GoModKey -> FilePath
goModPath key =
  case dropWhile (== '/') . normalise <$> gmkSubdir key of
    Just sub | not (null sub) -> sub <> "/go.mod"
    _ -> "go.mod"

-- | Process-local cache wrapper around a base fetcher.
--
-- The cache lock is not held across the network fetch on miss, so concurrent
-- fetches for distinct keys can proceed in parallel.
withGoModCache :: GoModFetcher -> IO GoModFetcher
withGoModCache base = do
  cacheVar <- newMVar (Map.empty :: Map GoModKey UpstreamFile)
  pure (cachedFetch cacheVar base)

cachedFetch ::
  MVar (Map GoModKey UpstreamFile) ->
  GoModFetcher ->
  GoModFetcher
cachedFetch cacheVar base key = do
  mHit <- withMVar cacheVar (pure . Map.lookup key)
  case mHit of
    Just hit -> pure hit
    Nothing -> do
      result <- base key
      modifyMVar cacheVar $ \cache ->
        case Map.lookup key cache of
          -- First insert wins on same-key races (return cached value).
          Just hit -> pure (cache, hit)
          Nothing -> pure (Map.insert key result cache, result)

-- | Fetch go.mod at tag via raw.githubusercontent.com (token optional).
fetchGoModAtTag :: HttpLbs -> Maybe Text -> GoModFetcher
fetchGoModAtTag http mToken key =
  fetchFileAtTag http mToken (gmkOwner key) (gmkRepo key) (gmkTag key) (goModPath key)
