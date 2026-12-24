{-# LANGUAGE OverloadedStrings #-}

module Update.GitHub
  ( GitHubHttpError (..),
    GitHubLatch,
    newGitHubLatch,
    peekGitHubLatch,
    githubLatchAbortedMessage,
    formatGitHubHttpError,
    gitHubAbortLog,
    gitHubErrorIsRateLimitClass,
    gitHubErrorIsTokenRejected,
    tripsGitHubLatch,
    fetchGitHubWithLatch,
    fetchGitHubWithHttpLbs,
    fetchGitHubWithHttpLbsOn,
    listGitHubVersionsWithHttpLbs,
    listGitHubVersionsWithHttpLbsOn,
    githubHeaders,
    fetchCommittedCargoLock,
    fetchHasRepoFile,
    githubGetJson,
    latchedHttp,
    stripAndParse,
    versionsFromTags,
    collateVersionTags,
    githubReleaseLookup,
    parseGitHubOrigin,
    AssetsPushTransport (..),
    classifyAssetsPushUrl,
    gitRemoteOriginUrl,
    gitRemotePushUrl,
  )
where

import Data.Aeson (Value, eitherDecode, withArray, withObject, (.:), (.:?))
import Data.Aeson.Types (Parser, parseMaybe)
import Data.ByteString.Char8 qualified as BS8
import Data.ByteString.Lazy qualified as LBS
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.Containers.ListUtils (nubOrd)
import Data.Foldable (toList)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.List (sortBy)
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8', encodeUtf8)
import Data.Time.Clock (UTCTime)
import Network.HTTP.Client
  ( Manager,
    Response,
    getUri,
    method,
    parseRequest,
    requestHeaders,
    responseBody,
    responseHeaders,
    responseStatus,
  )
import Network.HTTP.Types (HeaderName, RequestHeaders, ResponseHeaders, urlEncode)
import Network.HTTP.Types.Status (statusCode)
import Overlay.Version (EbuildVersion (..), comparePV, parseEbuildVersion, renderPV, samePV)
import System.Exit (ExitCode (..))
import Text.Read (readMaybe)
import Update.Cargo.Lock (isGitCommit)
import Update.Http (HttpLbs, httpLbsEither)
import Update.Process
  ( CommandRunner,
    Measure (..),
    ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
  )
import Update.Types (UpdateSource (..))
import Update.UpstreamTag (ReleaseLookup (..), UpstreamVersion (..))

-- | Structured @api.github.com@ HTTP error (status, URL, JSON message, quota).
data GitHubHttpError = GitHubHttpError
  { gheStatus :: Int,
    gheUrl :: Text,
    gheMessage :: Maybe Text,
    gheRemaining :: Maybe Int,
    gheReset :: Maybe Int
  }
  deriving (Eq, Show)

-- | Run-scoped abort flag: first rate-limit class or 401 stops new REST.
newtype GitHubLatch = GitHubLatch (IORef (Maybe GitHubHttpError))

newGitHubLatch :: IO GitHubLatch
newGitHubLatch = GitHubLatch <$> newIORef Nothing

peekGitHubLatch :: GitHubLatch -> IO (Maybe GitHubHttpError)
peekGitHubLatch (GitHubLatch r) = readIORef r

-- | Returned when a new request is refused because the latch already tripped.
githubLatchAbortedMessage :: Text
githubLatchAbortedMessage =
  "GitHub API work stopped after rate-limit or token rejection"

tripGitHubLatch :: GitHubLatch -> GitHubHttpError -> IO ()
tripGitHubLatch (GitHubLatch r) err =
  atomicModifyIORef' r $ \case
    Nothing -> (Just err, ())
    Just old -> (Just old, ())

-- | Operator log line: status, URL, JSON message, remaining, reset.
formatGitHubHttpError :: GitHubHttpError -> Text
formatGitHubHttpError e =
  let status = "HTTP " <> T.pack (show (gheStatus e)) <> " from " <> gheUrl e
      msg = case gheMessage e of
        Just m | not (T.null m) -> ": " <> m
        _ -> ""
      quota =
        case (gheRemaining e, gheReset e) of
          (Nothing, Nothing) -> ""
          (mr, mreset) ->
            " (remaining="
              <> maybe "?" (T.pack . show) mr
              <> ", reset="
              <> maybe "?" (T.pack . show) mreset
              <> ")"
   in status <> msg <> quota

-- | Command-level abort text (401 names token rejection).
gitHubAbortLog :: GitHubHttpError -> Text
gitHubAbortLog e
  | gitHubErrorIsTokenRejected e =
      "GitHub token was rejected: " <> formatGitHubHttpError e
  | otherwise = formatGitHubHttpError e

-- | Primary/secondary rate limit: remaining 0, or GitHub's rate-limit message.
gitHubErrorIsRateLimitClass :: GitHubHttpError -> Bool
gitHubErrorIsRateLimitClass e =
  (gheStatus e == 403 || gheStatus e == 429)
    && (gheRemaining e == Just 0 || messageIndicatesRateLimit (gheMessage e))

gitHubErrorIsTokenRejected :: GitHubHttpError -> Bool
gitHubErrorIsTokenRejected e = gheStatus e == 401

tripsGitHubLatch :: GitHubHttpError -> Bool
tripsGitHubLatch e =
  gitHubErrorIsRateLimitClass e || gitHubErrorIsTokenRejected e

messageIndicatesRateLimit :: Maybe Text -> Bool
messageIndicatesRateLimit = \case
  Nothing -> False
  Just msg ->
    let lower = T.toLower msg
     in "rate limit exceeded" `T.isInfixOf` lower
          || "secondary rate limit" `T.isInfixOf` lower

fetchGitHubWithLatch ::
  GitHubLatch ->
  Manager ->
  Maybe Text ->
  UpdateSource ->
  IO (Either Text EbuildVersion)
fetchGitHubWithLatch latch mgr =
  fetchGitHubWithHttpLbsOn latch (httpLbsEither mgr)

-- | Injectable HTTP path for latest release / max-tag fallback (fresh latch).
fetchGitHubWithHttpLbs ::
  HttpLbs ->
  Maybe Text ->
  UpdateSource ->
  IO (Either Text EbuildVersion)
fetchGitHubWithHttpLbs http mToken src = do
  latch <- newGitHubLatch
  fetchGitHubWithHttpLbsOn latch http mToken src

-- | Same as 'fetchGitHubWithHttpLbs' on a shared run-scoped latch.
fetchGitHubWithHttpLbsOn ::
  GitHubLatch ->
  HttpLbs ->
  Maybe Text ->
  UpdateSource ->
  IO (Either Text EbuildVersion)
fetchGitHubWithHttpLbsOn latch http mToken = \case
  GitHub owner repo prefix -> do
    let commonHeaders = githubHeaders mToken
    releaseResult <-
      fetchLatestRelease latch http commonHeaders owner repo prefix
    case releaseResult of
      Right v -> pure (Right v)
      Left err
        | skipTagsFallback err ->
            pure (Left (formatGitHubGetError err))
        | otherwise -> do
            tagResult <- fetchMaxTag latch http commonHeaders owner repo prefix
            pure (mapLeft formatGitHubGetError tagResult)
  other ->
    pure (Left ("Update.GitHub: not a GitHub source: " <> T.pack (show other)))

-- | GET JSON from @api.github.com@ with headers, latch, and formatted errors.
githubGetJson ::
  GitHubLatch ->
  HttpLbs ->
  Maybe Text ->
  String ->
  IO (Either Text Value)
githubGetJson latch http mToken url =
  mapLeft formatGitHubGetError
    <$> httpGetJson latch http (githubHeaders mToken) url

-- | Resolve a tag to a commit before reading its committed lock.
fetchCommittedCargoLock ::
  GitHubLatch -> HttpLbs -> Maybe Text -> Text -> Text -> Text -> FilePath -> IO (Either Text (Text, Text))
fetchCommittedCargoLock latch http token owner repo tag lockPath = do
  let base = "https://api.github.com/repos/" <> T.unpack owner <> "/" <> T.unpack repo
      encode = BS8.unpack . urlEncode False . encodeUtf8
      encodedPath = T.unpack (T.intercalate "/" (map (T.pack . encode) (T.splitOn "/" (T.pack lockPath))))
      refUrl = base <> "/commits/" <> encode ("refs/tags/" <> tag)
      headers = ("Accept", "application/vnd.github.raw+json") : filter ((/= "Accept") . fst) (githubHeaders token)
  resolved <- githubGetJson latch http token refUrl
  case resolved >>= readCommit of
    Left err -> pure (Left err)
    Right commit -> do
      body <- httpGetBody latch http headers (base <> "/contents/" <> encodedPath <> "?ref=" <> T.unpack commit)
      pure $ do
        bytes <- mapLeft formatGitHubGetError body
        case decodeUtf8' (LBS.toStrict bytes) of
          Left _ -> Left "Cargo.lock is not UTF-8"
          Right lock -> Right (commit, lock)
  where
    readCommit value = case parseMaybe (withObject "commit" (.: "sha")) value of
      Just commit | isGitCommit commit -> Right commit
      _ -> Left "could not parse the GitHub tag commit"

-- | Whether @owner/repo@ has @path@ at @commit@. HTTP 404 means it does not.
-- Any other failure is an error.
fetchHasRepoFile ::
  GitHubLatch -> HttpLbs -> Maybe Text -> Text -> Text -> Text -> FilePath -> IO (Either Text Bool)
fetchHasRepoFile latch http token owner repo commit path = do
  body <-
    httpGetBody latch http (githubHeaders token) $
      "https://api.github.com/repos/" <> T.unpack owner <> "/" <> T.unpack repo <> "/contents/" <> path <> "?ref=" <> T.unpack commit
  pure $ case body of
    Right _ -> Right True
    Left (GitHubErrHttp e) | gheStatus e == 404 -> Right False
    Left err -> Left (formatGitHubGetError err)

githubHeaders :: Maybe Text -> RequestHeaders
githubHeaders mToken =
  let authHeaders = case mToken of
        Just t
          | not (T.null t) ->
              [ ("Authorization", encodeUtf8 ("Bearer " <> t))
              ]
        _ -> []
   in [ ("User-Agent", "mndz-overlay-manager"),
        ("Accept", "application/vnd.github+json")
      ]
        <> authHeaders

-- | Wrap an HTTP runner so new @api.github.com@ requests stop after a latch trip.
-- @raw.githubusercontent.com@ is left alone.
latchedHttp :: GitHubLatch -> HttpLbs -> HttpLbs
latchedHttp latch http req = do
  let url = T.pack (show (getUri req))
  if not (isApiGitHubUrl url)
    then http req
    else do
      tripped <- peekGitHubLatch latch
      case tripped of
        Just _ -> pure (Left githubLatchAbortedMessage)
        Nothing -> do
          eres <- http req
          case eres of
            Left err -> pure (Left err)
            Right resp -> do
              let code = statusCode (responseStatus resp)
              if code >= 200 && code < 300
                then pure (Right resp)
                else do
                  let ghe = gitHubHttpErrorFromResponse url resp
                  whenLatchClass latch ghe
                  pure (Right resp)

isApiGitHubUrl :: Text -> Bool
isApiGitHubUrl url =
  "api.github.com" `T.isInfixOf` url

whenLatchClass :: GitHubLatch -> GitHubHttpError -> IO ()
whenLatchClass latch ghe =
  when_ (tripsGitHubLatch ghe) (tripGitHubLatch latch ghe)

when_ :: Bool -> IO () -> IO ()
when_ True act = act
when_ False _ = pure ()

-- | List comparable package versions (paginated tags), ordered newest-first by
-- PV, on a fresh latch. Two tags that parse to one PV are both listed.
listGitHubVersionsWithHttpLbs ::
  HttpLbs ->
  Maybe Text ->
  UpdateSource ->
  IO (Either Text [UpstreamVersion])
listGitHubVersionsWithHttpLbs http mToken src = do
  latch <- newGitHubLatch
  listGitHubVersionsWithHttpLbsOn latch http mToken src

-- | Same as 'listGitHubVersionsWithHttpLbs' on a shared run-scoped latch.
listGitHubVersionsWithHttpLbsOn ::
  GitHubLatch ->
  HttpLbs ->
  Maybe Text ->
  UpdateSource ->
  IO (Either Text [UpstreamVersion])
listGitHubVersionsWithHttpLbsOn latch http mToken = \case
  GitHub owner repo prefix -> do
    tags <- fetchAllTags latch http (githubHeaders mToken) owner repo 1 []
    pure $ case tags of
      Left err -> Left (formatGitHubGetError err)
      Right allTags -> Right (versionsFromTags prefix allTags)
  other ->
    pure (Left ("Update.GitHub: not a GitHub source: " <> T.pack (show other)))

-- | Tag names and their commits as versions, newest first. Tags that are not
-- numeric after the prefix are dropped.
versionsFromTags :: Text -> [(Text, Maybe Text)] -> [UpstreamVersion]
versionsFromTags prefix tags =
  sortBy newestFirst (nubOrd (mapMaybe version tags))
  where
    version (tag, commit) =
      case stripAndParse prefix tag of
        Right ver@(Numeric {}) ->
          Just UpstreamVersion {upVersion = ver, upTag = Just tag, upCommit = commit}
        _ -> Nothing
    newestFirst a b =
      case comparePV (upVersion a) (upVersion b) of
        Just LT -> GT
        Just GT -> LT
        _ -> EQ

-- | Pair each version with its raw tag. Two raw tags that parse to one PV
-- fail, and the message names both tags.
collateVersionTags :: [UpstreamVersion] -> Either Text [(EbuildVersion, Text)]
collateVersionTags =
  foldl' add (Right [])
  where
    add (Left err) _ = Left err
    add (Right acc) entry =
      case upTag entry of
        Nothing -> Right acc
        Just tag ->
          case lookupTag (upVersion entry) acc of
            Nothing -> Right ((upVersion entry, tag) : acc)
            Just other ->
              Left
                ( "git tags "
                    <> other
                    <> " and "
                    <> tag
                    <> " parse to one PV "
                    <> renderPV (upVersion entry)
                )
    lookupTag ver acc =
      case [t | (v, t) <- acc, samePV v ver] of
        (t : _) -> Just t
        [] -> Nothing

-- | Release and commit-date lookups on a run-scoped latch.
githubReleaseLookup :: GitHubLatch -> HttpLbs -> Maybe Text -> ReleaseLookup
githubReleaseLookup latch http token =
  ReleaseLookup
    { rlFullRelease = \owner repo tag -> do
        result <- httpGetJson latch http headers (repoUrl owner repo <> "/releases/tags/" <> encode tag)
        pure $ case result of
          Left (GitHubErrHttp e) | gheStatus e == 404 -> Right False
          Left err -> Left (formatGitHubGetError err)
          Right val ->
            maybe (Left ("could not parse the GitHub release of " <> tag)) Right (parseMaybe fullRelease val),
      rlCommitDate = \owner repo commit -> do
        result <- httpGetJson latch http headers (repoUrl owner repo <> "/commits/" <> encode commit)
        pure (either (const Nothing) (parseMaybe commitDate) result)
    }
  where
    headers = githubHeaders token
    repoUrl owner repo = "https://api.github.com/repos/" <> T.unpack owner <> "/" <> T.unpack repo
    encode = BS8.unpack . urlEncode False . encodeUtf8
    fullRelease = withObject "release" $ \o -> do
      draft <- o .: "draft"
      prerelease <- o .: "prerelease"
      pure (not (draft || prerelease))
    commitDate :: Value -> Parser UTCTime
    commitDate = withObject "commit" $ \o -> do
      commit <- o .: "commit"
      committer <- commit .: "committer"
      committer .: "date"

data GitHubGetError
  = GitHubErrHttp GitHubHttpError
  | GitHubErrTransport Text
  | GitHubErrParse Text
  | GitHubErrAborted Text

formatGitHubGetError :: GitHubGetError -> Text
formatGitHubGetError = \case
  GitHubErrHttp e -> formatGitHubHttpError e
  GitHubErrTransport t -> t
  GitHubErrParse t -> t
  GitHubErrAborted t -> t

-- | Do not fall back to tags after HTTP 403/429 (or a latch abort).
skipTagsFallback :: GitHubGetError -> Bool
skipTagsFallback = \case
  GitHubErrHttp e -> gheStatus e == 403 || gheStatus e == 429
  GitHubErrAborted _ -> True
  _ -> False

mapLeft :: (a -> b) -> Either a c -> Either b c
mapLeft f = \case
  Left a -> Left (f a)
  Right c -> Right c

-- | Tag names and commits, paginated via @page=@ until a short page is returned.
fetchAllTags ::
  GitHubLatch ->
  HttpLbs ->
  RequestHeaders ->
  Text ->
  Text ->
  Int ->
  [(Text, Maybe Text)] ->
  IO (Either GitHubGetError [(Text, Maybe Text)])
fetchAllTags latch http headers owner repo page acc = do
  let url =
        "https://api.github.com/repos/"
          <> T.unpack owner
          <> "/"
          <> T.unpack repo
          <> "/tags?per_page=100&page="
          <> show page
  eres <- httpGetJson latch http headers url
  case eres of
    Left err -> pure (Left err)
    Right val ->
      case parseMaybe parseTags val of
        Nothing -> pure (Left (GitHubErrParse "could not parse tags list"))
        Just tags ->
          let acc' = acc <> tags
           in if length tags < 100
                then pure (Right acc')
                else fetchAllTags latch http headers owner repo (page + 1) acc'

fetchLatestRelease ::
  GitHubLatch ->
  HttpLbs ->
  RequestHeaders ->
  Text ->
  Text ->
  Text ->
  IO (Either GitHubGetError EbuildVersion)
fetchLatestRelease latch http headers owner repo prefix = do
  let url =
        "https://api.github.com/repos/"
          <> T.unpack owner
          <> "/"
          <> T.unpack repo
          <> "/releases/latest"
  eres <- httpGetJson latch http headers url
  pure $ case eres of
    Left err -> Left err
    Right val ->
      case parseMaybe parseTagName val of
        Nothing ->
          Left (GitHubErrParse "could not parse releases/latest tag_name")
        Just tag ->
          case stripAndParse prefix tag of
            Left e -> Left (GitHubErrParse e)
            Right v -> Right v

fetchMaxTag ::
  GitHubLatch ->
  HttpLbs ->
  RequestHeaders ->
  Text ->
  Text ->
  Text ->
  IO (Either GitHubGetError EbuildVersion)
fetchMaxTag latch http headers owner repo prefix = do
  let url =
        "https://api.github.com/repos/"
          <> T.unpack owner
          <> "/"
          <> T.unpack repo
          <> "/tags?per_page=100"
  eres <- httpGetJson latch http headers url
  pure $ case eres of
    Left err -> Left err
    Right val ->
      case parseMaybe parseTags val of
        Nothing -> Left (GitHubErrParse "could not parse tags list")
        Just tags ->
          case versionsFromTags prefix tags of
            [] -> Left (GitHubErrParse "no comparable tags after prefix strip")
            newest : _ -> Right (upVersion newest)

parseTagName :: Value -> Parser Text
parseTagName = withObject "release" $ \o -> o .: "tag_name"

-- | Tag names with the commit each points to.
parseTags :: Value -> Parser [(Text, Maybe Text)]
parseTags = withArray "tags" $ \arr ->
  mapM parseTag (toList arr)
  where
    parseTag = withObject "tag" $ \o -> do
      name <- o .: "name"
      commit <- o .:? "commit"
      sha <- maybe (pure Nothing) (.:? "sha") commit
      pure (name, if maybe False isGitCommit sha then sha else Nothing)

-- | Parse @github.com/{owner}/{repo}@ from an origin remote URL.
--
-- Accepts SSH (@git\@github.com:owner/repo.git@), @ssh://git\@github.com/…@,
-- and HTTPS, with an optional @.git@ suffix. Other hosts and unparsable
-- strings fail.
parseGitHubOrigin :: Text -> Either Text (Text, Text)
parseGitHubOrigin raw =
  let t = T.strip raw
   in case extractOwnerRepo t of
        Just (owner, repo)
          | validGitHubName owner && validGitHubName repo ->
              Right (owner, repo)
        _ ->
          Left
            "assets-path origin is not a github.com owner/repo URL \
            \(SSH or HTTPS, optional .git)"

-- | Transport of an assets @git push@ URL.
--
-- 'PushSshGitHub' carries the URL user when the URL names one.
data AssetsPushTransport
  = PushWeb
  | PushSshGitHub (Maybe Text)
  | PushUnsupported Text
  deriving (Eq, Show)

-- | Classify a push URL using the same host prefixes as 'parseGitHubOrigin'.
--
-- A port in the authority does not match those prefixes.
classifyAssetsPushUrl :: Text -> AssetsPushTransport
classifyAssetsPushUrl raw
  | isGithubWeb t = PushWeb
  | isGithubSshUser t = PushSshGitHub (Just "git")
  | isGithubSshBare t = PushSshGitHub Nothing
  | otherwise = PushUnsupported raw
  where
    t = T.strip raw

-- | Host prefixes shared with 'parseGitHubOrigin'. A trailing authority port
-- does not match.
gitAtGithubPrefix, sshGitAtGithubPrefix, sshGithubPrefix, httpsGithubPrefix, httpGithubPrefix :: Text
gitAtGithubPrefix = "git@github.com:"
sshGitAtGithubPrefix = "ssh://git@github.com/"
sshGithubPrefix = "ssh://github.com/"
httpsGithubPrefix = "https://github.com/"
httpGithubPrefix = "http://github.com/"

isGithubWeb :: Text -> Bool
isGithubWeb t =
  httpsGithubPrefix `T.isPrefixOf` t || httpGithubPrefix `T.isPrefixOf` t

isGithubSshUser :: Text -> Bool
isGithubSshUser t =
  gitAtGithubPrefix `T.isPrefixOf` t || sshGitAtGithubPrefix `T.isPrefixOf` t

isGithubSshBare :: Text -> Bool
isGithubSshBare t = sshGithubPrefix `T.isPrefixOf` t

extractOwnerRepo :: Text -> Maybe (Text, Text)
extractOwnerRepo t
  | Just rest <- dropGithubPrefix gitAtGithubPrefix t = splitOwnerRepo rest
  | Just rest <- dropGithubPrefix sshGitAtGithubPrefix t = splitOwnerRepo rest
  | Just rest <- dropGithubPrefix sshGithubPrefix t = splitOwnerRepo rest
  | Just rest <- dropGithubPrefix httpsGithubPrefix t = splitOwnerRepo rest
  | Just rest <- dropGithubPrefix httpGithubPrefix t = splitOwnerRepo rest
  | otherwise = Nothing

dropGithubPrefix :: Text -> Text -> Maybe Text
dropGithubPrefix prefix t
  | prefix `T.isPrefixOf` t = Just (T.drop (T.length prefix) t)
  | otherwise = Nothing

splitOwnerRepo :: Text -> Maybe (Text, Text)
splitOwnerRepo rest =
  let trimmed = T.dropWhileEnd (== '/') (stripDotGit rest)
      (owner, slashRepo) = T.breakOn "/" trimmed
   in case T.uncons slashRepo of
        Just ('/', repo)
          | not (T.null owner),
            not (T.null repo),
            not ("/" `T.isInfixOf` repo) ->
              Just (owner, repo)
        _ -> Nothing

stripDotGit :: Text -> Text
stripDotGit t
  | ".git" `T.isSuffixOf` t = T.dropEnd 4 t
  | otherwise = t

validGitHubName :: Text -> Bool
validGitHubName name =
  not (T.null name)
    && T.all ok name
  where
    ok c =
      isAsciiLower c
        || isAsciiUpper c
        || isDigit c
        || c == '-'
        || c == '_'
        || c == '.'

-- | @git remote get-url origin@ in @dir@.
gitRemoteOriginUrl :: CommandRunner -> FilePath -> IO (Either Text Text)
gitRemoteOriginUrl run =
  readGitRemoteUrl
    run
    ["remote", "get-url", "origin"]
    "assets-path origin remote is missing or unreadable"
    "assets-path origin remote URL is empty"

-- | @git remote get-url --push origin@ in @dir@.
gitRemotePushUrl :: CommandRunner -> FilePath -> IO (Either Text Text)
gitRemotePushUrl run =
  readGitRemoteUrl
    run
    ["remote", "get-url", "--push", "origin"]
    "assets-path origin push URL is missing or unreadable"
    "assets-path origin push URL is empty"

readGitRemoteUrl ::
  CommandRunner ->
  [String] ->
  Text ->
  Text ->
  FilePath ->
  IO (Either Text Text)
readGitRemoteUrl run args missing empty dir = do
  res <-
    run
      ProcessRequest
        { prMode = ExecCmd "git" (["-C", dir] <> args),
          prCwd = Nothing,
          prEnv = Nothing,
          prStdin = "",
          prMeasure = Timed
        }
  let stdoutT = T.strip (T.pack (prStdout res))
      errT = T.strip (T.pack (prStderr res))
  pure $
    if prExitCode res /= ExitSuccess
      then
        Left
          ( missing
              <> if T.null errT then "" else ": " <> errT
          )
      else
        if T.null stdoutT
          then Left empty
          else Right stdoutT

stripAndParse :: Text -> Text -> Either Text EbuildVersion
stripAndParse prefix tag =
  let stripped
        | T.null prefix = tag
        | prefix `T.isPrefixOf` tag = T.drop (T.length prefix) tag
        | otherwise = tag
   in if T.null stripped
        then Left ("empty version after stripping prefix from tag " <> tag)
        else Right (parseEbuildVersion stripped)

httpGetJson ::
  GitHubLatch ->
  HttpLbs ->
  RequestHeaders ->
  String ->
  IO (Either GitHubGetError Value)
httpGetJson latch http headers url = do
  body <- httpGetBody latch http headers url
  pure $ do
    bytes <- body
    mapLeft (GitHubErrParse . T.pack) (eitherDecode bytes)

httpGetBody ::
  GitHubLatch ->
  HttpLbs ->
  RequestHeaders ->
  String ->
  IO (Either GitHubGetError LBS.ByteString)
httpGetBody latch http headers url = do
  tripped <- peekGitHubLatch latch
  case tripped of
    Just _ -> pure (Left (GitHubErrAborted githubLatchAbortedMessage))
    Nothing -> do
      req0 <- parseRequest url
      let req =
            req0
              { method = "GET",
                requestHeaders = headers
              }
      eres <- http req
      case eres of
        Left err -> pure (Left (GitHubErrTransport err))
        Right resp -> do
          let code = statusCode (responseStatus resp)
          if code >= 200 && code < 300
            then pure (Right (responseBody resp))
            else do
              let ghe = gitHubHttpErrorFromResponse (T.pack url) resp
              whenLatchClass latch ghe
              pure (Left (GitHubErrHttp ghe))

gitHubHttpErrorFromResponse :: Text -> Response LBS.ByteString -> GitHubHttpError
gitHubHttpErrorFromResponse url resp =
  let hs = responseHeaders resp
   in GitHubHttpError
        { gheStatus = statusCode (responseStatus resp),
          gheUrl = url,
          gheMessage = githubJsonMessage (responseBody resp),
          gheRemaining = headerInt hs "x-ratelimit-remaining",
          gheReset = headerInt hs "x-ratelimit-reset"
        }

githubJsonMessage :: LBS.ByteString -> Maybe Text
githubJsonMessage body =
  case eitherDecode body of
    Right val ->
      parseMaybe (withObject "github-error" (.: "message")) val
    Left _ -> Nothing

headerInt :: ResponseHeaders -> HeaderName -> Maybe Int
headerInt hs name = do
  raw <- lookup name hs
  readMaybe (BS8.unpack raw)
