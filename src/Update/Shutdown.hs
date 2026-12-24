{-# LANGUAGE OverloadedStrings #-}

-- | How far @update@ has got with stopping its package work: the shared
-- press count of Ctrl-C, SIGTERM and hangups, the @hurry@ flag a second press
-- sets, the shutdown steps still running, and how stopping ended.
--
-- One value lives for one mutate phase. The signal handlers write it; the
-- apply path, the activity panel, the cleanup sites and run metrics read it.
module Update.Shutdown
  ( -- * State
    Shutdown,
    newShutdown,
    newShutdownWith,

    -- * Presses
    StopSignal (..),
    signalName,
    registerPress,
    recordPress,
    pressCount,
    hungUp,
    firstPressAt,
    stopNotice,
    stoppingHeader,
    withPressListener,
    notifyPress,

    -- * Hurry and outcome
    setHurry,
    isHurried,
    markAbandoned,
    ShutdownOutcome (..),
    shutdownOutcome,
    shutdownOutcomeText,

    -- * Steps
    StepId,
    beginStep,
    endStep,
    withShutdownStep,
    oldestStep,
    guardTeardown,
    updateTeardown,

    -- * Waiting-on report
    waitingOn,
    waitingText,
    lineReporter,
    withWaitReporter,
    setWaitReporter,
    watchdogTick,
    startWatchdog,
  )
where

import Control.Applicative ((<|>))
import Control.Concurrent (forkIO, forkIOWithUnmask, killThread, threadDelay)
import Control.Concurrent.STM
  ( TVar,
    atomically,
    check,
    newEmptyTMVarIO,
    newTVarIO,
    orElse,
    putTMVar,
    readTMVar,
    readTVar,
    readTVarIO,
    writeTVar,
  )
import Control.Exception (SomeException, bracket, throwIO, try)
import Control.Monad (forever, unless, void, when)
import Data.Aeson ((.=))
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word64)
import GHC.Clock (getMonotonicTimeNSec)
import Metrics.Core (Metrics (..))
import Update.Process (Teardown (..), plainTeardown)

-- | Stopping state of one mutate phase.
data Shutdown = Shutdown
  { -- | Monotonic nanoseconds.
    sdClock :: IO Word64,
    -- | The first package container whose removal could not be confirmed.
    sdUnconfirmed :: IORef (Maybe Text),
    sdCount :: IORef Int,
    sdHungUp :: IORef Bool,
    sdFirst :: IORef (Maybe Word64),
    sdHurry :: TVar Bool,
    sdAbandoned :: IORef Bool,
    sdNextStep :: IORef Int,
    -- | Running steps: name and start time.
    sdSteps :: IORef (Map Int (Text, Word64)),
    sdNextListener :: IORef Int,
    -- | Where the watchdog publishes what the run waits on.
    sdReporter :: IORef (Maybe (Text, Word64) -> IO ()),
    sdWatchdog :: IORef Bool,
    -- | Told the count of each press before the press acts.
    sdListeners :: IORef (Map Int (Int -> IO ()))
  }

newShutdown :: IO Shutdown
newShutdown = newShutdownWith getMonotonicTimeNSec

-- | A shutdown state over an injected monotonic clock (nanoseconds).
newShutdownWith :: IO Word64 -> IO Shutdown
newShutdownWith clock =
  Shutdown clock
    <$> newIORef Nothing
    <*> newIORef 0
    <*> newIORef False
    <*> newIORef Nothing
    <*> newTVarIO False
    <*> newIORef False
    <*> newIORef 0
    <*> newIORef Map.empty
    <*> newIORef 0
    <*> newIORef (\_ -> pure ())
    <*> newIORef False
    <*> newIORef Map.empty

------------------------------------------------------------------------
-- Presses

-- | A signal that counts as a stop press.
data StopSignal = SigInt | SigTerm | SigHup
  deriving (Eq, Show)

-- | Name as recorded in run metrics: @INT@, @TERM@ or @HUP@.
signalName :: StopSignal -> Text
signalName = \case
  SigInt -> "INT"
  SigTerm -> "TERM"
  SigHup -> "HUP"

-- | Count one press and return the count after it. A hangup counts once:
-- later hangups return 'Nothing'.
registerPress :: Shutdown -> StopSignal -> IO (Maybe Int)
registerPress sd sig = do
  counts <- case sig of
    SigHup -> not <$> atomicModifyIORef' (sdHungUp sd) (True,)
    _ -> pure True
  if not counts
    then pure Nothing
    else do
      now <- sdClock sd
      atomicModifyIORef' (sdFirst sd) (\f -> (f <|> Just now, ()))
      Just <$> atomicModifyIORef' (sdCount sd) (\n -> (n + 1, n + 1))

-- | The run-metrics @interrupt@ event of a press: the signal name and the
-- count after it.
recordPress :: Metrics -> StopSignal -> Int -> IO ()
recordPress m sig n = mEvent m "interrupt" ["signal" .= signalName sig, "count" .= n]

