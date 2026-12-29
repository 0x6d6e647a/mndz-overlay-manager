{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Integration coverage for the smoke pipeline over fakes: result lines,
-- summary, exit decision, lock release, logs, and worktree state.
module Test.SmokeRun (tests) where

import CLI.Jobs (directSmokeSetup)
import CLI.Parser (ColorMode (ColorOff))
import CLI.Progress (MultiHandle (..), MultiState (..), mhStatus, mkProgressConfig, multiHandle, pcHandle, renderMulti, withSmokeProgress)
import Colog (LogAction (..))
import Config.Types (CacheMaxSize (..))
import Control.Concurrent (forkIO, throwTo)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, takeMVar, tryPutMVar)
import Control.Exception (AsyncException (..), SomeException, try)
import Control.Monad (forM_, void, when)
import Data.Aeson ((.=))
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (addUTCTime, getCurrentTime)
import Logging.Bootstrap (mkLogHold)
import Metrics.Core (Metrics (..), Outcome (..), noopMetrics)
import Metrics.Recorder (RunEnd (..), classifyRunEnd)
import Overlay.Types (Ebuild (..))
import Overlay.Version (parseEbuildVersion)
import Process.Owner (Owner (..))
import Smoke.Check (SmokeDef, prefixUnsupported)
import Smoke.CompileCache (CacheReport (..), CacheUse (..), HelperCfg (..), PrepareCfg (..), PrepareResult (..), TrimCheck (..), prepareCompileCache)
import Smoke.CompileCache qualified as CC
import Smoke.Container (FailStage (..), RunOutcome (..), RunResult (..), runLogDir, runOutcomeSpan)
import Smoke.Definitions (lookupSmokeDef, smokeDefinitions)
import Smoke.Plan (HostCeilings (..), LaneRuntime (..), PackageInput (..), PlannedItem (..), RunLanguages (..), RuntimeCap (..), SmokeRun (..), expandTypes, planSmokeRuns)
import Smoke.Run
  ( ItemOutcome (..),
    SmokeOps (..),
    SmokeProgress (..),
    SmokeSummary (..),
    keptRunLogs,
    missingDefinitions,
    noopSmokeProgress,
    pruneRunLogs,
    reportSmokeSummary,
    resultLine,
    runItem,
    runSmoke,
    smokeFailureReason,
    summaryLines,
    uncommittedPackages,
    withSmokeSession,
  )
import Smoke.Type (SmokeType (..), smokeTypeLabel)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist, listDirectory, setModificationTime)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO (IOMode (..), withFile)
import System.IO.Temp (withSystemTempDirectory)
import System.Process (callProcess)
import System.Timeout (timeout)
import Test.Assert (assertEq, assertTrue)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.FileLock (LockMode (..), acquireFileLock, releaseFileLock)
import Update.Process (ProcessResult (..), productionCommandRunner)
import Update.Runtime.Ceilings (KeywordTier (..))
import Update.Types (EcosystemSpec (..), PackageKey (..), UpdateTechnique (..), mkPackageKey)

tests :: TestTree
tests =
  testGroup
    "SmokeRun"
    [ testCase "mixed results: lines, summary, failure exit, continuation" testMixed,
      testCase "two lanes, two types: native before prefix per lane" testTwoTypesOrder,
      testCase "native failure does not suppress the prefix run" testNativeFailureKeepsPrefix,
      testCase "skips and planning failures repeat per type" testSkipsPerType,
      testCase "result line labels the smoke type" testLabels,
      testCase "languages-off run is labeled and keeps its own log" testLanguagesOff,
      testCase "prefix-unsupported skips without a container" testPrefixUnsupported,
      testCase "parallel packages preserve per-package PV and lane order" testParallelPackages,
      testCase "tree lock is released before the first run" testLockRelease,
      testCase "cross-type cache cleanup and prefix fallback" testSharing,
      testCase "advice after failed smoke summary with and without progress" testSmokeAdvice,
      testCase "compile cache report is logged, stdout unchanged" testCacheReportLogged,
      testCase "probe failure stops before any run" testProbeFails,
      testCase "work begins once the session is open" testWorkStarted,
      testCase "a failed run's span carries its stage and reason" testRunOutcomeSpan,
      testCase "Ctrl-C while the compile cache is prepared stops the command" testInterruptedPrepare,
      testCase "one session runs two items through the executor" testSessionExecutor,
      testCase "missing definitions are named" testMissingDefinitions,
      testCase "eleventh earlier log directory is pruned" testPrune,
      testCase "modified, staged, and untracked files are reported" testUncommitted
    ]

eb :: Text -> Text -> Text -> Ebuild
eb cat pn ver = Ebuild cat pn ver ("/ov/" <> T.unpack cat <> "/" <> T.unpack pn <> "/" <> T.unpack pn <> "-" <> T.unpack ver <> ".ebuild")

