{-# LANGUAGE OverloadedStrings #-}

-- | Terminal hangup during @update@'s mutate phase ('termAsInterrupt').
module Test.Hangup (takeHangupProbe, tests) where

import Colog (LogAction (..), logTextHandle)
import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.Async (race)
import Control.Concurrent.MVar (MVar, newEmptyMVar, takeMVar, tryReadMVar)
import Control.Exception (AsyncException (..), IOException, finally, toException, try, uninterruptibleMask_)
import Control.Monad (forever)
import Data.Aeson (Value (..), (.=))
import Data.Either (isLeft)
import Data.Foldable (for_)
import Data.Maybe (fromMaybe)
import Data.Text qualified as T
import Data.Traversable (for)
import Logging.Bootstrap (dropFailedWrites, hPutLineQuiet)
import Metrics.Core (Metrics (..), noopMetrics)
import Metrics.Recorder (finishRecorder, openRecorder, recMetrics)
import Metrics.Writer (handleSink, newWriter)
import System.Directory (doesFileExist)
import System.Environment (getEnvironment, getExecutablePath, lookupEnv, unsetEnv)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath (takeDirectory, (</>))
import System.IO (BufferMode (LineBuffering), Handle, IOMode (AppendMode, WriteMode), hClose, hFlush, hGetContents', hGetLine, hSetBuffering, openBinaryFile, openFile, stderr, stdout)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Signals (sigHUP, sigINT, sigTERM, signalProcess)
import System.Process
  ( CreateProcess (..),
    ProcessHandle,
    StdStream (CreatePipe, NoStream),
    callProcess,
    createProcess,
    getPid,
    getProcessExitCode,
    proc,
    terminateProcess,
    waitForProcess,
  )
import Test.Assert (assertEq, assertTrue)
import Test.Metrics (Event, evKind, field, readEvents)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Shutdown (StopSignal (..), newShutdown, recordPress, shutdownOutcome, shutdownOutcomeText, stopNotice)
import Update.Spine (StopHooks (..), abandonProcess, statusIgnoresHangup, termAsInterrupt)

tests :: TestTree
tests =
  testGroup
    "Hangup"
    [ testCase "SigIgn bit 0 means SIGHUP is ignored" testStatusIgnoresHangup,
      testCase "Hangup holds like an interrupt and logs cleanup" testHangupLogsCleanup,
      testCase "Hangup without a log discards output" testHangupWithoutLog,
      testCase "Hangup ignored at spawn keeps running" testHangupIgnored,
      testCase "A second Ctrl-C does not cut cleanup short" testTwoInterrupts,
      testCase "Hangup then SIGTERM count 1 then 2" testHangupThenTerm,
      testCase "A third press quits during an uninterruptible wait" testThirdPressStuck,
      testCase "Ctrl-C is GHC's again after package work" testSigintRestored,
      testCase "A failed log write is dropped" testFailedLogWriteDropped
    ]

testStatusIgnoresHangup :: IO ()
testStatusIgnoresHangup = do
  let status mask = "Name:\tprobe\nSigBlk:\t0000000000000000\nSigIgn:\t" <> mask <> "\nSigCgt:\t0000000000004a02\n"
  assertTrue "nohup sets bit 0" (statusIgnoresHangup (status "0000000000001001"))
  assertTrue "not ignored" (not (statusIgnoresHangup (status "0000000000001000")))
  assertTrue "field missing" (not (statusIgnoresHangup "Name:\tprobe\nSigCgt:\t0000000000000001\n"))
  assertTrue "field malformed" (not (statusIgnoresHangup (status "zz")))

-- | Set on the probe child. The value is the hangup log, or empty for none.
hangupProbeEnv :: String
hangupProbeEnv = "MNDZ_OVERLAY_MANAGER_HANGUP_PROBE"

-- | Probe mode: @cleanup@ (default), @stuck@ or @restore@.
probeModeEnv :: String
probeModeEnv = "MNDZ_OVERLAY_MANAGER_HANGUP_MODE"

-- | Where the probe records @run.jsonl@.
probeMetricsEnv :: String
probeMetricsEnv = "MNDZ_OVERLAY_MANAGER_HANGUP_METRICS"

-- | When 'hangupProbeEnv' is set, run 'termAsInterrupt' and skip tasty.
--
-- * @cleanup@: a wait whose cleanup is slow and writes output, from this
--   process and from a child. Exits 130 when interrupted.
-- * @stuck@: a wait whose cleanup never ends and cannot be interrupted; only
--   the third press ends the probe.
-- * @restore@: 'termAsInterrupt' over nothing, then a wait under the
--   restored dispositions. Exits 131 on GHC's own Ctrl-C interrupt.
--
-- Presses are recorded through a real recorder in 'probeMetricsEnv'.
takeHangupProbe :: IO Bool
takeHangupProbe =
  lookupEnv hangupProbeEnv >>= \case
    Nothing -> pure False
    Just value -> do
      unsetEnv hangupProbeEnv
      mode <- fromMaybe "cleanup" <$> lookupEnv probeModeEnv
      metricsPath <- lookupEnv probeMetricsEnv
      hSetBuffering stdout LineBuffering
      rec <- for metricsPath $ \path -> do
        h <- openBinaryFile path AppendMode
        w <- newWriter (\_ -> pure ()) (handleSink h)
        openRecorder "update" w (takeDirectory path </> "time")
      sd <- newShutdown
      let m = maybe noopMetrics recMetrics rec
          hangupLog = if null value then Nothing else Just value
          hooks =
            StopHooks
              { stopHangupLog = hangupLog,
                stopOnHangup = mapM_ (\path -> appendFile (path <> ".hook") "hook ran\n") hangupLog,
                stopRecord = recordPress m,
                stopNotify = hPutLineQuiet stderr . T.unpack,
                stopAbandon = mAbandonRunEnd m >> abandonProcess
              }
          ready = putStrLn "ready" >> hFlush stdout
          wait :: IO ()
          wait = ready >> forever (threadDelay 1_000_000)
          cleanup = case mode of
            "stuck" -> do
              never <- newEmptyMVar :: IO (MVar ())
              -- Keeps the MVar reachable, so the wait is not a deadlock.
              _ <- forkIO (forever (threadDelay 1_000_000 >> tryReadMVar never))
              uninterruptibleMask_ (takeMVar never)
            _ -> do
              -- Long enough for the test's second signal to land in here.
              threadDelay 400_000
              putStrLn "cleanup finished"
              hFlush stdout
              callProcess "sh" ["-c", "echo child after hangup"]
      mShutdownSource m (shutdownOutcomeText <$> shutdownOutcome sd)
      case mode of
        "restore" -> do
          termAsInterrupt sd hooks (pure ())
          ended <- try wait
          case ended of
            Left UserInterrupt -> putStrLn "default interrupt" >> hFlush stdout >> exitWith (ExitFailure 131)
            _ -> exitWith (ExitFailure 2)
        _ -> do
          ended <- try (termAsInterrupt sd hooks (wait `finally` cleanup))
          case ended of
            Left UserInterrupt -> do
              putStrLn "interrupted"
              hFlush stdout
              for_ rec (\r -> finishRecorder r (Left (toException UserInterrupt)))
              exitWith (ExitFailure 130)
            _ -> exitWith (ExitFailure 2)

data Probe = Probe
  { prHandle :: ProcessHandle,
    prOut :: Handle,
    prErr :: Handle,
    prPid :: Int
  }

-- | Start the probe in a mode and wait for its ready line. With @ignoreHup@
-- the probe starts with SIGHUP ignored, as under @nohup@. Run metrics go to
-- @tmp/run.jsonl@.
startProbeIn :: String -> FilePath -> String -> Bool -> IO Probe
startProbeIn mode tmp value ignoreHup = do
  exe <- getExecutablePath
  env0 <- getEnvironment
  let own = [hangupProbeEnv, probeModeEnv, probeMetricsEnv, "HPCTIXFILE"]
      env1 =
        (hangupProbeEnv, value)
          : (probeModeEnv, mode)
          : (probeMetricsEnv, tmp </> "run.jsonl")
          -- A private tix path so this child does not rewrite the suite's .tix.
          : ("HPCTIXFILE", tmp </> "probe.tix")
          : filter (\(k, _) -> k `notElem` own) env0
      cp
        | ignoreHup = proc "sh" ["-c", "trap '' HUP; exec \"$0\"", exe]
        | otherwise = proc exe []
  started <-
    createProcess
      cp {env = Just env1, std_in = NoStream, std_out = CreatePipe, std_err = CreatePipe}
  case started of
    (_, Just out, Just err, ph) -> do
      ready <- race (threadDelay 30_000_000) (try @IOException (hGetLine out))
      mPid <- getPid ph
      case (ready, mPid) of
        (Right (Right "ready"), Just pid) -> pure (Probe ph out err (fromIntegral pid))
        _ -> do
          terminateProcess ph
          _ <- waitForProcess ph
          assertFailure ("hangup probe did not become ready: " <> show ready)
    _ -> assertFailure "hangup probe did not return its pipes"

startProbe :: FilePath -> String -> Bool -> IO Probe
startProbe = startProbeIn "cleanup"

-- | The rest of the probe's stdout and stderr, once it has exited.
probeOutput :: Probe -> IO (String, String)
probeOutput probe = do
  out <- hGetContents' (prOut probe)
  err <- hGetContents' (prErr probe)
  hClose (prOut probe)
  hClose (prErr probe)
  pure (out, err)

signal :: Probe -> (Int -> IO ()) -> IO ()
signal probe send = send (prPid probe)

-- | Exit code within 30s, or fail.
waitExit :: Probe -> IO ExitCode
waitExit probe = do
  done <- race (threadDelay 30_000_000) (waitForProcess (prHandle probe))
  case done of
    Right code -> pure code
    Left () -> do
      terminateProcess (prHandle probe)
      assertFailure "hangup probe did not exit"

-- | Two hangups: the second arrives during cleanup and must not cut it short.
hangUpTwice :: Probe -> IO ()
hangUpTwice probe = do
  signal probe (signalProcess sigHUP . fromIntegral)
  threadDelay 100_000
  signal probe (signalProcess sigHUP . fromIntegral)

testHangupLogsCleanup :: IO ()
testHangupLogsCleanup =
  withSystemTempDirectory "mndz-hangup-" $ \tmp -> do
    let logPath = tmp </> "hangup.log"
    probe <- startProbe tmp logPath False
    hangUpTwice probe
    code <- waitExit probe
    assertEq "ends through UserInterrupt" (ExitFailure 130) code
    (rest, _) <- probeOutput probe
    assertEq "nothing reaches the old stdout after the hangup" "" rest
    logged <- readFile logPath
    assertTrue "cleanup line is logged" ("cleanup finished" `elem` lines logged)
    assertTrue "a child started after the hangup logs there too" ("child after hangup" `elem` lines logged)
    assertTrue "the interrupt reached the caller" ("interrupted" `elem` lines logged)
    hookRan <- readFile (logPath <> ".hook")
    assertEq "hook ran once" "hook ran\n" hookRan
    assertTrue "the hangup's notice is logged" (T.unpack (stopNotice SigHup 1) `elem` lines logged)

testHangupWithoutLog :: IO ()
testHangupWithoutLog =
  withSystemTempDirectory "mndz-hangup-nolog-" $ \tmp -> do
    probe <- startProbe tmp "" False
    hangUpTwice probe
    code <- waitExit probe
    assertEq "ends through UserInterrupt" (ExitFailure 130) code
    (rest, _) <- probeOutput probe
    assertEq "output after the hangup is discarded" "" rest

testHangupIgnored :: IO ()
testHangupIgnored =
  withSystemTempDirectory "mndz-hangup-nohup-" $ \tmp -> do
    let logPath = tmp </> "hangup.log"
    probe <- startProbe tmp logPath True
    signal probe (signalProcess sigHUP . fromIntegral)
    threadDelay 300_000
    running <- getProcessExitCode (prHandle probe)
    assertEq "still running after the hangup" Nothing running
    logged <- doesFileExist logPath
    assertTrue "no hangup log" (not logged)
    signal probe (signalProcess sigTERM . fromIntegral)
    code <- waitExit probe
    assertEq "SIGTERM still interrupts" (ExitFailure 130) code
    (rest, _) <- probeOutput probe
    assertTrue "output stayed on stdout" ("interrupted" `elem` lines rest)

-- | The @interrupt@ events of the probe's @run.jsonl@: signal and count.
interrupts :: FilePath -> IO [(Value, Value)]
interrupts tmp = do
  events <- readEvents (tmp </> "run.jsonl")
  pure [(fromMaybe Null (field "signal" e), fromMaybe Null (field "count" e)) | e <- events, evKind e == "interrupt"]

-- | The probe's last @run.jsonl@ line.
lastEvent :: FilePath -> IO Event
lastEvent tmp =
  readEvents (tmp </> "run.jsonl") >>= \case
    [] -> assertFailure "run.jsonl is empty"
    events -> pure (last events)

testTwoInterrupts :: IO ()
testTwoInterrupts =
  withSystemTempDirectory "mndz-stop-int-" $ \tmp -> do
    probe <- startProbe tmp "" False
    signal probe (signalProcess sigINT . fromIntegral)
    threadDelay 100_000
    signal probe (signalProcess sigINT . fromIntegral)
    code <- waitExit probe
    assertEq "ends through UserInterrupt" (ExitFailure 130) code
    (out, err) <- probeOutput probe
    assertTrue "cleanup ran to its end" ("cleanup finished" `elem` lines out)
    assertTrue "the cleanup's child ran" ("child after hangup" `elem` lines out)
    assertEq "one notice per press" [T.unpack (stopNotice SigInt 1), T.unpack (stopNotice SigInt 2)] (lines err)
    recorded <- interrupts tmp
    assertEq "two presses recorded in order" [(String "INT", Number 1), (String "INT", Number 2)] recorded
    end <- lastEvent tmp
    assertEq "footer" (String "run_end") (fromMaybe Null (field "ev" end))
    assertEq "cleanup skipped" (Just (String "skipped-cleanup")) (field "shutdown" end)

testHangupThenTerm :: IO ()
testHangupThenTerm =
  withSystemTempDirectory "mndz-stop-hup-" $ \tmp -> do
    let logPath = tmp </> "hangup.log"
    probe <- startProbe tmp logPath False
    signal probe (signalProcess sigHUP . fromIntegral)
    threadDelay 100_000
    signal probe (signalProcess sigTERM . fromIntegral)
    code <- waitExit probe
    assertEq "ends through UserInterrupt" (ExitFailure 130) code
    _ <- probeOutput probe
    logged <- readFile logPath
    assertTrue "the hangup's notice is logged" (T.unpack (stopNotice SigHup 1) `elem` lines logged)
    assertTrue "the SIGTERM's notice is logged" (T.unpack (stopNotice SigTerm 2) `elem` lines logged)
    assertTrue "cleanup ran to its end" ("cleanup finished" `elem` lines logged)
    recorded <- interrupts tmp
    assertEq "HUP then TERM" [(String "HUP", Number 1), (String "TERM", Number 2)] recorded

testThirdPressStuck :: IO ()
testThirdPressStuck =
  withSystemTempDirectory "mndz-stop-third-" $ \tmp -> do
    probe <- startProbeIn "stuck" tmp "" False
    signal probe (signalProcess sigINT . fromIntegral)
    threadDelay 100_000
    signal probe (signalProcess sigINT . fromIntegral)
    threadDelay 100_000
    running <- getProcessExitCode (prHandle probe)
    assertEq "still waiting after two presses" Nothing running
    signal probe (signalProcess sigINT . fromIntegral)
    done <- race (threadDelay 1_000_000) (waitForProcess (prHandle probe))
    case done of
      Left () -> do
        terminateProcess (prHandle probe)
        assertFailure "the third press did not end the probe within 1 s"
      Right code -> assertEq "exit status 130" (ExitFailure 130) code
    (_, err) <- probeOutput probe
    assertEq "three notices" (map (T.unpack . stopNotice SigInt) [1, 2, 3]) (lines err)
    end <- lastEvent tmp
    assertEq "footer is last" (String "run_end") (fromMaybe Null (field "ev" end))
    assertEq "exit status" (Just (Number 130)) (field "exit_status" end)
    assertEq "outcome" (Just (String "interrupted")) (field "outcome" end)
    assertEq "abandoned" (Just (String "abandoned")) (field "shutdown" end)

testSigintRestored :: IO ()
testSigintRestored =
  withSystemTempDirectory "mndz-stop-restore-" $ \tmp -> do
    probe <- startProbeIn "restore" tmp "" False
    signal probe (signalProcess sigINT . fromIntegral)
    code <- waitExit probe
    assertEq "GHC's interrupt reached the main thread" (ExitFailure 131) code
    (out, err) <- probeOutput probe
    assertTrue "default interrupt" ("default interrupt" `elem` lines out)
    assertEq "no stop notice" "" err

-- | A handle whose writes fail, as stderr's do after a hangup.
testFailedLogWriteDropped :: IO ()
testFailedLogWriteDropped =
  withSystemTempDirectory "mndz-hangup-log-" $ \tmp -> do
    h <- openFile (tmp </> "closed") WriteMode
    hClose h
    unguarded <- try @IOException (unLogAction (logTextHandle h) "lost line")
    assertTrue "an unguarded write to it fails" (isLeft unguarded)
    guarded <- try @IOException (unLogAction (dropFailedWrites (logTextHandle h)) "lost line")
    assertEq "the logger drops the line" (Right ()) guarded
    direct <- try @IOException (hPutLineQuiet h "lost line")
    assertEq "a direct line is dropped too" (Right ()) direct
