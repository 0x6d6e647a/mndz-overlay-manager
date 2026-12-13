{-# LANGUAGE OverloadedStrings #-}

-- | Process-level pieces of terminal hangup handling: whether SIGHUP was
-- inherited as ignored, and moving the standard streams off a terminal that
-- is gone.
module Process.Hangup
  ( sighupIgnored,
    statusIgnoresHangup,
    redirectAfterHangup,
  )
where

import Control.Exception (IOException, try)
import Control.Monad (void, when)
import Data.Bits (testBit)
import Data.Foldable (for_)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Numeric (readHex)
import System.Posix.IO
  ( OpenFileFlags (append, creat),
    OpenMode (ReadOnly, WriteOnly),
    closeFd,
    defaultFileFlags,
    dupTo,
    openFd,
    stdError,
    stdInput,
    stdOutput,
  )

-- | Whether this process ignores SIGHUP, from bit 0 of @SigIgn@ in
-- @\/proc\/self\/status@. Nothing in the program installs a SIGHUP handler
-- before @termAsInterrupt@ in "Update.Spine" reads it, so this is the
-- disposition inherited at startup. An unreadable file counts as not ignored.
sighupIgnored :: IO Bool
sighupIgnored =
  either (const False) statusIgnoresHangup
    <$> try @IOException (TIO.readFile "/proc/self/status")

-- | Bit 0 (SIGHUP) of the hex @SigIgn:@ mask in @\/proc\/\<pid\>\/status@
-- text. A missing or malformed field counts as not ignored.
statusIgnoresHangup :: Text -> Bool
statusIgnoresHangup status =
  case [rest | line <- T.lines status, Just rest <- [T.stripPrefix "SigIgn:" line]] of
    (mask : _) -> case readHex (T.unpack (T.strip mask)) of
      [(bits, "")] -> testBit (bits :: Integer) 0
      _ -> False
    [] -> False

-- | Point fds 1 and 2 at the hangup log (or @\/dev\/null@ when there is none
-- or it cannot be opened), and fd 0 at @\/dev\/null@. Failures are ignored.
redirectAfterHangup :: Maybe FilePath -> IO ()
redirectAfterHangup hangupLog = do
  logged <- case hangupLog of
    Just path ->
      try @IOException $
        openFd path WriteOnly defaultFileFlags {append = True, creat = Just 0o600}
    Nothing -> pure (Left (userError "no hangup log"))
  out <- either (const (openQuiet "/dev/null" WriteOnly)) (pure . Just) logged
  for_ out $ \fd -> do
    void (try @IOException (dupTo fd stdOutput))
    void (try @IOException (dupTo fd stdError))
    closeSpare fd
  nullIn <- openQuiet "/dev/null" ReadOnly
  for_ nullIn $ \fd -> do
    void (try @IOException (dupTo fd stdInput))
    closeSpare fd
  where
    openQuiet path mode =
      either (const Nothing) Just <$> try @IOException (openFd path mode defaultFileFlags)
    closeSpare fd = when (fd > stdError) (void (try @IOException (closeFd fd)))