-- | beads (two lanes), deno-bin (unlabeled), and kiro-cli-bin keyworded
-- for arm64 only (skipped on amd64).
items :: [PlannedItem]
items =
  planSmokeRuns
    "amd64"
    (Map.singleton RuntimeGo (HostCeilings [] (Just (parseEbuildVersion "1.26.11")) (Just (parseEbuildVersion "1.27.4"))))
    [ PackageInput (mkPackageKey "dev-util" "beads") (DepsAndAssets (Go Nothing)) [(eb "dev-util" "beads" "1.3.4", "BDEPEND=\">=dev-lang/go-1.26.5:=\"\nKEYWORDS=\"~amd64\"\n")],
      PackageInput (mkPackageKey "dev-lang" "deno-bin") GitMvAndManifest [(eb "dev-lang" "deno-bin" "2.9.8", "KEYWORDS=\"-* ~amd64\"\n")],
      PackageInput (mkPackageKey "dev-util" "kiro-cli-bin") GitMvAndManifest [(eb "dev-util" "kiro-cli-bin" "3.3.0", "KEYWORDS=\"-* ~arm64\"\n")]
    ]

data Trace = Trace
  { tEvents :: IORef [Text],
    tLines :: IORef [Text],
    tErrors :: IORef [Text]
  }

newTrace :: IO Trace
newTrace = Trace <$> newIORef [] <*> newIORef [] <*> newIORef []

note :: Trace -> Text -> IO ()
note t e = modifyIORef' (tEvents t) (++ [e])

fakeOps :: Trace -> (SmokeRun -> IO RunResult) -> SmokeOps
fakeOps t runOne =
  SmokeOps
    { soSweepContainers = note t "containers",
      soSweepSnapshots = note t "snapshots",
      soEnsureImage = \ty -> note t ("image " <> smokeTypeLabel ty) >> pure (Right ()),
      soWithSnapshot = \_ k -> do
        note t "snapshot"
        r <- k
        note t "snapshot removed"
        pure (Right r),
      soReleaseTree = note t "release",
      soProbe = \ty -> note t ("probe " <> smokeTypeLabel ty) >> pure (Right ()),
      soPrepareCache = \_ -> note t "compile cache" >> pure CacheOff,
      soRun = \_ _ ty run _ _ -> do
        note t ("run " <> ebuildVersion (srEbuild run) <> runSuffix ty)
        (`RunOutcome` Nothing) <$> runOne run,
      soEmit = \l -> modifyIORef' (tLines t) (++ [l]),
      soLogFailure = \e -> modifyIORef' (tErrors t) (++ [e]),
      soLogWarning = \e -> modifyIORef' (tErrors t) (++ ["warning: " <> e]),
      soFinishCache = pure (),
      soLogInfo = \e -> modifyIORef' (tErrors t) (++ ["info: " <> e])
    }

-- | Native runs keep the bare event; prefix runs are marked.
runSuffix :: SmokeType -> Text
runSuffix = \case
  Native -> ""
  Prefix -> " prefix"

defFor :: PackageKey -> SmokeDef
defFor k = case lookupSmokeDef k of
  Just d -> d
  Nothing -> error "fixture key without definition"

testMixed :: IO ()
testMixed = withSystemTempDirectory "om-smoke-mixed" $ \tmp -> do
  t <- newTrace
  let runOne run = pure $ case (ebuildPackage (srEbuild run), srCap run) of
        ("beads", Just _) | "1.3.4" == ebuildVersion (srEbuild run), isPlain run -> RunFail FailBuild "Fetch failed" "/logs/beads/build.log"
        _ -> RunPass
      isPlain run = fmap capTier (srCap run) == Just Plain
  got <- runSmoke noopMetrics 1 [Native] (fakeOps t runOne) noopSmokeProgress defFor (tmp </> "r1") items
  outLines <- readIORef (tLines t)
  assertEq
    "lines"
    [ "dev-lang/deno-bin-2.9.8 [native]: pass",
      "dev-util/beads-1.3.4 [native] (dev-lang/go amd64): fail: build",
      "dev-util/beads-1.3.4 [native] (dev-lang/go ~amd64): pass",
      "dev-util/kiro-cli-bin-3.3.0 [native]: skip: KEYWORDS has neither amd64 nor ~amd64"
    ]
    outLines
  assertEq "summary" (Right (SmokeSummary 2 ["dev-util/beads-1.3.4 [native] (dev-lang/go amd64)"] 1)) got
  errs <- readIORef (tErrors t)
  assertTrue "failure names its log" (any ("/logs/beads/build.log" `T.isInfixOf`) errs)
  case got of
    Right s -> do
      assertTrue "exit 1 when any failure" (isJust (smokeFailureReason s))
      let ls = summaryLines s "/logs/r1" [PackageKey "dev-util/hk"]
      assertTrue "counts" (any ("2 passed, 1 failed, 1 skipped" `T.isInfixOf`) ls)
      assertTrue "log dir" (any ("/logs/r1" `T.isInfixOf`) ls)
      assertTrue "uncommitted" ("dev-util/hk was tested with uncommitted changes" `elem` ls)
    Left err -> assertFailure (T.unpack err)

