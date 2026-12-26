{-# LANGUAGE OverloadedStrings #-}

-- | Integration coverage for the @update@ smoke gate's overlay snapshot.
module Test.Gate (tests) where

import CLI.Jobs (GrantState (..), ReadySnapshot (..), SharedWork (..), SmokeStage (..), StepPriority (..), WaitReason (GatePrerequisite), directSmokeSetup, newPackSlot, newReadyPool, observeImage, readySnapshot, releaseFor, releaseReadyStep, resumeCleanupStep, scheduledSmokeSetup, withPackPool, withPackSlot, withReadyStep)
import Config.Types (CacheMaxSize (..))
import Control.Concurrent (forkIO, killThread, newQSem, signalQSem, threadDelay, waitQSem)
import Control.Concurrent.Async (concurrently, mapConcurrently, wait, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, takeMVar, tryPutMVar)
import Control.Concurrent.STM qualified as STM
import Control.Exception (AsyncException (..), evaluate, throwIO, try)
import Control.Monad (forM_, forever, void, when)
import Data.Aeson (Value (..), eitherDecodeFileStrict, (.=))
import Data.Aeson.KeyMap qualified as KM
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isInfixOf, sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time.Clock (getCurrentTime)
import Metrics.Core (noopMetrics, withSpan)
import Overlay.Types (Ebuild (..))
import Overlay.Version (parseEbuildVersion)
import Process.Owner (Owner (..))
import Process.Priority (defaultEffectivePriority)
import Smoke.Check (argv, check, exitsWith, prefixUnsupported, smokeDef, step)
import Smoke.CompileCache (CacheUse (..), HelperCfg (..), PrepareCfg (..), PrepareResult (..), newCacheState, prepareCompileCache)
import Smoke.CompileCache qualified as CC
import Smoke.Container (ExecUser (..), FailStage (..), FetchShimPaths (..), OverlayMount (..), RunOutcome (..), RunResult (..), SmokeContainerCfg (..), SmokeSession (..), StagedFetch (..), fetchShimScript, performRun, smokeCreateArgs)
import Smoke.Definitions (lookupSmokeDef)
import Smoke.Plan (HostCeilings (..), LaneRuntime (..), RunLanguages (..), SmokeRun (..), runAtom, runLabel)
import Smoke.Run (SmokeOps (..))
import Smoke.Tree (SnapshotCfg (..), withSnapshot)
import Smoke.Type (SmokeType (..))
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist, listDirectory, renameFile)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, takeFileName, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Process (callProcess)
import System.Timeout (timeout)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Metrics (evKind, field, firstId, spanStarts, withRecorded)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Apply.TestSupport (ObservableSet (..))
import Update.Gate
  ( GateConfig (..),
    GateFailure (..),
    GateHandle (..),
    GateIdentity (..),
    GateRequest (..),
    GateResult (..),
    GateWait (..),
    md5CacheDependencies,
    newGateScheduler,
  )
import Update.Gate.Session (GateSessionCfg (..), UnitGateCfg (..), candidateDependencies, runUnitGate, withGateSession)
import Update.Gate.Snapshot (buildCandidateSnapshot, isCacheEntryOf)
import Update.Gate.Staging (buildStagingDir, buildStagingDirWith, copyStagingFile)
import Update.Git (OverlayCandidate (..), captureOverlayCandidate, gitRevParseHead, rebaseOverlayCandidate)
import Update.Held (GateRunRecord (..), HeldInput (..), HeldMeta (..), HeldReason (..), captureHeld)
import Update.Process (ProcessMode (..), ProcessRequest (..), ProcessResult (..), plainTeardown, productionCommandRunner)
import Update.Shutdown (StopSignal (..), newShutdown, pressCount, registerPress)
import Update.Types (EcosystemSpec (..), PackageKey, UpdateTechnique (..), mkPackageKey, packageKeyText)

tests :: TestTree
tests =
  testGroup
    "Gate"
    [ testGroup
        "snapshot"
        [ testCase "HEAD plus only the unit's package and cache entries" testSnapshotIsolation,
          testCase "cache entry match is by package name, not prefix" testCacheEntryOf
        ],
      testGroup
        "staging"
        [ testCase "exactly the unit's distfiles; DISTDIR never mounted" testStaging,
          testCase "a file that cannot be linked is copied" testStagingCopies,
          testCase "staging failures name the file or the directory" testStagingFailures
        ],
      testGroup
        "scheduler"
        [ testCase "an executing gate holds its job slot (jobs 1)" testSlotReleased,
          testCase "independent gates overlap" testIndependentGates,
          testCase "dependent gates after its selected dependency is terminal" testDependencyWait,
          testCase "unselected dependency adds no wait" testUnselectedNoWait,
          testCase "refreshed candidate waits for newly discovered dependency" testRefreshedDependencies,
          testCase "a passed gate carries the observable set and a failed gate computes none" testObservableCarried,
          testCase "prune dependencies come from all runnable candidate versions" testPruneDependencies,
          testCase "dependent snapshot sees provider commit and excludes failed work" testDependencySnapshot,
          testCase "a gate and pack cannot overlap at one slot" testGatePackExclusion,
          testCase "failed dependency still lets the dependent gate" testFailedDependency,
          testCase "two-package cycle fails both; others continue" testCycle,
          testCase "unready prerequisites fail the gate" testUnready,
          testCase "waits show their status" testWaitStatuses,
          testCase "md5-cache dependency atoms" testDependencyAtoms
        ],
      testGroup
        "unit gate"
        [ testCase "runs the PV on its snapshot with the session's cache use" testUnitGateRuns,
          testCase "a re-gate of published assets installs no fetch shim" testRegateFromRelease,
          testCase "prune gates retained versions without staging assets" testPruneGate,
          testCase "prune with no host runnable versions fails" testPruneGateNoRunnable,
          testCase "prune plans retained versions per distinct lane ceiling" (testPruneLanes True),
          testCase "prune collapses equal lane ceilings" (testPruneLanes False),
          testCase "prune records a keyword skip beside runnable versions" testPruneKeywordSkip,
          testCase "prune fails a runtime floor above every ceiling without a skip" testPruneFloorFails,
          testCase "held detail preserves terminal fetch and check causes" testHeldDiagnostic,
          testCase "host keyword skip fails the gate" testUnitGateArchSkip,
          testCase "gated run span nests under the package span" testGateRunSpan
        ],
      testGroup
        "both smoke types"
        [ testCase "native failure: no prefix run, gate fails" testGateNativeFails,
          testCase "prefix failure fails the gate" testGatePrefixFails,
          testCase "container failure has its own reason and no retry" testGateContainerFails,
          testCase "prefix-unsupported skip passes" testGatePrefixUnsupported,
          testCase "two ceilings: four runs, native before prefix" testGateTwoCeilings,
          testCase "prune gate runs both types" testGatePruneBothTypes,
          testCase "language flags: a native run with languages off before the prefix run" testGateLanguagesOff,
          testCase "a languages-off failure fails the gate before the prefix run" testGateLanguagesOffFails,
          testCase "gate actions name type, stage, and lane" testGateActionLanes,
          testCase "gate actions omit an absent lane" testGateActionNoLane,
          testCase "prune gate rows follow each retained version" testGateActionPruneVersions,
          testCase "one job passes from setup to a gate with a live snapshot" testSetupHandoff,
          testCase "bootstrap and snapshot fill two jobs without indicators" testBootstrapSnapshot,
          testCase "both images and probes before the first gated run" testGateSessionBothTypes,
          testCase "reset waits outside maintenance and job slot" testResetWait,
          testCase "cache advice at gate close respects stop presses" testGateAdvice,
          testCase "an interrupt while the compile cache is prepared closes the session" testGateSessionInterruptedPrepare
        ]
    ]

-- | A committed overlay with @dev-util/codex@, @dev-util/codex-acp@, and
-- @dev-util/hk@, each with one ebuild and one md5-cache entry.
seedOverlay :: FilePath -> IO (FilePath -> Text -> IO (), [String] -> IO ())
seedOverlay repo = do
  let git args = callProcess "git" (["-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false"] <> args)
      write p body = do
        createDirectoryIfMissing True (takeDirectory (repo </> p))
        TIO.writeFile (repo </> p) body
  git ["init", "-q"]
  forM_ [("codex", "0.163.0"), ("codex-acp", "2.6.0"), ("hk", "2.12.0")] $ \(pn, ver) -> do
    write ("dev-util" </> pn </> (pn <> "-" <> ver <> ".ebuild")) "EAPI=8\n"
    write ("dev-util" </> pn </> "Manifest") ("DIST " <> pnText pn <> " 1\n")
    write ("metadata/md5-cache/dev-util" </> (pn <> "-" <> ver)) "_md5_=old\n"
  write "eclass/x.eclass" "# eclass\n"
  git ["add", "."]
  git ["commit", "-q", "-m", "seed"]
  pure (write, git)
  where
    pnText = \case
      "codex" -> "codex"
      "codex-acp" -> "codex-acp"
      _ -> "hk"

