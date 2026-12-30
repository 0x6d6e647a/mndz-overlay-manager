{-# LANGUAGE OverloadedStrings #-}

-- | Minimal fake HTTP responses for Unit tests (no live network).
module Test.HttpFake
  ( fakeClient,
    fakeGitHub,
    fakeResponse,
    fakeResponseHeaders,
  )
where

import Data.Aeson (encode, object, (.=))
import Data.ByteString.Lazy qualified as LBS
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.Maybe (fromMaybe)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8)
import Network.HTTP.Client (Request, host, parseRequest_, path, queryString)
import Network.HTTP.Client.Internal (Response (..), ResponseClose (..))
import Network.HTTP.Types (ResponseHeaders, Status (..), http11, parseQuery, urlDecode)
import Update.Http (HttpClient (..), requestUrl)

-- | The run's HTTP client over a fake server. It never waits.
fakeClient :: (Request -> IO (Response LBS.ByteString)) -> IO HttpClient
fakeClient send = HttpClient send (\_ -> pure ()) (pure 0) <$> newIORef mempty

-- | A client of a GitHub whose API and file CDN have the same files, and the
-- URLs it was asked for so far, with their queries.
fakeGitHub ::
  -- | The tags of @owner/repo@ with their commits.
  (T.Text -> IO [(T.Text, T.Text)]) ->
  -- | The answer for @owner/repo/ref/path@. The ref is a commit or a tag, as
  -- it was requested.
  (T.Text -> IO (Response LBS.ByteString)) ->
  IO (HttpClient, IO [T.Text])
fakeGitHub tagsOf file = do
  urls <- newIORef []
  client <- fakeClient $ \req -> do
    atomicModifyIORef' urls (\seen -> (requestUrl req <> decodeUtf8 (queryString req) : seen, ()))
    let segments = T.splitOn "/" (T.drop 1 (decodeUtf8 (urlDecode False (path req))))
        ref = maybe "main" decodeUtf8 (fromMaybe Nothing (lookup "ref" (parseQuery (queryString req))))
    case (host req, segments) of
      ("raw.githubusercontent.com", _) -> file (T.intercalate "/" segments)
      ("api.github.com", "repos" : owner : repo : "contents" : rest) ->
        file (T.intercalate "/" ([owner, repo, fromMaybe ref (T.stripPrefix "refs/tags/" ref)] <> rest))
      ("api.github.com", ["repos", owner, repo, "tags"]) -> do
        tags <- tagsOf (owner <> "/" <> repo)
        pure (fakeResponse 200 (encode [object ["name" .= name, "commit" .= object ["sha" .= commit]] | (name, commit) <- tags]))
      _ -> pure (fakeResponse 404 "{\"message\":\"Not Found\"}")
  pure (client, reverse <$> readIORef urls)

-- | Build a Response with the given status code and body.
fakeResponse :: Int -> LBS.ByteString -> Response LBS.ByteString
fakeResponse code = fakeResponseHeaders code []

-- | Like 'fakeResponse' with response headers (rate-limit tests).
fakeResponseHeaders ::
  Int ->
  ResponseHeaders ->
  LBS.ByteString ->
  Response LBS.ByteString
fakeResponseHeaders code headers body =
  Response
    { responseStatus = Status code "",
      responseVersion = http11,
      responseHeaders = headers,
      responseBody = body,
      responseCookieJar = mempty,
      responseClose' = ResponseClose (pure ()),
      responseOriginalRequest = dummyRequest,
      responseEarlyHints = []
    }

dummyRequest :: Request
dummyRequest = parseRequest_ "http://example.invalid/"
