{-# LANGUAGE OverloadedStrings #-}

module Update.Assets.Release
  ( createReleaseWithAssetsHttpLbs,
    ReleaseMeta (..),
    ReleaseFailure (..),
    ReleaseCleanup (..),
    TagCleanup (..),
    -- Lookup / download (reuse path)
    ReleaseAsset (..),
    ReleaseInfo (..),
    ReleaseOps (..),
    productionReleaseOpsWithLatch,
    getReleaseByTagHttpLbs,
    findAssetByName,
    downloadReleaseAssetHttpLbs,
    lookupNamedAsset,
    lookupNamedAssets,
    parseReleaseInfo,
  )
where

import Control.Exception (IOException, SomeException, evaluate, try)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, withExceptT)
import Crypto.Hash (Digest, SHA256, hashlazy)
import Data.Aeson (Value, eitherDecode, encode, object, parseJSON, withObject, (.:), (.:?), (.=))
import Data.Aeson.Types (Parser, parseMaybe)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as LBS
import Data.Foldable (for_)
import Data.Maybe (catMaybes, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Network.HTTP.Client
  ( Request,
    RequestBody (RequestBodyLBS),
    method,
    parseRequest,
    requestBody,
    requestHeaders,
    responseBody,
    responseStatus,
    responseTimeout,
    responseTimeoutMicro,
  )
import Network.HTTP.Types (Header, statusCode)
import System.Directory (createDirectoryIfMissing)
import System.FilePath (takeDirectory, takeFileName)
import Update.GitHub (GitHubLatch, latchedHttp)
import Update.Http (HttpLbs, httpErrorText)

data ReleaseMeta = ReleaseMeta
  { rmOwner :: Text,
    rmRepo :: Text,
    rmTag :: Text,
    rmName :: Text,
    rmBody :: Text,
    rmTargetCommitish :: Text
  }
  deriving (Eq, Show)

-- | The observed outcome of deleting a release after an upload failure.
data ReleaseCleanup
  = ReleaseDeleted TagCleanup
  | -- | The release may still exist. Its tag was not touched.
    ReleaseCleanupUnconfirmed Text
  deriving (Eq, Show)

-- | What happened to the git tag of a deleted release.
data TagCleanup
  = TagDeleted
  | -- | It existed before this attempt.
    TagKept
  | TagUnconfirmed Text
  deriving (Eq, Show)

data ReleaseFailure
  = -- | The tag check stopped the attempt before it changed anything.
    ReleaseTagRejected Text
  | ReleaseCreateFailed Text
  | ReleaseUploadFailed Text ReleaseCleanup
  deriving (Eq, Show)

-- | One asset attached to a GitHub release.
data ReleaseAsset = ReleaseAsset
  { raName :: Text,
    raBrowserDownloadUrl :: Text,
    -- | Byte size from the GitHub API @size@ field when present.
    raSize :: Maybe Integer
  }
  deriving (Eq, Show)

-- | Release metadata needed for lookup/download.
data ReleaseInfo = ReleaseInfo
  { riId :: Int,
    riTag :: Text,
    riAssets :: [ReleaseAsset]
  }
  deriving (Eq, Show)

-- | Injectable release lookup + download + create/upload (tests / production).
data ReleaseOps = ReleaseOps
  { -- | @owner repo tag@ → hard error | not found | release body.
    roGetReleaseByTag :: Text -> Text -> Text -> IO (Either Text (Maybe ReleaseInfo)),
    -- | Download asset body from a browser_download_url to a local path.
    roDownloadAsset :: Text -> FilePath -> IO (Either Text ()),
    -- | Create a GitHub release and upload one or more assets (token closed over in production).
    roCreateReleaseWithAssets :: ReleaseMeta -> [FilePath] -> IO (Either ReleaseFailure ())
  }

-- | Production ops using the same Bearer token headers as create-release.
productionReleaseOpsWithLatch :: HttpLbs -> GitHubLatch -> Text -> ReleaseOps
productionReleaseOpsWithLatch unlatched latch token =
  ReleaseOps
    { roGetReleaseByTag = getReleaseByTagHttpLbs http token,
      roDownloadAsset = downloadReleaseAssetHttpLbs http token,
      roCreateReleaseWithAssets = createReleaseWithAssetsHttpLbs http token
    }
  where
    http = latchedHttp latch unlatched

------------------------------------------------------------------------
-- Requests to the assets repository
------------------------------------------------------------------------

data Api = Api
  { apiHttp :: HttpLbs,
    apiToken :: Text,
    apiOwner :: Text,
    apiRepo :: Text
  }

-- | How GitHub answered a request.
data Reply
  = Accepted LBS.ByteString
  | NotFound Text
  | -- | Any other status below 500, or a request that could not be sent.
    Refused Text
  | -- | A 5xx status or no reply. The request may have taken effect.
    Unclear Text

send :: Api -> Text -> [Header] -> (Request -> Request) -> IO Reply
send api url extra setup =
  case parseRequest (T.unpack url) of
    Left (_ :: SomeException) -> pure (Refused ("invalid URL " <> url))
    Right parsed -> do
      let req = setup parsed {requestHeaders = authHeaders (apiToken api) <> extra}
      eres <- apiHttp api req
      pure $ case eres of
        Left err -> Unclear err
        Right resp
          | code >= 200 && code < 300 -> Accepted (responseBody resp)
          | code == 404 -> NotFound err
          | code < 500 -> Refused err
          | otherwise -> Unclear err
          where
            code = statusCode (responseStatus resp)
            err = httpErrorText req resp

authHeaders :: Text -> [Header]
authHeaders token =
  [ ("User-Agent", "mndz-overlay-manager"),
    ("Accept", "application/vnd.github+json"),
    ("Authorization", encodeUtf8 ("Bearer " <> token))
  ]

-- | URL of a path in the repository's API.
repoUrl :: Api -> Text -> Text
repoUrl api path = "https://api.github.com/repos/" <> apiOwner api <> "/" <> apiRepo api <> path

-- | Read a resource of the repository. 'Nothing' means HTTP 404.
getResource :: Api -> Text -> Text -> (Value -> Parser a) -> IO (Either Text (Maybe a))
getResource api what path parser = do
  reply <- send api (repoUrl api path) [] id
  pure $ case reply of
    Accepted body -> Just <$> parseReply what parser body
    NotFound _ -> Right Nothing
    Refused err -> Left err
    Unclear err -> Left err

parseReply :: Text -> (Value -> Parser a) -> LBS.ByteString -> Either Text a
parseReply what parser body = do
  val <- first T.pack (eitherDecode body)
  maybe (Left ("could not parse GitHub's reply about " <> what)) Right (parseMaybe parser val)

delete :: Api -> Text -> IO (Either Text ())
delete api path = do
  reply <- send api (repoUrl api path) [] (\req -> req {method = "DELETE"})
  pure $ case reply of
    Accepted _ -> Right ()
    NotFound err -> Left err
    Refused err -> Left err
    Unclear err -> Left err

------------------------------------------------------------------------
-- Create a release with its assets
------------------------------------------------------------------------

-- | Create a release and upload its assets. When an upload fails for good, the
-- release is deleted, and its tag too when this attempt created it.
createReleaseWithAssetsHttpLbs ::
  HttpLbs ->
  Text ->
  ReleaseMeta ->
  [FilePath] ->
  IO (Either ReleaseFailure ())
createReleaseWithAssetsHttpLbs http token meta assetPaths = runExceptT $ do
  tag <- withExceptT ReleaseTagRejected (ExceptT (checkTag api meta))
  release <- withExceptT ReleaseCreateFailed (ExceptT (createRelease api meta))
  for_ assetPaths $ \path ->
    ExceptT $
      uploadAsset api release path >>= \case
        Right () -> pure (Right ())
        Left err -> Left . ReleaseUploadFailed err <$> cleanUp api meta tag release
  where
    api = Api {apiHttp = http, apiToken = token, apiOwner = rmOwner meta, apiRepo = rmRepo meta}

data ExistingTag = TagAbsent | TagPresent

-- | A leftover tag is usable only when it names the sidecar commit: a release
-- on an existing tag ignores the commit that was asked for.
checkTag :: Api -> ReleaseMeta -> IO (Either Text ExistingTag)
checkTag api meta = do
  found <- getResource api "the tag" ("/git/ref/tags/" <> rmTag meta) parseTarget
  pure $ case found of
    Left err -> Left ("could not check whether the tag exists: " <> err)
    Right Nothing -> Right TagAbsent
    Right (Just target)
      | target == ("commit", rmTargetCommitish meta) -> Right TagPresent
      | otherwise ->
          Left $
            apiOwner api
              <> "/"
              <> apiRepo api
              <> " already has the tag "
              <> rmTag meta
              <> " on "
              <> describe target
              <> ", not on the checksum commit "
              <> rmTargetCommitish meta
              <> "; delete the tag from the assets repository before retrying"
  where
    parseTarget = withObject "ref" $ \o -> do
      target <- o .: "object"
      (,) <$> target .: "type" <*> target .: "sha"
    describe (kind, sha) = (if kind == "tag" then "annotated tag object" else kind) <> " " <> sha

-- | The id and upload URL template of a release.
data CreatedRelease = CreatedRelease Int Text

parseCreatedRelease :: Value -> Parser CreatedRelease
parseCreatedRelease = withObject "release" $ \o -> CreatedRelease <$> o .: "id" <*> o .: "upload_url"

-- | Send the creation request once. After an unclear answer, the release may
-- exist all the same.
createRelease :: Api -> ReleaseMeta -> IO (Either Text CreatedRelease)
createRelease api meta = do
  reply <-
    send api (repoUrl api "/releases") [("Content-Type", "application/json")] $ \req ->
      req {method = "POST", requestBody = RequestBodyLBS (encode payload)}
  case reply of
    Accepted body -> pure (parseReply "the new release" parseCreatedRelease body)
    NotFound err -> pure (Left err)
    Refused err -> pure (Left err)
    Unclear err -> do
      found <- getResource api "the release" ("/releases/tags/" <> rmTag meta) parseFound
      pure $ case found of
        Right (Just (Just release)) -> Right release
        Right (Just Nothing) -> Left (err <> "; the release that has this tag now is not the requested empty one")
        Right Nothing -> Left err
        Left lookupErr -> Left (err <> "; looking the release up failed too: " <> lookupErr)
  where
    payload =
      object
        [ "tag_name" .= rmTag meta,
          "name" .= rmName meta,
          "body" .= rmBody meta,
          "target_commitish" .= rmTargetCommitish meta,
          "draft" .= False,
          "prerelease" .= False
        ]
    -- 'Nothing' for a release that is not the requested one.
    parseFound val = do
      release <- parseCreatedRelease val
      flip (withObject "release") val $ \o -> do
        tag <- o .: "tag_name"
        name <- o .:? "name"
        assets <- o .: "assets"
        pure $
          if tag == rmTag meta && name == Just (rmName meta) && null (assets :: [Value])
            then Just release
            else Nothing

-- | One upload and what the release then holds.
data UploadResult
  = Uploaded
  | -- | The error, whether another upload can help, and the ids of assets that
    -- have the file's name but not its confirmed content.
    NotUploaded Text Bool [Int]

-- | Upload one file, a second time after an unclear failure. Errors start
-- with the file name.
uploadAsset :: Api -> CreatedRelease -> FilePath -> IO (Either Text ())
uploadAsset api (CreatedRelease releaseId uploadUrlTemplate) path = do
  contents <- try $ do
    bytes <- LBS.readFile path
    bytes <$ evaluate (LBS.length bytes)
  first ((T.pack name <> ": ") <>) <$> case contents of
    Left err -> pure (Left (T.pack (show (err :: IOException))))
    Right bytes ->
      uploadOnce bytes >>= \case
        Uploaded -> pure (Right ())
        NotUploaded err False _ -> pure (Left err)
        NotUploaded err True leftovers -> do
          -- GitHub refuses a second asset of the same name. A deletion that
          -- fails shows up as that refusal.
          for_ leftovers $ \asset -> delete api ("/releases/assets/" <> tshow asset)
          uploadOnce bytes >>= \case
            Uploaded -> pure (Right ())
            NotUploaded again _ _ -> pure (Left (again <> "; the first upload failed too: " <> err))
  where
    name = takeFileName path
    uploadOnce bytes = do
      reply <-
        send api (T.takeWhile (/= '{') uploadUrlTemplate <> "?name=" <> T.pack name) [("Content-Type", contentTypeForAsset name)] $ \req ->
          req {method = "POST", requestBody = RequestBodyLBS bytes, responseTimeout = responseTimeoutMicro 300_000_000}
      case reply of
        Accepted _ -> pure Uploaded
        NotFound err -> checked bytes err False
        Refused err -> checked bytes err False
        Unclear err -> checked bytes err True
    -- A failed check counts as a missing asset.
    checked bytes err again = do
      listed <- getResource api "the release's assets" ("/releases/" <> tshow releaseId <> "/assets?per_page=100") parseListedAssets
      let named = filter ((== T.pack name) . laName) (either (const []) concat listed)
      pure $
        if any (isComplete bytes) named
          then Uploaded
          else NotUploaded err again (map laId named)
    isComplete bytes asset =
      laState asset == "uploaded"
        && laSize asset == toInteger (LBS.length bytes)
        && laDigest asset == Just ("sha256:" <> tshow (hashlazy bytes :: Digest SHA256))

-- | An asset as GitHub lists it.
data ListedAsset = ListedAsset
  { laId :: Int,
    laName :: Text,
    laState :: Text,
    laSize :: Integer,
    laDigest :: Maybe Text
  }

parseListedAssets :: Value -> Parser [ListedAsset]
parseListedAssets val = parseJSON val >>= mapM asset
  where
    asset = withObject "asset" $ \o ->
      ListedAsset <$> o .: "id" <*> o .: "name" <*> o .: "state" <*> o .: "size" <*> o .:? "digest"

contentTypeForAsset :: FilePath -> ByteString
contentTypeForAsset name
  | ".json" `T.isSuffixOf` T.toLower (T.pack name) = "application/json"
  | ".tar.xz" `T.isSuffixOf` T.toLower (T.pack name) = "application/x-xz"
  | otherwise = "application/octet-stream"

-- | Delete the release after a failed upload, then the tag when this attempt
-- created it.
cleanUp :: Api -> ReleaseMeta -> ExistingTag -> CreatedRelease -> IO ReleaseCleanup
cleanUp api meta tag (CreatedRelease releaseId _) = do
  released <- delete api ("/releases/" <> tshow releaseId)
  case (released, tag) of
    (Left err, _) -> pure (ReleaseCleanupUnconfirmed err)
    (Right (), TagPresent) -> pure (ReleaseDeleted TagKept)
    (Right (), TagAbsent) ->
      ReleaseDeleted . either TagUnconfirmed (const TagDeleted) <$> delete api ("/git/refs/tags/" <> rmTag meta)

tshow :: (Show a) => a -> Text
tshow = T.pack . show

------------------------------------------------------------------------
-- Lookup release by tag + download named asset
------------------------------------------------------------------------

-- | GET @/repos/{owner}/{repo}/releases/tags/{tag}@.
--
-- @Right Nothing@ = release tag not found (HTTP 404).
-- @Left@ = network / auth / parse hard errors.
getReleaseByTagHttpLbs ::
  HttpLbs ->
  Text ->
  Text ->
  Text ->
  Text ->
  IO (Either Text (Maybe ReleaseInfo))
getReleaseByTagHttpLbs http token owner repo tag =
  getResource (Api http token owner repo) "the release" ("/releases/tags/" <> tag) parseReleaseInfo

-- | Pure parser for a GitHub release JSON object (tests + HTTP path).
parseReleaseInfo :: Value -> Parser ReleaseInfo
parseReleaseInfo =
  withObject "release" $ \o -> do
    rid <- o .: "id"
    tag <- o .: "tag_name"
    assetsRaw <- o .: "assets" :: Parser [Value]
    assets <- mapM parseReleaseAsset assetsRaw
    pure
      ReleaseInfo
        { riId = rid,
          riTag = tag,
          riAssets = assets
        }

parseReleaseAsset :: Value -> Parser ReleaseAsset
parseReleaseAsset =
  withObject "asset" $ \o -> do
    name <- o .: "name"
    url <- o .: "browser_download_url"
    mSize <- o .:? "size"
    pure
      ReleaseAsset
        { raName = name,
          raBrowserDownloadUrl = url,
          raSize = mSize
        }

-- | Find an asset by exact filename.
findAssetByName :: ReleaseInfo -> Text -> Maybe ReleaseAsset
findAssetByName info name =
  case [a | a <- riAssets info, raName a == name] of
    (a : _) -> Just a
    [] -> Nothing

-- | Download asset bytes from @browser_download_url@ to @destPath@.
downloadReleaseAssetHttpLbs ::
  HttpLbs ->
  Text ->
  Text ->
  FilePath ->
  IO (Either Text ())
downloadReleaseAssetHttpLbs http token downloadUrl destPath = do
  req0 <- parseRequest (T.unpack downloadUrl)
  let req =
        req0
          { method = "GET",
            requestHeaders =
              [ ("User-Agent", "mndz-overlay-manager"),
                ("Accept", "application/octet-stream"),
                ("Authorization", encodeUtf8 ("Bearer " <> token))
              ]
          }
  eres <- http req
  case eres of
    Left err -> pure (Left err)
    Right resp ->
      let code = statusCode (responseStatus resp)
       in if code >= 200 && code < 300
            then do
              createDirectoryIfMissing True (takeDirectory destPath)
              LBS.writeFile destPath (responseBody resp)
              pure (Right ())
            else
              pure (Left (httpErrorText req resp))

-- | Lookup release by tag and resolve exact asset name to a download URL.
--
-- @Right Nothing@ when the tag is missing or the asset name is not present
-- (not-found, not a hard publish failure).
lookupNamedAsset ::
  ReleaseOps ->
  Text ->
  Text ->
  Text ->
  Text ->
  IO (Either Text (Maybe Text))
lookupNamedAsset ops owner repo tag assetName = do
  eres <- lookupNamedAssets ops owner repo tag [assetName]
  pure $ case eres of
    Left err -> Left err
    Right Nothing -> Right Nothing
    Right (Just urls) ->
      case urls of
        (u : _) -> Right (Just u)
        [] -> Right Nothing

-- | Lookup release by tag and resolve every required asset basename.
--
-- @Right Nothing@ when the tag is missing or any required name is absent
-- (not-found for multi-asset reuse). Order of returned URLs matches
-- @assetNames@.
lookupNamedAssets ::
  ReleaseOps ->
  Text ->
  Text ->
  Text ->
  [Text] ->
  IO (Either Text (Maybe [Text]))
lookupNamedAssets ops owner repo tag assetNames = do
  eres <- roGetReleaseByTag ops owner repo tag
  pure $ case eres of
    Left err -> Left err
    Right Nothing -> Right Nothing
    Right (Just info) ->
      let resolved =
            [ raBrowserDownloadUrl <$> findAssetByName info n
            | n <- assetNames
            ]
       in if any isNothing resolved
            then Right Nothing
            else Right (Just (catMaybes resolved))