-- | Whether a hangup has been counted.
hungUp :: Shutdown -> IO Bool
hungUp = readIORef . sdHungUp

pressCount :: Shutdown -> IO Int
pressCount = readIORef . sdCount

-- | Monotonic time of the first press.
firstPressAt :: Shutdown -> IO (Maybe Word64)
firstPressAt = readIORef . sdFirst

-- | The line printed for a press: what the run is doing and what another
-- press does. The wording names the signal that was received.
stopNotice :: StopSignal -> Int -> Text
stopNotice sig = \case
  1 -> case sig of
    SigHup -> "Stopping after a hangup: holding units in progress. Send SIGTERM to skip container cleanup, and again to quit at once."
    _ -> "Stopping: holding units in progress. " <> again <> " to skip container cleanup, a third time to quit at once."
  2 -> "Skipping cleanup; still holding units. " <> again <> " to quit at once and leave overlay changes in place."
  _ -> "Quitting without finishing holds. Overlay changes may be left in place; the next update's dirty preflight names them."
  where
    again = case sig of
      SigInt -> "Press Ctrl-C again"
      SigTerm -> "Send SIGTERM again"
      SigHup -> "Send SIGTERM"

-- | The activity panel's header line after a press: the run is stopping,
-- and what another press does.
stoppingHeader :: Int -> Text
stoppingHeader n
  | n >= 2 = "Stopping: skipping cleanup, still holding units. Another press quits at once."
  | otherwise = "Stopping: holding units in progress. Another press skips cleanup."

-- | Run @act@ with @listener@ told the count of each press, before the press
-- acts (so the first press reaches it before the run is interrupted).
withPressListener :: Shutdown -> (Int -> IO ()) -> IO a -> IO a
withPressListener sd listener act = bracket register unregister (const act)
  where
    register = do
      lid <- atomicModifyIORef' (sdNextListener sd) (\n -> (n + 1, n))
      atomicModifyIORef' (sdListeners sd) (\m -> (Map.insert lid listener m, ()))
      pure lid
    unregister lid = atomicModifyIORef' (sdListeners sd) (\m -> (Map.delete lid m, ()))

-- | Tell every listener about a press. A failing listener is skipped.
notifyPress :: Shutdown -> Int -> IO ()
notifyPress sd n = do
  listeners <- Map.elems <$> readIORef (sdListeners sd)
  mapM_ (\l -> void (try @SomeException (l n))) listeners

------------------------------------------------------------------------
-- Hurry and outcome

-- | Skip the cleanup that has not finished (second press).
setHurry :: Shutdown -> IO ()
setHurry sd = atomically (writeTVar (sdHurry sd) True)

isHurried :: Shutdown -> IO Bool
isHurried = readTVarIO . sdHurry

-- | The third press: the program exits without finishing.
markAbandoned :: Shutdown -> IO ()
markAbandoned sd = writeIORef (sdAbandoned sd) True

-- | How far stopping got.
data ShutdownOutcome = ShutdownComplete | ShutdownSkippedCleanup | ShutdownAbandoned
  deriving (Eq, Show)

shutdownOutcome :: Shutdown -> IO ShutdownOutcome
shutdownOutcome sd = do
  abandoned <- readIORef (sdAbandoned sd)
  hurried <- isHurried sd
  pure (pick abandoned hurried)
  where
    pick abandoned hurried
      | abandoned = ShutdownAbandoned
      | hurried = ShutdownSkippedCleanup
      | otherwise = ShutdownComplete

-- | @run_end.shutdown@ value.
shutdownOutcomeText :: ShutdownOutcome -> Text
shutdownOutcomeText = \case
  ShutdownComplete -> "complete"
  ShutdownSkippedCleanup -> "skipped-cleanup"
  ShutdownAbandoned -> "abandoned"

------------------------------------------------------------------------
-- Steps

-- | A running shutdown step.
newtype StepId = StepId Int

-- | Register a named step as running from now.
beginStep :: Shutdown -> Text -> IO StepId
beginStep sd name = do
  now <- sdClock sd
  sid <- atomicModifyIORef' (sdNextStep sd) (\n -> (n + 1, n))
  atomicModifyIORef' (sdSteps sd) (\m -> (Map.insert sid (name, now) m, ()))
  pure (StepId sid)

-- | The step has ended.
endStep :: Shutdown -> StepId -> IO ()
endStep sd (StepId sid) = atomicModifyIORef' (sdSteps sd) (\m -> (Map.delete sid m, ()))

-- | Run a named shutdown step, registered for the waiting-on report while it
-- runs.
withShutdownStep :: Shutdown -> Text -> IO a -> IO a
withShutdownStep sd name act = bracket (beginStep sd name) (endStep sd) (const act)

