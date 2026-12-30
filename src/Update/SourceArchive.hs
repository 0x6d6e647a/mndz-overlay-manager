{-# LANGUAGE OverloadedStrings #-}

-- | Which commit a downloaded GitHub tag archive was made from.
module Update.SourceArchive
  ( SourceArchiveOps (..),
    managerSourceArchives,
    readArchiveCommit,
    parseArchiveCommit,
  )
where

import Codec.Compression.GZip (decompress)
import Codec.Compression.Zlib.Internal (DecompressError)
import Control.Exception (IOException, evaluate, try)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BSC
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeLatin1)
import System.Directory (doesFileExist, removeFile)
import System.FilePath ((</>))
import System.IO (IOMode (ReadMode), withBinaryFile)
import Update.Cargo.Lock (isGitCommit)

-- | Checks on the source archive in the manager distfiles, by file name.
data SourceArchiveOps = SourceArchiveOps
  { -- | Before the Manifest is regenerated: remove a cached archive that was
    -- not made from the given commit, so that it is downloaded again. Says
    -- whether an archive of that commit is there.
    saDiscardStale :: Text -> FilePath -> IO (Either Text Bool),
    -- | Remove a cached upstream file, so that it is downloaded again.
    saDiscard :: FilePath -> IO (Either Text ()),
    -- | After it was regenerated: the archive must be made from the commit.
    saVerify :: Text -> FilePath -> IO (Either Text ())
  }

-- | The checks on the archives in a distfiles directory.
managerSourceArchives :: FilePath -> SourceArchiveOps
managerSourceArchives distDir =
  SourceArchiveOps
    { saDiscardStale = \commit name -> do
        let path = distDir </> name
        exists <- doesFileExist path
        found <- if exists then Just <$> readArchiveCommit path else pure Nothing
        case found of
          Nothing -> pure (Right False)
          Just (Right got) | got == commit -> pure (Right True)
          Just _ -> fmap (const False) <$> remove path,
      saDiscard = \name -> do
        let path = distDir </> name
        exists <- doesFileExist path
        if exists then remove path else pure (Right ()),
      saVerify = \commit name -> do
        found <- readArchiveCommit (distDir </> name)
        pure $ case found of
          Left why ->
            Left ("could not read the commit of source archive " <> T.pack name <> ": " <> why)
          Right got
            | got == commit -> Right ()
            | otherwise ->
                Left
                  ( "source archive "
                      <> T.pack name
                      <> " was made from commit "
                      <> got
                      <> ", but the version was planned from commit "
                      <> commit
                      <> "; the upstream tag moved during the run, so retry"
                  )
    }
  where
    remove path = do
      removed <- try @IOException (removeFile path) -- allow-non-ebuild: source archive
      pure $ case removed of
        Right () -> Right ()
        Left err -> Left ("could not remove the outdated source archive " <> T.pack path <> ": " <> T.pack (show err))

-- | Read only as much of the archive as its first entry needs.
readArchiveCommit :: FilePath -> IO (Either Text Text)
readArchiveCommit path = do
  result <- try @IOException (withBinaryFile path ReadMode (`BS.hGet` 65536))
  case result of
    Left err -> pure (Left (T.pack (show err)))
    Right start -> parseArchiveCommit start

-- | The commit in the start of a gzipped tar archive. @git archive@ stores it
-- as the comment of a leading global pax header.
parseArchiveCommit :: ByteString -> IO (Either Text Text)
parseArchiveCommit start = do
  -- zlib reports broken or short input by throwing.
  unpacked <-
    try @DecompressError . evaluate . BL.toStrict . BL.take (fromIntegral (2 * tarBlock)) $
      decompress (BL.fromStrict start)
  pure $ case unpacked of
    Left _ -> Left "it is not a complete gzip file"
    Right tar
      | BS.length tar < 2 * tarBlock -> Left "it is too short for a tar archive"
      | BSC.index tar typeFlagOffset /= 'g' -> Left "it has no commit comment"
      | otherwise ->
          case lookup "comment" (paxRecords (paxBody tar)) of
            Just commit | isGitCommit commit -> Right commit
            _ -> Left "it has no commit comment"
  where
    typeFlagOffset = 156
    paxBody tar = BS.take (paxSize tar) (BS.drop tarBlock tar)
    paxSize = BSC.foldl' octal 0 . BSC.takeWhile (`BSC.elem` "01234567") . BS.take 12 . BS.drop 124
    octal acc c = acc * 8 + (fromEnum c - fromEnum '0')

tarBlock :: Int
tarBlock = 512

-- | Pax records are lines of @LENGTH KEY=VALUE@.
paxRecords :: ByteString -> [(Text, Text)]
paxRecords body =
  [ (T.dropWhile (== ' ') (T.dropWhile (/= ' ') key), T.drop 1 value)
  | ln <- T.lines (decodeLatin1 body),
    let (key, value) = T.breakOn "=" ln
  ]
