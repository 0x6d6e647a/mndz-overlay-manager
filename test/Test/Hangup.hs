{-# LANGUAGE OverloadedStrings #-}

-- | Terminal hangup during @update@'s mutate phase ('termAsInterrupt').
module Test.Hangup (takeHangupProbe, tests) where

import Colog (LogAction (..), logTextHandle)
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race)
import Control.Exception (AsyncException (..), IOException, finally, try)
import Control.Monad (forever)
import Data.Either (isLeft)
import Logging.Bootstrap (dropFailedWrites, hPutLineQuiet)
import System.Directory (doesFileExist)
import System.Environment (getEnvironment, getExecutablePath, lookupEnv, unsetEnv)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath ((</>))
import System.IO (BufferMode (LineBuffering), Handle, IOMode (WriteMode), hClose, hFlush, hGetContents', hGetLine, hSetBuffering, openFile, stdout)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Signals (sigHUP, sigTERM, signalProcess)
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
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Spine (statusIgnoresHangup, termAsInterrupt)

tests :: TestTree
tests =
  testGroup
    "Hangup"
    [ testCase "SigIgn bit 0 means SIGHUP is ignored" testStatusIgnoresHangup,
      testCase "Hangup holds like an interrupt and logs cleanup" testHangupLogsCleanup,
      testCase "Hangup without a log discards output" testHangupWithoutLog,
      testCase "Hangup ignored at spawn keeps running" testHangupIgnored,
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

-- | When 'hangupProbeEnv' is set, run 'termAsInterrupt' over a wait whose
-- cleanup is slow and writes output, from this process and from a child,
-- and skip tasty. Exits 130 when interrupted.
takeHangupProbe :: IO Bool
takeHangupProbe =
  lookupEnv hangupProbeEnv >>= \case
    Nothing -> pure False
    Just value -> do
      unsetEnv hangupProbeEnv
      hSetBuffering stdout LineBuffering
      let hangupLog = if null value then Nothing else Just value
          hook = mapM_ (\path -> appendFile (path <> ".hook") "hook ran\n") hangupLog
          wait :: IO ()
          wait = do
            putStrLn "ready"
            hFlush stdout
            forever (threadDelay 1_000_000)
          cleanup = do
            -- Long enough for the test's second SIGHUP to land in here.
            threadDelay 400_000
            putStrLn "cleanup finished"
            hFlush stdout
            callProcess "sh" ["-c", "echo child after hangup"]
      ended <- try (termAsInterrupt hangupLog hook (wait `finally` cleanup))
      case ended of
        Left UserInterrupt -> do
          putStrLn "interrupted"
          hFlush stdout
          exitWith (ExitFailure 130)
        _ -> exitWith (ExitFailure 2)

data Probe = Probe
  { prHandle :: ProcessHandle,
    prOut :: Handle,
    prPid :: Int
  }

-- | Start the probe and wait for its ready line. With @ignoreHup@ the probe
-- starts with SIGHUP ignored, as under @nohup@.
startProbe :: FilePath -> String -> Bool -> IO Probe
startProbe tmp value ignoreHup = do
  exe <- getExecutablePath
  env0 <- getEnvironment
  let env1 =
        (hangupProbeEnv, value)
          -- A private tix path so this child does not rewrite the suite's .tix.
          : ("HPCTIXFILE", tmp </> "probe.tix")
          : filter (\(k, _) -> k /= hangupProbeEnv && k /= "HPCTIXFILE") env0
      cp
        | ignoreHup = proc "sh" ["-c", "trap '' HUP; exec \"$0\"", exe]
        | otherwise = proc exe []
  started <-
    createProcess
      cp {env = Just env1, std_in = NoStream, std_out = CreatePipe, std_err = NoStream}
  case started of
    (_, Just out, _, ph) -> do
      ready <- race (threadDelay 30_000_000) (try @IOException (hGetLine out))
      mPid <- getPid ph
      case (ready, mPid) of
        (Right (Right "ready"), Just pid) -> pure (Probe ph out (fromIntegral pid))
        _ -> do
          terminateProcess ph
          _ <- waitForProcess ph
          assertFailure ("hangup probe did not become ready: " <> show ready)
    _ -> assertFailure "hangup probe did not return a stdout pipe"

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
    rest <- hGetContents' (prOut probe)
    hClose (prOut probe)
    assertEq "nothing reaches the old stdout after the hangup" "" rest
    logged <- readFile logPath
    assertTrue "cleanup line is logged" ("cleanup finished" `elem` lines logged)
    assertTrue "a child started after the hangup logs there too" ("child after hangup" `elem` lines logged)
    assertTrue "the interrupt reached the caller" ("interrupted" `elem` lines logged)
    hookRan <- readFile (logPath <> ".hook")
    assertEq "hook ran once" "hook ran\n" hookRan

testHangupWithoutLog :: IO ()
testHangupWithoutLog =
  withSystemTempDirectory "mndz-hangup-nolog-" $ \tmp -> do
    probe <- startProbe tmp "" False
    hangUpTwice probe
    code <- waitExit probe
    assertEq "ends through UserInterrupt" (ExitFailure 130) code
    rest <- hGetContents' (prOut probe)
    hClose (prOut probe)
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
    rest <- hGetContents' (prOut probe)
    hClose (prOut probe)
    assertTrue "output stayed on stdout" ("interrupted" `elem` lines rest)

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
