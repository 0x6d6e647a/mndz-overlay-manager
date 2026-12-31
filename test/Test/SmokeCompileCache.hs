{-# LANGUAGE OverloadedStrings #-}

-- | Unit coverage for the smoke compile cache: the Go trim check script
-- (and the same script against the host @go@), inspection parsing, the
-- cleanup planner, and the helper container over scripted Docker fakes.
module Test.SmokeCompileCache (tests) where

import CLI.Jobs (GrantState (..), ReadySnapshot (..), SharedWork (..), SmokeStage (..), StepPriority (..), WaitReason (..), directSmokeSetup, newReadyPool, readySnapshot, scheduledSmokeSetup, withReadyStep)
import Config.Types (CacheMaxSize (..), defaultSmokeCompileCacheMaxSize)
import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.Async (AsyncCancelled (..), cancel, mapConcurrently, wait, waitCatch, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, takeMVar)
import Control.Concurrent.STM (atomically, check)
import Control.Exception (AsyncException (..), fromException, throwIO, try)
import Control.Monad (forM_)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.List (isInfixOf)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Metrics.Core (noopMetrics)
import Overlay.Discovery (UnreadablePackage (..), packageNames)
import Overlay.Types (Ebuild (..))
import Process.Owner (Owner (..))
import Smoke.CompileCache
import Smoke.Type (SmokeType (..))
import System.Directory (createDirectoryIfMissing, doesPathExist, findExecutable, listDirectory, removeFile)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Process (CreateProcess (..), proc, readCreateProcessWithExitCode)
import System.Timeout (timeout)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Owner (sampleLabelFlags)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase, testCaseInfo)
import Update.FileLock (LockMode (..), acquireFileLock, releaseFileLock, tryAcquireFileLock, withFileLock)
import Update.Process (ProcessMode (..), ProcessRequest (..), ProcessResult (..))
import Update.Types (mkPackageKey)

tests :: TestTree
tests =
  testGroup
    "SmokeCompileCache"
    [ testGroup
        "go trim check"
        [ testCase "script: treatment, control, and verdicts" testTrimScript,
          testCaseInfo "script against the host go" testTrimHostGo
        ],
      testGroup
        "inspection"
        [ testCase "packages, missing last-used, filesystem" testInspectParse,
          testCase "malformed output is an error" testInspectMalformed
        ],
      testGroup
        "cleanup plan"
        [ testCase "package removed from the overlay" testPlanNotInInventory,
          testCase "caches unused for 30 days" testPlanIdle,
          testCase "over budget: least recently used first" testPlanOverBudget,
          testCase "concurrent command's cache is kept" testPlanConcurrent,
          testCase "little free space" testPlanLittleSpace,
          testCase "history and command protection" testHistory,
          testCase "removal and override messages" testMessages,
          testCase "recommendations and thresholds" testAdvice,
          testCase "delivery and cooldown" testDelivery,
          testCase "isolated volume lifecycle" testVolume,
          testCase "default budget" testPlanDefaultBudget,
          testCase "per-package sccache limit" testSccacheSize,
          testCase "reset one package" testPlanReset,
          testCase "directories to create and stamp" testPlanCreate,
          testCase "prefix-only cleanup evicts whole packages" testPlanOneType
        ],
      testGroup
        "helper"
        [ testCase "helper argv" testHelperArgs,
          testCase "apply script" testApplyScript,
          testCase "prepare: inspect, plan, apply" testPrepare,
          testCase "helper failure turns the cache off" testPrepareFails,
          testCase "cancel while the helper runs is not a failure" testPrepareCancelled,
          testCase "update queues only after locking and releases on cancellation" testScheduledCache,
          testCase "held lock delays a second cleanup" testPrepareLock,
          testCase "opt-out runs no helper" testOptOut,
          testCase "reset with no compile cache" testResetNoCache
        ],
      testGroup
        "package cache lock"
        [ testCase "a held package cache waits and logs" testPackageLockWaits,
          testCase "different packages do not wait" testPackageLockOther,
          testCase "no lock without the cache" testPackageLockOff
        ],
      testGroup
        "rust hook"
        [ testCase "exports, remap order, and guards" testSccacheHook,
          testCase "per-phase statistics" testSccacheStats,
          testCase "bashrc is valid bash" testBashrcSyntax
        ],
      testGroup
        "report"
        [ testCase "parse and line" testReport,
          testCase "rust statistics summed over phase files" testReportRust,
          testCase "invalid rust statistics count as zero" testReportRustInvalid,
          testCase "trim check warning names the version" testReportWarning
        ]
    ]

------------------------------------------------------------------------
-- Go trim check

testTrimScript :: IO ()
testTrimScript = do
  let s = goTrimCheckScript
  mapM_
    (\needle -> assertTrue ("script has " <> T.unpack needle) (needle `T.isInfixOf` s))
    [ "GOENV=off GOTOOLCHAIN=local GOPROXY=off GOFLAGS=",
      "\"encoding/json\"",
      "touch -d \"@$((now - 10 * 86400))\"",
      "cp -Rp \"$work/treat\" \"$work/control\"",
      "echo \"$now\" > \"$work/treat/trim.txt\"",
      "echo \"$((now - 2 * 86400))\" > \"$work/control/trim.txt\"",
      "if [ \"$control\" -gt 0 ]; then echo inconclusive",
      "elif [ \"$kept\" -gt 0 ]; then echo ok",
      "else echo fail"
    ]
  assertEq "ok" TrimOk (parseTrimCheck "noise\nok\n")
  assertEq "fail" TrimFail (parseTrimCheck "fail\n")
  assertEq "inconclusive" TrimInconclusive (parseTrimCheck "inconclusive\n")
  assertEq "garbage" TrimInconclusive (parseTrimCheck "go: command not found\n")

-- | The same script the container runs, against the development machine's
-- @go@; skipped (with a visible note) when @go@ is not installed.
testTrimHostGo :: IO String
testTrimHostGo = do
  found <- findExecutable "go"
  case found of
    Nothing -> pure "skipped: go is not on PATH"
    Just _ -> withSystemTempDirectory "om-go-trim" $ \tmp -> do
      let script = tmp </> "check.sh"
      TIO.writeFile script goTrimCheckScript
      inherited <- getEnvironment
      (_, out, err) <-
        readCreateProcessWithExitCode
          (proc "sh" [script]) {env = Just (("TMPDIR", tmp) : filter ((/= "TMPDIR") . fst) inherited), cwd = Just tmp}
          ""
      case parseTrimCheck (T.pack out) of
        TrimOk -> pure (lastLine err)
        other -> assertFailure ("go trim check: " <> show other <> "\n" <> err) >> pure ""
  where
    lastLine = maybe "" T.unpack . lastMay . filter (not . T.null) . map T.strip . T.lines . T.pack
    lastMay xs = if null xs then Nothing else Just (last xs)

------------------------------------------------------------------------
-- Inspection

gib :: Integer
gib = 1024 * 1024 * 1024

testInspectParse :: IO ()
testInspectParse = do
  insp <-
    assertRight "parses" $
      parseInspection "pkg 1024 1794900000 dev-util/crush\npkg 2048 - dev-util/beads\n\nfs 4000 8000\n"
  assertEq
    "one entry per package"
    [CacheEntry "dev-util/crush" (Live 1024) (Just 1794900000) Nothing, CacheEntry "dev-util/beads" (Live 2048) Nothing Nothing]
    (inEntries insp)
  assertTrue "inspection walks only the common volume" ("cd /cache\n" `T.isInfixOf` inspectScript && not ("/cache-prefix" `T.isInfixOf` inspectScript))
  assertEq "available" 4000 (inAvailable insp)
  assertEq "total" 8000 (inTotal insp)
  empty <- assertRight "empty volume" (parseInspection "fs 1 2\n")
  assertEq "no entries" [] (inEntries empty)

