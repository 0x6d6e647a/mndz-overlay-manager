{-# LANGUAGE OverloadedStrings #-}

-- | Files read from an upstream repository at a tag. A file that is not
-- there and a file that could not be fetched are different results, so no
-- planner can take a failed request for a missing file.
--
-- This is the one place that decides which host a file comes from, whether a
-- stored copy is used, and what is recorded about it.
module Update.UpstreamFile
  ( UpstreamFile (..),
    UpstreamFiles,
    newUpstreamFiles,
    noteListedTags,
    noteCachedTags,
    fetchFileAtTag,
  )
where

import Control.Monad (join, mfilter, when)
import Data.Aeson ((.=))
import Data.Aeson.Types (Pair)
import Data.ByteString.Lazy qualified as LBS
import Data.Foldable (for_)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8Lenient)
import Metrics.Core (Metrics (..), setCount)
import Update.Cargo.Lock (isGitCommit)
import Update.GitHub (GitHubGetError (..), GitHubHttpError (..), GitHubLatch, fetchRawFile, fetchRepoFile, formatGitHubGetError)
import Update.Http (HttpLbs)
import Update.Types (UpdateSource (..))
import Update.UpstreamStore (StoredFile (..), UpstreamStore, readStoredFile, writeStoredFile)
import Update.UpstreamTag (UpstreamVersion (..))

data UpstreamFile
  = -- | The tag has no such file (HTTP 404).
    FileMissing
  | -- | Any other failure. It says nothing about the file.
    FileFailed Text
  | FileBody Text
  deriving (Eq, Show)

-- | Owner, repo and tag.
type TagKey = (Text, Text, Text)

-- | Owner, repo, commit or full ref, and path.
type FileKey = (Text, Text, Text, FilePath)

-- | How one run reads upstream files. It reads each of them once.
data UpstreamFiles = UpstreamFiles
  { ufMetrics :: Metrics,
    ufHttp :: HttpLbs,
    ufLatch :: GitHubLatch,
    -- | Never empty.
    ufToken :: Maybe Text,
    ufStore :: UpstreamStore,
    ufCommits :: IORef (Map TagKey Text),
    ufResults :: IORef (Map FileKey UpstreamFile)
  }

newUpstreamFiles :: Metrics -> HttpLbs -> GitHubLatch -> Maybe Text -> UpstreamStore -> IO UpstreamFiles
newUpstreamFiles m http latch mToken store = do
  for_ [fetchedCounter, reusedCounter] $ \counter -> setCount m counter 0
  UpstreamFiles m http latch (mfilter (not . T.null) mToken) store <$> newIORef Map.empty <*> newIORef Map.empty

fetchedCounter, reusedCounter :: Text
fetchedCounter = "upstream_files.fetched"
reusedCounter = "upstream_files.reused"

-- | Read the files of these versions at the commits that upstream just listed.
noteListedTags :: UpstreamFiles -> UpdateSource -> [UpstreamVersion] -> IO ()
noteListedTags files src versions =
  atomicModifyIORef' (ufCommits files) (\known -> (tagCommits src versions <> known, ()))

-- | The same for the commits in a cached plan. A listing of this run wins.
noteCachedTags :: UpstreamFiles -> UpdateSource -> [UpstreamVersion] -> IO ()
noteCachedTags files src versions =
  atomicModifyIORef' (ufCommits files) (\known -> (known <> tagCommits src versions, ()))

tagCommits :: UpdateSource -> [UpstreamVersion] -> Map TagKey Text
tagCommits src versions = case src of
  GitHub owner repo _ ->
    Map.fromList
      [ ((owner, repo, tag), commit)
      | UpstreamVersion {upTag = Just tag, upCommit = Just commit} <- versions,
        isGitCommit commit
      ]
  _ -> Map.empty

-- | Read a repository file at a tag: owner, repo, raw tag, path.
fetchFileAtTag :: UpstreamFiles -> Text -> Text -> Text -> FilePath -> IO UpstreamFile
fetchFileAtTag files owner repo tag path = do
  commit <- Map.lookup (owner, repo, tag) <$> readIORef (ufCommits files)
  let ref = fromMaybe ("refs/tags/" <> tag) commit
      key = (owner, repo, ref, path)
      stored = (\c -> StoredFile owner repo c path) <$> commit
  seen <- Map.lookup key <$> readIORef (ufResults files)
  case seen of
    Just file -> pure (nameTag file)
    Nothing -> do
      kept <- join <$> traverse (readStoredFile (ufStore files)) stored
      case kept of
        Just bytes -> remember key (body bytes) (mBump metrics reusedCounter 1)
        Nothing -> do
          fetched <- request ref (fromMaybe tag commit)
          case fetched of
            -- Nothing was requested, so there is nothing to record. The
            -- message stays as it is, because reports leave it out.
            Left (GitHubErrAborted err) -> pure (FileFailed err)
            Left (GitHubErrHttp e) | gheStatus e == 404 -> remember key FileMissing (record commit "missing" [])
            Left err -> do
              let reason = formatGitHubGetError err
              remember key (FileFailed reason) (record commit "failed" ["reason" .= reason])
            Right received -> do
              let bytes = LBS.toStrict received
              for_ stored $ \file -> writeStoredFile (ufStore files) file bytes
              remember key (body bytes) $ do
                record commit "fetched" []
                mBump metrics fetchedCounter 1
  where
    metrics = ufMetrics files
    body = FileBody . decodeUtf8Lenient

    request apiRef rawRef = case ufToken files of
      Just token -> fetchRepoFile (ufLatch files) (ufHttp files) (Just token) owner repo apiRef path
      Nothing -> fetchRawFile (ufHttp files) owner repo rawRef path

    -- When two threads read a file at once, the first result is the one that
    -- is used and recorded.
    remember key file note = do
      (new, first) <- atomicModifyIORef' (ufResults files) $ \results ->
        case Map.lookup key results of
          Just other -> (results, (False, other))
          Nothing -> (Map.insert key file results, (True, file))
      when new note
      pure (nameTag first)

    -- The URL does not show which version failed.
    nameTag = \case
      FileFailed err -> FileFailed (err <> " (tag " <> tag <> ")")
      file -> file

    record :: Maybe Text -> Text -> [Pair] -> IO ()
    record commit result more =
      mEvent metrics "upstream_file" $
        [ "repository" .= (owner <> "/" <> repo),
          "tag" .= tag,
          "path" .= path,
          "host" .= (if isJust (ufToken files) then "api.github.com" else "raw.githubusercontent.com" :: Text),
          "result" .= result
        ]
          <> ["commit" .= c | Just c <- [commit]]
          <> more