testSnapshotIsolation :: IO ()
testSnapshotIsolation =
  withSystemTempDirectory "om-gate-snap" $ \tmp -> do
    let repo = tmp </> "overlay"
        dest = tmp </> "snap"
    createDirectoryIfMissing True repo
    (write, git) <- seedOverlay repo
    -- The unit (codex) renames its ebuild and regenerates its cache entry.
    renameFile (repo </> "dev-util/codex/codex-0.163.0.ebuild") (repo </> "dev-util/codex/codex-0.164.0.ebuild")
    renameFile (repo </> "metadata/md5-cache/dev-util/codex-0.163.0") (repo </> "metadata/md5-cache/dev-util/codex-0.164.0")
    write "dev-util/codex/Manifest" "DIST codex-new 1\n"
    -- Another unit (hk) has an uncommitted rename.
    renameFile (repo </> "dev-util/hk/hk-2.12.0.ebuild") (repo </> "dev-util/hk/hk-2.13.0.ebuild")
    renameFile (repo </> "metadata/md5-cache/dev-util/hk-2.12.0") (repo </> "metadata/md5-cache/dev-util/hk-2.13.0")
    -- An untracked file outside any unit.
    write "profiles/scratch" "dirt\n"
    write "dev-util/codex/local-notes" "local\n"
    git ["add", "dev-util/codex/local-notes"]
    parent <- assertRight "parent" =<< gitRevParseHead productionCommandRunner repo
    let paths =
          [ "dev-util/codex/codex-0.163.0.ebuild",
            "dev-util/codex/codex-0.164.0.ebuild",
            "dev-util/codex/Manifest",
            "metadata/md5-cache/dev-util/codex-0.163.0",
            "metadata/md5-cache/dev-util/codex-0.164.0"
          ]
    candidate <- assertRight "candidate" =<< captureOverlayCandidate productionCommandRunner repo parent paths
    assertRight "snapshot" =<< buildCandidateSnapshot productionCommandRunner repo (ocTree candidate) dest
    codexFiles <- listDirectory (dest </> "dev-util/codex")
    assertEq "unit rename present" ["Manifest", "codex-0.164.0.ebuild"] (sorted codexFiles)
    manifest <- TIO.readFile (dest </> "dev-util/codex/Manifest")
    assertEq "unit Manifest from worktree" "DIST codex-new 1\n" manifest
    hkFiles <- listDirectory (dest </> "dev-util/hk")
    assertEq "other unit at HEAD" ["Manifest", "hk-2.12.0.ebuild"] (sorted hkFiles)
    cache <- listDirectory (dest </> "metadata/md5-cache/dev-util")
    assertEq
      "cache: unit's new entry, others at HEAD"
      ["codex-0.164.0", "codex-acp-2.6.0", "hk-2.12.0"]
      (sorted cache)
    eclass <- doesFileExist (dest </> "eclass/x.eclass")
    assertTrue "rest of HEAD present" eclass
    scratch <- doesFileExist (dest </> "profiles/scratch")
    assertTrue "untracked non-unit file absent" (not scratch)
    index <- doesFileExist (dest <> ".index")
    assertTrue "private index removed" (not index)
  where
    sorted = foldr insert []
    insert x [] = [x]
    insert x (y : ys) = if x <= y then x : y : ys else y : insert x ys

testCacheEntryOf :: IO ()
testCacheEntryOf = do
  assertTrue "own entry" (isCacheEntryOf "codex" "codex-0.164.0")
  assertTrue "revision" (isCacheEntryOf "codex" "codex-0.164.0-r1")
  assertTrue "not codex-acp" (not (isCacheEntryOf "codex" "codex-acp-2.7.0"))
  assertTrue "codex-acp's own" (isCacheEntryOf "codex-acp" "codex-acp-2.7.0")

-- | Linking a source that does not exist always fails, so the copy runs.
testStagingCopies :: IO ()
testStagingCopies =
  withSystemTempDirectory "om-gate-staging" $ \tmp -> do
    let staging = tmp </> "staged"
        linked = tmp </> "linked.tar.xz"
        elsewhere = tmp </> "missing" </> "copied.tar.xz"
        copy src dst = do
          assertEq "only the file that cannot be linked" elsewhere src
          TIO.writeFile dst "copied bytes"
          pure (Right ())
    TIO.writeFile linked "linked bytes"
    createDirectoryIfMissing True staging
    TIO.writeFile (staging </> "copied.tar.xz") "from an earlier run"
    assertEq "staged" (Right ()) =<< buildStagingDirWith copy staging [linked, elsewhere]
    assertEq "names" ["copied.tar.xz", "linked.tar.xz"] . sort =<< listDirectory staging
    assertEq "contents" ["copied bytes", "linked bytes"] =<< traverse (TIO.readFile . (staging </>)) ["copied.tar.xz", "linked.tar.xz"]

testStagingFailures :: IO ()
testStagingFailures =
  withSystemTempDirectory "om-gate-staging" $ \tmp -> do
    let staging = tmp </> "staged"
        missing = tmp </> "missing.tar.xz"
        file = tmp </> "file.tar.xz"
    TIO.writeFile file "bytes"
    same <- assertLeft "same name" =<< buildStagingDir staging [file, tmp </> "other" </> "file.tar.xz"]
    assertEq "both paths" ("distfiles with the same name cannot be staged together: " <> T.pack file <> ", " <> T.pack (tmp </> "other" </> "file.tar.xz")) same
    assertEq "nothing is created" False =<< doesDirectoryExist staging
    copied <- assertLeft "copy" =<< buildStagingDir staging [missing, file]
    assertTrue (show copied) (("could not stage " <> T.pack missing <> ": ") `T.isPrefixOf` copied)
    assertEq "no partial file" ["file.tar.xz"] =<< listDirectory staging
    blocked <- assertLeft "directory" =<< buildStagingDir (file </> "staged") [file]
    assertTrue (show blocked) (("could not create the staging directory " <> T.pack (file </> "staged") <> ": ") `T.isPrefixOf` blocked)

testStaging :: IO ()
testStaging =
  withSystemTempDirectory "om-gate-staging" $ \tmp -> do
    let distdir = tmp </> "distfiles"
        staging = tmp </> "run" </> "staged"
    createDirectoryIfMissing True distdir
    forM_ ["codex-0.164.0-crates.tar.xz", "rusty-v8-150.5.0-with-submodules.tar.xz", "other-1.0-deps.tar.xz"] $ \f ->
      TIO.writeFile (distdir </> f) "bytes"
    let unitFiles = [distdir </> "codex-0.164.0-crates.tar.xz", distdir </> "rusty-v8-150.5.0-with-submodules.tar.xz"]
    assertRight "stage" =<< buildStagingDir staging unitFiles
    staged <- listDirectory staging
    assertEq "exactly the unit's basenames" ["codex-0.164.0-crates.tar.xz", "rusty-v8-150.5.0-with-submodules.tar.xz"] (sort staged)
    body <- TIO.readFile (staging </> "codex-0.164.0-crates.tar.xz")
    assertEq "content" "bytes" body
    assertRight "restage is idempotent" =<< buildStagingDir staging unitFiles
    let run =
          SmokeRun
            { srKey = mkPackageKey "dev-util" "codex",
              srEbuild = Ebuild "dev-util" "codex" "0.164.0" "/snap/dev-util/codex/codex-0.164.0.ebuild",
              srVersion = parseEbuildVersion "0.164.0",
              srArch = "amd64",
              srCap = Nothing,
              srPythonSlot = Nothing,
              srLanguages = LanguagesDefault
            }
        cfg =
          SmokeContainerCfg
            { sccRunId = "r1",
              sccOwner = Owner 1 (Just 100),
              sccImage = "img",
              sccSnapshot = "tree",
              sccOverlay = SnapshotMount (tmp </> "snap") (Just (StagedFetch staging "https://github.com/o/a/releases/download/" ["codex-0.164.0", "rusty-v8-150.5.0"])),
              sccTimeDir = Nothing,
              sccOperatorUid = 1000,
              sccJobs = 4,
              sccOverlayNames = [],
              sccCache = CacheOff,
              sccPriority = defaultEffectivePriority,
              sccType = Native,
              sccPrefixToolchain = "",
              sccTeardown = plainTeardown
            }
        args = smokeCreateArgs cfg run
    assertTrue "staging mounted" (any (("src=" <> staging <> ",") `isInfixOf`) args)
    assertTrue "DISTDIR never mounted" (not (any ((distdir <> ",") `isInfixOf`) args) && not (any ((distdir <> "/") `isInfixOf`) args))

------------------------------------------------------------------------
-- Scheduler

codexKey, acpKey, hkKey :: PackageKey
codexKey = mkPackageKey "dev-util" "codex"
acpKey = mkPackageKey "dev-util" "codex-acp"
hkKey = mkPackageKey "dev-util" "hk"

req :: PackageKey -> GateRequest
req k = GateRequest {grKey = k, grIdentity = GatePV "1.0", grCandidateTree = Nothing, grRefreshCandidate = pure (Right Nothing), grStaged = [], grPublishTags = [], grStageCopy = copyStagingFile, grAssetsPrefix = "https://github.com/o/a/releases/download/", grStatus = \_ _ -> pure (), grRecordProgress = \_ _ -> pure ()}

baseCfg :: [PackageKey] -> (PackageKey -> [PackageKey]) -> (GateRequest -> IO GateResult) -> GateConfig
baseCfg selected deps run =
  GateConfig
    { gcSelected = Set.fromList selected,
      gcDependencies = pure . Right . deps . grKey,
      gcReady = pure (Right ()),
      gcRun = run,
      gcObservable = \_ _ -> pure (ObservePackages Set.empty),
      gcAroundWait = \_ _ act -> act
    }

passed :: GateResult
passed = GatePassed [] []

testSlotReleased :: IO ()
testSlotReleased = do
  sem <- newQSem 1
  let run _ = do
        acquired <- timeout 50000 (waitQSem sem)
        assertEq "gate occupies the only slot" Nothing acquired
        pure passed
  h <- newGateScheduler (baseCfg [hkKey] (const []) run)
  ghWireSlots h (const (signalQSem sem)) (waitQSem sem)
  waitQSem sem
  assertEq "gate passes" passed =<< ghGate h (req hkKey)
  signalQSem sem

testIndependentGates :: IO ()
testIndependentGates = do
  a <- newEmptyMVar
  b <- newEmptyMVar
  let run r = do
        let (own, other) = if grKey r == hkKey then (a, b) else (b, a)
        putMVar own ()
        takeMVar other
        pure passed
  h <- newGateScheduler (baseCfg [] (const []) run)
  outcomes <- timeout 5000000 (mapConcurrently (ghGate h . req) [hkKey, acpKey])
  assertEq "independent gates overlap" (Just [passed, passed]) outcomes