testInspectMalformed :: IO ()
testInspectMalformed = do
  _ <- assertLeft "garbage line" (parseInspection "pkg 12 - dev-util/crush\ndu: cannot read\nfs 1 2\n")
  _ <- assertLeft "bad size" (parseInspection "pkg big - dev-util/crush\nfs 1 2\n")
  _ <- assertLeft "key without category" (parseInspection "pkg 1 - crush\nfs 1 2\n")
  _ <- assertLeft "unknown volume" (parseInspection "pkg chroot 1 - dev-util/crush\nfs 1 2\n")
  forM_ ["-1 20 10", "30 20 10", "10 x 3", "10 20 -1", "10 20", "10 20 3 extra"] $ \fields -> do
    _ <- assertLeft "invalid history" (parseInspection ("removed " <> fields <> " - dev-util/hk\nfs 1 2\n"))
    pure ()
  _ <- assertLeft "duplicate history" (parseInspection "removed 1 2 3 - dev-util/hk\npkg 3 1 dev-util/hk\nfs 1 2\n")
  _ <- assertLeft "no filesystem line" (parseInspection "pkg 1 - dev-util/crush\n")
  pure ()

------------------------------------------------------------------------
-- Cleanup plan

now :: Integer
now = 1794900000

hour, day :: Integer
hour = 60 * 60
day = 24 * hour

entry :: Text -> Integer -> Maybe Integer -> CacheEntry
entry key size age = CacheEntry key (Live size) (fmap (now -) age) Nothing

history :: Text -> Integer -> Integer -> Integer -> CacheEntry
history k n used removed = (entry k 0 (Just used)) {ceContents = Evicted (now - removed) n}

input :: [CacheEntry] -> CleanupInput
input es =
  CleanupInput
    { ciInventory = ["dev-util/crush", "dev-util/beads", "dev-util/hk", "dev-lang/deno-bin", "dev-build/node-gyp"],
      ciSelected = [],
      ciReset = [],
      ciNow = now,
      ciMaxSize = CacheBytes (3 * gib),
      ciInspection = Inspection es (100 * gib) (200 * gib)
    }

testPlanNotInInventory :: IO ()
testPlanNotInInventory = do
  let plan = planCleanup (input [entry "dev-util/old" 10 (Just hour), entry "dev-util/crush" 10 (Just hour)])
  assertEq "removed" [("dev-util/old", RemovedNotInInventory)] (cpRemoved plan)
  assertEq "applied" ["dev-util/old"] (apRemove (cpApply plan))
  assertEq "prunes kept caches" True (apPrune (cpApply plan))
  -- A package whose directory cannot be read is still a package.
  let names = packageNames [Ebuild "dev-util" "crush" "1.0" "/ov/crush-1.0.ebuild"] [UnreadablePackage "dev-util" "codex" "permission denied"]
      unreadable = planCleanup (input [entry pkg 10 (Just hour) | pkg <- ["dev-util/crush", "dev-util/codex", "dev-util/old"]]) {ciInventory = names}
  assertEq "an unreadable package keeps its cache" [("dev-util/old", RemovedNotInInventory)] (cpRemoved unreadable)

testPlanIdle :: IO ()
testPlanIdle = do
  let plan =
        planCleanup
          (input [entry "dev-util/crush" 10 (Just (31 * day)), entry "dev-util/beads" 10 Nothing, entry "dev-util/hk" 10 (Just (29 * day))])
  assertEq "idle and never used" [("dev-util/crush", RemovedIdle), ("dev-util/beads", RemovedIdle)] (cpRemoved plan)

testPlanOverBudget :: IO ()
testPlanOverBudget = do
  let plan =
        planCleanup
          ( input
              [ entry "dev-util/crush" gib (Just (2 * day)),
                entry "dev-util/beads" gib (Just (5 * day)),
                entry "dev-util/hk" gib (Just (3 * day)),
                entry "dev-lang/deno-bin" gib (Just (4 * day))
              ]
          )
  assertEq "oldest first until it fits" [("dev-util/beads", RemovedOverBudget)] (cpRemoved plan)
  assertEq "before" (4 * gib) (cpSizeBefore plan)
  assertEq "after" (3 * gib) (cpSizeAfter plan)
  assertEq "no warning" Nothing (cpWarning plan)

testPlanConcurrent :: IO ()
testPlanConcurrent = do
  let plan =
        planCleanup
          ( input
              [ entry "dev-util/crush" (2 * gib) (Just hour),
                entry "dev-util/beads" (2 * gib) (Just (2 * day))
              ]
          )
  assertEq "only the older cache goes" [("dev-util/beads", RemovedOverBudget)] (cpRemoved plan)
  let busy =
        planCleanup
          ( input
              [ entry "dev-util/crush" (2 * gib) (Just hour),
                entry "dev-util/beads" (2 * gib) (Just (2 * hour))
              ]
          )
  assertEq "caches used within 24 hours are kept" [] (cpRemoved busy)
  assertTrue "over-budget warning" (maybe False ("24 hours" `T.isInfixOf`) (cpWarning busy))

testPlanLittleSpace :: IO ()
testPlanLittleSpace = do
  let half = gib `div` 2
      es = [entry "dev-util/crush" (gib - gib `div` 10 * 4) (Just (5 * day)), entry "dev-util/beads" (gib `div` 10 * 4) (Just (3 * day))]
      plan = planCleanup (input es) {ciInspection = Inspection es (gib + half) (8 * gib)}
  assertEq "budget is total + available - 2 GiB" half (cpBudget plan)
  assertEq "least recently used removed" [("dev-util/crush", RemovedOverBudget)] (cpRemoved plan)
  assertTrue "at least 2 GiB free after" (gib + half + (cpSizeBefore plan - cpSizeAfter plan) >= 2 * gib)
  assertEq "floored at zero" 0 (cpBudget (planCleanup (input []) {ciInspection = Inspection [] gib (10 * gib)}))