testParallelPackages :: IO ()
testParallelPackages = withSystemTempDirectory "om-smoke-parallel" $ \tmp -> do
  t <- newTrace
  denoStarted <- newEmptyMVar
  beadsFinished <- newEmptyMVar
  beadsOrder <- newIORef []
  progressState <- newIORef (MultiState "Smoke items" 6 0 Map.empty Map.empty Map.empty Nothing Nothing)
  overlap <- newIORef ""
  let handle = multiHandle progressState
      frame = renderMulti ColorOff Nothing 0 fst <$> readIORef progressState
      progress =
        SmokeProgress
          { smokeStarted = mhStart handle,
            smokeStage = mhStatus handle,
            smokeFinished = \key -> \case
              Passed -> mhSuccess handle key
              Skipped reason -> mhSkip handle key reason
              Failed _ reason _ -> mhFail handle key reason
          }
  let body = "BDEPEND=\">=dev-lang/go-1.26.5:=\"\nKEYWORDS=\"~amd64\"\n"
      beads =
        PackageInput
          (mkPackageKey "dev-util" "beads")
          (DepsAndAssets (Go Nothing))
          [(eb "dev-util" "beads" pv, body) | pv <- ["1.3.5", "1.3.4"]]
      deno =
        PackageInput
          (mkPackageKey "dev-lang" "deno-bin")
          GitMvAndManifest
          [(eb "dev-lang" "deno-bin" "2.9.8", "KEYWORDS=\"~amd64\"\n")]
      ceilings = Map.singleton RuntimeGo (HostCeilings [] (Just (parseEbuildVersion "1.26.11")) (Just (parseEbuildVersion "1.27.4")))
      ops =
        (fakeOps t (const (pure RunPass)))
          { soRun = \stage _ _ run _ logDir -> do
              createDirectoryIfMissing True logDir
              let logFile = logDir </> "build.log"
                  pv = ebuildVersion (srEbuild run)
                  lane = capTier <$> srCap run
              TIO.writeFile logFile pv
              result <-
                if ebuildPackage (srEbuild run) == "deno-bin"
                  then stage "installing dependencies" >> putMVar denoStarted () >> readMVar beadsFinished >> pure RunPass
                  else do
                    readMVar denoStarted
                    stage "building"
                    when ((pv, lane) == ("1.3.4", Just Plain)) (frame >>= writeIORef overlap)
                    atomicModifyIORef' beadsOrder (\order -> (order <> [(pv, lane)], ()))
                    if (pv, lane) == ("1.3.5", Just Tilde)
                      then pure (RunFail FailBuild "fixture failure" logFile)
                      else pure RunPass
              pure (RunOutcome result Nothing),
            soEmit = \line -> do
              atomicModifyIORef' (tLines t) (\lines_ -> (line : lines_, ()))
              when ("beads-1.3.5" `T.isInfixOf` line && ": fail:" `T.isInfixOf` line) (putMVar beadsFinished ())
          }
      planned =
        planSmokeRuns "amd64" ceilings [deno, beads]
          <> [ PlannedSkip (eb "dev-util" "skip" "1") "full skip reason",
               PlannedFail (eb "dev-util" "fail" "1") "full plan failure reason"
             ]
  result <- timeout 5000000 (runSmoke noopMetrics 2 [Native] ops progress defFor tmp planned)
  assertEq "both packages ran concurrently" (Just (Right (SmokeSummary 3 ["dev-util/beads-1.3.5 [native] (dev-lang/go ~amd64)", "dev-util/fail-1 [native]"] 1))) result
  active <- T.pack <$> readIORef overlap
  assertTrue "second item has its own stage and lane" ("beads-1.3.4 [native] (dev-lang/go amd64)  building" `T.isInfixOf` active)
  -- The group aligns its key column, so the shorter key is padded before its stage.
  assertTrue "first item still shows its stage" (any (\row -> "deno-bin-2.9.8 [native]" `T.isInfixOf` row && " installing dependencies" `T.isInfixOf` row) (T.lines active))
  finished <- T.pack <$> frame
  assertTrue "every terminal item counted once" ("Smoke items 6/6" `T.isInfixOf` finished)
  assertTrue "planned skip retained" ("full skip reason" `T.isInfixOf` finished)
  assertTrue "planned fail retained" ("full plan failure reason" `T.isInfixOf` finished)
  emitted <- reverse <$> readIORef (tLines t)
  assertTrue
    "beads results precede the first item in the plan"
    ( case filter (\line -> "beads-" `T.isInfixOf` line || "deno-bin-" `T.isInfixOf` line) emitted of
        first : _ -> "beads-1.3.4" `T.isInfixOf` first
        [] -> False
    )
  assertEq
    "PV and lane order"
    [("1.3.4", Just Plain), ("1.3.5", Just Plain), ("1.3.5", Just Tilde)]
    =<< readIORef beadsOrder
  errors <- readIORef (tErrors t)
  assertTrue
    "failed run is attributed to the later PV and its log"
    (any (\err -> "beads-1.3.5" `T.isInfixOf` err && "build.log" `T.isInfixOf` err) errors)
  forM_ [run | PlannedRun run <- planned] $ \run ->
    assertTrue "each run has its own log" =<< doesFileExist (runLogDir tmp Native run </> "build.log")

