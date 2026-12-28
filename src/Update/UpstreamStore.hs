{-# LANGUAGE OverloadedStrings #-}

-- | Files fetched from upstream repositories, kept for every later run. They
-- are kept by commit, so a stored file is never out of date.
--
-- Layout: @\<dir\>/\<owner\>/\<repo\>/\<commit\>/\<encoded path\>@. The first line of
-- a stored file is @sha256 \<digest\>@, and the rest is the file as received.
module Update.UpstreamStore
  ( UpstreamStore,
    defaultUpstreamStoreDir,
    defaultUpstreamStoreDirFromEnv,
    openUpstreamStore,
    StoredFile (..),
    storedFilePath,
    readStoredFile,
    writeStoredFile,
  )
where

import Control.Exception (IOException, bracketOnError, finally, try)
import Control.Monad (unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BS8
import Data.Foldable (for_)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Network.HTTP.Types (urlEncode)
import System.Directory (createDirectoryIfMissing, getHomeDirectory, removeFile, renameFile)
import System.Environment (lookupEnv)
import System.FilePath (takeDirectory, (</>))
import System.IO (hClose, openBinaryTempFileWithDefaultPermissions)
import System.IO.Error (isDoesNotExistError)
import Update.Assets.Hash (FileDigests (..), hashBytes)
import Update.Cargo.Lock (isGitCommit)

-- | The stored files, as one run uses them.
data UpstreamStore = UpstreamStore
  { usDir :: FilePath,
    usWarn :: Text -> IO (),
    usWarned :: IORef Bool,
    -- | Off after a write failed, so that a full filesystem does not fail
    -- once for every file.
    usWriting :: IORef Bool
  }

-- | A file of a repository at a commit.
data StoredFile = StoredFile
  { sfOwner :: Text,
    sfRepo :: Text,
    sfCommit :: Text,
    sfPath :: FilePath
  }
  deriving (Eq, Show)

-- | The default directory, from @XDG_CACHE_HOME@ and the home directory.
defaultUpstreamStoreDirFromEnv :: Maybe FilePath -> FilePath -> FilePath
defaultUpstreamStoreDirFromEnv mXdgCache home =
  base </> "mndz" </> "overlay-manager" </> "upstream-files"
  where
    base = case mXdgCache of
      Just dir | not (null dir) -> dir
      _ -> home </> ".cache"

defaultUpstreamStoreDir :: IO FilePath
defaultUpstreamStoreDir =
  defaultUpstreamStoreDirFromEnv <$> lookupEnv "XDG_CACHE_HOME" <*> getHomeDirectory

-- | The store in this directory, which need not exist. The action gets at
-- most one warning, however many files cannot be read or written.
openUpstreamStore :: (Text -> IO ()) -> FilePath -> IO UpstreamStore
openUpstreamStore warn dir = UpstreamStore dir warn <$> newIORef False <*> newIORef True

-- | Where a file is stored under this directory. 'Nothing' without a full
-- commit, because any other name can point to another file later.
storedFilePath :: FilePath -> StoredFile -> Maybe FilePath
storedFilePath dir file
  | isGitCommit (sfCommit file) =
      Just $
        dir
          </> fileName (sfOwner file)
          </> fileName (sfRepo file)
          </> T.unpack (sfCommit file)
          </> fileName (T.pack (sfPath file))
  | otherwise = Nothing

-- | One file name for any text. It never starts with a dot, so it is not a
-- parent directory and not one of the temporary files.
fileName :: Text -> FilePath
fileName name
  | length encoded <= 255 = encoded
  | otherwise = "sha256-" <> T.unpack (digestSHA256 (hashBytes (encodeUtf8 name)))
  where
    encoded = case BS8.unpack (urlEncode True (encodeUtf8 name)) of
      '.' : rest -> "%2E" <> rest
      other -> other

-- | The content of a stored file. A damaged file counts as absent.
readStoredFile :: UpstreamStore -> StoredFile -> IO (Maybe ByteString)
readStoredFile store file = case storedFilePath (usDir store) file of
  Nothing -> pure Nothing
  Just path ->
    try (BS.readFile path) >>= \case
      Right bytes -> pure (intact bytes)
      Left err -> do
        unless (isDoesNotExistError err) (warnOnce store "read" err)
        pure Nothing

intact :: ByteString -> Maybe ByteString
intact bytes = case BS.stripPrefix "\n" rest of
  Just body | firstLine == digestLine body -> Just body
  _ -> Nothing
  where
    (firstLine, rest) = BS8.break (== '\n') bytes

digestLine :: ByteString -> ByteString
digestLine body = "sha256 " <> encodeUtf8 (digestSHA256 (hashBytes body))

-- | Store a file. A reader never sees a part of it.
writeStoredFile :: UpstreamStore -> StoredFile -> ByteString -> IO ()
writeStoredFile store file body =
  for_ (storedFilePath (usDir store) file) $ \path -> do
    writing <- readIORef (usWriting store)
    when writing $
      try (replaceFile path [digestLine body, "\n", body]) >>= \case
        Right () -> pure ()
        Left err -> do
          writeIORef (usWriting store) False
          warnOnce store "write" err

replaceFile :: FilePath -> [ByteString] -> IO ()
replaceFile path content = do
  let dir = takeDirectory path
  createDirectoryIfMissing True dir
  bracketOnError
    (openBinaryTempFileWithDefaultPermissions dir ".tmp")
    (\(tmp, h) -> removeFile tmp `finally` hClose h)
    $ \(tmp, h) -> do
      mapM_ (BS.hPut h) content
      hClose h
      renameFile tmp path

warnOnce :: UpstreamStore -> Text -> IOException -> IO ()
warnOnce store what err = do
  warned <- atomicModifyIORef' (usWarned store) (True,)
  unless warned . usWarn store $
    "cannot "
      <> what
      <> " stored upstream files in "
      <> T.pack (usDir store)
      <> " (they are requested again instead): "
      <> T.unwords (T.words (T.pack (show err)))