testPlanDefaultBudget :: IO ()
testPlanDefaultBudget = do
  assertEq "max size when space allows" (3 * gib) (cpBudget (planCleanup (input [])))
  let decide policy capacity free es = cpDecision (planCleanup (input es) {ciMaxSize = policy, ciInspection = Inspection es free capacity})
      auto free live past =
        decide
          defaultSmokeCompileCacheMaxSize
          (100 * gib)
          (free * gib)
          [entry "dev-util/hk" (live * gib) (Just day), history "dev-util/beads" (past * gib) (14 * day) day]
      baseline = auto 60 20 10
      high = auto 54 40 20
      low = auto 20 30 0
  assertEq "half filesystem" (50 * gib, "half-filesystem") (bEffective baseline, bBound baseline)
  assertEq "headroom includes evictions" (66 * gib, "recent-use") (bEffective high, bBound high)
  assertEq "free space" (26 * gib, "free-space") (bEffective low, bBound low)
  let explicit = decide (CacheBytes (48 * gib)) (100 * gib) (20 * gib) [entry "dev-util/hk" (30 * gib) (Just day)]
  assertEq "explicit tie" (48 * gib, 26 * gib, "size") (bEffective explicit, bAuto explicit, bBound explicit)
  assertEq "previous policy" (24 * gib) (bEffective (decide (CacheBytes (24 * gib)) (100 * gib) (60 * gib) []))
  let large = decide CacheAuto (300 * gib + 1) (200 * gib) [entry "dev-util/hk" 1 (Just day)]
  assertEq "round reserve and demand up, baseline down" (30 * gib + 1, 2, 150 * gib) (bReserve large, bTarget large, bEffective large)
  assertEq "target tie" "half-filesystem" (bBound (decide CacheAuto (110 * gib) (50 * gib) [entry "dev-util/hk" (50 * gib) (Just day)]))
  assertEq "zero floor" 0 (bEffective (decide CacheAuto (10 * gib) gib []))
  assertTrue "positive encodings even at zero" ("max_size = 1Ki" `T.isInfixOf` ccacheConf nativeCacheLayout 0 && "MNDZ_SCCACHE_SIZE=\"1M\"" `elem` cacheMakeConfLines nativeCacheLayout 0 Nothing)
  assertEq "ccache per package capped at 1 GiB" gib (packageCcacheSize (3 * gib))
  assertEq "ccache per package within a small budget" (gib `div` 2) (packageCcacheSize (gib `div` 2))

testSccacheSize :: IO ()
testSccacheSize = do
  assertEq "capped at 4 GiB" (4 * gib) (packageSccacheSize (24 * gib))
  assertEq "within a small budget" (3 * gib) (packageSccacheSize (3 * gib))
  let confLines budget = cacheMakeConfLines nativeCacheLayout budget Nothing
  assertTrue "24 GiB budget" ("MNDZ_SCCACHE_SIZE=\"4096M\"" `elem` confLines (24 * gib))
  assertTrue "3 GiB budget" ("MNDZ_SCCACHE_SIZE=\"3072M\"" `elem` confLines (3 * gib))
  assertTrue "ccache still 1 GiB" ("CCACHE_MAXSIZE=\"1048576Ki\"" `elem` confLines (24 * gib))
  assertTrue "ccache.conf from the budget" ("max_size = 1048576Ki" `T.isInfixOf` ccacheConf nativeCacheLayout (24 * gib))

-- | The body of one bashrc function.
bashrcFunction :: Text -> [Text]
bashrcFunction name =
  takeWhile (/= "}") (drop 1 (dropWhile (/= (name <> "() {")) (T.lines (portageBashrc nativeCacheLayout))))

testSccacheHook :: IO ()
testSccacheHook = do
  let hook = bashrcFunction "mndz_sccache_hook"
      body = T.unlines hook
  case hook of
    root : guard : _ -> do
      assertEq "cache root" "\tlocal root=/var/cache/mndz-compile" root
      mapM_
        (\needle -> assertTrue ("guard has " <> T.unpack needle) (needle `T.isInfixOf` guard))
        ["${EUID} -eq 0", "${CATEGORY}/${PN} == dev-util/sccache", "! -x /opt/mndz-compile/bin/sccache", "! -d ${root}/sccache"]
    _ -> assertFailure "empty sccache hook"
  mapM_
    (\needle -> assertTrue ("hook has " <> T.unpack needle) (needle `T.isInfixOf` body))
    [ "unset RUSTC_WRAPPER",
      "export RUSTC_WRAPPER=/opt/mndz-compile/bin/mndz-rustc-wrapper",
      "export SCCACHE_DIR=${root}/sccache",
      "SCCACHE_SERVER_UDS=${T}/sccache-${EBUILD_PHASE}.sock",
      "SCCACHE_IDLE_TIMEOUT=0",
      "export SCCACHE_BASEDIRS=${S}:${PORTAGE_BUILDDIR}",
      "SCCACHE_CACHE_SIZE=${MNDZ_SCCACHE_SIZE}",
      "SCCACHE_MAX_FRAME_LENGTH=104857600",
      "addwrite \"${SCCACHE_DIR}\"",
      "addwrite /var/tmp/mndz-sccache-stats"
    ]
  let builddir = "--remap-path-prefix=${PORTAGE_BUILDDIR}=/build"
      src = "--remap-path-prefix=${S}=/build/src"
      (beforeSrc, _) = T.breakOn src body
  assertTrue "both remaps" (builddir `T.isInfixOf` body && src `T.isInfixOf` body)
  assertTrue "build directory remap before the source remap" (builddir `T.isInfixOf` beforeSrc)
  assertTrue "the guard returns before any export" (T.breakOn "return 0" body `before` "export RUSTC_WRAPPER")
  assertTrue "compile and install phases only" (not ("pre_src_test() { mndz_cache_hook; mndz_sccache_hook" `T.isInfixOf` portageBashrc nativeCacheLayout))
  where
    before (pre, _) needle = not (needle `T.isInfixOf` pre)

testSccacheStats :: IO ()
testSccacheStats = do
  let stats = T.unlines (bashrcFunction "mndz_sccache_stats")
  mapM_
    (\needle -> assertTrue ("stats has " <> T.unpack needle) (needle `T.isInfixOf` stats))
    [ "[[ ${RUSTC_WRAPPER} == /opt/mndz-compile/bin/mndz-rustc-wrapper && -S ${SCCACHE_SERVER_UDS} ]] || return 0",
      "/var/tmp/mndz-sccache-stats/${CATEGORY}_${PF}.${EBUILD_PHASE}.json",
      "/opt/mndz-compile/bin/sccache --show-stats --stats-format json",
      "/opt/mndz-compile/bin/sccache --stop-server"
    ]

testBashrcSyntax :: IO ()
testBashrcSyntax = withSystemTempDirectory "om-bashrc" $ \tmp -> do
  let file = tmp </> "bashrc"
  TIO.writeFile file (portageBashrc nativeCacheLayout)
  (code, _, err) <- readCreateProcessWithExitCode (proc "bash" ["-n", file]) ""
  assertEq ("bash -n: " <> err) ExitSuccess code
  TIO.writeFile file (portageBashrc prefixCacheLayout)
  (codeP, _, errP) <- readCreateProcessWithExitCode (proc "bash" ["-n", file]) ""
  assertEq ("bash -n prefix: " <> errP) ExitSuccess codeP

testPlanReset :: IO ()
testPlanReset = do
  let plan =
        planCleanup
          (input [entry "dev-util/crush" 10 (Just hour), entry "dev-util/beads" 10 (Just hour)])
            { ciSelected = ["dev-util/crush"],
              ciReset = ["dev-util/crush"]
            }
  assertEq "only the reset package" [("dev-util/crush", RemovedReset)] (cpRemoved plan)
  assertEq "recreated empty" ["dev-util/crush"] (apCreate (cpApply plan))

testPlanCreate :: IO ()
testPlanCreate = do
  let plan =
        planCleanup
          (input [entry "dev-util/crush" 10 (Just hour)])
            { ciSelected = ["dev-util/crush", "dev-util/beads"]
            }
  assertEq "missing directory created" ["dev-util/beads"] (apCreate (cpApply plan))
  assertEq "every selected cache prepared" ["dev-util/crush", "dev-util/beads"] (apStamp (cpApply plan))

