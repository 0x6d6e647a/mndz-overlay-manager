{-# LANGUAGE OverloadedStrings #-}

module Test.Metrics
  ( unitTests,

    -- * Helpers for other metrics tests
    withRecorded,
    recordRun,
    footerOf,
    readEvents,
    Event,
    evKind,
    spanStarts,
    spanEndOutcome,
    field,
    firstId,
  )
where

import Build.Info
  ( BuildInfo (..),
    buildInfo,
    flavorFromDefine,
    sha256File,
  )
import CLI.Jobs (StepPriority (..), directSmokeSetup, mapConcurrentlyKind, mapConcurrentlyN, newPackSlot, newReadyPool, withPackPool, withPackSlot, withReadyStep)
import CLI.Parser (Command (..))
import CLI.Parser qualified as Cmd
import CLI.Progress
  ( MultiHandle (..),
    ProgressConfig (..),
    instrumentMultiHandle,
    mhStatus,
    mkProgressConfig,
    noopMultiHandle,
    pauseActivePanel,
    resumeActivePanel,
    runProgressStep,
    withMultiProgress,
    withStepProgress,
  )
import Colog (LogAction (..), Message, Msg (..), logDebug, logError, logInfo, logWarning, usingLoggerT)
import Config.Types (CacheMaxSize (..), CheckCacheTtl (..), CountSettings (..), noCountSettings)
import Control.Concurrent (forkIO, threadDelay, throwTo)
import Control.Concurrent.Async (cancel, mapConcurrently, wait, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, takeMVar, tryPutMVar)
import Control.Exception (AsyncException (..), ErrorCall (..), Exception, IOException, SomeException, evaluate, fromException, throwIO, toException, try)
import Control.Monad (forM_, join, unless, void, when)
import Data.Aeson (Value (..), decodeStrict, object, toJSON, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BS8
import Data.Char (isHexDigit)
import Data.Foldable (for_, toList)
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.List (isSuffixOf)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, mapMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (getCurrentTime)
import Data.Time.Format.ISO8601 (iso8601Show)
import Logging.Bootstrap (holdingLogger, mkLogHold, mkLogger)
import Metrics.Container (CgroupRoots (..), cgroupOfPid, cgroupSnapshot, productionCgroupRoots)
import Metrics.Core
  ( Metrics (..),
    Outcome (..),
    noopMetrics,
    openLifecycleSpan,
    redactArgs,
    trySync,
    withSpan,
  )
import Metrics.Failure (RunFailure (..), cleanRecordedText, recordLogEvents)
import Metrics.Http (githubRouteTemplate, instrumentManagerSettings)
import Metrics.Process (requestMarkerVar, timeFormat, timedRunner)
import Metrics.Recorder
  ( HeaderInputs (..),
    HostFacts (..),
    Invocation (..),
    Recorder,
    RunEnd (..),
    classifyRunEnd,
    finishRecorder,
    openRecorder,
    recMetrics,
    redactSecrets,
    runHeaderPairs,
  )
import Metrics.Run (RunSetup (..), countsAttrs, invocationFor, withRunMetrics)
import Metrics.Rusage (Rusage (..), RusageWho (..), getRusage)
import Metrics.Sampler
  ( CpuTimes (..),
    DiskTotals (..),
    PidStat (..),
    SamplerConfig (..),
    cpuPercents,
    initialSampleState,
    parseCpuTimes,
    parseDiskStats,
    parseLoadAvg,
    parseMemInfo,
    parsePidStat,
    parsePressure,
    selectProcesses,
    startSampler,
    takeSample,
  )
import Metrics.Startup
  ( MetricsStart (..),
    MetricsStartupOps (..),
    metricsGate,
    metricsRunDir,
    stateHomeFrom,
  )
import Metrics.Writer (LineSink (..), closeWriter, handleSink, newWriter, writeLine)
import Network.HTTP.Client
  ( ManagerSettings (..),
    defaultManagerSettings,
    httpLbs,
    newManager,
    parseRequest,
    requestHeaders,
  )
import Network.HTTP.Client.Internal (makeConnection)
import Options.Applicative (getParseResult)
import Overlay.Types (Ebuild (..))
import Overlay.Version (parseEbuildVersion)
import Process.Owner (Owner (..), OwnerVerdict (..))
import Process.Priority (EffectivePriority (..), IoPriority (..), defaultEffectivePriority)
import Smoke.Check (argv, check, exitsWith, smokeDef, step)
import Smoke.CompileCache
  ( CacheEntry (..),
    CacheReport (..),
    CacheUse (..),
    CleanupInput (..),
    Contents (..),
    HelperCfg (..),
    Inspection (..),
    PrepareCfg (..),
    PrepareResult (..),
    TrimCheck (..),
    finishCache,
    newCacheState,
    observeStart,
    planCleanup,
    prepareCompileCache,
    recordCacheReport,
    recordCleanup,
    rememberCleanup,
  )
import Smoke.Container
  ( DiskReport (..),
    ExecUser (..),
    OverlayMount (..),
    RunOutcome (..),
    SmokeContainerCfg (..),
    SmokeSession (..),
    parseDiskReport,
    performRun,
    runSetupScript,
    smokeContainerName,
    withSmokeContainer,
  )
import Smoke.Plan (RunLanguages (..), SmokeRun (..))
import Smoke.Type (SmokeType (..))
import System.Directory (createDirectoryIfMissing, listDirectory, removeFile)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO (IOMode (WriteMode), hClose, openBinaryFile)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Process (ProcessTimes (..), getProcessID, getProcessTimes)
import System.Posix.Unistd (SysVar (ClockTick), getSysVar)
import System.Process (readProcessWithExitCode)
import System.Timeout (timeout)
import Test.Assert (assertEq, assertRight, assertTrue)
import Test.Support (everyArchitectureStays, fetching)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Check (PackageEntry (..), checkPackage)
import Update.CheckCache (flushCheckCache, openCheckCacheAt, recordCacheCounters)
import Update.DiskSpace (DiskSpaceProbe (..))
import Update.Distfiles (lookupPortageDistDirWith)
import Update.Gate (GateWait (..))
import Update.Gate.Session (gateWaitSpan)
import Update.GentooTree
  ( GentooTreePaths (..),
    TreeEnv (..),
    fileTreeLockOps,
    gentooTreeCommit,
    gentooTreePathsFromEnv,
    releaseGentooTree,
    resolveGentooTree,
  )
import Update.Git (gitPush, isGitWorkTree, pathsDirty)
import Update.Http (HttpClient (..), httpLbsEither, newHttpClientWith)
import Update.Process
  ( Measure (..),
    ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
    RemovalClock (..),
    Teardown (..),
    observeStderr,
    plainTeardown,
    productionCommandRunner,
  )
import Update.Process.Docker
  ( MaterializeDockerCfg (..),
    MaterializeUnitRef (..),
    SweepKind (..),
    SweepResult (..),
    SweptItem (..),
    ToolsContainerCfg (..),
    materializeCreateArgs,
    materializeExecArgs,
    materializeSessionName,
    reportSweep,
    toolsSessionRunner,
    withToolsSession,
    withUnitMaterializeSession,
  )
import Update.Shutdown (StopSignal (..), guardTeardown, newShutdown, recordPress, setHurry, updateTeardown)
import Update.TempWorkspace (UnitDirs (..))
import Update.Types (mkPackageKey)

unitTests :: TestTree
unitTests =
  testGroup
    "Metrics"
    [ testGroup
        "BuildInfo"
        [ testCase "git revision is 40 hex or unknown" testGitRevShape,
          testCase "flavor define mapping" testFlavorMapping,
          testCase "compiled flavor is a known name" testCompiledFlavor,
          testCase "sha256File matches sha256sum of fixture" testSha256Fixture
        ],
      testGroup
        "Startup"
        [ testCase "state home fallback and run dir" testStateHome,
          testCase "missing GNU time fails naming tool and --no-metrics" testGateMissingTime,
          testCase "non-GNU time fails with the same guidance" testGateNonGnuTime,
          testCase "unwritable metrics directory fails naming path" testGateUnwritable,
          testCase "--no-metrics bypasses checks and warns" testGateNoMetricsBypass,
          testCase "list and github-token warn that --no-metrics has no effect" testGateNoEffect,
          testCase "recording work command creates run dir without warnings" testGateOn
        ],
      testGroup
        "Writer"
        [ testCase "lines are valid JSON in order" testWriterOrder,
          testCase "first write failure warns once and drops later lines" testWriterDegrade
        ],
      testGroup
        "Spans"
        [ testCase "nested spans get the enclosing parent" testNestedParent,
          testCase "mapConcurrentlyN child inherits the caller span" testForkParent,
          testCase "slot.wait kind net for fan-out, jobs for execution" testSlotWaitKinds,
          testCase "killed run leaves span_start without span_end" testOpenSpanVisible,
          testCase "withSpan ends fail on exception" testSpanException,
          testCase "phases are children of the command span" testPhases,
          testCase "lifecycle span is detached from later work" testLifecycleDetached
        ],
      testGroup
        "HeaderFooter"
        [ testCase "header keys (golden)" testHeaderKeys,
          testCase "invocation from update flags" testInvocationFor,
          testCase "counts event" testCountsEvent,
          testCase "result classification table" testClassifyRunEnd,
          testCase "unknown target exit is early-exit status 1" testFooterEarlyExit,
          testCase "work begins at the marker, not at a package span" testFooterWorkStarted,
          testCase "an uncaught exception is a crash with its text" testFooterCrash,
          testCase "an exception that cannot be shown is still rethrown" testFooterUnshowable,
          testCase "only a failed run has a reason" testFooterNoReason,
          testCase "UserInterrupt is interrupted" testFooterInterrupted,
          testCase "stop presses are interrupt events" testInterruptEvents,
          testCase "an interrupted run records how far stopping got" testFooterShutdown,
          testCase "a run that is not interrupted has no shutdown" testFooterNoShutdown,
          testCase "an abandoned run writes one footer, last" testFooterAbandoned,
          testCase "interrupt while the sampler starts still writes the footer" testFooterInterruptSamplerStart,
          testCase "trySync catches sync and rethrows async exceptions" testTrySync,
          testCase "counters reach the footer" testFooterCounters,
          testCase "outdated cache counters: cold misses, warm hits" testCacheCounters
        ],
      testGroup
        "Rusage"
        [ testCase "CPU time of the process" (testCpuTime RusageSelf),
          testCase "CPU time of its children" (testCpuTime RusageChildren),
          testCase "peak memory of the process" testPeakMemory
        ],
      testGroup
        "Redaction"
        [ testCase "token in argv is redacted" testRedaction,
          testCase "recorded text is stripped, redacted, then cut" testCleanRecordedText,
          testCase "token in a failure reason is redacted" testReasonRedaction
        ],
      testGroup
        "LogEvents"
        [ testCase "errors and warnings are recorded, cleaned" testLogEvents,
          testCase "a failing recorder does not reach the caller" testLogEventFailure,
          testCase "a message held by a panel is recorded once, when logged" testLogEventHeld,
          testCase "a warning hidden by the verbosity is recorded" testLogEventQuiet
        ],
      testGroup
        "Process"
        [ testCase "Timed exec is rewritten under GNU time" testTimedRewrite,
          testCase "shell command runs as /bin/sh -c under GNU time" testTimedShell,
          testCase "missing tool runs unwrapped" testTimedMissingTool,
          testCase "parsed time file is attached and deleted" testTimedIngest,
          testCase "malformed time file is kept with time_parse_error" testTimedMalformed,
          testCase "Lifecycle and Untimed pass through" testTimedPassThrough,
          testCase "TimedInteractive is wrapped and marked interactive" testTimedInteractive,
          testCase "interrupt during a TimedInteractive run ends the span fail and leaves no child" testTimedInterrupted,
          testCase "wrapped request is marked, original env kept" testTimedMarker,
          testCase "completed request leaves its background processes alone" testTimedNoReapOnSuccess,
          testCase "missing tool under TimedInteractive raises as without metrics" testTimedInteractiveMissingTool,
          testCase "argv token is redacted in proc span" testTimedRedaction,
          testCase "Live observed process drains and cancels" testObservedProcess,
          testCase "real GNU time keeps stderr and exit 2" testTimedRealBinary,
          testCase "git ops record measured proc spans" testGitProcSpans,
          testCase "git argv token is redacted in proc span" testGitArgvRedaction,
          testCase "eclean Portage DISTDIR lookup is a wall-clock proc span" testPortageqWallClockSpan,
          testCase "Gentoo tree git calls are measured proc spans" testTreeGitProcSpans
        ],
      testGroup
        "Container"
        [ testCase "create mounts time dir only when recording" testCreateArgsMount,
          testCase "exec wraps the inner command only when recording" testExecArgsInnerWrap,
          testCase "priority prelude runs outside GNU time" testExecArgsPriorityOutsideTime,
          testCase "tools and failed starts excluded from package samples" testPackageSamples,
          testCase "package sessions across jobs 1 and 2" testPackageBound,
          testCase "package removal failure closes admission" testRemovalFailure,
          testCase "removal confirmed after a wait frees the job" testRemovalConfirmedLate,
          testCase "removal failure keeps the body's failure" testRemovalKeepsFailure,
          testCase "removal failure in standalone smoke" testRemovalStandalone,
          testCase "sweep report: warnings and events" testSweepReport,
          testCase "pack contention and short overlap" (testPackMetrics False),
          testCase "interrupted pack and missing current memory" (testPackMetrics True),
          testCase "recorded exec at a priority: inner still names the command" testSessionRecordedPriority,
          testCase "skipped cleanup leaves the materialize container" testSessionHurried,
          testCase "smoke container at a priority: workloads wrapped, setup not" testSmokeSessionPriority,
          testCase "materialize image without ionice fails setup" testSessionMissingIonice,
          testCase "recorded exec: inner/outer under one parent, lifecycle create" testSessionRecorded,
          testCase "image without GNU time hard-fails naming image and --no-metrics" testSessionNoGnuTime,
          testCase "--no-metrics skips the in-container time check" testSessionNoMetricsSkipsCheck,
          testCase "smoke container: inner/outer pair and container event" testSmokeSessionRecorded,
          testCase "smoke container: --no-metrics wraps nothing" testSmokeSessionNoMetrics,
          testCase "smoke disk: report parsing" testDiskReportParse,
          testCase "smoke disk: recorded under the run with fake container output" testDiskRecorded,
          testCase "smoke disk: --no-metrics installs no hook" testDiskNoHook,
          testCase "gate: waits are slot.wait smoke and gate-dependency" testGateWaitSpans,
          testCase "smoke compile cache: run statistics" testCompileCacheRunStats,
          testCase "smoke compile cache: failed trim check is recorded" testCompileCacheTrimFail,
          testCase "smoke compile cache: cleanup sizes and removals" testCompileCacheCleanup,
          testCase "smoke compile cache: automatic budget, candidates and advice outcomes" testCacheAdvice,
          testCase "smoke compile cache: opt-out records nothing" testCompileCacheOptOut,
          testCase "cgroup snapshot from fixture proc and sysfs" testCgroupSnapshot,
          testCase "cgroup snapshot records the reason when a file is missing" testCgroupMissing
        ],
      testGroup
        "Http"
        [ testCase "GitHub route templating" testRouteTemplate,
          testCase "manager span: template, status, bytes, no token" testHttpManagerSpan,
          testCase "failed request ends the span fail" testHttpManagerFailure,
          testCase "a repeated request is one span per attempt" testHttpRetrySpans
        ],
      testGroup
        "Sampler"
        [ testCase "proc parsers on fixture text" testProcParsers,
          testCase "sample from fixture /proc with and without pressure" testSampleFixture,
          testCase "process selection: our tree, containers, top 10 others" testProcessSelection,
          testCase "short run has a start and an end sample" testSamplerStartEnd
        ],
      testGroup
        "ProgressSpans"
        [ testCase "start, step, step, skip gives three spans ending skip" testMultiHandleSpans,
          testCase "a package that never started gets a span with its reason" testUnstartedSpans,
          testCase "disabled progress still records completed and failed steps" testDisabledStepSpans,
          testCase "pause then resume yields one prompt span" testPromptSpan,
          testCase "capacity-1 slot contention is a slot.wait span" testSlotWait
        ]
    ]

------------------------------------------------------------------------
-- Helpers
------------------------------------------------------------------------

type Event = KM.KeyMap Value

-- | Run @act@ against a recording 'Metrics', finish the run, and return the
-- parsed event lines.
withRecorded :: (Metrics -> IO a) -> IO (a, [Event])
withRecorded act =
  withSystemTempDirectory "mndz-metrics-" $ \tmp -> do
    h <- openBinaryFile (tmp </> "run.jsonl") WriteMode
    w <- newWriter (\_ -> pure ()) (handleSink h)
    createDirectoryIfMissing True (tmp </> "time")
    rec <- openRecorder "update" w (tmp </> "time")
    a <- act (recMetrics rec)
    finishRecorder rec (Right ())
    evs <- readEvents (tmp </> "run.jsonl")
    pure (a, evs)

readEvents :: FilePath -> IO [Event]
readEvents path = do
  bytes <- BS.readFile path
  mapM decodeEvent (filter (not . BS.null) (BS8.lines bytes))

decodeEvent :: BS.ByteString -> IO Event
decodeEvent line = case decodeStrict line of
  Just (Object o) -> pure o
  _ -> assertFailure ("not a JSON object line: " <> BS8.unpack line)

field :: Text -> Event -> Maybe Value
field k = KM.lookup (Key.fromText k)

evKind :: Event -> Text
evKind e = case field "ev" e of
  Just (String s) -> s
  _ -> ""

intField :: Text -> Event -> Maybe Int
intField k e = case field k e of
  Just (Number n) -> Just (truncate n)
  _ -> Nothing

textField :: Text -> Event -> Maybe Text
textField k e = case field k e of
  Just (String s) -> Just s
  _ -> Nothing

-- | @(id, parent, name, attrs)@ for every span_start.
spanStarts :: [Event] -> [(Int, Maybe Int, Text, Event)]
spanStarts evs =
  [ (sid, intField "parent" e, name, attrs)
  | e <- evs,
    evKind e == "span_start",
    let attrs = case field "attrs" e of
          Just (Object o) -> o
          _ -> KM.empty,
    Just sid <- [intField "id" e],
    Just name <- [textField "name" e]
  ]

spanEndOutcome :: [Event] -> Int -> Maybe Text
spanEndOutcome evs sid =
  case [e | e <- evs, evKind e == "span_end", intField "id" e == Just sid] of
    (e : _) -> textField "outcome" e
    [] -> Nothing

spanEndT :: [Event] -> Int -> Maybe Int
spanEndT evs sid =
  case [e | e <- evs, evKind e == "span_end", intField "id" e == Just sid] of
    (e : _) -> intField "t_ns" e
    [] -> Nothing

spanStartT :: [Event] -> Int -> Maybe Int
spanStartT evs sid =
  case [e | e <- evs, evKind e == "span_start", intField "id" e == Just sid] of
    (e : _) -> intField "t_ns" e
    [] -> Nothing

spanEndAttrs :: [Event] -> Int -> Event
spanEndAttrs evs sid =
  case [e | e <- evs, evKind e == "span_end", intField "id" e == Just sid] of
    (e : _) | Just (Object o) <- field "attrs" e -> o
    _ -> KM.empty

firstId :: Text -> [Event] -> IO Int
firstId name evs = case idsNamed name evs of
  (sid : _) -> pure sid
  [] -> assertFailure ("no span named " <> T.unpack name)

idsNamed :: Text -> [Event] -> [Int]
idsNamed name evs = [sid | (sid, _, n, _) <- spanStarts evs, n == name]

------------------------------------------------------------------------
-- Build info
------------------------------------------------------------------------

testGitRevShape :: IO ()
testGitRevShape = do
  let rev = biGitRev buildInfo
  assertTrue
    ("revision shape: " <> T.unpack rev)
    (rev == "unknown" || (T.length rev == 40 && T.all isHexDigit rev))
  assertTrue "unknown revision is never dirty" (rev /= "unknown" || not (biGitDirty buildInfo))

testFlavorMapping :: IO ()
testFlavorMapping = do
  assertEq "dev" "dev" (flavorFromDefine "DEV")
  assertEq "release" "release" (flavorFromDefine "RELEASE")
  assertEq "coverage-dev" "coverage-dev" (flavorFromDefine "COVERAGE_DEV")
  assertEq "coverage-release" "coverage-release" (flavorFromDefine "COVERAGE_RELEASE")
  assertEq "no define" "unknown" (flavorFromDefine "")
  assertEq "other" "unknown" (flavorFromDefine "PROFILING")

testCompiledFlavor :: IO ()
testCompiledFlavor =
  assertTrue
    ("flavor: " <> T.unpack (biFlavor buildInfo))
    ( biFlavor buildInfo
        `elem` ["dev", "release", "coverage-dev", "coverage-release", "unknown"]
    )

testSha256Fixture :: IO ()
testSha256Fixture = do
  digest <- sha256File "test/fixtures/sha256-sample.txt"
  assertEq
    "sha256sum"
    "0631970ee68cdfaadc2b318ab51d745146cbddc7b6a973782ec1a7f72d1bf964"
    digest

------------------------------------------------------------------------
-- Startup gate
------------------------------------------------------------------------

sampleRunId :: String
sampleRunId = "20261111T101500-0700-4242.a8f3"

gnuVersion :: Text
gnuVersion = "time (GNU Time) 1.9\nCopyright (C) 2018 Free Software Foundation, Inc.\n"

-- | Ops whose effects record calls; @createResult@ is the dir creation result.
fakeOps :: Either Text Text -> Either Text () -> IO (MetricsStartupOps, IO [String])
fakeOps timeResult createResult = do
  calls <- newIORef []
  let note c = atomicModifyIORef' calls (\xs -> (xs <> [c], ()))
  pure
    ( MetricsStartupOps
        { msoTimeVersion = note "time" >> pure timeResult,
          msoLookupEnv = \k -> do
            note ("env:" <> k)
            pure $ case k of
              "HOME" -> Just "/home/op"
              _ -> Nothing,
          msoCreateRunDir = \dir -> note ("mkdir:" <> dir) >> pure createResult
        },
      readIORef calls
    )

-- | Run the gate with a capturing logger; returns result and logged warnings.
runGate :: MetricsStartupOps -> Bool -> Command -> IO (Either Text MetricsStart, [Text])
runGate ops noMetrics cmd = do
  captured <- newIORef []
  let capture :: LogAction IO Message
      capture = LogAction $ \msg -> atomicModifyIORef' captured (\xs -> (xs <> [msgText msg], ()))
  r <- metricsGate ops (usingLoggerT capture . logWarning) noMetrics cmd sampleRunId
  ws <- readIORef captured
  pure (r, ws)

outdatedCmd :: Command
outdatedCmd = Cmd.Outdated False [] []

testStateHome :: IO ()
testStateHome = do
  assertEq "xdg wins" (Just "/x/state") (stateHomeFrom (Just "/x/state") (Just "/home/op"))
  assertEq "empty xdg falls back" (Just "/home/op/.local/state") (stateHomeFrom (Just "") (Just "/home/op"))
  assertEq "home fallback" (Just "/home/op/.local/state") (stateHomeFrom Nothing (Just "/home/op"))
  assertEq "neither" Nothing (stateHomeFrom Nothing Nothing)
  assertEq
    "spec example path"
    "/home/op/.local/state/mndz/overlay-manager/metrics/20261111T101500-0700-4242.a8f3-update/run.jsonl"
    (metricsRunDir "/home/op/.local/state" sampleRunId "update" </> "run.jsonl")

testGateMissingTime :: IO ()
testGateMissingTime = do
  (ops, calls) <- fakeOps (Left "/usr/bin/time: does not exist") (Right ())
  (r, _) <- runGate ops False (Cmd.Update False [] [] False)
  case r of
    Left err -> do
      assertTrue "names /usr/bin/time" ("/usr/bin/time" `T.isInfixOf` err)
      assertTrue "names --no-metrics" ("--no-metrics" `T.isInfixOf` err)
    Right other -> assertFailure ("expected failure, got " <> show other)
  cs <- calls
  assertTrue "no directory created" (not (any (("mkdir:" `T.isPrefixOf`) . T.pack) cs))

testGateNonGnuTime :: IO ()
testGateNonGnuTime = do
  (ops, _) <- fakeOps (Right "BusyBox v1.36.1 multi-call binary.") (Right ())
  (r, _) <- runGate ops False (Cmd.Gencache [] False [])
  case r of
    Left err -> do
      assertTrue "names /usr/bin/time" ("/usr/bin/time" `T.isInfixOf` err)
      assertTrue "names --no-metrics" ("--no-metrics" `T.isInfixOf` err)
      assertTrue "says not GNU" ("not GNU Time" `T.isInfixOf` err)
    Right other -> assertFailure ("expected failure, got " <> show other)

testGateUnwritable :: IO ()
testGateUnwritable = do
  (ops, _) <- fakeOps (Right gnuVersion) (Left "permission denied")
  (r, _) <- runGate ops False outdatedCmd
  case r of
    Left err -> do
      assertTrue
        "names the directory"
        ( T.pack (metricsRunDir "/home/op/.local/state" sampleRunId "outdated")
            `T.isInfixOf` err
        )
      assertTrue "names --no-metrics" ("--no-metrics" `T.isInfixOf` err)
    Right other -> assertFailure ("expected failure, got " <> show other)

testGateNoMetricsBypass :: IO ()
testGateNoMetricsBypass = do
  (ops, calls) <- fakeOps (Left "absent") (Left "unwritable")
  (r, ws) <- runGate ops True outdatedCmd
  assertEq "off" (Right MetricsOff) r
  cs <- calls
  assertEq "no startup effect ran" [] cs
  assertEq "one warning" ["metrics disabled by --no-metrics"] ws
  (rU, wsU) <- runGate ops True (Cmd.Update False [] [] False)
  assertEq "update off" (Right MetricsOff) rU
  assertEq "update warns" ["metrics disabled by --no-metrics"] wsU
  (rE, wsE) <- runGate ops True Cmd.Eclean
  assertEq "eclean off" (Right MetricsOff) rE
  assertEq "eclean warns" ["metrics disabled by --no-metrics"] wsE
  (rG, wsG) <- runGate ops True (Cmd.Gencache [] False [])
  assertEq "gencache off" (Right MetricsOff) rG
  assertEq "gencache warns" ["metrics disabled by --no-metrics"] wsG

testGateNoEffect :: IO ()
testGateNoEffect = do
  (ops, calls) <- fakeOps (Left "absent") (Left "unwritable")
  (rL, wsL) <- runGate ops True Cmd.List
  assertEq "list off" (Right MetricsOff) rL
  assertEq
    "list warning"
    ["metrics are not collected for list; --no-metrics has no effect"]
    wsL
  (rT, wsT) <- runGate ops True (Cmd.GitHubToken False)
  assertEq "github-token off" (Right MetricsOff) rT
  assertEq
    "github-token warning"
    ["metrics are not collected for github-token; --no-metrics has no effect"]
    wsT
  (rL2, wsL2) <- runGate ops False Cmd.List
  assertEq "list without flag off" (Right MetricsOff) rL2
  assertEq "list without flag is silent" [] wsL2
  cs <- calls
  assertEq "never checks time for list" [] cs

testGateOn :: IO ()
testGateOn = do
  (ops, calls) <- fakeOps (Right gnuVersion) (Right ())
  (r, ws) <- runGate ops False outdatedCmd
  let dir = metricsRunDir "/home/op/.local/state" sampleRunId "outdated"
  assertEq "on" (Right (MetricsOn dir "time (GNU Time) 1.9")) r
  assertEq "no warnings" [] ws
  cs <- calls
  assertTrue "created run dir" (("mkdir:" <> dir) `elem` cs)

------------------------------------------------------------------------
-- Writer
------------------------------------------------------------------------

testWriterOrder :: IO ()
testWriterOrder =
  withSystemTempDirectory "mndz-writer-" $ \tmp -> do
    let path = tmp </> "run.jsonl"
    h <- openBinaryFile path WriteMode
    w <- newWriter (\_ -> pure ()) (handleSink h)
    mapM_ (\i -> writeLine w ["ev" .=: "x", "i" .=: Number (fromIntegral i)]) [1 .. 200 :: Int]
    closeWriter w
    evs <- readEvents path
    assertEq "count" 200 (length evs)
    assertEq "in order" [1 .. 200] (mapMaybe (intField "i") evs)
  where
    k .=: v = (Key.fromText k, toValue v)
    toValue :: Value -> Value
    toValue = id

testWriterDegrade :: IO ()
testWriterDegrade = do
  written <- newIORef (0 :: Int)
  warnings <- newIORef []
  let sink =
        LineSink
          { sinkWrite = \_ -> do
              n <- atomicModifyIORef' written (\c -> (c + 1, c + 1))
              when (n >= 3) $ ioError (userError "disk full"),
            sinkClose = pure ()
          }
  w <- newWriter (\msg -> atomicModifyIORef' warnings (\xs -> (xs <> [msg], ()))) sink
  mapM_ (\_ -> writeLine w [(Key.fromText "ev", String "x")]) [1 .. 10 :: Int]
  closeWriter w
  ws <- readIORef warnings
  assertEq "one warning" 1 (length ws)
  assertTrue "warning says recording stopped" (all ("metrics recording stopped" `T.isInfixOf`) ws)
  attempts <- readIORef written
  assertEq "no write after the failure" 3 attempts
  -- The command result is unaffected: a failing sink under a whole run.
  r <-
    withSystemTempDirectory "mndz-writer-run-" $ \_ -> do
      w2 <- newWriter (\_ -> pure ()) sink
      rec <- openRecorder "update" w2 "/nonexistent/time"
      out <- withSpan (recMetrics rec) "work" [] (pure (42 :: Int))
      finishRecorder rec (Right ())
      pure out
  assertEq "result unchanged" 42 r

------------------------------------------------------------------------
-- Spans
------------------------------------------------------------------------

testNestedParent :: IO ()
testNestedParent = do
  (_, evs) <- withRecorded $ \m ->
    withSpan m "outer" [] $
      withSpan m "inner" [] $
        withSpan m "leaf" [] (pure ())
  case spanStarts evs of
    [(o, po, "outer", _), (i, pi', "inner", _), (_, pl, "leaf", _)] -> do
      assertEq "outer root" Nothing po
      assertEq "inner under outer" (Just o) pi'
      assertEq "leaf under inner" (Just i) pl
    other -> assertFailure ("unexpected spans: " <> show [(a, b, c) | (a, b, c, _) <- other])
  assertTrue "ids increase" (let ids = [s | (s, _, _, _) <- spanStarts evs] in ids == [1 .. length ids])

testForkParent :: IO ()
testForkParent = do
  (_, evs) <- withRecorded $ \m ->
    withSpan m "caller" [] $
      void $
        mapConcurrentlyN m 2 (\i -> withSpan m "child" ["i" `pairI` i] (pure ())) [1 .. 3 :: Int]
  callerId <- firstId "caller" evs
  let children = [p | (_, p, "child", _) <- spanStarts evs]
  assertEq "three children" 3 (length children)
  assertTrue "children under caller" (all (== Just callerId) children)
  assertTrue
    "slot waits under caller"
    (all (== Just callerId) [p | (_, p, "slot.wait", _) <- spanStarts evs])
  where
    pairI k v = (Key.fromText k, Number (fromIntegral v))

testOpenSpanVisible :: IO ()
testOpenSpanVisible = do
  (_, evs) <- withRecorded $ \m -> void (mSpanStart m "running" [])
  sid <- firstId "running" evs
  assertEq "no span_end" Nothing (spanEndOutcome evs sid)
  assertEq "footer still last" "run_end" (evKind (last evs))

testSpanException :: IO ()
testSpanException = do
  (r, evs) <- withRecorded $ \m ->
    try @ExitCode (withSpan m "boom" [] (throwIO (ExitFailure 3) :: IO ()))
  assertEq "rethrown" (Left (ExitFailure 3)) r
  sid <- firstId "boom" evs
  assertEq "fail outcome" (Just "fail") (spanEndOutcome evs sid)

testPhases :: IO ()
testPhases = do
  (_, evs) <- withRecorded $ \m ->
    withSpan m "command" [] $ do
      mEnterPhase m "config"
      mEnterPhase m "select"
      withSpan m "inside" [] (pure ())
      mEnterPhase m "check"
  cmdId <- firstId "command" evs
  let phases = [(n, p) | (_, p, n, _) <- spanStarts evs, "phase." `T.isPrefixOf` n]
  assertEq
    "phases under command"
    [("phase.config", Just cmdId), ("phase.select", Just cmdId), ("phase.check", Just cmdId)]
    phases
  selectId <- firstId "phase.select" evs
  assertEq "work nests in phase" [Just selectId] [p | (_, p, "inside", _) <- spanStarts evs]
  assertEq "previous phase closed ok" (Just "ok") (spanEndOutcome evs selectId)
  case filter ((== "run_end") . evKind) evs of
    [footer] -> assertEq "last phase" (Just (String "check")) (field "last_phase" footer)
    _ -> assertFailure "expected one run_end"

------------------------------------------------------------------------
-- Header and footer
------------------------------------------------------------------------

fakeHeader :: HeaderInputs
fakeHeader =
  HeaderInputs
    { hiRunId = T.pack sampleRunId,
      hiCommand = "update",
      hiStartedAt = "2026-11-11T10:15:00-07:00",
      hiBuild =
        BuildInfo
          { biVersion = "0.1.0.0",
            biGitRev = "0123456789abcdef0123456789abcdef01234567",
            biGitDirty = False,
            biFlavor = "release",
            biGhcVersion = "9.10.3"
          },
      hiExeSha256 = "ab",
      hiHost = HostFacts {hfCpus = 8, hfKernel = "6.18.0", hfMachine = "x86_64", hfMemTotalKb = Just 1024},
      hiInvocation = Invocation {invRefresh = Just True, invTargets = ["dev-util/foo"], invExcludes = []},
      hiTimePath = "/usr/bin/time",
      hiTimeVersion = "time (GNU Time) 1.9",
      hiCapabilities = 8
    }

testHeaderKeys :: IO ()
testHeaderKeys = do
  let kvs = runHeaderPairs fakeHeader
      keys = map (Key.toText . fst) kvs
      sub k = case lookup (Key.fromText k) kvs of
        Just (Object o) -> map Key.toText (KM.keys o)
        _ -> []
  assertEq
    "top-level keys"
    ["ev", "schema", "run_id", "command", "started_at", "build", "host", "invocation", "time", "capabilities"]
    keys
  assertEq "schema" (Just (Number 4)) (lookup (Key.fromText "schema") kvs)
  assertEq "build keys" ["exe_sha256", "flavor", "ghc", "git_dirty", "git_rev", "version"] (sub "build")
  assertEq "host keys" ["cpus", "kernel", "machine", "mem_total_kb"] (sub "host")
  assertEq "invocation keys" ["excludes", "refresh", "targets"] (sub "invocation")
  assertEq "time keys" ["path", "version"] (sub "time")

testInvocationFor :: IO ()
testInvocationFor = do
  assertEq
    "update --refresh dev-util/foo"
    Invocation {invRefresh = Just True, invTargets = ["dev-util/foo"], invExcludes = []}
    (invocationFor (Cmd.Update True ["dev-util/foo"] [] False))
  assertEq "eclean has no refresh" Nothing (invRefresh (invocationFor Cmd.Eclean))
  assertEq "smoke has no refresh" Nothing (invRefresh (invocationFor (Cmd.Smoke [] [] False False [minBound .. maxBound] False)))

-- | The @counts@ event attributes for @args@ on a host with @cpus@ processors
-- and the given config count settings.
countsFrom :: Int -> Command -> CountSettings -> [String] -> Value
countsFrom cpus cmd settings args =
  case getParseResult (Cmd.parseOptionsPure args) of
    Just (opts, _) -> object (countsAttrs cmd (Cmd.resolveCounts cpus cmd opts settings))
    Nothing -> error "invalid counts fixture"

countEntry :: Int -> Text -> Value
countEntry value source = object ["value" .= value, "source" .= source]

testCountsEvent :: IO ()
testCountsEvent = do
  assertEq
    "outdated records net jobs only"
    (object ["net_jobs" .= countEntry 3 "cli"])
    (countsFrom 8 (Cmd.Outdated False [] []) noCountSettings ["--net-jobs", "3", "outdated"])
  assertEq
    "plain outdated net jobs default"
    (object ["net_jobs" .= countEntry 8 "default"])
    (countsFrom 8 (Cmd.Outdated False [] []) noCountSettings ["outdated"])
  assertEq
    "update records every source"
    ( object
        [ "jobs" .= countEntry 1 "config",
          "net_jobs" .= countEntry 8 "default",
          "make_jobs" .= countEntry 8 "default",
          "xz_threads" .= countEntry 2 "cli"
        ]
    )
    (countsFrom 8 (Cmd.Update False [] [] False) noCountSettings {csJobs = Just 1} ["--xz-threads", "2", "update"])
  assertEq
    "config net jobs and cli jobs"
    ( object
        [ "jobs" .= countEntry 2 "cli",
          "net_jobs" .= countEntry 5 "config",
          "make_jobs" .= countEntry 4 "default",
          "xz_threads" .= countEntry 4 "default"
        ]
    )
    (countsFrom 8 (Cmd.Update False [] [] False) noCountSettings {csNetJobs = Just 5} ["--jobs", "2", "update"])
  assertEq
    "smoke omits net jobs and xz threads"
    ( object
        [ "jobs" .= countEntry 4 "cli",
          "make_jobs" .= countEntry 16 "default"
        ]
    )
    (countsFrom 64 (Cmd.Smoke [] [] False False [minBound .. maxBound] False) noCountSettings ["--jobs", "4", "smoke"])
  assertEq
    "gencache records jobs only"
    (object ["jobs" .= countEntry 8 "default"])
    (countsFrom 8 (Cmd.Gencache [] False []) noCountSettings ["gencache"])
  assertEq
    "inapplicable config key is not recorded"
    (object ["net_jobs" .= countEntry 8 "default"])
    (countsFrom 8 (Cmd.Outdated False [] []) noCountSettings {csXzThreads = Just 4, csJobs = Just 2} ["outdated"])
  assertEq "eclean records nothing" (object []) (countsFrom 2 Cmd.Eclean noCountSettings ["eclean"])

-- | 'withRunMetrics' over a temp run dir; returns the body result and events.
runRecorded :: (Metrics -> IO ()) -> IO (Either ExitCodeOrInterrupt (), [Event])
runRecorded = runRecordedWith (\_ -> pure (pure ()))

runRecordedWith ::
  (Recorder -> IO (IO ())) ->
  (Metrics -> IO ()) ->
  IO (Either ExitCodeOrInterrupt (), [Event])
runRecordedWith sampler body = do
  (r, evs) <- recordRun sampler body
  case r of
    Right () -> pure (Right (), evs)
    Left e
      | Just code <- fromException e -> pure (Left (ByExit code), evs)
      | Just ae <- fromException e -> pure (Left (ByAsync ae), evs)
      | otherwise -> throwIO e

-- | 'withRunMetrics' over a temp run dir; whatever the body threw is returned.
recordRun ::
  (Recorder -> IO (IO ())) ->
  (Metrics -> IO ()) ->
  IO (Either SomeException (), [Event])
recordRun sampler body =
  withSystemTempDirectory "mndz-run-" $ \dir -> do
    let setup =
          RunSetup
            { rsRunDir = dir,
              rsRunId = sampleRunId,
              rsCommand = "update",
              rsTimeVersion = "time (GNU Time) 1.9",
              rsInvocation = invocationFor (Cmd.Update False ["nope"] [] False),
              rsWarn = \_ -> pure (),
              rsStartSampler = sampler
            }
    r <- try (withRunMetrics setup body)
    evs <- readEvents (dir </> "run.jsonl")
    pure (r, evs)

-- | 'recordRun' without a sampler.
recordBody :: (Metrics -> IO ()) -> IO (Either SomeException (), [Event])
recordBody = recordRun (\_ -> pure (pure ()))

data ExitCodeOrInterrupt = ByExit ExitCode | ByAsync AsyncException
  deriving (Eq, Show)

footerOf :: [Event] -> IO Event
footerOf evs = case filter ((== "run_end") . evKind) evs of
  [f] | evKind (last evs) == "run_end" -> pure f
  _ -> assertFailure "expected exactly one run_end as the last line"

testFooterEarlyExit :: IO ()
testFooterEarlyExit = do
  (r, evs) <- recordBody $ \m -> do
    mEnterPhase m "config"
    mEnterPhase m "select"
    throwIO (RunFailure "unknown package: nope\nunknown package: nada")
  assertEq "failure passes through" (Just (RunFailure "unknown package: nope\nunknown package: nada")) (thrown r)
  assertEq "header first" ["run_start"] (map evKind (take 1 evs))
  footer <- footerOf evs
  assertEq "outcome" (Just (String "early-exit")) (field "outcome" footer)
  assertEq "reason" (Just "unknown package: nope\nunknown package: nada") (textField "reason" footer)
  assertEq "status" (Just 1) (intField "exit_status" footer)
  assertEq "phase" (Just (String "select")) (field "last_phase" footer)
  let rusageKeys part = case field "rusage" footer of
        Just (Object parts) | Just (Object vals) <- KM.lookup part parts -> Set.fromList (KM.keys vals)
        _ -> Set.empty
  for_ ["self", "children"] $ \part ->
    assertEq ("rusage keys of " <> Key.toString part) (Set.fromList ["user_s", "sys_s", "max_rss_kb"]) (rusageKeys part)

-- | The exception a run ended with, when it is of this type.
thrown :: (Exception e) => Either SomeException () -> Maybe e
thrown = either fromException (const Nothing)

testClassifyRunEnd :: IO ()
testClassifyRunEnd =
  forM_ [False, True] $ \started -> do
    let expect label expected result = assertEq (label <> ", work started " <> show started) expected (classifyRunEnd started result)
        failing = if started then "failed" else "early-exit"
        left :: (Exception e) => e -> Either SomeException ()
        left = Left . toException
    expect "success" (RunEnd 0 "completed" Nothing) (Right ())
    expect "ExitSuccess" (RunEnd 0 "completed" Nothing) (left ExitSuccess)
    expect "interrupt" (RunEnd 130 "interrupted" Nothing) (left UserInterrupt)
    expect "RunFailure" (RunEnd 1 failing (Just "branch is ahead")) (left (RunFailure "branch is ahead"))
    expect "ExitFailure" (RunEnd 3 failing (Just "exited with status 3")) (left (ExitFailure 3))
    expect "IOException" (RunEnd 1 "crashed" (Just "user error (boom)")) (left (userError "boom"))
    expect "ErrorCall" (RunEnd 1 "crashed" (Just "impossible")) (left (ErrorCallWithLocation "impossible" "CallStack (from HasCallStack)"))

testFooterWorkStarted :: IO ()
testFooterWorkStarted = do
  (_, early) <- recordBody $ \m -> do
    void (mSpanStart m "package" [])
    throwIO (RunFailure "refused")
  earlyFooter <- footerOf early
  assertEq "a package span is not work" (Just "early-exit") (textField "outcome" earlyFooter)
  (_, late) <- recordBody $ \m -> do
    mWorkStarted m
    throwIO (RunFailure "1 package failed: dev-util/foo")
  lateFooter <- footerOf late
  assertEq "failed after the marker" (Just "failed") (textField "outcome" lateFooter)
  assertEq "reason" (Just "1 package failed: dev-util/foo") (textField "reason" lateFooter)

testFooterCrash :: IO ()
testFooterCrash = do
  (r, evs) <- recordBody (\_ -> void (BS.readFile "/nonexistent/mndz"))
  assertTrue "rethrown" (isJust (thrown r :: Maybe IOException))
  footer <- footerOf evs
  assertEq "crashed" (Just "crashed") (textField "outcome" footer)
  assertEq "status" (Just 1) (intField "exit_status" footer)
  assertEq "text" (T.pack . show <$> (thrown r :: Maybe IOException)) (textField "reason" footer)
  -- 'show' of an error call includes its call stack.
  (_, errEvs) <- recordBody (\_ -> error "impossible")
  errFooter <- footerOf errEvs
  assertEq "no call stack" (Just "impossible") (textField "reason" errFooter)

data Unshowable = Unshowable

instance Show Unshowable where
  show _ = error "cannot be shown"

instance Exception Unshowable

testFooterUnshowable :: IO ()
testFooterUnshowable = do
  (r, evs) <- recordBody (\_ -> throwIO Unshowable)
  assertTrue "original rethrown" (case thrown r of Just Unshowable -> True; Nothing -> False)
  footer <- footerOf evs
  assertEq "crashed" (Just "crashed") (textField "outcome" footer)
  assertEq "fixed text" (Just "unknown failure (it has no readable text)") (textField "reason" footer)
  (_, blank) <- recordBody (\_ -> throwIO (RunFailure ""))
  blankFooter <- footerOf blank
  assertEq "never empty" (Just "unknown failure (it has no readable text)") (textField "reason" blankFooter)

testFooterNoReason :: IO ()
testFooterNoReason = do
  let bodies =
        [ ("completed", \_ -> pure ()),
          ("interrupted", \m -> mWorkStarted m >> throwIO UserInterrupt),
          ("interrupted", \m -> mAbandonRunEnd m >> throwIO (RunFailure "too late"))
        ]
  forM_ bodies $ \(outcome, body) -> do
    (_, evs) <- recordBody body
    footer <- footerOf evs
    assertEq "outcome" (Just outcome) (textField "outcome" footer)
    assertEq "no reason" Nothing (field "reason" footer)

testFooterInterrupted :: IO ()
testFooterInterrupted = do
  (r, evs) <- runRecorded $ \m -> do
    mEnterPhase m "mutate"
    void (mSpanStart m "package" [])
    throwIO UserInterrupt
  assertEq "interrupt passes through" (Left (ByAsync UserInterrupt)) r
  footer <- footerOf evs
  assertEq "outcome" (Just (String "interrupted")) (field "outcome" footer)
  assertEq "phase" (Just (String "mutate")) (field "last_phase" footer)

testInterruptEvents :: IO ()
testInterruptEvents = do
  (_, evs) <- runRecorded $ \m -> do
    recordPress m SigInt 1
    recordPress m SigInt 2
    recordPress m SigHup 3
  let presses = [(field "signal" e, field "count" e) | e <- evs, evKind e == "interrupt"]
  assertEq
    "signal and count, in order"
    [(Just (String "INT"), Just (Number 1)), (Just (String "INT"), Just (Number 2)), (Just (String "HUP"), Just (Number 3))]
    presses
  assertTrue "each has t_ns" (all (isJust . field "t_ns") [e | e <- evs, evKind e == "interrupt"])
  case take 1 evs of
    [header] -> assertEq "schema unchanged" (Just 4) (intField "schema" header)
    _ -> assertFailure "no header"

testFooterShutdown :: IO ()
testFooterShutdown = do
  forM_ [Nothing, Just "complete", Just "skipped-cleanup", Just "abandoned"] $ \source -> do
    (_, evs) <- runRecorded $ \m -> do
      for_ source (mShutdownSource m . pure)
      void (mSpanStart m "package" [])
      throwIO UserInterrupt
    footer <- footerOf evs
    assertEq "outcome" (Just (String "interrupted")) (field "outcome" footer)
    assertEq ("shutdown from " <> show source) (Just (String (fromMaybe "complete" source))) (field "shutdown" footer)

testFooterNoShutdown :: IO ()
testFooterNoShutdown = do
  (_, done) <- runRecorded (\m -> mShutdownSource m (pure "skipped-cleanup"))
  footer <- footerOf done
  assertEq "completed" (Just (String "completed")) (field "outcome" footer)
  assertEq "no shutdown" Nothing (field "shutdown" footer)
  (_, failed) <- runRecorded (\m -> mShutdownSource m (pure "complete") >> throwIO (ExitFailure 1))
  failedFooter <- footerOf failed
  assertEq "no shutdown on a failed run" Nothing (field "shutdown" failedFooter)

testFooterAbandoned :: IO ()
testFooterAbandoned = do
  (_, evs) <- runRecorded $ \m -> do
    void (mSpanStart m "package" [])
    mBump m "check_cache.hits" 2
    mAbandonRunEnd m
    -- The process would exit here; whatever is written later is dropped.
    mEvent m "sample" []
    throwIO UserInterrupt
  footer <- footerOf evs
  assertEq "exit status" (Just 130) (intField "exit_status" footer)
  assertEq "outcome" (Just (String "interrupted")) (field "outcome" footer)
  assertEq "abandoned" (Just (String "abandoned")) (field "shutdown" footer)
  assertTrue "counters kept" (isJust (field "counters" footer))

testFooterInterruptSamplerStart :: IO ()
testFooterInterruptSamplerStart = do
  (r, evs) <- runRecordedWith (\_ -> throwIO UserInterrupt) (\_ -> pure ())
  assertEq "interrupt passes through" (Left (ByAsync UserInterrupt)) r
  assertEq "header first" ["run_start"] (map evKind (take 1 evs))
  footer <- footerOf evs
  assertEq "outcome" (Just (String "interrupted")) (field "outcome" footer)

testTrySync :: IO ()
testTrySync = do
  sync <- trySync (throwIO (userError "boom") :: IO ())
  assertTrue "sync caught" (either (const True) (const False) sync)
  async <- try @AsyncException (trySync (throwIO UserInterrupt :: IO ()))
  assertEq "async rethrown" (Left UserInterrupt) (void async)

testFooterCounters :: IO ()
testFooterCounters = do
  (_, evs) <- runRecorded $ \m -> do
    mWorkStarted m
    mBump m "check_cache.hits" 2
    mBump m "check_cache.hits" 3
    mSetCounter m "image" (String "reused")
    throwIO (ExitFailure 1)
  footer <- footerOf evs
  assertEq "late failure" (Just (String "failed")) (field "outcome" footer)
  case field "counters" footer of
    Just (Object cs) -> do
      assertEq "summed" (Just (Number 5)) (KM.lookup "check_cache.hits" cs)
      assertEq "set" (Just (String "reused")) (KM.lookup "image" cs)
    other -> assertFailure ("counters: " <> show other)

------------------------------------------------------------------------
-- Redaction
------------------------------------------------------------------------

-- | The kernel reports the same CPU times through @times@, in clock ticks. A
-- value read between two @times@ calls lies between theirs, within one tick.
testCpuTime :: RusageWho -> IO ()
testCpuTime who = do
  tickMicros <- (1_000_000 `div`) . fromInteger <$> getSysVar ClockTick
  let ticks t = case who of
        RusageSelf -> (fromEnum (userTime t), fromEnum (systemTime t))
        RusageChildren -> (fromEnum (childUserTime t), fromEnum (childSystemTime t))
      useTime n = case who of
        RusageSelf -> void (evaluate (foldl' (+) n [1 .. 5_000_000]))
        RusageChildren -> void (readProcessWithExitCode "/bin/sh" ["-c", "i=0; while [ $i -lt 100000 ]; do i=$((i+1)); done"] "")
      -- Swapped fields show only when the two times are clearly apart.
      useTimeUntilApart n = do
        useTime n
        (user, system) <- ticks <$> getProcessTimes
        when (abs (user - system) < 10) (useTimeUntilApart (n + 1))
      within name before after micros =
        assertTrue
          (name <> ": " <> show micros <> " us between " <> show before <> " and " <> show after <> " ticks")
          (toInteger micros >= toInteger (before - 1) * tickMicros && toInteger micros <= toInteger (after + 1) * tickMicros)
  useTimeUntilApart (0 :: Int)
  (user0, system0) <- ticks <$> getProcessTimes
  usage <- getRusage who
  (user1, system1) <- ticks <$> getProcessTimes
  case usage of
    Nothing -> assertFailure "getrusage failed"
    Just ru -> do
      within "user" user0 user1 (ruUserMicros ru)
      within "system" system0 system1 (ruSystemMicros ru)

-- | Only a loose lower bound: the kernel keeps this value and @VmHWM@ in
-- separate counters, and a process keeps the peak of the program it replaced.
testPeakMemory :: IO ()
testPeakMemory = do
  status <- readFile "/proc/self/status"
  hwm <- case [read n | l <- lines status, ["VmHWM:", n, "kB"] <- [words l]] of
    [n] -> pure (n :: Integer)
    _ -> assertFailure "no VmHWM in /proc/self/status"
  usage <- getRusage RusageSelf
  case usage of
    Nothing -> assertFailure "getrusage failed"
    Just ru ->
      assertTrue
        ("peak " <> show (ruMaxRssKiB ru) <> " KiB, VmHWM " <> show hwm <> " KiB")
        (2 * toInteger (ruMaxRssKiB ru) >= hwm)

testRedaction :: IO ()
testRedaction = do
  assertEq "replace all" "a <redacted> b <redacted>" (redactSecrets ["ghp_x"] "a ghp_x b ghp_x")
  assertEq "empty secret ignored" "abc" (redactSecrets [""] "abc")
  (args, evs) <- withRecorded $ \m -> do
    mAddSecret m "github_pat_SECRET"
    redactArgs m ["https://x-access-token:github_pat_SECRET@github.com/o/r", "plain"]
  assertEq
    "argv redacted"
    ["https://x-access-token:<redacted>@github.com/o/r", "plain"]
    args
  assertTrue "no env key in any event" (not (any (KM.member "env") evs))
  noop <- redactArgs noopMetrics ["github_pat_SECRET"]
  assertEq "noop redactor is identity" ["github_pat_SECRET"] noop

testCleanRecordedText :: IO ()
testCleanRecordedText = do
  let secret = "ghp_abcdef"
      clean = cleanRecordedText (redactSecrets [secret])
      filler n = T.replicate n "x"
  assertEq "redacted" "token <redacted> refused" (clean "token ghp_abcdef refused")
  assertEq "split by a colour code" "token <redacted> refused" (clean "token ghp_\ESC[31mabcdef\ESC[0m refused")
  let crossing = clean (filler 4090 <> secret <> filler 100)
  assertTrue "no part of a secret at the cut" (not ("ghp" `T.isInfixOf` crossing))
  assertTrue "cut inside the replacement" ("x<redac... [" `T.isInfixOf` crossing)
  assertEq "colour codes go, line breaks stay" "one\ntwo\n" (clean "\ESC[1;31mone\ESC[0m\ntwo\n")
  assertEq "marker" (filler 4096 <> "... [904 more characters]") (clean (filler 5000))
  assertEq "at the limit" (filler 4096) (clean (filler 4096))

testReasonRedaction :: IO ()
testReasonRedaction = do
  let key = mkPackageKey "dev-util" "foo"
  (_, evs) <- recordBody $ \m -> do
    mAddSecret m "ghp_abcdef"
    instrumentMultiHandle m "Updating packages" noopMultiHandle $ \mh -> do
      mhStart mh key
      mhFail mh key "push with ghp_abcdef refused"
    throwIO (RunFailure "push with ghp_abcdef refused")
  pkg <- firstId "package" evs
  assertEq "span reason" (Just (String "push with <redacted> refused")) (field "reason" (spanEndAttrs evs pkg))
  footer <- footerOf evs
  assertEq "run reason" (Just "push with <redacted> refused") (textField "reason" footer)

------------------------------------------------------------------------
-- Log events
------------------------------------------------------------------------

logEvents :: [Event] -> [(Maybe Text, Maybe Text)]
logEvents evs = [(textField "level" e, textField "message" e) | e <- evs, evKind e == "log"]

testLogEvents :: IO ()
testLogEvents = do
  (_, evs) <- withRecorded $ \m -> do
    mAddSecret m "ghp_abcdef"
    usingLoggerT (recordLogEvents m) $ do
      logError "\ESC[31mfetch\ESC[0m with ghp_abcdef failed\nsecond line"
      logWarning "cache is stale"
      logInfo "not recorded"
      logDebug "not recorded"
  assertEq
    "errors and warnings, in order"
    [ (Just "error", Just "fetch with <redacted> failed\nsecond line"),
      (Just "warning", Just "cache is stale")
    ]
    (logEvents evs)

testLogEventFailure :: IO ()
testLogEventFailure = do
  shown <- newIORef []
  let broken = noopMetrics {mEvent = \_ _ -> throwIO (userError "recorder broke")}
      sink = LogAction (\msg -> modifyIORef' shown (<> [msgText msg]))
  usingLoggerT (recordLogEvents broken <> sink) (logWarning "still shown")
  assertEq "the operator's logger still runs" ["still shown"] =<< readIORef shown

testLogEventHeld :: IO ()
testLogEventHeld = do
  let key = mkPackageKey "dev-util" "foo"
      stepPanel cfg act = void (withStepProgress cfg 1 (\sh -> runProgressStep sh "checking" (Right <$> act :: IO (Either Text ()))))
      multiPanel cfg act = withMultiProgress cfg "Checking packages" 1 (\mh -> mhStart mh key >> act)
  forM_ [stepPanel, multiPanel] $ \panel ->
    withSystemTempDirectory "mndz-held-log-" $ \tmp -> do
      out <- openBinaryFile (tmp </> "panel") WriteMode
      shown <- newIORef []
      hold <- mkLogHold
      let plain = holdingLogger hold (LogAction (\msg -> modifyIORef' shown (<> [msgText msg])))
      cfg0 <- mkProgressConfig True Cmd.ColorOff hold plain
      (_, evs) <- withRecorded $ \m -> do
        let cfg = cfg0 {pcHandle = out, pcMetrics = m, pcLogger = recordLogEvents m <> plain}
        panel cfg $ do
          usingLoggerT (pcLogger cfg) (logWarning "deferred")
          assertEq "held while the panel is open" [] =<< readIORef shown
      hClose out
      assertEq "shown once" ["deferred"] =<< readIORef shown
      assertEq "recorded once" [(Just "warning", Just "deferred")] (logEvents evs)
      let loggedAt = [t | e <- evs, evKind e == "log", Just t <- [intField "t_ns" e]]
          closedAt = [t | e <- evs, evKind e == "span_end", Just t <- [intField "t_ns" e]]
          kinds = map evKind evs
      assertTrue "logged before the panel's spans closed" (and [a <= b | a <- loggedAt, b <- closedAt])
      assertTrue "and written before them" ("span_end" `notElem` takeWhile (/= "log") kinds)

testLogEventQuiet :: IO ()
testLogEventQuiet = do
  hold <- mkLogHold
  let quiet = mkLogger Cmd.Error Cmd.ColorOff hold
  (_, evs) <- withRecorded $ \m -> usingLoggerT (recordLogEvents m <> quiet) (logWarning "hidden")
  assertEq "recorded" [(Just "warning", Just "hidden")] (logEvents evs)

------------------------------------------------------------------------
-- Progress-derived spans
------------------------------------------------------------------------

testMultiHandleSpans :: IO ()
testMultiHandleSpans = do
  let key = mkPackageKey "dev-util" "foo"
  (_, evs) <- withRecorded $ \m ->
    instrumentMultiHandle m "Updating packages" noopMultiHandle $ \mh -> do
      mhStart mh key
      mhStatus mh key "fetching"
      mhComplete mh key "fetching"
      mhStatus mh key "vendoring"
      mhSkip mh key "already current"
  let starts = spanStarts evs
  assertEq "three spans" 3 (length starts)
  case starts of
    [(p, _, "package", pa), (s1, ps1, "step", _), (s2, ps2, "step", _)] -> do
      assertEq "package attr" (Just (String "dev-util/foo")) (KM.lookup "package" pa)
      assertEq "step 1 under package" (Just p) ps1
      assertEq "step 2 under package" (Just p) ps2
      assertEq "package skip" (Just "skip") (spanEndOutcome evs p)
      assertEq "step 1 ok" (Just "ok") (spanEndOutcome evs s1)
      assertEq "last step skip" (Just "skip") (spanEndOutcome evs s2)
    other -> assertFailure ("unexpected spans: " <> show [(a, b, c) | (a, b, c, _) <- other])

-- | A package that ends before it starts still leaves its reason.
testUnstartedSpans :: IO ()
testUnstartedSpans = do
  let key = mkPackageKey "dev-util"
  (_, evs) <- withRecorded $ \m ->
    instrumentMultiHandle m "Updating packages" noopMultiHandle $ \mh -> do
      mhFail mh (key "hk") "image build failed"
      mhSkip mh (key "mise") "not outdated"
      mhStart mh (key "foo")
      mhFail mh (key "foo") "manifest failed"
      mhFail mh (key "foo") "second failure"
      mhFail mh (key "hk") "second failure"
  assertEq
    "one span per package, with its first outcome"
    [ (Just (String "dev-util/hk"), Just "fail", Just (String "image build failed")),
      (Just (String "dev-util/mise"), Just "skip", Just (String "not outdated")),
      (Just (String "dev-util/foo"), Just "fail", Just (String "manifest failed"))
    ]
    [ (KM.lookup "package" attrs, spanEndOutcome evs sid, field "reason" (spanEndAttrs evs sid))
    | (sid, _, "package", attrs) <- spanStarts evs
    ]

testDisabledStepSpans :: IO ()
testDisabledStepSpans = do
  hold <- mkLogHold
  cfg <- mkProgressConfig False Cmd.ColorOff hold (LogAction (\_ -> pure ()))
  (results, evs) <- withRecorded $ \m ->
    withStepProgress cfg {pcMetrics = m} 2 $ \progress -> do
      first <- runProgressStep progress "initial check" (pure (Right (42 :: Int) :: Either String Int))
      second <- runProgressStep progress "second check" (pure (Left "failed" :: Either String ()))
      pure (first, second)
  assertEq "work results" (Right 42, Left "failed") results
  case spanStarts evs of
    [(phase, _, "steps", _), (first, p1, "step", a1), (second, p2, "step", a2)] -> do
      assertEq "step parents" (Just phase, Just phase) (p1, p2)
      assertEq "first label" (Just (String "initial check")) (KM.lookup "step" a1)
      assertEq "second label" (Just (String "second check")) (KM.lookup "step" a2)
      assertEq "first outcome" (Just "ok") (spanEndOutcome evs first)
      assertEq "second outcome" (Just "fail") (spanEndOutcome evs second)
    other -> assertFailure ("unexpected spans: " <> show other)

testPromptSpan :: IO ()
testPromptSpan = do
  hold <- mkLogHold
  pcfg0 <- mkProgressConfig False Cmd.ColorOff hold (LogAction (\_ -> pure ()))
  (_, evs) <- withRecorded $ \m -> do
    let pcfg = pcfg0 {pcMetrics = m}
    pauseActivePanel pcfg
    resumeActivePanel pcfg
  case spanStarts evs of
    [(sid, _, "prompt", attrs)] -> do
      assertEq "interactive" (Just (Bool True)) (KM.lookup "interactive" attrs)
      assertEq "closed" (Just "ok") (spanEndOutcome evs sid)
    other -> assertFailure ("unexpected spans: " <> show [(a, b, c) | (a, b, c, _) <- other])

testSlotWait :: IO ()
testSlotWait = do
  (_, evs) <- withRecorded $ \m ->
    void $
      mapConcurrentlyN m 1 (\_ -> withSpan m "work" [] (threadDelay 60_000)) [1, 2 :: Int]
  let waits = idsNamed "slot.wait" evs
      works = idsNamed "work" evs
      endsOf = mapMaybe (spanEndT evs)
      durOf sid = (-) <$> spanEndT evs sid <*> spanStartT evs sid
      longWaits = [w | w <- waits, Just d <- [durOf w], d >= 30_000_000]
  assertEq "two waits (one per job)" 2 (length waits)
  -- The blocked job's wait lasts most of the other job's 60 ms run and ends
  -- only after that run released the slot.
  case longWaits of
    [w] ->
      assertTrue
        "wait ends after the other run"
        (maybe False (>= minimum (endsOf works)) (spanEndT evs w))
    other -> assertFailure ("expected one long wait, got " <> show (mapMaybe durOf other))
  assertTrue
    "kind jobs with capacity 1"
    ( all
        (\(_, _, _, a) -> KM.lookup "kind" a == Just (String "jobs") && KM.lookup "capacity" a == Just (Number 1))
        [s | s@(_, _, "slot.wait", _) <- spanStarts evs]
    )

-- | Check and plan fan-out waits are kind @net@ with the net jobs capacity;
-- execution waits keep kind @jobs@ with the jobs capacity.
testSlotWaitKinds :: IO ()
testSlotWaitKinds = do
  let kindsOf evs = [(KM.lookup "kind" a, KM.lookup "capacity" a) | (_, _, "slot.wait", a) <- spanStarts evs]
      work m _ = withSpan m "work" [] (threadDelay 5_000)
  (_, netEvs) <- withRecorded $ \m -> void $ mapConcurrentlyKind "net" m 3 (work m) [1 .. 4 :: Int]
  (_, jobEvs) <- withRecorded $ \m -> void $ mapConcurrentlyN m 2 (work m) [1 .. 4 :: Int]
  assertEq "net fan-out waits" (replicate 4 (Just (String "net"), Just (Number 3))) (kindsOf netEvs)
  assertEq "execution waits" (replicate 4 (Just (String "jobs"), Just (Number 2))) (kindsOf jobEvs)

------------------------------------------------------------------------
-- Process measurement
------------------------------------------------------------------------

execReq :: FilePath -> [String] -> ProcessRequest
execReq c as =
  ProcessRequest
    { prMode = ExecCmd c as,
      prCwd = Nothing,
      prEnv = Nothing,
      prStdin = "",
      prMeasure = Timed
    }

cannedResult :: ProcessResult
cannedResult =
  ProcessResult
    { prExitCode = ExitFailure 2,
      prStdout = "out\n",
      prStderr = "x\n"
    }

-- | Fake inner runner: records requests and writes @timeBody@ to the @-o@
-- file of a GNU time invocation.
fakeInner :: BS.ByteString -> IO (ProcessRequest -> IO ProcessResult, IO [ProcessRequest])
fakeInner timeBody = do
  seen <- newIORef []
  let run req = do
        atomicModifyIORef' seen (\xs -> (xs <> [req], ()))
        case prMode req of
          ExecCmd "/usr/bin/time" ("-o" : file : _) -> BS.writeFile file timeBody
          _ -> pure ()
        pure cannedResult
  pure (run, readIORef seen)

validTime :: BS.ByteString
validTime =
  "{\"wall_s\":0.50,\"user_s\":0.10,\"sys_s\":0.02,\"cpu_pct\":\"24%\",\"max_rss_kb\":3712,\
  \\"major_faults\":0,\"minor_faults\":193,\"swaps\":0,\"invol_ctx\":1,\"vol_ctx\":0,\
  \\"fs_in\":0,\"fs_out\":0,\"exit\":2}"

-- | Run one request through 'timedRunner' over a fake inner runner.
runTimed ::
  BS.ByteString ->
  ProcessRequest ->
  IO (ProcessResult, [ProcessRequest], [Event], [FilePath])
runTimed body req = do
  (inner, seen) <- fakeInner body
  ((res, left), evs) <- withRecorded $ \m -> do
    r <- timedRunner m inner req
    files <- maybe (pure []) listDirectory (mTimeDir m)
    pure (r, files)
  reqs <- seen
  pure (res, reqs, evs, left)

procSpan :: [Event] -> IO (Int, Event)
procSpan evs = case [(sid, a) | (sid, _, "proc", a) <- spanStarts evs] of
  [one] -> pure one
  other -> assertFailure ("expected one proc span, got " <> show (length other))

testTimedRewrite :: IO ()
testTimedRewrite = do
  (res, reqs, evs, _) <- runTimed validTime (execReq "sh" ["-c", "x"])
  assertEq "result unchanged" cannedResult res
  (sid, attrs) <- procSpan evs
  case reqs of
    [ProcessRequest {prMode = ExecCmd timeCmd (o : file : rest)}] -> do
      assertEq "time binary" "/usr/bin/time" timeCmd
      assertEq "-o" "-o" o
      assertTrue "file named by span id and command" ((show sid <> "-sh.json") `isSuffixOfS` file)
      assertEq
        "rest of argv"
        ["--quiet", "-f", timeFormat, "--", "sh", "-c", "x"]
        rest
    other -> assertFailure ("unexpected inner requests: " <> show other)
  assertEq "cmd attr" (Just (String "sh")) (KM.lookup "cmd" attrs)
  let end = spanEndAttrs evs sid
  assertEq "exit attr" (Just (Number 2)) (KM.lookup "exit" end)
  assertEq "stdout bytes" (Just (Number 4)) (KM.lookup "stdout_bytes" end)
  assertEq "stderr bytes" (Just (Number 2)) (KM.lookup "stderr_bytes" end)
  assertEq "fail outcome" (Just "fail") (spanEndOutcome evs sid)
  where
    isSuffixOfS suf str = reverse suf == take (length suf) (reverse str)

testTimedShell :: IO ()
testTimedShell = do
  (_, reqs, _, _) <- runTimed validTime (execReq "unused" []) {prMode = ShellCmd "echo hi"}
  case reqs of
    [ProcessRequest {prMode = ExecCmd "/usr/bin/time" args}] ->
      assertEq "shell argv" ["--", "/bin/sh", "-c", "echo hi"] (dropWhile (/= "--") args)
    other -> assertFailure ("unexpected inner requests: " <> show other)

testTimedMissingTool :: IO ()
testTimedMissingTool = do
  let req = execReq "mndz-no-such-tool-xyz" ["--flag"]
  (res, reqs, evs, _) <- runTimed validTime req
  assertEq "inner got the original request" [req] reqs
  assertEq "result unchanged" cannedResult res
  (sid, _) <- procSpan evs
  assertTrue "marked unwrapped" (KM.member "unwrapped" (spanEndAttrs evs sid))

testTimedIngest :: IO ()
testTimedIngest = do
  (_, _, evs, left) <- runTimed validTime (execReq "sh" [])
  assertEq "time dir empty" [] left
  (sid, _) <- procSpan evs
  case KM.lookup "time" (spanEndAttrs evs sid) of
    Just (Object t) -> do
      assertEq "max_rss_kb" (Just (Number 3712)) (KM.lookup "max_rss_kb" t)
      assertEq "cpu_pct string" (Just (String "24%")) (KM.lookup "cpu_pct" t)
    other -> assertFailure ("time object: " <> show other)

testTimedMalformed :: IO ()
testTimedMalformed = do
  (_, _, evs, left) <- runTimed "Command terminated by signal 9" (execReq "sh" [])
  assertEq "file kept" 1 (length left)
  (sid, _) <- procSpan evs
  let end = spanEndAttrs evs sid
  assertTrue "time_parse_error" (KM.member "time_parse_error" end)
  assertTrue "no time object" (not (KM.member "time" end))
  (_, _, evsEmpty, leftEmpty) <- runTimed "" (execReq "sh" [])
  assertEq "empty file kept" 1 (length leftEmpty)
  (sidE, _) <- procSpan evsEmpty
  assertTrue "empty parse error" (KM.member "time_parse_error" (spanEndAttrs evsEmpty sidE))

testTimedPassThrough :: IO ()
testTimedPassThrough = do
  let lifecycle = (execReq "docker" ["create", "img"]) {prMeasure = Lifecycle}
      untimed = (execReq "sh" []) {prMeasure = Untimed}
  (_, reqsL, evsL, _) <- runTimed validTime lifecycle
  assertEq "lifecycle unwrapped" [lifecycle] reqsL
  assertEq "lifecycle no proc span" [] [n | (_, _, n, _) <- spanStarts evsL]
  (_, reqsU, _, _) <- runTimed validTime untimed
  assertEq "untimed unwrapped" [untimed] reqsU
  (inner, seen) <- fakeInner validTime
  _ <- timedRunner noopMetrics inner (execReq "sh" [])
  reqsN <- seen
  assertEq "recording off: unwrapped" [execReq "sh" []] reqsN

testTimedInteractive :: IO ()
testTimedInteractive = do
  (_, reqs, evs, left) <-
    runTimed validTime (execReq "sh" ["-c", "x"]) {prMeasure = TimedInteractive}
  case reqs of
    [ProcessRequest {prMode = ExecCmd "/usr/bin/time" ("-o" : file : _)}] ->
      assertTrue "json time file" (".json" `isSuffixOf` file)
    other -> assertFailure ("unexpected inner requests: " <> show other)
  assertEq "time dir empty" [] left
  (sid, attrs) <- procSpan evs
  assertEq "interactive" (Just (Bool True)) (KM.lookup "interactive" attrs)
  assertTrue "time object" (KM.member "time" (spanEndAttrs evs sid))
  (_, _, evsPlain, _) <- runTimed validTime (execReq "sh" ["-c", "x"])
  (_, plainAttrs) <- procSpan evsPlain
  assertEq "Timed has no interactive key" Nothing (KM.lookup "interactive" plainAttrs)

testTimedInteractiveMissingTool :: IO ()
testTimedInteractiveMissingTool = do
  let req =
        (execReq "mndz-no-such-tool-xyz" [])
          { prEnv = Just [("PATH", "")],
            prMeasure = TimedInteractive
          }
  plain <- try @IOException (productionCommandRunner req)
  timed <- try @IOException $ do
    (res, _) <- withRecorded $ \m -> timedRunner m productionCommandRunner req
    pure res
  case (plain, timed) of
    (Left a, Left b) -> assertEq "same failure" (show a) (show b)
    _ -> assertFailure "expected IOException from both runners"

-- | A time for @sleep@ that only this test process uses. The tests below look
-- for leftovers with @pgrep -f@, which searches every process on the host, so
-- a fixed time would also match the @sleep@ of another run.
ownSleepTime :: Int -> IO String
ownSleepTime seconds = do
  pid <- getProcessID
  pure (show seconds <> "." <> show pid)

-- | A real GNU time wrapper around a real long-running child, interrupted the
-- way Ctrl-C reaches the program (@UserInterrupt@ in the running thread).
testTimedInterrupted :: IO ()
testTimedInterrupted = do
  marker <- ownSleepTime 7313
  let req = (execReq "sleep" [marker]) {prMeasure = TimedInteractive}
  (r, evs) <- withRecorded $ \m -> do
    done <- newEmptyMVar
    tid <- forkIO (try @SomeException (timedRunner m productionCommandRunner req) >>= putMVar done)
    threadDelay 500000
    throwTo tid UserInterrupt
    takeMVar done
  case r of
    Left e -> assertEq "interrupt propagates" (Just UserInterrupt) (fromException e)
    Right _ -> assertFailure "expected the interrupt to propagate"
  (sid, attrs) <- procSpan evs
  assertEq "interactive" (Just (Bool True)) (KM.lookup "interactive" attrs)
  assertEq "span ends fail" (Just "fail") (spanEndOutcome evs sid)
  assertTrue "error recorded" (KM.member "error" (spanEndAttrs evs sid))
  (code, _, _) <- readProcessWithExitCode "pgrep" ["-f", "sleep " <> marker <> "$"] ""
  assertEq "no child left running" (ExitFailure 1) code

testTimedMarker :: IO ()
testTimedMarker = do
  let req = (execReq "sh" []) {prEnv = Just [("KEEP", "1")]}
  (_, reqs, _, _) <- runTimed validTime req
  case reqs of
    [ProcessRequest {prEnv = Just env1}] -> do
      assertEq "original env kept" (Just "1") (lookup "KEEP" env1)
      assertTrue "marker names the time file" (maybe False (".json" `isSuffixOf`) (lookup requestMarkerVar env1))
    other -> assertFailure ("unexpected inner requests: " <> show other)
  (_, reqsInherit, _, _) <- runTimed validTime (execReq "sh" [])
  let markers requests = [value | ProcessRequest {prEnv = Just env} <- requests, Just value <- [lookup requestMarkerVar env]]
  assertTrue "cancellation markers distinguish identical spans across runs" (markers reqs /= markers reqsInherit)
  case reqsInherit of
    [ProcessRequest {prEnv = Just env1}] -> do
      assertTrue "inherited env carried over" (any ((== "PATH") . fst) env1)
      assertTrue "marker present" (any ((== requestMarkerVar) . fst) env1)
    other -> assertFailure ("unexpected inner requests: " <> show other)

-- | Reaping is for interrupted requests only: a request that completes may
-- legitimately leave a background process behind.
testTimedNoReapOnSuccess :: IO ()
testTimedNoReapOnSuccess = do
  marker <- ownSleepTime 7314
  let req = execReq "sh" ["-c", "sleep " <> marker <> " >/dev/null 2>&1 & exit 0"]
      leftover = "sleep " <> marker <> "$"
  (_, _) <- withRecorded $ \m -> timedRunner m productionCommandRunner req
  threadDelay 200000
  (code, _, _) <- readProcessWithExitCode "pgrep" ["-f", leftover] ""
  void (readProcessWithExitCode "pkill" ["-f", leftover] "")
  assertEq "background process still running" ExitSuccess code

testTimedRedaction :: IO ()
testTimedRedaction = do
  (inner, _) <- fakeInner validTime
  let req =
        (execReq "sh" ["-c", "git push https://x:github_pat_SECRET@github.com/o/r"])
          { prEnv = Just [("GITHUB_TOKEN", "github_pat_SECRET"), ("PATH", "/bin:/usr/bin")]
          }
  (_, evs) <- withRecorded $ \m -> do
    mAddSecret m "github_pat_SECRET"
    timedRunner m inner req
  (_, attrs) <- procSpan evs
  assertEq
    "redacted argv"
    (Just (toJSONList ["-c", "git push https://x:<redacted>@github.com/o/r"]))
    (KM.lookup "args" attrs)
  assertTrue "no env key in any event or attrs" (all noEnv evs)
  where
    toJSONList = Array . foldMap (pure . String)
    noEnv e =
      not (KM.member "env" e)
        && case field "attrs" e of
          Just (Object a) -> not (KM.member "env" a)
          _ -> True

testObservedProcess :: IO ()
testObservedProcess = do
  let req = execReq "sh" ["-c", "head -c 524288 /dev/zero >&2; head -c 524288 /dev/zero; printf 'failure' >&2; exit 17", "github_pat_SECRET"]
      run m observer = do
        mAddSecret m "github_pat_SECRET"
        result <- timeout 5000000 (observeStderr observer (timedRunner m productionCommandRunner) req)
        case result of
          Nothing -> assertFailure "observer stalled a pipe"
          Just res -> do
            assertEq "exit preserved" (ExitFailure 17) (prExitCode res)
            assertEq "stdout drained" 524288 (length (prStdout res))
            assertTrue "diagnostic retained" ("failure" `isSuffixOf` prStderr res)
      slow _ = threadDelay 10000000
      failed _ = throwIO (userError "bad observer")
  run noopMetrics slow
  run noopMetrics failed
  (_, events) <- withRecorded $ \m -> run m failed
  (sid, attrs) <- procSpan events
  let end = spanEndAttrs events sid
  assertEq "exact stdout bytes" (Just (Number 524288)) (KM.lookup "stdout_bytes" end)
  assertEq "exact stderr bytes" (Just (Number 524295)) (KM.lookup "stderr_bytes" end)
  assertTrue "observed argv is redacted" (not ("github_pat_SECRET" `T.isInfixOf` T.pack (show attrs)))
  assertTrue "time retained" (KM.member "time" end)
  marker <- ownSleepTime 7381
  let interrupted m = do
        ready <- newEmptyMVar
        let observe bytes = unless (BS.null bytes) (void (tryPutMVar ready ()))
            child = execReq "sh" ["-c", "sleep " <> marker <> " & echo ready >&2; wait"]
        ended <- timeout 5000000 $ withAsync (observeStderr observe (timedRunner m productionCommandRunner) child) $ \worker -> do
          takeMVar ready
          cancel worker
        assertEq "observer saw live stderr and child was cancelled" (Just ()) ended
        (code, _, _) <- readProcessWithExitCode "pgrep" ["-f", "^sleep " <> marker <> "$"] ""
        assertEq "no observed child left" (ExitFailure 1) code
  interrupted noopMetrics
  void (withRecorded interrupted)

testTimedRealBinary :: IO ()
testTimedRealBinary = do
  ((res, left), evs) <- withRecorded $ \m -> do
    r <- timedRunner m productionCommandRunner (execReq "sh" ["-c", "echo x >&2; exit 2"])
    files <- maybe (pure []) listDirectory (mTimeDir m)
    pure (r, files)
  assertEq "stderr" "x\n" (prStderr res)
  assertEq "exit 2" (ExitFailure 2) (prExitCode res)
  assertEq "time file deleted" [] left
  (sid, _) <- procSpan evs
  case KM.lookup "time" (spanEndAttrs evs sid) of
    Just (Object t) -> do
      assertTrue "wall_s numeric" (isNumber (KM.lookup "wall_s" t))
      assertTrue "max_rss_kb numeric" (isNumber (KM.lookup "max_rss_kb" t))
      assertTrue "cpu_pct string" (isString (KM.lookup "cpu_pct" t))
      assertEq "time exit" (Just (Number 2)) (KM.lookup "exit" t)
    other -> assertFailure ("time object: " <> show other)
  where
    isNumber = \case
      Just (Number _) -> True
      _ -> False
    isString = \case
      Just (String _) -> True
      _ -> False

-- | Fake inner runner for git: writes @validTime@ for GNU time wrappers and
-- succeeds with @true@ on stdout.
fakeGitInner :: ProcessRequest -> IO ProcessResult
fakeGitInner req = do
  case prMode req of
    ExecCmd "/usr/bin/time" ("-o" : file : _) -> BS.writeFile file validTime
    _ -> pure ()
  pure ProcessResult {prExitCode = ExitSuccess, prStdout = "true\n", prStderr = ""}

testGitProcSpans :: IO ()
testGitProcSpans = do
  ((inside, dirty, pushed), evs) <- withRecorded $ \m -> do
    let run = timedRunner m fakeGitInner
    i <- isGitWorkTree run "/repo"
    d <- pathsDirty run "/repo" ["README"]
    p <- gitPush run "/repo"
    pure (i, d, p)
  assertTrue "work tree" inside
  assertEq "dirty from stdout" (Right True) dirty
  assertEq "push ok" (Right ()) pushed
  let gitSpans = [(sid, a) | (sid, _, "proc", a) <- spanStarts evs, KM.lookup "cmd" a == Just (String "git")]
  assertEq "three git spans" 3 (length gitSpans)
  case gitSpans of
    [(s1, a1), _, (s3, pushAttrs)] -> do
      assertEq "rev-parse exit 0" (Just (Number 0)) (KM.lookup "exit" (spanEndAttrs evs s1))
      assertTrue "rev-parse time object" (KM.member "time" (spanEndAttrs evs s1))
      assertEq "rev-parse is not interactive" Nothing (KM.lookup "interactive" a1)
      assertEq "push is interactive" (Just (Bool True)) (KM.lookup "interactive" pushAttrs)
      assertTrue "push time object" (KM.member "time" (spanEndAttrs evs s3))
    _ -> assertFailure "unexpected git spans"

testPortageqWallClockSpan :: IO ()
testPortageqWallClockSpan = do
  (found, evs) <-
    withRecorded $ \m ->
      lookupPortageDistDirWith m (\_ _ _ -> pure (ExitSuccess, "/var/cache/distfiles\n", ""))
  assertEq "DISTDIR read" (Just "/var/cache/distfiles") found
  case [(sid, a) | (sid, _, "proc", a) <- spanStarts evs, KM.lookup "cmd" a == Just (String "portageq")] of
    [(sid, _)] -> do
      let end = spanEndAttrs evs sid
      assertEq "exit recorded" (Just (Number 0)) (KM.lookup "exit" end)
      assertTrue "no time object" (not (KM.member "time" end))
    other -> assertFailure ("expected one portageq span, got " <> show (length other))

-- | The tree resolver runs git through the shared measured runner.
testTreeGitProcSpans :: IO ()
testTreeGitProcSpans =
  withSystemTempDirectory "mndz-tree-spans-" $ \tmp -> do
    let paths = gentooTreePathsFromEnv (Just tmp) "/home/unused"
    createDirectoryIfMissing True (gtpTree paths </> ".git")
    now <- getCurrentTime
    writeFile (gtpStamp paths) (iso8601Show now <> "\n")
    (res, evs) <- withRecorded $ \m -> do
      let env =
            TreeEnv
              { tePaths = paths,
                teRun = timedRunner m fakeGitInner,
                teHttp = \_ -> pure (Left "no network in this test"),
                teNow = pure now,
                teLock = fileTreeLockOps (gtpLock paths),
                teProbe = DiskSpaceProbe (\_ -> pure (Right 0)) (\_ -> pure (Right 0)),
                teUname = "x86_64",
                teBaseEnv = [],
                teMaxAge = 6 * 60 * 60,
                teRefresh = False,
                teInfo = \_ -> pure (),
                teWarn = \_ -> pure ()
              }
      r <- resolveGentooTree env
      either (pure . Left) (\t -> Right (gentooTreeCommit t) <$ releaseGentooTree t) r
    assertEq "commit from rev-parse" (Right "true") res
    case [sid | (sid, _, "proc", a) <- spanStarts evs, KM.lookup "cmd" a == Just (String "git")] of
      [sid] -> assertTrue "git span has a time object" (KM.member "time" (spanEndAttrs evs sid))
      other -> assertFailure ("expected one git span, got " <> show (length other))

testGitArgvRedaction :: IO ()
testGitArgvRedaction = do
  (_, evs) <- withRecorded $ \m -> do
    mAddSecret m "github_pat_SECRET"
    pathsDirty (timedRunner m fakeGitInner) "/repo" ["github_pat_SECRET/file"]
  (_, attrs) <- procSpan evs
  case KM.lookup "args" attrs of
    Just (Array args) ->
      assertTrue "token redacted in git argv" (not (any (isInfixOfS "github_pat_SECRET") (mapMaybe asString (toList args))))
    other -> assertFailure ("args attr: " <> show other)
  where
    asString = \case
      String t -> Just (T.unpack t)
      _ -> Nothing
    isInfixOfS needle = T.isInfixOf (T.pack needle) . T.pack

------------------------------------------------------------------------
-- Materialize container
------------------------------------------------------------------------

dockerCfg :: Maybe FilePath -> MaterializeDockerCfg
dockerCfg timeDir =
  MaterializeDockerCfg
    { mdcImage = "example/no-time:1",
      mdcUser = "1000:1000",
      mdcRunId = sampleRunId,
      mdcJobs = 4,
      mdcOwner = Owner 4242 (Just 100),
      mdcTimeDir = timeDir,
      mdcGentooTree = "/managed/gentoo",
      mdcPriority = defaultEffectivePriority,
      mdcTeardown = plainTeardown
    }

unitRef :: MaterializeUnitRef
unitRef = MaterializeUnitRef {murCategory = "dev-util", murPackage = "crush", murPV = "0.77.0"}

unitDirsAt :: FilePath -> UnitDirs
unitDirsAt root =
  UnitDirs
    { udPath = root </> "unit",
      udOut = root </> "unit" </> "out",
      udWork = root </> "unit" </> "work"
    }

mountsOf :: [String] -> [String]
mountsOf = \case
  ("--mount" : v : rest) -> v : mountsOf rest
  (_ : rest) -> mountsOf rest
  [] -> []

testCreateArgsMount :: IO ()
testCreateArgsMount = do
  let dirs = unitDirsAt "/tmp/mndz/overlay-manager/run"
      timeDir = "/state/mndz/overlay-manager/metrics/run-update/time"
      on = materializeCreateArgs (dockerCfg (Just timeDir)) unitRef dirs
      off = materializeCreateArgs (dockerCfg Nothing) unitRef dirs
      bind p = "type=bind,src=" <> p <> ",dst=" <> p
      tree = "type=bind,src=/managed/gentoo,dst=/var/db/repos/gentoo,readonly"
  assertEq
    "recording mounts tree, work, out, time"
    [tree, bind (udWork dirs), bind (udOut dirs), bind timeDir]
    (mountsOf on)
  assertEq "opted out mounts tree, work, and out only" [tree, bind (udWork dirs), bind (udOut dirs)] (mountsOf off)
  assertTrue "image then sleep infinity last" (drop (length on - 3) on == ["example/no-time:1", "sleep", "infinity"])

testExecArgsInnerWrap :: IO ()
testExecArgsInnerWrap = do
  let req = execReq "go" ["mod", "vendor"]
      inner = "/state/time/7-dev-util_crush-go.inner.json"
      wrapped = materializeExecArgs (dockerCfg (Just "/state/time")) "sess" (Just inner) req
      plain = materializeExecArgs (dockerCfg Nothing) "sess" Nothing req
  assertEq
    "inner wrap after the container name"
    ["sess", "/usr/bin/time", "-o", inner, "--quiet", "-f", timeFormat, "--", "go", "mod", "vendor"]
    (dropWhile (/= "sess") wrapped)
  assertEq "plain exec" ["sess", "go", "mod", "vendor"] (dropWhile (/= "sess") plain)

-- | A priority that needs the container prelude.
lowPriority :: EffectivePriority
lowPriority = EffectivePriority 19 IoIdle

-- | The argv after @name@ with the priority prelude replaced by @PRELUDE@.
afterPrelude :: String -> [String] -> [String]
afterPrelude name args = case dropWhile (/= name) args of
  _ : "sh" : "-c" : _ : "mndz-priority" : rest -> "PRELUDE" : rest
  _ : rest -> rest
  [] -> []

testExecArgsPriorityOutsideTime :: IO ()
testExecArgsPriorityOutsideTime = do
  let req = execReq "go" ["mod", "vendor"]
      inner = "/state/time/7-dev-util_crush-go.inner.json"
      cfgAt t = (dockerCfg t) {mdcPriority = lowPriority}
  assertEq
    "prelude, then GNU time, then the command"
    ["PRELUDE", "/usr/bin/time", "-o", inner, "--quiet", "-f", timeFormat, "--", "go", "mod", "vendor"]
    (afterPrelude "sess" (materializeExecArgs (cfgAt (Just "/state/time")) "sess" (Just inner) req))
  assertEq "prelude without metrics" ["PRELUDE", "go", "mod", "vendor"] (afterPrelude "sess" (materializeExecArgs (cfgAt Nothing) "sess" Nothing req))

testSessionRecordedPriority :: IO ()
testSessionRecordedPriority =
  withCgroupFixture $ \roots ->
    withSystemTempDirectory "mndz-session-" $ \tmp -> do
      (run, seen) <- fakeDocker "time (GNU Time) 1.9\n"
      (result, evs) <- withRecorded $ \m ->
        withUnitMaterializeSession m roots run (dockerCfg (mTimeDir m)) {mdcPriority = lowPriority} unitRef (unitDirsAt tmp) $ \runner ->
          Right <$> runner (execReq "go" ["mod", "vendor"])
      either (assertFailure . T.unpack) (assertEq "exec ok" ExitSuccess . prExitCode) result
      reqs <- seen
      let execs = [args | ProcessRequest {prMode = ExecCmd "docker" args@("exec" : _)} <- reqs]
          wrapped = filter ("mndz-priority" `elem`) execs
      assertEq "only the workload is wrapped" 1 (length wrapped)
      let setupScripts = [T.pack script | ["exec", "--user", "0:0", _, "sh", "-c", script] <- execs]
      assertTrue "materialize session overrides jobs on the supplied image" (any (T.isInfixOf "(jobs=4;") setupScripts)
      assertTrue "setup execs unchanged" (all (\a -> "mndz-priority" `notElem` a) (filter (`notElem` wrapped) execs))
      assertTrue "GNU time follows the prelude" (take 2 (dropWhile (/= "mndz-priority") (concat wrapped)) == ["mndz-priority", "/usr/bin/time"])
      parent <- firstId "container.exec" evs
      case [a | (_, Just p, "proc", a) <- spanStarts evs, p == parent] of
        [attrs] -> assertEq "inner names go" (Just (String "go")) (KM.lookup "cmd" attrs)
        other -> assertFailure ("expected the inner proc under container.exec, got " <> show (length other))

-- | A second stop press skips the session container's @rm@.
testSessionHurried :: IO ()
testSessionHurried =
  withSystemTempDirectory "mndz-session-" $ \tmp -> do
    (run, seen) <- fakeDocker "time (GNU Time) 1.9\n"
    sd <- newShutdown
    setHurry sd
    let hurried = (dockerCfg Nothing) {mdcTeardown = plainTeardown {runTeardown = guardTeardown sd}}
    result <- withUnitMaterializeSession noopMetrics productionCgroupRoots run hurried unitRef (unitDirsAt tmp) $ \runner ->
      Right <$> runner (execReq "go" ["mod", "vendor"])
    either (assertFailure . T.unpack) (assertEq "exec ok" ExitSuccess . prExitCode) result
    reqs <- seen
    assertTrue "no rm" (null [() | ProcessRequest {prMode = ExecCmd "docker" ("rm" : _)} <- reqs])
    -- Without hurry the same session is removed.
    (run2, seen2) <- fakeDocker "time (GNU Time) 1.9\n"
    _ <- withUnitMaterializeSession noopMetrics productionCgroupRoots run2 (dockerCfg Nothing) unitRef (unitDirsAt tmp) $ \runner ->
      Right <$> runner (execReq "go" ["mod", "vendor"])
    reqs2 <- seen2
    assertTrue "removed without hurry" (not (null [() | ProcessRequest {prMode = ExecCmd "docker" ("rm" : _)} <- reqs2]))

testSmokeSessionPriority :: IO ()
testSmokeSessionPriority =
  withCgroupFixture $ \roots -> do
    (run, seen) <- fakeDocker "time (GNU Time) 1.9\n"
    (result, _) <- withRecorded $ \m ->
      withSmokeContainer m roots run (smokeCfg (mTimeDir m)) {sccPriority = lowPriority} smokeRun $ \session -> do
        _ <- ssSetup session (execReq "sh" ["-s"])
        _ <- ssExec session AsCheckUser (execReq "timeout" ["5", "true"])
        ssExec session AsRoot (execReq "emerge" ["--oneshot", "=dev-util/crush-0.101.0::mndz"])
    either (assertFailure . T.unpack) (assertEq "exec ok" ExitSuccess . prExitCode) result
    reqs <- seen
    let execs = [args | ProcessRequest {prMode = ExecCmd "docker" args@("exec" : _), prMeasure = TimedContainerExec} <- reqs]
        cmdAfter args = take 2 (dropWhile (/= "mndz-priority") args)
    case execs of
      [setup, checkExec, emerge] -> do
        assertTrue "setup has no prelude" ("mndz-priority" `notElem` setup)
        assertEq "check user exec wrapped before GNU time" ["mndz-priority", "/usr/bin/time"] (cmdAfter checkExec)
        assertEq "root exec wrapped before GNU time" ["mndz-priority", "/usr/bin/time"] (cmdAfter emerge)
        assertTrue "emerge still the measured command" ("emerge" `elem` emerge)
      other -> assertFailure ("expected three outer execs, got " <> show (length other))

testSessionMissingIonice :: IO ()
testSessionMissingIonice =
  withCgroupFixture $ \roots ->
    withSystemTempDirectory "mndz-session-" $ \tmp -> do
      (base, seen) <- fakeDocker "time (GNU Time) 1.9\n"
      called <- newIORef False
      let run req = case prMode req of
            ExecCmd "docker" ["exec", _, "sh", "-c", script]
              | "command -v ionice" `T.isInfixOf` T.pack script -> do
                  _ <- base req
                  pure ProcessResult {prExitCode = ExitFailure 1, prStdout = "", prStderr = "ionice not found (needed for process priority)\n"}
            _ -> base req
          cfg = (dockerCfg Nothing) {mdcPriority = EffectivePriority 0 IoIdle}
      result <- withUnitMaterializeSession noopMetrics roots run cfg unitRef (unitDirsAt tmp) $ \_ -> do
        atomicModifyIORef' called (const (True, ()))
        pure (Right ())
      assertEq "setup fails naming ionice" (Left "container setup failed: ionice not found (needed for process priority)") result
      ran <- readIORef called
      assertTrue "no workload" (not ran)
      reqs <- seen
      assertTrue "container removed" (not (null [() | ProcessRequest {prMode = ExecCmd "docker" ("rm" : _)} <- reqs]))

-- | Fake docker CLI for a session. @timeVersion@ is what the in-container
-- @/usr/bin/time --version@ prints. Inner GNU time files are written as if
-- the bind mount carried them to the host.
fakeDocker :: String -> IO (ProcessRequest -> IO ProcessResult, IO [ProcessRequest])
fakeDocker timeVersion = do
  seen <- newIORef []
  let ok out = pure ProcessResult {prExitCode = ExitSuccess, prStdout = out, prStderr = ""}
      run req = do
        atomicModifyIORef' seen (\xs -> (xs <> [req], ()))
        case prMode req of
          ExecCmd "docker" ("inspect" : "--format" : "{{.State.Running}}" : _) -> ok "true\n"
          ExecCmd "docker" ("inspect" : "--format" : "{{.State.Pid}}" : _) -> ok "1234\n"
          ExecCmd "docker" ("exec" : _ : "/usr/bin/time" : "--version" : _) -> ok timeVersion
          ExecCmd "docker" args
            | Just file <- innerFile args -> do
                BS.writeFile file validTime
                ok "go: vendored\n"
          _ -> ok ""
      innerFile args = case dropWhile (/= "/usr/bin/time") args of
        (_ : "-o" : file : _) -> Just file
        _ -> Nothing
  pure (run, readIORef seen)

-- | Fixture @/proc@ and @/sys/fs/cgroup@ for container pid 1234.
withCgroupFixture :: (CgroupRoots -> IO a) -> IO a
withCgroupFixture act =
  withSystemTempDirectory "mndz-cgroup-" $ \tmp -> do
    let roots = CgroupRoots {crProc = tmp </> "proc", crSys = tmp </> "sys"}
        cgDir = crSys roots </> "system.slice" </> "docker-abc.scope"
    createDirectoryIfMissing True (crProc roots </> "1234")
    createDirectoryIfMissing True cgDir
    BS.writeFile (crProc roots </> "1234" </> "cgroup") "0::/system.slice/docker-abc.scope\n"
    BS.writeFile (cgDir </> "cpu.stat") "usage_usec 1500\nuser_usec 1000\nsystem_usec 500\nnr_periods 0\n"
    BS.writeFile (cgDir </> "memory.peak") "4194304\n"
    act roots

testPackageSamples :: IO ()
testPackageSamples = do
  old <- decodeEvent "{\"ev\":\"sample\",\"t_ns\":42}"
  assertEq "pre-extension sample" ("sample", Nothing) (evKind old, intField "package_containers_peak" old)
  (base, _) <- fakeDocker ""
  let tools = ToolsContainerCfg "1000:1000" "test" 1 (Owner 1234 Nothing) "/tree" "/overlay" Nothing defaultEffectivePriority
      failStart req = do
        result <- base req
        pure $ case prMode req of
          ExecCmd "docker" ["start", _] -> result {prExitCode = ExitFailure 1}
          _ -> result
  (_, events) <- withRecorded $ \m -> withToolsSession base tools (pure (Right "image")) $ \session -> do
    result <- toolsSessionRunner session (execReq "egencache" [])
    assertEq "tools started" ExitSuccess (prExitCode result)
    failed <- withSmokeContainer m productionCgroupRoots failStart (smokeCfg Nothing) smokeRun (\_ -> pure ())
    assertTrue "startup failed" (failed /= Right ())
    mEvent m "sample" []
  assertEq "no package occupancy" [(Just 0, Just 0)] [(intField "package_containers_live" e, intField "package_containers_peak" e) | e <- events, evKind e == "sample"]

testPackageBound :: IO ()
testPackageBound = forM_ [1, 2] $ \jobs -> do
  (base, seen) <- fakeDocker ""
  sd <- newShutdown
  slot <- newPackSlot
  occupancy <- newIORef (0, 0 :: Int)
  pool <- newReadyPool noopMetrics jobs
  let change delta = atomicModifyIORef' occupancy $ \(live, peak) ->
        let n = live + delta in ((n, max n peak), ())
      run req = do
        case prMode req of
          ExecCmd "docker" ["start", _] -> change 1
          ExecCmd "docker" ["rm", "-f", _] -> change (-1)
          _ -> pure ()
        base req
      roots = productionCgroupRoots
      work i =
        withReadyStep pool (Just i) OrdinaryStep $
          if i == (0 :: Int)
            then withSmokeContainer noopMetrics roots run (smokeCfg Nothing) {sccTeardown = updateTeardown sd (\_ -> pure ())} smokeRun (\_ -> pure ())
            else withUnitMaterializeSession noopMetrics roots run (dockerCfg Nothing) {mdcTeardown = updateTeardown sd (\_ -> pure ())} unitRef {murPV = T.pack (show i)} (unitDirsAt "/tmp") $ \runner -> do
              void (runner (execReq "go" ["mod", "vendor"]))
              void (withPackSlot slot (runner (execReq "tar" [])))
              pure (Right ())
  results <- withPackPool slot pool (mapConcurrently work [0 .. 4])
  assertEq "all sessions" (replicate 5 (Right ())) results
  (live, peak) <- readIORef occupancy
  assertTrue "bounded and drained without recording" (live == 0 && peak <= jobs)
  reqs <- seen
  assertEq "one start per package" 5 (length [() | ProcessRequest {prMode = ExecCmd "docker" ["start", _]} <- reqs])
  forM_ [1 .. 4 :: Int] $ \i -> do
    let name = materializeSessionName (dockerCfg Nothing) unitRef {murPV = T.pack (show i)}
    assertEq "same container for preparation and compression" ["go", "tar"] [cmd | ProcessRequest {prMode = ExecCmd "docker" ("exec" : args)} <- reqs, _ : cmd : _ <- [dropWhile (/= name) args], cmd `elem` ["go", "tar"]]

-- | A clock that only its own delays move, so waiting takes no time.
steppedClock :: IO RemovalClock
steppedClock = do
  now <- newIORef 0
  pure RemovalClock {rcNow = readIORef now, rcDelay = \us -> atomicModifyIORef' now (\t -> (t + fromIntegral us * 1000, ()))}

-- | 'fakeDocker' whose @rm@ reports a removal already in progress, and which
-- still lists the container in the first @listings@ listings ('Nothing': in
-- all of them).
stuckDocker :: Maybe Int -> IO (ProcessRequest -> IO ProcessResult, IO [ProcessRequest])
stuckDocker listings = do
  (base, seen) <- fakeDocker ""
  removing <- newIORef []
  polls <- newIORef 0
  let run req = do
        result <- base req
        case prMode req of
          ExecCmd "docker" ["rm", "-f", name] -> do
            atomicModifyIORef' removing (\names -> (name : names, ()))
            pure result {prExitCode = ExitFailure 1, prStderr = "removal of container " <> name <> " is already in progress"}
          ExecCmd "docker" ("ps" : _) -> do
            n <- atomicModifyIORef' polls (\n -> (n + 1, n))
            names <- readIORef removing
            pure result {prStdout = if maybe True (n <) listings then unlines names else ""}
          _ -> pure result
  pure (run, seen)

-- | Metrics that count live package containers.
countingMetrics :: IO (Metrics, IO Int)
countingMetrics = do
  live <- newIORef 0
  pure (noopMetrics {mPackageDelta = \d -> atomicModifyIORef' live (\n -> (n + d, ()))}, readIORef live)

dockerVerbs :: [ProcessRequest] -> [String]
dockerVerbs reqs = [verb | ProcessRequest {prMode = ExecCmd "docker" (verb : _)} <- reqs]

testRemovalFailure :: IO ()
testRemovalFailure = forM_ ["start", "rm", "hurry" :: Text] $ \mode -> do
  sd <- newShutdown
  clock <- steppedClock
  (m, live) <- countingMetrics
  warnings <- newIORef []
  (base, seen) <- if mode == "rm" then stuckDocker Nothing else fakeDocker ""
  let run req = do
        result <- base req
        pure $ case prMode req of
          ExecCmd "docker" ("start" : args) | mode == "start" && any (T.isPrefixOf "mndz-mat-" . T.pack) args -> result {prExitCode = ExitFailure 1}
          _ -> result
      teardown = (updateTeardown sd (\w -> atomicModifyIORef' warnings (\ws -> (ws <> [w], ())))) {removalClock = clock}
      cfg = (dockerCfg Nothing) {mdcTeardown = teardown}
      roots = productionCgroupRoots
      stuck = "materialize container " <> T.pack (materializeSessionName cfg unitRef)
  first <- withUnitMaterializeSession m roots run cfg unitRef (unitDirsAt "/tmp") $ \_ -> do
    when (mode == "hurry") (setHurry sd)
    pure (Right ())
  assertEq "a removal does not change a pass" (mode /= "start") (first == Right ())
  assertEq "the count drops only with a confirmed removal" (if mode == "start" then 0 else 1) =<< live
  next <- withSmokeContainer m roots run (smokeCfg Nothing) {sccTeardown = teardown} smokeRun (\_ -> pure ())
  assertEq
    "only a confirmed removal lets the next container start"
    ( case mode of
        "start" -> Right ()
        "rm" -> Left ("container not started: the removal of " <> stuck <> " could not be confirmed")
        _ -> Left "container not started: shutdown in progress"
    )
    next
  logged <- readIORef warnings
  case (mode, logged) of
    ("rm", [w]) -> do
      assertTrue "names the container" (("could not confirm the removal of " <> stuck <> ": ") `T.isPrefixOf` w)
      assertTrue "says why" ("already in progress; still listed after 60 seconds" `T.isInfixOf` w)
      assertTrue "says what follows" ("no further package container starts in this run" `T.isSuffixOf` w)
    _ -> assertEq "no warning" [] logged
  verbs <- dockerVerbs <$> seen
  let count verb = length (filter (== verb) verbs)
  assertEq "admission" (if mode == "start" then 2 else 1) (count "create")
  assertEq "partial startup also cleaned" (case mode of "start" -> 2; "rm" -> 1; _ -> 0) (count "rm")

-- | A removal that Docker completes a few seconds after its error.
testRemovalConfirmedLate :: IO ()
testRemovalConfirmedLate = do
  sd <- newShutdown
  clock <- steppedClock
  (m, live) <- countingMetrics
  (base, _) <- stuckDocker (Just 5)
  duringWait <- newIORef []
  let run req = do
        case prMode req of
          ExecCmd "docker" ("ps" : _) -> live >>= \n -> atomicModifyIORef' duringWait (\ns -> (ns <> [n], ()))
          _ -> pure ()
        base req
      teardown = (updateTeardown sd (\w -> assertFailure ("unexpected warning: " <> T.unpack w))) {removalClock = clock}
      roots = productionCgroupRoots
      smoke = withSmokeContainer m roots run (smokeCfg Nothing) {sccTeardown = teardown} smokeRun (const live)
  assertEq "passes" (Right 1) =<< smoke
  assertEq "counted while Docker lists it" (replicate 6 1) =<< readIORef duringWait
  assertEq "no longer counted" 0 =<< live
  assertEq "the next container starts" (Right 1) =<< smoke

-- | A failed or thrown body keeps its own result when the removal fails too.
testRemovalKeepsFailure :: IO ()
testRemovalKeepsFailure = do
  clock <- steppedClock
  (run, _) <- stuckDocker Nothing
  let session sd = withUnitMaterializeSession noopMetrics productionCgroupRoots run (dockerCfg Nothing) {mdcTeardown = (updateTeardown sd (\_ -> throwIO (userError "log is closed"))) {removalClock = clock}} unitRef (unitDirsAt "/tmp")
  failing <- newShutdown
  assertEq "the body's failure" (Left "go build failed" :: Either Text ()) =<< session failing (\_ -> pure (Left "go build failed"))
  throwing <- newShutdown
  raised <- try @IOException (session throwing (\_ -> throwIO (userError "boom")) :: IO (Either Text ()))
  assertTrue "the body's exception" (either (("boom" `T.isInfixOf`) . T.pack . show) (const False) raised)

-- | Standalone @smoke@ logs an unconfirmed removal and goes on.
testRemovalStandalone :: IO ()
testRemovalStandalone = do
  clock <- steppedClock
  warnings <- newIORef []
  (run, seen) <- stuckDocker Nothing
  let teardown = plainTeardown {removalClock = clock, warnTeardown = \w -> atomicModifyIORef' warnings (\ws -> (ws <> [w], ()))}
      cfg = (smokeCfg Nothing) {sccTeardown = teardown}
      smoke = withSmokeContainer noopMetrics productionCgroupRoots run cfg smokeRun (\_ -> pure ())
  assertEq "first run passes" (Right ()) =<< smoke
  assertEq "next run starts and passes" (Right ()) =<< smoke
  logged <- readIORef warnings
  assertEq "one warning per container" 2 (length logged)
  assertTrue "names the container" (all (T.isInfixOf (T.pack (smokeContainerName cfg smokeRun))) logged)
  verbs <- dockerVerbs <$> seen
  assertEq "both started" 2 (length (filter (== "start") verbs))

-- | A sweep logs its removals and records every item it examined.
testSweepReport :: IO ()
testSweepReport = do
  warnings <- newIORef []
  let runId = "20261222T214533-0800-1613192.b01c"
      owner = Owner 1613192 (Just 77)
      item name = SweptItem SweepContainer name (Just runId) (Just owner)
      items =
        [ item "gone" OwnerGone SweepRemoved,
          item "reused" OwnerPidReused SweepRemoved,
          SweptItem SweepSnapshot "smoke-tree:x" Nothing Nothing OwnerUnrecorded SweepRemoved,
          item "live" OwnerAlive SweepKept,
          item "old" OwnerUnverified SweepKept,
          item "stuck" OwnerGone (SweepFailed "denied for s3cr3t")
        ]
  (_, evs) <- recordBody $ \m -> do
    mAddSecret m "s3cr3t"
    reportSweep m (\w -> atomicModifyIORef' warnings (\ws -> (ws <> [w], ()))) items
  assertEq
    "one warning per removal, none for the rest"
    [ "removed leftover container gone of run " <> runId <> ": process 1613192 is not running",
      "removed leftover container reused of run " <> runId <> ": process 1613192 is now another program",
      "removed leftover snapshot smoke-tree:x: it records no process id"
    ]
    =<< readIORef warnings
  let owned kind name result cause = [("kind", String kind), ("name", String name), ("owner_run", String runId), ("owner_pid", Number 1613192), ("result", String result), ("cause", String cause)]
  assertEq
    "one event per item"
    ( map
        KM.fromList
        [ owned "container" "gone" "removed" "owner-gone",
          owned "container" "reused" "removed" "pid-reused",
          [("kind", String "snapshot"), ("name", String "smoke-tree:x"), ("result", String "removed"), ("cause", String "no-owner")],
          owned "container" "live" "kept" "alive",
          owned "container" "old" "kept" "unverified",
          owned "container" "stuck" "failed" "owner-gone" <> [("reason", String "denied for <redacted>")]
        ]
    )
    [KM.delete "ev" (KM.delete "t_ns" e) | e <- evs, evKind e == "sweep"]
  assertEq "schema" [Just 4] [intField "schema" e | e <- evs, evKind e == "run_start"]

testPackMetrics :: Bool -> IO ()
testPackMetrics interrupted = withCgroupFixture $ \roots -> do
  (run, seen) <- fakeDocker "time (GNU Time) 1.9\n"
  let path = crSys roots </> "system.slice/docker-abc.scope/memory.current"
  BS.writeFile path "1024\n"
  (_, events) <- withRecorded $ \m -> do
    entered <- newEmptyMVar
    release <- newEmptyMVar
    finished <- newEmptyMVar
    sampled <- newEmptyMVar
    slot <- newPackSlot
    let observed = m {mPackContext = fmap (fmap (\(name, readBytes) -> (name, readBytes <* void (tryPutMVar sampled ())))) (mPackContext m)}
    pool <- newReadyPool observed 2
    let packageStep key = withReadyStep pool (Just (key :: String)) OrdinaryStep
        worker = packageStep "materialize" $ withUnitMaterializeSession m roots run (dockerCfg (mTimeDir m)) unitRef (unitDirsAt "/tmp") $ \_ ->
          withPackSlot slot (pure (Right ()))
        owner = packageStep "smoke" $ withSmokeContainer m roots run (smokeCfg (mTimeDir m)) smokeRun $ \_ -> do
          withPackSlot slot (putMVar entered () >> takeMVar release)
          readMVar finished
    withPackPool slot pool $ withAsync owner $ \a -> do
      takeMVar entered
      withAsync worker $ \b -> do
        takeMVar sampled
        if interrupted
          then removeFile path >> cancel b >> putMVar release ()
          else do
            BS.writeFile path "2048\n"
            putMVar release ()
            assertEq "materialized" (Right ()) =<< wait b
        mEvent m "sample" []
        putMVar finished ()
        assertEq "smoke" (Right ()) =<< wait a
    mEvent m "sample" []
  reqs <- seen
  assertEq "both cleaned" 2 (length [() | ProcessRequest {prMode = ExecCmd "docker" ("rm" : _)} <- reqs])
  assertEq "short peak survives cleanup" [(Just 1, Just 2), (Just 0, Just 2)] [(intField "package_containers_live" e, intField "package_containers_peak" e) | e <- events, evKind e == "sample"]
  let waits = [(sid, a) | (sid, _, "slot.wait", a) <- spanStarts events]
  assertEq "no extra jobs wait" 2 (length [() | (_, a) <- waits, textField "kind" a == Just "jobs"])
  case [(sid, a) | (sid, a) <- waits, textField "kind" a == Just "pack"] of
    [(_, first), (sid, second)] -> do
      let end = spanEndAttrs events sid
      assertEq "admission" [Just "immediate", Just "contended"] (map (textField "admission") [first, second])
      assertEq "capacity" (Just 1) (intField "capacity" second)
      assertEq "container" (Just (T.pack (materializeSessionName (dockerCfg Nothing) unitRef))) (textField "container" second)
      assertTrue "duration" (spanEndT events sid > spanStartT events sid)
      assertEq "entry" (Just 1024) (intField "wait_start_memory_bytes" end)
      assertEq "exit" (if interrupted then Nothing else Just 2048) (intField "wait_end_memory_bytes" end)
      assertEq "cancelled" (if interrupted then Just (Bool True) else Nothing) (field "cancelled" end)
    _ -> assertFailure "expected two pack waits"

testSessionRecorded :: IO ()
testSessionRecorded =
  withCgroupFixture $ \roots ->
    withSystemTempDirectory "mndz-session-" $ \tmp -> do
      (run, seen) <- fakeDocker "time (GNU Time) 1.9\n"
      ((result, timeLeft), evs) <- withRecorded $ \m -> do
        let cfg = dockerCfg (mTimeDir m)
        r <-
          withUnitMaterializeSession m roots run cfg unitRef (unitDirsAt tmp) $ \runner ->
            Right <$> runner (execReq "go" ["mod", "vendor"])
        left <- maybe (pure []) listDirectory (mTimeDir m)
        pure (r, left)
      case result of
        Right res -> assertEq "exec ok" ExitSuccess (prExitCode res)
        Left err -> assertFailure (T.unpack err)
      assertEq "inner time file ingested" [] timeLeft
      reqs <- seen
      let measureOf verb = [prMeasure r | r@ProcessRequest {prMode = ExecCmd "docker" (v : _)} <- reqs, v == verb]
      assertEq "create is lifecycle" [Lifecycle] (measureOf "create")
      assertTrue "exec of the unit command is the outer half" (TimedContainerExec `elem` measureOf "exec")
      let starts = spanStarts evs
      parent <- firstId "container.exec" evs
      sessionId <- firstId "container.session" evs
      assertEq "exec under session" [Just sessionId] [p | (_, p, "container.exec", _) <- starts]
      case [(sid, a) | (sid, Just p, "proc", a) <- starts, p == parent] of
        [(innerSid, attrs)] -> do
          assertEq "inner names container" (Just (String "mndz-mat-20261111T101500-0700-4242.a8f3-dev-util-crush-0.77.0")) (KM.lookup "container" attrs)
          assertTrue "inner has time" (KM.member "time" (spanEndAttrs evs innerSid))
        other -> assertFailure ("expected the inner proc under container.exec, got " <> show (length other))
      case filter ((== "container") . evKind) evs of
        [e] -> do
          assertEq "cpu usage" (Just (Number 1500)) (field "cpu_usage_usec" e)
          assertEq "memory peak" (Just (Number 4194304)) (field "memory_peak_bytes" e)
        other -> assertFailure ("expected one container event, got " <> show (length other))

testSessionNoGnuTime :: IO ()
testSessionNoGnuTime =
  withCgroupFixture $ \roots ->
    withSystemTempDirectory "mndz-session-" $ \tmp -> do
      (run, seen) <- fakeDocker "BusyBox v1.36.1 multi-call binary.\n"
      called <- newIORef False
      (result, _) <- withRecorded $ \m ->
        withUnitMaterializeSession m roots run (dockerCfg (mTimeDir m)) unitRef (unitDirsAt tmp) $ \_ -> do
          atomicModifyIORef' called (const (True, ()))
          pure (Right ())
      case result of
        Left err -> do
          assertTrue "names the image" ("example/no-time:1" `T.isInfixOf` err)
          assertTrue "names --no-metrics" ("--no-metrics" `T.isInfixOf` err)
        Right () -> assertFailure "expected a hard-fail"
      ran <- readIORef called
      assertTrue "unit work did not run" (not ran)
      reqs <- seen
      assertTrue "no docker build" (null [() | ProcessRequest {prMode = ExecCmd "docker" ("build" : _)} <- reqs])
      assertTrue "container removed" (not (null [() | ProcessRequest {prMode = ExecCmd "docker" ("rm" : _)} <- reqs]))

smokeCfg :: Maybe FilePath -> SmokeContainerCfg
smokeCfg timeDir =
  SmokeContainerCfg
    { sccRunId = "r1",
      sccOwner = Owner 4242 (Just 100),
      sccImage = "mndz-overlay-manager/smoke:local",
      sccSnapshot = "mndz-overlay-manager/smoke-tree:r1",
      sccOverlay = WorktreeMount "/ov",
      sccTimeDir = timeDir,
      sccOperatorUid = 1000,
      sccJobs = 4,
      sccOverlayNames = ["dev-util/crush"],
      sccCache = CacheOff,
      sccPriority = defaultEffectivePriority,
      sccType = Native,
      sccPrefixToolchain = "",
      sccTeardown = plainTeardown
    }

smokeRun :: SmokeRun
smokeRun =
  SmokeRun
    { srKey = mkPackageKey "dev-util" "crush",
      srEbuild = Ebuild "dev-util" "crush" "0.101.0" "/ov/dev-util/crush/crush-0.101.0.ebuild",
      srVersion = parseEbuildVersion "0.101.0",
      srArch = "amd64",
      srCap = Nothing,
      srPythonSlot = Nothing,
      srLanguages = LanguagesDefault
    }

testSmokeSessionRecorded :: IO ()
testSmokeSessionRecorded =
  withCgroupFixture $ \roots -> do
    (run, seen) <- fakeDocker "time (GNU Time) 1.9\n"
    (result, evs) <- withRecorded $ \m ->
      withSmokeContainer m roots run (smokeCfg (mTimeDir m)) smokeRun $ \session ->
        ssExec session AsRoot (execReq "emerge" ["--oneshot", "=dev-util/crush-0.101.0::mndz"])
    case result of
      Right res -> assertEq "exec ok" ExitSuccess (prExitCode res)
      Left err -> assertFailure (T.unpack err)
    reqs <- seen
    let execs = [args | ProcessRequest {prMode = ExecCmd "docker" args@("exec" : _), prMeasure = TimedContainerExec} <- reqs]
    case execs of
      [args] -> assertTrue "inner GNU time wraps emerge" (isJust (lookup "/usr/bin/time" (zip args (drop 1 args))) && "emerge" `elem` args)
      other -> assertFailure ("expected one outer exec, got " <> show other)
    let starts = spanStarts evs
    parent <- firstId "container.exec" evs
    case [a | (_, Just p, "proc", a) <- starts, p == parent] of
      [attrs] -> assertEq "inner side" (Just (String "inner")) (KM.lookup "side" attrs)
      other -> assertFailure ("expected the inner proc under container.exec, got " <> show (length other))
    case filter ((== "container") . evKind) evs of
      [e] -> assertEq "memory peak" (Just (Number 4194304)) (field "memory_peak_bytes" e)
      other -> assertFailure ("expected one container event, got " <> show (length other))

testGateWaitSpans :: IO ()
testGateWaitSpans = do
  let key = mkPackageKey "dev-util" "codex-acp"
  (_, evs) <- withRecorded $ \m ->
    withSpan m "package" ["package" .= ("dev-util/codex-acp" :: T.Text)] $ do
      gateWaitSpan m 1 key (WaitDependency (mkPackageKey "dev-util" "codex")) (pure ())
      gateWaitSpan m 1 key WaitExecution (pure ())
  pkg <- firstId "package" evs
  let waits = [a | (_, Just p, "slot.wait", a) <- spanStarts evs, p == pkg]
  assertEq "two waits under the package" 2 (length waits)
  assertTrue
    "dependency wait names codex"
    (any (\a -> KM.lookup "kind" a == Just (String "gate-dependency") && KM.lookup "dependency" a == Just (String "dev-util/codex")) waits)
  assertTrue "execution slot wait" (any (\a -> KM.lookup "kind" a == Just (String "jobs")) waits)

testDiskReportParse :: IO ()
testDiskReportParse = do
  let r = parseDiskReport (Right "dev-libs/foo-1.0 8608\ndev-util/hk-2.13.0 14444\n---\n2512\n") (Right "262967296\n")
  assertEq "build dirs" [("dev-libs/foo-1.0", 8608), ("dev-util/hk-2.13.0", 14444)] (drBuildDirs r)
  assertEq "distfiles" (Right 2512) (drDistfilesKb r)
  assertEq "layer" (Right 262967296) (drWritableLayer r)
  assertEq "older reports omit filesystem observations" [] (drFreeKb r)
  let bad = parseDiskReport (Right "---\n\n") (Left "no such container")
  assertTrue "distfiles reason" (either (const True) (const False) (drDistfilesKb bad))
  assertEq "layer reason" (Left "no such container") (drWritableLayer bad)

testDiskRecorded :: IO ()
testDiskRecorded =
  withCgroupFixture $ \roots -> do
    (base, _) <- fakeDocker "time (GNU Time) 1.9\n"
    let ok out = pure ProcessResult {prExitCode = ExitSuccess, prStdout = out, prStderr = ""}
        run req = case prMode req of
          ExecCmd "docker" ("exec" : _ : "sh" : "-c" : script : _)
            | "mndz-builddir-sizes" `T.isInfixOf` T.pack script -> ok "dev-util/crush-0.101.0 14444\n---\n2512\n---\n/ 52\n/var/cache/distfiles 80\n"
          ExecCmd "docker" ("container" : "inspect" : "--size" : _) -> ok "262967296\n"
          _ -> base req
    (_, evs) <- withRecorded $ \m ->
      withSmokeContainer m roots run (smokeCfg (mTimeDir m)) smokeRun $ \_ -> pure ()
    case filter ((== "smoke.disk") . evKind) evs of
      [e] -> do
        assertEq "distfiles" (Just (Number 2512)) (field "distfiles_kb" e)
        assertEq "writable layer" (Just (Number 262967296)) (field "writable_layer_bytes" e)
        assertTrue "build dirs" (isJust (field "build_dirs" e))
        assertEq "package" (Just (String "dev-util/crush")) (field "package" e)
        assertEq "filesystem values use bytes" (Just (toJSON [object ["path" .= ("/" :: T.Text), "available_bytes" .= (53248 :: Integer)], object ["path" .= ("/var/cache/distfiles" :: T.Text), "available_bytes" .= (81920 :: Integer)]])) (field "filesystems" e)
      other -> assertFailure ("expected one smoke.disk event, got " <> show (length other))

testDiskNoHook :: IO ()
testDiskNoHook = do
  let def = smokeDef (check "v" (step (const (argv ["true"])) (exitsWith 0)) []) []
  assertTrue "no hook without metrics" (not ("post_src_install" `T.isInfixOf` runSetupScript (smokeCfg Nothing) def smokeRun))
  assertTrue "hook while recording" ("post_src_install" `T.isInfixOf` runSetupScript (smokeCfg (Just "/m/time")) def smokeRun)
  (run, seen) <- fakeDocker "time (GNU Time) 1.9\n"
  _ <- withSmokeContainer noopMetrics (CgroupRoots "/nonexistent" "/nonexistent") run (smokeCfg Nothing) smokeRun $ \_ -> pure ()
  reqs <- seen
  assertTrue "no size inspect" (null [() | ProcessRequest {prMode = ExecCmd "docker" ("container" : "inspect" : "--size" : _)} <- reqs])

testSmokeSessionNoMetrics :: IO ()
testSmokeSessionNoMetrics = do
  (run, seen) <- fakeDocker "time (GNU Time) 1.9\n"
  result <-
    withSmokeContainer noopMetrics (CgroupRoots "/nonexistent" "/nonexistent") run (smokeCfg Nothing) smokeRun $ \session ->
      ssExec session AsRoot (execReq "emerge" ["--version"])
  case result of
    Right res -> assertEq "exec ok" ExitSuccess (prExitCode res)
    Left err -> assertFailure (T.unpack err)
  reqs <- seen
  assertTrue
    "no GNU time anywhere"
    (null [() | ProcessRequest {prMode = ExecCmd "docker" args} <- reqs, "/usr/bin/time" `elem` args])
  assertTrue "no time bind" (null [() | ProcessRequest {prMode = ExecCmd "docker" ("create" : args)} <- reqs, any (("time" `T.isInfixOf`) . T.pack) args])

testSessionNoMetricsSkipsCheck :: IO ()
testSessionNoMetricsSkipsCheck =
  withSystemTempDirectory "mndz-session-" $ \tmp -> do
    (run, seen) <- fakeDocker "BusyBox v1.36.1 multi-call binary.\n"
    result <-
      withUnitMaterializeSession noopMetrics (CgroupRoots "/nonexistent" "/nonexistent") run (dockerCfg Nothing) unitRef (unitDirsAt tmp) $ \runner ->
        Right <$> runner (execReq "go" ["version"])
    case result of
      Right res -> assertEq "exec ok" ExitSuccess (prExitCode res)
      Left err -> assertFailure (T.unpack err)
    reqs <- seen
    assertTrue
      "no in-container time check"
      (null [() | ProcessRequest {prMode = ExecCmd "docker" ("exec" : _ : "/usr/bin/time" : _)} <- reqs])
    assertTrue
      "no pid inspect"
      (null [() | ProcessRequest {prMode = ExecCmd "docker" (_ : _ : "{{.State.Pid}}" : _)} <- reqs])

testCgroupSnapshot :: IO ()
testCgroupSnapshot =
  withCgroupFixture $ \roots -> do
    cg <- cgroupOfPid roots 1234
    assertEq "cgroup path" (Right "/system.slice/docker-abc.scope") cg
    attrs <- cgroupSnapshot roots "/system.slice/docker-abc.scope"
    let get k = lookup (Key.fromText k) attrs
    assertEq "usage" (Just (Number 1500)) (get "cpu_usage_usec")
    assertEq "user" (Just (Number 1000)) (get "cpu_user_usec")
    assertEq "system" (Just (Number 500)) (get "cpu_system_usec")
    assertEq "peak" (Just (Number 4194304)) (get "memory_peak_bytes")
    assertEq "no error" Nothing (get "error")

testCgroupMissing :: IO ()
testCgroupMissing =
  withCgroupFixture $ \roots -> do
    missingPid <- cgroupOfPid roots 99
    assertTrue "missing pid is Left" (either (const True) (const False) missingPid)
    removeFile (crSys roots </> "system.slice" </> "docker-abc.scope" </> "memory.peak")
    attrs <- cgroupSnapshot roots "/system.slice/docker-abc.scope"
    case lookup (Key.fromText "error") attrs of
      Just (String reason) -> assertTrue "names memory.peak" ("memory.peak" `T.isInfixOf` reason)
      other -> assertFailure ("expected error reason, got " <> show other)

------------------------------------------------------------------------
-- HTTP
------------------------------------------------------------------------

testRouteTemplate :: IO ()
testRouteTemplate = do
  assertEq "latest" "/repos/{owner}/{repo}/releases/latest" (githubRouteTemplate "/repos/o/r/releases/latest")
  assertEq "by tag" "/repos/{owner}/{repo}/releases/tags/{tag}" (githubRouteTemplate "/repos/o/r/releases/tags/v1.2.3")
  assertEq "release assets" "/repos/{owner}/{repo}/releases/{id}/assets" (githubRouteTemplate "/repos/o/r/releases/123/assets")
  assertEq "asset" "/repos/{owner}/{repo}/releases/assets/{asset_id}" (githubRouteTemplate "/repos/o/r/releases/assets/99")
  assertEq "tags list" "/repos/{owner}/{repo}/tags" (githubRouteTemplate "/repos/o/r/tags")
  assertEq "contents" "/repos/{owner}/{repo}/contents/{path}" (githubRouteTemplate "/repos/o/r/contents/a/b/go.mod")
  assertEq "rate limit" "/rate_limit" (githubRouteTemplate "/rate_limit")

-- | Manager settings whose connections replay one canned HTTP response.
cannedSettings :: BS.ByteString -> ManagerSettings
cannedSettings response =
  defaultManagerSettings
    { managerRawConnection = pure $ \_ _ _ -> do
        sent <- newIORef False
        makeConnection
          (atomicModifyIORef' sent (\done -> (True, if done then "" else response)))
          (\_ -> pure ())
          (pure ())
    }

testHttpManagerSpan :: IO ()
testHttpManagerSpan = do
  let response =
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nx-ratelimit-remaining: 4999\r\n\r\nhello"
  (body, evs) <- withRecorded $ \m -> do
    mgr <- newManager (instrumentManagerSettings m (cannedSettings response))
    req0 <- parseRequest "http://api.github.com/repos/o/r/releases/latest?per_page=1"
    let req = req0 {requestHeaders = [("Authorization", "Bearer github_pat_SECRET")]}
    res <- httpLbs req mgr
    pure (show res)
  assertTrue "body read" ("hello" `T.isInfixOf` T.pack body)
  case [(sid, a) | (sid, _, "http", a) <- spanStarts evs] of
    [(sid, attrs)] -> do
      assertEq "method" (Just (String "GET")) (KM.lookup "method" attrs)
      assertEq "host" (Just (String "api.github.com")) (KM.lookup "host" attrs)
      assertEq "path template" (Just (String "/repos/{owner}/{repo}/releases/latest")) (KM.lookup "path" attrs)
      let end = spanEndAttrs evs sid
      assertEq "status" (Just (Number 200)) (KM.lookup "status" end)
      assertEq "body bytes" (Just (Number 5)) (KM.lookup "body_bytes" end)
      assertEq "ok" (Just "ok") (spanEndOutcome evs sid)
    other -> assertFailure ("expected one http span, got " <> show (length other))
  let encoded = T.pack (show evs)
  assertTrue "no token" (not ("SECRET" `T.isInfixOf` encoded))
  assertTrue "no Authorization" (not ("Authorization" `T.isInfixOf` encoded))
  assertTrue "no query" (not ("per_page" `T.isInfixOf` encoded))
  footer <- footerOf evs
  case field "counters" footer of
    Just (Object cs) -> do
      assertEq "api calls" (Just (Number 1)) (KM.lookup "github.api_calls" cs)
      assertEq "rate limit" (Just (Number 4999)) (KM.lookup "github.rate_limit_remaining" cs)
    other -> assertFailure ("counters: " <> show other)

testHttpManagerFailure :: IO ()
testHttpManagerFailure = do
  (r, evs) <- withRecorded $ \m -> do
    mgr <- newManager (instrumentManagerSettings m (cannedSettings "garbage"))
    req <- parseRequest "http://registry.npmjs.org/left-pad"
    try @SomeException (httpLbs req mgr)
  assertTrue "request failed" (either (const True) (const False) r)
  case [sid | (sid, _, "http", _) <- spanStarts evs] of
    [sid] -> assertEq "fail" (Just "fail") (spanEndOutcome evs sid)
    other -> assertFailure ("expected one http span, got " <> show (length other))

-- | A repeated request is one span per attempt.
testHttpRetrySpans :: IO ()
testHttpRetrySpans = do
  replies <- newIORef ["HTTP/1.1 503 Down\r\nContent-Length: 0\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello"]
  let next = atomicModifyIORef' replies (\case r : rs -> (rs, r); [] -> ([], ""))
      settings = defaultManagerSettings {managerRawConnection = pure (\_ _ _ -> makeConnection next (\_ -> pure ()) (pure ()))}
  (_, evs) <- withRecorded $ \m -> do
    client <- newHttpClientWith (instrumentManagerSettings m settings)
    assertRight "recovers" =<< httpLbsEither client {hcWait = \_ -> pure ()} =<< parseRequest "http://raw.githubusercontent.com/o/r/v1/go.mod"
  assertEq
    "statuses"
    [Just (Number 503), Just (Number 200)]
    [KM.lookup "status" (spanEndAttrs evs sid) | (sid, _, "http", _) <- spanStarts evs]

------------------------------------------------------------------------
-- Counters
------------------------------------------------------------------------

testCacheCounters :: IO ()
testCacheCounters =
  withSystemTempDirectory "mndz-metrics-cache-" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        pkgDir = overlay </> "dev-lang" </> "deno-bin"
        ebuild = pkgDir </> "deno-bin-0.1.0.ebuild"
        e =
          PackageEntry
            { peKey = mkPackageKey "dev-lang" "deno-bin",
              pePN = "deno-bin",
              peLocal = parseEbuildVersion "0.1.0",
              pePath = ebuild
            }
        fetch _ = pure (Right (parseEbuildVersion "0.2.0"))
        outdatedRun = withRecorded $ \m -> do
          now <- getCurrentTime
          (cache, _) <- openCheckCacheAt (pure now) (Just cacheDir) (CacheTtl (5 * 60)) False overlay
          _ <- checkPackage everyArchitectureStays (fetching fetch) cache e []
          flushCheckCache cache
          recordCacheCounters m cache
        counters evs = do
          footer <- footerOf evs
          case field "counters" footer of
            Just (Object cs) -> pure cs
            other -> assertFailure ("counters: " <> show other)
    createDirectoryIfMissing True pkgDir
    BS.writeFile ebuild "EAPI=8\nKEYWORDS=\"~amd64\"\n"
    (_, coldEvs) <- outdatedRun
    cold <- counters coldEvs
    assertEq "cold misses" (Just (Number 1)) (KM.lookup "check_cache.misses" cold)
    assertEq "cold hits" (Just (Number 0)) (KM.lookup "check_cache.hits" cold)
    (_, warmEvs) <- outdatedRun
    warm <- counters warmEvs
    assertEq "warm hits" (Just (Number 1)) (KM.lookup "check_cache.hits" warm)
    assertEq "warm misses" (Just (Number 0)) (KM.lookup "check_cache.misses" warm)

------------------------------------------------------------------------
-- Sampler
------------------------------------------------------------------------

pidStatLine :: Int -> String -> Int -> Integer -> String
pidStatLine pid comm ppid ticks =
  show pid
    <> " ("
    <> comm
    <> ") S "
    <> show ppid
    <> " 1 1 0 -1 4194304 100 0 0 0 "
    <> show ticks
    <> " 0 0 0 20 0 1 0 1000 6316032 256 18446744073709551615 0 0 0 0 0 0 0 0 0 0 0 0 17 5 0 0 0 0 0"

-- | Fixture @/proc@: system files plus the given pids (pid, comm, ppid,
-- ticks, cgroup path).
writeProcFixture :: FilePath -> Bool -> [(Int, String, Int, Integer, String)] -> IO ()
writeProcFixture root withPressure procs = do
  createDirectoryIfMissing True root
  writeFile (root </> "stat") "cpu  100 0 50 800 50 0 0 0 0 0\ncpu0 100 0 50 800 50 0 0 0 0 0\n"
  writeFile (root </> "loadavg") "1.50 1.25 1.00 3/512 4242\n"
  writeFile
    (root </> "meminfo")
    "MemTotal:       16000 kB\nMemFree:  1000 kB\nMemAvailable:   12000 kB\nSwapTotal:  8000 kB\nSwapFree:  6000 kB\n"
  writeFile
    (root </> "diskstats")
    " 259 0 nvme0n1 10 0 200 0 5 0 100 0 0 0 0 0 0 0 0 0 0\n 259 1 nvme0n1p1 10 0 200 0 5 0 100 0 0 0 0 0 0 0 0 0 0\n   7 0 loop0 1 0 999 0 0 0 999 0 0 0 0 0 0 0 0 0 0\n"
  when withPressure $ do
    createDirectoryIfMissing True (root </> "pressure")
    mapM_
      (\k -> writeFile (root </> "pressure" </> k) "some avg10=1.50 avg60=2.00 avg300=3.00 total=1\nfull avg10=0.50 avg60=1.00 avg300=1.50 total=1\n")
      ["cpu", "memory", "io"]
  mapM_
    ( \(pid, comm, ppid, ticks, cg) -> do
        createDirectoryIfMissing True (root </> show pid)
        writeFile (root </> show pid </> "stat") (pidStatLine pid comm ppid ticks)
        writeFile (root </> show pid </> "cgroup") ("0::" <> cg <> "\n")
        writeFile (root </> show pid </> "cmdline") "secret-arg\0"
    )
    procs

fixtureCfg :: FilePath -> SamplerConfig
fixtureCfg root =
  SamplerConfig
    { scProcRoot = root,
      scWait = threadDelay 60_000_000,
      scSelfPid = pure 100,
      scClockTicks = 100,
      scPageSize = 4096
    }

testProcParsers :: IO ()
testProcParsers = do
  let a = CpuTimes 100 0 50 800 50 0 0 0
      b = CpuTimes 200 0 100 1600 100 0 0 0
  assertEq "cpu" (Just a) (parseCpuTimes "cpu  100 0 50 800 50 0 0 0 0 0\n")
  assertEq "user pct" (Just (Number 10)) (lookup (Key.fromText "user") (cpuPercents a b))
  assertEq "idle pct" (Just (Number 80)) (lookup (Key.fromText "idle") (cpuPercents a b))
  case parseLoadAvg "1.50 1.25 1.00 3/512 4242\n" of
    Just kvs -> do
      assertEq "load1" (Just (Number 1.5)) (lookup (Key.fromText "load1") kvs)
      assertEq "running" (Just (Number 3)) (lookup (Key.fromText "running") kvs)
      assertEq "total" (Just (Number 512)) (lookup (Key.fromText "total") kvs)
    Nothing -> assertFailure "loadavg"
  let mem = parseMemInfo "MemTotal: 16000 kB\nMemAvailable: 12000 kB\nSwapTotal: 8000 kB\nSwapFree: 6000 kB\n"
  assertEq "used" (Just (Number 4000)) (lookup (Key.fromText "used_kb") mem)
  assertEq "swap used" (Just (Number 2000)) (lookup (Key.fromText "swap_used_kb") mem)
  let psi = parsePressure "some avg10=1.50 avg60=2.00 avg300=3.00 total=1\nfull avg10=0.50 avg60=1.00 avg300=1.50 total=1\n"
  assertEq "psi kinds" ["some", "full"] (map (Key.toText . fst) psi)
  assertEq
    "whole disks only (no partition, no loop)"
    DiskTotals {dtReadBytes = 200 * 512, dtWriteBytes = 100 * 512}
    ( parseDiskStats " 259 0 nvme0n1 10 0 200 0 5 0 100 0\n 259 1 nvme0n1p1 10 0 200 0 5 0 100 0\n 8 0 sda 1 0 4 0 1 0 8 0\n 8 1 sda1 1 0 4 0 1 0 8 0\n 7 0 loop0 1 0 999 0 0 0 999 0\n"
        `plusDisk` DiskTotals 0 0
        `minusDisk` DiskTotals (4 * 512) (8 * 512)
    )
  case parsePidStat (T.pack (pidStatLine 77 "tmux: server (x)" 1 42)) of
    Just ps -> do
      assertEq "comm with spaces and parens" "tmux: server (x)" (psComm ps)
      assertEq "ppid" 1 (psPpid ps)
      assertEq "ticks" 42 (psTicks ps)
      assertEq "rss pages" 256 (psRssPages ps)
    Nothing -> assertFailure "pid stat"
  where
    plusDisk (DiskTotals r w) (DiskTotals r2 w2) = DiskTotals (r + r2) (w + w2)
    minusDisk (DiskTotals r w) (DiskTotals r2 w2) = DiskTotals (r - r2) (w - w2)

testSampleFixture :: IO ()
testSampleFixture =
  withSystemTempDirectory "mndz-proc-" $ \tmp -> do
    let withPsi = tmp </> "a"
        noPsi = tmp </> "b"
        self = [(100, "mndz-overlay-ma", 1, 10, "/user.slice")]
    writeProcFixture withPsi True self
    writeProcFixture noPsi False self
    st <- initialSampleState
    (attrs, _) <- takeSample (fixtureCfg withPsi) [] st
    let keys = map (Key.toText . fst) attrs
    assertTrue ("psi present: " <> show keys) ("psi" `elem` keys)
    case lookup (Key.fromText "psi") attrs of
      Just (Object o) -> assertTrue "io pressure" (KM.member "io" o)
      other -> assertFailure ("psi: " <> show other)
    assertTrue "load present" ("load" `elem` keys)
    assertTrue "mem present" ("mem" `elem` keys)
    assertTrue "disk present" ("disk" `elem` keys)
    (attrs2, _) <- takeSample (fixtureCfg noPsi) [] st
    assertTrue "no psi without /proc/pressure" ("psi" `notElem` map (Key.toText . fst) attrs2)

testProcessSelection :: IO ()
testProcessSelection = do
  let cg = "/system.slice/docker-abc.scope"
      ps pid comm ppid ticks = PidStat {psPid = pid, psComm = comm, psState = "S", psPpid = ppid, psTicks = ticks, psRssPages = 256}
      ours =
        [ ps 100 "mndz-overlay-ma" 1 10,
          ps 101 "time" 100 1,
          ps 102 "docker" 101 1,
          ps 200 "sleep" 50 0,
          ps 201 "go" 200 5
        ]
      foreign_ = [ps (300 + i) ("busy" <> T.pack (show i)) 1 (fromIntegral (i * 100)) | i <- [0 .. 11]]
      prev = Map.fromList [(psPid p, 0) | p <- ours <> foreign_]
      selected = selectProcesses (fixtureCfg "/nonexistent") 100 (Set.fromList [200, 201]) (Just prev) 5 (ours <> foreign_)
      objs = [o | Object o <- selected]
      oursPids = [n | o <- objs, KM.lookup "ours" o == Just (Bool True), Just (Number n) <- [KM.lookup "pid" o]]
      others = [o | o <- objs, KM.lookup "ours" o == Just (Bool False)]
  assertEq "our tree and container processes" [100, 101, 102, 200, 201] oursPids
  assertEq "ten others" 10 (length others)
  assertTrue
    "busiest others kept"
    (all (maybe False aboveFloor . KM.lookup "pid") others)
  assertTrue "no cmdline" (not (any (KM.member "cmdline") objs))
  assertTrue "comm only" (all (KM.member "comm") objs)
  -- Container membership comes from /proc/<pid>/cgroup through the sampler.
  withSystemTempDirectory "mndz-proc-sel-" $ \tmp -> do
    writeProcFixture tmp False [(100, "mndz", 1, 0, "/user.slice"), (200, "sleep", 50, 0, cg), (201, "go", 200, 0, cg <> "/sub"), (300, "other", 1, 0, "/user.slice")]
    st <- initialSampleState
    (attrs, _) <- takeSample (fixtureCfg tmp) [T.pack cg] st
    case lookup (Key.fromText "procs") attrs of
      Just (Array arr) -> do
        let oursFromProc = [n | Object o <- foldr (:) [] arr, KM.lookup "ours" o == Just (Bool True), Just (Number n) <- [KM.lookup "pid" o]]
        assertEq "cgroup members are ours" [100, 200, 201] oursFromProc
      other -> assertFailure ("procs: " <> show other)

aboveFloor :: Value -> Bool
aboveFloor = \case
  Number n -> n >= 302
  _ -> False

testSamplerStartEnd :: IO ()
testSamplerStartEnd =
  withSystemTempDirectory "mndz-sampler-" $ \tmp -> do
    let root = tmp </> "proc"
    writeProcFixture root True [(100, "mndz", 1, 0, "/user.slice")]
    never <- newEmptyMVar
    h <- openBinaryFile (tmp </> "run.jsonl") WriteMode
    w <- newWriter (\_ -> pure ()) (handleSink h)
    rec <- openRecorder "update" w (tmp </> "time")
    join (startSampler (fixtureCfg root) {scWait = readMVar never} rec)
    finishRecorder rec (Right ())
    evs <- readEvents (tmp </> "run.jsonl")
    assertEq "start and end samples" 2 (length (filter ((== "sample") . evKind) evs))
    assertEq "footer after samples" "run_end" (evKind (last evs))

testLifecycleDetached :: IO ()
testLifecycleDetached = do
  (_, evs) <- withRecorded $ \m ->
    withSpan m "command" [] $ do
      close <- openLifecycleSpan m "gpg-session-supervisor"
      withSpan m "work" [] (pure ())
      close OutcomeOk
  cmdId <- firstId "command" evs
  life <- firstId "lifecycle" evs
  assertEq "lifecycle under command" [Just cmdId] [p | (_, p, "lifecycle", _) <- spanStarts evs]
  assertEq "work not under lifecycle" [Just cmdId] [p | (_, p, "work", _) <- spanStarts evs]
  assertEq "closed" (Just "ok") (spanEndOutcome evs life)

------------------------------------------------------------------------
-- Smoke compile cache

compileCacheEvents :: [Event] -> [Event]
compileCacheEvents = filter (("compile-cache" `T.isPrefixOf`) . evKind)

testCompileCacheRunStats :: IO ()
testCompileCacheRunStats = do
  ((), evs) <- withRecorded $ \m ->
    withSpan m "smoke.run" [] $
      recordCacheReport m "dev-util/crush-0.101.0" (CacheReport 33 73 5 2 (Map.fromList [("crate-type (bin)", 3)]) 12 Nothing (Just 0) True True)
  runSpan <- firstId "smoke.run" evs
  case compileCacheEvents evs of
    [e] -> do
      assertEq "kind" "compile-cache" (evKind e)
      assertEq "under the run span" (Just (Number (fromIntegral runSpan))) (field "span" e)
      assertEq "atom" (Just (String "dev-util/crush-0.101.0")) (field "atom" e)
      assertEq "hits" (Just (Number 33)) (field "ccache_hits" e)
      assertEq "misses" (Just (Number 73)) (field "ccache_misses" e)
      assertEq "go entries" (Just (Number 12)) (field "go_entries_added" e)
      assertEq "rust hits" (Just (Number 5)) (field "rust_hits" e)
      assertEq "rust misses" (Just (Number 2)) (field "rust_misses" e)
      assertEq "rust not cached" (Just (object ["crate-type (bin)" .= (3 :: Int)])) (field "rust_not_cached" e)
      assertEq "no trim check" Nothing (field "go_trim_check" e)
      assertEq "zero measured" (Just (Number 0)) (field "cache_bytes" e)
      assertEq "no diagnostic" Nothing (field "cache_bytes_error" e)
      assertEq "shared results" (Just (Bool True)) (field "shared" e)
      assertEq "actual" (Just (Bool True)) (field "recreated" e)
    other -> assertFailure ("expected one compile-cache event, got " <> show (length other))

testCompileCacheTrimFail :: IO ()
testCompileCacheTrimFail = do
  ((), evs) <- withRecorded $ \m ->
    recordCacheReport m "dev-util/crush-0.101.0" (CacheReport 0 0 0 0 Map.empty 0 (Just ("go1.28.0", TrimFail)) Nothing False False)
  case compileCacheEvents evs of
    [e] -> do
      assertEq "unavailable" (Just Null) (field "cache_bytes" e)
      assertTrue "reason" (case field "cache_bytes_error" e of Just (String reason) -> not (T.null reason); _ -> False)
      assertEq "private results" (Just (Bool False)) (field "shared" e)
      assertEq "no eviction" (Just (Bool False)) (field "recreated" e)
      assertEq "result" (Just (String "fail")) (field "go_trim_check" e)
      assertEq "go version" (Just (String "go1.28.0")) (field "go_version" e)
    other -> assertFailure ("expected one compile-cache event, got " <> show (length other))

testCompileCacheCleanup :: IO ()
testCompileCacheCleanup = do
  let es = [CacheEntry "dev-util/old" (Live 50) Nothing Nothing, CacheEntry "dev-util/beads" (Live 100) (Just 1000) Nothing, CacheEntry "dev-util/hk" (Live 250) (Just 2000) Nothing]
      plan = planCleanup (CleanupInput ["dev-util/beads", "dev-util/hk"] [] [] 100000 (CacheBytes 300) (Inspection es 60000000000 100000000000))
  ((), evs) <- withRecorded (`recordCleanup` plan)
  case compileCacheEvents evs of
    [e] -> do
      assertEq "kind" "compile-cache.cleanup" (evKind e)
      assertEq "before" (Just (Number 400)) (field "size_before" e)
      assertEq "after" (Just (Number 250)) (field "size_after" e)
      assertEq "removed count" (Just (Number 2)) (field "packages_removed" e)
      let detail :: T.Text -> T.Text -> Integer -> Value -> Value
          detail name reason bytes age = object ["cache" .= name, "reason" .= reason, "bytes" .= bytes, "last_used_age_s" .= age]
      forM_ [("budget_mode", String "size"), ("max_size", Number 300), ("budget", Number 300), ("budget_bound", String "size"), ("auto_budget", Number (60000000400 - 24 * 1073741824)), ("fs_size", Number 100000000000), ("fs_available", Number 60000000000), ("free_reserve", Number 2147483648), ("recent_use_14d", Number 350), ("suggested_max_size", Null), ("removed_for_budget_bytes", Number 100), ("newest_removed_age_s", Number 99000), ("removed", toJSON (["dev-util/old", "dev-util/beads"] :: [T.Text])), ("removed_detail", toJSON [detail "dev-util/old" "outside inventory" 50 Null, detail "dev-util/beads" "budget" 100 (Number 99000)])] $ \(k, value) -> assertEq (T.unpack k) (Just value) (field k e)
    other -> assertFailure ("expected one cleanup event, got " <> show (length other))

-- | With @--no-compile-cache@ the preparation has no plan and runs return
-- no report, so the command records no compile cache event.
testCompileCacheOptOut :: IO ()
testCompileCacheOptOut =
  withSystemTempDirectory "mndz-cc-optout-" $ \tmp -> do
    (run, _) <- fakeDocker "time (GNU Time) 1.9\n"
    ((), evs) <- withRecorded $ \m -> do
      prepared <-
        prepareCompileCache
          directSmokeSetup
          (const (pure ()))
          PrepareCfg
            { pcRun = run,
              pcTypes = [Native],
              pcHelper = HelperCfg "mndz-overlay-manager/smoke:local" 1000 "r1" (Owner 4242 Nothing),
              pcLockPath = tmp </> "compile-cache.lock",
              pcNow = pure 0,
              pcMaxSize = CacheBytes 1,
              pcInventory = ["dev-util/crush"],
              pcSelected = ["dev-util/crush"],
              pcReset = [],
              pcEnabled = False
            }
      mapM_ (recordCleanup m) (prPlan prepared)
      checks <- newCacheState
      finishCache m checks tmp (pure 0) (pure False) (const (assertFailure "advice while disabled"))
      r <-
        withSmokeContainer m (CgroupRoots "/nonexistent" "/nonexistent") run (smokeCfg Nothing) smokeRun $ \session ->
          performRun session (smokeCfg Nothing) checks (srKey smokeRun) (smokeDef (check "v" (step (const (argv ["true"])) (exitsWith 0)) []) []) smokeRun (tmp </> "logs") (\_ -> pure ())
      case r of
        Right o -> mapM_ (recordCacheReport m "dev-util/crush-0.101.0") (roCache o)
        Left err -> assertFailure (T.unpack err)
    assertEq "no compile cache events" 0 (length (compileCacheEvents evs))

testCacheAdvice :: IO ()
testCacheAdvice = withSystemTempDirectory "om-cache-events" $ \tmp -> do
  let gib = 1073741824
      k = "dev-db/dolt"
      es = [CacheEntry k (Live (30 * gib)) (Just 100000) Nothing, CacheEntry "dev-util/hk" (Evicted 99000 (46 * gib)) (Just 50000) Nothing]
      plan mode space = planCleanup (CleanupInput [k, "dev-util/hk"] [k, "dev-util/hk"] [] 100000 mode (Inspection es (space * gib) (100 * gib)))
      auto = plan CacheAuto 20
      partial = plan (CacheBytes (24 * gib)) 75
      complete m p starts stopped = do
        state <- newCacheState
        rememberCleanup state p
        forM_ starts $ \flag -> void (observeStart state ("mndz-cache-recreated " <> flag))
        finishCache m state tmp (pure 100000) (pure stopped) (const (pure ()))
  ((), evs) <- withRecorded $ \m -> do
    recordCleanup m auto
    complete m auto [] False
    recordCleanup m partial
    complete m partial ["1", "0", "1", "0"] True
    complete m partial ["1", "0", "1", "0"] False
    complete m partial ["1"] False
  case compileCacheEvents evs of
    [cleanup, held, explicit, logged, repeated] -> do
      let bytes n = toJSON (n * gib)
          labels ks = toJSON (ks :: [T.Text])
      forM_ [("budget_mode", String "auto"), ("max_size", Null), ("budget_bound", String "free-space"), ("budget", bytes 26), ("auto_budget", bytes 26), ("free_reserve", bytes 24), ("recent_use_14d", bytes 76), ("suggested_max_size", Null), ("newest_removed_age_s", Null), ("recreated", labels ["dev-util/hk"]), ("kept_for_command", labels [k])] $ \(name, value) ->
        assertEq (T.unpack name) (Just value) (field name cleanup)
      assertEq "partial suggestion" (Just (bytes 80)) (field "suggested_max_size" explicit)
      forM_ [(held, "not-due", 0, Null), (logged, "logged", 2, String "80GiB"), (repeated, "repeated", 1, String "80GiB")] $ \(e, outcome, count, choice) -> do
        assertEq "separate event" "compile-cache.advice" (evKind e)
        assertEq "outcome" (Just (String outcome)) (field "outcome" e)
        assertEq "actual starts" (Just count) (intField "recreated" e)
        assertEq "advice" (Just choice) (field "recommendation" e)
    other -> assertFailure ("unexpected compile cache events " <> show other)
