{-# LANGUAGE OverloadedStrings #-}

-- | The shutdown state of @update@'s package work ('Update.Shutdown').
module Test.Shutdown (tests) where

import Control.Concurrent.Async (async, wait)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, takeMVar)
import Control.Exception (finally, mask_)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word64)
import Metrics.Core (noopMetrics)
import System.Exit (ExitCode (..))
import System.Timeout (timeout)
import Test.Assert (assertEq, assertTrue)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.Process (ProcessMode (..), ProcessRequest (..), ProcessResult (..), RemovalClock (..), Teardown (..))
import Update.Process.Docker (withPackageContainer)
import Update.Shutdown

tests :: TestTree
tests =
  testGroup
    "Shutdown"
    [ testGroup
        "state"
        [ testCase "presses count across signals" testCounting,
          testCase "a hangup counts once" testHangupOnce,
          testCase "oldest running step and its age" testOldestStep,
          testCase "outcome after a hurry or an abandon" testOutcome,
          testCase "notices per press and signal" testNotices
        ],
      testGroup
        "waiting-on report"
        [ testCase "container removal is slow" testSlowRemoval,
          testCase "shutdown without a panel" testNoPanelLines,
          testCase "a panel reporter replaces the lines while it is set" testPanelReporter
        ],
      testGroup
        "teardown guard"
        [ testCase "skipped once hurry is set" testGuardSkips,
          testCase "a blocked step is cancelled when hurry is set, inside mask_" testGuardHurry,
          testCase "a finished step is registered, then finished" testGuardCompletes,
          testCase "a second press ends the confirmation of a removal" testHurryEndsConfirmation
        ]
    ]

-- | A clock the test moves by hand (nanoseconds).
manualClock :: IO (IO Word64, Word64 -> IO ())
manualClock = do
  ref <- newIORef 0
  pure (readIORef ref, writeIORef ref)

testCounting :: IO ()
testCounting = do
  sd <- newShutdown
  c1 <- registerPress sd SigInt
  c2 <- registerPress sd SigTerm
  c3 <- registerPress sd SigInt
  assertEq "counts" [Just 1, Just 2, Just 3] [c1, c2, c3]
  n <- pressCount sd
  assertEq "press count" 3 n

testHangupOnce :: IO ()
testHangupOnce = do
  (clock, set) <- manualClock
  sd <- newShutdownWith clock
  set 5
  h1 <- registerPress sd SigHup
  set 9
  h2 <- registerPress sd SigHup
  t <- registerPress sd SigTerm
  assertEq "hangup, repeated hangup, SIGTERM" [Just 1, Nothing, Just 2] [h1, h2, t]
  first <- firstPressAt sd
  assertEq "first press time" (Just 5) first

testOldestStep :: IO ()
testOldestStep = do
  (clock, set) <- manualClock
  sd <- newShutdownWith clock
  none <- oldestStep sd
  assertEq "no step" Nothing none
  set 1_000
  release <- newEmptyMVar
  started <- newEmptyMVar
  older <- async (withShutdownStep sd "removing container a" (putMVar started () >> readMVar release))
  takeMVar started
  set 2_000
  newer <- async (withShutdownStep sd "holding dev-util/hk" (putMVar started () >> readMVar release))
  takeMVar started
  set 13_000
  got <- oldestStep sd
  assertEq "oldest step with its age" (Just ("removing container a", 12_000)) got
  putMVar release ()
  wait older
  wait newer
  after <- oldestStep sd
  assertEq "finished steps leave the registry" Nothing after

testOutcome :: IO ()
testOutcome = do
  sd <- newShutdown
  o1 <- shutdownOutcome sd
  setHurry sd
  o2 <- shutdownOutcome sd
  markAbandoned sd
  o3 <- shutdownOutcome sd
  assertEq "complete, skipped cleanup, abandoned" [ShutdownComplete, ShutdownSkippedCleanup, ShutdownAbandoned] [o1, o2, o3]
  assertEq "texts" ["complete", "skipped-cleanup", "abandoned"] (map shutdownOutcomeText [o1, o2, o3])

testNotices :: IO ()
testNotices = do
  assertEq
    "first Ctrl-C"
    "Stopping: holding units in progress. Press Ctrl-C again to skip container cleanup, a third time to quit at once."
    (stopNotice SigInt 1)
  assertEq
    "second Ctrl-C"
    "Skipping cleanup; still holding units. Press Ctrl-C again to quit at once and leave overlay changes in place."
    (stopNotice SigInt 2)
  assertEq
    "third press"
    "Quitting without finishing holds. Overlay changes may be left in place; the next update's dirty preflight names them."
    (stopNotice SigTerm 3)
  assertTrue "SIGTERM is named" ("Send SIGTERM again" `T.isInfixOf` stopNotice SigTerm 1)
  assertTrue "a hangup names the next signal" ("Send SIGTERM" `T.isInfixOf` stopNotice SigHup 1)

testGuardSkips :: IO ()
testGuardSkips = do
  sd <- newShutdown
  setHurry sd
  ran <- newIORef False
  guardTeardown sd "removing container a" (writeIORef ran True)
  r <- readIORef ran
  assertTrue "the step did not run" (not r)