testPlanOneType :: IO ()
testPlanOneType = withSystemTempDirectory "om-prefix-only" $ \tmp -> do
  let packages = "pkg 4294967296 1794600000 - dev-util/beads\npkg 1073741824 1794899000 - dev-util/crush\nfs 107374182400 214748364800\n"
  fake <- newFake (helperFake packages)
  let cfg = (prepareCfg fake (tmp </> "lock")) {pcTypes = [Prefix], pcHelper = helperCfg {hcImage = "prefix"}}
  result <- prepareCompileCache directSmokeSetup (const (pure ())) cfg
  assertEq "oldest whole package" (Just [("dev-util/beads", RemovedOverBudget)]) (cpRemoved <$> prPlan result)
  assertEq "all five GiB count" (Just (5 * gib, gib)) ((\p -> (cpSizeBefore p, cpSizeAfter p)) <$> prPlan result)
  logs <- newIORef []
  reset <- prepareCompileCache directSmokeSetup (\line -> modifyIORef' logs (<> [line])) cfg {pcReset = ["dev-util/crush"]}
  assertEq "only one package reset" (Just ["dev-util/crush"]) (apRemove . cpApply <$> prPlan reset)
  assertEq "reset message" ["compile cache reset covered both types (native and prefix)"] =<< readIORef logs

------------------------------------------------------------------------
-- Helper

helperCfg :: HelperCfg
helperCfg = HelperCfg {hcImage = "mndz-overlay-manager/smoke:local", hcPrefixUid = 1000, hcRunId = "r1", hcOwner = Owner 4242 (Just 100)}

testHelperArgs :: IO ()
testHelperArgs = do
  let args = helperArgs helperCfg "true"
  assertEq "run --rm" ["run", "--rm"] (take 2 args)
  assertTrue "no network" (isSub ["--network", "none"] args)
  assertTrue "owner labels" (isSub (sampleLabelFlags "r1") args)
  assertTrue "whole volume at /cache" (isSub ["--mount", "type=volume,src=mndz-smoke-compile-cache,dst=/cache"] args)
  assertEq "only one volume" 1 (length (filter (== "--mount") args))
  assertTrue "no capability" ("--cap-add" `notElem` args)
  assertEq "image and script last" ["mndz-overlay-manager/smoke:local", "sh", "-c", "true"] (drop (length args - 4) args)

testApplyScript :: IO ()
testApplyScript = do
  let s = applyScript 1000 (Apply ["dev-util/old"] [] ["dev-util/crush"] ["dev-util/crush"] True)
  forM_ ["rm -rf -- '/cache/dev-util/old'", "-o 0 -g 0 -m 0755 -- \"$d/meta\"", "-o 0 -g 250 -m 2775 -- \"$d/shared\"", "-o 0 -g 250 -m 2775 -- \"$d/native$s\"", "-o 1000 -g 1000 -m 2775 -- \"$d/prefix$s\"", "date +%s > '/cache/dev-util/crush/meta/.prepared'"] $ \needle ->
    assertTrue (T.unpack needle) (T.isInfixOf needle s)
  assertEq "created once" 1 (length (filter (T.isPrefixOf "for s in ") (T.lines s)))
  let reset = applyScript 1000 (Apply ["dev-util/crush"] [] [] [] False)
  assertTrue "no creation or prune during reset" (not (any (`T.isInfixOf` reset) ["find ", "install "]))
  let parts ty = map (last . T.splitOn "volume-subpath=dev-util/hk/" . T.pack) (compileCacheMounts ty (mkPackageKey "dev-util" "hk"))
  assertEq "native mounts" ["native", "meta", "shared/go", "shared/sccache"] (parts Native)
  assertEq "prefix mounts" ["prefix", "meta", "shared"] (parts Prefix)

data Fake = Fake
  { fCalls :: IORef [[String]],
    fRespond :: [String] -> ProcessResult
  }

newFake :: ([String] -> ProcessResult) -> IO Fake
newFake respond = Fake <$> newIORef [] <*> pure respond

runFake :: Fake -> ProcessRequest -> IO ProcessResult
runFake fake req = do
  let args = case prMode req of
        ExecCmd c as -> c : as
        ShellCmd s -> ["sh", "-c", s]
  modifyIORef' (fCalls fake) (++ [args])
  pure (fRespond fake args)

ok :: String -> ProcessResult
ok out = ProcessResult ExitSuccess out ""

-- | Inspect prints the given output; apply succeeds.
helperFake :: String -> [String] -> ProcessResult
helperFake inspected args
  | any ("du -sb" `isInfixOf`) args = ok inspected
  | otherwise = ok ""

prepareCfg :: Fake -> FilePath -> PrepareCfg
prepareCfg fake lockPath =
  PrepareCfg
    { pcRun = runFake fake,
      pcTypes = [Native],
      pcHelper = helperCfg,
      pcLockPath = lockPath,
      pcNow = pure now,
      pcMaxSize = CacheBytes (3 * gib),
      pcInventory = ["dev-util/crush", "dev-util/beads"],
      pcSelected = ["dev-util/crush"],
      pcReset = [],
      pcEnabled = True
    }

scriptOf :: [String] -> String
scriptOf = last

testPrepare :: IO ()
testPrepare =
  withSystemTempDirectory "om-cc-prepare" $ \tmp -> do
    fake <- newFake (helperFake "pkg 100 1794899000 dev-util/crush\npkg 50 - dev-util/old\nfs 107374182400 214748364800\n")
    r <- prepareCompileCache directSmokeSetup (const (pure ())) (prepareCfg fake (tmp </> "compile-cache.lock"))
    assertEq "cache on with the 3 GiB budget" (CacheOn (3 * gib)) (prUse r)
    assertEq "no warnings" [] (prWarnings r)
    assertEq "old package removed" (Just [("dev-util/old", RemovedNotInInventory)]) (cpRemoved <$> prPlan r)
    calls <- readIORef (fCalls fake)
    case calls of
      [inspect, apply] -> do
        assertEq "docker" ["docker"] (take 1 inspect)
        assertTrue "inspect lists packages and free space" ("df -B1" `isInfixOf` scriptOf inspect)
        assertTrue "apply removes the old package" ("rm -rf -- '/cache/dev-util/old'" `isInfixOf` scriptOf apply)
        assertTrue "apply keeps crush" (not ("rm -rf -- '/cache/dev-util/crush'" `isInfixOf` scriptOf apply))
        assertTrue "apply protects crush" ("date +%s > '/cache/dev-util/crush/meta/.prepared'" `isInfixOf` scriptOf apply)
      other -> assertFailure ("expected inspect and apply, got " <> show (length other))

testPrepareFails :: IO ()
testPrepareFails =
  withSystemTempDirectory "om-cc-fail" $ \tmp -> do
    fake <- newFake (const (ProcessResult (ExitFailure 125) "" "docker: Error response from daemon: no such image\n"))
    r <- prepareCompileCache directSmokeSetup (const (pure ())) (prepareCfg fake (tmp </> "compile-cache.lock"))
    assertEq "cache off" CacheOff (prUse r)
    case prWarnings r of
      [w] -> assertTrue "warning names the cause" ("no such image" `T.isInfixOf` w && "without the compile cache" `T.isInfixOf` w)
      other -> assertFailure ("expected one warning, got " <> show other)
    calls <- readIORef (fCalls fake)
    assertEq "no apply after a failed inspect" 1 (length calls)
    malformed <- newFake (helperFake "garbage\n")
    r2 <- prepareCompileCache directSmokeSetup (const (pure ())) (prepareCfg malformed (tmp </> "compile-cache.lock"))
    assertEq "malformed inspection turns the cache off" CacheOff (prUse r2)

-- | A cancel that arrives while the helper container runs is rethrown, not
-- turned into a @running without the compile cache@ warning.
testPrepareCancelled :: IO ()
testPrepareCancelled =
  withSystemTempDirectory "om-cc-cancel" $ \tmp -> do
    started <- newEmptyMVar
    never <- newEmptyMVar
    fake <- newFake (const (ok ""))
    let blocking _ = putMVar started () >> readMVar never
        cfg = (prepareCfg fake (tmp </> "compile-cache.lock")) {pcRun = blocking}
    r <- timeout 2000000 $ withAsync (prepareCompileCache directSmokeSetup (const (pure ())) cfg) $ \a -> do
      takeMVar started
      cancel a
      waitCatch a
    case r of
      Nothing -> assertFailure "prepareCompileCache did not stop within 2 s of the cancel"
      Just (Right res) -> assertFailure ("expected the cancel to be rethrown, got " <> show (prWarnings res))
      Just (Left e) -> assertEq "AsyncCancelled rethrown" (Just AsyncCancelled) (fromException e)

testScheduledCache :: IO ()
testScheduledCache =
  withSystemTempDirectory "om-cc-scheduled" $ \tmp -> do
    pool <- newReadyPool @Int noopMetrics 2
    fake <- newFake (helperFake "fs 107374182400 214748364800\n")
    observations <- newIORef []
    let path = tmp </> "compile-cache.lock"
        setup = scheduledSmokeSetup pool
        snapshot = atomically (readySnapshot pool)
        cache state = [(SmokePrerequisite MaintainCache, state)]
        await state = atomically $ do
          view <- readySnapshot pool
          check (sharedGrants view == cache state)
        lockHeld =
          tryAcquireFileLock ExclusiveLock path >>= \case
            Nothing -> pure True
            Just lock -> False <$ releaseFileLock lock
        helper request = do
          held <- lockHeld
          view <- snapshot
          modifyIORef' observations (++ [(held, view)])
          runFake fake request
        cfg = (prepareCfg fake path) {pcRun = helper}
        prepare = prepareCompileCache setup (const (pure ())) cfg
        package key = withReadyStep pool (Just key) OrdinaryStep
        full action = do
          started <- newEmptyMVar
          finish <- newEmptyMVar
          withAsync (package 1 (putMVar started () >> takeMVar finish)) $ \first -> do
            takeMVar started
            package 2 action
            putMVar finish ()
            wait first
        exercise = do
          held <- acquireFileLock ExclusiveLock path
          withAsync prepare $ \worker -> do
            await (Released CompileCacheLock)
            full $ do
              assertEq "both jobs available during lock wait" 2 . jobsUsed =<< snapshot
              releaseFileLock held
              await AwaitExecution
              assertEq "lock acquired before queuing" True =<< lockHeld
              assertEq "no inspection before grant" [] =<< readIORef observations
            result <- wait worker
            assertEq "enabled" (CacheOn (3 * gib)) (prUse result)
          seen <- readIORef observations
          assertEq "inspect and apply under the lock and grant" (replicate 2 (True, cache Executing)) [(locked, sharedGrants view) | (locked, view) <- seen]
          full $ do
            withAsync prepare $ \pending -> do
              await AwaitExecution
              cancel pending
            assertEq "cancel clears registration" [] . sharedGrants =<< snapshot
            withFileLock ExclusiveLock path $ do
              disabled <- prepareCompileCache setup (const (pure ())) cfg {pcEnabled = False}
              assertEq "disabled bypasses both waits" (PrepareResult CacheOff Nothing []) disabled
          assertEq "no extra helpers" seen =<< readIORef observations
          assertEq "pool empty" (ReadySnapshot 2 0 0 Map.empty []) =<< snapshot
    assertEq "cache handoff completes" (Just ()) =<< timeout 5000000 exercise

testPrepareLock :: IO ()
testPrepareLock =
  withSystemTempDirectory "om-cc-lock" $ \tmp -> do
    let lockPath = tmp </> "compile-cache.lock"
    held <- acquireFileLock ExclusiveLock lockPath
    fake <- newFake (helperFake "fs 107374182400 214748364800\n")
    done <- newEmptyMVar
    _ <- forkIO (prepareCompileCache directSmokeSetup (const (pure ())) (prepareCfg fake lockPath) >>= putMVar done)
    threadDelay 200000
    waiting <- readIORef (fCalls fake)
    assertEq "no helper while another cleanup holds the lock" 0 (length waiting)
    releaseFileLock held
    r <- takeMVar done
    assertEq "cache on after the lock is released" (CacheOn (3 * gib)) (prUse r)
    calls <- readIORef (fCalls fake)
    assertEq "inspect and apply ran" 2 (length calls)

testOptOut :: IO ()
testOptOut =
  withSystemTempDirectory "om-cc-off" $ \tmp -> do
    fake <- newFake (const (ok ""))
    r <- prepareCompileCache directSmokeSetup (const (pure ())) (prepareCfg fake (tmp </> "l")) {pcEnabled = False}
    assertEq "off" (PrepareResult CacheOff Nothing []) r
    calls <- readIORef (fCalls fake)
    assertEq "no helper container" [] calls

testResetNoCache :: IO ()
testResetNoCache =
  withSystemTempDirectory "om-cc-reset" $ \tmp -> do
    fake <- newFake (const (ok ""))
    r <- prepareCompileCache directSmokeSetup (const (pure ())) (prepareCfg fake (tmp </> "l")) {pcEnabled = False, pcReset = ["dev-util/crush"]}
    assertEq "runs use no cache" CacheOff (prUse r)
    calls <- readIORef (fCalls fake)
    case calls of
      [apply] -> do
        assertTrue "deletes crush" ("rm -rf -- '/cache/dev-util/crush'" `isInfixOf` scriptOf apply)
        assertTrue "keeps other packages" (not ("dev-util/beads" `isInfixOf` scriptOf apply))
        assertTrue "no cleanup" (not ("find " `isInfixOf` scriptOf apply))
      other -> assertFailure ("expected one apply, got " <> show (length other))
    prefixOnly <- newFake (const (ok ""))
    _ <- prepareCompileCache directSmokeSetup (const (pure ())) (prepareCfg prefixOnly (tmp </> "l")) {pcEnabled = False, pcReset = ["dev-util/crush"], pcTypes = [Prefix]}
    pcalls <- readIORef (fCalls prefixOnly)
    case pcalls of
      [apply] -> do
        assertTrue "deletes the entire package" ("rm -rf -- '/cache/dev-util/crush'" `isInfixOf` scriptOf apply)
        assertTrue "no conversion" (not ("> .layout" `isInfixOf` scriptOf apply))
      other -> assertFailure ("expected one apply, got " <> show (length other))

------------------------------------------------------------------------
-- Package cache lock

testPackageLockWaits :: IO ()
testPackageLockWaits =
  withSystemTempDirectory "om-cc-pkglock" $ \tmp -> do
    let hk = mkPackageKey "dev-util" "hk"
    assertEq "lock path" (tmp </> "compile-cache.d/dev-util/hk.lock") (packageCacheLockPath tmp "dev-util/hk")
    held <- acquireFileLock ExclusiveLock (packageCacheLockPath tmp "dev-util/hk")
    logs <- newIORef []
    started <- newIORef False
    done <- newEmptyMVar
    _ <- forkIO $ do
      withPackageCache (\l -> modifyIORef' logs (++ [l])) tmp (CacheOn gib) hk (modifyIORef' started (const True))
      putMVar done ()
    threadDelay 200000
    waiting <- readIORef logs
    assertEq "logs the wait" ["waiting for the compile cache of dev-util/hk, in use by another command"] waiting
    early <- readIORef started
    assertTrue "the run does not start while the cache is held" (not early)
    releaseFileLock held
    takeMVar done
    ran <- readIORef started
    assertTrue "the run starts after release" ran

testPackageLockOther :: IO ()
testPackageLockOther =
  withSystemTempDirectory "om-cc-pkglock" $ \tmp -> do
    held <- acquireFileLock ExclusiveLock (packageCacheLockPath tmp "dev-util/hk")
    logs <- newIORef []
    r <- withPackageCache (\l -> modifyIORef' logs (++ [l])) tmp (CacheOn gib) (mkPackageKey "dev-util" "usage") (pure (42 :: Int))
    assertEq "ran" 42 r
    said <- readIORef logs
    assertEq "no wait" [] said
    releaseFileLock held

testPackageLockOff :: IO ()
testPackageLockOff =
  withSystemTempDirectory "om-cc-pkglock" $ \tmp -> do
    let hk = mkPackageKey "dev-util" "hk"
    held <- acquireFileLock ExclusiveLock (packageCacheLockPath tmp "dev-util/hk")
    r <- withPackageCache (const (pure ())) (tmp </> "other") CacheOff hk (pure (7 :: Int))
    assertEq "ran without the lock" 7 r
    exists <- doesPathExist (tmp </> "other")
    assertTrue "no lock file" (not exists)
    releaseFileLock held

------------------------------------------------------------------------
-- Report

testReport :: IO ()
testReport = do
  let out =
        "ccache cache_miss\t73\nccache direct_cache_hit\t17\nccache preprocessed_cache_hit\t16\n\
        \ccache local_storage_hit\t33\ngo-before 839\ngo-after 851\n"
      r = parseReport out (Just ("go1.27.3", TrimOk))
  assertEq "report" (CacheReport 33 73 0 0 Map.empty 12 (Just ("go1.27.3", TrimOk)) Nothing False False) r
  assertEq
    "line"
    "compile cache: ccache 33 hits, 73 misses; rust 0/0; go cache +12 entries; go trim check ok (go1.27.3)"
    (reportLine r)
  assertEq "missing counters are zero" (CacheReport 0 0 0 0 Map.empty 0 Nothing Nothing False False) (parseReport "" Nothing)
  assertTrue
    "script prints each stats file after a marker"
    ("for f in /var/tmp/mndz-sccache-stats/*.json; do [ -f \"$f\" ] || continue; printf 'sccache-stats %s\\n' \"${f##*/}\"; cat \"$f\"; echo; done" `T.isInfixOf` reportScript True)

-- | Shaped like sccache 0.20.1 @--show-stats --stats-format json@.
sccacheJson :: Int -> Int -> Text -> Text
sccacheJson hits misses notCached =
  "{\"stats\":{\"compile_requests\":120,\"requests_executed\":90,\
  \\"cache_hits\":{\"counts\":{\"Rust\":"
    <> tshow' hits
    <> "},\"adv_counts\":{\"rust\":"
    <> tshow' hits
    <> "}},\"cache_misses\":{\"counts\":{\"Rust\":"
    <> tshow' misses
    <> "},\"adv_counts\":{}},\"cache_timeouts\":0,\"not_cached\":{"
    <> notCached
    <> "},\"cache_write_errors\":0},\"cache_location\":\"Local disk: \\\"/var/cache/mndz-compile/sccache\\\"\",\"version\":\"0.20.1\"}"
  where
    tshow' = T.pack . show

testReportRust :: IO ()
testReportRust = do
  let out =
        "ccache cache_miss\t2\ngo-before 0\ngo-after 0\n"
          <> "sccache-stats dev-util_hk-2.14.0.compile.json\n"
          <> sccacheJson 80 12 "\"crate-type (bin)\":62,\"crate-type (proc-macro)\":4"
          <> "\n"
          <> "sccache-stats dev-util_hk-2.14.0.install.json\n"
          <> sccacheJson 3 1 "\"crate-type (bin)\":1"
          <> "\n"
      r = parseReport out Nothing
  assertEq "zero measured before Rust stats" (Just 0) (crCacheBytes (parseReport ("cache-bytes 0\n" <> out) Nothing))
  assertEq "unreadable" Nothing (crCacheBytes (parseReport ("cache-bytes ?\n" <> out) Nothing))
  assertTrue "no size probe when disabled" (not ("du -sb" `T.isInfixOf` reportScript False))
  assertEq "rust hits" 83 (crRustHits r)
  assertEq "rust misses" 13 (crRustMisses r)
  assertEq "not cached by reason" (Map.fromList [("crate-type (bin)", 63), ("crate-type (proc-macro)", 4)]) (crRustNotCached r)
  assertEq "ccache still parsed" 2 (crCcacheMisses r)
  assertEq "line" "compile cache: ccache 0 hits, 2 misses; rust 83/13; go cache +0 entries" (reportLine r)

testReportRustInvalid :: IO ()
testReportRustInvalid = do
  let out =
        "sccache-stats a.compile.json\n{not json\n"
          <> "sccache-stats b.compile.json\n"
          <> sccacheJson 5 2 ""
          <> "\nsccache-stats c.install.json\n\n"
          <> "sccache-stats d.install.json\n{\"stats\":{}}\n"
      r = parseReport out Nothing
  assertEq "only the valid file counts" (5, 2) (crRustHits r, crRustMisses r)
  assertEq "no reasons" Map.empty (crRustNotCached r)
  assertEq "no files is zero" (0, 0) (crRustHits (parseReport "ccache cache_miss\t1\n" Nothing), crRustMisses (parseReport "" Nothing))

testReportWarning :: IO ()
testReportWarning = do
  assertEq "ok has no warning" Nothing (reportWarning (CacheReport 0 0 0 0 Map.empty 0 (Just ("go1.27.3", TrimOk)) Nothing False False))
  assertEq "inconclusive has no warning" Nothing (reportWarning (CacheReport 0 0 0 0 Map.empty 0 (Just ("go1.27.3", TrimInconclusive)) Nothing False False))
  case reportWarning (CacheReport 0 0 0 0 Map.empty 0 (Just ("go1.28.0", TrimFail)) Nothing False False) of
    Just w -> assertTrue "names the version" ("not suppressed for go1.28.0" `T.isInfixOf` w)
    Nothing -> assertFailure "expected a warning"

isSub :: (Eq a) => [a] -> [a] -> Bool
isSub needle hay = any (\t -> take (length needle) t == needle) (tailsOf hay)
  where
    tailsOf [] = [[]]
    tailsOf xs@(_ : rest) = xs : tailsOf rest

testHistory :: IO ()
testHistory = do
  let key = "dev-util/hk"
      old = history key (3 * gib) (13 * day) day
      ci = (input [old]) {ciSelected = [key], ciMaxSize = CacheBytes 0}
      plan = planCleanup ci
      later = planCleanup ci {ciNow = now + 2 * day}
  assertEq "logical size and former demand" (0, 0, 3 * gib) (cpSizeBefore plan, cpSizeAfter plan, bDemand (cpDecision plan))
  assertEq "age of last use determines demand" (0, [key]) (bDemand (cpDecision later), cpCandidates later)
  forM_ [ci {ciReset = [key]}, ci {ciInventory = []}, ci {ciNow = now + 18 * day}] $ \expired -> do
    let gone = planCleanup expired
    assertEq "history removed, never charged again" ([key], [], Nothing, [], 0) (apRemove (cpApply gone), cpRemoved gone, removalSummary gone, cpCandidates gone, bDemand (cpDecision gone))
  let dolt = "dev-db/dolt"
      held = "dev-util/beads"
      es = [entry k (2 * gib) (Just (5 * day)) | k <- [dolt, held]] <> [entry key gib (Just day)]
      gate = planCleanup (input es) {ciInventory = [key, dolt, held], ciSelected = [dolt, held]}
  assertEq "one entry per package, including held" [dolt, held] (cpProtected gate)
  assertEq "24h boundary" [(key, RemovedOverBudget)] (cpRemoved gate)
  assertTrue "protected excess" (maybe False (T.isInfixOf "protected for this command") (cpWarning gate))
  let pending = (entry key gib Nothing) {cePrepared = Just now}
      waiting = (input [pending]) {ciMaxSize = CacheBytes 0}
  assertEq "waiting, no demand" ([], 0) (cpRemoved (planCleanup waiting), bDemand (cpDecision (planCleanup waiting)))
  assertEq "pending expires" [(key, RemovedIdle)] (cpRemoved (planCleanup waiting {ciNow = now + day}))
  assertEq "selected stale still expires" [(key, RemovedIdle)] (cpRemoved (planCleanup (input [entry key gib (Just (31 * day))]) {ciSelected = [key]}))

testMessages :: IO ()
testMessages = withSystemTempDirectory "om-messages" $ \tmp -> do
  let es = [entry "dev-util/hk" (177 * gib `div` 10 + 1) (Just day), entry "dev-util/beads" gib Nothing, entry "dev-util/old" gib Nothing, entry "dev-util/crush" gib (Just day)]
      plan = planCleanup (input es) {ciReset = ["dev-util/crush"]}
      summary = fromMaybe "" (removalSummary plan)
  forM_ ["4 caches", "20.7 GiB", "1 reset", "1 outside inventory", "1 idle", "1 for budget", "17.7 GiB", "budget 3 GiB", "1d ago", "kept 0 B"] $ \part ->
    assertTrue (T.unpack summary) (part `T.isInfixOf` summary)
  let keys = ["cat/p" <> T.pack (show i) | i <- [1 .. 33 :: Int]]
      bytes = 177 * gib `div` 330 + 1
      bulk = [entry k bytes (Just day) | k <- keys] <> [entry "cat/kept" (24 * gib) (Just hour)]
      line = removalSummary (planCleanup (input bulk) {ciInventory = "cat/kept" : keys, ciMaxSize = CacheBytes (24 * gib)})
  assertTrue "one line for 33 caches" (maybe False (\l -> all (`T.isInfixOf` l) ["33 caches", "17.7 GiB", "budget 24 GiB", "kept 24 GiB"]) line)
  fake <- newFake (helperFake "fs 53687091200 107374182400\n")
  let prepare n enabled = prWarnings <$> prepareCompileCache directSmokeSetup (const (pure ())) (prepareCfg fake (tmp </> "lock")) {pcMaxSize = CacheBytes (n * gib), pcEnabled = enabled}
  first <- prepare 80 True
  assertEq "override repeats" first =<< prepare 80 True
  assertTrue "clamped override" (case first of [l] -> all (`T.isInfixOf` l) ["80 GiB", "48 GiB", "26 GiB", "2 GiB", "\"auto\""]; _ -> False)
  assertEq "equal" [] =<< prepare 26 True
  assertEq "disabled" [] =<< prepare 80 False
  spacious <- newFake (helperFake "fs 107374182400 107374182400\n")
  enabled <- prepareCompileCache directSmokeSetup (const (pure ())) (prepareCfg spacious (tmp </> "lock")) {pcMaxSize = CacheBytes (80 * gib)}
  assertEq "unclamped override" (CacheOn (80 * gib)) (prUse enabled)
  assertTrue "comparison even without removals" (case prWarnings enabled of [l] -> "50 GiB" `T.isInfixOf` l && not ("effective budget" `T.isInfixOf` l); _ -> False)

-- Run the generated scripts in an isolated volume, emulating only ownership.
testVolume :: IO ()
testVolume = withSystemTempDirectory "om-volumes" $ \tmp -> do
  let root = tmp </> "cache"
      path = root </> "dev-util/hk"
      meta = path </> "meta"
      key = "dev-util/hk"
      execute script = do
        let body = "set -eu\ninstall() { for arg do case \"$arg\" in /*) mkdir -p -- \"$arg\";; esac; done; }\ndate() { echo 1794900000; }\n" <> T.replace "/cache" (T.pack root) script
        (code, out, err) <- readCreateProcessWithExitCode (proc "sh" ["-s"]) (T.unpack body)
        pure (ProcessResult code out err)
      run script = do
        r <- execute script
        assertEq (prStderr r) ExitSuccess (prExitCode r)
        pure (prStdout r)
      inspect = run inspectScript >>= assertRight "inspect fixture" . parseInspection . T.pack
      apply = run . applyScript 1000 . cpApply
      plan insp selected = planCleanup (input []) {ciInspection = insp, ciMaxSize = CacheBytes 0, ciSelected = selected}
  fake <- newFake (const (ok ""))
  let cfg =
        (prepareCfg fake (tmp </> "maintenance"))
          { pcSelected = [key],
            pcInventory = [key],
            pcTypes = [Native, Prefix],
            pcMaxSize = CacheAuto,
            pcRun = \req -> case prMode req of
              ExecCmd _ args -> execute (T.pack (scriptOf args))
              _ -> assertFailure "expected docker exec"
          }
      reset = cfg {pcEnabled = False, pcReset = [key]}
  createDirectoryIfMissing True path
  writeFile (root </> "old") "preserve"
  _ <- prepareCompileCache directSmokeSetup (const (pure ())) reset
  assertEq "legacy reset skips conversion" False =<< doesPathExist (root </> ".layout")
  assertEq "legacy reset deletes selected package" False =<< doesPathExist path
  assertEq "unrelated file kept" True =<< doesPathExist (root </> "old")
  createDirectoryIfMissing True path
  logs <- newIORef []
  let say line = modifyIORef' logs (<> [line])
  _ <- prepareCompileCache directSmokeSetup say cfg
  _ <- prepareCompileCache directSmokeSetup say cfg
  messages <- readIORef logs
  assertTrue "converted once" (case messages of [line] -> all (`T.isInfixOf` line) ["emptied", "starts empty", "docker volume rm mndz-smoke-prefix-compile-cache"]; _ -> False)
  assertEq "discard old layout" False =<< doesPathExist (root </> "old")
  assertEq "layout" "2\n" =<< readFile (root </> ".layout")
  forM_ ["shared/go", "shared/sccache", "native/ccache", "prefix/go"] $ \store -> writeFile (path </> store </> "data") "payload"
  writeFile (meta </> ".last-used") (show (now - 2 * day))
  writeFile (meta </> ".prepared") (show (now - 2 * day))
  before <- inspect
  let evict = plan before []
  _ <- apply evict
  assertEq "only meta remains" ["meta"] =<< listDirectory path
  marked <- inspect
  let prepare = plan marked [key]
  assertEq "one selected marker" [key] (cpCandidates prepare)
  assertEq "preserves demand" (cpSizeBefore evict) (bDemand (cpDecision prepare))
  _ <- apply prepare
  pending <- inspect
  assertEq "no refreshed use" [Just (now - 2 * day)] (map ceLastUsed (inEntries pending))
  assertEq "held candidates still there" (cpCandidates prepare) (cpCandidates (plan pending [key]))
  assertEq "no double eviction" ([], 0) (cpRemoved (plan pending []), cpSizeBefore (plan pending []))
  state <- newCacheState
  let start ty = withPackageCache (const (pure ())) tmp (CacheOn 0) (mkPackageKey "dev-util" "hk") $ do
        assertTrue "same metadata across types" (any (isInfixOf "volume-subpath=dev-util/hk/meta") (compileCacheMounts ty (mkPackageKey "dev-util" "hk")))
        out <- run (T.replace cacheMetaDir "/cache/dev-util/hk/meta" cacheStartScript)
        observeStart state out
  claims <- mapConcurrently start (concat (replicate 4 [Native, Prefix]))
  assertEq "one claim across eight starts" 1 (length (filter id claims))
  live <- inspect
  assertEq "now live" [Just now] (map ceLastUsed (inEntries live))
  assertEq "concurrent cleanup keeps package" [] (cpRemoved (plan live []))
  let stale = ["shared/go/ab/entry-a", "prefix/go/cd/entry-d", "native/zig/old", "prefix/zig/old", "prefix/sccache/old"]
  forM_ ("shared/sccache/old" : stale) $ \file -> do
    createDirectoryIfMissing True (takeDirectory (path </> file))
    writeFile (path </> file) "stale"
    _ <- run ("touch -d '31 days ago' /cache/dev-util/hk/" <> T.pack file)
    pure ()
  writeFile (path </> "prefix/zig/fresh") "new"
  _ <- apply (planCleanup (input []) {ciInspection = live})
  forM_ stale $ \file -> assertEq file False =<< doesPathExist (path </> file)
  forM_ ["shared/sccache/old", "prefix/zig/fresh"] $ \file -> assertEq file True =<< doesPathExist (path </> file)
  forM_ [14 * day, 14 * day + 1] $ \age -> do
    writeFile (meta </> ".removed") (unwords (map show [now - 20 * day, now - age, 123]) <> "\n")
    assertEq "inclusive eviction window" (age == 14 * day) =<< start Native
    assertEq "consumed even if expired" False =<< doesPathExist (meta </> ".removed")
  writeFile (meta </> ".removed") "bad\n"
  invalid <- run inspectScript
  _ <- assertLeft "malformed marker" (parseInspection (T.pack invalid))
  result <- prepareCompileCache directSmokeSetup say reset
  assertEq "off reset" [] (prWarnings result)
  assertEq "history cleared with caching off" False =<< doesPathExist path
  removeFile (root </> ".layout")
  empty <- inspect
  assertEq "empty volume initialized" [] (inEntries empty)
  assertEq "version" "2\n" =<< readFile (root </> ".layout")
  writeFile (root </> ".layout") "99\n"
  createDirectoryIfMissing True path
  refused <- prepareCompileCache directSmokeSetup say cfg
  assertEq "unknown layout" CacheOff (prUse refused)
  assertTrue "distinct status and reason" (any (T.isInfixOf "42: unknown compile cache layout") (prWarnings refused))
  assertEq "untouched version" "99\n" =<< readFile (root </> ".layout")
  assertEq "untouched package" [] =<< listDirectory path

advicePlan :: Integer -> Integer -> Integer -> CleanupPlan
advicePlan demand budget space =
  let es = [entry "dev-util/hk" (demand * gib) (Just (7 * day))]
   in planCleanup (input es) {ciMaxSize = CacheBytes (budget * gib), ciInspection = Inspection es ((space + 24 - demand) * gib) (128 * gib)}

testAdvice :: IO ()
testAdvice = do
  let half = gib `div` 2
      withAge age = planCleanup (input [entry "dev-util/hk" half (Just (7 * day)), entry "dev-util/beads" half (Just age)]) {ciMaxSize = CacheBytes 0}
  assertEq "two half GiB removals" (Just Automatic) (adviceFor (withAge (7 * day)) 0)
  assertEq "one too old" Nothing (adviceFor (withAge (7 * day + 1)) 0)
  assertEq "raw demand fits despite headroom" Nothing (adviceFor (advicePlan 76 80 94) 1)
  assertEq "unrounded target" (Just Automatic) (adviceFor (advicePlan 70 24 77) 0)
  assertEq "partial" (Just (Increase (80 * gib))) (adviceFor (advicePlan 76 24 81) 0)
  assertEq "no increase" (Just FreeSpace) (adviceFor (advicePlan 30 26 26) 0)
  let historyOnly = planCleanup (input [history "dev-util/hk" (4 * gib) (10 * day) day]) {ciSelected = ["dev-util/hk"]}
  assertEq "held" Nothing (adviceFor historyOnly 0)
  assertEq "actual re-creation" (Just Automatic) (adviceFor historyOnly 1)
  assertEq "ordinary turnover" Nothing (adviceFor (planCleanup (input [entry "dev-util/old" (8 * gib) (Just day)]) {ciMaxSize = CacheBytes 0}) 0)

testDelivery :: IO ()
testDelivery = withSystemTempDirectory "om-advice" $ \tmp -> do
  logs <- newIORef []
  let record line = atomicModifyIORef' logs (\ls -> (line : ls, ()))
      deliver dir t plan stop say = do
        state <- newCacheState
        rememberCleanup state plan
        finishCache noopMetrics state dir (pure (now + t)) stop say
      send t plan = deliver tmp t plan (pure False) record
      count n = assertEq "deliveries" n . length =<< readIORef logs
      eighty = advicePlan 76 24 81
      hundred = advicePlan 92 24 100
      limited = advicePlan 30 26 26
  deliver tmp 0 eighty (pure True) record
  interrupted <- try @AsyncException (deliver tmp 0 eighty (pure False) (const (throwIO UserInterrupt)))
  assertEq "cancellation propagates" (Left UserInterrupt) interrupted
  assertEq "no stamp before dispatch" False =<< doesPathExist (tmp </> "compile-cache-advice")
  _ <- mapConcurrently (\_ -> send 0 eighty) [1 .. 4 :: Int]
  count 1
  send hour (advicePlan 90 24 96)
  count 1
  send (3 * hour) hundred
  count 2
  send (day + 3 * hour - 1) limited
  count 2
  send (day + 3 * hour) limited
  count 3
  send (day + 4 * hour) hundred
  count 3
  linesSeen <- readIORef logs
  let combined = T.unlines linesSeen
  forM_ ["24 GiB", "76 GiB", "7d ago", "re-creations 0", "\"80GiB\"", "\"100GiB\"", "move Docker data", "24 GiB reserve"] $ \part ->
    assertTrue (T.unpack part) (part `T.isInfixOf` combined)
  let bad = tmp </> "bad"
  createDirectoryIfMissing True (bad </> "compile-cache-advice")
  deliver bad 0 eighty (pure False) record
  assertTrue "stamp errors are diagnostic" . any ("advice stamp" `T.isInfixOf`) =<< readIORef logs
  assertEq "warning despite stamp error" 2 . length . filter ("\"80GiB\"" `T.isInfixOf`) =<< readIORef logs