testDependencyWait :: IO ()
testDependencyWait = do
  order <- newIORef []
  let deps k = if k == acpKey then [codexKey, mkPackageKey "dev-libs" "openssl"] else []
      run r = modifyIORef' order (++ [grKey r]) >> pure passed
  h <- newGateScheduler (baseCfg [codexKey, acpKey] deps run)
  done <- newEmptyMVar
  _ <- forkIO (ghGate h (req acpKey) >>= putMVar done)
  threadDelay 50000
  ranEarly <- readIORef order
  assertEq "acp waits while codex works" [] ranEarly
  _ <- ghGate h (req codexKey)
  ghTerminal h codexKey
  r <- timeout 5000000 (takeMVar done)
  assertEq "acp gated after codex is terminal" (Just passed) r
  assertEq "order" [codexKey, acpKey] =<< readIORef order

testRefreshedDependencies :: IO ()
testRefreshedDependencies = do
  waiting <- newEmptyMVar
  ran <- newIORef False
  let candidate = OverlayCandidate "parent" "refreshed" []
      config =
        (baseCfg [codexKey, acpKey] (const []) (\_ -> writeIORef ran True >> pure passed))
          { gcDependencies = \request -> pure (Right [codexKey | grCandidateTree request == Just "refreshed"]),
            gcAroundWait = \_ reason action -> case reason of
              WaitDependency _ -> putMVar waiting () >> action
              WaitExecution -> action
          }
  h <- newGateScheduler config
  let request = (req acpKey) {grIdentity = GatePrune, grCandidateTree = Just "initial", grRefreshCandidate = pure (Right (Just candidate))}
  result <- timeout 5000000 $ withAsync (ghGate h request) $ \worker -> do
    takeMVar waiting
    assertEq "gate has not run before new dependency finishes" False =<< readIORef ran
    ghTerminal h codexKey
    wait worker
  assertEq "uses refreshed candidate" (Just (GatePassedCandidate [] [] candidate (ObservePackages Set.empty))) result

testObservableCarried :: IO ()
testObservableCarried = do
  asked <- newIORef []
  let candidate = OverlayCandidate "parent" "refreshed" []
      observed = ObservePackages (Set.fromList [hkKey, codexKey])
      request = (req hkKey) {grCandidateTree = Just "initial", grRefreshCandidate = pure (Right (Just candidate))}
      cfg run =
        (baseCfg [hkKey] (const []) run)
          { gcObservable = \r c -> modifyIORef' asked ((grKey r, c) :) >> pure observed
          }
      failure = GateFailed (GateFailure HeldGate "hk-1.0: fail: build" [] [])
  passing <- newGateScheduler (cfg (const (pure passed)))
  assertEq "a passed gate returns the set" (GatePassedCandidate [] [] candidate observed) =<< ghGate passing request
  assertEq "the set is read from the refreshed candidate" [(hkKey, candidate)] =<< readIORef asked
  writeIORef asked []
  failing <- newGateScheduler (cfg (const (pure failure)))
  assertEq "a failed gate returns its failure" failure =<< ghGate failing request
  assertEq "a failed gate reads no set" [] =<< readIORef asked

testPruneDependencies :: IO ()
testPruneDependencies = withSystemTempDirectory "om-prune-deps" $ \tmp -> do
  let repo = tmp </> "overlay"
      key = mkPackageKey "dev-lang" "deno-bin"
      write path body = do
        createDirectoryIfMissing True (takeDirectory (repo </> path))
        TIO.writeFile (repo </> path) body
      git args = callProcess "git" (["-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false"] <> args)
  createDirectoryIfMissing True repo
  git ["init", "-q"]
  write "dev-lang/deno-bin/deno-bin-1.ebuild" "KEYWORDS=\"~amd64\"\n"
  write "dev-lang/deno-bin/deno-bin-2.ebuild" "KEYWORDS=\"~amd64\"\n"
  write "dev-lang/deno-bin/deno-bin-3.ebuild" "KEYWORDS=\"~arm64\"\n"
  write "metadata/md5-cache/dev-lang/deno-bin-1" "RDEPEND=dev-util/codex\n"
  write "metadata/md5-cache/dev-lang/deno-bin-2" "RDEPEND=dev-util/hk\n"
  git ["add", "."]
  git ["commit", "-q", "-m", "seed"]
  parent <- assertRight "parent" =<< gitRevParseHead productionCommandRunner repo
  candidate <- assertRight "candidate" =<< captureOverlayCandidate productionCommandRunner repo parent []
  write "metadata/md5-cache/dev-lang/deno-bin-1" "RDEPEND=dev-util/unrelated\n"
  seen <- newIORef []
  let request = (req key) {grIdentity = GatePrune, grCandidateTree = Just (ocTree candidate)}
  deps <- assertRight "dependencies" =<< candidateDependencies (unitCfg tmp repo "amd64" seen) request
  assertEq "candidate dependencies and no keyword skip" (Set.fromList [codexKey, hkKey]) (Set.fromList deps)

testDependencySnapshot :: IO ()
testDependencySnapshot =
  withSystemTempDirectory "om-settled-snapshot" $ \tmp -> do
    let repo = tmp </> "overlay"
        provider = "dev-util/codex/codex-0.163.0.ebuild"
        prefix = grAssetsPrefix (req acpKey)
        published tag = prefix <> tag <> "/codex-crates.tar.xz"
    createDirectoryIfMissing True repo
    (write, git) <- seedOverlay repo
    write provider (published "codex-0.163.0")
    git ["commit", "-q", "-m", "old provider URL", "--", provider]
    let runner = productionCommandRunner
        added = "dev-util/codex-acp/codex-acp-2.7.0.ebuild"
        deleted = "dev-util/codex-acp/codex-acp-2.6.0.ebuild"
    renameFile (repo </> deleted) (repo </> added)
    parent <- assertRight "parent" =<< gitRevParseHead runner repo
    candidate <- assertRight "prepared candidate" =<< captureOverlayCandidate runner repo parent [added, deleted]
    forM_ [False, True] $ \committed -> do
      let dest = tmp </> if committed then "commit" else "failed"
          refresh = do
            latest <- assertRight "latest HEAD" =<< gitRevParseHead runner repo
            fmap Just <$> rebaseOverlayCandidate runner repo latest candidate
          run request = do
            tree <- assertRight "refreshed candidate tree" (maybe (Left "missing smoke candidate") Right (grCandidateTree request) :: Either Text Text)
            assertRight "dependent snapshot" =<< buildCandidateSnapshot runner repo tree dest
            assertTrue "candidate addition present" =<< doesFileExist (dest </> added)
            assertEq "candidate deletion present" False =<< doesFileExist (dest </> deleted)
            uri <- TIO.readFile (dest </> provider)
            assertEq "provider URL comes from settled HEAD" (published (if committed then "codex-0.164.0" else "codex-0.163.0")) uri
            let paths = FetchShimPaths (T.pack (dest </> "shim")) (T.pack (dest </> "staged")) (T.pack (dest </> "fetch")) (T.pack (dest </> "resume"))
            createDirectoryIfMissing True (dest </> "staged")
            TIO.writeFile (dest </> "fetch") "printf '%s' \"$URI\" > \"$DISTDIR/$FILE\""
            TIO.writeFile (dest </> "shim") (fetchShimScript paths prefix ["codex-acp-2.7.0"])
            callProcess "sh" [dest </> "shim", T.unpack uri, dest, "download"]
            assertEq "provider asset reaches stock" uri =<< TIO.readFile (dest </> "download")
            pure passed
      waiting <- newEmptyMVar
      let cfg =
            (baseCfg [codexKey, acpKey] (const [codexKey]) run)
              { gcAroundWait = \_ waitKind action -> case waitKind of
                  WaitDependency _ -> putMVar waiting () >> action
                  WaitExecution -> action
              }
      h <- newGateScheduler cfg
      result <- timeout 5000000 $ withAsync (ghGate h (req acpKey) {grRefreshCandidate = refresh}) $ \dependent -> do
        takeMVar waiting
        assertEq "snapshot absent while provider is in flight" False =<< doesFileExist (dest </> provider)
        write provider (published "codex-0.164.0")
        when committed (git ["commit", "-q", "-m", "provider", "--", provider])
        ghTerminal h codexKey
        wait dependent
      latest <- assertRight "settled HEAD" =<< gitRevParseHead runner repo
      case result of
        Just (GatePassedCandidate _ _ tested _) ->
          assertEq "passed gate carries the refreshed parent" latest (ocParent tested)
        _ -> assertFailure ("dependent did not pass with its candidate: " <> show result)

testGatePackExclusion :: IO ()
testGatePackExclusion = do
  pool <- newReadyPool noopMetrics 1
  pack <- newPackSlot
  packing <- newEmptyMVar
  packed <- newEmptyMVar
  let run _ = do
        stillPacking <- timeout 20000 (takeMVar packed)
        assertEq "compression finished before the gate" (Just ()) stillPacking
        pure passed
  h <- newGateScheduler (baseCfg [] (const []) run)
  ghWireSlots h (const (releaseReadyStep pool)) (resumeCleanupStep pool)
  let exec :: PackageKey -> IO a -> IO a
      exec key = withReadyStep pool (Just key) OrdinaryStep
  result <- timeout 5000000 $
    withPackPool pack pool $
      withAsync (exec codexKey (withPackSlot pack (putMVar packing () >> threadDelay 100000 >> putMVar packed ()))) $ \compressor -> do
        takeMVar packing
        gated <- exec acpKey (ghGate h (req acpKey))
        wait compressor
        pure gated
  assertEq "gate finishes after the pack" (Just passed) result

testUnselectedNoWait :: IO ()
testUnselectedNoWait = do
  h <- newGateScheduler (baseCfg [acpKey] (const [codexKey]) (const (pure passed)))
  r <- timeout 2000000 (ghGate h (req acpKey))
  assertEq "no wait on unselected codex" (Just passed) r