testCacheReportLogged :: IO ()
testCacheReportLogged = withSystemTempDirectory "om-smoke-report" $ \tmp -> do
  t <- newTrace
  used <- newIORef []
  let report run = case srCap run of
        Just cap | capTier cap == Plain -> CacheReport 3 4 7 1 Map.empty 12 (Just ("go1.27.3", TrimFail)) Nothing False True
        _ -> CacheReport 0 1 0 0 Map.empty 0 Nothing Nothing False True
      ops =
        (fakeOps t (\_ -> pure RunPass))
          { soPrepareCache = \_ -> pure (CacheOn 1024),
            soRun = \_ cache _ run _ _ -> do
              modifyIORef' used (++ [cache])
              pure (RunOutcome RunPass (Just (report run)))
          }
  _ <- runSmoke noopMetrics 1 [Native] ops noopSmokeProgress defFor (tmp </> "r1") items
  outLines <- readIORef (tLines t)
  assertEq
    "stdout result lines unchanged"
    [ "dev-lang/deno-bin-2.9.8 [native]: pass",
      "dev-util/beads-1.3.4 [native] (dev-lang/go amd64): pass",
      "dev-util/beads-1.3.4 [native] (dev-lang/go ~amd64): pass",
      "dev-util/kiro-cli-bin-3.3.0 [native]: skip: KEYWORDS has neither amd64 nor ~amd64"
    ]
    outLines
  logs <- readIORef (tErrors t)
  assertTrue
    "report names atom and lane"
    ( "info: dev-util/beads-1.3.4 [native] (dev-lang/go amd64): compile cache: ccache 3 hits, 4 misses; rust 7/1; go cache +12 entries; go trim check fail (go1.27.3)"
        `elem` logs
    )
  assertEq "one report per run" 3 (length (filter ("info: " `T.isPrefixOf`) logs))
  assertTrue "failed trim check warns" (any (\l -> "warning: " `T.isPrefixOf` l && "go1.27.3" `T.isInfixOf` l) logs)
  seen <- readIORef used
  assertEq "every run gets the prepared cache" (replicate 3 (CacheOn 1024)) seen

testLockRelease :: IO ()
testLockRelease =
  withSystemTempDirectory "om-smoke-lock" $ \tmp -> do
    let lockPath = tmp </> "gentoo.lock"
    shared <- acquireFileLock SharedLock lockPath
    t <- newTrace
    exclusiveSeen <- newIORef []
    let ops =
          (fakeOps t (\_ -> pure RunPass))
            { soReleaseTree = note t "release" >> releaseFileLock shared,
              soRun = \_ _ _ run _ _ -> do
                note t ("run " <> ebuildVersion (srEbuild run))
                -- Blocking with a limit: a process forked by a parallel test
                -- holds the released lock's description until it execs.
                ex <- timeout 5000000 (acquireFileLock ExclusiveLock lockPath)
                modifyIORef' exclusiveSeen (++ [isJust ex])
                mapM_ releaseFileLock ex
                pure (RunOutcome RunPass Nothing)
            }
    _ <- runSmoke noopMetrics 1 [Native] ops noopSmokeProgress defFor (tmp </> "logs") items
    events <- readIORef (tEvents t)
    assertEq
      "order"
      ["containers", "snapshots", "image native", "snapshot", "release", "probe native", "compile cache", "run 2.9.8", "run 1.3.4", "run 1.3.4", "snapshot removed"]
      events
    seen <- readIORef exclusiveSeen
    assertTrue "a second resolver can take the exclusive lock during runs" (not (null seen) && and seen)

testProbeFails :: IO ()
testProbeFails = do
  t <- newTrace
  let ops = (fakeOps t (\_ -> pure RunPass)) {soProbe = \_ -> pure (Left "sandboxes cannot be enforced")}
  got <- runSmoke noopMetrics 1 [Native] ops noopSmokeProgress defFor "/logs/r1" items
  assertEq "hard failure" (Left "sandboxes cannot be enforced") got
  events <- readIORef (tEvents t)
  assertTrue "no run" (not (any ("run " `T.isPrefixOf`) events))
  assertTrue "snapshot still removed" ("snapshot removed" `elem` events)

testWorkStarted :: IO ()
testWorkStarted = withSystemTempDirectory "om-smoke-work" $ \tmp -> do
  let begin change = do
        t <- newTrace
        let ops = change (fakeOps t (\_ -> pure RunPass))
        _ <- runSmoke noopMetrics {mWorkStarted = note t "work"} 1 [Native] ops noopSmokeProgress defFor tmp items
        readIORef (tEvents t)
  events <- begin id
  assertEq "after the session opened, before the first run" ["compile cache", "work", "run 2.9.8"] (take 3 (dropWhile (/= "compile cache") events))
  assertEq "once" 1 (length (filter (== "work") events))
  noImage <- begin (\ops -> ops {soEnsureImage = \_ -> pure (Left "image build failed")})
  assertTrue "not when the image fails" ("work" `notElem` noImage)

