{-# LANGUAGE OverloadedStrings #-}

-- | Unit coverage for the smoke tree snapshot and the smoke container
-- adapter with scripted Docker fakes (no daemon).
module Test.SmokeContainer (tests) where

import CLI.Jobs (directSmokeSetup)
import Control.Exception (ErrorCall (..), throwIO, try)
import Control.Monad (forM_, join, when)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.List (intercalate, isInfixOf, isPrefixOf, isSuffixOf, nub, stripPrefix)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isNothing, listToMaybe, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Metrics.Container (CgroupRoots (..))
import Metrics.Core (noopMetrics)
import Overlay.Types (Ebuild (..))
import Overlay.Version (parseEbuildVersion)
import Process.Owner
import Process.Priority (EffectivePriority (..), IoPriority (..), defaultEffectivePriority)
import Smoke.Check
  ( Check (..),
    Command (..),
    SmokeDef (..),
    argv,
    check,
    exitsWith,
    filesExist,
    networked,
    shell,
    smokeDef,
    step,
  )
import Smoke.CompileCache
  ( CacheReport (..),
    CacheUse (..),
    TrimCheck (..),
    cacheStartScript,
    configureCacheNote,
    goTrimCheckScript,
    nativeCacheLayout,
    newCacheState,
    newCacheStateWithWarning,
    portageBashrc,
    reportScript,
  )
import Smoke.Container
  ( ExecUser (..),
    FailStage (..),
    FetchShimPaths (..),
    OverlayMount (..),
    RunOutcome (..),
    RunResult (..),
    SmokeContainerCfg (..),
    SmokeSession (..),
    StagedFetch (..),
    dependenciesArgv,
    fetchMakeConfLines,
    fetchShimPaths,
    fetchShimScript,
    packageArgv,
    performRun,
    portageConfigFiles,
    renderFailStage,
    runLogDir,
    runNotStarted,
    runSandboxProbe,
    runSetupScript,
    setupScript,
    smokeContainerName,
    smokeCreateArgs,
    smokeDistDir,
    smokeExecArgs,
    withSmokeContainer,
  )
import Smoke.Plan (LaneRuntime (..), PlannedItem (..), RunLanguages (..), RuntimeCap (..), SmokeRun (..))
import Smoke.Run (ItemOutcome (..), resultLine)
import Smoke.Tree
  ( SnapshotCfg (..),
    createSnapshot,
    dockerSafe,
    shellQuote,
    snapshotPipeline,
    snapshotTag,
    sweepStaleSnapshots,
    withSnapshot,
  )
import Smoke.Type (SmokeType (..))
import System.Directory (createDirectoryIfMissing, doesFileExist, getPermissions, removeFile)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Process (readProcessWithExitCode)
import Test.Assert (assertEq, assertLeft, assertTrue)
import Test.Owner (goneOwner, sampleLabelFlags, withForeignProcess)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Process (Measure (..), ProcessMode (..), ProcessRequest (..), ProcessResult (..), Teardown (..), plainTeardown)
import Update.Process.Docker (SweepKind (..), SweepResult (..), SweptItem (..), sweepStaleContainers)
import Update.Runtime.Ceilings (KeywordTier (..))
import Update.Shutdown (guardTeardown, newShutdown, setHurry)
import Update.Types (PackageKey, mkPackageKey)

tests :: TestTree
tests =
  testGroup
    "SmokeContainer"
    [ testGroup
        "tree"
        [ testCase "snapshot pipeline argv" testSnapshotArgv,
          testCase "snapshot removed on normal exit" testSnapshotRemovedNormal,
          testCase "snapshot removed on exception" testSnapshotRemovedException,
          testCase "failed tar fails the snapshot" testSnapshotTarFails,
          testCase "leftovers removed, live command's snapshot kept" testSweep,
          testCase "sweep goes on after a failed removal" testSweepFailures,
          testCase "a command run from another path loses nothing" testSweepOtherPath,
          testCase "skipped cleanup leaves the snapshot image and tar container" testSnapshotHurried
        ],
      testGroup
        "container"
        [ testCase "create argv" testCreateArgs,
          testCase "create argv: gated snapshot and staging mounts" testGatedCreateArgs,
          testCase "setup: fetch shim only for gated runs with staged files" testShimOnlyWhenStaged,
          testCase "fetch shim under sh: staged, unstaged assets, other URL" testShimUnderSh,
          testCase "fetch make.conf lines call the shim" testShimMakeConf,
          testCase "container removed in every outcome" testRemovedAlways,
          testCase "skipped cleanup leaves the container" testRemovalHurried,
          testCase "runtime keywords and confirmation" testRuntimeKeywords,
          testCase "installed runtime gate" testRuntimeGate,
          testCase "stable and testing slots" testSlotProbe,
          testCase "Cargo provider selection" testProviders,
          testCase "portage files: plain-lane run" testConfigPlain,
          testCase "portage files: tilde-lane run" testConfigTilde,
          testCase "portage files: Cargo caps both rust packages" testConfigCargo,
          testCase "portage files: Bun run" testConfigBun,
          testCase "portage files: Uv defers slot acceptance" testConfigUv,
          testCase "portage files: unlabeled run" testConfigUnlabeled,
          testCase "portage files: definition USE lines" testConfigUse,
          testCase "portage files: language flags off" testConfigLanguagesOff,
          testCase "languages-off run: own container and log directory" testLanguagesOffNames,
          testCase "setup script: make.conf and check user" testSetupScript,
          testCase "sandbox probe failure names the requirement" testProbeFails,
          testCase "emerge steps: overlay names and empty DISTDIR" testEmergeArgv,
          testCase "container not started: stage container, reason in a log" testNotStarted,
          testCase "container stopped during a step: stage container" testStoppedDuring,
          testCase "dependency failure skips the package step" testDepsFailure,
          testCase "Priority tool check leads the setup script" testSetupPriorityCheck,
          testCase "Missing priority tool fails setup" testSetupPriorityToolMissing,
          testCase "build failure runs no check" testBuildFailure,
          testCase "build reports ENOSPC even before trailing output" testBuildDiskFailure,
          testCase "build failure reason is Portage's ERROR line" testErrorNote,
          testCase "dependency diagnostics select terminal fetch and compile causes" testDependencyDiagnostics,
          testCase "check diagnostics select conditions and preserve output" testCheckDiagnostics,
          testCase "network detach after installs, attach around a network check" testNetworkOrder,
          testCase "check user, timeout wrapper, failed check named" testCheckExec,
          testCase "check groups joined after the installs, before checks" testCheckGroups,
          testCase "check group failure runs no check" testCheckGroupsFail
        ],
      testGroup
        "prefix"
        [ testCase "create argv: prefix image and volumes, same privileges" testPrefixCreateArgs,
          testCase "setup: configuration in the prefix, namespace sandboxes on" testPrefixSetupScript,
          testCase "setup: compile cache of the prefix layout" testPrefixSetupCache,
          testCase "emerges run as the owner in a child user namespace" testPrefixEmergeAsOwner,
          testCase "checks run as the check user in the prefix env" testPrefixChecks,
          testCase "check groups are created on the host system" testPrefixGroups,
          testCase "probe as the owner names the prefix type" testPrefixProbe,
          testCase "staged fetch writes the prefix make.conf" testPrefixShim
        ],
      testGroup
        "compile cache"
        [ testCase "create argv: cache on and off" testCreateArgsCache,
          testCase "retry missing package subpaths once" testCacheRetry,
          testCase "prefix fallback and shared reports" testPrefixReports,
          testCase "setup: plain-lane Go run" testCacheSetupPlain,
          testCase "setup: tilde-lane and unlabeled runs" testCacheSetupLanes,
          testCase "setup: cache off" testCacheSetupOff,
          testCase "trim check once per Go version" testTrimCheckOnce,
          testCase "failed trim check leaves the result unchanged" testTrimCheckFail,
          testCase "no Go, no trim check" testTrimCheckNoGo,
          testCase "configure failure names the configure cache" testConfigureNote,
          testCase "report collected with the cache on, not off" testReportCollected
        ]
    ]

------------------------------------------------------------------------
-- Fakes

data Fake = Fake
  { fCalls :: IORef [ProcessRequest],
    fRespond :: [String] -> Maybe ProcessResult
  }

newFake :: ([String] -> Maybe ProcessResult) -> IO Fake
newFake respond = Fake <$> newIORef [] <*> pure respond

runFake :: Fake -> ProcessRequest -> IO ProcessResult
runFake fake req = do
  modifyIORef' (fCalls fake) (++ [req])
  let args = case prMode req of
        ExecCmd c as -> c : as
        ShellCmd s -> ["sh", "-c", s]
  pure $ case fRespond fake args of
    Just r -> r
    Nothing -> case args of
      ["docker", "inspect", "--format", "{{.State.Running}}", _] -> ok "true\n"
      _ -> ok ""

ok :: String -> ProcessResult
ok out = ProcessResult ExitSuccess out ""

failWith :: Int -> String -> ProcessResult
failWith n = ProcessResult (ExitFailure n) ""

dockerCalls :: Fake -> IO [[String]]
dockerCalls fake = do
  reqs <- readIORef (fCalls fake)
  pure [args | ProcessRequest {prMode = ExecCmd "docker" args} <- reqs]

------------------------------------------------------------------------
-- Tree

snapCfg :: SnapshotCfg
snapCfg =
  SnapshotCfg
    { scRunId = "20261115T120000+0100-4242.ab12",
      scOwner = Owner 4242 (Just 100),
      scImage = "mndz-overlay-manager/smoke:local",
      scTree = "/cache/gentoo",
      scTeardown = plainTeardown
    }

testSnapshotArgv :: IO ()
testSnapshotArgv = do
  let p = snapshotPipeline snapCfg
  assertEq "tag is docker-safe" "mndz-overlay-manager/smoke-tree:20261115T120000_0100-4242.ab12" (snapshotTag (scRunId snapCfg))
  mapM_
    (\needle -> assertTrue ("pipeline has " <> needle) (needle `isInfixOf` p))
    [ "'docker' 'run'",
      "'--network' 'none'",
      "'type=bind,src=/cache/gentoo,dst=/t,readonly'",
      "'--exclude=./.git'",
      "'--owner=0' '--group=0'",
      " | 'docker' 'import'",
      unwords (map shellQuote (sampleLabelFlags (scRunId snapCfg))),
      "'--change' 'LABEL mndz.overlay-manager=1' '--change' 'LABEL mndz.overlay-manager.run=20261115T120000+0100-4242.ab12' '--change' 'LABEL mndz.overlay-manager.pid=4242' '--change' 'LABEL mndz.overlay-manager.start=100'",
      "'-' 'mndz-overlay-manager/smoke-tree:"
    ]
  fake <- newFake tarOk
  got <- createSnapshot (runFake fake) snapCfg
  assertEq "tag" (Right (snapshotTag (scRunId snapCfg))) got

tarOk :: [String] -> Maybe ProcessResult
tarOk = \case
  ["docker", "inspect", "--format", "{{.State.ExitCode}}", _] -> Just (ok "0\n")
  _ -> Nothing

testSnapshotRemovedNormal :: IO ()
testSnapshotRemovedNormal = do
  fake <- newFake tarOk
  got <- withSnapshot directSmokeSetup (runFake fake) snapCfg (pure . length)
  assertTrue "ran" (either (const False) (> 0) got)
  calls <- dockerCalls fake
  assertEq "removed last" ["rmi", snapshotTag (scRunId snapCfg)] (last calls)

testSnapshotRemovedException :: IO ()
testSnapshotRemovedException = do
  fake <- newFake tarOk
  r <- try @ErrorCall (withSnapshot directSmokeSetup (runFake fake) snapCfg (\_ -> throwIO (ErrorCall "boom")))
  assertTrue "rethrown" (either (const True) (const False) r)
  calls <- dockerCalls fake
  assertTrue "removed" (["rmi", snapshotTag (scRunId snapCfg)] `elem` calls)

-- | A second stop press skips the snapshot's @rmi@ and the @tar@
-- container's @rm@.
testSnapshotHurried :: IO ()
testSnapshotHurried = do
  sd <- newShutdown
  setHurry sd
  let hurried = snapCfg {scTeardown = plainTeardown {runTeardown = guardTeardown sd}}
  fake <- newFake tarOk
  got <- withSnapshot directSmokeSetup (runFake fake) hurried (pure . length)
  assertTrue "ran" (either (const False) (> 0) got)
  calls <- dockerCalls fake
  assertTrue "no rmi" (["rmi", snapshotTag (scRunId snapCfg)] `notElem` calls)
  assertTrue "no tar container rm" (not (any (\c -> take 2 c == ["rm", "-f"]) calls))

testSnapshotTarFails :: IO ()
testSnapshotTarFails = do
  fake <- newFake $ \case
    ["docker", "inspect", "--format", "{{.State.ExitCode}}", _] -> Just (ok "2\n")
    _ -> Nothing
  got <- createSnapshot (runFake fake) snapCfg
  _ <- assertLeft "fails" got
  calls <- dockerCalls fake
  assertTrue "tar container removed" (any (\c -> take 2 c == ["rm", "-f"]) calls)
  assertTrue "partial image removed" (["rmi", snapshotTag (scRunId snapCfg)] `elem` calls)

-- | The value of @key@ in a list of @key=value@ labels, as Docker prints it.
labelValue :: [String] -> String -> String
labelValue labels key = fromMaybe "" (listToMaybe (mapMaybe (stripPrefix (key <> "=")) labels))

-- | What Docker prints for the run, pid and start labels of an item.
labelRow :: [String] -> String
labelRow labels = intercalate "\t" (map (labelValue labels) ["mndz.overlay-manager.run", "mndz.overlay-manager.pid", "mndz.overlay-manager.start"])

-- | A fake holding snapshots by tag, each with its labels or an inspect
-- failure.
snapshotStore :: [(String, Maybe [String])] -> [String] -> Maybe ProcessResult
snapshotStore store = \case
  "docker" : "images" : _ -> Just (ok (unlines [snapshotRef tag | (tag, _) <- store]))
  ["docker", "image", "inspect", "--format", _, ref] ->
    Just (maybe (failWith 1 "No such image") (ok . (<> "\n") . labelRow) (join (lookup ref [(snapshotRef tag, labels) | (tag, labels) <- store])))
  _ -> Nothing

snapshotRef :: String -> String
snapshotRef tag = "mndz-overlay-manager/smoke-tree:" <> tag

testSweep :: IO ()
testSweep = withForeignProcess $ \_ live -> do
  self <- currentOwner
  let reused = live {ownerStart = succ <$> ownerStart live}
      unverified = live {ownerStart = Nothing}
  fake <-
    newFake $
      snapshotStore
        [ ("alive", Just (ownerLabels "r1" live)),
          ("unverified", Just (ownerLabels "r2" unverified)),
          ("gone", Just (ownerLabels "r3" goneOwner)),
          ("reused", Just (ownerLabels "r4" reused)),
          ("unlabelled", Just []),
          ("own", Just (ownerLabels "r6" self)),
          ("unreadable", Nothing)
        ]
  swept <- sweepStaleSnapshots (runFake fake) self
  let item tag = SweptItem SweepSnapshot (T.pack (snapshotRef tag))
  assertEq
    "every snapshot but the sweeping process's own and the unreadable one"
    [ item "alive" (Just "r1") (Just live) OwnerAlive SweepKept,
      item "unverified" (Just "r2") (Just unverified) OwnerUnverified SweepKept,
      item "gone" (Just "r3") (Just goneOwner) OwnerGone SweepRemoved,
      item "reused" (Just "r4") (Just reused) OwnerPidReused SweepRemoved,
      item "unlabelled" Nothing Nothing OwnerUnrecorded SweepRemoved
    ]
    swept
  calls <- dockerCalls fake
  listing <- case [c | c@("images" : _) <- calls] of
    [c] -> pure c
    other -> assertFailure ("expected one images listing, got " <> show (length other))
  assertTrue "filters by product label" ("label=mndz.overlay-manager" `elem` listing)
  assertTrue "filters by repository" ("reference=mndz-overlay-manager/smoke-tree:*" `elem` listing)
  assertEq "one inspect per image" 7 (length [() | "image" : "inspect" : _ <- calls])
  assertEq
    "inspect reads all labels"
    ["{{index .Config.Labels \"mndz.overlay-manager.run\"}}\t{{index .Config.Labels \"mndz.overlay-manager.pid\"}}\t{{index .Config.Labels \"mndz.overlay-manager.start\"}}"]
    (nub [f | ["image", "inspect", "--format", f, _] <- calls])
  assertEq "removals" (map snapshotRef ["gone", "reused", "unlabelled"]) [ref | ["rmi", ref] <- calls]

testSweepFailures :: IO ()
testSweepFailures = do
  self <- currentOwner
  fake <- newFake $ \case
    ["docker", "rmi", ref] | ref == snapshotRef "first" -> Just (failWith 1 "image is in use")
    args -> snapshotStore [(tag, Just (ownerLabels "r1" goneOwner)) | tag <- ["first", "second"]] args
  swept <- sweepStaleSnapshots (runFake fake) self
  assertEq "results" [SweepFailed "image is in use", SweepRemoved] (map swResult swept)
  down <- newFake (const (Just (failWith 1 "docker daemon down")))
  assertEq "failed listing" [] =<< sweepStaleSnapshots (runFake down) self
  assertEq "nothing after a failed listing" 1 . length =<< dockerCalls down

-- | The incident of 2026-12-22: an @update@ had two gate containers, its
-- tools container and its tree snapshot when a copy of the program at
-- another path started @smoke@.
testSweepOtherPath :: IO ()
testSweepOtherPath = withForeignProcess $ \_ update -> do
  self <- currentOwner
  let runId = "20261222T214533-0800-1613192.b01c"
      gate = cfg {sccRunId = runId, sccOwner = update}
      labelsIn args = [l | ("--label", l) <- zip args (drop 1 args)]
      containers =
        [ (smokeContainerName gate crushTilde, labelsIn (smokeCreateArgs gate crushTilde)),
          (smokeContainerName gate crushPlain, labelsIn (smokeCreateArgs gate crushPlain)),
          ("mndz-tools-" <> runId, ownerLabels runId update)
        ]
  fake <- newFake $ \case
    "docker" : "ps" : _ -> Just (ok (unlines [intercalate "\t" ["id-" <> name, name, labelRow labels] | (name, labels) <- containers]))
    args -> snapshotStore [(dockerSafe runId, Just (ownerLabels runId update))] args
  swept <- (<>) <$> sweepStaleContainers (runFake fake) self <*> sweepStaleSnapshots (runFake fake) self
  assertEq "all kept" (replicate 4 (OwnerAlive, SweepKept)) (map (\i -> (swVerdict i, swResult i)) swept)
  calls <- dockerCalls fake
  assertEq "nothing removed" [] [c | c@(verb : _) <- calls, verb `elem` ["rm", "rmi"]]

------------------------------------------------------------------------
-- Container

cfg :: SmokeContainerCfg
cfg =
  SmokeContainerCfg
    { sccRunId = "r1",
      sccOwner = Owner 4242 (Just 100),
      sccImage = "mndz-overlay-manager/smoke:local",
      sccSnapshot = "mndz-overlay-manager/smoke-tree:r1",
      sccOverlay = WorktreeMount "/ov",
      sccTimeDir = Nothing,
      sccOperatorUid = 1000,
      sccJobs = 8,
      sccOverlayNames = ["dev-util/crush", "dev-lang/bun-bin"],
      sccCache = CacheOff,
      sccPriority = defaultEffectivePriority,
      sccType = Native,
      sccPrefixToolchain = "",
      sccTeardown = plainTeardown
    }

mkRun :: Text -> Text -> Text -> Maybe RuntimeCap -> Maybe Text -> SmokeRun
mkRun cat pn ver cap slot =
  SmokeRun
    { srKey = mkPackageKey cat pn,
      srEbuild = Ebuild cat pn ver ("/ov/" <> T.unpack cat <> "/" <> T.unpack pn <> "/x.ebuild"),
      srVersion = parseEbuildVersion ver,
      srArch = "amd64",
      srCap = cap,
      srPythonSlot = slot,
      srLanguages = LanguagesDefault
    }

crushTilde :: SmokeRun
crushTilde = mkRun "dev-util" "crush" "0.101.0" (Just (RuntimeCap ["=dev-lang/go-1.27.4"] RuntimeGo Tilde (parseEbuildVersion "1.27.4"))) Nothing

crushPlain :: SmokeRun
crushPlain = mkRun "dev-util" "crush" "0.101.0" (Just (RuntimeCap ["=dev-lang/go-1.27.3"] RuntimeGo Plain (parseEbuildVersion "1.27.3"))) Nothing

testCreateArgs :: IO ()
testCreateArgs = do
  let args = smokeCreateArgs cfg crushTilde
  assertEq "name" "mndz-smoke-r1-dev-util-crush-0.101.0-tilde" (smokeContainerName cfg crushTilde)
  assertTrue "SYS_ADMIN" (isSub ["--cap-add", "SYS_ADMIN"] args)
  assertEq "one capability" 1 (length (filter (== "--cap-add") args))
  assertTrue "no privileged" ("--privileged" `notElem` args)
  assertTrue "no seccomp option" (not (any ("seccomp" `isInfixOf`) args))
  assertTrue "tree image mount" (isSub ["--mount", "type=image,source=mndz-overlay-manager/smoke-tree:r1,target=/var/db/repos/gentoo"] args)
  assertTrue "overlay read-only" (isSub ["--mount", "type=bind,src=/ov,dst=/var/db/repos/mndz,readonly"] args)
  assertTrue "binpkgs volume" (isSub ["--mount", "type=volume,src=mndz-smoke-binpkgs,dst=/var/cache/binpkgs"] args)
  assertTrue "distfiles volume" (isSub ["--mount", "type=volume,src=mndz-smoke-distfiles,dst=/var/cache/distfiles"] args)
  assertTrue "owner labels" (isSub (sampleLabelFlags "r1") args)
  assertTrue "no secrets" (not (any (\a -> any (`isInfixOf` a) ["GITHUB_TOKEN", "GH_TOKEN", "GNUPGHOME", "SSH_AUTH_SOCK", "SSH_AGENT_PID"]) args))
  assertTrue "no env at all" ("--env" `notElem` args)
  assertTrue "no time bind" (length (filter (== "--mount") args) == 4)
  let timed = smokeCreateArgs cfg {sccTimeDir = Just "/m/time"} crushTilde
  assertTrue "time bind" (isSub ["--mount", "type=bind,src=/m/time,dst=/m/time"] timed)
  assertEq "image last" ["mndz-overlay-manager/smoke:local", "sleep", "infinity"] (drop (length args - 3) args)

assetsPrefix :: Text
assetsPrefix = "https://github.com/o/mndz-overlay-assets/releases/download/"

publishTags :: [Text]
publishTags = ["hk-2.13.0", "codex-0.164.0", "rusty-v8-150.5.0"]

stagedCfg :: SmokeContainerCfg
stagedCfg = cfg {sccOverlay = SnapshotMount "/run/u1/overlay" (Just (StagedFetch "/run/u1/staged" assetsPrefix publishTags))}

testGatedCreateArgs :: IO ()
testGatedCreateArgs = do
  let standalone = smokeCreateArgs cfg crushTilde
      gated = smokeCreateArgs stagedCfg crushTilde
      unstaged = smokeCreateArgs cfg {sccOverlay = SnapshotMount "/run/u1/overlay" Nothing} crushTilde
  assertTrue "standalone mounts the worktree" (isSub ["--mount", "type=bind,src=/ov,dst=/var/db/repos/mndz,readonly"] standalone)
  assertTrue "gated mounts the snapshot read-only" (isSub ["--mount", "type=bind,src=/run/u1/overlay,dst=/var/db/repos/mndz,readonly"] gated)
  assertTrue "gated does not mount the worktree" (not (any ("src=/ov," `isInfixOf`) gated))
  assertTrue "staging read-only" (isSub ["--mount", "type=bind,src=/run/u1/staged,dst=/var/cache/mndz-staged,readonly"] gated)
  assertTrue "no staging without staged files" (not (any ("mndz-staged" `isInfixOf`) unstaged))
  assertTrue "no staging standalone" (not (any ("mndz-staged" `isInfixOf`) standalone))

testShimOnlyWhenStaged :: IO ()
testShimOnlyWhenStaged = do
  let def = defOneCheck
      has needle c = needle `T.isInfixOf` runSetupScript c def crushTilde
  assertTrue "standalone: no FETCHCOMMAND" (not (has "FETCHCOMMAND" cfg))
  assertTrue "standalone: no shim" (not (has "mndz-fetch" cfg))
  assertTrue "gated without staged files: no shim" (not (has "mndz-fetch" cfg {sccOverlay = SnapshotMount "/s" Nothing}))
  assertTrue "gated staged: FETCHCOMMAND" (has "FETCHCOMMAND" stagedCfg)
  assertTrue "gated staged: RESUMECOMMAND" (has "RESUMECOMMAND" stagedCfg)
  assertTrue "gated staged: stock command captured" (has "portageq envvar FETCHCOMMAND" stagedCfg)
  assertTrue "gated staged: prefix in shim" (has assetsPrefix stagedCfg)
  forM_ publishTags $ \tag -> assertTrue "tag in generated shim" (has (assetsPrefix <> tag <> "/") stagedCfg)
  assertTrue "still the base setup" (has "useradd" stagedCfg)

-- | Run the rendered shim with @sh@ against scratch paths. The stock
-- command writes the URI into the file, standing in for @wget@.
testShimUnderSh :: IO ()
testShimUnderSh =
  withSystemTempDirectory "om-shim" $ \tmp -> do
    let paths =
          FetchShimPaths
            { fspShim = T.pack (tmp </> "mndz-fetch"),
              fspStaged = T.pack (tmp </> "staged"),
              fspStockFetch = T.pack (tmp </> "fetch"),
              fspStockResume = T.pack (tmp </> "resume")
            }
        distdir = tmp </> "distdir"
        shim args = readProcessWithExitCode "sh" (T.unpack (fspShim paths) : args) ""
    createDirectoryIfMissing True (tmp </> "staged")
    createDirectoryIfMissing True distdir
    TIO.writeFile (tmp </> "staged" </> "hk-2.13.0-crates.tar.xz") "staged bytes"
    TIO.writeFile (tmp </> "fetch") "printf 'fetched %s' \"${URI}\" > \"${DISTDIR}/${FILE}\""
    TIO.writeFile (tmp </> "resume") "printf 'resumed %s' \"${URI}\" > \"${DISTDIR}/${FILE}\""
    TIO.writeFile (T.unpack (fspShim paths)) (fetchShimScript paths assetsPrefix publishTags)
    let staged = T.unpack assetsPrefix <> "hk-2.13.0/hk-2.13.0-crates.tar.xz"
    (c1, _, _) <- shim [staged, distdir, "hk-2.13.0-crates.tar.xz.__download__"]
    assertEq "staged exit" ExitSuccess c1
    got1 <- TIO.readFile (distdir </> "hk-2.13.0-crates.tar.xz.__download__")
    assertEq "staged copy" "staged bytes" got1
    let missing = T.unpack assetsPrefix <> "hk-2.13.0/hk-2.13.0-crate.tar.xz"
    (c2, _, err2) <- shim [missing, distdir, "hk-2.13.0-crate.tar.xz"]
    assertTrue "unstaged fails" (c2 /= ExitSuccess)
    assertEq "names the URL" ("mndz: unstaged assets URL " <> missing <> "\n") err2
    gone <- doesFileExist (distdir </> "hk-2.13.0-crate.tar.xz")
    assertTrue "nothing written" (not gone)
    let upstream = "https://github.com/jdx/hk/archive/refs/tags/v2.13.0.tar.gz"
    (c3, _, _) <- shim [upstream, distdir, "hk-2.13.0.tar.gz"]
    assertEq "other URL exit" ExitSuccess c3
    got3 <- TIO.readFile (distdir </> "hk-2.13.0.tar.gz")
    assertEq "stock fetch" ("fetched " <> T.pack upstream) got3
    (c4, _, _) <- shim [upstream, distdir, "hk-2.13.0.tar.gz", "resume"]
    assertEq "resume exit" ExitSuccess c4
    got4 <- TIO.readFile (distdir </> "hk-2.13.0.tar.gz")
    assertEq "stock resume" ("resumed " <> T.pack upstream) got4

    let dependency = T.unpack assetsPrefix <> "hk-2.13.0-old/hk-2.13.0-crates.tar.xz"
    (c5, _, _) <- shim [dependency, distdir, "dependency"]
    assertEq "overlapping published tag exits successfully" ExitSuccess c5
    assertEq "same basename under another tag uses stock" ("fetched " <> T.pack dependency) =<< TIO.readFile (distdir </> "dependency")
    let crates = T.unpack assetsPrefix <> "codex-0.164.0/codex-0.164.0-crates.tar.xz"
        v8 = T.unpack assetsPrefix <> "rusty-v8-150.5.0/rusty-v8.tar.xz"
    TIO.writeFile (tmp </> "staged" </> "codex-0.164.0-crates.tar.xz") "crates"
    TIO.writeFile (tmp </> "staged" </> "rusty-v8.tar.xz") "v8"
    forM_ [(crates, "crates"), (v8, "v8")] $ \(uri, bytes) -> do
      (code, _, _) <- shim [uri, distdir, "codex-download"]
      assertEq "Codex assets served" ExitSuccess code
      assertEq "Codex asset bytes" bytes =<< TIO.readFile (distdir </> "codex-download")
    removeFile (tmp </> "staged" </> "rusty-v8.tar.xz")
    removeFile (tmp </> "staged" </> "codex-0.164.0-crates.tar.xz")
    removeFile (tmp </> "staged" </> "hk-2.13.0-crates.tar.xz")
    (c6, _, err6) <- shim [v8, distdir, "empty", "resume"]
    assertEq "empty staging fails" (ExitFailure 1) c6
    assertEq "names secondary URL" ("mndz: unstaged assets URL " <> v8 <> "\n") err6
    assertEq "empty staging never resumes" False =<< doesFileExist (distdir </> "empty")
    TIO.writeFile (tmp </> "fetch") "sh -c 'exit 23'"
    (c7, _, _) <- shim [dependency, distdir, "failed"]
    assertEq "stock failure exit propagated" (ExitFailure 23) c7

-- | Portage reads @make.conf@ with shell quoting; the variables must hold
-- the shim with Portage's own placeholders.
testShimMakeConf :: IO ()
testShimMakeConf = do
  (code, out, _) <-
    readProcessWithExitCode
      "bash"
      ["-c", T.unpack (T.unlines (fetchMakeConfLines fetchShimPaths)) <> "printf '%s\\n' \"$FETCHCOMMAND\" \"$RESUMECOMMAND\""]
      ""
  assertEq "parses" ExitSuccess code
  assertEq
    "values"
    [ "/usr/local/libexec/mndz-fetch \"${URI}\" \"${DISTDIR}\" \"${FILE}\"",
      "/usr/local/libexec/mndz-fetch \"${URI}\" \"${DISTDIR}\" \"${FILE}\" resume"
    ]
    (lines out)

isSub :: (Eq a) => [a] -> [a] -> Bool
isSub needle hay = any (needle `isPrefixOf`) (tailsOf hay)
  where
    tailsOf [] = [[]]
    tailsOf xs@(_ : rest) = xs : tailsOf rest

testRemovalHurried :: IO ()
testRemovalHurried = do
  sd <- newShutdown
  setHurry sd
  fake <- newFake (const Nothing)
  r <- withSmokeContainer noopMetrics noRoots (runFake fake) cfg {sccTeardown = plainTeardown {runTeardown = guardTeardown sd}} crushTilde (\_ -> pure ())
  assertEq "ok" (Right ()) r
  calls <- dockerCalls fake
  assertTrue "no rm" (["rm", "-f", smokeContainerName cfg crushTilde] `notElem` calls)

testRemovedAlways :: IO ()
testRemovedAlways = do
  let name = smokeContainerName cfg crushTilde
      rmCall = ["rm", "-f", name]
  fake <- newFake (const Nothing)
  r1 <- withSmokeContainer noopMetrics noRoots (runFake fake) cfg crushTilde (\_ -> pure ())
  assertEq "ok" (Right ()) r1
  c1 <- dockerCalls fake
  assertEq "removed after success" rmCall (last c1)
  fake2 <- newFake (const Nothing)
  r2 <- try @ErrorCall (withSmokeContainer noopMetrics noRoots (runFake fake2) cfg crushTilde (\_ -> throwIO (ErrorCall "boom")))
  assertTrue "rethrown" (either (const True) (const False) r2)
  c2 <- dockerCalls fake2
  assertTrue "removed after exception" (rmCall `elem` c2)
  fake3 <- newFake $ \case
    ["docker", "start", _] -> Just (failWith 1 "no such image")
    _ -> Nothing
  r3 <- withSmokeContainer noopMetrics noRoots (runFake fake3) cfg crushTilde (\_ -> pure ())
  _ <- assertLeft "start fails" r3
  c3 <- dockerCalls fake3
  assertTrue "removed after start failure" (rmCall `elem` c3)

noRoots :: CgroupRoots
noRoots = CgroupRoots "/nonexistent" "/nonexistent"

configText :: SmokeRun -> [Text] -> FilePath -> Maybe Text
configText run extra path = lookup path (portageConfigFiles run extra [])

testConfigPlain :: IO ()
testConfigPlain = do
  assertEq
    "accepts"
    (Just "*/*::mndz ~amd64\n")
    (configText crushPlain [] "/etc/portage/package.accept_keywords/smoke")
  let revised = nodeRun {srCap = Just (RuntimeCap ["=net-libs/nodejs-26.13.1-r1"] RuntimeNodejs Plain (parseEbuildVersion "26.13.1-r1"))}
  assertEq "revision survives" (Just ">net-libs/nodejs-26.13.1-r1\n") (configText revised [] "/etc/portage/package.mask/smoke")
  assertEq "mask" (Just ">dev-lang/go-1.27.3\n") (configText crushPlain [] "/etc/portage/package.mask/smoke")
  assertEq
    "repos.conf"
    (Just "[mndz]\nlocation = /var/db/repos/mndz\nmasters = gentoo\nauto-sync = no\n")
    (configText crushPlain [] "/etc/portage/repos.conf/mndz.conf")

testConfigTilde :: IO ()
testConfigTilde = do
  assertEq
    "accepts"
    (Just "*/*::mndz ~amd64\n=dev-lang/go-1.27.4 ~amd64\n")
    (configText crushTilde [] "/etc/portage/package.accept_keywords/smoke")
  assertEq "mask" (Just ">dev-lang/go-1.27.4\n") (configText crushTilde [] "/etc/portage/package.mask/smoke")

testConfigCargo :: IO ()
testConfigCargo = do
  let run = mkRun "dev-util" "mise" "2026.11.8" (Just (RuntimeCap ["=dev-lang/rust-bin-1.95.0"] RuntimeRust Plain (parseEbuildVersion "1.95.0"))) Nothing
  assertEq
    "accepts"
    (Just "*/*::mndz ~amd64\n")
    (configText run [] "/etc/portage/package.accept_keywords/smoke")
  assertEq
    "masks"
    (Just ">dev-lang/rust-1.95.0\n>dev-lang/rust-bin-1.95.0\n")
    (configText run [] "/etc/portage/package.mask/smoke")

testConfigBun :: IO ()
testConfigBun = do
  let run = mkRun "dev-util" "opencode" "2.3.0" (Just (RuntimeCap ["=dev-lang/bun-bin-1.4.4"] RuntimeBun Tilde (parseEbuildVersion "1.4.4"))) Nothing
  assertEq
    "accepts"
    (Just "*/*::mndz ~amd64\n")
    (configText run [] "/etc/portage/package.accept_keywords/smoke")
  assertEq "mask" (Just ">dev-lang/bun-bin-1.4.4\n") (configText run [] "/etc/portage/package.mask/smoke")

testConfigUv :: IO ()
testConfigUv = do
  let run = mkRun "dev-util" "codex-as-mcp" "2026.6.29.1" Nothing (Just "3.13")
  assertEq
    "accepts"
    (Just "*/*::mndz ~amd64\n")
    (configText run [] "/etc/portage/package.accept_keywords/smoke")
  assertEq "no mask" Nothing (configText run [] "/etc/portage/package.mask/smoke")

testConfigUnlabeled :: IO ()
testConfigUnlabeled = do
  let run = mkRun "dev-lang" "deno-bin" "2.9.8" Nothing Nothing
  assertEq
    "accepts with a definition extra"
    (Just "*/*::mndz ~amd64\ndev-libs/foo ~amd64\n")
    (configText run ["dev-libs/foo"] "/etc/portage/package.accept_keywords/smoke")
  assertEq "no mask" Nothing (configText run [] "/etc/portage/package.mask/smoke")

testConfigUse :: IO ()
testConfigUse = do
  let run = mkRun "app-office" "deckcraft" "0.18.1" Nothing Nothing
      path = "/etc/portage/package.use/smoke"
  assertEq "no file without lines" Nothing (lookup path (portageConfigFiles run [] []))
  assertEq
    "lines"
    (Just "x11-libs/libxkbcommon X\nmedia-libs/libpulse X\n")
    (lookup path (portageConfigFiles run [] ["x11-libs/libxkbcommon X", "media-libs/libpulse X"]))
  assertTrue
    "setup writes it"
    ("/etc/portage/package.use/smoke" `T.isInfixOf` setupScript 1000 8 CacheOff run [] ["x11-libs/libxkbcommon X"])

testConfigLanguagesOff :: IO ()
testConfigLanguagesOff = do
  let run = mkRun "media-gfx" "photocraft" "0.24.6" (srCap crushTilde) Nothing
      off = run {srLanguages = LanguagesOff}
      useOf r uses = lookup "/etc/portage/package.use/smoke" (portageConfigFiles r [] uses)
      others r uses = filter ((/= "/etc/portage/package.use/smoke") . fst) (portageConfigFiles r [] uses)
      definition = ["x11-libs/libxkbcommon X"]
  assertEq "definition without lines" (Just "media-gfx/photocraft L10N: -*\n") (useOf off [])
  assertEq "after the definition's lines" (Just "x11-libs/libxkbcommon X\nmedia-gfx/photocraft L10N: -*\n") (useOf off definition)
  assertEq "no other file changes" (others run definition) (others off definition)
  forM_ [LanguagesDefault, LanguagesOffInNative, LanguagesOffInExtraNative] $ \languages -> do
    assertEq "no file" Nothing (useOf run {srLanguages = languages} [])
    assertEq "only the definition's lines" (Just "x11-libs/libxkbcommon X\n") (useOf run {srLanguages = languages} definition)
  forM_ [cfg, cfg {sccType = Prefix, sccPrefixToolchain = "tc"}] $ \c -> do
    let script r = T.lines (runSetupScript c defOneCheck r)
        makeConf = filter ("make.conf" `T.isInfixOf`) . script
    assertTrue "make.conf is written" (not (null (makeConf run)))
    assertEq "make.conf is the same" (makeConf run) (makeConf off)
  assertTrue "the setup script turns them off" ("media-gfx/photocraft L10N: -*" `T.isInfixOf` runSetupScript cfg defOneCheck off)
  assertTrue "only there" (not ("L10N" `T.isInfixOf` runSetupScript cfg defOneCheck run))

testLanguagesOffNames :: IO ()
testLanguagesOffNames = do
  let off = crushPlain {srLanguages = LanguagesOff}
      laneless = crushPlain {srCap = Nothing}
  assertEq "container name" "mndz-smoke-r1-dev-util-crush-0.101.0-plain-languages-off" (smokeContainerName cfg off)
  assertEq "log directory" "/logs/dev-util-crush-0.101.0-plain-languages-off-native" (runLogDir "/logs" Native off)
  assertEq "without a lane" "/logs/dev-util-crush-0.101.0-languages-off-native" (runLogDir "/logs" Native laneless {srLanguages = LanguagesOff})
  forM_ [(crushPlain, off), (laneless, laneless {srLanguages = LanguagesOff})] $ \(run, other) -> do
    assertTrue "two containers" (smokeContainerName cfg run /= smokeContainerName cfg other)
    assertTrue "two log directories" (runLogDir "/logs" Native run /= runLogDir "/logs" Native other)

testSetupScript :: IO ()
testSetupScript = do
  let script = setupScript 1000 4 CacheOff crushTilde [] []
  assertTrue "MAKEOPTS uses resolved jobs" ("(jobs=4;" `T.isInfixOf` script)
  assertTrue "FEATURES" ("'FEATURES=\"getbinpkg buildpkg\"'" `T.isInfixOf` script)
  assertTrue "license" ("'ACCEPT_LICENSE=\"*\"'" `T.isInfixOf` script)
  assertTrue "appends make.conf" (">> /etc/portage/make.conf" `T.isInfixOf` script)
  assertTrue "check user" ("useradd --create-home --uid 1000 --user-group smoke" `T.isInfixOf` script)
  assertTrue "no sandbox opt-out" (not ("-sandbox" `T.isInfixOf` script))
  withSystemTempDirectory "om-smoke-makeopts" $ \tmp -> do
    let conf = tmp </> "make.conf"
        inherited = "CHOST=example\nMAKEOPTS=\"-j8 -l9\"\n"
        fragment = T.unlines (filter (T.isPrefixOf "(jobs=") (T.lines script))
        apply path = readProcessWithExitCode "sh" ["-c", T.unpack (T.replace "/etc/portage/make.conf" (T.pack path) fragment)] ""
    TIO.writeFile conf inherited
    permissions <- getPermissions conf
    (first, _, _) <- apply conf
    assertEq "configuration succeeds" ExitSuccess first
    assertEq "preserves permissions" permissions =<< getPermissions conf
    updated <- TIO.readFile conf
    assertTrue "preserves inherited settings" (inherited `T.isPrefixOf` updated)
    assertEq "effective assignment" "MAKEOPTS=\"-j4 -l5\"" (last (T.lines updated))
    (second, _, _) <- apply conf
    assertEq "repeat succeeds" ExitSuccess second
    assertEq "repeat is idempotent" updated =<< TIO.readFile conf
    (failed, _, _) <- apply (tmp </> "missing" </> "make.conf")
    assertTrue "unwritable path fails" (failed /= ExitSuccess)

testProbeFails :: IO ()
testProbeFails = do
  fake <- newFake $ \case
    "docker" : "run" : _ -> Just (failWith 1 "unshare: unshare failed: Operation not permitted")
    _ -> Nothing
  got <- runSandboxProbe (runFake fake) cfg
  err <- assertLeft "probe fails" got
  assertTrue "names the sandbox requirement" ("sandboxes cannot be enforced" `T.isInfixOf` err)
  calls <- dockerCalls fake
  case calls of
    [args] -> do
      assertTrue "same capability" (isSub ["--cap-add", "SYS_ADMIN"] args)
      assertTrue "owner labels" (isSub (sampleLabelFlags "r1") args)
      assertTrue "probes three namespaces" (any ("unshare --pid --fork true" `isInfixOf`) args)
    other -> assertFailure ("expected one probe call, got " <> show other)

testEmergeArgv :: IO ()
testEmergeArgv = do
  let deps = dependenciesArgv (sccOverlayNames cfg) crushTilde
      pkg = packageArgv crushTilde
  assertTrue "usepkg-exclude names" (isSub ["--usepkg-exclude", "dev-util/crush dev-lang/bun-bin"] deps)
  assertTrue "buildpkg-exclude names" (isSub ["--buildpkg-exclude", "dev-util/crush dev-lang/bun-bin"] deps)
  assertTrue "onlydeps" ("--onlydeps" `elem` deps)
  assertTrue "one job" ("--jobs=1" `elem` deps && "--jobs=1" `elem` pkg)
  assertEq "exact atom" "=dev-util/crush-0.101.0::mndz" (last pkg)
  assertTrue "from source" ("--usepkg=n" `elem` pkg && "--buildpkg=n" `elem` pkg)
  withSystemTempDirectory "om-smoke-run" $ \tmp -> do
    (session, seen) <- scriptedSession (const (Just okOutcome))
    r <- runPlain session cfg {sccJobs = 4} (srKey crushTilde) defOneCheck crushTilde tmp (\_ -> pure ())
    assertEq "pass" RunPass r
    reqs <- seen
    case reqs of
      (AsRoot, ProcessRequest {prMode = ExecCmd "sh" ["-s"], prStdin = script}) : _ ->
        assertTrue "privileged setup precedes emerge" ("(jobs=4;" `T.isInfixOf` T.pack script)
      _ -> assertFailure "expected setup as the first container command"
    case [req | (AsRoot, req@ProcessRequest {prMode = ExecCmd "emerge" as}) <- reqs, "--usepkg=n" `elem` as] of
      [req] -> assertEq "empty DISTDIR" (Just [("DISTDIR", smokeDistDir)]) (prEnv req)
      other -> assertFailure ("expected one package step, got " <> show other)

-- | 'performRun' with a fresh trim-check state, result only.
runPlain :: SmokeSession -> SmokeContainerCfg -> PackageKey -> SmokeDef -> SmokeRun -> FilePath -> (Text -> IO ()) -> IO RunResult
runPlain session c key def run dir progress = do
  checks <- newCacheState
  roResult <$> performRun session c checks key def run dir progress

okOutcome :: ProcessResult
okOutcome = ok "ok 0.101.0\n"

defOneCheck :: SmokeDef
defOneCheck = smokeDef (check "version" (step (const (argv ["crush", "--version"])) (exitsWith 0)) []) []

-- | Session fake: records (user, request) and network calls in order.
scriptedSession ::
  ((ExecUser, ProcessRequest) -> Maybe ProcessResult) ->
  IO (SmokeSession, IO [(ExecUser, ProcessRequest)])
scriptedSession respond = do
  seen <- newIORef []
  let exec user req = do
        modifyIORef' seen (++ [(user, req)])
        pure (fromMaybe (ok "") (respond (user, req)))
      session =
        SmokeSession
          { ssRecording = False,
            ssName = "c",
            ssExec = exec,
            ssSetup = exec AsRoot,
            ssNetwork = \_ -> pure (Right ()),
            ssRunning = pure True
          }
  pure (session, readIORef seen)

isEmerge :: ProcessRequest -> Bool
isEmerge req = case prMode req of
  ExecCmd "emerge" as -> "--pretend" `notElem` as
  _ -> False

testSetupPriorityCheck :: IO ()
testSetupPriorityCheck = do
  let low = cfg {sccPriority = EffectivePriority 10 IoIdle}
      script = runSetupScript low defOneCheck crushTilde
  case T.lines script of
    first : _ -> assertTrue "checks run first" ("command -v nice" `T.isInfixOf` first && "command -v ionice" `T.isInfixOf` first)
    [] -> assertFailure "empty setup script"
  assertTrue "no check at the default priority" (not ("command -v" `T.isInfixOf` runSetupScript cfg defOneCheck crushTilde))

testSetupPriorityToolMissing :: IO ()
testSetupPriorityToolMissing =
  withSystemTempDirectory "om-smoke-run" $ \tmp -> do
    let low = cfg {sccPriority = EffectivePriority 0 IoIdle}
    (session, seen) <- scriptedSession $ \(_, req) -> case prMode req of
      ExecCmd "sh" ["-s"]
        | "command -v ionice" `T.isInfixOf` T.pack (prStdin req) ->
            Just (ProcessResult (ExitFailure 1) "" "ionice not found (needed for process priority)\n")
      _ -> Nothing
    r <- runPlain session low (srKey crushTilde) defOneCheck crushTilde tmp (\_ -> pure ())
    case r of
      RunFail FailContainer why file -> do
        assertTrue "names the setup and the tool" ("container setup failed: " `T.isPrefixOf` why && "ionice not found" `T.isInfixOf` why)
        assertEq "log" (tmp </> "setup.log") file
        assertEq "result line" "dev-util/crush-0.101.0 [native]: fail: container" (failLine FailContainer)
      other -> assertFailure ("expected a setup failure, got " <> show other)
    reqs <- seen
    assertEq "no workload" 0 (length (filter (isEmerge . snd) reqs))

-- | The result line of a native run of crush that failed at a stage.
failLine :: FailStage -> Text
failLine stage = resultLine Native (PlannedRun crushTilde {srCap = Nothing}) (Failed (renderFailStage stage) "why" Nothing)

testNotStarted :: IO ()
testNotStarted =
  withSystemTempDirectory "om-smoke-not-started" $ \tmp -> do
    let outcome teardown verb = do
          fake <- newFake $ \case
            "docker" : v : _ | v == verb -> Just (failWith 1 (verb <> " refused by the daemon"))
            _ -> Nothing
          got <- withSmokeContainer noopMetrics noRoots (runFake fake) cfg {sccTeardown = teardown} crushTilde (\_ -> pure ())
          why <- assertLeft verb got
          let dir = tmp </> ("run-" <> verb)
          res <- roResult <$> runNotStarted dir why
          case res of
            RunFail stage reason file -> do
              assertEq "result line" "dev-util/crush-0.101.0 [native]: fail: container" (failLine stage)
              assertEq "log" (dir </> "container.log") file
              assertEq "the log has the reason" reason =<< TIO.readFile file
              calls <- dockerCalls fake
              pure (reason, length [() | "exec" : _ <- calls], map (take 1) calls)
            other -> assertFailure ("expected a container failure, got " <> show other)
    forM_ [("create", "could not create smoke container: "), ("start", "could not start smoke container: "), ("inspect", "could not start smoke container: ")] $ \(verb, prefix) -> do
      (reason, execs, _) <- outcome plainTeardown verb
      assertTrue ("names the failed " <> verb) (prefix `T.isPrefixOf` reason && T.pack (verb <> " refused by the daemon") `T.isInfixOf` reason)
      assertEq "nothing ran in it" 0 execs
    (reason, _, calls) <- outcome plainTeardown {admissionError = pure (Just "the removal of smoke container old could not be confirmed")} "none"
    assertEq "refused start" "container not started: the removal of smoke container old could not be confirmed" reason
    assertEq "no container was created" [] calls

-- | Docker as another program leaves it when it removes the container while
-- the first command matching the predicate runs.
runStopping :: Fake -> ([String] -> Bool) -> IO (ProcessRequest -> IO ProcessResult)
runStopping fake hits = do
  stopped <- newIORef False
  pure $ \req -> do
    let args = case prMode req of
          ExecCmd c as -> c : as
          ShellCmd s -> ["sh", "-c", s]
    when (hits args) (modifyIORef' stopped (const True))
    result <- runFake fake req
    gone <- readIORef stopped
    pure $ case args of
      "docker" : verb : _
        | gone && verb == "inspect" -> failWith 1 "Error: No such object"
        | gone && verb `elem` ["exec", "network"] -> failWith 137 "container is not running"
      _ -> result

testStoppedDuring :: IO ()
testStoppedDuring =
  withSystemTempDirectory "om-smoke-stopped" $ \tmp -> do
    let emerge flag args = all (`elem` args) ["docker", "exec", "emerge", flag] && "--pretend" `notElem` args
        cases =
          [ ("setup", "setup.log", \args -> drop (length args - 2) args == ["sh", "-s"]),
            ("dependencies", "dependencies.log", emerge "--onlydeps"),
            ("build", "build.log", emerge "--usepkg=n"),
            ("check network", "network.log", \args -> take 3 args == ["docker", "network", "disconnect"]),
            ("check version", "check-version.log", \args -> drop (length args - 2) args == ["crush", "--version"])
          ]
    forM_ cases $ \(step', logName, hits) -> do
      fake <- newFake (const Nothing)
      run <- runStopping fake hits
      let dir = tmp </> map (\c -> if c == ' ' then '-' else c) step'
      got <-
        withSmokeContainer noopMetrics noRoots run cfg crushTilde $ \session ->
          runPlain session cfg (srKey crushTilde) defOneCheck crushTilde dir (\_ -> pure ())
      case got of
        Right (RunFail FailContainer why file) -> do
          assertTrue (step' <> " is named: " <> T.unpack why) (("container stopped during " <> T.pack step' <> ": ") `T.isPrefixOf` why)
          assertTrue ("the step's own diagnostic: " <> T.unpack why) ("container is not running" `T.isInfixOf` why)
          assertEq "the step's own log" (dir </> logName) file
          assertTrue "the log exists" =<< doesFileExist file
        other -> assertFailure ("expected a container failure during " <> step' <> ", got " <> show other)
      calls <- dockerCalls fake
      assertEq "one container" 1 (length [() | "create" : _ <- calls])
    -- The same failures in a container that still runs keep their stage.
    fake <- newFake $ \args -> if emerge "--usepkg=n" args then Just (failWith 1 "ERROR: compile phase") else Nothing
    got <-
      withSmokeContainer noopMetrics noRoots (runFake fake) cfg crushTilde $ \session ->
        runPlain session cfg (srKey crushTilde) defOneCheck crushTilde (tmp </> "healthy") (\_ -> pure ())
    case got of
      Right (RunFail FailBuild why _) -> assertTrue "the build's own reason" (not ("container" `T.isInfixOf` why))
      other -> assertFailure ("expected a build failure, got " <> show other)

testDepsFailure :: IO ()
testDepsFailure =
  withSystemTempDirectory "om-smoke-run" $ \tmp -> do
    (session, seen) <- scriptedSession $ \(_, req) -> case prMode req of
      ExecCmd "emerge" as | "--onlydeps" `elem` as -> Just (ProcessResult (ExitFailure 1) "emerge: there are no ebuilds to satisfy foo\n" "")
      _ -> Nothing
    r <- runPlain session cfg (srKey crushTilde) defOneCheck crushTilde tmp (\_ -> pure ())
    case r of
      RunFail FailDependencies _ file -> do
        assertEq "log file" (tmp </> "dependencies.log") file
        body <- TIO.readFile file
        assertTrue "portage output logged" ("no ebuilds to satisfy" `T.isInfixOf` body)
      other -> assertFailure ("expected dependencies failure, got " <> show other)
    reqs <- seen
    assertEq "only the dependencies emerge" 1 (length (filter (isEmerge . snd) reqs))
    assertTrue "no check command" (null [() | (AsCheckUser, _) <- reqs])

testBuildFailure :: IO ()
testBuildFailure =
  withSystemTempDirectory "om-smoke-run" $ \tmp -> do
    (session, seen) <- scriptedSession $ \(_, req) -> case prMode req of
      ExecCmd "emerge" as | "--usepkg=n" `elem` as -> Just (ProcessResult (ExitFailure 1) "" "!!! Fetch failed for crush-0.101.0.tar.gz\n")
      _ -> Nothing
    r <- runPlain session cfg (srKey crushTilde) defOneCheck crushTilde tmp (\_ -> pure ())
    case r of
      RunFail FailBuild why file -> do
        assertEq "log" (tmp </> "build.log") file
        assertTrue "reason carries the tail" ("Fetch failed" `T.isInfixOf` why)
      other -> assertFailure ("expected build failure, got " <> show other)
    reqs <- seen
    assertTrue "no check command" (null [() | (AsCheckUser, _) <- reqs])

testBuildDiskFailure :: IO ()
testBuildDiskFailure =
  withSystemTempDirectory "om-smoke-disk-failure" $ \tmp -> do
    (session, _) <- scriptedSession $ \(_, req) -> case prMode req of
      ExecCmd "emerge" as
        | "--usepkg=n" `elem` as ->
            Just (ProcessResult (ExitFailure 1) "" ("No space left on device\n" <> concat (replicate 20 "build cleanup\n")))
      _ -> Nothing
    result <- runPlain session cfg (srKey crushTilde) defOneCheck crushTilde tmp (\_ -> pure ())
    case result of
      RunFail FailBuild why file -> do
        assertTrue "storage exhaustion is named" ("no space left on device" `T.isInfixOf` why)
        assertEq "attributed to build log" (tmp </> "build.log") file
      other -> assertFailure ("expected a build failure, got " <> show other)

testErrorNote :: IO ()
testErrorNote =
  withSystemTempDirectory "om-smoke-run" $ \tmp -> do
    (session, _) <- scriptedSession $ \(_, req) -> case prMode req of
      ExecCmd "emerge" as
        | "--usepkg=n" `elem` as ->
            Just
              ( ProcessResult
                  (ExitFailure 1)
                  ">>> Compiling source\n"
                  " \ESC[31;01m*\ESC[0m ERROR: media-fonts/craft-fonts-0.0.1::mndz failed (compile phase):\n \ESC[31;01m*\ESC[0m   intentional smoke failure\n *\n * noise after\n"
              )
      _ -> Nothing
    r <- runPlain session cfg (srKey crushTilde) defOneCheck crushTilde tmp (\_ -> pure ())
    case r of
      RunFail FailBuild why _ ->
        assertEq
          "portage error"
          "exit 1: * ERROR: media-fonts/craft-fonts-0.0.1::mndz failed (compile phase): | *   intentional smoke failure"
          why
      other -> assertFailure ("expected build failure, got " <> show other)

failureFixture :: FilePath -> IO Text
failureFixture name = TIO.readFile ("test" </> "fixtures" </> "smoke-failures" </> name <> ".txt")

testDependencyDiagnostics :: IO ()
testDependencyDiagnostics =
  withSystemTempDirectory "om-smoke-diagnostics" $ \tmp -> do
    fetch <- failureFixture "codex-acp-fetch"
    glib <- failureFixture "codex-v8-glib"
    let asset = "https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/codex-0.163.0/codex-0.163.0-crates.tar.xz"
        stock = T.replace ("mndz: unstaged assets URL " <> asset) "ERROR 503: Service Unavailable." fetch
    forM_
      [ (fetch, ["mndz: unstaged assets URL " <> asset]),
        (stock, ["Couldn't download", asset]),
        (glib, ["failed (compile phase)", "cargo build failed", "glib-2.0"])
      ]
      $ \(body, excerpts) -> do
        (session, _) <- scriptedSession $ \(_, req) -> case prMode req of
          ExecCmd "emerge" as | "--onlydeps" `elem` as -> Just (ProcessResult (ExitFailure 1) (T.unpack body) "")
          _ -> Nothing
        r <- runPlain session cfg (srKey crushTilde) defOneCheck crushTilde tmp (\_ -> pure ())
        case r of
          RunFail FailDependencies why file -> do
            forM_ excerpts $ \excerpt -> assertTrue (T.unpack why) (excerpt `T.isInfixOf` why)
            assertTrue "earlier mirror and loopback omitted" (not (any (`T.isInfixOf` why) ["404", "loopback", "distfiles.gentoo.org"]))
            assertEq "dependencies log" (tmp </> "dependencies.log") file
            assertEq "full output" body =<< TIO.readFile file
          other -> assertFailure ("expected dependencies failure, got " <> show other)

testCheckDiagnostics :: IO ()
testCheckDiagnostics =
  withSystemTempDirectory "om-check-diagnostics" $ \tmp ->
    forM_
      [ ("version", "autolith-version", ExitFailure 1, ["/usr/share/autolith/VERSION", "does not exist", "expected 0"]),
        ("registry", "autolith-registry", ExitFailure 1, ["SEARCH-WORKER-FILE-COUNT is undefined", "expected 0"]),
        ("registry", "autolith-registry", ExitFailure 124, ["stopped after 60 seconds"])
      ]
      $ \(name, fixture, code, excerpts) -> do
        body <- failureFixture fixture
        let cmd = "autolith " <> name <> " " <> T.replicate 500 "x"
            def = smokeDef (check name (step (const (shell cmd)) (exitsWith 0)) []) []
        (session, _) <- scriptedSession $ \(user, _) ->
          if user == AsCheckUser then Just (ProcessResult code "" (T.unpack body)) else Nothing
        r <- runPlain session cfg (srKey crushTilde) def crushTilde tmp (\_ -> pure ())
        case r of
          RunFail (FailCheck names) why file -> do
            assertEq "failed check" [name] names
            forM_ excerpts $ \excerpt -> assertTrue (T.unpack why) (excerpt `T.isInfixOf` why)
            assertTrue "bounded failure reason" (T.length why < 340 && not ("Backtrace" `T.isInfixOf` why))
            assertEq "check log" (tmp </> ("check-" <> T.unpack name <> ".log")) file
            logBody <- TIO.readFile file
            assertTrue "full command and output logged" (cmd `T.isInfixOf` logBody && body `T.isInfixOf` logBody)
          other -> assertFailure ("expected check failure, got " <> show other)

testNetworkOrder :: IO ()
testNetworkOrder =
  withSystemTempDirectory "om-smoke-run" $ \tmp -> do
    fake <- newFake (const Nothing)
    let def =
          smokeDef
            (check "offline" (step (const (argv ["tool", "--version"])) (exitsWith 0)) [])
            [networked (check "online" (step (const (argv ["tool", "fetch"])) (exitsWith 0)) [])]
    r <-
      withSmokeContainer noopMetrics noRoots (runFake fake) cfg crushTilde $ \session ->
        runPlain session cfg (srKey crushTilde) def crushTilde tmp (\_ -> pure ())
    assertEq "pass" (Right RunPass) r
    calls <- dockerCalls fake
    let name = smokeContainerName cfg crushTilde
        interesting =
          [ describe c
          | c <- calls,
            take 1 c == ["network"] || (take 1 c == ["exec"] && "--pretend" `notElem` c && ("emerge" `elem` c || "tool" `elem` c))
          ]
        describe c
          | take 1 c == ["network"] = unwords (take 2 c ++ drop 3 c)
          | "emerge" `elem` c = if "--onlydeps" `elem` c then "emerge deps" else "emerge package"
          | "fetch" `elem` c = "check online"
          | otherwise = "check offline"
    assertEq
      "order"
      [ "emerge deps",
        "emerge package",
        "network disconnect " <> name,
        "check offline",
        "network connect " <> name,
        "check online",
        "network disconnect " <> name
      ]
      interesting

testCheckExec :: IO ()
testCheckExec =
  withSystemTempDirectory "om-smoke-run" $ \tmp -> do
    (session, seen) <- scriptedSession $ \(user, req) -> case (user, prMode req) of
      (AsCheckUser, ExecCmd "timeout" as) | "help" `elem` as -> Just (ProcessResult (ExitFailure 2) "" "unknown flag\n")
      _ -> Nothing
    let def =
          smokeDef
            (check "version" (step (const (argv ["crush", "--version"])) (exitsWith 0)) [])
            [check "help" (step (const (argv ["crush", "help"])) (exitsWith 0)) []]
    r <- runPlain session cfg (srKey crushTilde) def crushTilde tmp (\_ -> pure ())
    case r of
      RunFail (FailCheck names) _ file -> do
        assertEq "only help failed" ["help"] names
        assertEq "log" (tmp </> "check-help.log") file
      other -> assertFailure ("expected check failure, got " <> show other)
    reqs <- seen
    case [as | (AsCheckUser, ProcessRequest {prMode = ExecCmd "timeout" as}) <- reqs] of
      (first : _) -> assertEq "timeout wrapper" ["--kill-after=5", "60", "sh", "-c", ". /etc/profile && exec \"$@\"", "sh", "crush", "--version"] first
      [] -> assertFailure "no check command ran"
    assertTrue "checks are not root" (null [() | (AsRoot, ProcessRequest {prMode = ExecCmd "timeout" _}) <- reqs])

groupsDef :: SmokeDef
groupsDef = defOneCheck {sdCheckGroups = ["witen-warden"]}

testCheckGroups :: IO ()
testCheckGroups =
  withSystemTempDirectory "om-smoke-run" $ \tmp -> do
    (session, seen) <- scriptedSession (const Nothing)
    r <- runPlain session cfg (srKey crushTilde) groupsDef crushTilde tmp (\_ -> pure ())
    assertEq "pass" RunPass r
    reqs <- seen
    let order =
          [ label
          | (user, req) <- reqs,
            Just label <- [describe user (prMode req)]
          ]
        describe user = \case
          ExecCmd "emerge" as | "--usepkg=n" `elem` as -> Just "build"
          ExecCmd "usermod" as -> Just (show user <> " usermod " <> unwords as)
          ExecCmd "timeout" _ -> Just "check"
          _ -> Nothing
    assertEq "order" ["build", "AsRoot usermod --append --groups witen-warden smoke", "check"] order

testCheckGroupsFail :: IO ()
testCheckGroupsFail =
  withSystemTempDirectory "om-smoke-run" $ \tmp -> do
    (session, seen) <- scriptedSession $ \(_, req) -> case prMode req of
      ExecCmd "usermod" _ -> Just (ProcessResult (ExitFailure 6) "" "usermod: group 'witen-warden' does not exist\n")
      _ -> Nothing
    r <- runPlain session cfg (srKey crushTilde) groupsDef crushTilde tmp (\_ -> pure ())
    case r of
      RunFail (FailCheck ["groups"]) why file -> do
        assertEq "log" (tmp </> "groups.log") file
        assertTrue "reason" ("does not exist" `T.isInfixOf` why)
      other -> assertFailure ("expected groups failure, got " <> show other)
    reqs <- seen
    assertTrue "no check command" (null [() | (AsCheckUser, _) <- reqs])

------------------------------------------------------------------------
-- Compile cache

gib :: Integer
gib = 1024 * 1024 * 1024

cacheCfg :: SmokeContainerCfg
cacheCfg = cfg {sccCache = CacheOn gib}

testCreateArgsCache :: IO ()
testCreateArgsCache = do
  let on = smokeCreateArgs cacheCfg crushTilde
      off = smokeCreateArgs cfg crushTilde
  let mounts = filter (isInfixOf "mndz-smoke-compile-cache")
      mount target part = "type=volume,src=mndz-smoke-compile-cache,dst=" <> target <> ",volume-subpath=dev-util/crush/" <> part
      private = mount "/var/cache/mndz-compile"
      meta = mount "/root/mndz-compile-meta" "meta"
  assertEq "native cache, parent first" [private "native", meta, mount "/var/cache/mndz-compile/go" "shared/go", mount "/var/cache/mndz-compile/sccache" "shared/sccache"] (mounts on)
  assertEq "prefix cache" [private "prefix", meta, mount "/root/mndz-compile-shared" "shared"] (mounts (smokeCreateArgs prefixCfg {sccCache = CacheOn gib} crushTilde))
  assertEq "off has no cache mount" [] (mounts (off <> smokeCreateArgs prefixCfg crushTilde))
  assertTrue "metadata isolated from build writes" (not (T.isInfixOf "/root/mndz-compile-meta" (portageBashrc nativeCacheLayout)) && T.isPrefixOf "d=/root/mndz-compile-meta\n" cacheStartScript)
  assertEq "still one capability" 1 (length (filter (== "--cap-add") on))
  assertTrue "still SYS_ADMIN" (isSub ["--cap-add", "SYS_ADMIN"] on)
  assertTrue "still no seccomp option" (not (any ("seccomp" `isInfixOf`) on))
  assertTrue "still no privileged" ("--privileged" `notElem` on)

testCacheRetry :: IO ()
testCacheRetry = forM_ [True, False] $ \succeed -> do
  fake <- newFake (const Nothing)
  let missing = "mounting volume-subpath dev-util/crush/meta: no such file or directory"
      runner req = do
        previous <- dockerCalls fake
        result <- runFake fake req
        case prMode req of
          ExecCmd "docker" ("create" : _) | null previous || not succeed -> pure (failWith 125 missing)
          _ -> pure result
  outcome <- withSmokeContainer noopMetrics noRoots runner cacheCfg crushTilde (const (pure ()))
  assertEq "create result" (if succeed then Right () else Left ("could not create smoke container: " <> T.pack missing)) outcome
  calls <- dockerCalls fake
  assertEq "exactly one retry" 2 (length [() | ("create" : _) <- calls])
  case [last args | ("run" : args) <- calls] of
    [repair] -> assertTrue "only repair this package" ("dev-util/crush/meta/.prepared" `isInfixOf` repair && not ("rm -rf" `isInfixOf` repair))
    _ -> assertFailure "expected one repair"

testPrefixReports :: IO ()
testPrefixReports = withSystemTempDirectory "om-prefix-sharing" $ \tmp ->
  forM_ [True, False] $ \shared -> do
    warnings <- newIORef []
    state <- newCacheStateWithWarning (\line -> modifyIORef' warnings (<> [line]))
    let marker = if shared then "mndz-cache-shared\n" else "mndz-cache-private mount denied\n"
    (session, seen) <- scriptedSession $ \(_, req) -> case prMode req of
      ExecCmd "sh" ["-s"] -> Just (ok marker)
      _ -> Nothing
    forM_ [crushPlain, crushTilde, crushPlain] $ \run -> do
      outcome <- performRun session prefixCfg {sccCache = CacheOn gib} state (srKey run) defOneCheck run tmp (const (pure ()))
      assertEq "build unchanged" RunPass (roResult outcome)
      assertEq "reported store" (Just shared) (crShared <$> roCache outcome)
    scripts <- seen
    assertEq "skip binds after failure" (if shared then 3 else 1) (length [() | (_, req) <- scripts, "X-mount.idmap" `isInfixOf` prStdin req])
    assertEq "warn once" ["prefix runs use private Go and Rust results: mount denied" | not shared] =<< readIORef warnings

testCacheSetupPlain :: IO ()
testCacheSetupPlain = do
  let script = setupScript 1000 8 (CacheOn gib) crushPlain [] []
  mapM_
    (\needle -> assertTrue ("setup has " <> T.unpack needle) (needle `T.isInfixOf` script))
    [ "'FEATURES=\"getbinpkg buildpkg ccache\"'",
      "'CCACHE_DIR=\"/var/cache/mndz-compile/ccache\"'",
      "'CCACHE_CONFIGPATH=\"/etc/mndz-ccache.conf\"'",
      "'CCACHE_MAXSIZE=\"1048576Ki\"'",
      "'CCACHE_STATSLOG=\"/var/tmp/mndz-ccache-stats.log\"'",
      "'MNDZ_SMOKE_LANE=\"plain\"'",
      "'MNDZ_SCCACHE_SIZE=\"1024M\"'",
      "> '/etc/mndz-ccache.conf'",
      "max_size = 1048576Ki",
      "> '/etc/portage/bashrc'",
      "> /var/tmp/mndz-go-entries-before",
      "install -m 0664 -o root -g portage /dev/null /var/tmp/mndz-ccache-stats.log",
      "install -d -m 2775 -o root -g portage /var/tmp/mndz-confcache-used",
      "install -d -m 2775 -o root -g portage /var/tmp/mndz-sccache-stats"
    ]
  assertTrue "no CCACHE_SIZE (Portage would rewrite the config)" (not ("CCACHE_SIZE" `T.isInfixOf` T.replace "MNDZ_SCCACHE_SIZE" "" script))
  mapM_
    (\needle -> assertTrue ("bashrc has " <> T.unpack needle) (needle `T.isInfixOf` portageBashrc nativeCacheLayout))
    [ "pre_src_compile() { mndz_cache_hook; mndz_sccache_hook; }",
      "post_src_compile() { mndz_sccache_stats; }",
      "pre_src_test() { mndz_cache_hook; }",
      "pre_src_install() { mndz_cache_hook; mndz_sccache_hook; }",
      "post_src_install() { mndz_sccache_stats; }",
      "export GOCACHE=${root}/go",
      "export GOFLAGS=\"${GOFLAGS} -trimpath\"",
      "trim.txt",
      "export ZIG_GLOBAL_CACHE_DIR=${root}/zig",
      "--cache-file=${T}/mndz-confcache/\\${ABI:-default}",
      "ac_cv_env_|ac_cv_lib_|ac_cv_path_install"
    ]
  assertTrue "no top-level conditionals: every if is inside a function" (not (any ("if " `T.isPrefixOf`) (T.lines (portageBashrc nativeCacheLayout))))

testCacheSetupLanes :: IO ()
testCacheSetupLanes = do
  assertTrue "tilde" ("'MNDZ_SMOKE_LANE=\"tilde\"'" `T.isInfixOf` setupScript 1000 8 (CacheOn gib) crushTilde [] [])
  let unlabeled = mkRun "dev-lang" "deno-bin" "2.9.8" Nothing Nothing
  assertTrue "unlabeled" ("'MNDZ_SMOKE_LANE=\"none\"'" `T.isInfixOf` setupScript 1000 8 (CacheOn gib) unlabeled [] [])

testCacheSetupOff :: IO ()
testCacheSetupOff = do
  let script = setupScript 1000 8 CacheOff crushPlain [] []
  assertTrue "no ccache feature" ("'FEATURES=\"getbinpkg buildpkg\"'" `T.isInfixOf` script)
  mapM_
    (\needle -> assertTrue ("off has no " <> T.unpack needle) (not (needle `T.isInfixOf` script)))
    ["ccache", "CCACHE", "bashrc", "mndz-compile", "MNDZ_SMOKE_LANE", "SCCACHE", "RUSTC_WRAPPER"]

-- | A session whose container has @go1.27.3@ and whose trim check prints
-- @verdict@; build steps succeed.
goSession :: Text -> IO (SmokeSession, IO [(ExecUser, ProcessRequest)])
goSession verdict = scriptedSession $ \(_, req) -> case prMode req of
  ExecCmd "sh" ["-c", s] | "go env GOVERSION" `isInfixOf` s -> Just (ok "go1.27.3\n")
  ExecCmd "sh" ["-s"] | prStdin req == T.unpack goTrimCheckScript -> Just (ok (T.unpack verdict <> "\n"))
  _ -> Nothing

trimChecks :: [(ExecUser, ProcessRequest)] -> Int
trimChecks reqs = length [() | (AsRoot, req) <- reqs, prStdin req == T.unpack goTrimCheckScript]

testTrimCheckOnce :: IO ()
testTrimCheckOnce =
  withSystemTempDirectory "om-smoke-trim" $ \tmp -> do
    (session, seen) <- goSession "ok"
    checks <- newCacheState
    o1 <- performRun session cacheCfg checks (srKey crushPlain) defOneCheck crushPlain (tmp </> "plain") (\_ -> pure ())
    o2 <- performRun session cacheCfg checks (srKey crushTilde) defOneCheck crushTilde (tmp </> "tilde") (\_ -> pure ())
    reqs <- seen
    assertEq "one check for two runs with the same Go" 1 (trimChecks reqs)
    assertEq "first run reports it" (Just (Just ("go1.27.3", TrimOk))) (crTrimCheck <$> roCache o1)
    assertEq "second run does not" (Just Nothing) (crTrimCheck <$> roCache o2)
    case [req | (AsRoot, req) <- reqs, prStdin req == T.unpack goTrimCheckScript] of
      [req] -> assertEq "runs in /var/tmp" (Just [("TMPDIR", "/var/tmp")]) (prEnv req)
      _ -> assertFailure "expected one trim check"
    let order = [label | (_, req) <- reqs, Just label <- [describe req]]
        describe :: ProcessRequest -> Maybe String
        describe req = case prMode req of
          ExecCmd "emerge" as | "--onlydeps" `elem` as -> Just "deps"
          ExecCmd "emerge" as | "--usepkg=n" `elem` as -> Just "build"
          ExecCmd "sh" ["-s"] | prStdin req == T.unpack goTrimCheckScript -> Just "trim"
          _ -> Nothing
    assertEq "after the dependencies step, before the package step" ["deps", "trim", "build", "deps", "build"] order

testTrimCheckFail :: IO ()
testTrimCheckFail =
  withSystemTempDirectory "om-smoke-trim" $ \tmp -> do
    (session, _) <- goSession "fail"
    checks <- newCacheState
    o <- performRun session cacheCfg checks (srKey crushPlain) defOneCheck crushPlain tmp (\_ -> pure ())
    assertEq "run still passes" RunPass (roResult o)
    assertEq "failure reported" (Just (Just ("go1.27.3", TrimFail))) (crTrimCheck <$> roCache o)
    body <- TIO.readFile (tmp </> "go-trim-check.log")
    assertEq "check log" "fail\n" body

testTrimCheckNoGo :: IO ()
testTrimCheckNoGo =
  withSystemTempDirectory "om-smoke-trim" $ \tmp -> do
    (session, seen) <- scriptedSession (const Nothing)
    checks <- newCacheState
    o <- performRun session cacheCfg checks (srKey crushPlain) defOneCheck crushPlain tmp (\_ -> pure ())
    reqs <- seen
    assertEq "no check" 0 (trimChecks reqs)
    assertEq "nothing reported" (Just Nothing) (crTrimCheck <$> roCache o)

configureFailure :: ProcessResult
configureFailure =
  ProcessResult
    (ExitFailure 1)
    ""
    " * ERROR: dev-libs/foo-1.0::gentoo failed (configure phase):\n *   econf failed\n"

testConfigureNote :: IO ()
testConfigureNote =
  withSystemTempDirectory "om-smoke-conf" $ \tmp -> do
    let failingDeps markers = scriptedSession $ \(_, req) -> case prMode req of
          ExecCmd "emerge" as | "--onlydeps" `elem` as -> Just configureFailure
          ExecCmd "sh" ["-c", s] | "mndz-confcache-used" `isInfixOf` s -> Just (ok markers)
          _ -> Nothing
    (session, _) <- failingDeps "dev-libs_foo\n"
    checks <- newCacheState
    o <- performRun session {ssSetup = const (pure (ok "mndz-cache-recreated 1\n"))} cacheCfg checks (srKey crushPlain) defOneCheck crushPlain (tmp </> "a") (\_ -> pure ())
    case roResult o of
      RunFail FailDependencies why _ -> do
        assertEq "re-creation survives failure" (Just True) (crRecreated <$> roCache o)
        assertTrue "names the configure cache" (configureCacheNote `T.isInfixOf` why)
        assertTrue "names --no-compile-cache" ("--no-compile-cache" `T.isInfixOf` why)
      other -> assertFailure ("expected a dependencies failure, got " <> show other)
    (noMarker, _) <- failingDeps ""
    o2 <- performRun noMarker cacheCfg checks (srKey crushPlain) defOneCheck crushPlain (tmp </> "b") (\_ -> pure ())
    case roResult o2 of
      RunFail FailDependencies why _ -> assertTrue "no note without a marker" (not (configureCacheNote `T.isInfixOf` why))
      other -> assertFailure ("expected a dependencies failure, got " <> show other)
    (off, _) <- failingDeps "dev-libs_foo\n"
    o3 <- performRun off cfg checks (srKey crushPlain) defOneCheck crushPlain (tmp </> "c") (\_ -> pure ())
    case roResult o3 of
      RunFail FailDependencies why _ -> assertTrue "no note with the cache off" (not (configureCacheNote `T.isInfixOf` why))
      other -> assertFailure ("expected a dependencies failure, got " <> show other)

testReportCollected :: IO ()
testReportCollected =
  withSystemTempDirectory "om-smoke-report" $ \tmp -> do
    let respond (_, req) = case prMode req of
          ExecCmd "sh" ["-c", s]
            | s == T.unpack (reportScript True) -> Just (ok "cache-bytes 4294967297\n")
            | s == T.unpack (reportScript False) ->
                Just (ok "ccache direct_cache_hit\t5\nccache preprocessed_cache_hit\t1\nccache cache_miss\t2\ngo-before 10\ngo-after 14\n")
          _ -> Nothing
    (session, _) <- scriptedSession respond
    checks <- newCacheState
    on <- performRun session cacheCfg checks (srKey crushPlain) defOneCheck crushPlain (tmp </> "on") (\_ -> pure ())
    assertEq "report" (Just (CacheReport 6 2 0 0 Map.empty 4 Nothing Nothing False True)) (roCache on)
    recorded <- performRun session {ssRecording = True} cacheCfg checks (srKey crushTilde) defOneCheck crushTilde (tmp </> "recorded") (\_ -> pure ())
    assertEq "size when recording" (Just 4294967297) (roCache recorded >>= crCacheBytes)
    forM_ [Native, Prefix] $ \ty -> do
      assertTrue "use is the final setup operation" (cacheStartScript `T.isSuffixOf` runSetupScript cacheCfg {sccType = ty} defOneCheck crushPlain)
      assertTrue "disabled skips use" (not (".removed" `T.isInfixOf` runSetupScript cfg {sccType = ty} defOneCheck crushPlain))
    (offSession, offSeen) <- scriptedSession respond
    off <- performRun offSession cfg checks (srKey crushPlain) defOneCheck crushPlain (tmp </> "off") (\_ -> pure ())
    assertEq "no report with the cache off" Nothing (roCache off)
    reqs <- offSeen
    assertTrue "no statistics collected" (null [() | (_, ProcessRequest {prMode = ExecCmd "sh" ["-c", s]}) <- reqs, s == T.unpack (reportScript False)])
    assertTrue "no go version probe" (null [() | (_, ProcessRequest {prMode = ExecCmd "sh" ["-c", s]}) <- reqs, "GOVERSION" `isInfixOf` s])

------------------------------------------------------------------------
-- Prefix runs

prefixCfg :: SmokeContainerCfg
prefixCfg = cfg {sccType = Prefix, sccImage = "mndz-overlay-manager/smoke-prefix:local", sccPrefixToolchain = "glibc-2.43-gcc16"}

testPrefixCreateArgs :: IO ()
testPrefixCreateArgs = do
  let args = smokeCreateArgs prefixCfg crushTilde
      native = smokeCreateArgs cfg crushTilde
  assertTrue "prefix image" ("mndz-overlay-manager/smoke-prefix:local" `elem` args)
  assertTrue "name carries the type" (any ("-prefix" `isSuffixOf`) [a | (n, a) <- zip args (drop 1 args), n == "--name"])
  assertTrue "only SYS_ADMIN" (isSub ["--cap-add", "SYS_ADMIN"] args && "--privileged" `notElem` args)
  assertTrue "no seccomp option" (not (any ("seccomp" `isInfixOf`) args))
  assertTrue "prefix binpkgs volume" (isSub ["--mount", "type=volume,src=mndz-smoke-prefix-binpkgs,dst=/var/cache/mndz-prefix-binpkgs"] args)
  assertTrue "no native binpkgs volume" (not (any ("src=mndz-smoke-binpkgs," `isInfixOf`) args))
  assertTrue "shared distfiles" (isSub ["--mount", "type=volume,src=mndz-smoke-distfiles,dst=/var/cache/distfiles"] args)
  assertTrue "tree at the same path" (isSub ["--mount", "type=image,source=mndz-overlay-manager/smoke-tree:r1,target=/var/db/repos/gentoo"] args)
  assertTrue "overlay at the same path" (any ("dst=/var/db/repos/mndz,readonly" `isInfixOf`) args)
  assertTrue "native has no prefix volume" (not (any ("mndz-smoke-prefix-binpkgs" `isInfixOf`) native))

testPrefixSetupScript :: IO ()
testPrefixSetupScript = do
  let script = runSetupScript prefixCfg defOneCheck crushTilde
  mapM_
    (\needle -> assertTrue ("prefix setup has " <> T.unpack needle) (needle `T.isInfixOf` script))
    [ "/home/prefix/gentoo/etc/portage/repos.conf/mndz.conf",
      "/home/prefix/gentoo/etc/portage/package.accept_keywords/smoke",
      "location = /var/db/repos/mndz",
      "conf='/home/prefix/gentoo/etc/portage/make.conf'",
      "conf=\"$conf/9000-mndz-smoke.conf\"",
      "FEATURES=\"${FEATURES} buildpkg -sandbox network-sandbox ipc-sandbox pid-sandbox\"",
      "PKGDIR=\"/var/cache/mndz-prefix-binpkgs/glibc-2.43-gcc16\"",
      "DISTDIR=\"/var/cache/distfiles\"",
      "MAKEOPTS=\"-j8 -l9\"",
      "{ grep -vx \"$pkgdir\" || true; } | tail -n +2",
      "chmod 0777 /var/cache/distfiles",
      "find /var/cache/distfiles -maxdepth 1 -type f -name '.*' -exec chown prefix: {} +",
      "install -d -o prefix -g prefix /var/tmp/smoke-distfiles",
      "useradd --create-home --uid 1001 --user-group smoke"
    ]
  assertTrue "no write to the host's portage config" (not ("> /etc/portage/" `T.isInfixOf` script))
  let tokens = T.words (T.map (\c -> if c `elem` ("\"'" :: String) then ' ' else c) script)
  assertTrue "sandbox off as in RAP" ("-sandbox" `elem` tokens)
  assertTrue "no namespace sandbox opt-out" (not (any (`elem` tokens) ["-network-sandbox", "-ipc-sandbox", "-pid-sandbox"]))
  withSystemTempDirectory "om-prefix-setup" $ \tmp -> do
    let file = tmp </> "setup.sh"
    TIO.writeFile file script
    (code, _, err) <- readProcessWithExitCode "sh" ["-n", file] ""
    assertEq ("sh -n: " <> err) ExitSuccess code

testPrefixSetupCache :: IO ()
testPrefixSetupCache = do
  forM_ [CacheOff, CacheOn gib] $ \mode -> do
    let scriptFor c = runSetupScript c {sccCache = mode} defOneCheck crushTilde
    forM_ ["CFLAGS=\"-O2 -pipe\"", "CXXFLAGS=\"${CFLAGS}\"", "CPPFLAGS=\"${CPPFLAGS} -DMNDZ_SMOKE_PREFIX=1\"", "CGO_CPPFLAGS=\"${CGO_CPPFLAGS} -DMNDZ_SMOKE_PREFIX=1\""] $ \flag -> do
      assertEq "one prefix flag" 1 (T.count flag (scriptFor prefixCfg))
      assertEq "no native override" 0 (T.count flag (scriptFor cfg))

  let script = runSetupScript prefixCfg {sccCache = CacheOn gib} defOneCheck crushTilde
  mapM_
    (\needle -> assertTrue ("prefix cache setup has " <> T.unpack needle) (needle `T.isInfixOf` script))
    [ "buildpkg -sandbox network-sandbox ipc-sandbox pid-sandbox ccache",
      "CCACHE_BASEDIR=\"/home/prefix/gentoo/var/tmp/portage\"",
      "/home/prefix/gentoo/etc/portage/bashrc",
      "/home/prefix/gentoo/opt/mndz-compile/bin/mndz-rustc-wrapper",
      "install -d -m 2775 -o root -g prefix /var/tmp/mndz-confcache-used"
    ]
  let (beforeCount, afterCount) = T.breakOn "find /var/cache/mndz-compile/go" script
  assertTrue "binds and unmount before Go baseline and stamp" (all (`T.isInfixOf` beforeCount) ["install -m 0700 -o 0 -g 0 /home/prefix/gentoo/bin/mount", "b:250:$owner:1 b:0:0:1", "umount \"$stage\""] && T.isInfixOf cacheStartScript afterCount)
  assertTrue "ccache config not chowned under /etc" (not ("chown -R prefix: '/etc'" `T.isInfixOf` script))

testPrefixEmergeAsOwner :: IO ()
testPrefixEmergeAsOwner =
  withSystemTempDirectory "om-prefix-run" $ \tmp -> do
    (session, seen) <- scriptedSession (const Nothing)
    r <- runPlain session prefixCfg (srKey crushTilde) defOneCheck crushTilde tmp (\_ -> pure ())
    assertEq "pass" RunPass r
    reqs <- seen
    let emerges = [(u, as) | (u, ProcessRequest {prMode = ExecCmd "/usr/local/bin/mndz-prefix-env" as}) <- reqs, "emerge" `elem` as]
    assertEq "two probes and two installs" 4 (length emerges)
    assertTrue "never as root" (all ((== AsPrefixOwner) . fst) emerges)
    assertTrue "no emerge as root" (null [() | (AsRoot, ProcessRequest {prMode = ExecCmd "emerge" _}) <- reqs])
    forM_ emerges $ \(_, as) ->
      assertTrue "child user namespace" (isSub ["unshare", "--user", "--map-current-user", "--keep-caps", "--", "emerge"] as)
    case [as | (_, as) <- emerges, "--usepkg=n" `elem` as] of
      [pkg] -> assertTrue "empty DISTDIR through the wrapper" ("DISTDIR=/var/tmp/smoke-distfiles" `elem` pkg)
      other -> assertFailure ("expected one package step, got " <> show other)
    assertEq "owner exec user" ["--user", "prefix", "--workdir", "/home/prefix"] (take 4 (drop 1 (smokeExecArgs Prefix defaultEffectivePriority "c" AsPrefixOwner Nothing (ProcessRequest (ExecCmd "true" []) Nothing Nothing "" Timed))))
    -- A measured prefix check: time runs as root (it writes into the
    -- operator's metrics directory) and drops to the check user.
    let req = ProcessRequest (ExecCmd "deno" ["--version"]) Nothing Nothing "" Timed
        measured ty = smokeExecArgs ty defaultEffectivePriority "c" AsCheckUser (Just "/m/t.json") req
        prefixArgs = measured Prefix
    assertTrue "no --user on a measured prefix check" ("--user" `notElem` prefixArgs)
    assertTrue "check user's workdir" (["--workdir", "/home/smoke"] `isInfixOf` prefixArgs)
    assertTrue "time wraps runuser, which runs the check" (["--", "runuser", "-u", "smoke", "--", "deno", "--version"] `isInfixOf` prefixArgs)
    assertTrue "native measured check keeps --user" (["--user", "smoke"] `isInfixOf` measured Native)
    assertTrue "native has no runuser" ("runuser" `notElem` measured Native)
    assertTrue "unmeasured prefix check keeps --user" (["--user", "smoke"] `isInfixOf` smokeExecArgs Prefix defaultEffectivePriority "c" AsCheckUser Nothing req)

testPrefixChecks :: IO ()
testPrefixChecks =
  withSystemTempDirectory "om-prefix-run" $ \tmp -> do
    (session, seen) <- scriptedSession (const Nothing)
    let def =
          smokeDef
            (check "version" (step (const ((argv ["crush", "--version"]) {cmdEnv = [("HOME", "/home/smoke")]})) (exitsWith 0)) [])
            [filesExist ["/usr/share/craft-fonts/fonts"], check "bootstrap" (step (const (argv ["/usr/share/autolith/script/bootstrap"])) (exitsWith 0)) []]
    _ <- runPlain session prefixCfg (srKey crushTilde) def crushTilde tmp (\_ -> pure ())
    reqs <- seen
    let checks = [(u, req) | (u, req@ProcessRequest {prMode = ExecCmd "timeout" _}) <- reqs]
    assertTrue "check user" (all ((== AsCheckUser) . fst) checks)
    case [as | (_, ProcessRequest {prMode = ExecCmd "timeout" as}) <- checks] of
      [version, files, boot] -> do
        assertEq "prefix env, env as assignments" ["--kill-after=5", "60", "/usr/local/bin/mndz-prefix-env", "EPREFIX=/home/prefix/gentoo", "HOME=/home/smoke", "crush", "--version"] version
        assertTrue "file under EPREFIX" ("/home/prefix/gentoo/usr/share/craft-fonts/fonts" `elem` files)
        assertTrue "absolute program under EPREFIX" ("/home/prefix/gentoo/usr/share/autolith/script/bootstrap" `elem` boot)
      other -> assertFailure ("expected three checks, got " <> show (length other))
    assertTrue "no docker env for checks" (all (\(_, req) -> isNothing (prEnv req)) checks)

testPrefixGroups :: IO ()
testPrefixGroups =
  withSystemTempDirectory "om-prefix-run" $ \tmp -> do
    (session, seen) <- scriptedSession (const Nothing)
    r <- runPlain session prefixCfg (srKey crushTilde) groupsDef crushTilde tmp (\_ -> pure ())
    assertEq "pass" RunPass r
    reqs <- seen
    case [as | (AsRoot, ProcessRequest {prMode = ExecCmd "sh" ("-c" : as)}) <- reqs, any ("groupadd" `isInfixOf`) as] of
      [script : "sh" : groups] -> do
        assertEq "the definition's groups" ["witen-warden"] groups
        assertTrue "created when missing" ("getent group \"$g\" >/dev/null || groupadd \"$g\"" `isInfixOf` script)
        assertTrue "check user joins" ("usermod --append --groups" `isInfixOf` script && "smoke" `isSuffixOf` script)
      other -> assertFailure ("expected one groups step, got " <> show other)

testPrefixProbe :: IO ()
testPrefixProbe = do
  fake <- newFake $ \case
    "docker" : "run" : _ -> Just (failWith 1 "unshare: unshare failed: Operation not permitted")
    _ -> Nothing
  got <- runSandboxProbe (runFake fake) prefixCfg
  err <- assertLeft "probe fails" got
  assertTrue "names the prefix type" ("prefix smoke type" `T.isInfixOf` err)
  assertTrue "names the sandbox requirement" ("sandboxes cannot be enforced" `T.isInfixOf` err)
  calls <- dockerCalls fake
  case calls of
    [args] -> do
      assertTrue "same capability" (isSub ["--cap-add", "SYS_ADMIN"] args && "--privileged" `notElem` args)
      assertTrue "as the owner" (isSub ["--user", "prefix", "mndz-overlay-manager/smoke-prefix:local"] args)
      assertTrue "in the emerges' user namespace" (isSub ["unshare", "--user", "--map-current-user", "--keep-caps", "--", "sh", "-c"] args)
      assertTrue "probes three namespaces" (any ("unshare --pid --fork true" `isInfixOf`) args)
    other -> assertFailure ("expected one probe call, got " <> show other)

testPrefixShim :: IO ()
testPrefixShim = do
  let staged = prefixCfg {sccOverlay = SnapshotMount "/snap" (Just (StagedFetch "/staged" assetsPrefix publishTags))}
      script = runSetupScript staged defOneCheck crushTilde
  assertTrue "stock command from the prefix's portageq" ("/usr/local/bin/mndz-prefix-env portageq envvar FETCHCOMMAND" `T.isInfixOf` script)
  assertTrue "shim lines in the prefix make.conf" ("FETCHCOMMAND=" `T.isInfixOf` script && ">> \"$conf\"" `T.isInfixOf` last (filter ("FETCHCOMMAND" `T.isInfixOf`) (T.lines script)))

runtimeFixture :: SmokeContainerCfg -> SmokeRun -> ([String] -> Maybe ProcessResult) -> IO (RunResult, [[String]], Text)
runtimeFixture config run respond = withSystemTempDirectory "runtime" $ \tmp -> do
  let args req = case prMode req of
        ExecCmd c as -> c : as
        _ -> []
  (session, seen) <- scriptedSession (respond . args . snd)
  result <- runPlain session config (srKey run) defOneCheck run tmp (const (pure ()))
  calls <- seen
  evidence <- TIO.readFile (tmp </> "runtime.log")
  let commands = [(u, args req) | (u, req) <- calls]
  forM_ commands $ \(user, cmd) -> when ("python3" `elem` cmd || "--pretend" `elem` cmd) $
    case sccType config of
      Native -> assertEq "native probe" AsRoot user
      Prefix -> do
        assertEq "prefix probe" AsPrefixOwner user
        assertTrue "prefix wrapper" ("/usr/local/bin/mndz-prefix-env" `elem` cmd)
  pure (result, map snd commands, evidence)

assertStopped :: RunResult -> [[String]] -> IO ()
assertStopped result calls = case result of
  RunFail FailDependencies _ _ -> assertTrue "no build" (not (any ("--usepkg=n" `elem`) calls))
  other -> assertFailure (show other)

nodeRun :: SmokeRun
nodeRun = mkRun "dev-build" "node-gyp" "13.1.0-r1" (Just (RuntimeCap ["=net-libs/nodejs-26.15.0"] RuntimeNodejs Tilde (parseEbuildVersion "26.15.0"))) Nothing

testRuntimeKeywords :: IO ()
testRuntimeKeywords = do
  let readProposal name = T.unpack <$> TIO.readFile ("test" </> "fixtures" </> "smoke-runtime" </> name)
  native <- readProposal "nodejs-keywords.txt"
  prefix <- readProposal "nodejs-prefix-keywords.txt"
  let libs = ["=dev-libs/simdjson-5.4.1", "=net-libs/nghttp2-1.71.0", "=net-libs/nghttp3-1.19.0", "=net-libs/ngtcp2-1.26.0"]
      proposal = native <> "=dev-libs/simdjson-5.4.1 ~amd64\n"
      reply code body cmd
        | "--autounmask=y" `elem` cmd = Just (ProcessResult (ExitFailure code) "Calculating dependencies... done\n" body)
        | otherwise = Nothing
      writes calls = [s | cmd <- calls, s <- cmd, "smoke-runtime" `isInfixOf` s]
  forM_ [(cfg, proposal), (prefixCfg, prefix)] $ \(config, transcript) -> do
    (result, calls, evidence) <- runtimeFixture config nodeRun (reply 1 transcript)
    assertEq "passes" RunPass result
    assertTrue "probe timing" ("duration_us=" `T.isInfixOf` evidence)
    case writes calls of
      [body] -> do
        forM_ libs $ \lib -> assertEq lib 1 (T.count (T.pack lib) (T.pack body))
        assertTrue "unrelated dependency stays stable" (not ("dev-libs/unrelated" `isInfixOf` body))
      other -> assertFailure (show other)
    case filter ("--autounmask=y" `elem`) calls of
      [cmd] -> forM_ ["--pretend", "--autounmask-write=n", "--autounmask-keep-masks=y", "--autounmask-use=n", "--autounmask-license=n", "=net-libs/nodejs-26.15.0"] $ \flag -> assertTrue flag (flag `elem` cmd)
      other -> assertFailure (show other)
  forM_ [(2, proposal), (1, "error"), (1, proposal <> "=cat/a-1 ~arm64"), (1, proposal <> ">=cat/a-1 ~amd64"), (1, proposal <> "The following USE changes are necessary to proceed:")] $ \(code, body) -> do
    (result, calls, _) <- runtimeFixture cfg nodeRun (reply code body)
    assertStopped result calls
    assertEq "no partial writes" [] (writes calls)
  (unrelated, commands, _) <- runtimeFixture cfg nodeRun $ \cmd ->
    if "--onlydeps" `elem` cmd then Just (failWith 1 "!!! dev-libs/unrelated requires ~amd64") else reply 1 proposal cmd
  assertStopped unrelated commands
  assertTrue "package-wide failure cannot expand accepts" (not (any ("unrelated" `isInfixOf`) (writes commands)))
  (failed, requests, _) <- runtimeFixture cfg nodeRun $ \cmd -> if "--autounmask=n" `elem` cmd then Just (ProcessResult (ExitFailure 1) "" "") else reply 1 proposal cmd
  assertStopped failed requests
  assertTrue "no install" (not (any ("--onlydeps" `elem`) requests))

testRuntimeGate :: IO ()
testRuntimeGate = do
  forM_ [cfg, prefixCfg] $ \config -> do
    forM_ [(3, "net-libs/nodejs-26.13.1-r1"), (3, "absent"), (1, "query failed")] $ \(code, body) -> do
      (result, calls, _) <- runtimeFixture config nodeRun $ \cmd -> if "python3" `elem` cmd then Just (ProcessResult (ExitFailure code) body "") else Nothing
      assertStopped result calls
      case result of
        RunFail _ why file -> forM_ ["~amd64", "26.15.0", T.pack body, "runtime.log"] $ \part -> assertTrue (T.unpack part) (part `T.isInfixOf` (why <> T.pack file))
        _ -> assertFailure (show result)
    (result, calls, _) <- runtimeFixture config crushPlain (const Nothing)
    assertEq "plain" RunPass result
    assertTrue "no discovery" (not (any ("--pretend" `elem`) calls))
  forM_ ["~dev-lang/bun-bin-1.4.4", "=dev-lang/bun-bin-1.4.4-r1"] $ \pin -> do
    let run = mkRun "dev-util" "opencode" "2" (Just (RuntimeCap [pin] RuntimeBun Tilde (parseEbuildVersion "1.4.5"))) Nothing
    (result, calls, evidence) <- runtimeFixture cfg run $ \cmd -> if "python3" `elem` cmd then Just (ok "dev-lang/bun-bin-1.4.5 dev-lang/bun-bin-1.4.4-r1") else Nothing
    assertEq "coinstalled pin" RunPass result
    assertTrue "observations" ("1.4.4-r1" `T.isInfixOf` evidence)
    assertTrue "pin queried" (any (\cmd -> "python3" `elem` cmd && T.unpack pin `elem` cmd) calls)

testSlotProbe :: IO ()
testSlotProbe = forM_ ["stable", "testing", "missing"] $ \status -> do
  let run = mkRun "dev-util" "example" "1" Nothing (Just "3.14")
  (result, calls, _) <- runtimeFixture prefixCfg run $ \cmd -> if any ("porttree" `isInfixOf`) cmd then Just (ok status) else Nothing
  if status == "missing" then assertStopped result calls else assertEq status RunPass result
  assertEq "probe only testing" (status == "testing") (any ("--pretend" `elem`) calls)
  assertEq "slot accept" (status == "testing") (any (any ("dev-lang/python:3.14 ~amd64" `isInfixOf`)) calls)

testProviders :: IO ()
testProviders = do
  let bin = "=dev-lang/rust-bin-1.100.0"
      src = "=dev-lang/rust-1.100.0"
      cargo targets = mkRun "dev-util" "mise" "1" (Just (RuntimeCap targets RuntimeRust Tilde (parseEbuildVersion "1.100.0"))) Nothing
      plan atom cmd
        | any ("use_reduce" `isInfixOf`) cmd = Just (ok "compatible")
        | "--onlydeps" `elem` cmd && "--pretend" `elem` cmd = Just (ok ("[binary N ] " <> T.unpack (T.drop 1 atom) <> "-1:stable::gentoo"))
        | otherwise = Nothing
  forM_ [([bin, src], bin), ([src], src), ([bin, src], src)] $ \(targets, selected) -> do
    (result, calls, evidence) <- runtimeFixture cfg (cargo targets) (plan selected)
    assertEq "provider" RunPass result
    assertTrue "selected" (("expected " <> selected) `T.isInfixOf` evidence)
    assertEq "discard binary accepts" (targets == [bin, src] && selected == src) (any (any ("printf '%s' ''" `isInfixOf`)) calls)
  (fallback, requests, _) <- runtimeFixture cfg (cargo [bin, src]) $ \cmd ->
    if any ("use_reduce" `isInfixOf`) cmd && T.unpack bin `elem` cmd then Just (ok "incompatible") else plan src cmd
  assertEq "source-only USE" RunPass fallback
  assertTrue "no binary probe" (not (any (\cmd -> "--pretend" `elem` cmd && T.unpack bin `elem` cmd) requests))
  forM_ ["--autounmask=y", "--onlydeps"] $ \flag -> do
    (result, calls, _) <- runtimeFixture cfg (cargo [bin, src]) $ \cmd ->
      if flag `elem` cmd && (flag /= "--onlydeps" || "--pretend" `notElem` cmd) then Just (ProcessResult (ExitFailure 1) "" "error") else plan bin cmd
    assertStopped result calls
    assertTrue "no fallback" (not (any (T.unpack src `elem`) calls))
