{-# LANGUAGE OverloadedStrings #-}

-- | Files read from an upstream repository at a tag. A file that is not
-- there and a file that could not be fetched are different results, so no
-- planner can take a failed request for a missing file.
module Update.UpstreamFile
  ( UpstreamFile (..),
    fetchFileAtTag,
  )
where

import Control.Exception (SomeException)
import Data.ByteString.Lazy qualified as LBS
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8With, encodeUtf8)
import Data.Text.Encoding.Error (lenientDecode)
import Network.HTTP.Client (method, parseRequest, requestHeaders, responseBody, responseStatus)
import Network.HTTP.Types.Status (statusCode)
import Update.Http (HttpLbs, httpErrorText)

data UpstreamFile
  = -- | The tag has no such file (HTTP 404).
    FileMissing
  | -- | Any other failure. It says nothing about the file.
    FileFailed Text
  | FileBody Text
  deriving (Eq, Show)

-- | Read a repository file at a tag from @raw.githubusercontent.com@: token,
-- owner, repo, raw tag, path.
fetchFileAtTag :: HttpLbs -> Maybe Text -> Text -> Text -> Text -> FilePath -> IO UpstreamFile
fetchFileAtTag http mToken owner repo tag path =
  case parseRequest (T.unpack url) of
    Left (_ :: SomeException) -> pure (FileFailed ("invalid URL " <> url))
    Right req -> do
      eres <- http req {method = "GET", requestHeaders = headers}
      pure $ case eres of
        Left err -> FileFailed err
        Right resp
          | code == 404 -> FileMissing
          | code >= 200 && code < 300 ->
              FileBody (decodeUtf8With lenientDecode (LBS.toStrict (responseBody resp)))
          | otherwise -> FileFailed (httpErrorText req resp)
          where
            code = statusCode (responseStatus resp)
  where
    url =
      T.intercalate "/" ["https://raw.githubusercontent.com", owner, repo, tag, T.pack path]
    headers =
      [("User-Agent", "mndz-overlay-manager"), ("Accept", "text/plain")]
        <> [("Authorization", encodeUtf8 ("Bearer " <> t)) | Just t <- [mToken], not (T.null t)]