testRunOutcomeSpan :: IO ()
testRunOutcomeSpan = do
  assertEq "pass" (OutcomeOk, []) (runOutcomeSpan (RunOutcome RunPass Nothing))
  assertEq
    "failure"
    (OutcomeFail, ["stage" .= ("check version" :: Text), "reason" .= ("exit 1" :: Text)])
    (runOutcomeSpan (RunOutcome (RunFail (FailCheck ["version"]) "exit 1" "/logs/check.log") Nothing))

-- | Ctrl-C (GHC's handler throws 'UserInterrupt' at the command's thread)
-- while the compile-cache helper runs: no warning, no run, and the command
-- ends as an interrupted run with status 130.
testInterruptedPrepare :: IO ()
testInterruptedPrepare = withSystemTempDirectory "om-smoke-interrupt" $ \tmp -> do
  t <- newTrace
  started <- newEmptyMVar
  never <- newEmptyMVar
  let prepare =
        PrepareCfg
          { pcRun = \_ -> void (tryPutMVar started ()) >> readMVar never,
            pcTypes = [Native],
            pcHelper = HelperCfg {hcImage = "smoke:local", hcPrefixUid = 1000, hcRunId = "r1", hcOwner = Owner 1 (Just 100)},
            pcLockPath = tmp </> "compile-cache.lock",
            pcNow = pure 0,
            pcMaxSize = CacheBytes 1024,
            pcInventory = ["dev-util/beads"],
            pcSelected = ["dev-util/beads"],
            pcReset = [],
            pcEnabled = True
          }
      ops =
        (fakeOps t (\_ -> pure RunPass))
          { soPrepareCache = \setup -> do
              r <- prepareCompileCache setup (const (pure ())) prepare
              mapM_ (soLogWarning (fakeOps t (\_ -> pure RunPass))) (prWarnings r)
              pure (prUse r)
          }
  result <- newEmptyMVar
  worker <- forkIO (try @SomeException (runSmoke noopMetrics 1 [Native] ops noopSmokeProgress defFor (tmp </> "r1") items) >>= putMVar result)
  takeMVar started
  throwTo worker UserInterrupt
  got <- timeout 2000000 (takeMVar result)
  case got of
    Nothing -> assertFailure "smoke did not stop within 2 s of Ctrl-C"
    Just (Right r) -> assertFailure ("expected the interrupt to propagate, got " <> show r)
    Just (Left e) -> assertEq "exit 130, interrupted" (RunEnd 130 "interrupted" Nothing) (classifyRunEnd True (Left e))
  events <- readIORef (tEvents t)
  assertTrue "no run started" (not (any ("run " `T.isPrefixOf`) events))
  errs <- readIORef (tErrors t)
  assertEq "no compile-cache warning" [] errs

testSessionExecutor :: IO ()
testSessionExecutor = withSystemTempDirectory "om-smoke-session" $ \tmp -> do
  t <- newTrace
  let runOne run
        | isJust (srCap run) = pure (RunFail FailBuild "Fetch failed" "/logs/beads/build.log")
        | otherwise = pure RunPass
      runs = [i | i@(PlannedRun _) <- items]
  got <- withSmokeSession directSmokeSetup [Native] (fakeOps t runOne) $ \cache -> do
    note t "session open"
    mapM (runItem (fakeOps t runOne) defFor tmp cache Native) (take 2 runs)
  assertEq
    "outcomes"
    (Right [Passed, Failed "build" "Fetch failed" (Just "/logs/beads/build.log")])
    got
  events <- readIORef (tEvents t)
  assertEq
    "one session around both runs"
    ["containers", "snapshots", "image native", "snapshot", "release", "probe native", "compile cache", "session open", "run 2.9.8", "run 1.3.4", "snapshot removed"]
    events
  outLines <- readIORef (tLines t)
  assertEq "the executor prints no result line" [] outLines

testMissingDefinitions :: IO ()
testMissingDefinitions = do
  let keys = [PackageKey "dev-util/crush", PackageKey "dev-util/newpkg", PackageKey "dev-util/other"]
  assertEq "named" [PackageKey "dev-util/newpkg", PackageKey "dev-util/other"] (missingDefinitions (`Map.lookup` smokeDefinitions) keys)

testPrune :: IO ()
testPrune =
  withSystemTempDirectory "om-smoke-logs" $ \root -> do
    now <- getCurrentTime
    let mk i = do
          let d = root </> ("run-" <> show (i :: Int))
          createDirectoryIfMissing True d
          setModificationTime d (addUTCTime (fromIntegral i) now)
    forM_ [1 .. 10] mk
    pruneRunLogs root
    mk 11
    pruneRunLogs root
    after1 <- sort <$> listDirectory root
    assertEq "ten earlier kept" keptRunLogs (length after1)
    assertTrue "oldest gone" ("run-1" `notElem` after1)
    mk 12
    pruneRunLogs root
    after2 <- listDirectory root
    assertTrue "next oldest gone" ("run-2" `notElem` after2)
    stillThere <- doesDirectoryExist (root </> "run-12")
    assertTrue "newest kept" stillThere