-- | The longest-running step and its age in nanoseconds.
oldestStep :: Shutdown -> IO (Maybe (Text, Word64))
oldestStep sd = do
  steps <- readIORef (sdSteps sd)
  now <- sdClock sd
  pure $ case Map.elems steps of
    [] -> Nothing
    running ->
      let (name, started) = foldr1 (\a b -> if snd a <= snd b then a else b) running
       in Just (name, now - min now started)

-- | The teardown of @update@'s containers and images. Its smoke and
-- materialize containers share one latch: the first removal that could not be
-- confirmed stops both kinds from starting for the rest of the run. @warn@
-- logs such a removal.
updateTeardown :: Shutdown -> (Text -> IO ()) -> Teardown
updateTeardown sd warn =
  plainTeardown
    { runTeardown = guardTeardown sd,
      warnTeardown = warn . (<> "; no further package container starts in this run"),
      admissionError = do
        hurried <- isHurried sd
        if hurried
          then pure (Just "shutdown in progress")
          else fmap (\container -> "the removal of " <> container <> " could not be confirmed") <$> readIORef (sdUnconfirmed sd),
      blockAdmission = \container -> atomicModifyIORef' (sdUnconfirmed sd) (\known -> (known <|> Just container, ()))
    }

-- | Cleanup that a second press may skip: container and image removal.
-- Skipped when @hurry@ is already set; otherwise registered as a step and
-- run until it ends or @hurry@ is set, whichever comes first. When @hurry@
-- wins the step is cancelled without waiting for it. An exception from a
-- step that ran to its end is rethrown. Safe inside masked finalizers: the
-- step runs unmasked in its own thread, and the wait is an STM wait.
guardTeardown :: Shutdown -> Text -> IO () -> IO ()
guardTeardown sd name act = do
  hurried <- isHurried sd
  unless hurried $ withShutdownStep sd name $ do
    done <- newEmptyTMVarIO
    worker <- forkIOWithUnmask $ \unmask ->
      try @SomeException (unmask act) >>= atomically . putTMVar done
    finished <-
      atomically $
        (Just <$> readTMVar done)
          `orElse` (Nothing <$ (readTVar (sdHurry sd) >>= check))
    case finished of
      Just r -> either throwIO pure r
      Nothing -> void (forkIO (killThread worker))

------------------------------------------------------------------------
-- Waiting-on report

-- | How long the run stops before it shows what it waits on.
waitAfterNs :: Word64
waitAfterNs = 10_000_000_000

-- | Once the run has been stopping for more than 10 seconds: the
-- longest-running shutdown step and its age in nanoseconds.
waitingOn :: Shutdown -> IO (Maybe (Text, Word64))
waitingOn sd = do
  first <- firstPressAt sd
  now <- sdClock sd
  case first of
    Just t | now >= t && now - t >= waitAfterNs -> oldestStep sd
    _ -> pure Nothing

-- | @Waiting on \<step\> for \<n\>s.@
waitingText :: (Text, Word64) -> Text
waitingText (step, age) = "Waiting on " <> step <> " for " <> T.pack (show (age `div` 1_000_000_000)) <> "s."

-- | The report without a panel: a line through @emit@ each time the step
-- changes, and at least every 10 seconds while it stays the same.
lineReporter :: IO Word64 -> (Text -> IO ()) -> IO (Maybe (Text, Word64) -> IO ())
lineReporter clock emit = do
  lastLine <- newIORef Nothing
  pure $ \case
    Nothing -> pure ()
    Just waiting@(step, _) -> do
      now <- clock
      previous <- readIORef lastLine
      let due = case previous of
            Just (shown, at) | shown == step -> now - min now at >= waitAfterNs
            _ -> True
      when due $ do
        writeIORef lastLine (Just (step, now))
        emit (waitingText waiting)

-- | Publish the report through @report@ while @act@ runs (the activity
-- panel's header), then through the previous reporter again.
withWaitReporter :: Shutdown -> (Maybe (Text, Word64) -> IO ()) -> IO a -> IO a
withWaitReporter sd report act =
  bracket
    (atomicModifyIORef' (sdReporter sd) (report,))
    (writeIORef (sdReporter sd))
    (const act)

-- | Publish the report through @report@ from now on.
setWaitReporter :: Shutdown -> (Maybe (Text, Word64) -> IO ()) -> IO ()
setWaitReporter sd = writeIORef (sdReporter sd)

-- | One watchdog check: publish what the run waits on, if anything yet.
watchdogTick :: Shutdown -> IO ()
watchdogTick sd = do
  waiting <- waitingOn sd
  report <- readIORef (sdReporter sd)
  void (try @SomeException (report waiting))

-- | From the first press: check the step registry every second until the
-- program exits. Starts once; later calls do nothing.
startWatchdog :: Shutdown -> IO ()
startWatchdog sd = do
  started <- atomicModifyIORef' (sdWatchdog sd) (True,)
  unless started $ void (forkIO (forever (threadDelay 1_000_000 >> watchdogTick sd)))