testFailedDependency :: IO ()
testFailedDependency = do
  h <- newGateScheduler (baseCfg [codexKey, acpKey] (\k -> [codexKey | k == acpKey]) (const (pure passed)))
  -- codex failed (held): it is terminal; acp gates against HEAD.
  ghTerminal h codexKey
  r <- timeout 2000000 (ghGate h (req acpKey))
  assertEq "dependent gates" (Just passed) r

testCycle :: IO ()
testCycle = do
  let a = mkPackageKey "dev-util" "a"
      b = mkPackageKey "dev-util" "b"
      deps k
        | k == a = [b]
        | k == b = [a]
        | otherwise = []
  h <- newGateScheduler (baseCfg [a, b, hkKey] deps (const (pure passed)))
  r <- timeout 5000000 $ concurrently (ghGate h (req a)) (threadDelay 20000 >> ghGate h (req b))
  case r of
    Just (GateFailed fa, GateFailed fb) -> do
      assertEq "a cycle" HeldCycle (gfReason fa)
      assertEq "b cycle" HeldCycle (gfReason fb)
      mapM_
        ( \f ->
            assertTrue
              "names both"
              (all (`T.isInfixOf` gfMessage f) [packageKeyText a, packageKeyText b])
        )
        [fa, fb]
    other -> assertTrue ("expected two cycle failures, got " <> show other) False
  other <- timeout 2000000 (ghGate h (req hkKey))
  assertEq "outside the cycle continues" (Just passed) other

testUnready :: IO ()
testUnready = do
  h <- newGateScheduler (baseCfg [] (const []) (const (pure passed))) {gcReady = pure (Left "sandbox probe failed")}
  r <- ghGate h (req hkKey)
  case r of
    GateFailed f -> do
      assertTrue "names the prerequisite" ("sandbox probe failed" `T.isInfixOf` gfMessage f)
      assertEq "not a container failure" HeldGate (gfReason f)
    _ -> assertTrue "unready gate must fail" False

testDependencyAtoms :: IO ()
testDependencyAtoms =
  assertEq
    "atoms"
    [ mkPackageKey "dev-util" "codex",
      mkPackageKey "dev-libs" "openssl",
      mkPackageKey "sys-libs" "zlib",
      mkPackageKey "virtual" "rust"
    ]
    ( md5CacheDependencies
        ( T.unlines
            [ "BDEPEND=>=virtual/rust-1.85 sys-libs/zlib",
              "DEPEND=dev-util/codex !dev-util/blocked >=dev-libs/openssl-3:0= || ( a/b c/d )",
              "RDEPEND=dev-util/codex",
              "SRC_URI=https://x/y-1.tar.gz",
              "KEYWORDS=~amd64"
            ]
        )
        `sortedLike` ["dev-util/codex", "dev-libs/openssl", "sys-libs/zlib", "virtual/rust"]
    )
  where
    sortedLike ks wanted = [k | w <- wanted, k <- ks, packageKeyText k == w]

------------------------------------------------------------------------
-- One unit

withDenoOverlay :: (FilePath -> FilePath -> IO a) -> IO a
withDenoOverlay k =
  withSystemTempDirectory "om-unit-gate" $ \tmp -> do
    let repo = tmp </> "overlay"
        git args = callProcess "git" (["-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false"] <> args)
        pkg = repo </> "dev-lang" </> "deno-bin"
    createDirectoryIfMissing True pkg
    TIO.writeFile (pkg </> "deno-bin-2.9.2.ebuild") "EAPI=8\nKEYWORDS=\"-* ~amd64\"\n"
    git ["init", "-q"]
    git ["add", "."]
    git ["commit", "-q", "-m", "seed"]
    renameFile (pkg </> "deno-bin-2.9.2.ebuild") (pkg </> "deno-bin-2.9.3.ebuild")
    k tmp repo

unitCfg :: FilePath -> FilePath -> T.Text -> IORef [(OverlayMount, CacheUse)] -> UnitGateCfg
unitCfg tmp repo arch seen =
  UnitGateCfg
    { ugRunner = productionCommandRunner,
      ugOverlay = repo,
      ugWorkDir = tmp </> "work",
      ugArch = arch,
      ugCeilings = \_ _ -> pure (Right Map.empty),
      ugTechnique = const (Just GitMvAndManifest),
      ugDefinition = lookupSmokeDef,
      ugLogsDir = tmp </> "logs",
      ugMetrics = noopMetrics,
      ugRun = \mount _ cache _ _ _ _ -> do
        modifyIORef' seen (++ [(mount, cache)])
        pure (RunOutcome RunPass Nothing)
    }

noOps :: SmokeOps
noOps =
  SmokeOps
    { soSweepContainers = pure (),
      soSweepSnapshots = pure (),
      soEnsureImage = \_ -> pure (Right ()),
      soWithSnapshot = \_ -> fmap Right,
      soReleaseTree = pure (),
      soProbe = \_ -> pure (Right ()),
      soPrepareCache = const (pure CacheOff),
      soRun = \_ _ _ _ _ _ -> error "replaced by ugRun",
      soEmit = \_ -> pure (),
      soLogFailure = \_ -> pure (),
      soLogWarning = \_ -> pure (),
      soFinishCache = pure (),
      soLogInfo = \_ -> pure ()
    }

testUnitGateRuns :: IO ()
testUnitGateRuns = withDenoOverlay $ \tmp repo -> do
  seen <- newIORef []
  let dist = tmp </> "deno-x.tar.xz"
  TIO.writeFile dist "bytes"
  let request = (req (mkPackageKey "dev-lang" "deno-bin")) {grIdentity = GatePV "2.9.3", grStaged = [dist], grPublishTags = ["deno-bin-2.9.3"]}
  got <-
    withGateSession
      GateSessionCfg
        { gscSmokeOps = noOps,
          gscRunUnit = runUnitGate (unitCfg tmp repo "amd64" seen) noOps,
          gscObservable = \_ _ -> pure ObserveAll,
          gscDependencies = \_ -> pure (Right []),
          gscAroundWait = \_ _ act -> act
        }
      directSmokeSetup
      [mkPackageKey "dev-lang" "deno-bin"]
      (\gate _ -> ghGate gate request)
  case got of
    GatePassed runs _ -> assertEq "a native and a prefix run" 2 (length runs)
    other -> assertTrue ("expected a pass, got " <> show other) False
  calls <- readIORef seen
  assertEq "both on the same snapshot" 2 (length calls)
  case take 1 calls of
    [(SnapshotMount dir (Just staged), cache)] -> do
      assertEq "no compile cache" CacheOff cache
      assertTrue "snapshot, not the worktree" (dir /= repo)
      assertEq "publish tag reaches the mount" ["deno-bin-2.9.3"] (sfPublishTags staged)
      assertEq "staged prefix" "https://github.com/o/a/releases/download/" (sfPrefix staged)
    other -> assertTrue ("expected one snapshot run, got " <> show other) False

-- | A re-gate of a unit with published assets names no staged files or publish
-- tags, so the run installs no fetch shim and Portage fetches the release.
testRegateFromRelease :: IO ()
testRegateFromRelease = withDenoOverlay $ \tmp repo -> do
  seen <- newIORef []
  let request = (req (mkPackageKey "dev-lang" "deno-bin")) {grIdentity = GatePV "2.9.3", grStaged = [], grPublishTags = []}
  got <- runUnitGate (unitCfg tmp repo "amd64" seen) noOps CacheOff request
  case got of
    GatePassed runs _ -> assertEq "a native and a prefix run" 2 (length runs)
    other -> assertFailure ("expected a pass, got " <> show other)
  calls <- readIORef seen
  case calls of
    [(SnapshotMount _ Nothing, _), (SnapshotMount _ Nothing, _)] -> pure ()
    other -> assertFailure ("expected a snapshot without a fetch shim, got " <> show other)

testPruneGate :: IO ()
testPruneGate = withDenoOverlay $ \tmp repo -> do
  seen <- newIORef []
  let request = (req (mkPackageKey "dev-lang" "deno-bin")) {grIdentity = GatePrune, grStaged = [tmp </> "missing"], grPublishTags = ["ignored"]}
  got <- runUnitGate (unitCfg tmp repo "amd64" seen) noOps CacheOff request
  case got of
    GatePassed runs _ -> assertEq "retained version ran in both types" 2 (length runs)
    other -> assertFailure ("expected a pass, got " <> show other)
  calls <- readIORef seen
  case calls of
    [(SnapshotMount _ Nothing, _), (SnapshotMount _ Nothing, _)] -> pure ()
    other -> assertFailure ("expected a snapshot without assets, got " <> show other)

-- | A committed Go package with the given ebuild bodies (PV, KEYWORDS, extra lines).
withGoPackage :: [(Text, Text, Text)] -> (FilePath -> FilePath -> IO a) -> IO a
withGoPackage versions k =
  withSystemTempDirectory "om-prune-lanes" $ \tmp -> do
    let repo = tmp </> "overlay"
        pkg = repo </> "dev-util" </> "beads"
        git args = callProcess "git" (["-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false"] <> args)
    createDirectoryIfMissing True pkg
    forM_ versions $ \(pv, kw, extra) ->
      TIO.writeFile (pkg </> ("beads-" <> T.unpack pv <> ".ebuild")) ("EAPI=8\nKEYWORDS=\"" <> kw <> "\"\n" <> extra <> "\n")
    git ["init", "-q"]
    git ["add", "."]
    git ["commit", "-q", "-m", "seed"]
    k tmp repo

goPruneCfg :: FilePath -> FilePath -> HostCeilings -> IORef [(OverlayMount, CacheUse)] -> UnitGateCfg
goPruneCfg tmp repo ceilings seen =
  (unitCfg tmp repo "amd64" seen)
    { ugTechnique = const (Just (DepsAndAssets (Go Nothing))),
      ugCeilings = \_ _ -> pure (Right (Map.singleton RuntimeGo ceilings))
    }