testUncommitted :: IO ()
testUncommitted =
  withSystemTempDirectory "om-smoke-git" $ \repo -> do
    let git args = callProcess "git" (["-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false"] <> args)
        write p body = do
          createDirectoryIfMissing True (repo </> takeDir p)
          TIO.writeFile (repo </> p) body
        takeDir = reverse . drop 1 . dropWhile (/= '/') . reverse
    git ["init", "-q"]
    forM_ ["dev-util/a", "dev-util/b", "dev-util/c", "dev-util/d"] $ \p -> write (p <> "/x.ebuild") "EAPI=8\n"
    git ["add", "."]
    git ["commit", "-q", "-m", "seed"]
    write "dev-util/a/x.ebuild" "EAPI=8\n# modified\n"
    write "dev-util/b/y.ebuild" "EAPI=8\n"
    git ["add", "dev-util/b/y.ebuild"]
    write "dev-util/c/files/new.patch" "x\n"
    got <- uncommittedPackages productionCommandRunner repo (map (PackageKey . ("dev-util/" <>)) ["a", "b", "c", "d"])
    assertEq "modified, staged, untracked" (map (PackageKey . ("dev-util/" <>)) ["a", "b", "c"]) got

-- | beads-1.3.4 serves two ceilings: four runs, each lane's native run
-- before its prefix run, both images and probes before the first run.
testTwoTypesOrder :: IO ()
testTwoTypesOrder = withSystemTempDirectory "om-smoke-types" $ \tmp -> do
  t <- newTrace
  let beadsOnly = [i | i <- items, case i of PlannedRun r -> ebuildPackage (srEbuild r) == "beads"; _ -> False]
  got <- timeout 5000000 $ runSmoke noopMetrics 1 [Native, Prefix] (fakeOps t (\_ -> pure RunPass)) noopSmokeProgress defFor tmp beadsOnly
  assertEq "summary" (Just (Right (SmokeSummary 4 [] 0))) got
  events <- readIORef (tEvents t)
  assertEq
    "order"
    ["containers", "snapshots", "image native", "image prefix", "snapshot", "release", "probe native", "probe prefix", "compile cache", "run 1.3.4", "run 1.3.4 prefix", "run 1.3.4", "run 1.3.4 prefix", "snapshot removed"]
    events
  outLines <- readIORef (tLines t)
  assertEq
    "lines"
    [ "dev-util/beads-1.3.4 [native] (dev-lang/go amd64): pass",
      "dev-util/beads-1.3.4 [prefix] (dev-lang/go amd64): pass",
      "dev-util/beads-1.3.4 [native] (dev-lang/go ~amd64): pass",
      "dev-util/beads-1.3.4 [prefix] (dev-lang/go ~amd64): pass"
    ]
    outLines
  assertEq
    "expansion pairs each item with both types"
    [(ty, i) | i <- beadsOnly, ty <- [Native, Prefix]]
    (expandTypes [Native, Prefix] beadsOnly)

testNativeFailureKeepsPrefix :: IO ()
testNativeFailureKeepsPrefix = withSystemTempDirectory "om-smoke-native-fail" $ \tmp -> do
  t <- newTrace
  let deno = [i | i@(PlannedRun r) <- items, ebuildPackage (srEbuild r) == "deno-bin"]
      ops =
        (fakeOps t (\_ -> pure RunPass))
          { soRun = \_ _ ty run _ _ -> do
              note t ("run " <> ebuildVersion (srEbuild run) <> runSuffix ty)
              pure . (`RunOutcome` Nothing) $ case ty of
                Native -> RunFail FailBuild "boom" "/logs/build.log"
                Prefix -> RunPass
          }
  got <- runSmoke noopMetrics 1 [Native, Prefix] ops noopSmokeProgress defFor tmp deno
  assertEq "one fail one pass" (Right (SmokeSummary 1 ["dev-lang/deno-bin-2.9.8 [native]"] 0)) got
  assertEq "the reason names the run and its type" (Right (Just "1 smoke run failed: dev-lang/deno-bin-2.9.8 [native]")) (smokeFailureReason <$> got)
  outLines <- readIORef (tLines t)
  assertEq
    "both lines"
    ["dev-lang/deno-bin-2.9.8 [native]: fail: build", "dev-lang/deno-bin-2.9.8 [prefix]: pass"]
    outLines

