{-# LANGUAGE OverloadedStrings #-}

-- | Owner identity of Docker items: the @\/proc@ parser, the liveness
-- verdict, and the check against real processes.
module Test.Owner (tests, withForeignProcess, goneOwner, sampleLabelFlags) where

import Control.Concurrent (threadDelay)
import Control.Monad (forM_, void)
import Data.ByteString (ByteString)
import Data.Maybe (isJust)
import Process.Owner
import System.Directory (findExecutable)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Signals (sigKILL, signalProcess)
import System.Process (ProcessHandle, callProcess, getPid, proc, waitForProcess, withCreateProcess)
import Test.Assert (assertEq, assertTrue)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)

tests :: TestTree
tests =
  testGroup
    "Owner"
    [ testCase "stat parser counts fields from the last parenthesis" testParse,
      testCase "verdict for every combination of label and process" testVerdicts,
      testCase "labels: start time left out when unknown" testLabels,
      testCase "labels read back as the owner" testLabelsReadBack,
      testCase "the running process is alive and is itself" testSelf,
      testCase "a process from another path: alive, reused, exited, reaped" testRealProcess
    ]

statLine :: ByteString -> ByteString
statLine name = "4242 (" <> name <> ") S 1 4242 4242 0 -1 4194560 100 0 0 0 5 6 0 0 20 0 3 0 987654321 1000000 250 18446744073709551615 1 1 0\n"

testParse :: IO ()
testParse = do
  forM_ ["sleep", "tmux: server", "a) R 1 (b", ")", "mndz overlay (x)"] $ \name ->
    assertEq (show name) (Just ('S', 987654321)) (parseProcessStat (statLine name))
  forM_ ["", "4242", "4242 (sleep) S 1 2", "no parenthesis S 1 4242 4242 0 -1 4194560 100 0 0 0 5 6 0 0 20 0 3 0 987654321"] $ \body ->
    assertEq (show body) Nothing (parseProcessStat body)

testVerdicts :: IO ()
testVerdicts = do
  let recorded = Just (Owner 7 (Just 100))
      absent = Just (Owner 7 Nothing)
      check label owner state expected = assertEq label expected (judgeOwner owner state)
  check "same start" recorded (ProcessFound 'S' 100) OwnerAlive
  check "different start" recorded (ProcessFound 'S' 101) OwnerPidReused
  check "no start recorded, exists" absent (ProcessFound 'R' 100) OwnerUnverified
  forM_ [("recorded", recorded), ("absent", absent)] $ \(label, owner) -> do
    check (label <> ", missing") owner ProcessMissing OwnerGone
    check (label <> ", zombie") owner (ProcessFound 'Z' 100) OwnerGone
    check (label <> ", dead") owner (ProcessFound 'X' 100) OwnerGone
    check (label <> ", unreadable") owner ProcessUnreadable OwnerAlive
  forM_ [ProcessMissing, ProcessUnreadable, ProcessFound 'S' 100] $ \state ->
    check "no usable pid" Nothing state OwnerUnrecorded
  assertEq "kept" [True, True, False, False, False] (map ownerAlive verdicts)
  assertEq "causes" ["alive", "unverified", "owner-gone", "pid-reused", "no-owner"] (map verdictText verdicts)
  where
    verdicts = [OwnerAlive, OwnerUnverified, OwnerGone, OwnerPidReused, OwnerUnrecorded]

-- | The label arguments every container of @Owner 4242 (Just 100)@ carries.
sampleLabelFlags :: String -> [String]
sampleLabelFlags runId =
  [ "--label",
    "mndz.overlay-manager=1",
    "--label",
    "mndz.overlay-manager.run=" <> runId,
    "--label",
    "mndz.overlay-manager.pid=4242",
    "--label",
    "mndz.overlay-manager.start=100"
  ]

testLabels :: IO ()
testLabels = do
  let common = ["mndz.overlay-manager=1", "mndz.overlay-manager.run=r1", "mndz.overlay-manager.pid=4242"]
  assertEq "known start" (common <> ["mndz.overlay-manager.start=100"]) (ownerLabels "r1" (Owner 4242 (Just 100)))
  assertEq "unknown start" common (ownerLabels "r1" (Owner 4242 Nothing))
  assertEq "as container arguments" (sampleLabelFlags "r1") (labelFlags "r1" (Owner 4242 (Just 100)))

testLabelsReadBack :: IO ()
testLabelsReadBack = do
  assertEq "both" (Just (Owner 4242 (Just 100))) (ownerFromLabels "4242" "100")
  assertEq "no start" (Just (Owner 4242 Nothing)) (ownerFromLabels "4242" "")
  assertEq "unusable start" (Just (Owner 4242 Nothing)) (ownerFromLabels "4242" "soon")
  forM_ ["", "0", "-1", "x", "99999999999999999999999"] $ \pid ->
    assertEq ("unusable pid " <> show pid) Nothing (ownerFromLabels pid "100")

testSelf :: IO ()
testSelf = do
  self <- currentOwner
  assertTrue "start time known" (isJust (ownerStart self))
  assertEq "alive" OwnerAlive =<< ownerVerdict (Just self)
  assertEq "stable" self =<< currentOwner

testRealProcess :: IO ()
testRealProcess =
  withForeignProcess $ \child owner -> do
    let pid = ownerPid owner
        unlabelled = owner {ownerStart = Nothing}
        verdict = ownerVerdict . Just
    assertEq "alive with its start time" OwnerAlive =<< verdict owner
    assertEq "unverified without one" OwnerUnverified =<< verdict unlabelled
    assertEq "another start time" OwnerPidReused =<< verdict owner {ownerStart = succ <$> ownerStart owner}
    signalProcess sigKILL (fromIntegral pid)
    awaitZombie pid (100 :: Int)
    assertEq "exited, not reaped" OwnerGone =<< verdict owner
    assertEq "exited, not reaped, no start time" OwnerGone =<< verdict unlabelled
    void (waitForProcess child)
    assertEq "reaped" OwnerGone =<< verdict owner
    assertEq "reaped, no start time" OwnerGone =<< verdict unlabelled
  where
    awaitZombie pid n =
      readProcessState pid >>= \case
        ProcessFound 'Z' _ -> pure ()
        other
          | n <= 0 -> assertFailure ("child did not become a zombie: " <> show other)
          | otherwise -> threadDelay 20000 >> awaitZombie pid (n - 1)

-- | No process has this id: it is above the kernel's largest.
goneOwner :: Owner
goneOwner = Owner 99999999 (Just 5)

-- | A live process other than this one, started from a program at another
-- path, and its identity.
withForeignProcess :: (ProcessHandle -> Owner -> IO a) -> IO a
withForeignProcess act =
  withSystemTempDirectory "mndz-owner-" $ \tmp -> do
    sleep <- findExecutable "sleep" >>= maybe (assertFailure "no sleep on PATH") pure
    let copy = tmp </> "sleep"
    -- A copy made by this process can fail to start with "Text file busy": a
    -- fork in another test thread inherits the open file.
    callProcess "cp" [sleep, copy]
    withCreateProcess (proc copy ["60"]) $ \_ _ _ child -> do
      pid <- getPid child >>= maybe (assertFailure "child has no pid") (pure . fromIntegral)
      readProcessState pid >>= \case
        ProcessFound _ start -> act child (Owner pid (Just start))
        other -> assertFailure ("child state unreadable: " <> show other)