pruneRuns :: GateResult -> [(Text, Bool, Text)]
pruneRuns = \case
  GatePassed runs _ -> [(pv, isJust lane, outcome) | PruneGateRunRecord pv lane outcome <- runs]
  GateFailed failure -> [(pv, isJust lane, outcome) | PruneGateRunRecord pv lane outcome <- gfRuns failure]
  _ -> []

beadsReq :: GateRequest
beadsReq = (req (mkPackageKey "dev-util" "beads")) {grIdentity = GatePrune}

testPruneLanes :: Bool -> IO ()
testPruneLanes distinct =
  withGoPackage [("1", "~amd64", ""), ("2", "~amd64", "")] $ \tmp repo -> do
    seen <- newIORef []
    let ceilings = HostCeilings [] (Just (parseEbuildVersion "1.26.11")) (Just (parseEbuildVersion (if distinct then "1.27.4" else "1.26.11")))
    got <- runUnitGate (goPruneCfg tmp repo ceilings seen) noOps CacheOff beadsReq
    -- The older retained PV serves no lane, so it gets one fallback run; the
    -- newer serves each distinct ceiling. Each run is native, then prefix.
    assertEq
      "runs per retained PV"
      (concatMap (\r -> [r, r]) (if distinct then [("1", True, "pass"), ("2", True, "pass"), ("2", True, "pass")] else [("1", True, "pass"), ("2", True, "pass")]))
      (pruneRuns got)

testPruneKeywordSkip :: IO ()
testPruneKeywordSkip =
  withGoPackage [("1", "~amd64", ""), ("2", "~arm64", "")] $ \tmp repo -> do
    seen <- newIORef []
    let ceilings = HostCeilings [] (Just (parseEbuildVersion "1.26.11")) Nothing
    got <- runUnitGate (goPruneCfg tmp repo ceilings seen) noOps CacheOff beadsReq
    case got of
      GatePassed {} -> pure ()
      other -> assertFailure ("expected a pass, got " <> show other)
    assertEq
      "one run, one recorded skip, per type"
      [("1", True, "pass"), ("1", True, "pass"), ("2", False, "skip: KEYWORDS has neither amd64 nor ~amd64"), ("2", True, "skip: KEYWORDS has neither amd64 nor ~amd64")]
      (pruneRuns got)

testPruneFloorFails :: IO ()
testPruneFloorFails =
  withGoPackage [("1", "~amd64", "BDEPEND=\">=dev-lang/go-1.99:=\"")] $ \tmp repo -> do
    seen <- newIORef []
    let ceilings = HostCeilings [] (Just (parseEbuildVersion "1.26.11")) (Just (parseEbuildVersion "1.27.4"))
    got <- runUnitGate (goPruneCfg tmp repo ceilings seen) noOps CacheOff beadsReq
    case got of
      GateFailed failure -> do
        assertTrue "names the floor" ("floor" `T.isInfixOf` gfMessage failure)
        assertTrue "not a keyword skip" (not ("KEYWORDS" `T.isInfixOf` gfMessage failure))
      other -> assertFailure ("expected a failure, got " <> show other)
    assertEq "no container run" [] . map snd =<< readIORef seen

testPruneGateNoRunnable :: IO ()
testPruneGateNoRunnable = withDenoOverlay $ \tmp repo -> do
  seen <- newIORef []
  let request = (req (mkPackageKey "dev-lang" "deno-bin")) {grIdentity = GatePrune}
  got <- runUnitGate (unitCfg tmp repo "arm64" seen) noOps CacheOff request
  case got of
    GateFailed failure -> do
      assertTrue "names keyword" ("arm64" `T.isInfixOf` gfMessage failure)
      assertEq "records the skipped version per type" 2 (length (gfRuns failure))
    other -> assertFailure ("expected failure, got " <> show other)

testHeldDiagnostic :: IO ()
testHeldDiagnostic =
  forM_ [True, False] $ \fetchFailure -> withDenoOverlay $ \tmp repo -> do
    let key = mkPackageKey "dev-lang" "deno-bin"
        (fixture, stage, logName, cause)
          | fetchFailure =
              ( "codex-acp-fetch",
                "dependencies",
                "dependencies.log",
                "https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/codex-0.163.0/codex-0.163.0-crates.tar.xz"
              )
          | otherwise = ("autolith-registry", "check registry", "check-registry.log", "SEARCH-WORKER-FILE-COUNT is undefined")
        entry = tmp </> "held"
        ok = ProcessResult ExitSuccess "" ""
    body <- TIO.readFile ("test" </> "fixtures" </> "smoke-failures" </> fixture <> ".txt")
    let bad = ProcessResult (ExitFailure 1) "" (T.unpack body)
        session =
          SmokeSession
            { ssRecording = False,
              ssName = "fixture",
              ssSetup = const (pure ok),
              ssNetwork = const (pure (Right ())),
              ssRunning = pure True,
              ssExec = \user request -> pure $ case (user, prMode request) of
                (AsRoot, ExecCmd "emerge" args) | fetchFailure && "--onlydeps" `elem` args -> bad
                (AsCheckUser, _) | not fetchFailure -> bad
                _ -> ok
            }
    seen <- newIORef []
    cacheState <- newCacheState
    let config =
          (unitCfg tmp repo "amd64" seen)
            { ugDefinition = const (Just (smokeDef (check "registry" (step (const (argv ["autolith", "registry"])) (exitsWith 0)) []) [])),
              ugRun = \mount progress cache _ run def dir ->
                let container = SmokeContainerCfg "fixture" (Owner 1 Nothing) "image" "snapshot" mount Nothing 1000 1 [] cache defaultEffectivePriority Native "" plainTeardown
                 in performRun session container cacheState key def run dir (progress "deno")
            }
    result <- runUnitGate config noOps CacheOff (req key) {grIdentity = GatePV "2.9.3"}
    case result of
      GateFailed failure | [logDir] <- gfLogDirs failure -> do
        now <- getCurrentTime
        let meta = HeldMeta key (GatePV "2.9.3") [] [] "GitMvAndManifest" Nothing (gfRuns failure) [] (gfReason failure) (gfMessage failure) "" Nothing [] [] [] "fixture" now
        assertRight "capture held entry" =<< captureHeld productionCommandRunner (HeldInput repo entry meta [] [logDir])
        json <- eitherDecodeFileStrict (entry </> "held.json")
        case json of
          Right (Object fields) | Just (String detail) <- KM.lookup "detail" fields -> do
            forM_ ["fail: " <> stage, cause, T.pack (logDir </> logName)] $ \part ->
              assertTrue (T.unpack detail) (part `T.isInfixOf` detail)
            assertTrue "held detail omits incidental output" (not (any (`T.isInfixOf` detail) ["404: Not Found", "Unable to configure loopback", "Backtrace"]))
            assertTrue "held detail stays concise" (T.length detail < 400)
          other -> fail ("expected held detail, got " <> show other)
        copied <- TIO.readFile (entry </> "logs" </> takeFileName logDir </> logName)
        assertTrue "held log preserves original output" (body `T.isInfixOf` copied)
      other -> fail ("expected a gate failure with one log directory, got " <> show other)

testUnitGateArchSkip :: IO ()
testUnitGateArchSkip = withDenoOverlay $ \tmp repo -> do
  seen <- newIORef []
  got <- runUnitGate (unitCfg tmp repo "arm64" seen) noOps CacheOff ((req (mkPackageKey "dev-lang" "deno-bin")) {grIdentity = GatePV "2.9.3"})
  case got of
    GateFailed f -> assertTrue "names arm64" ("arm64" `T.isInfixOf` gfMessage f)
    other -> assertTrue ("expected a failure, got " <> show other) False
  assertEq "no container" 0 . length =<< readIORef seen

testWaitStatuses :: IO ()
testWaitStatuses = do
  seen <- newIORef []
  h <- newGateScheduler (baseCfg [codexKey, acpKey] (\k -> [codexKey | k == acpKey]) (const (pure passed)))
  waiting <- newEmptyMVar
  let statusReq k =
        (req k)
          { grStatus = \_ s -> do
              modifyIORef' seen (++ [(k, s)])
              when (s == "waiting at gate for dev-util/codex") (void (tryPutMVar waiting ()))
          }
  done <- newEmptyMVar
  _ <- forkIO (ghGate h (statusReq acpKey) >>= putMVar done)
  -- The gate reports this status after registering its wait edge and before
  -- it blocks, so the dependency is released only once the gate is waiting.
  takeMVar waiting
  ghTerminal h codexKey
  _ <- takeMVar done
  got <- readIORef seen
  assertTrue "names the dependency" ((acpKey, "waiting at gate for dev-util/codex") `elem` got)
  assertTrue "names the lane wait" ((acpKey, "waiting for an execution slot") `elem` got)

testGateRunSpan :: IO ()
testGateRunSpan = withDenoOverlay $ \tmp repo -> do
  seen <- newIORef []
  (got, evs) <- withRecorded $ \m ->
    withSpan m "package" ["package" .= ("dev-lang/deno-bin" :: T.Text)] $
      runUnitGate (unitCfg tmp repo "amd64" seen) {ugMetrics = m} noOps CacheOff ((req (mkPackageKey "dev-lang" "deno-bin")) {grIdentity = GatePV "2.9.3"})
  assertTrue "passed" (case got of GatePassed {} -> True; _ -> False)
  pkg <- firstId "package" evs
  case [a | (_, Just p, "gate.run", a) <- spanStarts evs, p == pkg] of
    [native, prefix] -> do
      assertEq "package" (Just (String "dev-lang/deno-bin")) (KM.lookup "package" native)
      assertEq "pv" (Just (String "2.9.3")) (KM.lookup "pv" native)
      assertEq "native first" (Just (String "native")) (KM.lookup "type" native)
      assertEq "then prefix" (Just (String "prefix")) (KM.lookup "type" prefix)
    other -> assertTrue ("expected two gate.run spans under the package, got " <> show (length other)) False
  let endAttrs = [a | e <- evs, evKind e == "span_end", Just (Object a) <- [field "attrs" e]]
  assertTrue
    "gate outcome and stage recorded"
    (any (\a -> KM.lookup "gate_outcome" a == Just (String "pass") && KM.lookup "stage" a == Just (String "checks")) endAttrs)