testSkipsPerType :: IO ()
testSkipsPerType = withSystemTempDirectory "om-smoke-skip-types" $ \tmp -> do
  t <- newTrace
  let planned = [PlannedSkip (eb "dev-util" "kiro-cli-bin" "3.3.0") "KEYWORDS has neither amd64 nor ~amd64", PlannedFail (eb "dev-util" "beads" "1.0.0") "no ceiling"]
  got <- runSmoke noopMetrics 1 [Native, Prefix] (fakeOps t (\_ -> pure RunPass)) noopSmokeProgress defFor tmp planned
  assertEq "summary" (Right (SmokeSummary 0 ["dev-util/beads-1.0.0 [native]", "dev-util/beads-1.0.0 [prefix]"] 2)) got
  assertEq "both named" (Right (Just "2 smoke runs failed: dev-util/beads-1.0.0 [native], dev-util/beads-1.0.0 [prefix]")) (smokeFailureReason <$> got)
  outLines <- readIORef (tLines t)
  assertEq
    "skip and plan failure per type"
    [ "dev-util/kiro-cli-bin-3.3.0 [native]: skip: KEYWORDS has neither amd64 nor ~amd64",
      "dev-util/kiro-cli-bin-3.3.0 [prefix]: skip: KEYWORDS has neither amd64 nor ~amd64",
      "dev-util/beads-1.0.0 [native]: fail: plan",
      "dev-util/beads-1.0.0 [prefix]: fail: plan"
    ]
    outLines

testLabels :: IO ()
testLabels = do
  let qlot = PlannedRun (SmokeRun (mkPackageKey "dev-lisp" "qlot") (eb "dev-lisp" "qlot" "1.8.4") (parseEbuildVersion "1.8.4") "amd64" Nothing Nothing LanguagesDefault)
  assertEq "failed check named" "dev-lisp/qlot-1.8.4 [prefix]: fail: check version" (resultLine Prefix qlot (Failed "check version" "x" Nothing))
  assertEq "single type label" "dev-lisp/qlot-1.8.4 [native]: pass" (resultLine Native qlot Passed)
  let off = \case
        PlannedRun run -> PlannedRun run {srLanguages = LanguagesOff}
        item -> item
  assertEq "languages off without a lane" "dev-lisp/qlot-1.8.4 [native] (languages off): pass" (resultLine Native (off qlot) Passed)
  let tilde = Just (RuntimeCap [] RuntimeRust Tilde (parseEbuildVersion "1.96.0"))
      cadcraft = PlannedRun (SmokeRun (mkPackageKey "media-gfx" "cadcraft") (eb "media-gfx" "cadcraft" "0.22.1") (parseEbuildVersion "0.22.1") "amd64" tilde Nothing LanguagesDefault)
  assertEq
    "languages off after the lane"
    "media-gfx/cadcraft-0.22.1 [native] (dev-lang/rust|rust-bin ~amd64) (languages off): fail: build"
    (resultLine Native (off cadcraft) (Failed "build" "x" Nothing))

-- | One ceiling and language flags: both native runs are performed before the
-- prefix run, a failed one does not stop the others, and each has its own log
-- directory.
testLanguagesOff :: IO ()
testLanguagesOff = withSystemTempDirectory "om-smoke-languages" $ \tmp -> do
  t <- newTrace
  dirs <- newIORef []
  let ceiling' = Just (parseEbuildVersion "1.27.4")
      planned =
        planSmokeRuns
          "amd64"
          (Map.singleton RuntimeGo (HostCeilings [] ceiling' ceiling'))
          [PackageInput (mkPackageKey "dev-util" "beads") (DepsAndAssets (Go Nothing)) [(eb "dev-util" "beads" "1.3.4", "CRAFT_LANGS=\"de\"\nKEYWORDS=\"~amd64\"\n")]]
      ops =
        (fakeOps t (\_ -> pure RunPass))
          { soRun = \_ _ _ run _ dir -> do
              modifyIORef' dirs (++ [dir])
              pure (RunOutcome (if srLanguages run == LanguagesOff then RunFail FailBuild "no catalog" (dir </> "build.log") else RunPass) Nothing)
          }
  got <- runSmoke noopMetrics 1 [Native, Prefix] ops noopSmokeProgress defFor tmp planned
  assertEq "one failure" (Right (SmokeSummary 2 ["dev-util/beads-1.3.4 [native] (dev-lang/go amd64) (languages off)"] 0)) got
  outLines <- readIORef (tLines t)
  assertEq
    "lines"
    [ "dev-util/beads-1.3.4 [native] (dev-lang/go amd64): pass",
      "dev-util/beads-1.3.4 [native] (dev-lang/go amd64) (languages off): fail: build",
      "dev-util/beads-1.3.4 [prefix] (dev-lang/go amd64): pass"
    ]
    outLines
  assertEq
    "log directories"
    (map (tmp </>) ["dev-util-beads-1.3.4-plain-native", "dev-util-beads-1.3.4-plain-languages-off-native", "dev-util-beads-1.3.4-plain-prefix"])
    =<< readIORef dirs

