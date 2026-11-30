{-# LANGUAGE OverloadedStrings #-}

module Update.Assets.Release
  ( createReleaseWithAssetHttpLbs,
    createReleaseWithAssetsHttpLbs,
    ReleaseMeta (..),
    ReleaseFailure (..),
    ReleaseCleanup (..),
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

import Control.Exception (IOException, evaluate, try)
import Data.Aeson (Value, eitherDecode, encode, object, withObject, (.:), (.:?), (.=))
import Data.Aeson.Types (Parser, parseMaybe)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as LBS
import Data.Maybe (catMaybes, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Metrics.Core (Metrics)
import Network.HTTP.Client
  ( HttpException,
    RequestBody (RequestBodyLBS),
    method,
    parseRequest,
    requestBody,
    requestHeaders,
    responseBody,
    responseStatus,
  )
import Network.HTTP.Types (RequestHeaders, statusCode)
import System.Directory (createDirectoryIfMissing)
import System.FilePath (takeDirectory, takeFileName)
import Update.GitHub (GitHubLatch, latchedHttp)
import Update.Http (HttpLbs, httpLbsEither, newMetricsManager)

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
data ReleaseCleanup = ReleaseDeleted | ReleaseCleanupUnconfirmed Text
  deriving (Eq, Show)

data ReleaseFailure
  = ReleaseCreateFailed Text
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
productionReleaseOpsWithLatch :: Metrics -> GitHubLatch -> Text -> IO ReleaseOps
productionReleaseOpsWithLatch m latch token = do
  mgr <- newMetricsManager m
  pure (releaseOpsHttp (latchedHttp latch (httpLbsEither mgr)) token)

releaseOpsHttp :: HttpLbs -> Text -> ReleaseOps
releaseOpsHttp http token =
  ReleaseOps
    { roGetReleaseByTag = getReleaseByTagHttpLbs http token,
      roDownloadAsset = downloadReleaseAssetHttpLbs http token,
      roCreateReleaseWithAssets = createReleaseWithAssetsHttpLbs http token
    }

-- | Injectable HTTP path for create + single upload (list-of-one convenience).
createReleaseWithAssetHttpLbs ::
  HttpLbs ->
  Text ->
  ReleaseMeta ->
  FilePath ->
  IO (Either ReleaseFailure ())
createReleaseWithAssetHttpLbs http token meta path =
  createReleaseWithAssetsHttpLbs http token meta [path]

-- | Injectable HTTP path for create + multi upload (+ best-effort delete on fail).
createReleaseWithAssetsHttpLbs ::
  HttpLbs ->
  Text ->
  ReleaseMeta ->
  [FilePath] ->
  IO (Either ReleaseFailure ())
createReleaseWithAssetsHttpLbs http token meta assetPaths = do
  let headers = authHeaders token
  created <- observeHttp (createRelease http headers meta)
  case created of
    Left err -> pure (Left (ReleaseCreateFailed err))
    Right (releaseId, uploadUrlTemplate) -> do
      uploaded <- uploadAllAssets http headers uploadUrlTemplate assetPaths
      case uploaded of
        Right () -> pure (Right ())
        Left err -> do
          cleanup <- deleteReleaseBestEffortHttp http headers (rmOwner meta) (rmRepo meta) releaseId
          pure (Left (ReleaseUploadFailed err cleanup))

uploadAllAssets ::
  HttpLbs ->
  RequestHeaders ->
  Text ->
  [FilePath] ->
  IO (Either Text ())
uploadAllAssets _ _ _ [] = pure (Right ())
uploadAllAssets http headers uploadUrlTemplate (assetPath : rest) = do
  let assetName = takeFileName assetPath
  body <- try $ do
    bytes <- LBS.readFile assetPath
    _ <- evaluate (LBS.length bytes)
    pure bytes
  uploaded <-
    case body of
      Left err -> pure (Left (T.pack (show (err :: IOException))))
      Right bytes -> observeHttp (uploadAsset http headers uploadUrlTemplate assetName bytes)
  case uploaded of
    Left err -> pure (Left (T.pack assetName <> ": " <> err))
    Right () -> uploadAllAssets http headers uploadUrlTemplate rest

observeHttp :: IO (Either Text a) -> IO (Either Text a)
observeHttp action = do
  result <- try action
  pure $ case result of
    Left (_ :: HttpException) -> Left "release HTTP request failed"
    Right value -> value

authHeaders :: Text -> RequestHeaders
authHeaders token =
  [ ("User-Agent", "mndz-overlay-manager"),
    ("Accept", "application/vnd.github+json"),
    ("Authorization", encodeUtf8 ("Bearer " <> token))
  ]

createRelease ::
  HttpLbs ->
  RequestHeaders ->
  ReleaseMeta ->
  IO (Either Text (Int, Text))
createRelease http headers meta = do
  let url =
        "https://api.github.com/repos/"
          <> T.unpack (rmOwner meta)
          <> "/"
          <> T.unpack (rmRepo meta)
          <> "/releases"
      payload =
        object
          [ "tag_name" .= rmTag meta,
            "name" .= rmName meta,
            "body" .= rmBody meta,
            "target_commitish" .= rmTargetCommitish meta,
            "draft" .= False,
            "prerelease" .= False
          ]
  req0 <- parseRequest url
  let req =
        req0
          { method = "POST",
            requestHeaders = headers <> [("Content-Type", "application/json")],
            requestBody = RequestBodyLBS (encode payload)
          }
  eres <- http req
  pure $ case eres of
    Left err -> Left err
    Right resp ->
      let code = statusCode (responseStatus resp)
       in if code >= 200 && code < 300
            then case eitherDecode (responseBody resp) of
              Left e -> Left (T.pack e)
              Right val ->
                case parseMaybe parseReleaseCreated val of
                  Nothing -> Left "could not parse create release response"
                  Just x -> Right x
            else
              Left $
                "HTTP "
                  <> T.pack (show code)
                  <> " creating release: "
                  <> T.pack (take 500 (show (responseBody resp)))

parseReleaseCreated :: Value -> Parser (Int, Text)
parseReleaseCreated =
  withObject "release" $ \o -> do
    rid <- o .: "id"
    uploadUrl <- o .: "upload_url"
    pure (rid, uploadUrl)

-- | GitHub upload_url looks like
-- @https://uploads.github.com/.../assets{?name,label}@
uploadAsset ::
  HttpLbs ->
  RequestHeaders ->
  Text ->
  FilePath ->
  LBS.ByteString ->
  IO (Either Text ())
uploadAsset http headers uploadUrlTemplate assetName body = do
  let base = T.takeWhile (/= '{') uploadUrlTemplate
      url =
        T.unpack base
          <> "?name="
          <> T.unpack (T.pack assetName)
      contentType = contentTypeForAsset assetName
  req0 <- parseRequest url
  let req =
        req0
          { method = "POST",
            requestHeaders =
              headers
                <> [ ("Content-Type", contentType),
                     ("Content-Length", encodeUtf8 (T.pack (show (LBS.length body))))
                   ],
            requestBody = RequestBodyLBS body
          }
  eres <- http req
  pure $ case eres of
    Left err -> Left err
    Right resp ->
      let code = statusCode (responseStatus resp)
       in if code >= 200 && code < 300
            then Right ()
            else
              Left $
                "HTTP "
                  <> T.pack (show code)
                  <> " uploading release asset"

contentTypeForAsset :: FilePath -> ByteString
contentTypeForAsset name
  | ".json" `T.isSuffixOf` T.toLower (T.pack name) = "application/json"
  | ".tar.xz" `T.isSuffixOf` T.toLower (T.pack name) = "application/x-xz"
  | otherwise = "application/octet-stream"

-- | Best-effort DELETE of a release after a failed asset upload.
deleteReleaseBestEffortHttp ::
  HttpLbs ->
  RequestHeaders ->
  Text ->
  Text ->
  Int ->
  IO ReleaseCleanup
deleteReleaseBestEffortHttp http headers owner repo releaseId = do
  let url =
        "https://api.github.com/repos/"
          <> T.unpack owner
          <> "/"
          <> T.unpack repo
          <> "/releases/"
          <> show releaseId
  result <- observeHttp $ do
    req <- parseRequest url
    http req {method = "DELETE", requestHeaders = headers}
  pure $ case result of
    Left err -> ReleaseCleanupUnconfirmed err
    Right resp ->
      let code = statusCode (responseStatus resp)
       in if code >= 200 && code < 300
            then ReleaseDeleted
            else ReleaseCleanupUnconfirmed ("HTTP " <> T.pack (show code) <> " deleting release")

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
getReleaseByTagHttpLbs http token owner repo tag = do
  let url =
        "https://api.github.com/repos/"
          <> T.unpack owner
          <> "/"
          <> T.unpack repo
          <> "/releases/tags/"
          <> T.unpack tag
      headers = authHeaders token
  req0 <- parseRequest url
  let req =
        req0
          { method = "GET",
            requestHeaders = headers
          }
  eres <- http req
  pure $ case eres of
    Left err -> Left err
    Right resp ->
      let code = statusCode (responseStatus resp)
       in if code == 404
            then Right Nothing
            else
              if code >= 200 && code < 300
                then case eitherDecode (responseBody resp) of
                  Left e -> Left (T.pack e)
                  Right val ->
                    case parseMaybe parseReleaseInfo val of
                      Nothing -> Left "could not parse get release by tag response"
                      Just info -> Right (Just info)
                else
                  Left $
                    "HTTP "
                      <> T.pack (show code)
                      <> " getting release by tag: "
                      <> T.pack (take 500 (show (responseBody resp)))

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
              pure $
                Left $
                  "HTTP "
                    <> T.pack (show code)
                    <> " downloading release asset"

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