------------------------------------------------------------------------
-- Both smoke types

-- | A unit gate config whose runs record their type and lane, answered by
-- @result@.
typedCfg ::
  FilePath ->
  FilePath ->
  IORef [(SmokeType, Maybe T.Text)] ->
  (SmokeType -> RunResult) ->
  UnitGateCfg
typedCfg tmp repo seen result =
  (unitCfg tmp repo "amd64" (error "unused"))
    { ugRun = \_ _ _ ty run _ _ -> do
        modifyIORef' seen (++ [(ty, runLabel run)])
        pure (RunOutcome (result ty) Nothing)
    }

testGateNativeFails :: IO ()
testGateNativeFails = withDenoOverlay $ \tmp repo -> do
  seen <- newIORef []
  let cfg' = typedCfg tmp repo seen (\case Native -> RunFail FailBuild "boom" "/l/build.log"; Prefix -> RunPass)
  got <- runUnitGate cfg' noOps CacheOff ((req (mkPackageKey "dev-lang" "deno-bin")) {grIdentity = GatePV "2.9.3"})
  case got of
    GateFailed failure -> do
      assertTrue "names the native run" ("[native]: fail: build" `T.isInfixOf` gfMessage failure)
      assertEq "a package failure" HeldGate (gfReason failure)
    other -> assertFailure ("expected a failure, got " <> show other)
  assertEq "no prefix run" [Native] . map fst =<< readIORef seen

-- | A container that stopped or was never started is not a package failure.
-- Neither is retried.
testGateContainerFails :: IO ()
testGateContainerFails = forM_ [GatePV "2.9.3", GatePrune] $ \identity ->
  forM_ ["container stopped during build: exit 137", "container not started: the removal of smoke container old could not be confirmed"] $ \why ->
    withDenoOverlay $ \tmp repo -> do
      seen <- newIORef []
      let cfg' = typedCfg tmp repo seen (\case Native -> RunPass; Prefix -> RunFail FailContainer why "/l/build.log")
      got <- runUnitGate cfg' noOps CacheOff ((req (mkPackageKey "dev-lang" "deno-bin")) {grIdentity = identity})
      case got of
        GateFailed failure -> do
          assertEq "reason" HeldContainer (gfReason failure)
          assertTrue "names the stage" ("[prefix]: fail: container" `T.isInfixOf` gfMessage failure)
          assertTrue "carries the run's reason" (why `T.isInfixOf` gfMessage failure)
          assertEq "outcomes" ["pass", "fail: container"] (map grOutcome (gfRuns failure))
        other -> assertFailure ("expected a failure, got " <> show other)
      assertEq "one run per type" [Native, Prefix] . map fst =<< readIORef seen

testGatePrefixFails :: IO ()
testGatePrefixFails = withDenoOverlay $ \tmp repo -> do
  seen <- newIORef []
  let cfg' = typedCfg tmp repo seen (\case Native -> RunPass; Prefix -> RunFail (FailCheck ["version"]) "no" "/l/check-version.log")
  got <- runUnitGate cfg' noOps CacheOff ((req (mkPackageKey "dev-lang" "deno-bin")) {grIdentity = GatePV "2.9.3"})
  case got of
    GateFailed failure -> do
      assertTrue "names the prefix check" ("[prefix]: fail: check version" `T.isInfixOf` gfMessage failure)
      assertEq "both runs recorded" [GateRunRecord Nothing "pass", GateRunRecord (Just "[prefix]") "fail: check version"] (gfRuns failure)
    other -> assertFailure ("expected a failure, got " <> show other)
  assertEq "native then prefix" [Native, Prefix] . map fst =<< readIORef seen

testGatePrefixUnsupported :: IO ()
testGatePrefixUnsupported = withDenoOverlay $ \tmp repo -> do
  seen <- newIORef []
  let unsupported k = prefixUnsupported "hardcodes /opt" <$> lookupSmokeDef k
      cfg' = (typedCfg tmp repo seen (const RunPass)) {ugDefinition = unsupported}
  got <- runUnitGate cfg' noOps CacheOff ((req (mkPackageKey "dev-lang" "deno-bin")) {grIdentity = GatePV "2.9.3"})
  case got of
    GatePassed runs _ -> assertEq "skip recorded" [GateRunRecord Nothing "pass", GateRunRecord (Just "[prefix]") "skip: prefix unsupported: hardcodes /opt"] runs
    other -> assertFailure ("expected a pass, got " <> show other)
  assertEq "no prefix container" [Native] . map fst =<< readIORef seen

testGateTwoCeilings :: IO ()
testGateTwoCeilings =
  withGoPackage [("2", "~amd64", "")] $ \tmp repo -> do
    seen <- newIORef []
    let ceilings = HostCeilings [] (Just (parseEbuildVersion "1.26.11")) (Just (parseEbuildVersion "1.27.4"))
        cfg' =
          (typedCfg tmp repo seen (const RunPass))
            { ugTechnique = const (Just (DepsAndAssets (Go Nothing))),
              ugCeilings = \_ _ -> pure (Right (Map.singleton RuntimeGo ceilings))
            }
    got <- runUnitGate cfg' noOps CacheOff (beadsReq {grIdentity = GatePV "2"})
    case got of
      GatePassed runs _ -> assertEq "four runs" 4 (length runs)
      other -> assertFailure ("expected a pass, got " <> show other)
    assertEq
      "each ceiling's native run, then its prefix run"
      [ (Native, Just "(dev-lang/go amd64)"),
        (Prefix, Just "(dev-lang/go amd64)"),
        (Native, Just "(dev-lang/go ~amd64)"),
        (Prefix, Just "(dev-lang/go ~amd64)")
      ]
      =<< readIORef seen

testGatePruneBothTypes :: IO ()
testGatePruneBothTypes = withDenoOverlay $ \tmp repo -> do
  seen <- newIORef []
  got <- runUnitGate (typedCfg tmp repo seen (const RunPass)) noOps CacheOff ((req (mkPackageKey "dev-lang" "deno-bin")) {grIdentity = GatePrune})
  case got of
    GatePassed {} -> pure ()
    other -> assertFailure ("expected a pass, got " <> show other)
  assertEq "native then prefix" [Native, Prefix] . map fst =<< readIORef seen

languagesOffLabel :: Text -> Maybe Text
languagesOffLabel lane = Just (lane <> " (languages off)")

-- | One retained version with language flags, at one or two Go ceilings,
-- gated as a PV and as a prune. @k@ gets the config, the request, and the
-- identity's record constructor.
forLanguageGates :: Bool -> IORef [(SmokeType, Maybe Text)] -> (SmokeRun -> RunResult) -> (UnitGateCfg -> GateRequest -> (Maybe Text -> Text -> GateRunRecord) -> IO ()) -> IO ()
forLanguageGates distinct seen result k =
  forM_ [(GatePV "2", GateRunRecord), (GatePrune, PruneGateRunRecord "2")] $ \(identity, record) ->
    withGoPackage [("2", "~amd64", "CRAFT_LANGS=\"de fr\"")] $ \tmp repo -> do
      writeIORef seen []
      let ceilings = HostCeilings [] (Just (parseEbuildVersion "1.26.11")) (Just (parseEbuildVersion (if distinct then "1.27.4" else "1.26.11")))
          cfg' =
            (unitCfg tmp repo "amd64" (error "unused"))
              { ugTechnique = const (Just (DepsAndAssets (Go Nothing))),
                ugCeilings = \_ _ -> pure (Right (Map.singleton RuntimeGo ceilings)),
                ugRun = \_ _ _ ty run _ _ -> do
                  modifyIORef' seen (++ [(ty, runLabel run)])
                  pure (RunOutcome (result run) Nothing)
              }
      k cfg' beadsReq {grIdentity = identity} record

testGateLanguagesOff :: IO ()
testGateLanguagesOff = do
  seen <- newIORef []
  let plain = "(dev-lang/go amd64)"
      tilde = "(dev-lang/go ~amd64)"
  forLanguageGates False seen (const RunPass) $ \cfg' request record -> do
    statuses <- newIORef []
    (got, evs) <- withRecorded $ \m -> runUnitGate cfg' {ugMetrics = m} noOps CacheOff (recordingReq statuses request)
    case got of
      GatePassed runs _ ->
        assertEq
          "one ceiling: recorded runs"
          [record (Just plain) "pass", record (languagesOffLabel plain) "pass", record (Just ("[prefix] " <> plain)) "pass"]
          runs
      other -> assertFailure ("expected a pass, got " <> show other)
    assertEq "one ceiling: order" [(Native, Just plain), (Native, languagesOffLabel plain), (Prefix, Just plain)] =<< readIORef seen
    shown <- readIORef statuses
    assertTrue "the row names the run" ((Just "2", "native smoke testing (dev-lang/go amd64) (languages off)") `elem` shown)
    assertEq
      "metrics name the run"
      [Just (String plain), Just (String (plain <> " (languages off)")), Just (String plain)]
      [KM.lookup "lane" a | (_, _, "gate.run", a) <- spanStarts evs]
  forLanguageGates True seen (const RunPass) $ \cfg' request _ -> do
    got <- runUnitGate cfg' noOps CacheOff request
    assertTrue ("two ceilings pass: " <> show got) (case got of GatePassed {} -> True; _ -> False)
    assertEq
      "two ceilings: no added run"
      [(Native, Just plain), (Prefix, Just plain), (Native, languagesOffLabel tilde), (Prefix, Just tilde)]
      =<< readIORef seen

