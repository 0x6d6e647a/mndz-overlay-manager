{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}

module Logging.Bootstrap
  ( ColorMode (..),
    LogHold,
    mkLogger,
    holdingLogger,
    mkLogHold,
    beginLogHold,
    flushLogHold,
    verbosityToSeverity,
    fmtMessageColored,
    showSeverityColored,
    dropFailedWrites,
    hPutLineQuiet,
  )
where

import CLI.Parser (ColorMode (..), Verbosity)
import CLI.Parser qualified as V
import Colog
  ( LogAction (..),
    Message,
    Msg (..),
    Severity,
    cmap,
    filterBySeverity,
    logTextStderr,
    msgSeverity,
    showSourceLoc,
  )
import Colog qualified as C
import Control.Concurrent.MVar (MVar, modifyMVar, modifyMVar_, newMVar)
import Control.Exception (IOException, try)
import Control.Monad (void)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Text (Text)
import Data.Text qualified as T
import System.Console.ANSI
  ( Color (..),
    ColorIntensity (Vivid),
    ConsoleLayer (Foreground),
    SGR (..),
    setSGRCode,
  )
import System.IO (Handle, hFlush, hPutStrLn)

-- | Hold state for deferring log emission while activity panels are active.
data LogHold = LogHold
  { lhHolding :: IORef Bool,
    lhQueue :: MVar [Message]
  }

-- | Create an empty log-hold for optional queuing.
mkLogHold :: IO LogHold
mkLogHold = LogHold <$> newIORef False <*> newMVar []

-- | Start queuing messages instead of writing them.
beginLogHold :: LogHold -> IO ()
beginLogHold hold = writeIORef (lhHolding hold) True

-- | Stop holding and emit queued messages in order through the given action.
flushLogHold :: LogHold -> LogAction IO Message -> IO ()
flushLogHold hold (LogAction emit) = do
  writeIORef (lhHolding hold) False
  msgs <-
    modifyMVar (lhQueue hold) $ \q ->
      pure ([], reverse q)
  mapM_ emit msgs

-- | Map CLI verbosity to co-log minimum severity.
verbosityToSeverity :: Verbosity -> Severity
verbosityToSeverity = \case
  V.Error -> C.Error
  V.Warn -> C.Warning
  V.Info -> C.Info
  V.Debug -> C.Debug

-- | Custom severity tag colors: Info green, Warning yellow, Error red, Debug magenta.
showSeverityColored :: ColorMode -> Severity -> Text
showSeverityColored mode = \case
  C.Debug -> paint mode Magenta "[Debug]   "
  C.Info -> paint mode Green "[Info]    "
  C.Warning -> paint mode Yellow "[Warning] "
  C.Error -> paint mode Red "[Error]   "

paint :: ColorMode -> Color -> Text -> Text
paint ColorOff _ t = t
paint ColorOn c t =
  T.pack (setSGRCode [SetColor Foreground Vivid c])
    <> t
    <> T.pack (setSGRCode [Reset])

-- | Format a message with custom severity palette (and source location).
fmtMessageColored :: ColorMode -> Message -> Text
fmtMessageColored mode Msg {..} =
  showSeverityColored mode msgSeverity
    <> showSourceLoc msgStack
    <> msgText

-- | Build a filtered, colored logger with optional hold/queue support.
mkLogger :: Verbosity -> ColorMode -> LogHold -> LogAction IO Message
mkLogger verbosity color hold =
  filterBySeverity (verbosityToSeverity verbosity) msgSeverity $
    holdingLogger hold (dropFailedWrites (cmap (fmtMessageColored color) logTextStderr))

-- | Write through @sink@, or queue the message while @hold@ is holding
-- ('flushLogHold' emits the queue).
holdingLogger :: LogHold -> LogAction IO Message -> LogAction IO Message
holdingLogger hold sink =
  LogAction $ \msg -> do
    holding <- readIORef (lhHolding hold)
    if holding
      then modifyMVar_ (lhQueue hold) (\q -> pure (msg : q))
      else unLogAction sink msg

-- | Drop a message whose write fails (for example to a terminal that hung
-- up), so the failure never reaches the thread that logged it.
dropFailedWrites :: LogAction IO a -> LogAction IO a
dropFailedWrites (LogAction emit) = LogAction (void . try @IOException . emit)

-- | Write one line to a handle and flush it. A failed write drops the line.
hPutLineQuiet :: Handle -> String -> IO ()
hPutLineQuiet h line = void (try @IOException (hPutStrLn h line >> hFlush h))