testGuardHurry :: IO ()
testGuardHurry = do
  sd <- newShutdown
  started <- newEmptyMVar
  stopped <- newEmptyMVar
  never <- newEmptyMVar
  let step = (putMVar started () >> readMVar never) `finally` putMVar stopped ()
  guard <- async (mask_ (guardTeardown sd "removing container a" step))
  takeMVar started
  setHurry sd
  returned <- timeout 200_000 (wait guard)
  assertEq "the guard returns within 200 ms of hurry" (Just ()) returned
  cancelled <- timeout 200_000 (takeMVar stopped)
  assertEq "the step was cancelled" (Just ()) cancelled
  left <- oldestStep sd
  assertEq "the step left the registry" Nothing (fst <$> left)

-- | Docker reports an error for a removal and goes on listing the container.
-- The step is named while it waits, and a second press ends it without
-- changing the result.
testHurryEndsConfirmation :: IO ()
testHurryEndsConfirmation = do
  sd <- newShutdown
  waiting <- newEmptyMVar
  never <- newEmptyMVar
  warnings <- newIORef []
  let teardown =
        (updateTeardown sd (\w -> modifyIORef' warnings (w :)))
          { removalClock = RemovalClock {rcNow = pure 0, rcDelay = \_ -> putMVar waiting () >> readMVar never}
          }
      docker req = pure $ case prMode req of
        ExecCmd _ ("rm" : _) -> ProcessResult (ExitFailure 1) "" "removal is already in progress"
        ExecCmd _ ("ps" : _) -> ProcessResult ExitSuccess "mndz-smoke-r1-hk\n" ""
        _ -> ProcessResult ExitSuccess "" ""
      container = withPackageContainer noopMetrics teardown docker "smoke container" "mndz-smoke-r1-hk" (pure (Right ())) (pure (Right ()))
  _ <- registerPress sd SigInt
  run <- async (container (pure (Right ("held" :: Text))))
  takeMVar waiting
  assertEq "the wait is a named step" (Just "removing smoke container mndz-smoke-r1-hk") . fmap fst =<< oldestStep sd
  _ <- registerPress sd SigInt
  setHurry sd
  assertEq "the run returns at once with its own result" (Just (Right "held")) =<< timeout 200_000 (wait run)
  assertEq "the step left the registry" Nothing . fmap fst =<< oldestStep sd
  assertEq "no warning" [] =<< readIORef warnings
  assertEq "no container starts now" (Left "container not started: shutdown in progress") =<< container (pure (Right "ran"))

testGuardCompletes :: IO ()
testGuardCompletes = do
  sd <- newShutdown
  seen <- newIORef []
  guardTeardown sd "removing container a" $ do
    running <- oldestStep sd
    modifyIORef' seen (fmap fst running :)
  during <- readIORef seen
  assertEq "registered while it ran" [Just "removing container a"] during
  after <- oldestStep sd
  assertEq "finished afterwards" Nothing after

seconds :: Word64 -> Word64
seconds = (* 1_000_000_000)

-- | The @signal-handling@ scenario "Container removal is slow": 12 seconds
-- after the first press, the removal is reported with its age.
testSlowRemoval :: IO ()
testSlowRemoval = do
  (clock, set) <- manualClock
  sd <- newShutdownWith clock
  _ <- registerPress sd SigInt
  _ <- beginStep sd "removing smoke container mndz-smoke-r1-hk"
  set (seconds 5)
  early <- waitingOn sd
  assertEq "nothing before 10 s" Nothing early
  set (seconds 12)
  late <- waitingOn sd
  assertEq "the step and its age" (Just ("removing smoke container mndz-smoke-r1-hk", seconds 12)) late
  assertEq "text" (Just "Waiting on removing smoke container mndz-smoke-r1-hk for 12s.") (waitingText <$> late)

-- | The @signal-handling@ scenario "Shutdown without a panel": stopping for
-- 25 seconds on one step writes at least two lines naming it and its age,
-- and a new step is written at once.
testNoPanelLines :: IO ()
testNoPanelLines = do
  (clock, set) <- manualClock
  sd <- newShutdownWith clock
  emitted <- newIORef []
  report <- lineReporter clock (\l -> modifyIORef' emitted (<> [l]))
  setWaitReporter sd report
  _ <- registerPress sd SigTerm
  step <- beginStep sd "holding dev-util/hk"
  mapM_ (\t -> set (seconds t) >> watchdogTick sd) [1 .. 25]
  lines25 <- readIORef emitted
  assertEq "a line at 10 s and at 20 s" ["Waiting on holding dev-util/hk for 10s.", "Waiting on holding dev-util/hk for 20s."] lines25
  endStep sd step
  _ <- beginStep sd "closing the gate session"
  set (seconds 26)
  watchdogTick sd
  after <- readIORef emitted
  assertEq "a new step is written at once" (Just "Waiting on closing the gate session for 1s.") (lastMay after)
  where
    lastMay xs = if null xs then Nothing else Just (last xs)

testPanelReporter :: IO ()
testPanelReporter = do
  (clock, set) <- manualClock
  sd <- newShutdownWith clock
  emitted <- newIORef []
  panel <- newIORef []
  report <- lineReporter clock (\l -> modifyIORef' emitted (<> [l]))
  setWaitReporter sd report
  _ <- registerPress sd SigInt
  _ <- beginStep sd "stopping package work"
  set (seconds 11)
  withWaitReporter sd (\w -> modifyIORef' panel (<> [waitingText <$> w])) (watchdogTick sd)
  shown <- readIORef panel
  assertEq "the panel got the report" [Just "Waiting on stopping package work for 11s."] shown
  none <- readIORef emitted
  assertEq "no line while the panel reports" [] none
  watchdogTick sd
  lines' <- readIORef emitted
  assertEq "lines again once the panel is gone" 1 (length lines')