testGateLanguagesOffFails :: IO ()
testGateLanguagesOffFails = do
  seen <- newIORef []
  let plain = "(dev-lang/go amd64)"
      tilde = "(dev-lang/go ~amd64)"
      failOff run = if srLanguages run == LanguagesOff then RunFail FailBuild "no catalog" "/l/build.log" else RunPass
  forM_
    [ (False, plain, [(Native, Just plain), (Native, languagesOffLabel plain)]),
      (True, tilde, [(Native, Just plain), (Prefix, Just plain), (Native, languagesOffLabel tilde)])
    ]
    $ \(distinct, lane, expected) ->
      forLanguageGates distinct seen failOff $ \cfg' request record -> do
        got <- runUnitGate cfg' noOps CacheOff request
        case got of
          GateFailed failure -> do
            assertEq "a package failure" HeldGate (gfReason failure)
            assertTrue
              ("names the run: " <> T.unpack (gfMessage failure))
              (("dev-util/beads-2 [native] " <> lane <> " (languages off): fail: build") `T.isPrefixOf` gfMessage failure)
            assertEq "last record" (record (languagesOffLabel lane) "fail: build") (last (gfRuns failure))
          other -> assertFailure ("expected a failure, got " <> show other)
        assertEq "no prefix run of that lane" expected =<< readIORef seen

-- | A unit gate config whose runs report the @dependencies@ stage and are
-- answered by @result@.
stagedCfg :: FilePath -> FilePath -> (SmokeType -> RunResult) -> UnitGateCfg
stagedCfg tmp repo result =
  (unitCfg tmp repo "amd64" (error "unused"))
    { ugRun = \_ progress _ ty run _ _ -> do
        progress (runAtom run) "dependencies"
        pure (RunOutcome (result ty) Nothing)
    }

