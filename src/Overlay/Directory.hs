-- | Directories of the overlay: absent and unreadable are different answers.
module Overlay.Directory (directoryEntries) where

import Control.Exception (throwIO)
import Control.Monad (unless)
import System.Directory (getPermissions, listDirectory, searchable)
import System.IO.Error
  ( catchIOError,
    doesNotExistErrorType,
    ioeSetErrorString,
    isDoesNotExistError,
    mkIOError,
    permissionErrorType,
    tryIOError,
  )
import System.Posix.Files (getFileStatus, getSymbolicLinkStatus, isDirectory)

-- | The names in a directory, or 'Nothing' when there is no directory under
-- this path. One that cannot be listed or entered, and a link that leads
-- nowhere, raise an 'IOError' that names the path.
directoryEntries :: FilePath -> IO (Maybe [FilePath])
directoryEntries path =
  tryIOError (getFileStatus path) >>= \case
    Left err
      | isDoesNotExistError err ->
          tryIOError (getSymbolicLinkStatus path)
            >>= either (const (pure Nothing)) (const (throwIO (failed doesNotExistErrorType "broken link")))
      | otherwise -> throwIO err
    Right status
      | isDirectory status -> (Just <$> list) `catchIOError` \err -> if isDoesNotExistError err then pure Nothing else throwIO err
      | otherwise -> pure Nothing
  where
    -- A directory with mode 644 can be listed, and what it contains would
    -- look absent.
    list = do
      permissions <- getPermissions path
      unless (searchable permissions) (throwIO (failed permissionErrorType "cannot enter the directory"))
      listDirectory path
    failed kind = ioeSetErrorString (mkIOError kind "directory" Nothing (Just path))
