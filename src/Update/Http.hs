{-# LANGUAGE OverloadedStrings #-}

-- | The HTTP client that every request of a run goes through. It decides
-- which failures are worth another attempt, words them, and counts them per
-- host, so no caller can leave that out.
module Update.Http
  ( -- * Client
    HttpLbs,
    HttpClient (..),
    newHttpClient,
    newHttpClientWith,
    httpLbsEither,
    tryHttp,
    nextRetryWait,

    -- * Failures
    GitHubHttpError (..),
    formatGitHubHttpError,
    httpErrorFromResponse,
    httpErrorText,
    requestUrl,
    HostFailures (..),
    failingHostWarnings,
    hostWarnings,

    -- * Version feeds
    fetchHttpWithHttp,
    fetchHttpJsonWithHttp,
    fetchAptIndexWithHttp,
    aptIndexVersions,
    newestCommonVersion,
    resolveGrokBotCommit,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.MVar (modifyMVar, newMVar)
import Control.Exception (SomeAsyncException (..), SomeException, fromException, tryJust)
import Control.Monad (unless, (<=<))
import Data.Aeson (Value (..), eitherDecode, withObject, (.:), (.:?))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Aeson.Types (parseMaybe)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BS8
import Data.ByteString.Lazy.Char8 qualified as L8
import Data.Containers.ListUtils (nubOrd)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.List (maximumBy)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isNothing, listToMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8With)
import Data.Text.Encoding.Error (lenientDecode)
import GHC.Clock (getMonotonicTime)
import Metrics.Core (Metrics)
import Metrics.Http (instrumentManagerSettings)
import Network.HTTP.Client
  ( HttpException (..),
    HttpExceptionContent (..),
    ManagerSettings (..),
    Request,
    Response,
    host,
    httpLbs,
    method,
    newManager,
    parseRequest,
    path,
    port,
    responseBody,
    responseHeaders,
    responseStatus,
    responseTimeout,
    secure,
  )
import Network.HTTP.Client.Internal (ResponseTimeout (..))
import Network.HTTP.Client.TLS (tlsManagerSettings)
import Network.HTTP.Types.Status (statusCode)
import Overlay.Version
  ( EbuildVersion (..),
    comparePV,
    parseEbuildVersion,
    renderPVNoRev,
  )
import Text.Read (readMaybe)
import Update.Types (Feed (..), Fetched (..), PackageKey, UpdateSource (..), fetched)

------------------------------------------------------------------------
-- Client

-- | Send a request and read the whole response. 'Left' is a failure that says
-- nothing about the request itself: no usable reply, or a 5xx status.
-- Injectable for tests (no live network).
type HttpLbs = Request -> IO (Either Text (Response L8.ByteString))

-- | One per run. Tests replace the first three fields.
data HttpClient = HttpClient
  { -- | One attempt.
    hcSend :: Request -> IO (Response L8.ByteString),
    -- | Wait this many seconds. An asynchronous exception ends the wait.
    hcWait :: Double -> IO (),
    -- | Seconds on a clock that never goes back.
    hcNow :: IO Double,
    -- | Failed attempts of reads, by host.
    hcFailures :: IORef (Map Text HostFailures)
  }

-- | The production client. Each attempt is one run metrics @http@ span when
-- recording.
newHttpClient :: Metrics -> IO HttpClient
newHttpClient m = newHttpClientWith (instrumentManagerSettings m tlsManagerSettings)

-- | A client over connections with these settings. A connection manager loads
-- the TLS certificates, so each is made on first use.
newHttpClientWith :: ManagerSettings -> IO HttpClient
newHttpClientWith settings = do
  readManager <- onFirstUse (newManager settings)
  -- http-client sends any request again when a reused connection turns out to
  -- be closed. A write must be sent once, so writes never reuse one.
  writeManager <- onFirstUse (newManager settings {managerIdleConnectionCount = 0})
  failures <- newIORef Map.empty
  pure
    HttpClient
      { hcSend = \req -> httpLbs req =<< if isRead req then readManager else writeManager,
        hcWait = threadDelay . round . (* 1_000_000),
        hcNow = getMonotonicTime,
        hcFailures = failures
      }

onFirstUse :: IO a -> IO (IO a)
onFirstUse create = do
  made <- newMVar Nothing
  pure . modifyMVar made $ \case
    Just x -> pure (Just x, x)
    Nothing -> (\x -> (Just x, x)) <$> create

-- | Whether a request only reads, so that sending it again is safe.
isRead :: Request -> Bool
isRead req = method req `elem` ["GET", "HEAD"]

-- | The runner. A read is sent again after a transient failure, as
-- 'nextRetryWait' allows. A write is sent once.
httpLbsEither :: HttpClient -> HttpLbs
httpLbsEither client req = do
  started <- hcNow client
  attempt started 1
  where
    attempt started n = do
      result <- tryHttp (hcSend client req)
      case either (Left . exceptionFailure req) (responseFailure req) result of
        Right resp -> pure (Right resp)
        Left failure
          | isRead req && rfTransient failure -> do
              elapsed <- subtract started <$> hcNow client
              let next = nextRetryWait n elapsed
              recordFailure client req failure (isNothing next)
              case next of
                Just wait -> hcWait client wait >> attempt started (n + 1)
                Nothing -> pure (Left (rfText failure n))
          | otherwise -> pure (Left (rfText failure n))

-- | Seconds to wait before the next attempt of a read, from the number of
-- failed attempts and the seconds since the first one started. At most 6
-- attempts, and none starts later than 60 seconds after the first.
nextRetryWait :: Int -> Double -> Maybe Double
nextRetryWait failed elapsed =
  case drop (failed - 1) [0.5, 1, 2, 4, 8] of
    wait : _ | elapsed + wait <= 60 -> Just wait
    _ -> Nothing

-- | Catch the exceptions a request can fail with. One that was sent to this
-- thread, such as a cancellation, passes through.
tryHttp :: IO a -> IO (Either SomeException a)
tryHttp = tryJust $ \e -> case fromException e of
  Just (SomeAsyncException _) -> Nothing
  Nothing -> Just e

------------------------------------------------------------------------
-- Failures

data RequestFailure = RequestFailure
  { -- | What went wrong, without the URL.
    rfKind :: Text,
    -- | The message after this many attempts.
    rfText :: Int -> Text,
    -- | Whether the same request can succeed on another attempt.
    rfTransient :: Bool
  }

-- | A 5xx response is a failure of the server. Any other one is an answer.
responseFailure :: Request -> Response L8.ByteString -> Either RequestFailure (Response L8.ByteString)
responseFailure req resp
  | gheStatus err < 500 = Right resp
  | otherwise =
      Left
        RequestFailure
          { rfKind = "HTTP " <> tshow (gheStatus err),
            rfText = formatHttpErrorAfter err,
            rfTransient = True
          }
  where
    err = httpErrorFromResponse req resp

-- | Exceptions of http-client. Only a few of them carry a detail that is safe
-- to show: some hold the request or its headers.
exceptionFailure :: Request -> SomeException -> RequestFailure
exceptionFailure req e = case fromException e of
  Just (InvalidUrlException url reason) ->
    RequestFailure
      { rfKind = "invalid URL",
        rfText = const (oneLine ("invalid URL " <> withoutQuery (T.pack url) <> ": " <> T.pack reason)),
        rfTransient = False
      }
  Just (HttpExceptionRequest _ content) -> case content of
    ResponseTimeout -> transient ("no reply within " <> limit) "from" Nothing
    ConnectionTimeout -> transient ("no connection within " <> limit) "to" Nothing
    ConnectionFailure cause -> transient "could not connect" "to" (Just cause)
    InternalException cause -> transient "connection failed" "to" (Just cause)
    NoResponseDataReceived -> transient "connection closed without a reply" "from" Nothing
    IncompleteHeaders -> transient "connection broke during the reply" "from" Nothing
    ResponseBodyTooShort {} -> transient "connection broke during the reply" "from" Nothing
    InvalidChunkHeaders -> transient "connection broke during the reply" "from" Nothing
    ConnectionClosed -> transient "connection broke during the reply" "from" Nothing
    TooManyRedirects {} -> final "too many redirects"
    other -> final ("request failed (" <> T.takeWhile (/= ' ') (tshow other) <> ")")
  -- http-client does not wrap an I/O or TLS error while the body is read.
  Nothing -> transient "connection failed" "to" (Just e)
  where
    transient kind preposition cause =
      RequestFailure
        { rfKind = kind,
          rfText = \attempts ->
            kind
              <> " "
              <> preposition
              <> " "
              <> requestUrl req
              <> afterAttempts attempts
              <> maybe "" ((": " <>) . oneLine . tshow) cause,
          rfTransient = True
        }
    final kind =
      RequestFailure
        { rfKind = kind,
          rfText = const (kind <> " from " <> requestUrl req),
          rfTransient = False
        }
    limit = case responseTimeout req of
      ResponseTimeoutMicro us | us >= 1_000_000 -> tshow (us `div` 1_000_000) <> " s"
      -- The default of http-client, which no manager here changes.
      _ -> "30 s"

afterAttempts :: Int -> Text
afterAttempts attempts
  | attempts > 1 = " after " <> tshow attempts <> " attempts"
  | otherwise = ""

-- | The URL of a request without its query, which can hold a signature.
requestUrl :: Request -> Text
requestUrl req =
  (if secure req then "https://" else "http://")
    <> utf8 (host req)
    <> (if port req == (if secure req then 443 else 80) then "" else ":" <> tshow (port req))
    <> utf8 (path req)

withoutQuery :: Text -> Text
withoutQuery = T.takeWhile (/= '?')

utf8 :: ByteString -> Text
utf8 = decodeUtf8With lenientDecode

oneLine :: Text -> Text
oneLine = T.unwords . T.words

tshow :: (Show a) => a -> Text
tshow = T.pack . show

-- | An HTTP error status with what the response says about it: the JSON
-- message, and the quota headers that @api.github.com@ sends.
data GitHubHttpError = GitHubHttpError
  { gheStatus :: Int,
    gheUrl :: Text,
    gheMessage :: Maybe Text,
    gheRemaining :: Maybe Int,
    gheReset :: Maybe Int
  }
  deriving (Eq, Show)

-- | Operator log line: status, URL, JSON message, remaining, reset.
formatGitHubHttpError :: GitHubHttpError -> Text
formatGitHubHttpError e = formatHttpErrorAfter e 1

formatHttpErrorAfter :: GitHubHttpError -> Int -> Text
formatHttpErrorAfter e attempts =
  "HTTP " <> tshow (gheStatus e) <> " from " <> gheUrl e <> afterAttempts attempts <> msg <> quota
  where
    msg = case gheMessage e of
      Just m | not (T.null m) -> ": " <> m
      _ -> ""
    quota =
      case (gheRemaining e, gheReset e) of
        (Nothing, Nothing) -> ""
        (mr, mreset) ->
          " (remaining="
            <> maybe "?" tshow mr
            <> ", reset="
            <> maybe "?" tshow mreset
            <> ")"

httpErrorFromResponse :: Request -> Response L8.ByteString -> GitHubHttpError
httpErrorFromResponse req resp =
  GitHubHttpError
    { gheStatus = statusCode (responseStatus resp),
      gheUrl = requestUrl req,
      gheMessage = jsonErrorMessage (responseBody resp),
      gheRemaining = headerInt "x-ratelimit-remaining",
      gheReset = headerInt "x-ratelimit-reset"
    }
  where
    headerInt name = lookup name (responseHeaders resp) >>= readMaybe . BS8.unpack

-- | The message for a response that is not a success.
httpErrorText :: Request -> Response L8.ByteString -> Text
httpErrorText req = formatGitHubHttpError . httpErrorFromResponse req

-- | GitHub's @message@, with the field and code of each validation error.
jsonErrorMessage :: L8.ByteString -> Maybe Text
jsonErrorMessage body =
  case eitherDecode body of
    Left _ -> Nothing
    Right val -> parseMaybe parser val
  where
    parser = withObject "error" $ \o -> do
      message <- o .: "message"
      errors <- o .:? "errors"
      let details = case errors of
            Just (Array items) -> concatMap detail items
            _ -> []
      pure . oneLine $ message <> if null details then "" else " (" <> T.intercalate ", " details <> ")"
    detail = \case
      Object o | Just (String code) <- KeyMap.lookup "code" o -> [T.unwords (catMaybes [text =<< KeyMap.lookup "field" o, Just code])]
      _ -> []
    text = \case
      String t -> Just t
      _ -> Nothing

-- | The failed attempts of reads from one host in this run.
data HostFailures = HostFailures
  { hfAttempts :: Int,
    -- | What went wrong with the last one.
    hfLast :: Text,
    -- | URLs whose attempts ran out.
    hfExhausted :: Set Text
  }
  deriving (Eq, Show)

recordFailure :: HttpClient -> Request -> RequestFailure -> Bool -> IO ()
recordFailure client req failure exhausted =
  atomicModifyIORef' (hcFailures client) $ \hosts -> (Map.insertWith add (utf8 (host req)) new hosts, ())
  where
    new = HostFailures 1 (rfKind failure) (if exhausted then Set.singleton (requestUrl req) else Set.empty)
    add latest old = HostFailures (hfAttempts old + 1) (hfLast latest) (hfExhausted old <> hfExhausted latest)

-- | One warning for each host whose attempts ran out for some URL, from the
-- failed packages and their messages. A package counts for a host when its
-- message names such a URL.
failingHostWarnings :: Map Text HostFailures -> [(PackageKey, Text)] -> [Text]
failingHostWarnings hosts failed =
  [ name
      <> " failed "
      <> counted (hfAttempts failures) "time" "times"
      <> " (last: "
      <> hfLast failures
      <> "); "
      <> packages (Set.size (Set.fromList [package | (package, message) <- failed, any (`T.isInfixOf` message) (hfExhausted failures)]))
      <> " failed because of it. This is a problem at that host or the connection to it; try again later."
  | (name, failures) <- Map.toList hosts,
    not (Set.null (hfExhausted failures))
  ]
  where
    packages 0 = "no package"
    packages n = counted n "package" "packages"
    counted :: Int -> Text -> Text -> Text
    counted n one many = tshow n <> " " <> if n == 1 then one else many

-- | 'failingHostWarnings' for this run so far.
hostWarnings :: HttpClient -> [(PackageKey, Text)] -> IO [Text]
hostWarnings client failed = (`failingHostWarnings` failed) <$> readIORef (hcFailures client)

------------------------------------------------------------------------
-- Version feeds

-- | Fetch version body from an Http primary (and optional fallback) URL.
fetchHttpWithHttp :: HttpLbs -> UpdateSource -> IO (Either Text EbuildVersion)
fetchHttpWithHttp http = \case
  Http primary mFallback -> do
    primaryResult <- tryUrl http primary
    case primaryResult of
      Right v -> pure (Right v)
      Left _ ->
        case mFallback of
          Nothing -> pure primaryResult
          Just fb -> tryUrl http fb
  other ->
    pure (Left ("Update.Http: not an Http source: " <> T.pack (show other)))

tryUrl :: HttpLbs -> Text -> IO (Either Text EbuildVersion)
tryUrl http urlText = do
  ebody <- getUrlBody http urlText
  pure $ case ebody of
    Left err -> Left err
    Right raw ->
      let body = T.strip (T.pack (L8.unpack raw))
       in if T.null body
            then Left ("empty version body from " <> urlText)
            else Right (parseEbuildVersion body)

-- | GET a URL and return the raw 2xx body.
getUrlBody :: HttpLbs -> Text -> IO (Either Text L8.ByteString)
getUrlBody http urlText = do
  req0 <- parseRequest (T.unpack urlText)
  let req = req0 {method = "GET"}
  eres <- http req
  pure $ case eres of
    Left err -> Left err
    Right resp ->
      let code = statusCode (responseStatus resp)
       in if code >= 200 && code < 300
            then Right (responseBody resp)
            else Left (httpErrorText req resp)

-- | Read @httpJsonField@ of each feed. A feed only names its current version
-- and has every earlier one too, so the lowest of them is common to all.
fetchHttpJsonWithHttp :: HttpLbs -> UpdateSource -> IO (Either Text Fetched)
fetchHttpJsonWithHttp http = \case
  HttpJson feeds field ->
    (common <=< sequence) <$> mapM (\feed -> fmap ((feed,) . parseEbuildVersion) <$> fetchJsonVersion http field (feedUrl feed)) feeds
  other ->
    pure (Left ("Update.Http: not an HttpJson source: " <> T.pack (show other)))
  where
    common = \case
      [] -> Left "HttpJson: no feed URL"
      versions@((_, v) : _) -> Right (heldBack (foldl' lower v (map snd versions)) versions)
    lower a b = if comparePV b a == Just LT then b else a

-- | The version that every feed has, given the newest one of each.
heldBack :: EbuildVersion -> [(Feed, EbuildVersion)] -> Fetched
heldBack version newest
  | all ((/= Just GT) . (`comparePV` version) . snd) newest = fetched version
  | otherwise = Fetched version [(arch, v) | (Feed (Just arch) _, v) <- newest]

fetchJsonVersion :: HttpLbs -> Text -> Text -> IO (Either Text Text)
fetchJsonVersion http field url = do
  ebody <- getUrlBody http url
  pure $ case ebody of
    Left err -> Left err
    Right body -> jsonVersionField url field body

jsonVersionField :: Text -> Text -> L8.ByteString -> Either Text Text
jsonVersionField url field body =
  case decodeObject url body of
    Left err -> Left err
    Right obj ->
      case lookupStringField url field obj of
        Left err -> Left err
        Right stripped ->
          case parseEbuildVersion stripped of
            Numeric {} -> Right stripped
            Raw _ ->
              Left
                ( "HttpJson: field "
                    <> field
                    <> " is not a version string from "
                    <> url
                )

-- | Read every index and take the newest version that all of them list. An
-- architecture that is published late therefore holds the version back.
fetchAptIndexWithHttp :: HttpLbs -> UpdateSource -> IO (Either Text Fetched)
fetchAptIndexWithHttp http = \case
  AptIndex package feeds
    | null feeds -> pure (Left "AptIndex: no index URL")
    | otherwise -> do
        eListed <- mapM (fetchAptVersions http package . feedUrl) feeds
        pure $ do
          listed <- sequence eListed
          case newestCommonVersion listed of
            Just version -> Right (heldBack version [(feed, newest) | (feed, versions) <- zip feeds listed, Just newest <- [newestCommonVersion [versions]]])
            Nothing -> Left ("AptIndex: no version of " <> package <> " is common to all indexes")
  other ->
    pure (Left ("Update.Http: not an AptIndex source: " <> T.pack (show other)))

fetchAptVersions :: HttpLbs -> Text -> Text -> IO (Either Text [EbuildVersion])
fetchAptVersions http package url = do
  ebody <- getUrlBody http url
  pure $ case aptIndexVersions package . utf8 . L8.toStrict <$> ebody of
    Right [] -> Left ("AptIndex: no usable entry for " <> package <> " in " <> url)
    listed -> listed

-- | The versions that an apt @Packages@ index lists for a package, in the
-- index's order. A version that is not a numeric PV is left out.
--
-- Blank lines separate the entries. A field starts at the beginning of its
-- line, and the lines that continue its value start with a space or a tab.
aptIndexVersions :: Text -> Text -> [EbuildVersion]
aptIndexVersions package index =
  [ version
  | entry <- entries (map T.stripEnd (T.lines index)),
    field "Package" entry == Just package,
    Just version@(Numeric _ Nothing) <- [parseEbuildVersion <$> field "Version" entry]
  ]
  where
    entries ls = case break T.null (dropWhile T.null ls) of
      ([], _) -> []
      (entry, rest) -> entry : entries rest
    field name entry =
      listToMaybe [T.strip value | Just value <- map (T.stripPrefix (name <> ":")) entry]

-- | The newest version that every list has.
newestCommonVersion :: [[EbuildVersion]] -> Maybe EbuildVersion
newestCommonVersion = \case
  [] -> Nothing
  first : rest -> case filter (\v -> all (v `elem`) rest) first of
    [] -> Nothing
    common -> Just (maximumBy newer common)
  where
    newer a b = fromMaybe EQ (comparePV a b)

-- | One stable-feed document used to pin @GROK_BOT_COMMIT@.
data GrokBotFeed = GrokBotFeed
  { gbfFeed :: Feed,
    gbfVersion :: Text,
    gbfCommit :: Text,
    gbfDebUrl :: Text
  }

-- | GET both feeds again and return the @commitSha@ of those that report the
-- planned version. An architecture that is ahead reports the commit of its own
-- newer version. This does not trust a version cached earlier.
resolveGrokBotCommit ::
  HttpLbs ->
  UpdateSource ->
  EbuildVersion ->
  IO (Either Text Text)
resolveGrokBotCommit http src planned =
  case src of
    HttpJson feeds field ->
      ((`plannedCommit` planned) <=< sequence) <$> mapM (fetchGrokBotFeed http field) feeds
    other ->
      pure
        ( Left
            ( "grok-bot-bin: expected HttpJson feeds, got "
                <> T.pack (show other)
            )
        )

fetchGrokBotFeed :: HttpLbs -> Text -> Feed -> IO (Either Text GrokBotFeed)
fetchGrokBotFeed http field feed = (>>= parseGrokBotFeed feed field) <$> getUrlBody http (feedUrl feed)

parseGrokBotFeed :: Feed -> Text -> L8.ByteString -> Either Text GrokBotFeed
parseGrokBotFeed feed field body = do
  let url = feedUrl feed
  obj <- decodeObject url body
  version <- jsonVersionField url field body
  commit <- lookupStringField url "commitSha" obj
  debUrl <- lookupStringField url "debUrl" obj
  pure
    GrokBotFeed
      { gbfFeed = feed,
        gbfVersion = version,
        gbfCommit = commit,
        gbfDebUrl = debUrl
      }

decodeObject :: Text -> L8.ByteString -> Either Text (KeyMap.KeyMap Value)
decodeObject url body =
  case eitherDecode body of
    Right (Object obj) -> Right obj
    _ -> Left ("HttpJson: body is not a JSON object from " <> url)

lookupStringField :: Text -> Text -> KeyMap.KeyMap Value -> Either Text Text
lookupStringField url field obj =
  case KeyMap.lookup (Key.fromText field) obj of
    Nothing -> Left ("HttpJson: missing field " <> field <> " from " <> url)
    Just (String t) -> Right (T.strip t)
    Just _ ->
      Left
        ( "HttpJson: field "
            <> field
            <> " is not a version string from "
            <> url
        )

plannedCommit :: [GrokBotFeed] -> EbuildVersion -> Either Text Text
plannedCommit feeds planned =
  case [f | f <- feeds, gbfVersion f == renderPVNoRev planned] of
    [] ->
      Left
        ( "grok-bot-bin: no feed reports the planned PV "
            <> renderPVNoRev planned
            <> " (they report "
            <> T.intercalate ", " (nubOrd (map gbfVersion feeds))
            <> ")"
        )
    reporting@(f : _)
      | T.null (gbfCommit f) -> Left "grok-bot-bin: feed commitSha is empty"
      | any ((/= gbfCommit f) . gbfCommit) reporting -> Left "grok-bot-bin: feed commitSha values differ"
      | otherwise -> gbfCommit f <$ mapM_ checkDebUrl reporting

checkDebUrl :: GrokBotFeed -> Either Text ()
checkDebUrl feed = do
  (linuxArch, debArch) <- case feedArch (gbfFeed feed) of
    Just "amd64" -> Right ("x64", "amd64")
    Just "arm64" -> Right ("arm64", "arm64")
    _ -> Left ("grok-bot-bin: no known architecture for " <> feedUrl (gbfFeed feed))
  let expected =
        "https://downloads.cursor.com/grokbot/stable/"
          <> gbfCommit feed
          <> "/linux/"
          <> linuxArch
          <> "/grok-bot_"
          <> gbfVersion feed
          <> "_"
          <> debArch
          <> ".deb"
  unless (gbfDebUrl feed == expected) $
    Left ("grok-bot-bin: debUrl does not match " <> expected)