-- | A request whose row statuses are recorded with their versions.
recordingReq :: IORef [(Maybe Text, Text)] -> GateRequest -> GateRequest
recordingReq statuses r = r {grStatus = \v s -> modifyIORef' statuses (++ [(v, s)])}

testGateActionLanes :: IO ()
testGateActionLanes =
  withGoPackage [("2", "~amd64", "")] $ \tmp repo -> do
    statuses <- newIORef []
    let ceilings = HostCeilings [] (Just (parseEbuildVersion "1.26.11")) (Just (parseEbuildVersion "1.27.4"))
        cfg' =
          (stagedCfg tmp repo (\case Prefix -> RunFail FailBuild "boom" "/l/build.log"; Native -> RunPass))
            { ugTechnique = const (Just (DepsAndAssets (Go Nothing))),
              ugCeilings = \_ _ -> pure (Right (Map.singleton RuntimeGo ceilings))
            }
    got <- runUnitGate cfg' noOps CacheOff (recordingReq statuses beadsReq {grIdentity = GatePV "2"})
    assertEq
      "native then prefix actions on the first lane, at the unit's version"
      [ (Just "2", "native smoke testing (dev-lang/go amd64)"),
        (Just "2", "native smoke testing: dependencies (dev-lang/go amd64)"),
        (Just "2", "prefix smoke testing (dev-lang/go amd64)"),
        (Just "2", "prefix smoke testing: dependencies (dev-lang/go amd64)")
      ]
      =<< readIORef statuses
    -- Diagnostics keep the full atom.
    case got of
      GateFailed failure ->
        assertTrue "failure names the full atom" ("dev-util/beads-2 [prefix] (dev-lang/go amd64): fail: build" `T.isPrefixOf` gfMessage failure)
      other -> assertFailure ("expected a failure, got " <> show other)

testGateActionNoLane :: IO ()
testGateActionNoLane = withDenoOverlay $ \tmp repo -> do
  statuses <- newIORef []
  got <- runUnitGate (stagedCfg tmp repo (const RunPass)) noOps CacheOff (recordingReq statuses (req (mkPackageKey "dev-lang" "deno-bin")) {grIdentity = GatePV "2.9.3"})
  case got of
    GatePassed {} -> pure ()
    other -> assertFailure ("expected a pass, got " <> show other)
  assertEq
    "no lane label"
    [ (Just "2.9.3", "native smoke testing"),
      (Just "2.9.3", "native smoke testing: dependencies"),
      (Just "2.9.3", "prefix smoke testing"),
      (Just "2.9.3", "prefix smoke testing: dependencies")
    ]
    =<< readIORef statuses

testGateActionPruneVersions :: IO ()
testGateActionPruneVersions =
  withGoPackage [("1", "~amd64", ""), ("2", "~amd64", "")] $ \tmp repo -> do
    statuses <- newIORef []
    let ceilings = HostCeilings [] (Just (parseEbuildVersion "1.26.11")) (Just (parseEbuildVersion "1.26.11"))
        cfg' =
          (stagedCfg tmp repo (const RunPass))
            { ugTechnique = const (Just (DepsAndAssets (Go Nothing))),
              ugCeilings = \_ _ -> pure (Right (Map.singleton RuntimeGo ceilings))
            }
    got <- runUnitGate cfg' noOps CacheOff (recordingReq statuses beadsReq)
    case got of
      GatePassed {} -> pure ()
      other -> assertFailure ("expected a pass, got " <> show other)
    seen <- readIORef statuses
    assertEq
      "each run names its retained version"
      [Just "1", Just "1", Just "1", Just "1", Just "2", Just "2", Just "2", Just "2"]
      (map fst seen)
    assertEq
      "prefix follows native for each version"
      ["native smoke testing", "native smoke testing: dependencies", "prefix smoke testing", "prefix smoke testing: dependencies"]
      (map (T.stripEnd . T.takeWhile (/= '(') . snd) (take 4 seen))

-- Exercise the production snapshot lifetime without a Docker daemon.
snapshotOps :: IO () -> IO () -> SmokeOps
snapshotOps creating removed =
  noOps {soWithSnapshot = \setup action -> withSnapshot setup run cfg (const action)}
  where
    cfg = SnapshotCfg "gate" (Owner 1 Nothing) "smoke" "/tree" plainTeardown
    run request = do
      case prMode request of
        ShellCmd _ -> creating
        ExecCmd "docker" ["rmi", _] -> removed
        _ -> pure ()
      pure (ProcessResult ExitSuccess "0" "")

testSetupHandoff :: IO ()
testSetupHandoff = forM_ [True, False] $ \probeOk -> do
  pool <- newReadyPool noopMetrics 1
  events <- newIORef []
  let snapshot = STM.atomically (readySnapshot pool)
      note name = modifyIORef' events (++ [name])
      executing stage = do
        view <- snapshot
        assertEq "one setup grant" (1, 0, [(SmokePrerequisite stage, Executing)]) (jobsUsed view, packsUsed view, sharedGrants view)
        note (show stage)
      ops =
        (snapshotOps (executing CreateSnapshot) (note "removed"))
          { soSweepContainers = executing SweepContainers,
            soSweepSnapshots = executing SweepSnapshots,
            soEnsureImage = \ty -> executing (PrepareImage ty) >> pure (Right ()),
            soProbe = \ty -> do
              executing (SandboxProbe ty)
              pure (if probeOk || ty == Native then Right () else Left "failed probe")
          }
      cfg =
        GateSessionCfg
          { gscSmokeOps = ops,
            gscRunUnit = \_ _ -> do
              assertEq "only the gate owns the job" (ReadySnapshot 1 1 0 (Map.singleton hkKey Executing) []) =<< snapshot
              note "gate"
              pure passed,
            gscObservable = \_ _ -> pure ObserveAll,
            gscDependencies = \_ -> pure (Right []),
            gscAroundWait = \_ _ act -> act
          }
  result <- timeout 5000000 $ withGateSession cfg (scheduledSmokeSetup pool) [hkKey] $ \gate _ -> do
    ghWireSlots gate (const (releaseFor pool GatePrerequisite)) (resumeCleanupStep pool)
    withReadyStep pool (Just hkKey) OrdinaryStep (ghGate gate (req hkKey))
  case result of
    Just (GateFailed failure) | not probeOk -> assertTrue "probe failure reaches gate" ("failed probe" `T.isInfixOf` gfMessage failure)
    _ -> assertEq "gate completes" (Just passed) result
  let setup = [SweepContainers, SweepSnapshots, PrepareImage Native, PrepareImage Prefix, CreateSnapshot, SandboxProbe Native, SandboxProbe Prefix]
  assertEq "snapshot outlives setup and the gate" (map show setup ++ ["gate" | probeOk] ++ ["removed"]) =<< readIORef events
  assertEq "all grants released" (ReadySnapshot 1 0 0 Map.empty []) =<< snapshot

testBootstrapSnapshot :: IO ()
testBootstrapSnapshot = do
  pool <- newReadyPool noopMetrics 2
  importing <- newEmptyMVar
  finish <- newEmptyMVar
  let ops = snapshotOps (putMVar importing () >> takeMVar finish) (pure ())
      snapshot = soWithSnapshot ops (scheduledSmokeSetup pool) (pure ())
      bootstrap = withReadyStep pool Nothing UnlocksWork $ observeImage False pool True $ \_ ->
        withAsync snapshot $ \worker -> do
          takeMVar importing
          withAsync (withReadyStep pool (Just hkKey) OrdinaryStep (pure ())) $ \third -> do
            view <- STM.atomically $ do
              state <- readySnapshot pool
              STM.check (Map.member hkKey (packageGrants state))
              pure state
            assertEq "third step queued" (ReadySnapshot 2 2 0 (Map.singleton hkKey AwaitExecution) [(SmokePrerequisite CreateSnapshot, Executing)]) view
            putMVar finish ()
            wait third
            wait worker
  assertEq "third step admitted after import" (Just (Right ())) =<< timeout 5000000 bootstrap

-- | A cold prefix image is built, and each type probed, before the first
-- gated run; a failed prefix image fails the gate.
testGateSessionBothTypes :: IO ()
testGateSessionBothTypes = do
  forM_ [True, False] $ \prefixOk -> do
    events <- newIORef []
    let note e = modifyIORef' events (++ [e])
        ops =
          noOps
            { soEnsureImage = \ty -> do
                note ("image " <> show ty)
                pure (if ty == Prefix && not prefixOk then Left "the prefix bootstrap failed" else Right ()),
              soProbe = \ty -> note ("probe " <> show ty) >> pure (Right ())
            }
    got <-
      withGateSession
        GateSessionCfg
          { gscSmokeOps = ops,
            gscRunUnit = \_ _ -> note "gated run" >> pure (GatePassed [] []),
            gscObservable = \_ _ -> pure ObserveAll,
            gscDependencies = \_ -> pure (Right []),
            gscAroundWait = \_ _ act -> act
          }
        directSmokeSetup
        [mkPackageKey "dev-lang" "deno-bin"]
        (\gate _ -> ghGate gate ((req (mkPackageKey "dev-lang" "deno-bin")) {grIdentity = GatePV "2.9.3"}))
    seen <- readIORef events
    if prefixOk
      then do
        assertEq "images and probes first" ["image Native", "image Prefix", "probe Native", "probe Prefix", "gated run"] seen
        assertTrue "passed" (case got of GatePassed {} -> True; _ -> False)
      else do
        assertTrue "no gated run" ("gated run" `notElem` seen)
        case got of
          GateFailed failure -> assertTrue "names the bootstrap" ("prefix bootstrap failed" `T.isInfixOf` gfMessage failure)
          other -> assertFailure ("expected a failure, got " <> show other)

-- | Regression for the compile-cache cancel hang: the real session and cache
-- preparation, a helper container that never ends, and an interrupt from the
-- gated work once the helper runs. The session must close and the interrupt
-- come back within 2 s. A live thread holds the worker's 'ThreadId' so GHC's
-- deadlock detection cannot rescue a session that waits forever.
testGateSessionInterruptedPrepare :: IO ()
testGateSessionInterruptedPrepare =
  withSystemTempDirectory "om-gate-interrupt" $ \tmp -> do
    started <- newEmptyMVar
    never <- newEmptyMVar
    warnings <- newIORef []
    let prepare =
          PrepareCfg
            { pcRun = \_ -> void (tryPutMVar started ()) >> readMVar never,
              pcTypes = [Native, Prefix],
              pcHelper = HelperCfg {hcImage = "smoke:local", hcPrefixUid = 1000, hcRunId = "r1", hcOwner = Owner 1 (Just 100)},
              pcLockPath = tmp </> "compile-cache.lock",
              pcNow = pure 0,
              pcMaxSize = CacheBytes 1024,
              pcInventory = ["dev-lang/deno-bin"],
              pcSelected = ["dev-lang/deno-bin"],
              pcReset = [],
              pcEnabled = True
            }
        ops =
          noOps
            { soFinishCache = assertFailure "interrupted command reached advice",
              soPrepareCache = \setup -> do
                r <- prepareCompileCache setup (const (pure ())) prepare
                modifyIORef' warnings (<> prWarnings r)
                pure (prUse r)
            }
        cfg =
          GateSessionCfg
            { gscSmokeOps = ops,
              gscRunUnit = \_ _ -> pure (GatePassed [] []),
              gscObservable = \_ _ -> pure ObserveAll,
              gscDependencies = \_ -> pure (Right []),
              gscAroundWait = \_ _ act -> act
            }
    result <- newEmptyMVar
    pool <- newReadyPool @PackageKey noopMetrics 1
    worker <-
      forkIO $
        try @AsyncException (withGateSession cfg (scheduledSmokeSetup pool) [mkPackageKey "dev-lang" "deno-bin"] (\_ _ -> takeMVar started >> throwIO UserInterrupt))
          >>= putMVar result
    keeper <- forkIO (forever (threadDelay 100000 >> evaluate worker))
    got <- timeout 2000000 (takeMVar result)
    killThread keeper
    case got of
      Nothing -> do
        -- The stuck worker cannot take an exception; do not wait for it.
        _ <- forkIO (killThread worker)
        assertFailure "the gate session did not close within 2 s of the interrupt"
      Just r -> assertEq "the interrupt comes back" (Left UserInterrupt :: Either AsyncException ()) r
    logged <- readIORef warnings
    assertEq "no compile-cache warning" [] logged
    assertEq "interrupted setup releases its job" (ReadySnapshot 1 0 0 Map.empty []) =<< STM.atomically (readySnapshot pool)

testGateAdvice :: IO ()
testGateAdvice = forM_ [False, True] $ \stop ->
  withSystemTempDirectory "om-gate-advice" $ \tmp -> do
    shutdown <- newShutdown
    warnings <- newIORef []
    state <- CC.newCacheStateWithWarning (\l -> modifyIORef' warnings (<> [l]))
    events <- newIORef []
    let note line = modifyIORef' events (<> [line])
        runner _ = note "helper" >> pure (ProcessResult ExitSuccess "removed 1000 50000 123 - dev-util/hk\nfs 64424509440 107374182400\n" "")
        prep = PrepareCfg runner [Native, Prefix] (HelperCfg "image" 1000 "r" (Owner 1 Nothing)) (CC.compileCacheLockPath tmp) (pure 100000) (CacheBytes 0) ["dev-util/hk"] ["dev-util/hk"] [] True
        ops =
          noOps
            { soPrepareCache = \setup -> do
                result <- prepareCompileCache setup (const (pure ())) prep
                mapM_ (CC.rememberCleanup state) (prPlan result)
                pure (prUse result),
              soFinishCache = CC.finishCache noopMetrics state tmp (pcNow prep) ((> 0) <$> pressCount shutdown) note
            }
        failure = GateFailed (GateFailure HeldGate "build failed" [] [])
        cfg =
          GateSessionCfg
            { gscSmokeOps = ops,
              gscRunUnit = \cache _ -> do
                assertEq "cache prepared" (CacheOn 0) cache
                forM_ [Native, Prefix, Native, Prefix] $ \ty ->
                  CC.withPackageCache note tmp cache hkKey $ do
                    (_, shared) <- CC.withCacheSetup state ty cache $ \attempt -> do
                      when attempt (note "bind")
                      pure (Right "mndz-cache-private unsupported\n")
                    assertEq "native shares, prefix private" (ty == Native) shared
                void (CC.observeStart state "mndz-cache-recreated 1")
                pure failure,
              gscObservable = \_ _ -> pure ObserveAll,
              gscDependencies = const (pure (Right [])),
              gscAroundWait = \_ _ act -> act
            }
    withGateSession cfg directSmokeSetup [hkKey] $ \gate _ -> do
      assertEq "ordinary failure" failure =<< ghGate gate (req hkKey)
      note "gate returned"
      when stop (void (registerPress shutdown SigInt))
    observed <- readIORef events
    assertEq "one startup pass and one bind attempt" ["helper", "helper", "bind", "gate returned"] (take 4 observed)
    assertEq "one warning" ["prefix runs use private Go and Rust results: unsupported"] =<< readIORef warnings
    if stop
      then do
        assertEq "no warning" [] (drop 4 observed)
        assertEq "no cooldown" False =<< doesFileExist (tmp </> "compile-cache-advice")
      else case drop 4 observed of
        [line] -> assertTrue "actual re-creation count" (all (`T.isInfixOf` line) ["recent re-creations 1", "removed 0 B", "\"auto\""])
        _ -> assertFailure "missing advice after gate close"

testResetWait :: IO ()
testResetWait = withSystemTempDirectory "om-gate-reset" $ \tmp -> do
  pool <- newReadyPool @PackageKey noopMetrics 1
  started <- newEmptyMVar
  release <- newEmptyMVar
  waiting <- newEmptyMVar
  events <- newIORef []
  let setup = scheduledSmokeSetup pool
      note e = modifyIORef' events (<> [e])
      runner request = case prMode request of
        ExecCmd "docker" args | "du -sb" `isInfixOf` last args -> do
          note "inspect"
          pure (ProcessResult ExitSuccess "pkg 100 99999 - dev-util/hk\nfs 64424509440 107374182400\n" "")
        ExecCmd "docker" args -> do
          note (if "rm -rf -- '/cache/dev-util/hk'" `isInfixOf` last args then "reset" else "apply")
          pure (ProcessResult ExitSuccess "" "")
        _ -> assertFailure "expected helper"
      key = packageKeyText hkKey
      cfg = PrepareCfg runner [Prefix] (HelperCfg "image" 1000 "r" (Owner 1 Nothing)) (CC.compileCacheLockPath tmp) (pure 100000) CacheAuto [key] [key] [key] True
      native = CC.withPackageCache note tmp (CacheOn 1) hkKey (putMVar started () >> takeMVar release)
      reset = do
        result <- prepareCompileCache setup (\line -> when (T.isPrefixOf "waiting" line) (putMVar waiting line)) cfg
        assertEq "reset applied" (Just [(key, CC.RemovedReset)]) (CC.cpRemoved <$> prPlan result)
        CC.withPackageCache (const (pure ())) tmp (prUse result) hkKey (note "prefix")
      exercise = withAsync native $ \gate -> do
        takeMVar started
        withAsync reset $ \pending -> do
          assertEq "wait logged" "waiting for the compile cache of dev-util/hk, in use by another command" =<< takeMVar waiting
          assertEq "job released" (ReadySnapshot 1 0 0 Map.empty []) =<< STM.atomically (readySnapshot pool)
          other <- prepareCompileCache setup note cfg {pcReset = [], pcInventory = [packageKeyText codexKey], pcSelected = [packageKeyText codexKey]}
          assertEq "busy inventory removal deferred and still counted" (Just ([], 100)) ((\p -> (CC.cpRemoved p, CC.cpSizeAfter p)) <$> prPlan other)
          withReadyStep pool (Just codexKey) OrdinaryStep (CC.withPackageCache note tmp (prUse other) codexKey (note "other"))
          putMVar release ()
          wait gate
          wait pending
  assertEq "no deadlock" (Just ()) =<< timeout 5000000 exercise
  assertEq "inspect again and delete before the prefix run" ["inspect", "inspect", "apply", "other", "inspect", "reset", "prefix"] =<< readIORef events