testPrefixUnsupported :: IO ()
testPrefixUnsupported = withSystemTempDirectory "om-smoke-unsupported" $ \tmp -> do
  t <- newTrace
  let deno = [i | i@(PlannedRun r) <- items, ebuildPackage (srEbuild r) == "deno-bin"]
      unsupported k = prefixUnsupported "hardcodes /opt" (defFor k)
  got <- runSmoke noopMetrics 1 [Native, Prefix] (fakeOps t (\_ -> pure RunPass)) noopSmokeProgress unsupported tmp deno
  assertEq "native pass, prefix skip" (Right (SmokeSummary 1 [] 1)) got
  assertEq "no failure, no reason" (Right Nothing) (smokeFailureReason <$> got)
  outLines <- readIORef (tLines t)
  assertEq
    "lines"
    ["dev-lang/deno-bin-2.9.8 [native]: pass", "dev-lang/deno-bin-2.9.8 [prefix]: skip: prefix unsupported: hardcodes /opt"]
    outLines
  events <- readIORef (tEvents t)
  assertEq "only the native run used a container" ["run 2.9.8"] (filter ("run " `T.isPrefixOf`) events)

testSmokeAdvice :: IO ()
testSmokeAdvice = forM_ [True, False] $ \enabled ->
  withSystemTempDirectory "om-smoke-advice" $ \tmp -> withFile (tmp </> "panel") WriteMode $ \h -> do
    t <- newTrace
    hold <- mkLogHold
    cfg <- mkProgressConfig enabled ColorOff hold (LogAction (const (pure ())))
    state <- CC.newCacheState
    let base = fakeOps t (const (pure (RunFail FailBuild "failure" "build.log")))
        runner _ = note t "helper" >> pure (ProcessResult ExitSuccess "pkg 1073741824 1000 dev-util/hk\nfs 64424509440 107374182400\n" "")
        prep = PrepareCfg runner [Native] (HelperCfg "image" 1000 "r" (Owner 1 Nothing)) (CC.compileCacheLockPath tmp) (pure 100000) (CacheBytes 0) ["dev-util/hk", "dev-util/beads", "dev-lang/deno-bin"] ["dev-util/beads", "dev-lang/deno-bin"] [] True
        ops =
          base
            { soPrepareCache = \setup -> do
                result <- prepareCompileCache setup (const (pure ())) prep
                mapM_ (CC.rememberCleanup state) (prPlan result)
                pure (prUse result),
              soFinishCache = CC.finishCache noopMetrics state tmp (pcNow prep) (pure False) (soLogWarning base)
            }
    result <- withSmokeProgress cfg {pcHandle = h} (length items) (soEmit ops) $ \_ emit ->
      runSmoke noopMetrics 1 [Native] ops {soEmit = emit} noopSmokeProgress defFor tmp items
    before <- readIORef (tLines t)
    assertEq "stdout flushed" (length items) (length before)
    case result of
      Left err -> assertFailure (T.unpack err)
      Right summary -> reportSmokeSummary ops summary tmp []
    assertEq "stdout unchanged" before =<< readIORef (tLines t)
    assertEq "one inspection and application for all lanes" 2 . length . filter (== "helper") =<< readIORef (tEvents t)
    logs <- readIORef (tErrors t)
    case reverse logs of
      advice : summary : _ -> assertTrue "after summary" ("warning: smoke: " `T.isPrefixOf` summary && "warning: compile cache budget" `T.isPrefixOf` advice)
      _ -> assertFailure "missing summary or advice"

testSharing :: IO ()
testSharing = withSystemTempDirectory "om-smoke-sharing" $ \tmp -> do
  t <- newTrace
  let base = fakeOps t (const (pure RunPass))
      runner _ = note t "helper" >> pure (ProcessResult ExitSuccess "converted\nfs 64424509440 107374182400\n" "")
      selected = ["dev-util/beads", "dev-lang/deno-bin"]
      prep = PrepareCfg runner [Native, Prefix] (HelperCfg "image" 1000 "r" (Owner 1 Nothing)) (CC.compileCacheLockPath tmp) (pure 100000) CacheAuto selected selected [] True
  state <- CC.newCacheStateWithWarning (soLogWarning base)
  let ops =
        base
          { soPrepareCache = \setup -> prUse <$> prepareCompileCache setup (soLogWarning base) prep,
            soRun = \_ cache ty run _ _ -> CC.withPackageCache (note t) tmp cache (srKey run) $ do
              (_, shared) <- CC.withCacheSetup state ty cache $ \attempt -> do
                when attempt (note t "bind")
                pure (Right "mndz-cache-private unsupported\n")
              assertEq "only native shares" (ty == Native) shared
              pure (RunOutcome RunPass Nothing)
          }
  outcome <- runSmoke noopMetrics 1 [Native, Prefix] ops noopSmokeProgress defFor tmp items
  assertEq "all builds pass" (Right 6) (ssPassed <$> outcome)
  events <- readIORef (tEvents t)
  assertEq "one cleanup and one bind attempt" ["helper", "helper", "bind"] (filter (\x -> x == "helper" || x == "bind") events)
  logs <- readIORef (tErrors t)
  assertEq "one conversion" 1 (length (filter (T.isPrefixOf "warning: compile cache emptied for a new layout") logs))
  assertEq "one fallback" ["warning: prefix runs use private Go and Rust results: unsupported"] (filter (T.isInfixOf "private Go") logs)
