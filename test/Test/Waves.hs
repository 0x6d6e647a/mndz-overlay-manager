{-# LANGUAGE OverloadedStrings #-}

-- | Fake-ops spine tests for overlay wait-edges (admit / re-plan / cascade).
module Test.Waves
  ( integrationTests,
    baseSpine,
    cleanGit,
    disabledProgress,
    initGitDir,
    mkWavePlanOps,
    newPublishTrace,
    preflightOk,
    PublishTrace (..),
    recordingGate,
    releaseMissing,
    tracedPublish,
  )
where

import CLI.Jobs (StepPriority (..), newReadyPool, observeImage, withReadyStep)
import CLI.Parser (ColorMode (..))
import CLI.Progress (MultiHandle (..), PanelIO (..), ProgressConfig (..), TerminalSize (..), defaultPanelIO, mhStatus, mhWait, mkProgressConfig, withApplyProgressIO)
import Colog (LogAction (..), Msg (..))
import Config.Types (CheckCacheTtl (..))
import Control.Concurrent (threadDelay, throwTo)
import Control.Concurrent.Async (asyncThreadId, cancel, poll, race, wait, waitCatch, withAsync)
import Control.Concurrent.Chan (newChan, readChan, writeChan)
import Control.Concurrent.MVar
  ( MVar,
    isEmptyMVar,
    modifyMVar,
    modifyMVar_,
    newEmptyMVar,
    newMVar,
    putMVar,
    readMVar,
    takeMVar,
    tryPutMVar,
  )
import Control.Exception (AsyncException (..), IOException, finally, fromException, throwIO, try)
import Control.Monad (forM_, join, void, when)
import Data.Aeson (Value (..), (.=))
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (elemIndex, isInfixOf, isSuffixOf, sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Text.IO qualified as TIO
import Data.Time.Clock (getCurrentTime)
import Logging.Bootstrap (holdingLogger, mkLogHold)
import Metrics.Container (productionCgroupRoots)
import Metrics.Core (Metrics (..), noopMetrics, setCount)
import Metrics.Failure (RunFailure (..))
import Overlay.Types (Ebuild (..))
import Overlay.Version (EbuildVersion, parseEbuildVersion, prettyVersion)
import Process.Owner (Owner (..))
import Process.Priority (defaultEffectivePriority)
import Smoke.Check (argv, check, exitsWith, smokeDef, step)
import Smoke.CompileCache (CacheUse (..), newCacheState)
import Smoke.Container (OverlayMount (..), SmokeContainerCfg (..), performRun, runNotStarted, smokeContainerName, withSmokeContainer)
import Smoke.Plan (RunLanguages (..), SmokeRun (..), runAtom)
import Smoke.Run (SmokeOps (..))
import Smoke.Type (SmokeType (..))
import System.Directory
  ( createDirectoryIfMissing,
    doesDirectoryExist,
    doesFileExist,
    listDirectory,
    removePathForcibly,
    renameFile,
  )
import System.Exit (ExitCode (..))
import System.FilePath (takeBaseName, takeDirectory, (</>))
import System.IO (IOMode (WriteMode), hClose, openFile, withFile)
import System.IO.Temp (withSystemTempDirectory)
import System.Process (callProcess)
import System.Timeout (timeout)
import Test.Assert (assertEq, assertLeft, assertTrue)
import Test.Ensure (epoch, mkCfg, mkFakeDocker, readSide, testStage3Digest, writeRuntimeEbuild, writeSidecarSatisfies)
import Test.Metrics (Event, evKind, field, footerOf, recordRun, spanStarts, withRecorded)
import Test.Support (dualArchGoCeilings, everyArchitectureStays, fakeCommit, fakeTagArchive, fetching, fullyReleased, listTagged, mockEgencacheWriteMatching, peakFetcher, sidecarsDirty, taggedVersions, testOverlayTarget, writeMatchingCachesForPackage)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Apply (OutcomeCounts (..), failureReason, outcomeCounts)
import Update.Apply.Rebuild (selectRebuild)
import Update.Apply.TestSupport (ObservableSet (..))
import Update.Assets.Hash (digestSHA512, hashBytes)
import Update.Assets.Layout (depsTarballName)
import Update.Assets.Release
  ( ReleaseAsset (..),
    ReleaseFailure (..),
    ReleaseInfo (..),
    ReleaseMeta (rmTag),
    ReleaseOps (..),
  )
import Update.Check (PackageEntry (..), groupByPackage, groupNewest)
import Update.CheckCache
  ( computeFingerprintFromDir,
    lookupDeps,
    openCheckCache,
    openCheckCacheAt,
  )
import Update.Deps.Plan (BunProbe, DepsPlanOps (..), minimumBunProbe)
import Update.DiskSpace (DiskSpaceProbe (..), MaterializeClass (FullNpmBun), directoryTreeBytes, estimateNeedBytes, resolveTempRoot)
import Update.Gate (GateConfig (..), GateFailure (..), GateHandle (..), GateIdentity (..), GateRequest (..), GateResult (..), GateWait (..), md5CacheDependencies, md5CacheEntryPath, newGateScheduler, passThroughGate)
import Update.Gate.Session (GateSessionCfg (..), UnitGateCfg (..), runUnitGate, withGateSession)
import Update.Git (GitOps (..), OverlayTarget (..), UpstreamSync (..), overlayRecoveryCommand)
import Update.GitHub (newGitHubLatch)
import Update.GpgAgent
  ( GpgAgentOps (..),
    Keygrip (..),
    ensureGpgReady,
    newGpgHandle,
    noopSupervisor,
    prepareSigningSession,
    teardownGpgHandle,
  )
import Update.Held (HeldReason (..))
import Update.Materialize (EnsureConfig (..), EnsureOutcome (..), ImageSidecar (..), NeededFloors (..), emptyFloors, ensureMaterializeImage, ensureToolsImage, imageWouldBuild, recordedToolchains, toolsImageExists)
import Update.Md5Cache (EgencacheRequest (erAtoms, erJobs))
import Update.Npm.Cache (NpmEngines (..))
import Update.OverlayTree (TreeLock, newTreeLock, withNewTreeLock)
import Update.OverlayWaves (imageProviderPaths)
import Update.Preflight (AssetsPreflight (..))
import Update.Process
  ( CommandRunner,
    ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
    RemovalClock (..),
    Teardown (..),
    plainTeardown,
    productionCommandRunner,
  )
import Update.Process.Docker (defaultMaterializeImage, resolveMaterializeImage)
import Update.Requirement (Requirement (..))
import Update.Runtime.Ceilings (RuntimeCeilings (..))
import Update.Shutdown (ShutdownOutcome (..), StopSignal (..), guardTeardown, newShutdown, notifyPress, registerPress, setHurry, shutdownOutcome, updateTeardown)
import Update.Spine
  ( UpdateSpineDeps (..),
    UpdateSpineResult (..),
    runRebuildPhases,
    runUpdatePhases,
  )
import Update.SshAgent (SshAgentOps (..))
import Update.TempWorkspace (newRunId, runRootPath)
import Update.Types (ApplyOutcome (..), ArchitectureChange (..), PackageKey (..), SuccessLine (..), UpdateSource (..), UpdateTechnique (GitMvAndManifest), fetched, mkPackageKey, packageKeyText)
import Update.UpstreamFile (UpstreamFile (..))

waveSbclCeilings :: RuntimeCeilings
waveSbclCeilings =
  let base = dualArchGoCeilings (Just "2.6.2") (Just "2.6.6")
   in base {rcAtom = "dev-lisp/sbcl"}

integrationTests :: TestTree
integrationTests =
  testGroup
    "Waves"
    [ testCase "Cargo lock rejections stay outside admission" testCargoLockPreflight,
      testCase "account packages leave a mixed selection without a log line" testAccountPackagesMixed,
      testCase "a selection of only account packages succeeds silently" testAccountPackagesOnly,
      testCase
        "bun-bin hard-fail cascades to ralph"
        testProviderHardFailCascade,
      testCase
        "jobs=1 bun-bin runs while ralph waits"
        testJobs1BunBinWhileRalphWaits,
      testCase
        "update planning concurrency follows net jobs not jobs"
        testPlanConcurrencyFollowsNetJobs,
      testCase "one slot charges a failed push and stops consumer admission" (testSingleSlotPushHalt False),
      testCase "Git Operations refusal holds the slot and stops publication" (testSingleSlotPushHalt True),
      testCase
        "t0 skip then re-plan; docker fail keeps bun-bin commit"
        testReplanDockerFailKeepsCommit,
      testCase
        "same-run bun-bin commit then ralph higher PV"
        testSameRunBunThenRalph,
      testCase
        "a moved tag is reported once and the newer version still lands"
        testMovedTagStillUpdated,
      testCase "an unreadable ebuild fails only its own package" testUnreadableEbuildFailsAlone,
      testCase
        "GitMv-only never calls image ensure"
        testGitMvOnlyNeverEnsure,
      testCase
        "bun-bin gate passes while ensure fails: commit after the gate"
        testBunGatePassEnsureFails,
      testCase
        "delayed bun-bin commit raises: update ends with the error"
        testDelayedCommitRaisesEndsUpdate,
      testCase
        "image ensure raises: update ends with the error"
        testEnsureRaisesEndsUpdate,
      testCase
        "bun-bin gate fails: no commit, consumer names bun-bin"
        testBunGateFails,
      testCase
        "GitMv-only bun-bin commits after its gate"
        testBunGitMvOnlyGate,
      testCase
        "probe fails after a GitMv rename: held, no commit"
        testProbeFailsHeld,
      testCase
        "smoke prerequisites fail before any mutation"
        testGatePrereqsFail,
      testCase
        "smoke prerequisites fail before a prune-only deletion"
        testGatePrereqsFailPruneOnly,
      testCase "container removed from outside: held as container, others go on" testContainerRemovedOutside,
      testCase
        "interrupt cleans both gate containers and holds both units"
        testInterruptHolds,
      testCase
        "second Ctrl-C during container cleanup still holds the unit"
        testSecondPressSkipsCleanup,
      testCase
        "Ctrl-C: rows stop, then hold; held messages after the panel clears"
        testInterruptRows,
      testCase
        "GitMv-only work prepares SSH and syncs only the overlay"
        testGitMvOnlyPreparesSsh,
      testCase "overlay target refusals precede SSH and signing" testOverlayTargetRefusesEarly,
      testCase "overlay offer check uses the upstream endpoint" testOverlayUpstreamOffer,
      testCase "overlay fetch failure precedes signing" testOverlayFetchRefusesEarly,
      testCase
        "nothing to do: no SSH, no sync fetch"
        testNothingToDoNoSshNoFetch,
      testCase
        "overlay divergence fails before any mutation"
        testOverlayDivergenceFailsBeforeMutation,
      testCase "an overlay ahead of its upstream is recorded as the reason" testRecordedSyncRefusal,
      testCase "a failed signing unlock is recorded as an early exit" testRecordedSigningFailure,
      testCase "failed packages are recorded by name" testRecordedPackageFailure,
      testCase
        "assets work syncs the overlay and the assets worktree"
        testAssetsWorkSyncsBoth,
      testCase
        "reuse-only never calls image ensure"
        testReuseOnlyNeverEnsure,
      testCase
        "omitted ssh-identity fails an assets push before ssh-add"
        testOmittedSshIdentitySkipsAdd,
      testCase
        "missing ssh-identity file fails before ssh-add"
        testMissingSshIdentitySkipsAdd,
      testCase
        "offer mismatch fails an assets push before ssh-add"
        testOfferMismatchSkipsAdd,
      testCase
        "re-entry ensure after bun-bin; failed ensure keeps commit"
        testFailedReEnsureKeepsCommit,
      testCase
        "second ensure after bun-bin commit"
        testSecondEnsureAfterBunBin,
      testCase
        "leftover bun-bin dirt fails update dolt without ensure"
        testDirtyBunBinFailsUpdateDolt,
      testCase
        "dirty selected package fails before mutate"
        testDirtySelectedPackageFails,
      testCase
        "overlay-root README dirt does not fail"
        testOverlayRootDirtOk,
      testCase
        "ensure waits for bun-bin Manifest"
        testEnsureWaitsForBunBinManifest,
      testCase
        "grok-build-bin may overlap ensure"
        testGrokBuildBinOverlapsEnsure,
      testCase
        "overlap commit during ensure does not prompt again"
        testOverlapCommitSkipsPrompt,
      testCase
        "nothing to sign skips the session agent"
        testNothingToSignSkipsSession,
      testCase
        "t0 ensure bun floor is hypo remote"
        testT0EnsureHypoBunFloor,
      testCase
        "safety-assert mismatch hard-fails ralph"
        testSafetyAssertMismatch,
      testCase
        "hypo ralph plan is not cached under old bun-bin fingerprint"
        testHypoPlanNotCachedUnderOldBunBin,
      testCase
        "leftover qlot dirt fails Autolith without ensure"
        testDirtyQlotFailsAutolith,
      testCase
        "qlot-only GitMv never calls image ensure"
        testQlotOnlyNeverEnsure,
      testCase
        "image counter records failed, built and reused ensures"
        testImageCounter,
      testCase
        "ensure waits for qlot Manifest; qlot commit is not delayed"
        testEnsureWaitsForQlotManifestCommitNotDelayed,
      testCase
        "cold full-path node-gyp prepares on one slot before final ensure"
        (testNodeGypImageStages 1 EnsureBuilt),
      testCase
        "warm full-path node-gyp prepares with two slots before final ensure"
        (testNodeGypImageStages 2 EnsureSkipped),
      testCase "Provider, image and bootstrap grant handoffs" testProviderFrames,
      testCase "node-gyp disk admission with ample space" (testBootstrapDiskAdmission BootstrapAmple),
      testCase "node-gyp disk admission stalls on the image dependency chain" (testBootstrapDiskAdmission BootstrapStall),
      testCase "node-gyp stall leaving its cache dirty fails the image waiter" (testBootstrapDiskAdmission BootstrapStallDirty),
      testCase "node-gyp disk admission recovers after independent cleanup" (testBootstrapDiskAdmission BootstrapRecovery),
      testCase
        "leftover node-gyp dirt fails ralph without ensure"
        testDirtyNodeGypFailsRalph,
      testCase "uncommitted changes of a tool that the recorded image has stop the run" testDirtyRecordedTool,
      testCase "uncommitted changes of a tool that the image lacks do not matter" testDirtyUnusedTool,
      testCase "uncommitted bun-bin stops a Bun package that needs no image" testDirtyBunBinWithoutImage,
      testCase "uncommitted bun-bin does not stop a package that does not use it" testDirtyBunBinUnused,
      testCase "a rebuild waits for a tool that only the record lists" testRebuildWaitsForRecordedTool,
      testCase "a reused image does not wait for a tool that only its record lists" testReusedImageDoesNotWait,
      testCase "a failed tool that only the record lists stops a rebuild only" testFailedRecordedTool,
      testCase "the image waits for every updated tool when a needed one has work" testNeededToolWithWork,
      testCase "no rebuild is predicted when no recorded tool has work" testNoPredictionWithoutToolWork,
      testCase "node-gyp builds its archive while a recorded bun-bin is updated" testNodeGypArchiveBesideRecordedTool,
      testCase "a full disk while the image waits for a recorded tool" testFullDiskBeforeRebuild,
      testCase "a rebuild installs the updated tool that only the record lists" testRebuildInstallsUpdatedTool,
      testCase "a deleted image is built again before an image tool is updated" testMissingImageBeforeToolUpdate,
      testCase "a deleted image is built again without the run's newer toolchain" testMissingImageNewerToolchain,
      testCase "an existing image is not built for the Portage tools" testExistingToolsImage,
      testCase "a deleted image is not built when nothing changes" testMissingImageNothingToDo,
      testCase "a run without an image for the Portage tools changes nothing" testMissingImageStopsRun,
      testCase "a deleted image that needs an unreadable ebuild stops the run" testMissingImageUnreadableTool,
      testCase "the build of a deleted image has its row" testMissingImageRow
    ]

------------------------------------------------------------------------
-- Shared fakes
------------------------------------------------------------------------

plentyDisk :: DiskSpaceProbe
plentyDisk =
  DiskSpaceProbe
    { dspFreeBytes = \_ -> pure (Right (100 * 1024 * 1024 * 1024)),
      dspDeviceId = \_ -> pure (Right 1)
    }

-- | HTTPS push-URL tests never ask @ssh@. A call here fails the offer check.
stubCommandRunner :: CommandRunner
stubCommandRunner req =
  pure
    ProcessResult
      { prExitCode = ExitFailure 99,
        prStdout = "",
        prStderr = "spine stub command runner should not run: " <> show (prMode req)
      }

-- | Reachable agent whose loaded token matches whatever path it is given.
-- Assets tests reuse this session and do not @ssh-add@.
sshOk :: SshAgentOps
sshOk =
  SshAgentOps
    { saoLookupEnv = \k ->
        pure $
          if k == "SSH_AUTH_SOCK"
            then Just "/tmp/fake-ssh"
            else Nothing,
      saoSetEnv = \_ _ -> pure (),
      saoUnsetEnv = \_ -> pure (),
      saoStartAgent = pure (Left "should not start"),
      saoSshAdd = \_ -> pure (Left "should not add"),
      saoFingerprint = \_ -> pure (Right "SHA256:configured"),
      saoListTokens = pure (Right ["SHA256:configured"]),
      saoKillAgent = \_ -> pure (),
      saoOperatorHome = pure "/home/test",
      saoFileExists = \_ -> pure True
    }

cleanGit :: GitOps
cleanGit =
  GitOps
    { goIsWorkTree = \_ -> pure True,
      goPathsDirty = sidecarsDirty,
      goAddAndCommit = \_ _ _ -> pure (Right ()),
      goPush = \_ -> pure (Right ()),
      goRevParseHead = \_ -> pure (Right "test-head"),
      goLastCommit = \_ _ -> pure (Right "test-head"),
      goCandidate = Nothing
    }

fakeEbuildRun :: FilePath -> FilePath -> IO (Either T.Text ())
fakeEbuildRun pkgDir name = do
  TIO.writeFile (pkgDir </> "Manifest") ("DIST " <> T.pack name <> " 1\n")
  pure (Right ())

preflightNoDocker :: AssetsPreflight -> IO (Either T.Text ())
preflightNoDocker ap
  | apNeedDocker ap = pure (Left "docker missing at re-entry")
  | otherwise = pure (Right ())

preflightOk :: AssetsPreflight -> IO (Either T.Text ())
preflightOk _ = pure (Right ())

disabledProgress :: IO ProgressConfig
disabledProgress = do
  hold <- mkLogHold
  mkProgressConfig False ColorOff hold (LogAction (\_ -> pure ()))

bunEngines ::
  T.Text -> T.Text -> T.Text -> T.Text -> IO (Either T.Text (Requirement BunProbe))
bunEngines _o _r _p pv =
  pure $
    Right $
      Readable $
        minimumBunProbe $
          case pv of
            "1.0.0" -> "1.1.0"
            "1.5.0" -> "1.2.0"
            _ -> "1.0.0"

listRalphAndBun :: UpdateSource -> IO (Either T.Text [EbuildVersion])
listRalphAndBun src = case src of
  GitHub "subsy" "ralph-tui" _ ->
    pure (Right (map parseEbuildVersion ["1.5.0", "1.0.0"]))
  _ -> pure (Right [parseEbuildVersion "1.0.0"])

liveBunOps :: FilePath -> IO DepsPlanOps
liveBunOps overlay = do
  base <-
    mkWavePlanOps
      listRalphAndBun
      bunEngines
      overlay
  modifyMVar_ (dpoBunCeilingsCache base) (\_ -> pure Nothing)
  pure base

mkWavePlanOps ::
  (UpdateSource -> IO (Either T.Text [EbuildVersion])) ->
  (T.Text -> T.Text -> T.Text -> T.Text -> IO (Either T.Text (Requirement BunProbe))) ->
  FilePath ->
  IO DepsPlanOps
mkWavePlanOps listVers fetchBun overlay = do
  goCache <- newMVar Nothing
  nodeCache <- newMVar Nothing
  bunCache <- newMVar Nothing
  rustCache <- newMVar Nothing
  sbclCache <- newMVar Nothing
  pure
    DepsPlanOps
      { dpoGentooTree = "/nonexistent/gentoo-tree",
        dpoListVersions = listTagged listVers,
        dpoReleases = fullyReleased,
        dpoOnUpstreamTags = \_ _ _ -> pure (),
        dpoOnCachedTags = \_ _ -> pure (),
        dpoOnUnreadable = \_ _ _ -> pure (),
        dpoOnWaiting = \_ _ -> pure (),
        dpoOnSkippedEbuilds = \_ -> pure (),
        dpoUnreadableLocalFails = True,
        dpoFetchGoMod = \_ -> pure (FileFailed "go.mod unused"),
        dpoFetchNpmEngines = \_ _ -> pure (Left "npm unused"),
        dpoFetchBunEngines = fetchBun,
        dpoFetchCargoToml = \_ _ _ _ _ -> pure (FileFailed "cargo unused"),
        dpoFetchRustToolchain = \_ _ _ _ _ -> pure FileMissing,
        dpoFetchSbclVersion = \_ _ _ _ -> pure (FileFailed "sbcl unused"),
        dpoGoCeilingsCache = goCache,
        dpoNodeCeilingsCache = nodeCache,
        dpoBunCeilingsCache = bunCache,
        dpoRustCeilingsCache = rustCache,
        dpoSbclCeilingsCache = sbclCache,
        dpoOverlayRoot = Just overlay,
        dpoReadEbuildRule = everyArchitectureStays,
        dpoFetchFile = \_ _ _ _ -> pure FileMissing,
        dpoProbeUvSync = \_ _ _ _ _ -> pure (Left "uv sync probe unused")
      }

initGitDir :: FilePath -> IO ()
initGitDir dir = do
  createDirectoryIfMissing True dir
  callProcess "git" ["init", "-q", dir]

seedBunBin :: FilePath -> T.Text -> IO FilePath
seedBunBin overlay ver = do
  let pkgDir = overlay </> "dev-lang" </> "bun-bin"
      name = "bun-bin-" <> T.unpack ver <> ".ebuild"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile
    (pkgDir </> name)
    "EAPI=8\nKEYWORDS=\"~amd64 ~arm64\"\n"
  TIO.writeFile (pkgDir </> "Manifest") "DIST bun 1\n"
  writeMatchingCachesForPackage overlay "dev-lang" "bun-bin" pkgDir
  pure (pkgDir </> name)

ralphEbuildBody :: T.Text
ralphEbuildBody =
  T.unlines
    [ "EAPI=8",
      "KEYWORDS=\"~amd64 ~arm64\"",
      "BDEPEND=\">=dev-lang/bun-bin-1.1.0\"",
      "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/ralph-tui-${PV}/ralph-tui-${PV}-deps.tar.xz\""
    ]

seedRalph :: FilePath -> IO FilePath
seedRalph overlay = do
  let pkgDir = overlay </> "dev-util" </> "ralph-tui"
      pn = "ralph-tui" :: T.Text
  createDirectoryIfMissing True pkgDir
  TIO.writeFile (pkgDir </> "ralph-tui-1.0.0.ebuild") ralphEbuildBody
  TIO.writeFile
    (pkgDir </> "Manifest")
    ("DIST " <> T.pack (depsTarballName pn "1.0.0") <> " 1 SHA512 deadbeef\n")
  writeMatchingCachesForPackage overlay "dev-util" pn pkgDir
  pure (pkgDir </> "ralph-tui-1.0.0.ebuild")

bunAssetBytes :: BS.ByteString
bunAssetBytes = encodeUtf8 "bun-deps-tarball-bytes"

releaseMissing :: ReleaseOps
releaseMissing =
  ReleaseOps
    { roGetReleaseByTag = \_ _ _ -> pure (Right Nothing),
      roDownloadAsset = \_ _ -> pure (Left "should not download"),
      roCreateReleaseWithAssets = \_ _ -> pure (Right ())
    }

releaseRalphReuse :: ReleaseOps
releaseRalphReuse =
  let kind = "-deps.tar.xz"
   in ReleaseOps
        { roGetReleaseByTag = \_ _ tag ->
            pure $
              Right $
                Just
                  ReleaseInfo
                    { riId = 1,
                      riTag = tag,
                      riAssets =
                        [ ReleaseAsset
                            { raName = tag <> kind,
                              raBrowserDownloadUrl = "https://example/" <> tag,
                              raSize = Just 32
                            }
                        ]
                    },
          roDownloadAsset = \_url dest -> do
            BS.writeFile dest bunAssetBytes
            pure (Right ()),
          roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "should not create"))
        }

mkEntries :: FilePath -> FilePath -> ([PackageEntry], [Ebuild])
mkEntries bunPath ralphPath =
  let ebuilds =
        [ Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath,
          Ebuild "dev-util" "ralph-tui" "1.0.0" ralphPath
        ]
   in (groupNewest ebuilds, ebuilds)

fetchBunLatest :: UpdateSource -> IO (Either T.Text EbuildVersion)
fetchBunLatest src = case src of
  GitHub "oven-sh" "bun" _ ->
    pure (Right (parseEbuildVersion "1.2.0"))
  _ -> pure (Left "unexpected fetch")

baseSpine ::
  FilePath ->
  FilePath ->
  FilePath ->
  GitOps ->
  ReleaseOps ->
  Int ->
  (AssetsPreflight -> IO (Either T.Text ())) ->
  IO UpdateSpineDeps
baseSpine overlay assets dist gitOps releaseOps jobs preflight = do
  pcfg <- disabledProgress
  (cache, _) <- openCheckCache CacheDisabled False overlay
  depsOps <- liveBunOps overlay
  latch <- newGitHubLatch
  freshRunId <- newRunId
  shutdown <- newShutdown
  pure
    UpdateSpineDeps
      { usdJobs = jobs,
        usdNetJobs = jobs,
        usdMakeJobs = jobs,
        usdXzThreads = jobs,
        usdPriority = defaultEffectivePriority,
        usdRunId = freshRunId,
        usdProgress = pcfg,
        usdHttp = \_ -> pure (Left "unexpected request"),
        usdHostWarnings = \_ -> pure [],
        usdFetcher = fetching fetchBunLatest,
        usdFetchCargoLock = \_ _ _ _ -> pure (Left "unexpected Cargo.lock fetch"),
        usdHasRepoFile = \_ _ _ _ -> pure (Left "unexpected repository file fetch"),
        usdDepsPlanOps = depsOps,
        usdReleaseOps = releaseOps,
        usdDiskProbe = plentyDisk,
        usdGitOps = gitOps,
        usdCheckCache = cache,
        usdAssetsOwner = "0x6d6e647a",
        usdAssetsRepo = "mndz-overlay-assets",
        usdGitHubToken = Just "tok",
        usdUnlockConfigToken =
          pure
            ( Left
                "GitHub token required for assets publish (set github-token in config or GITHUB_TOKEN/GH_TOKEN)"
            ),
        usdMkReleaseOps = \_ -> pure releaseOps,
        usdGitOriginUrl =
          \_ -> pure (Right "git@github.com:0x6d6e647a/mndz-overlay-assets.git"),
        usdGitPushUrl =
          \_ ->
            pure (Right "https://github.com/0x6d6e647a/mndz-overlay-assets.git"),
        usdCommandRunner = stubCommandRunner,
        usdAssetsPathCfg = Just assets,
        usdDistDir = dist,
        usdOverlayRoot = overlay,
        usdUnreadable = [],
        usdSshOps = sshOk,
        usdSshIdentity = Just "/tmp/configured-ssh-key",
        usdEbuildRunner = const fakeEbuildRun,
        usdEgencacheRunner = mockEgencacheWriteMatching,
        usdPreflightTools = preflight,
        usdEnsureNodeGypBootstrap = \_ _ _ -> pure (Left "unexpected node-gyp bootstrap"),
        usdEnsureImage = \_ _ _ -> pure (Right EnsureSkipped),
        usdRecordedToolchains = pure emptyFloors,
        usdImageWouldBuild = \_ -> pure False,
        usdToolsImageExists = pure True,
        usdEnsureToolsImage = \_ _ -> pure (Left "unexpected build of the image for the Portage tools"),
        usdPruneMaterialize = pure (),
        usdSweepMaterialize = pure (),
        usdMaterializeDockerRunner = Nothing,
        usdGitHubLatch = latch,
        usdGitOperationsHealth = pure (Right ()),
        usdUpstreamSync = \_ -> pure (Right SyncInSync),
        usdResolveOverlay = \_ -> pure (Right testOverlayTarget),
        usdOverlaySync = \_ _ -> pure (Right SyncInSync),
        usdPushOverlay = \_ _ _ -> pure (Right ()),
        usdVerifyAsset = \_ _ _ _ _ -> pure (Right ()),
        usdWithGate = \_ _ k -> k passThroughGate (pure Nothing),
        usdGatePrereqs = pure (Right ()),
        usdHeldRoot = overlay </> ".." </> "held",
        usdGitRunner = productionCommandRunner,
        usdPrepareSigning = \_ _ _ _ -> pure (Right ()),
        usdReleaseSigning = pure (),
        usdHangupLog = Nothing,
        usdOnHangup = pure (),
        usdShutdown = shutdown,
        usdAbandon = pure ()
      }

-- | Whether the line reports a move to this version.
reaches :: SuccessLine -> T.Text -> Bool
reaches line pv = case line of
  SuccessLine {slTo = to} -> prettyVersion to == pv
  SuccessArchitectures change -> prettyVersion (acTo change) == pv
  SuccessRemoval _ -> False

outcomeKey :: ApplyOutcome -> PackageKey
outcomeKey = \case
  ApplySuccess k _ _ -> k
  ApplySoftSkip k _ -> k
  ApplyHardFail k _ _ _ -> k

------------------------------------------------------------------------
-- Tests
------------------------------------------------------------------------

testProviderHardFailCascade :: IO ()
testProviderHardFailCascade =
  withSystemTempDirectory "om-wave-cascade" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        -- A non-craft Cargo GitTag package whose lock pins one crate name at
        -- several commits (Storytold craft apps are exempt from this check).
        pdfDir = overlay </> "dev-util" </> "hk"
        pdfPath = pdfDir </> "hk-0.21.1.ebuild"
        pdfKey = PackageKey "dev-util/hk"
        pdfLatest = parseEbuildVersion "0.22.0"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    createDirectoryIfMissing True pdfDir
    let fixture = "test/fixtures/storytold-git-pins"
    TIO.writeFile pdfPath "EAPI=8\nKEYWORDS=\"~amd64 ~arm64\"\n"
    pdfLock <- TIO.readFile (fixture </> "pdfcraft-0.22.0.lock")
    initGitDir assets
    createDirectoryIfMissing True dist
    let failBunManifest pkgDir name =
          if "bun-bin" `T.isInfixOf` T.pack name
            then pure (Left "bun-bin manifest failed")
            else fakeEbuildRun pkgDir name
        (_, baseEbuilds) = mkEntries bunPath ralphPath
        ebuilds = Ebuild "dev-util" "hk" "0.21.1" pdfPath : baseEbuilds
        entries = groupNewest ebuilds
    deps0 <-
      baseSpine overlay assets dist cleanGit releaseMissing 2 preflightNoDocker
    let ops = usdDepsPlanOps deps0
        rustLimits = (dualArchGoCeilings (Just "1.95.0") (Just "1.95.0")) {rcAtom = "dev-lang/rust|rust-bin"}
    modifyMVar_ (dpoRustCeilingsCache ops) (const (pure (Just rustLimits)))
    let deps =
          deps0
            { usdEbuildRunner = \key ->
                if key == pdfKey then \_ _ -> fail "rejected Cargo work reached Manifest" else failBunManifest,
              usdFetcher = \src -> case src of
                GitHub "jdx" "hk" _ -> pure (Right (fetched pdfLatest))
                _ -> usdFetcher deps0 src,
              usdFetchCargoLock = \_ _ _ _ -> pure (Right (T.replicate 40 "a", pdfLock)),
              usdDepsPlanOps =
                ops
                  { dpoListVersions = \src -> case src of
                      GitHub "jdx" "hk" _ -> pure (Right (taggedVersions src [pdfLatest]))
                      _ -> dpoListVersions ops src,
                    dpoFetchCargoToml = \_ _ _ _ _ -> pure (FileBody "[package]\nrust-version = \"1.85.0\"\n")
                  }
            }
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right res -> do
        let outs = usrOutcomes res
            ralphKey = mkPackageKey "dev-util" "ralph-tui"
            bunKey = mkPackageKey "dev-lang" "bun-bin"
        assertTrue
          "bun-bin hard-fail"
          ( any
              ( \case
                  ApplyHardFail k _ _ _ -> k == bunKey
                  _ -> False
              )
              outs
          )
        case [m | ApplyHardFail k m _ _ <- outs, k == ralphKey] of
          (msg : _) ->
            assertTrue "ralph names bun-bin" ("dev-lang/bun-bin" `T.isInfixOf` msg)
          [] -> assertFailure "expected ralph cascade hard-fail"
        case [m | ApplyHardFail k m False False <- outs, k == pdfKey] of
          [msg] -> assertTrue "hk rejected independently" ("craft-cms" `T.isInfixOf` msg)
          _ -> assertFailure "expected one hk lock rejection"
        still <- doesFileExist ralphPath
        assertTrue "ralph not mutated" still

-- | Run the spine over @acct-user/witen-warden@ and an up-to-date
-- @deno-bin@, selecting the given keys; returns the outcomes, the keys that
-- reached a fetch, and the log lines.
runWithAccountPackage :: [PackageKey] -> IO ([ApplyOutcome], [UpdateSource], [T.Text])
runWithAccountPackage keys =
  withSystemTempDirectory "om-wave-account" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        ebuilds =
          [ Ebuild "acct-user" "witen-warden" "0" (overlay </> "acct-user" </> "witen-warden" </> "witen-warden-0.ebuild"),
            Ebuild "dev-lang" "deno-bin" "0.1.0" (overlay </> "dev-lang" </> "deno-bin" </> "deno-bin-0.1.0.ebuild")
          ]
        entries = groupNewest ebuilds
    forM_ ebuilds $ \e -> do
      createDirectoryIfMissing True (takeDirectory (ebuildPath e))
      TIO.writeFile (ebuildPath e) "EAPI=8\nKEYWORDS=\"~amd64 ~arm64\"\n"
    initGitDir assets
    createDirectoryIfMissing True dist
    logged <- newIORef []
    asked <- newIORef []
    deps0 <- baseSpine overlay assets dist cleanGit releaseMissing 1 preflightOk
    let deps =
          deps0
            { usdProgress = (usdProgress deps0) {pcLogger = LogAction (\m -> modifyIORef' logged (<> [msgText m]))},
              usdFetcher = \src -> modifyIORef' asked (<> [src]) >> pure (Right (fetched (parseEbuildVersion "0.1.0")))
            }
    result <- runUpdatePhases deps entries ebuilds [e | e <- entries, peKey e `elem` keys]
    case result of
      Left err -> assertFailure ("spine failed: " <> T.unpack err)
      Right res -> (usrOutcomes res,,) <$> readIORef asked <*> readIORef logged

testAccountPackagesMixed :: IO ()
testAccountPackagesMixed = do
  let account = mkPackageKey "acct-user" "witen-warden"
      deno = mkPackageKey "dev-lang" "deno-bin"
  (outs, asked, logged) <- runWithAccountPackage [account, deno]
  assertEq "only deno-bin is planned" [GitHub "denoland" "deno" "v"] asked
  case outs of
    [ApplySoftSkip key _] -> assertEq "only deno-bin has an outcome" deno key
    other -> assertFailure ("expected one deno-bin soft skip, got " <> show other)
  assertEq "no log line names the account package" [] (filter (packageKeyText account `T.isInfixOf`) logged)

testAccountPackagesOnly :: IO ()
testAccountPackagesOnly = do
  (outs, asked, logged) <- runWithAccountPackage [mkPackageKey "acct-user" "witen-warden"]
  assertTrue "no outcome" (null outs)
  assertTrue "no fetch" (null asked)
  assertEq "no log line" [] logged

-- | Plan concurrency at the update entry point follows net jobs; jobs only
-- bounds the apply phase. Two GitMv packages make 1 versus 2 observable.
testPlanConcurrencyFollowsNetJobs :: IO ()
testPlanConcurrencyFollowsNetJobs =
  withSystemTempDirectory "om-wave-net-jobs" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        ebuilds =
          [ Ebuild "dev-lang" "deno-bin" "0.1.0" (overlay </> "dev-lang" </> "deno-bin" </> "deno-bin-0.1.0.ebuild"),
            Ebuild "dev-lisp" "qlot" "0.1.0" (overlay </> "dev-lisp" </> "qlot" </> "qlot-0.1.0.ebuild")
          ]
        entries = groupNewest ebuilds
    forM_ ebuilds $ \e -> do
      createDirectoryIfMissing True (takeDirectory (ebuildPath e))
      TIO.writeFile (ebuildPath e) "EAPI=8\nKEYWORDS=\"~amd64 ~arm64\"\n"
    initGitDir assets
    createDirectoryIfMissing True dist
    deps0 <- baseSpine overlay assets dist cleanGit releaseMissing 1 preflightOk
    let peakFor jobs netJobs = do
          ref <- newIORef (0, 0)
          result <-
            runUpdatePhases
              deps0 {usdJobs = jobs, usdNetJobs = netJobs, usdFetcher = fetching (peakFetcher ref)}
              entries
              ebuilds
              entries
          case result of
            Left err -> assertFailure $ "spine failed: " <> T.unpack err
            Right _ -> snd <$> readIORef ref
    assertEq "jobs 1 net jobs 2 plans two at once" 2 =<< peakFor 1 2
    assertEq "jobs 2 net jobs 1 plans one at a time" 1 =<< peakFor 2 1

testJobs1BunBinWhileRalphWaits :: IO ()
testJobs1BunBinWhileRalphWaits =
  withSystemTempDirectory "om-wave-jobs1" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    let (entries, ebuilds) = mkEntries bunPath ralphPath
    deps0 <-
      baseSpine overlay assets dist cleanGit releaseMissing 1 preflightNoDocker
    raced <-
      race
        (threadDelay 15_000_000)
        (runUpdatePhases deps0 entries ebuilds entries)
    case raced of
      Left () ->
        assertFailure
          "deadlock: waiting ralph likely occupied the only job slot"
      Right (Left err) ->
        assertFailure $ "spine failed: " <> T.unpack err
      Right (Right res) -> do
        let bunKey = mkPackageKey "dev-lang" "bun-bin"
        assertTrue
          "bun-bin applied under jobs=1"
          ( any
              ( \case
                  ApplySuccess k _ _ -> k == bunKey
                  ApplyHardFail k _ _ _ -> k == bunKey
                  _ -> False
              )
              (usrOutcomes res)
          )
        exists <- doesFileExist (overlay </> "dev-lang" </> "bun-bin" </> "bun-bin-1.2.0.ebuild")
        assertTrue "bun-bin renamed while ralph waited" exists

testSingleSlotPushHalt :: Bool -> IO ()
testSingleSlotPushHalt outage = withSystemTempDirectory "om-wave-push-halt" $ \tmp -> do
  let overlay = tmp </> "ov"
      assets = tmp </> "assets"
      dist = tmp </> "dist"
  bunPath <- seedBunBin overlay "1.1.0"
  ralphPath <- seedRalph overlay
  initGitDir assets
  createDirectoryIfMissing True dist
  let (entries, ebuilds) = mkEntries bunPath ralphPath
  committed <- newIORef False
  prepared <- newEmptyMVar
  let git =
        cleanGit
          { goAddAndCommit = \root paths msg -> do
              result <- goAddAndCommit cleanGit root paths msg
              writeIORef committed True
              pure result
          }
      preflight cfg = do
        signed <- readIORef committed
        when signed (void (tryPutMVar prepared ()))
        preflightOk cfg
      message = if outage then "Git Operations major_outage" else "test upstream rejected push"
      failPublication = do
        overlapping <- timeout 100000 (takeMVar prepared)
        assertEq "the publication failure path owns the only slot" Nothing overlapping
        pure (Left message)
      health = if outage then failPublication else pure (Right ())
      push _ target commit = do
        assertTrue "health refusal blocks the push callback" (not outage)
        assertEq "published target" testOverlayTarget target
        assertEq "captured commit" "test-head" commit
        failPublication
  deps <- baseSpine overlay assets dist git releaseRalphReuse 1 preflight
  result <- timeout 5000000 (runUpdatePhases deps {usdPushOverlay = push, usdGitOperationsHealth = health} entries ebuilds entries)
  case result of
    Just (Right res) -> do
      let failures = [(packageKeyText key, msg) | ApplyHardFail key msg _ _ <- usrOutcomes res]
      assertTrue "provider reports its push failure" (any (\(key, msg) -> key == "dev-lang/bun-bin" && message `T.isInfixOf` msg) failures)
      let recovery = overlayRecoveryCommand overlay testOverlayTarget "test-head"
      assertTrue "push error includes bounded recovery" (any (T.isInfixOf recovery . snd) failures)
      assertTrue "consumer cannot publish" (any ((== "dev-util/ralph-tui") . fst) failures)
      assertTrue "consumer files preserved" =<< doesFileExist ralphPath
    _ -> assertFailure "single-slot run did not drain the failed push"

testReplanDockerFailKeepsCommit :: IO ()
testReplanDockerFailKeepsCommit =
  withSystemTempDirectory "om-wave-docker" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    let (entries, ebuilds) = mkEntries bunPath ralphPath
    deps <-
      baseSpine overlay assets dist cleanGit releaseMissing 2 preflightNoDocker
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right res -> do
        let bunKey = mkPackageKey "dev-lang" "bun-bin"
            ralphKey = mkPackageKey "dev-util" "ralph-tui"
            outs = usrOutcomes res
        assertTrue
          "bun-bin success kept"
          (any (\case ApplySuccess k _ _ -> k == bunKey; _ -> False) outs)
        case [m | ApplyHardFail k m _ _ <- outs, k == ralphKey] of
          (msg : _) ->
            assertTrue "ralph docker/re-entry fail" ("docker" `T.isInfixOf` msg)
          [] -> assertFailure "expected ralph hard-fail at re-entry"
        exists <-
          doesFileExist
            (overlay </> "dev-lang" </> "bun-bin" </> "bun-bin-1.2.0.ebuild")
        assertTrue "bun-bin commit/rename remains" exists

testSameRunBunThenRalph :: IO ()
testSameRunBunThenRalph =
  withSystemTempDirectory "om-wave-same-run" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    let (entries, ebuilds) = mkEntries bunPath ralphPath
        ebuildReuse pkgDir name = do
          let base = T.pack (takeBaseName name)
              tarball = base <> "-deps.tar.xz"
              digests = hashBytes bunAssetBytes
          TIO.writeFile
            (pkgDir </> "Manifest")
            ( "DIST "
                <> tarball
                <> " 1 SHA512 "
                <> digestSHA512 digests
                <> "\n"
            )
          pure (Right ())
    providerCommitted <- newIORef False
    consumerPrepared <- newEmptyMVar
    finalPush <- newEmptyMVar
    finishPush <- newEmptyMVar
    pushes <- newIORef (0 :: Int)
    let git =
          cleanGit
            { goAddAndCommit = \root paths msg -> do
                result <- goAddAndCommit cleanGit root paths msg
                when ("dev-lang/bun-bin:" `T.isPrefixOf` msg) (writeIORef providerCommitted True)
                pure result
            }
        preflight cfg = do
          committed <- readIORef providerCommitted
          when committed (void (tryPutMVar consumerPrepared ()))
          preflightOk cfg
        push _ target commit = do
          assertEq "published target" testOverlayTarget target
          assertEq "captured commit" "test-head" commit
          n <- atomicModifyIORef' pushes (\v -> (v + 1, v))
          if n == 0
            then do
              prepared <- timeout 5000000 (takeMVar consumerPrepared)
              pure $ maybe (Left "consumer could not prepare during provider push") (const (Right ())) prepared
            else putMVar finalPush () >> takeMVar finishPush >> pure (Right ())
    deps0 <- baseSpine overlay assets dist git releaseRalphReuse 2 preflight
    let deps =
          deps0
            { usdEbuildRunner = const ebuildReuse,
              usdPushOverlay = push,
              usdEgencacheRunner = \request -> do
                assertEq "update passes package jobs to egencache" (Just 2) (erJobs request)
                mockEgencacheWriteMatching request
            }
    result <- withAsync (runUpdatePhases deps entries ebuilds entries) $ \running -> do
      let drain =
            race (wait running) (takeMVar finalPush) >>= \case
              Left completed -> pure completed
              Right () -> do
                state <- poll running
                assertTrue "update awaits each remaining push" (case state of Nothing -> True; Just _ -> False)
                putMVar finishPush ()
                drain
      timeout 10000000 drain >>= maybe (fail "run did not drain its overlay pushes") pure
    nPushes <- readIORef pushes
    assertTrue "consumer pushed after the provider" (nPushes >= 2)
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right res -> do
        let bunKey = mkPackageKey "dev-lang" "bun-bin"
            ralphKey = mkPackageKey "dev-util" "ralph-tui"
            outs = usrOutcomes res
        assertTrue
          "bun-bin success"
          (any (\case ApplySuccess k _ _ -> k == bunKey; _ -> False) outs)
        case [ls | ApplySuccess k ls _ <- outs, k == ralphKey] of
          (lines_ : _) ->
            assertTrue
              "ralph higher PV"
              (any (`reaches` "1.5.0") lines_)
          [] ->
            assertFailure $
              "expected ralph success, outcomes=" <> show (map outcomeKey outs)
        exists <-
          doesFileExist
            (overlay </> "dev-util" </> "ralph-tui" </> "ralph-tui-1.5.0.ebuild")
        assertTrue "ralph 1.5.0 ebuild written" exists

-- | ralph-tui 1.0.0 records a commit its tag has left; 1.5.0 is new.
testUnreadableEbuildFailsAlone :: IO ()
testUnreadableEbuildFailsAlone =
  withSystemTempDirectory "om-wave-unreadable" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        body = T.replace "KEYWORDS=\"~amd64 ~arm64\"" "KEYWORDS=\"~amd64\"${EXTRA}" ralphEbuildBody
        fetch src = case src of
          GitHub "oven-sh" "bun" _ -> pure (Right (parseEbuildVersion "1.2.0"))
          Http {} -> pure (Right (parseEbuildVersion "0.2.101"))
          _ -> pure (Left "unexpected fetch")
    bunPath <- seedBunBin overlay "1.2.0"
    grokPath <- seedGrok overlay "0.2.99"
    ralphPath <- seedRalph overlay
    TIO.writeFile ralphPath body
    writeMatchingCachesForPackage overlay "dev-util" "ralph-tui" (takeDirectory ralphPath)
    initGitDir assets
    createDirectoryIfMissing True dist
    let ebuilds =
          [ Ebuild "dev-lang" "bun-bin" "1.2.0" bunPath,
            Ebuild "dev-util" "ralph-tui" "1.0.0" ralphPath,
            Ebuild "dev-util" "grok-build-bin" "0.2.99" grokPath
          ]
        entries = groupNewest ebuilds
    deps <- baseSpine overlay assets dist cleanGit releaseRalphReuse 2 preflightOk
    result <- runUpdatePhases deps {usdFetcher = fetching fetch, usdEbuildRunner = const fakeEbuildRun} entries ebuilds entries
    outs <- either (assertFailure . ("spine failed: " <>) . T.unpack) (pure . usrOutcomes) result
    case [(k, err) | ApplyHardFail k err _ _ <- outs] of
      [(k, err)] -> do
        assertEq "the package" (mkPackageKey "dev-util" "ralph-tui") k
        assertTrue (T.unpack err) ("dev-util/ralph-tui-1.0.0.ebuild:2: cannot read KEYWORDS: text after the closing quote" `T.isInfixOf` err)
      _ -> assertFailure ("expected one failure, got " <> show outs)
    assertEq "the other package is updated" [mkPackageKey "dev-util" "grok-build-bin"] [k | ApplySuccess k _ _ <- outs]
    assertEq "unchanged" body =<< TIO.readFile ralphPath

testMovedTagStillUpdated :: IO ()
testMovedTagStillUpdated =
  withSystemTempDirectory "om-wave-moved" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        new = parseEbuildVersion "1.5.0"
        source c =
          "# Upstream commit: "
            <> c
            <> "\nSRC_URI=\"https://github.com/subsy/ralph-tui/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"\nSRC_URI+="
        manifest pkgDir name = do
          BS.writeFile (dist </> takeBaseName name <> ".tar.gz") (fakeTagArchive (Just (fakeCommit new)))
          TIO.writeFile
            (pkgDir </> "Manifest")
            ("DIST " <> T.pack (takeBaseName name) <> "-deps.tar.xz 1 SHA512 " <> digestSHA512 (hashBytes bunAssetBytes) <> "\n")
          pure (Right ())
    bunPath <- seedBunBin overlay "1.2.0"
    ralphPath <- seedRalph overlay
    TIO.writeFile ralphPath (T.replace "SRC_URI+=" (source (T.replicate 40 "d")) ralphEbuildBody)
    writeMatchingCachesForPackage overlay "dev-util" "ralph-tui" (takeDirectory ralphPath)
    initGitDir assets
    createDirectoryIfMissing True dist
    let ebuilds = [Ebuild "dev-lang" "bun-bin" "1.2.0" bunPath, Ebuild "dev-util" "ralph-tui" "1.0.0" ralphPath]
        entries = groupNewest ebuilds
    deps0 <- baseSpine overlay assets dist cleanGit releaseRalphReuse 2 preflightOk
    logged <- newIORef []
    (result, evs) <- withRecorded $ \m ->
      runUpdatePhases
        deps0
          { usdEbuildRunner = const manifest,
            usdProgress = (usdProgress deps0) {pcMetrics = m, pcLogger = LogAction (\msg -> modifyIORef' logged (<> [msgText msg]))}
          }
        entries
        ebuilds
        entries
    outs <- either (assertFailure . ("spine failed: " <>) . T.unpack) (pure . usrOutcomes) result
    case [ls | ApplySuccess k ls _ <- outs, k == mkPackageKey "dev-util" "ralph-tui"] of
      ls : _ -> assertTrue "newer version" (any (`reaches` "1.5.0") ls)
      [] -> assertFailure ("expected a ralph-tui success, got " <> show outs)
    assertEq "no failure" 0 (ocFailed (outcomeCounts outs))
    body <- TIO.readFile (takeDirectory ralphPath </> "ralph-tui-1.5.0.ebuild")
    assertTrue "records the new commit only" (source (fakeCommit new) `T.isInfixOf` body && T.count "# Upstream commit" body == 1)
    messages <- readIORef logged
    assertEq "one warning" 1 (length (filter ("upstream tag v1.0.0 of 1.0.0 moved" `T.isInfixOf`) messages))
    assertEq "one event" [Just (String "moved")] [field "reason" e | e <- evs, evKind e == "upstream_tag"]

countingEnsure ::
  IORef Int ->
  TreeLock ->
  NeededFloors ->
  IO (Either T.Text EnsureOutcome)
countingEnsure ref _ _ = do
  atomicModifyIORef' ref (\n -> (n + 1, ()))
  pure (Right EnsureSkipped)

failingEnsure :: TreeLock -> NeededFloors -> IO (Either T.Text EnsureOutcome)
failingEnsure _ _ = pure (Left "ensure failed for test")

testGitMvOnlyNeverEnsure :: IO ()
testGitMvOnlyNeverEnsure =
  withSystemTempDirectory "om-wave-gitmv-only" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    initGitDir assets
    createDirectoryIfMissing True dist
    let ebuilds = [Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath]
        entries = groupNewest ebuilds
    nEnsure <- newIORef (0 :: Int)
    deps0 <-
      baseSpine overlay assets dist cleanGit releaseMissing 2 preflightOk
    let deps = deps0 {usdEnsureImage = const (countingEnsure nEnsure)}
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right res -> do
        let bunKey = mkPackageKey "dev-lang" "bun-bin"
        assertTrue
          "bun-bin outcome"
          ( any
              ( \case
                  ApplySuccess k _ _ -> k == bunKey
                  ApplyHardFail k _ _ _ -> k == bunKey
                  _ -> False
              )
              (usrOutcomes res)
          )
        n <- readIORef nEnsure
        assertEq "GitMv-only never ensures" 0 n

-- | A gate recording each request into @ev@; @fails@ names packages whose
-- gate fails.
recordingGate :: IORef [T.Text] -> [PackageKey] -> GateHandle
recordingGate ev fails =
  passThroughGate
    { ghGate = \req -> do
        modifyIORef' ev (++ ["gate " <> packageKeyText (grKey req)])
        pure $
          if grKey req `elem` fails
            then GateFailed (GateFailure HeldGate (packageKeyText (grKey req) <> ": fail: build") [] [])
            else GatePassed [] []
    }

commitRecorder :: IORef [T.Text] -> GitOps
commitRecorder ev =
  cleanGit
    { goAddAndCommit = \_ _ msg -> do
        modifyIORef' ev (++ ["commit " <> msg])
        pure (Right ())
    }

testBunGatePassEnsureFails :: IO ()
testBunGatePassEnsureFails =
  withSystemTempDirectory "om-wave-bun-gate-ensure" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    ev <- newIORef []
    let (entries, ebuilds) = mkEntries bunPath ralphPath
    deps0 <- baseSpine overlay assets dist (commitRecorder ev) releaseMissing 2 preflightOk
    let deps = deps0 {usdEnsureImage = const failingEnsure, usdWithGate = \_ _ k -> k (recordingGate ev []) (pure Nothing)}
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right res -> do
        let bunKey = mkPackageKey "dev-lang" "bun-bin"
        assertTrue "bun-bin committed" (any (\case ApplySuccess k _ _ -> k == bunKey; _ -> False) (usrOutcomes res))
        events <- readIORef ev
        assertEq "gate before commit" ["gate dev-lang/bun-bin", "commit dev-lang/bun-bin: 1.2.0"] (take 2 events)

-- | Run the bun-bin and ralph-tui update with @deps@ and require that the
-- injected @userError@ reaches the caller promptly. A hang is a failure.
assertUpdateEndsWithError :: String -> UpdateSpineDeps -> [PackageEntry] -> [Ebuild] -> IO ()
assertUpdateEndsWithError injected deps entries ebuilds = do
  outcome <-
    race
      (threadDelay 20000000)
      (try @IOException (runUpdatePhases deps entries ebuilds entries))
  case outcome of
    Left () -> assertFailure "update hung: the injected exception did not end the update"
    Right (Left err) ->
      assertTrue
        "the injected error reached the caller"
        (injected `isInfixOf` show err)
    Right (Right _) -> assertFailure "expected the injected exception, got a result"

-- | The delayed bun-bin signed commit raises while ralph-tui waits on the
-- image: the exception ends the update instead of leaving it waiting.
testDelayedCommitRaisesEndsUpdate :: IO ()
testDelayedCommitRaisesEndsUpdate =
  withSystemTempDirectory "om-wave-commit-raises" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        injected = "injected delayed commit failure"
        raisingGit =
          cleanGit
            { goAddAndCommit = \_ paths _ ->
                if any ("bun-bin" `isInfixOf`) paths
                  then ioError (userError injected)
                  else pure (Right ())
            }
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    let (entries, ebuilds) = mkEntries bunPath ralphPath
    deps <- baseSpine overlay assets dist raisingGit releaseMissing 2 preflightOk
    assertUpdateEndsWithError injected deps entries ebuilds

-- | The image ensure raises (a dependency that breaks its contract) while
-- ralph-tui waits on it: the exception ends the update.
testEnsureRaisesEndsUpdate :: IO ()
testEnsureRaisesEndsUpdate =
  withSystemTempDirectory "om-wave-ensure-raises" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        injected = "injected ensure failure"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    let (entries, ebuilds) = mkEntries bunPath ralphPath
    deps0 <- baseSpine overlay assets dist cleanGit releaseMissing 2 preflightOk
    let deps = deps0 {usdEnsureImage = \_ _ _ -> ioError (userError injected)}
    assertUpdateEndsWithError injected deps entries ebuilds

testBunGateFails :: IO ()
testBunGateFails =
  withSystemTempDirectory "om-wave-bun-gate-fail" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        bunKey = mkPackageKey "dev-lang" "bun-bin"
        ralphKey = mkPackageKey "dev-util" "ralph-tui"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    ev <- newIORef []
    let (entries, ebuilds) = mkEntries bunPath ralphPath
    deps0 <- baseSpine overlay assets dist (commitRecorder ev) releaseMissing 2 preflightOk
    let deps = deps0 {usdWithGate = \_ _ k -> k (recordingGate ev [bunKey]) (pure Nothing)}
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right res -> do
        events <- readIORef ev
        assertTrue "no bun-bin commit" (not (any ("commit dev-lang/bun-bin" `T.isPrefixOf`) events))
        assertTrue "bun-bin hard-fails" (any (\case ApplyHardFail k m _ _ -> k == bunKey && "smoke gate failed" `T.isInfixOf` m; _ -> False) (usrOutcomes res))
        case [m | ApplyHardFail k m _ _ <- usrOutcomes res, k == ralphKey] of
          msg : _ -> assertTrue "consumer names bun-bin" ("dev-lang/bun-bin" `T.isInfixOf` msg)
          [] -> assertFailure "expected ralph-tui to hard-fail"

testBunGitMvOnlyGate :: IO ()
testBunGitMvOnlyGate =
  withSystemTempDirectory "om-wave-bun-only-gate" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    initGitDir assets
    createDirectoryIfMissing True dist
    ev <- newIORef []
    let ebuilds = [Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath]
        entries = groupNewest ebuilds
    nEnsure <- newIORef (0 :: Int)
    deps0 <- baseSpine overlay assets dist (commitRecorder ev) releaseMissing 2 preflightOk
    let deps = deps0 {usdEnsureImage = const (countingEnsure nEnsure), usdWithGate = \_ _ k -> k (recordingGate ev []) (pure Nothing)}
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right _ -> do
        events <- readIORef ev
        assertEq "gate then commit" ["gate dev-lang/bun-bin", "commit dev-lang/bun-bin: 1.2.0"] events
        assertEq "no ensure" 0 =<< readIORef nEnsure

-- | Session ops whose probe fails; every other effect is a no-op.
failingProbeOps :: SmokeOps
failingProbeOps =
  SmokeOps
    { soSweepContainers = pure (),
      soSweepSnapshots = pure (),
      soEnsureImage = \_ -> pure (Right ()),
      soWithSnapshot = \_ -> fmap Right,
      soReleaseTree = pure (),
      soProbe = \_ -> pure (Left "Portage's sandboxes cannot be enforced on this host"),
      soPrepareCache = const (pure CacheOff),
      soRun = \_ _ _ _ _ _ -> error "no run after a failed probe",
      soEmit = \_ -> pure (),
      soLogFailure = \_ -> pure (),
      soLogWarning = \_ -> pure (),
      soFinishCache = pure (),
      soLogInfo = \_ -> pure ()
    }

testProbeFailsHeld :: IO ()
testProbeFailsHeld =
  withSystemTempDirectory "om-wave-probe-held" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        held = tmp </> "held"
        bunKey = mkPackageKey "dev-lang" "bun-bin"
    bunPath <- seedBunBin overlay "1.1.0"
    let git args = callProcess "git" (["-C", overlay, "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false"] <> args)
    git ["init", "-q"]
    git ["add", "."]
    git ["commit", "-q", "-m", "seed"]
    initGitDir assets
    createDirectoryIfMissing True dist
    ev <- newIORef []
    let ebuilds = [Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath]
        entries = groupNewest ebuilds
        session =
          GateSessionCfg
            { gscSmokeOps =
                failingProbeOps
                  { soProbe = \ty -> do
                      -- Fail only once the unit has renamed its ebuild.
                      let renamed = overlay </> "dev-lang" </> "bun-bin" </> "bun-bin-1.2.0.ebuild"
                          waitRename = doesFileExist renamed >>= \done -> if done then pure () else threadDelay 5000 >> waitRename
                      waitRename
                      soProbe failingProbeOps ty
                  },
              gscRunUnit = \_ _ -> pure (GatePassed [] []),
              gscObservable = \_ _ -> pure ObserveAll,
              gscDependencies = \_ -> pure (Right []),
              gscAroundWait = \_ _ act -> act
            }
    deps0 <- baseSpine overlay assets dist (commitRecorder ev) releaseMissing 2 preflightOk
    let deps = deps0 {usdWithGate = withGateSession session, usdHeldRoot = held}
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right res ->
        case [m | ApplyHardFail k m _ _ <- usrOutcomes res, k == bunKey] of
          msg : _ -> do
            assertTrue "names the sandbox" ("sandboxes cannot be enforced" `T.isInfixOf` msg)
            assertTrue ("names the held entry: " <> T.unpack msg) ("held in" `T.isInfixOf` msg)
          [] -> assertFailure ("expected bun-bin to hard-fail, got " <> show (usrOutcomes res))
    events <- readIORef ev
    assertEq "no commit" [] events
    oldBack <- doesFileExist bunPath
    newGone <- not <$> doesFileExist (overlay </> "dev-lang" </> "bun-bin" </> "bun-bin-1.2.0.ebuild")
    assertTrue "rolled back to HEAD" (oldBack && newGone)
    runs <- doesDirectoryExist held
    assertTrue "held entry written" runs

testInterruptHolds :: IO ()
testInterruptHolds =
  withSystemTempDirectory "om-wave-interrupt" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        held = tmp </> "held"
    bunPath <- seedBunBin overlay "1.1.0"
    grokPath <- seedGrok overlay "0.2.99"
    runId <- newRunId
    let git args = callProcess "git" (["-C", overlay, "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false"] <> args)
    git ["init", "-q"]
    git ["add", "."]
    git ["commit", "-q", "-m", "seed"]
    initGitDir assets
    createDirectoryIfMissing True dist
    started <- newChan
    blocked <- newEmptyMVar
    removed <- newIORef []
    ev <- newIORef []
    let ebuilds =
          [ Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath,
            Ebuild "dev-util" "grok-build-bin" "0.2.99" grokPath
          ]
        entries = groupNewest ebuilds
        smokeCfg =
          SmokeContainerCfg
            runId
            (Owner 1 Nothing)
            "ci:smoke"
            "ci:tree"
            (SnapshotMount overlay Nothing)
            Nothing
            1000
            1
            []
            CacheOff
            defaultEffectivePriority
            Native
            ""
            plainTeardown
        docker request = do
          out <- case prMode request of
            ExecCmd "docker" ["rm", "-f", name] ->
              atomicModifyIORef' removed (\names -> (name : names, "" :: String))
            ExecCmd "docker" ("inspect" : _) -> pure "true\n"
            _ -> pure ""
          pure (ProcessResult ExitSuccess out "")
        blocking =
          passThroughGate
            { ghGate = \request -> do
                let key = grKey request
                    eb =
                      if key == mkPackageKey "dev-lang" "bun-bin"
                        then Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath
                        else Ebuild "dev-util" "grok-build-bin" "0.2.99" grokPath
                    run = SmokeRun key eb (parseEbuildVersion (case grIdentity request of GatePV pv -> pv; GatePrune -> ebuildVersion eb)) "amd64" Nothing Nothing LanguagesDefault
                result <- withSmokeContainer noopMetrics productionCgroupRoots docker smokeCfg run $ \_ -> do
                  writeChan started (smokeContainerName smokeCfg run)
                  takeMVar blocked
                either (fail . T.unpack) pure result
            }
        fetch src = case src of
          Http {} -> pure (Right (parseEbuildVersion "0.2.101"))
          _ -> fetchBunLatest src
    deps0 <- baseSpine overlay assets dist (commitRecorder ev) releaseMissing 2 preflightOk
    let deps = deps0 {usdRunId = runId, usdFetcher = fetching fetch, usdWithGate = \_ _ k -> k blocking (pure Nothing), usdHeldRoot = held}
    withAsync (runUpdatePhases deps entries ebuilds entries) $ \running -> do
      starts <- timeout 5000000 ((,) <$> readChan started <*> readChan started)
      case starts of
        Nothing -> assertFailure "both gate containers should start"
        Just (a, b) -> do
          cancel running
          assertEq "both containers cleaned" (sort [a, b]) . sort =<< readIORef removed
    assertEq "no commit" [] =<< readIORef ev
    forM_ [("dev-lang", "bun-bin-1.2.0", bunPath), ("dev-util", "grok-build-bin-0.2.101", grokPath)] $ \(category, atom, original) -> do
      meta <- TIO.readFile (held </> runId </> category </> atom </> "held.json")
      assertTrue "reason interrupted" ("\"interrupted\"" `T.isInfixOf` meta)
      assertTrue "original ebuild restored" =<< doesFileExist original
      assertEq "proposed ebuild removed" False =<< doesFileExist (takeDirectory original </> atom <> ".ebuild")

-- | The incident of 2026-12-22, seen from the @update@ it hit: another
-- program removes the container of @dev-lang/bun-bin@'s prefix run during its
-- package step, so the run's own removal finds one in progress. That unit is
-- held as a container failure; @dev-util/grok-build-bin@, gated once the
-- removal is over, still starts its containers and is committed.
testContainerRemovedOutside :: IO ()
testContainerRemovedOutside =
  withSystemTempDirectory "om-wave-container-gone" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        held = tmp </> "held"
        bunKey = mkPackageKey "dev-lang" "bun-bin"
        grokKey = mkPackageKey "dev-util" "grok-build-bin"
    bunPath <- seedBunBin overlay "1.1.0"
    grokPath <- seedGrok overlay "0.2.99"
    runId <- newRunId
    let git args = callProcess "git" (["-C", overlay, "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false"] <> args)
    git ["init", "-q"]
    git ["add", "."]
    git ["commit", "-q", "-m", "seed"]
    initGitDir assets
    createDirectoryIfMissing True dist
    ev <- newIORef []
    calls <- newIORef []
    victim <- newIORef Nothing
    listings <- newIORef (0 :: Int)
    removalOver <- newEmptyMVar
    clock <- newIORef 0
    warnings <- newIORef []
    cacheState <- newCacheState
    deps0 <- baseSpine overlay assets dist (commitRecorder ev) releaseMissing 2 preflightOk
    let ebuilds =
          [ Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath,
            Ebuild "dev-util" "grok-build-bin" "0.2.99" grokPath
          ]
        entries = groupNewest ebuilds
        teardown =
          (updateTeardown (usdShutdown deps0) (\w -> modifyIORef' warnings (<> [w])))
            { removalClock =
                RemovalClock {rcNow = readIORef clock, rcDelay = \us -> atomicModifyIORef' clock (\t -> (t + fromIntegral us * 1000, ()))}
            }
        succeeded out = ProcessResult ExitSuccess out ""
        refused = ProcessResult (ExitFailure 1) ""
        docker request = case prMode request of
          ExecCmd "docker" args -> do
            atomicModifyIORef' calls (\cs -> (args : cs, ()))
            gone <- readIORef victim
            let onVictim = maybe False (`elem` args) gone
            case args of
              "exec" : _
                | not onVictim,
                  "--usepkg=n" `elem` args,
                  name : _ <- [a | a <- args, "bun-bin" `isInfixOf` a, "mndz-smoke-" `isInfixOf` a, "prefix" `isInfixOf` a] -> do
                    writeIORef victim (Just name)
                    pure (ProcessResult (ExitFailure 137) "" "")
                | onVictim -> pure (refused "container is not running")
              "inspect" : _ -> pure (if onVictim then refused "Error: No such object" else succeeded "true\n")
              ["rm", "-f", name] | onVictim -> pure (refused ("removal of container " <> name <> " is already in progress"))
              "ps" : _ -> do
                n <- atomicModifyIORef' listings (\n -> (n + 1, n))
                if n < 3 then pure (succeeded (maybe "" (<> "\n") gone)) else tryPutMVar removalOver () >> pure (succeeded "")
              _ -> pure (succeeded "")
          _ -> pure (succeeded "")
        smokeCfg =
          SmokeContainerCfg runId (Owner 1 Nothing) "ci:smoke" "ci:tree" (SnapshotMount overlay Nothing) Nothing 1000 1 [] CacheOff defaultEffectivePriority Native "" teardown
        definition = smokeDef (check "version" (step (const (argv ["tool", "--version"])) (exitsWith 0)) []) []
        ops = failingProbeOps {soProbe = \_ -> pure (Right ())}
        unit =
          UnitGateCfg
            { ugRunner = productionCommandRunner,
              ugOverlay = overlay,
              ugWorkDir = tmp </> "work",
              ugArch = "amd64",
              ugCeilings = \_ _ -> pure (Right Map.empty),
              ugTechnique = const (Just GitMvAndManifest),
              ugDefinition = const (Just definition),
              ugLogsDir = tmp </> "logs",
              ugMetrics = noopMetrics,
              ugRun = \mount progress cache ty run def dir -> do
                when (srKey run == grokKey) $
                  assertEq "the removal ends" (Just ()) =<< timeout 20000000 (readMVar removalOver)
                let cfg = smokeCfg {sccOverlay = mount, sccType = ty, sccCache = cache}
                started <- withSmokeContainer noopMetrics productionCgroupRoots docker cfg run $ \container ->
                  performRun container cfg cacheState (srKey run) def run dir (progress (runAtom run))
                either (runNotStarted dir) pure started
            }
        session =
          GateSessionCfg
            { gscSmokeOps = ops,
              gscRunUnit = runUnitGate unit ops,
              gscObservable = \_ _ -> pure ObserveAll,
              gscDependencies = \_ -> pure (Right []),
              gscAroundWait = \_ _ act -> act
            }
        fetch src = case src of
          Http {} -> pure (Right (parseEbuildVersion "0.2.101"))
          _ -> fetchBunLatest src
        deps = deps0 {usdRunId = runId, usdFetcher = fetching fetch, usdWithGate = withGateSession session, usdHeldRoot = held}
    result <- runUpdatePhases deps entries ebuilds entries
    outcomes <- either (assertFailure . ("spine failed: " <>) . T.unpack) (pure . usrOutcomes) result
    case [m | ApplyHardFail k m _ _ <- outcomes, k == bunKey] of
      [msg] -> do
        assertTrue ("a container failure: " <> T.unpack msg) ("smoke gate failed: " `T.isPrefixOf` msg && "[prefix]: fail: container" `T.isInfixOf` msg)
        assertTrue "names the interrupted step" ("container stopped during build" `T.isInfixOf` msg)
      _ -> assertFailure ("expected bun-bin to fail once, got " <> show outcomes)
    meta <- TIO.readFile (held </> runId </> "dev-lang" </> "bun-bin-1.2.0" </> "held.json")
    assertTrue "held as container" ("\"container\"" `T.isInfixOf` meta && "fail: container" `T.isInfixOf` meta)
    assertTrue ("grok-build-bin passes: " <> show outcomes) (null [() | ApplyHardFail k _ _ _ <- outcomes, k == grokKey])
    commits <- readIORef ev
    assertEq "one commit" 1 (length commits)
    assertTrue "of grok-build-bin" (all ("grok-build-bin" `T.isInfixOf`) commits)
    assertEq "the removal was confirmed" [] =<< readIORef warnings
    created <- (\cs -> length [() | "create" : _ <- cs]) <$> readIORef calls
    assertEq "two containers per unit, no replacement" 4 created

-- | The @signal-handling@ scenario "Second Ctrl-C during container
-- cleanup": press 1 while the unit is gated, press 2 while its smoke
-- container's removal blocks. The removal is abandoned, the unit is still
-- held, and stopping ends as @skipped-cleanup@. Presses are driven through
-- the shutdown state as the signal handler drives them.
testSecondPressSkipsCleanup :: IO ()
testSecondPressSkipsCleanup =
  withSystemTempDirectory "om-wave-second-press" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        held = tmp </> "held"
    bunPath <- seedBunBin overlay "1.1.0"
    runId <- newRunId
    let git args = callProcess "git" (["-C", overlay, "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false"] <> args)
    git ["init", "-q"]
    git ["add", "."]
    git ["commit", "-q", "-m", "seed"]
    initGitDir assets
    createDirectoryIfMissing True dist
    started <- newEmptyMVar
    removing <- newEmptyMVar
    removalEnded <- newEmptyMVar
    never <- newEmptyMVar :: IO (MVar ())
    gateNever <- newEmptyMVar
    deps0 <- baseSpine overlay assets dist cleanGit releaseMissing 1 preflightOk
    let sd = usdShutdown deps0
        ebuilds = [Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath]
        entries = groupNewest ebuilds
        smokeCfg =
          SmokeContainerCfg
            runId
            (Owner 1 Nothing)
            "ci:smoke"
            "ci:tree"
            (SnapshotMount overlay Nothing)
            Nothing
            1000
            1
            []
            CacheOff
            defaultEffectivePriority
            Native
            ""
            plainTeardown {runTeardown = guardTeardown sd}
        docker request = do
          out <- case prMode request of
            ExecCmd "docker" ["rm", "-f", _] ->
              (putMVar removing () >> readMVar never >> pure "")
                `finally` putMVar removalEnded ()
            ExecCmd "docker" ("inspect" : _) -> pure "true\n"
            _ -> pure ""
          pure (ProcessResult ExitSuccess out "")
        blocking =
          passThroughGate
            { ghGate = \request -> do
                let eb = Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath
                    run = SmokeRun (grKey request) eb (parseEbuildVersion "1.2.0") "amd64" Nothing Nothing LanguagesDefault
                result <- withSmokeContainer noopMetrics productionCgroupRoots docker smokeCfg run $ \_ -> do
                  putMVar started ()
                  readMVar gateNever
                either (fail . T.unpack) pure result
            }
        deps = deps0 {usdRunId = runId, usdWithGate = \_ _ k -> k blocking (pure Nothing), usdHeldRoot = held}
    withAsync (runUpdatePhases deps entries ebuilds entries) $ \running -> do
      ready <- timeout 5000000 (takeMVar started)
      assertEq "the gate container started" (Just ()) ready
      _ <- registerPress sd SigInt
      throwTo (asyncThreadId running) UserInterrupt
      inRemoval <- timeout 5000000 (takeMVar removing)
      assertEq "the container's removal started" (Just ()) inRemoval
      _ <- registerPress sd SigInt
      setHurry sd
      ended <- timeout 5000000 (waitCatch running)
      case ended of
        Nothing -> assertFailure "the run did not stop after the second press"
        Just (Right r) -> assertFailure ("expected an interrupt, got " <> show (fmap usrOutcomes r))
        Just (Left e) -> assertEq "interrupted" (Just UserInterrupt) (fromException e)
      abandoned <- timeout 1000000 (takeMVar removalEnded)
      assertEq "the removal was abandoned" (Just ()) abandoned
    meta <- TIO.readFile (held </> runId </> "dev-lang" </> "bun-bin-1.2.0" </> "held.json")
    assertTrue "reason interrupted" ("\"interrupted\"" `T.isInfixOf` meta)
    assertTrue "original ebuild restored" =<< doesFileExist bunPath
    assertEq "proposed ebuild removed" False =<< doesFileExist (takeDirectory bunPath </> "bun-bin-1.2.0.ebuild")
    outcome <- shutdownOutcome sd
    assertEq "cleanup skipped" ShutdownSkippedCleanup outcome

-- | One press while @dev-lang/bun-bin@ is gated, with the panel drawing:
-- its row goes @stopping@, then @holding@, then a retained @held@ row, and
-- the message naming the held entry reaches the logger only once no panel
-- is active.
testInterruptRows :: IO ()
testInterruptRows =
  withSystemTempDirectory "om-wave-rows" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        held = tmp </> "held"
    bunPath <- seedBunBin overlay "1.1.0"
    runId <- newRunId
    let git args = callProcess "git" (["-C", overlay, "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false"] <> args)
    git ["init", "-q"]
    git ["add", "."]
    git ["commit", "-q", "-m", "seed"]
    initGitDir assets
    createDirectoryIfMissing True dist
    started <- newEmptyMVar
    gateNever <- newEmptyMVar
    panelActive <- newIORef (pure False)
    logged <- newIORef []
    hold <- mkLogHold
    let record msg = do
          active <- join (readIORef panelActive)
          modifyIORef' logged (<> [(msgText msg, active)])
    pcfg0 <- mkProgressConfig True ColorOff hold (holdingLogger hold (LogAction record))
    panelOut <- openFile (tmp </> "panel") WriteMode
    writeIORef panelActive (isJust <$> readIORef (pcPanelCtrl pcfg0))
    (_, evs) <- withRecorded $ \m -> do
      deps0 <- baseSpine overlay assets dist cleanGit releaseMissing 1 preflightOk
      let sd = usdShutdown deps0
          ebuilds = [Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath]
          entries = groupNewest ebuilds
          docker request =
            pure $ case prMode request of
              ExecCmd "docker" ("inspect" : _) -> ProcessResult ExitSuccess "true\n" ""
              _ -> ProcessResult ExitSuccess "" ""
          smokeCfg =
            SmokeContainerCfg runId (Owner 1 Nothing) "ci:smoke" "ci:tree" (SnapshotMount overlay Nothing) Nothing 1000 1 [] CacheOff defaultEffectivePriority Native "" plainTeardown
          blocking =
            passThroughGate
              { ghGate = \request -> do
                  let eb = Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath
                      run = SmokeRun (grKey request) eb (parseEbuildVersion "1.2.0") "amd64" Nothing Nothing LanguagesDefault
                  result <- withSmokeContainer noopMetrics productionCgroupRoots docker smokeCfg run $ \_ -> do
                    putMVar started ()
                    readMVar gateNever
                  either (fail . T.unpack) pure result
              }
          deps =
            deps0
              { usdRunId = runId,
                usdWithGate = \_ _ k -> k blocking (pure Nothing),
                usdHeldRoot = held,
                usdProgress = pcfg0 {pcHandle = panelOut, pcMetrics = m}
              }
      withAsync (runUpdatePhases deps entries ebuilds entries) $ \running -> do
        ready <- timeout 5000000 (takeMVar started)
        assertEq "the gate container started" (Just ()) ready
        -- What the signal handler does for a first press.
        Just n <- registerPress sd SigInt
        notifyPress sd n
        throwTo (asyncThreadId running) UserInterrupt
        ended <- timeout 5000000 (waitCatch running)
        assertTrue "the run stopped" (isJust ended)
    hClose panelOut
    let bun = String "dev-lang/bun-bin"
        steps = [name | (_, _, "step", attrs) <- spanStarts evs, KM.lookup "package" attrs == Just bun, Just (String name) <- [KM.lookup "step" attrs]]
        endReason e = case field "attrs" e of
          Just (Object attrs) -> KM.lookup "reason" attrs
          _ -> Nothing
        packageEnds = [e | e <- evs, evKind e == "span_end", endReason e == Just (String "held: interrupted")]
    assertEq "stopping, then holding" ["stopping", "holding"] (drop (length steps - 2) steps)
    assertEq "a retained held row" 1 (length packageEnds)
    messages <- readIORef logged
    let heldLines = [(t, active) | (t, active) <- messages, "dev-lang/bun-bin: " `T.isPrefixOf` t]
    assertTrue "the held entry is named" (not (null heldLines))
    assertTrue "only after the panel cleared" (not (any snd heldLines))

isPVGate :: GateIdentity -> Bool
isPVGate = \case
  GatePV _ -> True
  GatePrune -> False

testGatePrereqsFail :: IO ()
testGatePrereqsFail =
  withSystemTempDirectory "om-wave-prereqs" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    initGitDir assets
    createDirectoryIfMissing True dist
    let ebuilds = [Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath]
        entries = groupNewest ebuilds
    deps0 <- baseSpine overlay assets dist cleanGit releaseMissing 2 preflightOk
    let deps = deps0 {usdGatePrereqs = pure (Left "smoke needs Docker Engine 28.0 or newer (image mounts); this engine is 27.5.1")}
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertTrue "names 28.0" ("28.0" `T.isInfixOf` err)
      Right res -> assertFailure ("expected a refusal, got " <> show (usrOutcomes res))
    stillOld <- doesFileExist bunPath
    assertTrue "not mutated" stillOld

-- | Prune-only work counts as work: the smoke prerequisites are checked, and
-- fail, before the prune deletes anything.
testGatePrereqsFailPruneOnly :: IO ()
testGatePrereqsFailPruneOnly =
  withSystemTempDirectory "om-wave-prune-prereqs" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    let extra = takeDirectory ralphPath </> "ralph-tui-0.9.0.ebuild"
    TIO.writeFile extra ralphEbuildBody
    writeMatchingCachesForPackage overlay "dev-util" "ralph-tui" (takeDirectory ralphPath)
    initGitDir assets
    createDirectoryIfMissing True dist
    let ralphEbuilds = [Ebuild "dev-util" "ralph-tui" "1.0.0" ralphPath, Ebuild "dev-util" "ralph-tui" "0.9.0" extra]
        ebuilds = Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath : ralphEbuilds
        entries = filter ((== mkPackageKey "dev-util" "ralph-tui") . peKey) (groupNewest ebuilds)
    deps0 <- baseSpine overlay assets dist cleanGit releaseRalphReuse 2 preflightOk
    let deps =
          deps0
            { usdFetcher = \case
                GitHub "oven-sh" "bun" _ -> pure (Right (fetched (parseEbuildVersion "1.1.0")))
                _ -> pure (Right (fetched (parseEbuildVersion "1.0.0"))),
              usdGatePrereqs = pure (Left "smoke needs Docker Engine 28.0 or newer (image mounts); this engine is 27.5.1")
            }
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertTrue "names 28.0" ("28.0" `T.isInfixOf` err)
      Right res -> assertFailure ("expected a refusal, got " <> show (usrOutcomes res))
    assertTrue "extra ebuild not deleted" =<< doesFileExist extra

-- | Records SSH push-URL checks and sync calls.
data PublishTrace = PublishTrace
  { ptTargets :: IORef [FilePath],
    ptPushUrls :: IORef [FilePath],
    ptSyncs :: IORef [FilePath],
    ptFingerprints :: IORef Int
  }

tracedPublish :: PublishTrace -> (FilePath -> UpstreamSync) -> UpdateSpineDeps -> UpdateSpineDeps
tracedPublish t state deps =
  deps
    { usdResolveOverlay = \root -> do
        modifyIORef' (ptTargets t) (++ [root])
        usdResolveOverlay deps root,
      usdGitPushUrl = \root -> do
        modifyIORef' (ptPushUrls t) (++ [root])
        usdGitPushUrl deps root,
      usdUpstreamSync = sync,
      usdOverlaySync = \dir target -> do
        assertEq "synced target" testOverlayTarget target
        sync dir,
      usdSshOps =
        (usdSshOps deps)
          { saoFingerprint = \p -> do
              modifyIORef' (ptFingerprints t) (+ 1)
              saoFingerprint (usdSshOps deps) p
          }
    }
  where
    sync dir = do
      modifyIORef' (ptSyncs t) (++ [dir])
      pure (Right (state dir))

newPublishTrace :: IO PublishTrace
newPublishTrace = PublishTrace <$> newIORef [] <*> newIORef [] <*> newIORef [] <*> newIORef 0

testGitMvOnlyPreparesSsh :: IO ()
testGitMvOnlyPreparesSsh =
  withSystemTempDirectory "om-wave-gitmv-ssh" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    initGitDir assets
    createDirectoryIfMissing True dist
    let ebuilds = [Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath]
        entries = groupNewest ebuilds
    t <- newPublishTrace
    deps0 <- baseSpine overlay assets dist cleanGit releaseMissing 2 preflightOk
    result <- runUpdatePhases (tracedPublish t (const SyncInSync) deps0) entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right res -> do
        assertTrue "bun-bin succeeded" (any (\case ApplySuccess k _ _ -> k == mkPackageKey "dev-lang" "bun-bin"; _ -> False) (usrOutcomes res))
        urls <- readIORef (ptPushUrls t)
        assertEq "no assets URL lookup" [] urls
        assertEq "resolved only the overlay target" [overlay] =<< readIORef (ptTargets t)
        fps <- readIORef (ptFingerprints t)
        assertTrue "SSH key prepared" (fps > 0)
        syncs <- readIORef (ptSyncs t)
        assertEq "only the overlay synced" [overlay] syncs

-- Exercise preflight through the GitMv-only path, which cannot look up an
-- assets push URL to explain an overlay offer check.
testOverlayTargetRefusesEarly :: IO ()
testOverlayTargetRefusesEarly =
  withSystemTempDirectory "om-wave-invalid-upstream" $ \tmp -> do
    let overlay = tmp </> "ov"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    createDirectoryIfMissing True dist
    let ebuilds = [Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath]
        entries = groupNewest ebuilds
    deps0 <- baseSpine overlay (tmp </> "assets") dist cleanGit releaseMissing 2 preflightOk
    let deps =
          deps0
            { usdSshOps = sshOk {saoFileExists = \_ -> assertFailure "SSH setup after target refusal"},
              usdPrepareSigning = \_ _ _ _ -> assertFailure "signing after target refusal"
            }
    forM_ ["detached HEAD", "no upstream", "split URLs", "multiple URLs", "mirror mode"] $ \reason -> do
      result <- runUpdatePhases deps {usdResolveOverlay = \_ -> pure (Left reason)} entries ebuilds entries
      assertEq "target error returned" (Left reason) result
    assertTrue "original ebuild stays in place" =<< doesFileExist bunPath

testOverlayUpstreamOffer :: IO ()
testOverlayUpstreamOffer =
  withSystemTempDirectory "om-wave-upstream-offer" $ \tmp -> do
    let overlay = tmp </> "ov"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    createDirectoryIfMissing True dist
    let ebuilds = [Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath]
        entries = groupNewest ebuilds
    deps0 <- baseSpine overlay (tmp </> "assets") dist cleanGit releaseMissing 2 preflightOk
    events <- newIORef ([] :: [String])
    let deps =
          deps0
            { usdGitPushUrl = \_ -> assertFailure "GitMv-only work must not look up origin",
              usdCommandRunner = \req -> do
                case prMode req of
                  ExecCmd "ssh" args -> modifyIORef' events (++ [unwords args])
                  _ -> pure ()
                offerMismatchRunner req,
              usdSshOps = sshOk {saoListTokens = modifyIORef' events (++ ["agent"]) >> saoListTokens sshOk},
              usdOverlaySync = \_ _ -> modifyIORef' events (++ ["sync"]) >> pure (Left "stop after preflight")
            }
        exercise url = runUpdatePhases deps {usdResolveOverlay = \_ -> pure (Right testOverlayTarget {otEndpoint = url})} entries ebuilds entries
    assertEq "SSH reaches sync" (Left "overlay sync check failed: stop after preflight") =<< exercise "git@github.com:org/overlay.git"
    assertEq "upstream SSH offer before readiness and fetch" ["-G -l git github.com", "agent", "sync"] =<< readIORef events
    writeIORef events []
    assertEq "web reaches sync" (Left "overlay sync check failed: stop after preflight") =<< exercise "https://github.com/org/overlay.git"
    assertEq "web upstream skips the offer query" ["agent", "sync"] =<< readIORef events
    writeIORef events []
    exercise "git@git.example:org/overlay.git" >>= \case
      Right res -> assertTrue "unsupported endpoint is named" (any (\case ApplyHardFail _ msg _ _ -> "git@git.example:org/overlay.git" `T.isInfixOf` msg; _ -> False) (usrOutcomes res))
      Left err -> assertFailure (T.unpack err)
    assertEq "unsupported endpoint stops before agent readiness or fetch" [] =<< readIORef events

testOverlayFetchRefusesEarly :: IO ()
testOverlayFetchRefusesEarly =
  withSystemTempDirectory "om-wave-upstream-fetch" $ \tmp -> do
    let overlay = tmp </> "ov"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    createDirectoryIfMissing True dist
    let ebuilds = [Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath]
        entries = groupNewest ebuilds
    deps0 <- baseSpine overlay (tmp </> "assets") dist cleanGit releaseMissing 2 preflightOk
    let deps =
          deps0
            { usdOverlaySync = \_ _ -> pure (Left "couldn't find remote ref refs/heads/stable"),
              usdPrepareSigning = \_ _ _ _ -> assertFailure "signing after failed fetch"
            }
    assertEq
      "missing destination stops preflight"
      (Left "overlay sync check failed: couldn't find remote ref refs/heads/stable")
      =<< runUpdatePhases deps entries ebuilds entries

testNothingToDoNoSshNoFetch :: IO ()
testNothingToDoNoSshNoFetch =
  withSystemTempDirectory "om-wave-nothing" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.2.0"
    initGitDir assets
    createDirectoryIfMissing True dist
    let ebuilds = [Ebuild "dev-lang" "bun-bin" "1.2.0" bunPath]
        entries = groupNewest ebuilds
    t <- newPublishTrace
    deps0 <- baseSpine overlay assets dist cleanGit releaseMissing 2 preflightOk
    let deps = (tracedPublish t (const (SyncAhead "main" "origin/main" (1, ["x"]))) deps0) {usdSshIdentity = Nothing}
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right res -> assertTrue "no hard fail" (null [() | ApplyHardFail {} <- usrOutcomes res])
    assertEq "no target lookup" [] =<< readIORef (ptTargets t)
    assertEq "no push URL check" [] =<< readIORef (ptPushUrls t)
    assertEq "no sync fetch" [] =<< readIORef (ptSyncs t)
    assertEq "no SSH key work" 0 =<< readIORef (ptFingerprints t)

testOverlayDivergenceFailsBeforeMutation :: IO ()
testOverlayDivergenceFailsBeforeMutation =
  withSystemTempDirectory "om-wave-ahead" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    initGitDir assets
    createDirectoryIfMissing True dist
    let ebuilds = [Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath]
        entries = groupNewest ebuilds
    t <- newPublishTrace
    commits <- newIORef (0 :: Int)
    deps0 <-
      baseSpine overlay assets dist cleanGit {goAddAndCommit = \_ _ _ -> modifyIORef' commits (+ 1) >> pure (Right ())} releaseMissing 2 preflightOk
    let local = (1, ["abc1234 hand-made change"])
        remote = (1, ["def5678 upstream change"])
        cases =
          [ (SyncAhead "main" "upstream/stable" local, "ahead of upstream/stable", ["abc1234"]),
            (SyncBehind "main" "upstream/stable" remote, "behind upstream/stable", ["def5678"]),
            (SyncDiverged "main" "upstream/stable" local remote, "diverged from upstream/stable", ["abc1234", "def5678"])
          ]
    forM_ cases $ \(state, diagnostic, ids) -> do
      result <- runUpdatePhases (tracedPublish t (const state) deps0) entries ebuilds entries
      case result of
        Left err -> do
          assertTrue "names sync state" (diagnostic `T.isInfixOf` err)
          forM_ ids $ \oid -> assertTrue "names the commit" (oid `T.isInfixOf` err)
        Right res -> assertFailure ("expected a refusal, got " <> show (usrOutcomes res))
    stillOld <- doesFileExist bunPath
    assertTrue "ebuild not renamed" stillOld
    assertEq "no commit" 0 =<< readIORef commits

-- | One recorded @update@ of bun-bin 1.1.0 (1.2.0 is out), ending as the
-- executable ends it: a refusal or a failed outcome throws its reason.
-- Returns the footer and whether the old ebuild is still in place.
recordedUpdate :: (UpdateSpineDeps -> UpdateSpineDeps) -> IO (Event, Bool)
recordedUpdate change =
  withSystemTempDirectory "om-wave-recorded" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    initGitDir assets
    createDirectoryIfMissing True dist
    let ebuilds = [Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath]
        entries = groupNewest ebuilds
    deps <- change <$> baseSpine overlay assets dist cleanGit releaseMissing 2 preflightOk
    (_, evs) <- recordRun (\_ -> pure (pure ())) $ \m ->
      runUpdatePhases deps {usdProgress = (usdProgress deps) {pcMetrics = m}} entries ebuilds entries >>= \case
        Left err -> throwIO (RunFailure err)
        Right res -> do
          setCount m "packages.failed" (ocFailed (outcomeCounts (usrOutcomes res)))
          forM_ (failureReason (usrOutcomes res)) (throwIO . RunFailure)
    (,) <$> footerOf evs <*> doesFileExist bunPath

assertFooter :: T.Text -> T.Text -> Event -> IO ()
assertFooter outcome phase footer = do
  assertEq "outcome" (Just (String outcome)) (field "outcome" footer)
  assertEq "status" (Just (Number 1)) (field "exit_status" footer)
  assertEq "last phase" (Just (String phase)) (field "last_phase" footer)

testRecordedSyncRefusal :: IO ()
testRecordedSyncRefusal = do
  let local = (3, ["abc1234 one", "bcd2345 two", "cde3456 three"])
  (footer, untouched) <- recordedUpdate $ \deps -> deps {usdOverlaySync = \_ _ -> pure (Right (SyncAhead "master" "origin/master" local))}
  assertFooter "early-exit" "mutate" footer
  case field "reason" footer of
    Just (String why) -> forM_ ["branch master", "ahead of origin/master", "3 commits", "abc1234 one", "cde3456 three"] $ \part ->
      assertTrue ("reason has " <> T.unpack part) (part `T.isInfixOf` why)
    other -> assertFailure ("no reason: " <> show other)
  assertTrue "no ebuild changed" untouched

testRecordedSigningFailure :: IO ()
testRecordedSigningFailure = do
  (footer, untouched) <- recordedUpdate $ \deps -> deps {usdPrepareSigning = \_ _ _ _ -> pure (Left "cannot unlock the signing key")}
  assertFooter "early-exit" "mutate" footer
  assertEq "reason" (Just (String "cannot unlock the signing key")) (field "reason" footer)
  assertEq "not a failed package" (Just (Number 0)) (failedCount footer)
  assertTrue "no ebuild changed" untouched

testRecordedPackageFailure :: IO ()
testRecordedPackageFailure = do
  (footer, _) <- recordedUpdate $ \deps -> deps {usdEbuildRunner = \_ _ _ -> pure (Left "fetch failed")}
  assertFooter "failed" "mutate" footer
  assertEq "reason" (Just (String "1 package failed: dev-lang/bun-bin")) (field "reason" footer)
  assertEq "one failed package" (Just (Number 1)) (failedCount footer)
  -- Planning fails for every package and nothing refuses the run.
  (planned, _) <- recordedUpdate $ \deps -> deps {usdFetcher = \_ -> pure (Left "upstream is down")}
  assertFooter "failed" "mutate" planned
  assertEq "names the package" (Just (String "1 package failed: dev-lang/bun-bin")) (field "reason" planned)

failedCount :: Event -> Maybe Value
failedCount footer = case field "counters" footer of
  Just (Object counters) -> KM.lookup "packages.failed" counters
  _ -> Nothing

testAssetsWorkSyncsBoth :: IO ()
testAssetsWorkSyncsBoth =
  withSystemTempDirectory "om-wave-sync-both" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.2.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    let ebuilds =
          [ Ebuild "dev-lang" "bun-bin" "1.2.0" bunPath,
            Ebuild "dev-util" "ralph-tui" "1.0.0" ralphPath
          ]
        entries = groupNewest ebuilds
    t <- newPublishTrace
    deps0 <- baseSpine overlay assets dist cleanGit releaseRalphReuse 2 preflightOk
    let behindAssets dir = if dir == assets then SyncBehind "main" "origin/main" (1, ["def5678 upstream"]) else SyncInSync
    result <- runUpdatePhases (tracedPublish t behindAssets deps0) entries ebuilds entries
    syncs <- readIORef (ptSyncs t)
    assertEq "overlay then assets" [overlay, assets] syncs
    urls <- readIORef (ptPushUrls t)
    assertEq "assets URL looked up via origin" [assets] urls
    assertEq "resolved only the overlay target" [overlay] =<< readIORef (ptTargets t)
    case result of
      Left err -> assertTrue "names the assets worktree" ("assets worktree branch main is behind" `T.isInfixOf` err)
      Right res -> assertFailure ("expected a refusal, got " <> show (usrOutcomes res))

testReuseOnlyNeverEnsure :: IO ()
testReuseOnlyNeverEnsure =
  withSystemTempDirectory "om-wave-reuse-only" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    -- bun-bin already at fetched latest; ralph reuses release assets.
    bunPath <- seedBunBin overlay "1.2.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    let ebuilds =
          [ Ebuild "dev-lang" "bun-bin" "1.2.0" bunPath,
            Ebuild "dev-util" "ralph-tui" "1.0.0" ralphPath
          ]
        entries = groupNewest ebuilds
    nEnsure <- newIORef (0 :: Int)
    nAdd <- newIORef (0 :: Int)
    deps0 <-
      baseSpine overlay assets dist cleanGit releaseRalphReuse 2 preflightOk
    let deps =
          deps0
            { usdEnsureImage = const (countingEnsure nEnsure),
              usdSshOps =
                sshOk
                  { saoSshAdd = \_ -> do
                      atomicModifyIORef' nAdd (\n -> (n + 1, ()))
                      pure (Left "should not add")
                  }
            }
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right _ -> do
        n <- readIORef nEnsure
        assertEq "reuse-only never ensures" 0 n
        adds <- readIORef nAdd
        assertEq "assets stub reuses without ssh-add" 0 adds

-- | Assets work with no configured key hard-fails and does not @ssh-add@.
testOmittedSshIdentitySkipsAdd :: IO ()
testOmittedSshIdentitySkipsAdd =
  withSystemTempDirectory "om-wave-ssh-omit" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.2.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    let ebuilds =
          [ Ebuild "dev-lang" "bun-bin" "1.2.0" bunPath,
            Ebuild "dev-util" "ralph-tui" "1.0.0" ralphPath
          ]
        entries = groupNewest ebuilds
    nAdd <- newIORef (0 :: Int)
    deps0 <-
      baseSpine overlay assets dist cleanGit releaseRalphReuse 2 preflightOk
    let deps =
          deps0
            { usdSshIdentity = Nothing,
              usdSshOps =
                sshOk
                  { saoSshAdd = \_ -> do
                      atomicModifyIORef' nAdd (\n -> (n + 1, ()))
                      pure (Right ())
                  }
            }
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed closed as Left: " <> T.unpack err
      Right res -> do
        let msgs = [m | ApplyHardFail _ m _ _ <- usrOutcomes res]
        assertTrue
          "omitted key names ssh-identity"
          (any ("ssh-identity" `T.isInfixOf`) msgs)
        adds <- readIORef nAdd
        assertEq "omitted key does not ssh-add" 0 adds

-- | A configured path that is not a file fails before a prompt.
testMissingSshIdentitySkipsAdd :: IO ()
testMissingSshIdentitySkipsAdd =
  withSystemTempDirectory "om-wave-ssh-missing" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        missing = "/no/such/ssh-identity"
    bunPath <- seedBunBin overlay "1.2.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    let ebuilds =
          [ Ebuild "dev-lang" "bun-bin" "1.2.0" bunPath,
            Ebuild "dev-util" "ralph-tui" "1.0.0" ralphPath
          ]
        entries = groupNewest ebuilds
    nAdd <- newIORef (0 :: Int)
    deps0 <-
      baseSpine overlay assets dist cleanGit releaseRalphReuse 2 preflightOk
    let deps =
          deps0
            { usdSshIdentity = Just missing,
              usdSshOps =
                sshOk
                  { saoFileExists = \_ -> pure False,
                    saoSshAdd = \_ -> do
                      atomicModifyIORef' nAdd (\n -> (n + 1, ()))
                      pure (Right ())
                  }
            }
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed closed as Left: " <> T.unpack err
      Right res -> do
        let msgs = [m | ApplyHardFail _ m _ _ <- usrOutcomes res]
        assertTrue
          "missing file names the path"
          (any (T.pack missing `T.isInfixOf`) msgs)
        adds <- readIORef nAdd
        assertEq "missing file does not ssh-add" 0 adds

-- | Restricted GitHub offer set that does not match the configured key.
testOfferMismatchSkipsAdd :: IO ()
testOfferMismatchSkipsAdd =
  withSystemTempDirectory "om-wave-ssh-offer" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        configured = "/tmp/configured-ssh-key"
        offered = "/home/mndz/.ssh/keys/shanty_github_id"
    bunPath <- seedBunBin overlay "1.2.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    let ebuilds =
          [ Ebuild "dev-lang" "bun-bin" "1.2.0" bunPath,
            Ebuild "dev-util" "ralph-tui" "1.0.0" ralphPath
          ]
        entries = groupNewest ebuilds
    nAdd <- newIORef (0 :: Int)
    nAgent <- newIORef (0 :: Int)
    deps0 <-
      baseSpine overlay assets dist cleanGit releaseRalphReuse 2 preflightOk
    let deps =
          deps0
            { usdGitPushUrl =
                \_ -> pure (Right "git@github.com:alice/overlay-assets.git"),
              usdCommandRunner = offerMismatchRunner,
              usdSshOps =
                sshOk
                  { saoSshAdd = \_ -> do
                      atomicModifyIORef' nAdd (\n -> (n + 1, ()))
                      pure (Right ()),
                    saoStartAgent = do
                      atomicModifyIORef' nAgent (\n -> (n + 1, ()))
                      pure (Left "should not start"),
                    saoFingerprint = \path ->
                      pure $
                        if path == configured
                          then Right "SHA256:configured"
                          else Right "SHA256:other"
                  }
            }
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed closed as Left: " <> T.unpack err
      Right res -> do
        let msgs = [m | ApplyHardFail _ m _ _ <- usrOutcomes res]
        assertEq "only the ssh hard-fail" 1 (length (usrOutcomes res))
        assertTrue
          "uses the SSH setup hard-fail"
          (any ("SSH agent setup failed" `T.isInfixOf`) msgs)
        assertTrue
          "names the configured key"
          (any (T.pack configured `T.isInfixOf`) msgs)
        assertTrue
          "names the offered key"
          (any (T.pack offered `T.isInfixOf`) msgs)
        adds <- readIORef nAdd
        assertEq "offer mismatch does not ssh-add" 0 adds
        agents <- readIORef nAgent
        assertEq "offer mismatch does not start an agent" 0 agents

offerMismatchRunner :: CommandRunner
offerMismatchRunner req =
  case prMode req of
    ExecCmd "git" ["-C", _, "config", "--get", "core.sshCommand"] ->
      pure
        ProcessResult
          { prExitCode = ExitFailure 1,
            prStdout = "",
            prStderr = ""
          }
    ExecCmd "ssh" ["-G", "-l", "git", "github.com"] ->
      pure
        ProcessResult
          { prExitCode = ExitSuccess,
            prStdout =
              "identitiesonly yes\nidentityfile /home/mndz/.ssh/keys/shanty_github_id\n",
            prStderr =
              "Pseudo-terminal will not be allocated because stdin is not a terminal.\n"
          }
    other ->
      pure
        ProcessResult
          { prExitCode = ExitFailure 1,
            prStdout = "",
            prStderr = "unexpected " <> show other
          }

testFailedReEnsureKeepsCommit :: IO ()
testFailedReEnsureKeepsCommit =
  withSystemTempDirectory "om-wave-ensure-fail" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    let (entries, ebuilds) = mkEntries bunPath ralphPath
    deps0 <-
      baseSpine overlay assets dist cleanGit releaseMissing 2 preflightOk
    let deps = deps0 {usdEnsureImage = const failingEnsure}
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right res -> do
        let bunKey = mkPackageKey "dev-lang" "bun-bin"
            ralphKey = mkPackageKey "dev-util" "ralph-tui"
            outs = usrOutcomes res
        assertTrue
          "bun-bin success kept"
          (any (\case ApplySuccess k _ _ -> k == bunKey; _ -> False) outs)
        case [m | ApplyHardFail k m _ _ <- outs, k == ralphKey] of
          (msg : _) ->
            assertTrue "ralph ensure fail" ("ensure failed" `T.isInfixOf` msg)
          [] -> assertFailure "expected ralph hard-fail at re-ensure"
        exists <-
          doesFileExist
            (overlay </> "dev-lang" </> "bun-bin" </> "bun-bin-1.2.0.ebuild")
        assertTrue "bun-bin commit/rename remains" exists

testSecondEnsureAfterBunBin :: IO ()
testSecondEnsureAfterBunBin =
  withSystemTempDirectory "om-wave-second-ensure" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    let (entries, ebuilds) = mkEntries bunPath ralphPath
    nEnsure <- newIORef (0 :: Int)
    deps0 <-
      baseSpine overlay assets dist cleanGit releaseMissing 2 preflightOk
    let deps = deps0 {usdEnsureImage = const (countingEnsure nEnsure)}
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right res -> do
        let bunKey = mkPackageKey "dev-lang" "bun-bin"
            outs = usrOutcomes res
        assertTrue
          "bun-bin success"
          (any (\case ApplySuccess k _ _ -> k == bunKey; _ -> False) outs)
        n <- readIORef nEnsure
        assertEq "one t0 ensure; no second after bun-bin commit" 1 n

seedDolt :: FilePath -> IO FilePath
seedDolt overlay = do
  let pkgDir = overlay </> "dev-db" </> "dolt"
      name = "dolt-1.0.0.ebuild"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile (pkgDir </> name) "EAPI=8\nKEYWORDS=\"~amd64\"\n"
  TIO.writeFile (pkgDir </> "Manifest") "DIST dolt 1\n"
  writeMatchingCachesForPackage overlay "dev-db" "dolt" pkgDir
  pure (pkgDir </> name)

seedGrok :: FilePath -> T.Text -> IO FilePath
seedGrok overlay ver = do
  let pkgDir = overlay </> "dev-util" </> "grok-build-bin"
      name = "grok-build-bin-" <> T.unpack ver <> ".ebuild"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile
    (pkgDir </> name)
    "EAPI=8\nKEYWORDS=\"~amd64\"\n"
  TIO.writeFile (pkgDir </> "Manifest") "DIST grok 1\n"
  writeMatchingCachesForPackage overlay "dev-util" "grok-build-bin" pkgDir
  pure (pkgDir </> name)

dirtyIfPathContains :: T.Text -> GitOps
dirtyIfPathContains needle =
  cleanGit
    { goPathsDirty = \_ paths ->
        pure $
          Right
            (any (\p -> needle `T.isInfixOf` T.pack p) paths)
    }

testDirtyBunBinFailsUpdateDolt :: IO ()
testDirtyBunBinFailsUpdateDolt =
  withSystemTempDirectory "om-wave-dirty-dolt" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    _bunPath <- seedBunBin overlay "1.1.0"
    doltPath <- seedDolt overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    nEnsure <- newIORef (0 :: Int)
    let ebuilds = [Ebuild "dev-db" "dolt" "1.0.0" doltPath]
        entries = groupNewest ebuilds
    deps0 <-
      baseSpine
        overlay
        assets
        dist
        (dirtyIfPathContains "bun-bin")
        releaseMissing
        2
        preflightOk
    modifyMVar_ (dpoGoCeilingsCache (usdDepsPlanOps deps0)) (\_ -> pure (Just (dualArchGoCeilings (Just "1.26.3") (Just "1.26.5"))))
    let deps =
          deps0
            { usdEnsureImage = const (countingEnsure nEnsure),
              usdRecordedToolchains = pure emptyFloors {nfBun = Just "1.1.0"},
              usdFetcher = \_ -> pure (Right (fetched (parseEbuildVersion "1.0.1"))),
              usdDepsPlanOps =
                (usdDepsPlanOps deps0)
                  { dpoListVersions = \src -> pure (Right (taggedVersions src (map parseEbuildVersion ["1.0.1", "1.0.0"]))),
                    dpoFetchGoMod = \_ -> pure (FileBody "module x\ngo 1.26.3\n")
                  }
            }
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> do
        assertTrue "names bun-bin" ("dev-lang/bun-bin" `T.isInfixOf` err)
        assertTrue "restore/finish" ("restore or finish" `T.isInfixOf` err)
      Right _ -> assertFailure "expected dirty preflight hard-fail"
    n <- readIORef nEnsure
    assertEq "no ensure after dirty bun-bin" 0 n
    still <- doesFileExist doltPath
    assertTrue "dolt not mutated" still

testDirtySelectedPackageFails :: IO ()
testDirtySelectedPackageFails =
  withSystemTempDirectory "om-wave-dirty-sel" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    nEnsure <- newIORef (0 :: Int)
    let (entries, ebuilds) = mkEntries bunPath ralphPath
    deps0 <-
      baseSpine
        overlay
        assets
        dist
        (dirtyIfPathContains "ralph-tui")
        releaseMissing
        2
        preflightOk
    let deps = deps0 {usdEnsureImage = const (countingEnsure nEnsure)}
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err ->
        assertTrue "names ralph" ("ralph-tui" `T.isInfixOf` err)
      Right _ -> assertFailure "expected dirty selected package to fail"
    n <- readIORef nEnsure
    assertEq "no ensure" 0 n

testOverlayRootDirtOk :: IO ()
testOverlayRootDirtOk =
  withSystemTempDirectory "om-wave-readme-dirt" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    initGitDir assets
    createDirectoryIfMissing True dist
    nEnsure <- newIORef (0 :: Int)
    let ebuilds = [Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath]
        entries = groupNewest ebuilds
    deps0 <-
      baseSpine
        overlay
        assets
        dist
        (dirtyIfPathContains "README")
        releaseMissing
        2
        preflightOk
    let deps = deps0 {usdEnsureImage = const (countingEnsure nEnsure)}
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err ->
        assertFailure $
          "README-only dirt should not fail preflight: " <> T.unpack err
      Right res -> do
        let bunKey = mkPackageKey "dev-lang" "bun-bin"
        assertTrue
          "bun-bin proceeded"
          ( any
              ( \case
                  ApplySuccess k _ _ -> k == bunKey
                  ApplyHardFail k _ _ _ -> k == bunKey
                  ApplySoftSkip k _ -> k == bunKey
              )
              (usrOutcomes res)
          )
        n <- readIORef nEnsure
        assertEq "GitMv-only no ensure" 0 n

-- Observe real grant changes with two withheld consumers and an
-- independent worker. Use draw notifications rather than sleeps.
testProviderFrames :: IO ()
testProviderFrames = do
  cfg <- disabledProgress
  pool <- newReadyPool noopMetrics 2
  frames <- newChan
  let io =
        defaultPanelIO
          { pioTerminalSize = pure (Just (TerminalSize 16 140)),
            pioDrawFrame = \_ _ frame -> writeChan frames (T.pack frame) >> pure (length (lines frame)),
            pioClearLines = \_ _ -> pure (),
            pioDelay = const (threadDelay 1000)
          }
      await fragments = do
        frame <- readChan frames
        if all (`T.isInfixOf` frame) fragments then pure frame else await fragments
      bun = mkPackageKey "dev-lang" "bun-bin"
      ralph = mkPackageKey "dev-util" "ralph-tui"
      hk = mkPackageKey "dev-util" "hk"
      independent = mkPackageKey "dev-util" "grok-build-bin"
      exercise = withApplyProgressIO io pool cfg {pcEnabled = True} 4 $ \mh -> do
        mhWait mh ralph "waiting on dev-lang/bun-bin"
        mhWait mh hk "waiting on dev-util/usage"
        mhWait mh bun "waiting on materialize image"
        withReadyStep pool (Just independent) OrdinaryStep $ do
          mhStart mh independent
          mhStatus mh independent "independent work"
          withAsync
            ( withReadyStep pool Nothing UnlocksWork $ observeImage True pool False $ \report -> do
                forM_ report $ \send -> send 4 6 "building image" Nothing
                frame <- await ["4/6", "waiting on dev-lang/bun-bin", "waiting on dev-util/usage", "independent work"]
                assertEq "image and independent grant" 2 (T.count "RUNNING" frame)
            )
            wait
          mhWait mh bun "waiting for an execution slot"
          frame <- await ["waiting for an execution slot", "waiting on dev-lang/bun-bin"]
          assertTrue "image row removed before delayed commit" (not ("building image" `T.isInfixOf` frame))
          mhSuccess mh bun
          mhWait mh ralph "waiting for an execution slot"
          after <- await ["1/4", "waiting for an execution slot", "waiting on dev-util/usage"]
          assertTrue "only released consumer advances" (not ("waiting on dev-lang/bun-bin" `T.isInfixOf` after))
          observeImage True pool True $ \_ -> void (await ["node-gyp bootstrap image"])
          void (await ["independent work", "1/2 jobs"])
      ensureOnly = withApplyProgressIO io pool cfg {pcEnabled = True} 0 $ \_ -> do
        started <- newEmptyMVar
        stop <- newEmptyMVar
        withAsync (withReadyStep pool Nothing UnlocksWork $ observeImage True pool False $ \_ -> putMVar started () >> takeMVar stop) $ \worker -> do
          takeMVar started
          frame <- await ["Image preparation", "materialize image"]
          assertTrue "no fictitious package total" (not ("0/1 [" `T.isInfixOf` frame))
          cancel worker
          void (await ["Image preparation", "0/2 jobs"])
  assertEq "provider transitions settle" (Just ()) =<< timeout 5000000 (exercise >> ensureOnly)

testEnsureWaitsForBunBinManifest :: IO ()
testEnsureWaitsForBunBinManifest =
  withSystemTempDirectory "om-wave-manifest-gate" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        bunMan = overlay </> "dev-lang" </> "bun-bin" </> "Manifest"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    sawReady <- newIORef False
    let delayedEbuild pkgDir name = do
          threadDelay 150_000
          fakeEbuildRun pkgDir name
        gatedEnsure _lock _floors = do
          man <- TIO.readFile bunMan
          writeIORef sawReady ("bun-bin-1.2.0" `T.isInfixOf` man)
          pure (Right EnsureSkipped)
        (entries, ebuilds) = mkEntries bunPath ralphPath
    deps0 <-
      baseSpine overlay assets dist cleanGit releaseMissing 2 preflightOk
    let deps =
          deps0
            { usdEbuildRunner = const delayedEbuild,
              usdEnsureImage = const gatedEnsure
            }
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right _ -> do
        ready <- readIORef sawReady
        assertTrue "ensure saw Manifest DIST for new bun-bin PV" ready

testGrokBuildBinOverlapsEnsure :: IO ()
testGrokBuildBinOverlapsEnsure =
  withSystemTempDirectory "om-wave-grok-overlap" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    grokPath <- seedGrok overlay "0.2.99"
    initGitDir assets
    createDirectoryIfMissing True dist
    grokUnblock <- newEmptyMVar
    ensureStarted <- newIORef False
    let blockGrok pkgDir name =
          if "grok-build-bin" `T.isInfixOf` T.pack name
            then do
              takeMVar grokUnblock
              fakeEbuildRun pkgDir name
            else fakeEbuildRun pkgDir name
        overlappingEnsure _ _ = do
          writeIORef ensureStarted True
          putMVar grokUnblock ()
          pure (Right EnsureSkipped)
        fetchMix src = case src of
          GitHub "oven-sh" "bun" _ ->
            pure (Right (parseEbuildVersion "1.2.0"))
          Http {} ->
            pure (Right (parseEbuildVersion "0.2.101"))
          _ ->
            pure (Left "unexpected fetch")
        ebuilds =
          [ Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath,
            Ebuild "dev-util" "ralph-tui" "1.0.0" ralphPath,
            Ebuild "dev-util" "grok-build-bin" "0.2.99" grokPath
          ]
        entries = groupNewest ebuilds
    deps0 <-
      baseSpine overlay assets dist cleanGit releaseMissing 2 preflightOk
    let deps =
          deps0
            { usdFetcher = fetching fetchMix,
              usdEbuildRunner = const blockGrok,
              usdEnsureImage = const overlappingEnsure
            }
    raced <-
      race
        (threadDelay 15_000_000)
        (runUpdatePhases deps entries ebuilds entries)
    case raced of
      Left () ->
        assertFailure
          "deadlock: ensure likely waited on grok-build-bin Manifest"
      Right (Left err) ->
        assertFailure $ "spine failed: " <> T.unpack err
      Right (Right _) -> do
        started <- readIORef ensureStarted
        assertTrue "ensure started (did not wait on grok-build-bin)" started

testT0EnsureHypoBunFloor :: IO ()
testT0EnsureHypoBunFloor =
  withSystemTempDirectory "om-wave-hypo-floor" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.3.14"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    floorsRef <- newIORef (Nothing :: Maybe NeededFloors)
    let recordFloors _lock floors = do
          writeIORef floorsRef (Just floors)
          pure (Right EnsureSkipped)
        fetch14 src = case src of
          GitHub "oven-sh" "bun" _ ->
            pure (Right (parseEbuildVersion "1.4.0"))
          _ -> fetchBunLatest src
        bunEngines14 _o _r _p pv =
          pure $
            Right $
              Readable $
                minimumBunProbe $
                  case pv of
                    "1.0.0" -> "1.3.14"
                    "1.5.0" -> "1.4.0"
                    _ -> "1.0.0"
        ebuilds =
          [ Ebuild "dev-lang" "bun-bin" "1.3.14" bunPath,
            Ebuild "dev-util" "ralph-tui" "1.0.0" ralphPath
          ]
        entries = groupNewest ebuilds
    deps0 <-
      baseSpine overlay assets dist cleanGit releaseMissing 2 preflightOk
    ops <- liveBunOps overlay
    let ops14 = ops {dpoFetchBunEngines = bunEngines14}
        deps =
          deps0
            { usdFetcher = fetching fetch14,
              usdDepsPlanOps = ops14,
              usdEnsureImage = const recordFloors
            }
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right _ -> do
        mf <- readIORef floorsRef
        case mf of
          Nothing -> assertFailure "expected t0 ensure to run"
          Just floors ->
            assertEq "hypo bun floor is remote 1.4.0" (Just "1.4.0") (nfBun floors)

-- | Capture every run counter a spine run sets.
counterCapture :: IO (Metrics, IORef [(T.Text, Value)])
counterCapture = do
  counters <- newIORef []
  pure (noopMetrics {mSetCounter = \name value -> modifyIORef' counters (<> [(name, value)])}, counters)

lastCounter :: T.Text -> IORef [(T.Text, Value)] -> IO (Maybe Value)
lastCounter name ref = lookup name . reverse <$> readIORef ref

-- | The image counter a bun-bin and ralph-tui run records when the final
-- ensure returns @ensureResult@.
imageCounterFor :: Either T.Text EnsureOutcome -> IO (Maybe Value)
imageCounterFor ensureResult =
  withSystemTempDirectory "om-wave-image-counter" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.3.14"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    (metrics, counters) <- counterCapture
    let ebuilds =
          [ Ebuild "dev-lang" "bun-bin" "1.3.14" bunPath,
            Ebuild "dev-util" "ralph-tui" "1.0.0" ralphPath
          ]
        entries = groupNewest ebuilds
    deps0 <- baseSpine overlay assets dist cleanGit releaseMissing 2 preflightOk
    let deps =
          deps0
            { usdProgress = (usdProgress deps0) {pcMetrics = metrics},
              usdEnsureImage = \_ _ _ -> pure ensureResult
            }
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure ("spine failed: " <> T.unpack err)
      Right _ -> lastCounter "image" counters

testImageCounter :: IO ()
testImageCounter = do
  assertEq "a failed ensure" (Just (String "failed")) =<< imageCounterFor (Left "docker build failed")
  assertEq "a built image" (Just (String "built")) =<< imageCounterFor (Right EnsureBuilt)
  assertEq "a reused image" (Just (String "reused")) =<< imageCounterFor (Right EnsureSkipped)

testSafetyAssertMismatch :: IO ()
testSafetyAssertMismatch =
  withSystemTempDirectory "om-wave-safety-assert" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    let revertAfterCommit _root paths _msg = do
          if any (\p -> "bun-bin" `T.isInfixOf` T.pack p) paths
            then do
              let bunDir = overlay </> "dev-lang" </> "bun-bin"
              renameFile
                (bunDir </> "bun-bin-1.2.0.ebuild")
                (bunDir </> "bun-bin-1.1.0.ebuild")
              pure (Right ())
            else pure (Right ())
        gitOps = cleanGit {goAddAndCommit = revertAfterCommit}
        ebuildReuse pkgDir name = do
          let base = T.pack (takeBaseName name)
              tarball = base <> "-deps.tar.xz"
              digests = hashBytes bunAssetBytes
          TIO.writeFile
            (pkgDir </> "Manifest")
            ( "DIST "
                <> tarball
                <> " 1 SHA512 "
                <> digestSHA512 digests
                <> "\n"
            )
          pure (Right ())
        (entries, ebuilds) = mkEntries bunPath ralphPath
    deps0 <-
      baseSpine overlay assets dist gitOps releaseRalphReuse 2 preflightOk
    let deps = deps0 {usdEbuildRunner = const ebuildReuse}
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right res -> do
        let ralphKey = mkPackageKey "dev-util" "ralph-tui"
            bunKey = mkPackageKey "dev-lang" "bun-bin"
            outs = usrOutcomes res
        assertTrue
          "bun-bin success"
          (any (\case ApplySuccess k _ _ -> k == bunKey; _ -> False) outs)
        case [m | ApplyHardFail k m _ _ <- outs, k == ralphKey] of
          (msg : _) -> do
            assertTrue "names bun-bin" ("dev-lang/bun-bin" `T.isInfixOf` msg)
            assertTrue "names planned PV" ("1.2.0" `T.isInfixOf` msg)
            assertTrue "names overlay PV" ("1.1.0" `T.isInfixOf` msg)
            assertTrue "not mutated" ("not mutated" `T.isInfixOf` msg)
          [] -> assertFailure "expected ralph safety-assert hard-fail"
        still <- doesFileExist ralphPath
        assertTrue "ralph overlay not rewritten" still

testHypoPlanNotCachedUnderOldBunBin :: IO ()
testHypoPlanNotCachedUnderOldBunBin =
  withSystemTempDirectory "om-wave-hypo-cache" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    (cache, _) <- openCheckCacheAt getCurrentTime (Just (tmp </> "check-cache")) (CacheTtl (60 * 60)) False overlay
    bunFp <-
      withNewTreeLock $ \tree ->
        computeFingerprintFromDir
          tree
          (GitHub "oven-sh" "bun" "bun-v")
          (overlay </> "dev-lang" </> "bun-bin")
          "bun-bin"
    ralphFp <-
      withNewTreeLock $ \tree ->
        computeFingerprintFromDir
          tree
          (GitHub "subsy" "ralph-tui" "v")
          (overlay </> "dev-util" </> "ralph-tui")
          "ralph-tui"
    let (entries, ebuilds) = mkEntries bunPath ralphPath
        ralphKey = mkPackageKey "dev-util" "ralph-tui"
    deps0 <-
      baseSpine overlay assets dist cleanGit releaseMissing 2 preflightOk
    let deps =
          deps0
            { usdCheckCache = cache,
              usdEnsureImage = const failingEnsure
            }
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right _ -> do
        hit <- lookupDeps cache ralphKey ralphFp (Just bunFp)
        assertEq
          "no 1.2.0 hypo plan under bun-bin 1.1.0 fingerprint"
          Nothing
          hit

seedQlot :: FilePath -> T.Text -> IO FilePath
seedQlot overlay ver = do
  let pkgDir = overlay </> "dev-lisp" </> "qlot"
      name = "qlot-" <> T.unpack ver <> ".ebuild"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile
    (pkgDir </> name)
    "EAPI=8\nKEYWORDS=\"~amd64\"\n"
  TIO.writeFile (pkgDir </> "Manifest") ("DIST qlot-" <> ver <> ".tar.gz 1\n")
  writeMatchingCachesForPackage overlay "dev-lisp" "qlot" pkgDir
  pure (pkgDir </> name)

autolithEbuildBody :: T.Text
autolithEbuildBody =
  T.unlines
    [ "EAPI=8",
      "KEYWORDS=\"~amd64\"",
      "BDEPEND=\">=dev-lisp/sbcl-2.6.4\"",
      "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/autolith-${PV}/autolith-${PV}-deps.tar.xz\""
    ]

seedAutolith :: FilePath -> IO FilePath
seedAutolith overlay = do
  let pkgDir = overlay </> "dev-util" </> "autolith"
      pn = "autolith" :: T.Text
  createDirectoryIfMissing True pkgDir
  TIO.writeFile (pkgDir </> "autolith-0.17.2.ebuild") autolithEbuildBody
  TIO.writeFile
    (pkgDir </> "Manifest")
    ("DIST " <> T.pack (depsTarballName pn "0.17.2") <> " 1 SHA512 deadbeef\n")
  writeMatchingCachesForPackage overlay "dev-util" pn pkgDir
  pure (pkgDir </> "autolith-0.17.2.ebuild")

liveAutolithOps :: FilePath -> IO DepsPlanOps
liveAutolithOps overlay = do
  base <- liveBunOps overlay
  modifyMVar_ (dpoSbclCeilingsCache base) (\_ -> pure (Just waveSbclCeilings))
  pure
    base
      { dpoFetchSbclVersion = \_ _ _ _ -> pure (FileBody "2.6.4\n"),
        dpoListVersions = \src -> case src of
          GitHub "luciusmagn" "autolith" _ ->
            pure (Right (taggedVersions src (map parseEbuildVersion ["0.18.0", "0.17.2"])))
          _ -> dpoListVersions base src
      }

fetchAutolithAndQlot :: UpdateSource -> IO (Either T.Text EbuildVersion)
fetchAutolithAndQlot src = case src of
  GitHub "luciusmagn" "autolith" _ ->
    pure (Right (parseEbuildVersion "0.18.0"))
  GitHub "fukamachi" "qlot" _ ->
    pure (Right (parseEbuildVersion "1.8.5"))
  _ -> fetchBunLatest src

testDirtyQlotFailsAutolith :: IO ()
testDirtyQlotFailsAutolith =
  withSystemTempDirectory "om-wave-dirty-qlot" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    _qlotPath <- seedQlot overlay "1.8.4"
    autoPath <- seedAutolith overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    nEnsure <- newIORef (0 :: Int)
    let ebuilds = [Ebuild "dev-util" "autolith" "0.17.2" autoPath]
        entries = groupNewest ebuilds
    ops <- liveAutolithOps overlay
    deps0 <-
      baseSpine
        overlay
        assets
        dist
        (dirtyIfPathContains "qlot")
        releaseMissing
        2
        preflightOk
    let deps =
          deps0
            { usdEnsureImage = const (countingEnsure nEnsure),
              usdFetcher = fetching fetchAutolithAndQlot,
              usdDepsPlanOps = ops
            }
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> do
        assertTrue "names qlot" ("dev-lisp/qlot" `T.isInfixOf` err)
        assertTrue "restore/finish" ("restore or finish" `T.isInfixOf` err)
      Right _ -> assertFailure "expected dirty qlot preflight hard-fail"
    n <- readIORef nEnsure
    assertEq "no ensure after dirty qlot" 0 n
    still <- doesFileExist autoPath
    assertTrue "autolith not mutated" still

testQlotOnlyNeverEnsure :: IO ()
testQlotOnlyNeverEnsure =
  withSystemTempDirectory "om-wave-qlot-only" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    qlotPath <- seedQlot overlay "1.8.4"
    initGitDir assets
    createDirectoryIfMissing True dist
    nEnsure <- newIORef (0 :: Int)
    (metrics, counters) <- counterCapture
    let ebuilds = [Ebuild "dev-lisp" "qlot" "1.8.4" qlotPath]
        entries = groupNewest ebuilds
    deps0 <-
      baseSpine overlay assets dist cleanGit releaseMissing 2 preflightOk
    let deps =
          deps0
            { usdEnsureImage = const (countingEnsure nEnsure),
              usdFetcher = fetching fetchAutolithAndQlot,
              usdProgress = (usdProgress deps0) {pcMetrics = metrics}
            }
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right res -> do
        let qlotKey = mkPackageKey "dev-lisp" "qlot"
        assertTrue
          "qlot outcome"
          ( any
              ( \case
                  ApplySuccess k _ _ -> k == qlotKey
                  ApplyHardFail k _ _ _ -> k == qlotKey
                  _ -> False
              )
              (usrOutcomes res)
          )
        n <- readIORef nEnsure
        assertEq "qlot-only GitMv never ensures" 0 n
        assertEq "image counter" (Just (String "not-needed")) =<< lastCounter "image" counters

testEnsureWaitsForQlotManifestCommitNotDelayed :: IO ()
testEnsureWaitsForQlotManifestCommitNotDelayed =
  withSystemTempDirectory "om-wave-qlot-manifest" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        qlotMan = overlay </> "dev-lisp" </> "qlot" </> "Manifest"
    qlotPath <- seedQlot overlay "1.8.4"
    autoPath <- seedAutolith overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    sawMan <- newIORef False
    sawCommit <- newIORef False
    commits <- newIORef ([] :: [T.Text])
    let gitOps =
          cleanGit
            { goAddAndCommit = \_ paths _msg -> do
                atomicModifyIORef'
                  commits
                  (\cs -> (T.unwords (map T.pack paths) : cs, ()))
                pure (Right ())
            }
        delayedQlot pkgDir name = do
          when ("qlot" `T.isInfixOf` T.pack name) (threadDelay 150_000)
          fakeEbuildRun pkgDir name
        gatedEnsure _lock _floors = do
          man <- TIO.readFile qlotMan
          writeIORef sawMan ("qlot-1.8.5" `T.isInfixOf` man)
          cs <- readIORef commits
          writeIORef sawCommit (any ("qlot" `T.isInfixOf`) cs)
          pure (Right EnsureSkipped)
        ebuilds =
          [ Ebuild "dev-lisp" "qlot" "1.8.4" qlotPath,
            Ebuild "dev-util" "autolith" "0.17.2" autoPath
          ]
        entries = groupNewest ebuilds
    ops <- liveAutolithOps overlay
    deps0 <-
      baseSpine overlay assets dist gitOps releaseMissing 2 preflightOk
    let deps =
          deps0
            { usdEbuildRunner = const delayedQlot,
              usdEnsureImage = const gatedEnsure,
              usdFetcher = fetching fetchAutolithAndQlot,
              usdDepsPlanOps = ops
            }
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right _ -> do
        ready <- readIORef sawMan
        committed <- readIORef sawCommit
        assertTrue "ensure saw Manifest DIST for new qlot PV" ready
        assertTrue "qlot commit completed before ensure" committed

seedNodeGyp :: FilePath -> T.Text -> IO FilePath
seedNodeGyp overlay ver = do
  let pkgDir = overlay </> "dev-build" </> "node-gyp"
      name = "node-gyp-" <> T.unpack ver <> ".ebuild"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile
    (pkgDir </> name)
    "EAPI=8\nKEYWORDS=\"~amd64\"\n"
  TIO.writeFile (pkgDir </> "Manifest") ("DIST node-gyp-" <> ver <> ".tgz 1\n")
  writeMatchingCachesForPackage overlay "dev-build" "node-gyp" pkgDir
  pure (pkgDir </> name)

fetchRalphLatest :: UpdateSource -> IO (Either T.Text EbuildVersion)
fetchRalphLatest src = case src of
  GitHub "subsy" "ralph-tui" _ ->
    pure (Right (parseEbuildVersion "1.5.0"))
  _ -> fetchBunLatest src

testNodeGypImageStages :: Int -> EnsureOutcome -> IO ()
testNodeGypImageStages jobs finalImage = withSystemTempDirectory "om-node-gyp-bootstrap" $ \tmp -> do
  let overlay = tmp </> "ov"
      assets = tmp </> "assets"
      dist = tmp </> "dist"
      key = mkPackageKey "dev-build" "node-gyp"
      old = "13.0.0"
      new = "13.1.0"
      buildTag = case finalImage of
        EnsureBuilt -> "ci/bootstrap:node"
        EnsureSkipped -> "ci/materialize:current"
      archiveBytes = BS.pack [253, 55, 122, 88, 90, 0]
  ebuild <- seedNodeGyp overlay old
  TIO.appendFile
    ebuild
    "BDEPEND=\">=net-libs/nodejs-22.0.0[npm]\"\nSRC_URI=\"https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/node-gyp-${PV}/node-gyp-${PV}-deps.tar.xz\"\n"
  writeMatchingCachesForPackage overlay "dev-build" "node-gyp" (takeDirectory ebuild)
  initGitDir assets
  createDirectoryIfMissing True dist
  runId <- newRunId
  events <- newIORef ([] :: [String])
  let note event = atomicModifyIORef' events (\seen -> (seen <> [event], ()))
      result out = pure ProcessResult {prExitCode = ExitSuccess, prStdout = out, prStderr = ""}
      docker request = case prMode request of
        ExecCmd "docker" ("create" : args) -> do
          assertTrue "node-gyp uses bootstrap tag" (buildTag `elem` args)
          note "materialize"
          result "container-id\n"
        ExecCmd "docker" ("inspect" : _) -> result "true\n"
        ExecCmd "docker" args
          | "node" `elem` args && "--version" `elem` args -> result "v22.12.0\n"
          | "pack" `elem` args,
            work : _ <- drop 1 (dropWhile (/= "--pack-destination") args) ->
              BS.writeFile (work </> "node-gyp.tgz") "fixture" >> result ""
          | archive : _ <- drop 1 (dropWhile (/= "-cJf") args) ->
              BS.writeFile archive archiveBytes >> result ""
        _ -> result ""
      release = releaseMissing {roCreateReleaseWithAssets = \_ _ -> note "publish" >> pure (Right ())}
      ebuilds = [Ebuild "dev-build" "node-gyp" old ebuild]
  deps <- baseSpine overlay assets dist cleanGit release jobs preflightOk
  let plan = usdDepsPlanOps deps
      ceilings = (dualArchGoCeilings (Just "22.12.0") (Just "23.1.0")) {rcAtom = "net-libs/nodejs"}
  modifyMVar_ (dpoNodeCeilingsCache plan) (const (pure (Just ceilings)))
  let settings =
        deps
          { usdRunId = runId,
            usdFetcher = \_ -> pure (Right (fetched (parseEbuildVersion new))),
            usdDepsPlanOps =
              plan
                { dpoListVersions = listTagged (\_ -> pure (Right (map parseEbuildVersion [old, new]))),
                  dpoFetchNpmEngines = \_ _ -> pure (Right (EnginesMinimum "22.0.0"))
                },
            usdEnsureNodeGypBootstrap = \_ _ floors -> do
              assertEq "bootstrap only requires node" Nothing (nfNodeGyp floors)
              note "bootstrap"
              pure (Right buildTag),
            usdEnsureImage = \_ _ floors -> do
              assertEq "final image requires rewritten node-gyp" (Just new) (nfNodeGyp floors)
              assertTrue "updated md5-cache exists"
                =<< doesFileExist
                  (overlay </> "metadata" </> "md5-cache" </> "dev-build" </> "node-gyp-13.1.0")
              note "final"
              pure (Right finalImage),
            usdEbuildRunner = \_ dir _ -> do
              TIO.writeFile
                (dir </> "Manifest")
                ("DIST node-gyp-13.1.0-deps.tar.xz 6 SHA512 " <> digestSHA512 (hashBytes archiveBytes) <> "\n")
              pure (Right ()),
            usdMaterializeDockerRunner = Just docker
          }
      entries = groupNewest ebuilds
  completed <- timeout 5000000 (runUpdatePhases settings entries ebuilds entries)
  case completed of
    Just (Right done) ->
      assertTrue
        ("expected node-gyp success, got " <> show (usrOutcomes done))
        (any (\case ApplySuccess k _ _ -> k == key; _ -> False) (usrOutcomes done))
    _ -> assertFailure "node-gyp bootstrap did not complete"
  assertEq
    "provider publishes before final image can fetch its distfile"
    ["bootstrap", "materialize", "publish", "final"]
    =<< readIORef events

data BootstrapDiskCase = BootstrapAmple | BootstrapStall | BootstrapStallDirty | BootstrapRecovery
  deriving (Eq)

testBootstrapDiskAdmission :: BootstrapDiskCase -> IO ()
testBootstrapDiskAdmission scenario = withSystemTempDirectory "om-bootstrap-disk" $ \tmp -> do
  tempRoot <- resolveTempRoot
  finalImage <- resolveMaterializeImage
  runId <- newRunId
  let overlay = tmp </> "ov"
      assets = tmp </> "assets"
      dist = tmp </> "dist"
      workspace = runRootPath tempRoot runId
      holder = mkPackageKey "dev-util" "openspec"
      consumer = mkPackageKey "dev-util" "rulesync"
      independent = mkPackageKey "dev-util" "codex-acp"
      packageDir root = (root </>) . T.unpack . unPackageKey
      old = "13.0.0"
      new = "13.1.0"
      ample = 100 * 1024 * 1024 * 1024
      demand = estimateNeedBytes FullNpmBun Nothing
      shortage = demand - 1
      recovery = scenario == BootstrapRecovery
      stalled = scenario `elem` [BootstrapStall, BootstrapStallDirty]
      -- node-gyp's package cache differs from HEAD once it has failed.
      dirty = scenario == BootstrapStallDirty
      -- A refused node-gyp falls back to its version at HEAD.
      finalNodeGyp = if stalled then old else new
      archiveBytes = BS.pack [253, 55, 122, 88, 90, 0]
      archiveSize = fromIntegral (BS.length archiveBytes)
      reuseTag pn = pn <> "-" <> new
      seed cat pn extra = do
        let dir = overlay </> T.unpack cat </> T.unpack pn
            path = dir </> T.unpack (pn <> "-" <> old <> ".ebuild")
        createDirectoryIfMissing True dir
        TIO.writeFile path $
          "EAPI=8\nKEYWORDS=\"~amd64\"\nBDEPEND=\">=net-libs/nodejs-22.0.0[npm]\"\n"
            <> "SRC_URI=\"https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/"
            <> pn
            <> "-${PV}/"
            <> pn
            <> "-${PV}-deps.tar.xz\"\n"
            <> extra
        writeMatchingCachesForPackage overlay cat pn dir
        pure (Ebuild cat pn old path)
  ebuilds <-
    sequence
      [ seed "dev-build" "node-gyp" "",
        seed "dev-util" "openspec" "RDEPEND=\"dev-util/rulesync\"\n",
        seed "dev-util" "rulesync" "",
        seed "dev-util" "codex-acp" ""
      ]
  initGitDir assets
  createDirectoryIfMissing True dist
  holderWaiting <- newEmptyMVar
  independentReady <- newEmptyMVar
  diskWaiting <- newEmptyMVar
  armed <- newIORef False
  samples <- newIORef []
  events <- newIORef ([] :: [String])
  warnings <- newIORef ([] :: [T.Text])
  counters <- newIORef ([] :: [(T.Text, Value)])
  let note event = atomicModifyIORef' events (\seen -> (seen <> [event], ()))
      result out = pure ProcessResult {prExitCode = ExitSuccess, prStdout = out, prStderr = ""}
      docker request = case prMode request of
        ExecCmd "docker" ("create" : args) -> do
          if "ci/bootstrap:node" `elem` args
            then do
              when recovery $
                assertEq "independent staging cleaned before node-gyp starts" False
                  =<< doesDirectoryExist (packageDir workspace independent)
              note "node-gyp starts"
            else do
              assertTrue "uses final image" (finalImage `elem` args)
              note "consumer starts"
          result "container-id\n"
        ExecCmd "docker" ("inspect" : _) -> result "true\n"
        ExecCmd "docker" args
          | "node" `elem` args && "--version" `elem` args -> result "v22.12.0\n"
          | "pack" `elem` args,
            work : _ <- drop 1 (dropWhile (/= "--pack-destination") args) ->
              BS.writeFile (work </> "fixture.tgz") "fixture" >> result ""
          | archive : _ <- drop 1 (dropWhile (/= "-cJf") args) ->
              BS.writeFile archive archiveBytes >> result ""
        _ -> result ""
      release =
        releaseMissing
          { roGetReleaseByTag = \_ _ tag ->
              pure . Right $
                if tag `elem` map reuseTag ["openspec", "codex-acp"]
                  then Just (ReleaseInfo 1 tag [ReleaseAsset (tag <> "-deps.tar.xz") "https://example.test/asset" (Just archiveSize)])
                  else Nothing,
            roDownloadAsset = \_ dest -> BS.writeFile dest archiveBytes >> pure (Right ()),
            roCreateReleaseWithAssets = \meta _ -> do
              when (rmTag meta == reuseTag "node-gyp") (note "node-gyp publishes")
              pure (Right ())
          }
      disk =
        DiskSpaceProbe
          { dspDeviceId = \path -> pure (Right (if path == tempRoot then 1 else 2)),
            dspFreeBytes = \path -> do
              constrained <- readIORef armed
              if path /= tempRoot
                then pure (Right ample)
                else do
                  stillStaged <- doesDirectoryExist (packageDir workspace independent)
                  let free
                        | constrained && (stalled || (recovery && stillStaged)) = shortage
                        | constrained && recovery = shortage + archiveSize
                        | otherwise = ample
                  atomicModifyIORef' samples (\seen -> ((constrained, free) : seen, ()))
                  pure (Right free)
          }
      metrics =
        noopMetrics
          { mEnabled = True,
            mSetCounter = \name value -> modifyIORef' counters (<> [(name, value)]),
            mSpanStart = \name attrs -> do
              when
                (name == "slot.wait" && ("kind" .= ("disk" :: T.Text)) `elem` attrs && ("package" .= unPackageKey nodeGyp) `elem` attrs)
                ( do
                    firstWait <- isEmptyMVar diskWaiting
                    when firstWait $ do
                      assertTrue "disk wait observes the shortage" (("capacity" .= shortage) `elem` attrs)
                      note "node-gyp yields for disk"
                      putMVar diskWaiting ()
                )
              mSpanStart noopMetrics name attrs
          }
      cachePath key pv =
        maybe (fail "invalid fixture cache path") pure (md5CacheEntryPath overlay key pv)
      makeGate keys = do
        gate <-
          newGateScheduler
            GateConfig
              { gcSelected = Set.fromList keys,
                gcDependencies = \req -> case grIdentity req of
                  GatePV pv -> Right . md5CacheDependencies <$> (cachePath (grKey req) pv >>= TIO.readFile)
                  GatePrune -> pure (Right []),
                gcReady = pure (Right ()),
                gcObservable = \_ _ -> pure ObserveAll,
                gcRun = \req -> do
                  when (recovery && grKey req == independent && isPVGate (grIdentity req)) $ do
                    assertEq "independent staging can cover the shortage" (Right archiveSize)
                      =<< directoryTreeBytes (packageDir workspace independent)
                    putMVar independentReady ()
                    readMVar diskWaiting
                  pure (GatePassed [] []),
                gcAroundWait = \key reason resume -> do
                  when (key == holder && reason == WaitDependency consumer) $ do
                    bytes <- directoryTreeBytes (packageDir workspace holder)
                    assertEq "holder staging remains on disk at the dependency wait" (Right archiveSize) bytes
                    note "holder waits for consumer"
                    putMVar holderWaiting ()
                  resume
              }
        pure
          gate
            { ghTerminal = \key -> do
                ghTerminal gate key
                when (not recovery && key == independent) $
                  void (tryPutMVar independentReady ())
            }
  let cachePathspecs = drop 1 (imageProviderPaths nodeGyp)
      git = cleanGit {goPathsDirty = \_ paths -> pure (Right (dirty && any (`elem` cachePathspecs) paths))}
  deps <- baseSpine overlay assets dist git release 3 preflightOk
  let plan = usdDepsPlanOps deps
      ceilings = (dualArchGoCeilings (Just "22.12.0") (Just "23.1.0")) {rcAtom = "net-libs/nodejs"}
  modifyMVar_ (dpoNodeCeilingsCache plan) (const (pure (Just ceilings)))
  let settings =
        deps
          { usdRunId = runId,
            usdProgress =
              (usdProgress deps)
                { pcMetrics = metrics,
                  pcLogger = LogAction (\m -> modifyIORef' warnings (<> [msgText m]))
                },
            usdDiskProbe = disk,
            usdFetcher = \_ -> pure (Right (fetched (parseEbuildVersion new))),
            usdDepsPlanOps =
              plan
                { dpoListVersions = listTagged (\_ -> pure (Right (map parseEbuildVersion [old, new]))),
                  dpoFetchNpmEngines = \_ _ -> pure (Right (EnginesMinimum "22.0.0"))
                },
            usdWithGate = \_ keys action -> makeGate keys >>= \gate -> action gate (pure Nothing),
            usdEgencacheRunner = \req -> do
              written <- mockEgencacheWriteMatching req
              when (unPackageKey holder `elem` erAtoms req) $ do
                let dir = packageDir overlay holder
                body <- TIO.readFile (dir </> "openspec-13.1.0.ebuild")
                path <- cachePath holder new
                let dependencies = filter ("RDEPEND=" `T.isPrefixOf`) (T.lines body)
                TIO.appendFile path (T.unlines (map (T.filter (/= '"')) dependencies))
              pure written,
            usdEnsureNodeGypBootstrap = \_ _ _ -> do
              readMVar holderWaiting
              readMVar independentReady
              note "bootstrap returns"
              writeIORef armed True
              pure (Right "ci/bootstrap:node"),
            usdEnsureImage = \report _ floors -> do
              assertTrue "live final preparation reporter" (isJust report)
              forM_ report $ \send -> send 4 6 "building image" Nothing
              threadDelay 170000
              assertEq "final ensure sees node-gyp's version" (Just finalNodeGyp) (nfNodeGyp floors)
              assertTrue "final ensure sees node-gyp's cache" =<< (cachePath nodeGyp finalNodeGyp >>= doesFileExist)
              note "final ensure"
              pure (Right EnsureSkipped),
            usdEbuildRunner = \_ dir _ -> do
              let pn = T.pack (takeBaseName dir)
              TIO.writeFile (dir </> "Manifest") $
                "DIST " <> reuseTag pn <> "-deps.tar.xz 6 SHA512 " <> digestSHA512 (hashBytes archiveBytes) <> "\n"
              pure (Right ()),
            usdMaterializeDockerRunner = Just docker
          }
      entries = groupNewest ebuilds
  let capture = tmp </> "panel"
  completed <- withFile capture WriteMode $ \h ->
    timeout 5000000 (runUpdatePhases settings {usdProgress = (usdProgress settings) {pcEnabled = True, pcHandle = h}} entries ebuilds entries) `finally` removePathForcibly workspace
  panel <- TIO.readFile capture
  assertEq "only clean providers permit image execution" (not dirty) ("building image" `T.isInfixOf` panel)
  outcomes <- case completed of
    Just (Right done) -> pure (usrOutcomes done)
    Just (Left err) -> fail (T.unpack err)
    Nothing -> do
      seen <- readIORef events
      fail ("bootstrap disk admission timed out after " <> show seen)
  let successful = sort [key | ApplySuccess key _ _ <- outcomes]
      failures key = [msg | ApplyHardFail failed msg _ _ <- outcomes, key == failed]
  seenSamples <- reverse <$> readIORef samples
  seenWarnings <- readIORef warnings
  imageCounter <- lastCounter "image" counters
  let fallback = "materialize image: dev-build/node-gyp " <> new <> " failed; ensuring with " <> old <> " from HEAD"
  assertEq "image counter" (Just (String (if dirty then "failed" else "reused"))) imageCounter
  assertEq "fallback warning" (stalled && not dirty) (fallback `elem` seenWarnings)
  assertEq "preflight uses ample space" [(False, ample)] (take 1 seenSamples)
  assertEq
    "first temp probe after the bootstrap handshake"
    [(True, if stalled || recovery then shortage else ample)]
    (take 1 (dropWhile (not . fst) seenSamples))
  if stalled
    then do
      assertEq "holder and independent package succeed" (sort [holder, independent]) successful
      case (failures nodeGyp, failures consumer) of
        ([diagnostic], [consumerFailure]) -> do
          if dirty
            then do
              assertTrue ("consumer names node-gyp: " <> T.unpack consumerFailure) ("not started: the materialize image needs dev-build/node-gyp" `T.isInfixOf` consumerFailure)
              assertTrue ("consumer does not copy the stall: " <> T.unpack consumerFailure) (not ("disk admission stalled" `T.isInfixOf` consumerFailure))
            else
              -- The image is ensured; the consumer then reports its own stall.
              assertTrue
                ("consumer reports its own stall: " <> T.unpack consumerFailure)
                ("disk admission stalled for dev-util/rulesync needed by dev-util/openspec" `T.isInfixOf` consumerFailure)
          let ordered = ["dev-build/node-gyp", "materialize image", "dev-util/rulesync", "dev-util/openspec"]
              remaining = foldl (\rest piece -> rest >>= after piece) (Just diagnostic) ordered
              after piece msg =
                case T.breakOn piece msg of
                  (_, suffix) | T.null suffix -> Nothing
                  (_, suffix) -> Just (T.drop (T.length piece) suffix)
          assertTrue (T.unpack diagnostic) (isJust remaining)
          forM_
            [ T.pack tempRoot,
              "device 1",
              "free " <> T.pack (show shortage) <> " bytes",
              "outstanding 0 bytes",
              "additional demand " <> T.pack (show demand) <> " bytes",
              "retained 6 bytes",
              "dev-util/openspec 6 bytes"
            ]
            (\piece -> assertTrue (T.unpack diagnostic) (piece `T.isInfixOf` diagnostic))
        _ -> fail ("expected node-gyp and consumer failures: " <> show outcomes)
      assertEq
        "stall prevents node-gyp's materialization; a clean failure still ensures the image"
        (["holder waits for consumer", "bootstrap returns"] <> ["final ensure" | not dirty])
        =<< readIORef events
    else do
      assertEq ("all four packages succeed: " <> show outcomes) (sort [holder, consumer, independent, nodeGyp]) successful
      assertEq
        "bootstrap finishes before final ensure and consumer start"
        ( ["holder waits for consumer", "bootstrap returns"]
            <> ["node-gyp yields for disk" | recovery]
            <> ["node-gyp starts", "node-gyp publishes", "final ensure", "consumer starts"]
        )
        =<< readIORef events

testDirtyNodeGypFailsRalph :: IO ()
testDirtyNodeGypFailsRalph =
  withSystemTempDirectory "om-wave-dirty-node-gyp" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    _gypPath <- seedNodeGyp overlay "13.0.0"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    nEnsure <- newIORef (0 :: Int)
    let (entries, ebuilds) = mkEntries bunPath ralphPath
    ops <- liveBunOps overlay
    deps0 <-
      baseSpine
        overlay
        assets
        dist
        (dirtyIfPathContains "node-gyp")
        releaseMissing
        2
        preflightOk
    let deps =
          deps0
            { usdEnsureImage = const (countingEnsure nEnsure),
              usdFetcher = fetching fetchRalphLatest,
              usdDepsPlanOps = ops
            }
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> do
        assertTrue "names node-gyp" ("dev-build/node-gyp" `T.isInfixOf` err)
        assertTrue "restore/finish" ("restore or finish" `T.isInfixOf` err)
      Right _ -> assertFailure "expected dirty node-gyp preflight hard-fail"
    n <- readIORef nEnsure
    assertEq "no ensure after dirty node-gyp" 0 n
    still <- doesFileExist ralphPath
    assertTrue "ralph not mutated" still

sessionOps :: IORef Bool -> IORef [T.Text] -> GpgAgentOps
sessionOps warmed events =
  let logEv t = atomicModifyIORef' events (\xs -> (xs <> [t], ()))
   in GpgAgentOps
        { gaoGetSigningKey = \_ -> pure (Right "KEY"),
          gaoResolveKeygrip = \_ -> pure (Right (Keygrip "GRIP")),
          gaoKeyinfoCached = \_ _ -> do
            warm <- readIORef warmed
            pure (Right warm),
          gaoWarmKey = \_ _ _ -> do
            logEv "warm"
            writeIORef warmed True
            pure (Right ()),
          gaoControllingTty = pure (Just "/dev/pts/7"),
          gaoPauseUi = pure (),
          gaoResumeUi = pure (),
          gaoBuildSessionHome = \_ dest _ -> do
            createDirectoryIfMissing True dest
            pure (Right ()),
          gaoKillSessionAgent = \_ -> pure (),
          gaoStartSupervisor = \_ -> logEv "supervisor" >> pure (Right noopSupervisor),
          gaoReapSupervisor = \_ -> pure (),
          gaoRemoveSessionHome = removeDirectoryIfPresent,
          gaoAlertLoop = \_ _ -> pure (),
          gaoAlertInterval = 0
        }

removeDirectoryIfPresent :: FilePath -> IO ()
removeDirectoryIfPresent path = do
  exists <- doesDirectoryExist path
  when exists $ callProcess "rm" ["-rf", path]

testOverlapCommitSkipsPrompt :: IO ()
testOverlapCommitSkipsPrompt =
  withSystemTempDirectory "om-wave-gpg-overlap" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.1.0"
    ralphPath <- seedRalph overlay
    grokPath <- seedGrok overlay "0.2.99"
    initGitDir assets
    createDirectoryIfMissing True dist
    events <- newIORef ([] :: [T.Text])
    warmed <- newIORef False
    ensureGo <- newEmptyMVar
    grokCommitted <- newEmptyMVar
    let ops = sessionOps warmed events
    h <- newGpgHandle ops
    let logEv t = atomicModifyIORef' events (\xs -> (xs <> [t], ()))
        commit _root paths _msg = do
          ready <- ensureGpgReady h overlay
          case ready of
            Left err -> pure (Left err)
            Right () -> do
              let label
                    | any (\p -> "grok-build-bin" `T.isInfixOf` T.pack p) paths = "commit-grok"
                    | any (\p -> "bun-bin" `T.isInfixOf` T.pack p) paths = "commit-bun"
                    | otherwise = "commit-other"
              when (label == "commit-grok") $ do
                logEv label
                putMVar grokCommitted ()
              when (label /= "commit-grok") $
                logEv label
              pure (Right ())
        gitOps = cleanGit {goAddAndCommit = commit}
        -- Hold grok-build-bin here, in its Manifest run, until the ensure
        -- step has started. Three facts keep this from deadlocking again:
        --   * This gate must hold neither the tree lock nor the overlay
        --     lock. Waiting inside the fake commit held the overlay lock
        --     that bun-bin's egencache needs, so the two jobs deadlocked.
        --     If a later change runs the ebuild step under either lock, the
        --     deadlock returns.
        --   * The test needs two jobs: grok holds one slot while it waits
        --     and bun-bin needs the other. With one job it deadlocks every
        --     time.
        --   * testGrokBuildBinOverlapsEnsure gates grok the same way
        --     (blockGrok) and is the precedent for this shape.
        gateGrok pkgDir name =
          if "grok-build-bin" `T.isInfixOf` T.pack name
            then takeMVar ensureGo >> fakeEbuildRun pkgDir name
            else fakeEbuildRun pkgDir name
        overlappingEnsure _ _ = do
          logEv "ensure-start"
          putMVar ensureGo ()
          takeMVar grokCommitted
          logEv "ensure-end"
          pure (Right EnsureSkipped)
        fetchMix src = case src of
          GitHub "oven-sh" "bun" _ ->
            pure (Right (parseEbuildVersion "1.2.0"))
          Http {} ->
            pure (Right (parseEbuildVersion "0.2.101"))
          _ ->
            pure (Left "unexpected fetch")
        ebuilds =
          [ Ebuild "dev-lang" "bun-bin" "1.1.0" bunPath,
            Ebuild "dev-util" "ralph-tui" "1.0.0" ralphPath,
            Ebuild "dev-util" "grok-build-bin" "0.2.99" grokPath
          ]
        entries = groupNewest ebuilds
    deps0 <-
      baseSpine overlay assets dist gitOps releaseMissing 2 preflightOk
    let deps =
          deps0
            { usdFetcher = fetching fetchMix,
              usdEbuildRunner = const gateGrok,
              usdEnsureImage = const overlappingEnsure,
              usdPrepareSigning = \runRoot mayAssets ov mAssets -> do
                logEv "prepare"
                let trees =
                      ov
                        : [ a
                          | mayAssets,
                            Just a <- [mAssets]
                          ]
                prepareSigningSession h runRoot trees
            }
    raced <-
      race
        (threadDelay 15_000_000)
        (runUpdatePhases deps entries ebuilds entries)
    teardownGpgHandle h
    case raced of
      Left () ->
        assertFailure "deadlock: overlap commit and ensure did not meet"
      Right (Left err) ->
        assertFailure $ "spine failed: " <> T.unpack err
      Right (Right _) -> do
        evs <- readIORef events
        let at label =
              case elemIndex label evs of
                Just i -> pure i
                Nothing ->
                  assertFailure $
                    "missing " <> T.unpack label <> " in " <> show evs
        warmAt <- at "warm"
        supAt <- at "supervisor"
        ensureAt <- at "ensure-start"
        grokAt <- at "commit-grok"
        endAt <- at "ensure-end"
        bunAt <- at "commit-bun"
        assertTrue "one unlock" (length (filter (== "warm") evs) == 1)
        assertTrue "unlock before the image build" (warmAt < ensureAt)
        assertTrue "supervisor before the image build" (supAt < ensureAt)
        assertTrue "grok commit during ensure" (ensureAt < grokAt && grokAt < endAt)
        assertTrue "bun-bin commit after ensure" (endAt < bunAt)

testNothingToSignSkipsSession :: IO ()
testNothingToSignSkipsSession =
  withSystemTempDirectory "om-wave-gpg-skip" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    bunPath <- seedBunBin overlay "1.2.0"
    initGitDir assets
    createDirectoryIfMissing True dist
    prompts <- newIORef (0 :: Int)
    supers <- newIORef (0 :: Int)
    let ebuilds = [Ebuild "dev-lang" "bun-bin" "1.2.0" bunPath]
        entries = groupNewest ebuilds
        fetchLatest src = case src of
          GitHub "oven-sh" "bun" _ ->
            pure (Right (parseEbuildVersion "1.2.0"))
          _ -> pure (Left "unexpected fetch")
    deps0 <-
      baseSpine overlay assets dist cleanGit releaseMissing 1 preflightNoDocker
    let deps =
          deps0
            { usdFetcher = fetching fetchLatest,
              usdPrepareSigning = \_ _ _ _ -> do
                atomicModifyIORef' prompts (\n -> (n + 1, ()))
                atomicModifyIORef' supers (\n -> (n + 1, ()))
                pure (Right ())
            }
    result <- runUpdatePhases deps entries ebuilds entries
    case result of
      Left err -> assertFailure $ "spine failed: " <> T.unpack err
      Right _ -> do
        nPrompt <- readIORef prompts
        nSup <- readIORef supers
        assertEq "no prompt when nothing signs" 0 nPrompt
        assertEq "no supervisor when nothing signs" 0 nSup

testCargoLockPreflight :: IO ()
testCargoLockPreflight =
  withSystemTempDirectory "mndz-cargo-preflight" $ \tmp -> do
    let overlay = tmp </> "overlay"
        assets = tmp </> "assets"
        dist = tmp </> "distfiles"
        held = tmp </> "held"
        pkgDir = overlay </> "app-text" </> "pdfcraft"
        ebuildPath = pkgDir </> "pdfcraft-0.21.1.ebuild"
        ebuilds = [Ebuild "app-text" "pdfcraft" "0.21.1" ebuildPath]
        entries = groupNewest ebuilds
        latest = parseEbuildVersion "0.22.0"
        noCall label = fail ("preflight rejection reached " <> label)
        release =
          releaseMissing
            { roGetReleaseByTag = \_ _ _ -> noCall "reuse classification",
              roCreateReleaseWithAssets = \_ _ -> noCall "publication"
            }
    createDirectoryIfMissing True pkgDir
    createDirectoryIfMissing True dist
    let fixture = "test/fixtures/storytold-git-pins"
    TIO.readFile (fixture </> "pdfcraft-0.21.1.ebuild") >>= TIO.writeFile ebuildPath
    conflict <- TIO.readFile (fixture </> "pdfcraft-0.22.0.lock")
    initGitDir assets
    base <- baseSpine overlay assets dist cleanGit release 2 preflightNoDocker
    let ops = usdDepsPlanOps base
        rustLimits = (dualArchGoCeilings (Just "1.95.0") (Just "1.95.0")) {rcAtom = "dev-lang/rust|rust-bin"}
    modifyMVar_ (dpoRustCeilingsCache ops) (const (pure (Just rustLimits)))
    let deps =
          base
            { usdFetcher = const (pure (Right (fetched latest))),
              usdDepsPlanOps =
                ops
                  { dpoListVersions = listTagged (const (pure (Right [latest]))),
                    dpoFetchCargoToml = \_ _ _ _ _ -> pure (FileBody "[package]\nrust-version = \"1.85.0\"\n")
                  },
              usdEnsureImage = \_ _ _ -> noCall "image ensure",
              usdSweepMaterialize = noCall "materialize sweep",
              usdPruneMaterialize = noCall "image prune",
              usdMaterializeDockerRunner = Just (const (noCall "materialize")),
              usdEbuildRunner = \_ _ _ -> noCall "Manifest",
              usdWithGate = \_ _ _ -> noCall "smoke",
              usdPushOverlay = \_ _ _ -> noCall "push",
              usdHeldRoot = held
            }
        classified = release {roGetReleaseByTag = \_ _ _ -> pure (Left "classified after provisional lock")}
        exercise expected pinned resolved = do
          requests <- newIORef ([] :: [(T.Text, T.Text, T.Text, FilePath)])
          pinRequests <- newIORef ([] :: [(T.Text, T.Text, T.Text, FilePath)])
          let hasFile owner repo ref path = do
                modifyIORef' pinRequests ((owner, repo, ref, path) :)
                pure pinned
              fetch owner repo tag path = do
                modifyIORef' requests ((owner, repo, tag, path) :)
                pure resolved
              -- A craft app that passes preflight stops at reuse classification.
              craftDeps =
                deps
                  { usdFetchCargoLock = fetch,
                    usdHasRepoFile = hasFile,
                    usdReleaseOps = classified,
                    usdMkReleaseOps = const (pure classified)
                  }
          result <- runUpdatePhases craftDeps entries ebuilds entries
          case result of
            Right UpdateSpineResult {usrOutcomes = [ApplyHardFail key reason False False]} -> do
              assertEq "package" (PackageKey "app-text/pdfcraft") key
              assertTrue (T.unpack reason) (expected `T.isInfixOf` reason)
            other -> assertFailure ("expected one hard failure, got " <> show other)
          assertEq "selected tag and policy lock root" [("storytold", "pdfcraft", "v0.22.0", "Cargo.lock")] =<< readIORef requests
          assertEq
            "craft-i18n.rev is looked up once, at the resolved commit"
            [("storytold", "pdfcraft", c, "craft-i18n.rev") | Right (c, _) <- [resolved]]
            =<< readIORef pinRequests
          assertEq "no held entries" False =<< doesDirectoryExist held
        commit = T.replicate 40 "a"
    -- Multi-revision craft releases proceed: the lock is still fetched and
    -- parsed, but distinct commits of one crate name are not rejected.
    exercise "classified after provisional lock" (Right True) (Right (commit, conflict))
    exercise "classified after provisional lock" (Right False) (Right (commit, conflict))
    exercise "@v0.22.0:craft-i18n.rev: HTTP 500" (Left "HTTP 500") (Right (commit, conflict))
    exercise "@v0.22.0:Cargo.lock: offline" (Right False) (Left "offline")
    exercise "@v0.22.0:Cargo.lock: invalid Cargo.lock" (Right False) (Right (commit, "{"))

    -- A non-craft lock conflict still fails before clone or container admission.
    let hkDir = overlay </> "dev-util" </> "hk"
        hkPath = hkDir </> "hk-0.21.1.ebuild"
        hkEbuilds = [Ebuild "dev-util" "hk" "0.21.1" hkPath]
        hkEntries = groupNewest hkEbuilds
        hkDeps =
          deps
            { usdFetchCargoLock = \owner repo tag path -> do
                assertEq "hk lock" ("jdx", "hk", "v0.22.0", "Cargo.lock") (owner, repo, tag, path)
                pure (Right (commit, conflict))
            }
    createDirectoryIfMissing True hkDir
    TIO.writeFile hkPath "EAPI=8\nKEYWORDS=\"~amd64 ~arm64\"\n"
    hk <- runUpdatePhases hkDeps hkEntries hkEbuilds hkEntries
    case hk of
      Right UpdateSpineResult {usrOutcomes = [ApplyHardFail key reason False False]} -> do
        assertEq "hk package" (PackageKey "dev-util/hk") key
        assertTrue (T.unpack reason) ("GIT_CRATES supports one checkout per crate name" `T.isInfixOf` reason)
        assertTrue (T.unpack reason) ("winprint [" `T.isInfixOf` reason)
      other -> assertFailure ("expected hk to fail preflight, got " <> show other)

    let codexDir = overlay </> "dev-util" </> "codex"
        codexPath = codexDir </> "codex-0.21.1.ebuild"
        codexEbuilds = [Ebuild "dev-util" "codex" "0.21.1" codexPath]
        codexEntries = groupNewest codexEbuilds
        codexRelease = release {roGetReleaseByTag = \_ _ _ -> pure (Left "classified after provisional lock")}
        codexDeps =
          deps
            { usdReleaseOps = codexRelease,
              usdMkReleaseOps = const (pure codexRelease),
              usdFetchCargoLock = \owner repo tag path -> do
                assertEq "Codex uses its configured lock root" ("openai", "codex", "rust-v0.22.0", "codex-rs/Cargo.lock") (owner, repo, tag, path)
                pure (Right (commit, conflict))
            }
    createDirectoryIfMissing True codexDir
    TIO.writeFile codexPath "EAPI=8\nKEYWORDS=\"~amd64 ~arm64\"\n"
    codex <- runUpdatePhases codexDeps codexEntries codexEbuilds codexEntries
    case codex of
      Right UpdateSpineResult {usrOutcomes = [ApplyHardFail key reason False False]} -> do
        assertEq "Codex package" (PackageKey "dev-util/codex") key
        assertTrue (T.unpack reason) ("classified after provisional lock" `T.isInfixOf` reason)
      other -> assertFailure ("expected Codex to reach classification, got " <> show other)

-- | One update of a package with uncommitted changes in another: the result,
-- and how often the image step ran.
updateBeside ::
  -- | The package with uncommitted changes.
  T.Text ->
  -- | Toolchains of the recorded image.
  NeededFloors ->
  ReleaseOps ->
  -- | The ebuild to update, in an overlay that has all three tools.
  (FilePath -> IO Ebuild) ->
  IO (Either T.Text UpdateSpineResult, Int)
updateBeside dirty record releases seed =
  withSystemTempDirectory "om-wave-dirty-tool" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
        fetch src = case src of
          Http {} -> pure (Right (parseEbuildVersion "0.2.101"))
          GitHub "subsy" _ _ -> fetchRalphLatest src
          _ -> fetchAutolithAndQlot src
    bunPath <- seedBunBin overlay "1.2.0"
    _ <- seedQlot overlay "1.8.5"
    _ <- seedNodeGyp overlay "13.0.0"
    ebuild <- seed overlay
    initGitDir assets
    createDirectoryIfMissing True dist
    nEnsure <- newIORef (0 :: Int)
    ops <- liveAutolithOps overlay
    deps <- baseSpine overlay assets dist (dirtyIfPathContains dirty) releases 2 preflightOk
    before <- BS.readFile (path ebuild)
    let ebuilds = [Ebuild "dev-lang" "bun-bin" "1.2.0" bunPath, ebuild]
        entries = groupNewest ebuilds
        selected = groupNewest [ebuild]
    result <-
      runUpdatePhases
        deps
          { usdEnsureImage = const (countingEnsure nEnsure),
            usdRecordedToolchains = pure record,
            usdFetcher = fetching fetch,
            usdDepsPlanOps = ops
          }
        entries
        ebuilds
        selected
    n <- readIORef nEnsure
    when (either (const True) (const False) result) $
      assertEq "a stopped run changes nothing" before =<< BS.readFile (path ebuild)
    pure (result, n)
  where
    path (Ebuild _ _ _ file) = file

autolithIn, ralphIn, grokIn :: FilePath -> IO Ebuild
autolithIn overlay = Ebuild "dev-util" "autolith" "0.17.2" <$> seedAutolith overlay
ralphIn overlay = Ebuild "dev-util" "ralph-tui" "1.0.0" <$> seedRalph overlay
grokIn overlay = Ebuild "dev-util" "grok-build-bin" "0.2.99" <$> seedGrok overlay "0.2.99"

assertStopped :: T.Text -> (Either T.Text UpdateSpineResult, Int) -> IO ()
assertStopped key (result, n) = do
  err <- assertLeft (T.unpack key <> " stops the run") (void result)
  assertTrue ("names " <> T.unpack key <> ": " <> T.unpack err) (key `T.isInfixOf` err && "restore or finish" `T.isInfixOf` err)
  assertEq (T.unpack key <> ": no image step") 0 n

testDirtyRecordedTool :: IO ()
testDirtyRecordedTool = do
  assertStopped "dev-build/node-gyp" =<< updateBeside "node-gyp" emptyFloors {nfNodeGyp = Just "13.0.0"} releaseMissing autolithIn
  assertStopped "dev-lang/bun-bin" =<< updateBeside "bun-bin" emptyFloors {nfBun = Just "1.2.0"} releaseMissing autolithIn
  assertStopped "dev-lisp/qlot" =<< updateBeside "qlot" emptyFloors releaseMissing autolithIn

testDirtyUnusedTool :: IO ()
testDirtyUnusedTool =
  forM_ ["node-gyp", "bun-bin"] $ \tool -> do
    (result, n) <- updateBeside tool emptyFloors releaseMissing autolithIn
    either (assertFailure . T.unpack) (\_ -> pure ()) result
    assertEq (T.unpack tool <> ": the image step runs") 1 n

testDirtyBunBinWithoutImage :: IO ()
testDirtyBunBinWithoutImage = do
  (clean, n) <- updateBeside "README" emptyFloors releaseRalphReuse ralphIn
  either (assertFailure . T.unpack) (\_ -> pure ()) clean
  assertEq "no image needed" 0 n
  assertStopped "dev-lang/bun-bin" =<< updateBeside "bun-bin" emptyFloors releaseRalphReuse ralphIn

testDirtyBunBinUnused :: IO ()
testDirtyBunBinUnused = do
  (result, _) <- updateBeside "bun-bin" emptyFloors releaseMissing grokIn
  outcomes <- either (assertFailure . T.unpack) (pure . usrOutcomes) result
  assertEq "grok-build-bin is updated" [mkPackageKey "dev-util" "grok-build-bin"] [k | ApplySuccess k _ _ <- outcomes]

------------------------------------------------------------------------
-- Image tools that a run updates
------------------------------------------------------------------------

bunBin, qlot, nodeGyp, autolith, openspec, denoBin, dolt :: PackageKey
bunBin = mkPackageKey "dev-lang" "bun-bin"
qlot = mkPackageKey "dev-lisp" "qlot"
nodeGyp = mkPackageKey "dev-build" "node-gyp"
autolith = mkPackageKey "dev-util" "autolith"
openspec = mkPackageKey "dev-util" "openspec"
denoBin = mkPackageKey "dev-lang" "deno-bin"
dolt = mkPackageKey "dev-db" "dolt"

-- | A run of @update@ over an overlay that has these packages.
data ToolRun = ToolRun
  { -- | The packages with work. The others are not selected.
    trWork :: [PackageKey],
    trJobs :: Int,
    -- | Toolchains of the recorded image.
    trRecord :: NeededFloors,
    -- | Whether a rebuild is expected.
    trRebuild :: Bool,
    -- | Packages whose archives are published already.
    trPublished :: [PackageKey],
    -- | A package whose Manifest fails and that leaves changes behind.
    trFails :: Maybe PackageKey,
    -- | Runs while a package's gate is running.
    trDuringGate :: ToolRunSync -> PackageKey -> IO (),
    trAdjust :: ToolRunSync -> UpdateSpineDeps -> IO UpdateSpineDeps,
    -- | Run @rebuild@ in place of @update@.
    trRebuildCommand :: Bool
  }

-- | What the parts of a run tell each other.
data ToolRunSync = ToolRunSync
  { tsNote :: T.Text -> IO (),
    tsOverlay :: FilePath,
    tsImageStarted :: MVar (),
    -- | A package that waits for the image has its container.
    tsConsumerStarted :: MVar ()
  }

data ToolRunResult = ToolRunResult
  { trrOutcomes :: [ApplyOutcome],
    trrEvents :: [T.Text],
    -- | How often the run asked whether a rebuild is expected.
    trrAsked :: Int
  }

toolRun :: [PackageKey] -> ToolRun
toolRun work =
  ToolRun
    { trWork = work,
      trJobs = 2,
      trRecord = emptyFloors,
      trRebuild = False,
      trPublished = [],
      trFails = Nothing,
      trDuringGate = \_ _ -> pure (),
      trAdjust = \_ deps -> pure deps,
      trRebuildCommand = False
    }

-- | Archive bytes that pass for an xz file.
xzArchive :: BS.ByteString
xzArchive = BS.pack [253, 55, 122, 88, 90, 0]

-- | A Manifest with an archive entry for the version of this ebuild.
archiveManifest :: FilePath -> FilePath -> IO (Either T.Text ())
archiveManifest dir name = do
  TIO.writeFile (dir </> "Manifest") $
    "DIST " <> T.pack (takeBaseName name) <> "-deps.tar.xz 6 SHA512 " <> digestSHA512 (hashBytes xzArchive) <> "\n"
  pure (Right ())

seedToolOverlay :: FilePath -> IO [Ebuild]
seedToolOverlay overlay = do
  bun <- seedBunBin overlay "1.1.0"
  qlotPath <- seedQlot overlay "1.8.4"
  auto <- seedAutolith overlay
  doltPath <- seedDolt overlay
  gyp <- npm "dev-build" "node-gyp"
  spec <- npm "dev-util" "openspec"
  deno <- plain "dev-lang" "deno-bin" "0.1.0"
  let ebuilds =
        [ Ebuild "dev-lang" "bun-bin" "1.1.0" bun,
          Ebuild "dev-lisp" "qlot" "1.8.4" qlotPath,
          Ebuild "dev-util" "autolith" "0.17.2" auto,
          Ebuild "dev-db" "dolt" "1.0.0" doltPath,
          Ebuild "dev-build" "node-gyp" "13.0.0" gyp,
          Ebuild "dev-util" "openspec" "13.0.0" spec,
          Ebuild "dev-lang" "deno-bin" "0.1.0" deno
        ]
  forM_ ebuilds $ \e -> archiveManifest (takeDirectory (ebuildPath e)) (ebuildPath e)
  pure ebuilds
  where
    plain cat pn ver = write cat pn ver "EAPI=8\nKEYWORDS=\"~amd64 ~arm64\"\n"
    npm cat pn =
      write cat pn "13.0.0" $
        "EAPI=8\nKEYWORDS=\"~amd64\"\nBDEPEND=\">=net-libs/nodejs-22.0.0[npm]\"\n"
          <> "SRC_URI=\"https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/"
          <> pn
          <> "-${PV}/"
          <> pn
          <> "-${PV}-deps.tar.xz\"\n"
    write cat pn ver body = do
      let dir = overlay </> T.unpack cat </> T.unpack pn
          path = dir </> T.unpack (pn <> "-" <> ver <> ".ebuild")
      createDirectoryIfMissing True dir
      TIO.writeFile path body
      writeMatchingCachesForPackage overlay cat pn dir
      pure path

-- | Containers that do what Autolith and the npm packages ask of them.
fakeBuilders :: (String -> IO ()) -> CommandRunner
fakeBuilders started req = case prMode req of
  ExecCmd "docker" ("create" : args) -> do
    forM_ (take 1 (drop 1 (dropWhile (/= "--name") args))) started
    result "container-id\n"
  ExecCmd "docker" ("inspect" : _) -> result "true\n"
  ExecCmd "docker" args
    | "clone" `elem` args -> do
        let dest = last args
        createDirectoryIfMissing True (dest </> "native" </> "fff")
        forM_ ["qlfile", "qlfile.lock"] $ \file -> TIO.writeFile (dest </> file) ""
        TIO.writeFile (dest </> "native" </> "fff" </> "commit") "abc123\n"
        result ""
    | "rev-parse" `elem` args -> result "abc123\n"
    | "qlot" `elem` args,
      dir : _ <- after "--workdir" args ->
        createDirectoryIfMissing True (dir </> ".qlot") >> result ""
    | "cp" `elem` args -> createDirectoryIfMissing True (last args) >> result ""
    | "node" `elem` args && "--version" `elem` args -> result "v22.12.0\n"
    | "pack" `elem` args,
      dir : _ <- after "--pack-destination" args ->
        BS.writeFile (dir </> "fixture.tgz") "fixture" >> result ""
    | file : _ <- after "-cJf" args -> BS.writeFile file xzArchive >> result ""
  _ -> result ""
  where
    after flag = drop 1 . dropWhile (/= flag)
    result out = pure ProcessResult {prExitCode = ExitSuccess, prStdout = out, prStderr = ""}

-- | Dependencies of a run over 'seedToolOverlay', with a new version of
-- every package upstream.
toolRunDeps :: FilePath -> ToolRun -> ToolRunSync -> IORef Int -> IO UpdateSpineDeps
toolRunDeps tmp run sync asked = do
  let overlay = tsOverlay sync
      note = tsNote sync
      assets = tmp </> "assets"
      dist = tmp </> "dist"
      isPath key = any ((unPackageKey key `T.isInfixOf`) . T.pack)
      published = [T.drop 1 (T.dropWhile (/= '/') (unPackageKey k)) <> "-13.1.0" | k <- trPublished run]
      release =
        releaseMissing
          { roCreateReleaseWithAssets = \meta _ -> Right () <$ note ("release " <> rmTag meta),
            roGetReleaseByTag = \_ _ tag ->
              pure . Right $
                if tag `elem` published
                  then Just (ReleaseInfo 1 tag [ReleaseAsset (tag <> "-deps.tar.xz") "https://example.test/asset" (Just 6)])
                  else Nothing,
            roDownloadAsset = \_ dest -> Right () <$ BS.writeFile dest xzArchive
          }
      fetch src = case src of
        Npm _ -> pure (Right (parseEbuildVersion "13.1.0"))
        GitHub "denoland" _ _ -> pure (Right (parseEbuildVersion "0.2.0"))
        GitHub "dolthub" _ _ -> pure (Right (parseEbuildVersion "1.0.1"))
        _ -> fetchAutolithAndQlot src
  initGitDir assets
  createDirectoryIfMissing True dist
  dirty <- newIORef False
  ops <- liveAutolithOps overlay
  modifyMVar_ (dpoNodeCeilingsCache ops) (const (pure (Just (dualArchGoCeilings (Just "22.12.0") (Just "23.1.0")) {rcAtom = "net-libs/nodejs"})))
  modifyMVar_ (dpoGoCeilingsCache ops) (const (pure (Just (dualArchGoCeilings (Just "1.27.5") (Just "1.28.0")))))
  let git =
        cleanGit
          { goPathsDirty = \root paths -> do
              left <- readIORef dirty
              if left && any (`isPath` paths) (trFails run) then pure (Right True) else sidecarsDirty root paths,
            goAddAndCommit = \root _ msg -> do
              when (root == overlay) (note ("commit " <> msg))
              pure (Right ())
          }
  deps <- baseSpine overlay assets dist git release (trJobs run) preflightOk
  trAdjust
    run
    sync
    deps
      { usdFetcher = fetching fetch,
        usdDepsPlanOps =
          ops
            { dpoListVersions = \src -> case src of
                Npm _ -> pure (Right (taggedVersions src (map parseEbuildVersion ["13.0.0", "13.1.0"])))
                GitHub "dolthub" _ _ -> pure (Right (taggedVersions src (map parseEbuildVersion ["1.0.0", "1.0.1"])))
                _ -> dpoListVersions ops src,
              dpoFetchNpmEngines = \_ _ -> pure (Right (EnginesMinimum "22.0.0")),
              dpoFetchGoMod = \_ -> pure (FileBody "module x\ngo 1.28.0\n")
            },
        usdRecordedToolchains = pure (trRecord run),
        usdImageWouldBuild = \_ -> atomicModifyIORef' asked (\n -> (n + 1, trRebuild run)),
        usdPushOverlay = \_ _ _ -> Right () <$ note "push",
        usdEnsureNodeGypBootstrap = \_ _ _ -> note "bootstrap" >> pure (Right "ci/bootstrap:node"),
        usdEnsureImage = \_ _ _ -> do
          note "image"
          void (tryPutMVar (tsImageStarted sync) ())
          pure (Right (if trRebuild run then EnsureBuilt else EnsureSkipped)),
        usdMaterializeDockerRunner = Just . fakeBuilders $ \container -> do
          note ("start " <> T.pack container)
          when (any (`isInfixOf` container) ["autolith", "openspec", "dolt"]) $
            void (tryPutMVar (tsConsumerStarted sync) ()),
        usdEbuildRunner = \key dir name ->
          if Just key == trFails run
            then do
              writeIORef dirty True
              pure (Left (unPackageKey key <> " manifest failed"))
            else do
              note ("manifest " <> unPackageKey key)
              archiveManifest dir name,
        usdWithGate = \_ _ action ->
          action
            passThroughGate
              { ghGate = \req -> do
                  trDuringGate run sync (grKey req)
                  note ("gate passed " <> unPackageKey (grKey req))
                  pure (GatePassed [] [])
              }
            (pure Nothing)
      }

-- | Do the run and fail when it does not end by itself.
runTools :: ToolRun -> IO ToolRunResult
runTools run = runToolsIn run (\result _ -> pure result)

-- | 'runTools' with a look at the directory that has the overlay as @ov@.
runToolsIn :: ToolRun -> (ToolRunResult -> FilePath -> IO a) -> IO a
runToolsIn run inspect =
  withSystemTempDirectory "om-wave-tools" $ \tmp -> do
    events <- newIORef []
    asked <- newIORef 0
    imageStarted <- newEmptyMVar
    consumerStarted <- newEmptyMVar
    let overlay = tmp </> "ov"
        sync =
          ToolRunSync
            { tsNote = \event -> atomicModifyIORef' events (\seen -> (seen <> [event], ())),
              tsOverlay = overlay,
              tsImageStarted = imageStarted,
              tsConsumerStarted = consumerStarted
            }
    ebuilds <- seedToolOverlay overlay
    deps <- toolRunDeps tmp run sync asked
    let entries = groupNewest ebuilds
        selected = [e | e <- entries, peKey e `elem` trWork run]
    phases <-
      if trRebuildCommand run
        then
          either (assertFailure . show) (pure . runRebuildPhases deps entries ebuilds) $
            selectRebuild (groupByPackage ebuilds) selected
        else pure (runUpdatePhases deps entries ebuilds selected)
    completed <- timeout 10_000_000 phases
    seen <- readIORef events
    case completed of
      Nothing -> assertFailure ("the run did not end: " <> show seen)
      Just (Left err) -> assertFailure (T.unpack err <> ": " <> show seen)
      Just (Right done) -> do
        result <- ToolRunResult (usrOutcomes done) seen <$> readIORef asked
        inspect result tmp

-- | Hold this package's gate until the image step starts, or until it has
-- had enough time to start too early.
gateSeesImage :: PackageKey -> ToolRunSync -> PackageKey -> IO ()
gateSeesImage held sync key =
  when (key == held) $ void (race (readMVar (tsImageStarted sync)) (threadDelay 100_000))

packagesDone :: ToolRunResult -> [PackageKey]
packagesDone result = sort [key | ApplySuccess key _ _ <- trrOutcomes result]

failureOf :: PackageKey -> ToolRunResult -> [T.Text]
failureOf key result = [msg | ApplyHardFail failed msg _ _ <- trrOutcomes result, failed == key]

-- | The first event comes before the second, and both happened.
assertBefore :: ToolRunResult -> T.Text -> T.Text -> IO ()
assertBefore result earlier later =
  assertTrue
    (T.unpack (earlier <> " comes before " <> later) <> ": " <> show (trrEvents result))
    (case (at earlier, at later) of (Just a, Just b) -> a < b; _ -> False)
  where
    at event = elemIndex True (map (event `T.isPrefixOf`) (trrEvents result))

-- | Each image tool with work, beside a package that needs the image but not
-- that tool, and the record of the image. node-gyp has its archive already,
-- so it needs no image itself.
recordedToolCases :: [(PackageKey, PackageKey, NeededFloors)]
recordedToolCases =
  [ (bunBin, autolith, sbcl {nfBun = Just "1.1.0"}),
    (qlot, openspec, emptyFloors {nfNode = Just "22.12.0", nfNodeGyp = Just "13.0.0", nfQlot = Just "1.8.4"}),
    (nodeGyp, autolith, sbcl {nfNodeGyp = Just "13.0.0"})
  ]
  where
    sbcl = emptyFloors {nfSbcl = Just "2.6.2", nfQlot = Just "1.8.4"}

testRebuildWaitsForRecordedTool :: IO ()
testRebuildWaitsForRecordedTool =
  forM_ recordedToolCases $ \(tool, consumer, record) -> do
    result <-
      runTools
        (toolRun [tool, consumer])
          { trRecord = record,
            trRebuild = True,
            trPublished = [nodeGyp],
            trDuringGate = gateSeesImage tool
          }
    assertEq "both succeed" (sort [tool, consumer]) (packagesDone result)
    assertBefore result ("gate passed " <> unPackageKey tool) "image"
    if tool == bunBin
      then assertBefore result "image" ("commit " <> unPackageKey tool)
      else assertBefore result ("commit " <> unPackageKey tool) "image"
    assertEq "asked once" 1 (trrAsked result)

testReusedImageDoesNotWait :: IO ()
testReusedImageDoesNotWait =
  forM_ recordedToolCases $ \(tool, consumer, record) -> do
    result <-
      runTools
        (toolRun [tool, consumer])
          { trRecord = record,
            trPublished = [nodeGyp],
            trDuringGate = \sync key ->
              when (key == tool) $
                timeout 5_000_000 (readMVar (tsConsumerStarted sync))
                  >>= maybe (assertFailure (T.unpack (unPackageKey consumer <> " waited for " <> unPackageKey tool))) pure
          }
    assertEq "both succeed" (sort [tool, consumer]) (packagesDone result)
    assertBefore result "start mndz-mat-" ("gate passed " <> unPackageKey tool)
    assertEq "asked once" 1 (trrAsked result)

testFailedRecordedTool :: IO ()
testFailedRecordedTool =
  forM_ recordedToolCases $ \(tool, consumer, record) -> do
    let run = (toolRun [tool, consumer]) {trRecord = record, trPublished = [nodeGyp], trFails = Just tool}
        name = unPackageKey tool
        ownError result = case failureOf tool result of
          [msg] -> assertTrue ("its own error: " <> T.unpack msg) ((name <> " manifest failed") `T.isInfixOf` msg)
          other -> assertFailure ("expected one failure of " <> T.unpack name <> ", got " <> show other)
    reused <- runTools run
    assertEq (T.unpack name <> ": the reused image is used") [consumer] (packagesDone reused)
    ownError reused
    rebuilt <- runTools run {trRebuild = True}
    assertEq (T.unpack name <> ": nothing succeeds") [] (packagesDone rebuilt)
    ownError rebuilt
    assertTrue "no image step" ("image" `notElem` trrEvents rebuilt)
    case failureOf consumer rebuilt of
      [msg] ->
        assertTrue
          ("names the tool and its paths: " <> T.unpack msg)
          (("not started: the materialize image needs " <> name <> ", which failed and left changes in " <> name) `T.isInfixOf` msg)
      other -> assertFailure ("expected one failure of the waiting package, got " <> show other)

testNeededToolWithWork :: IO ()
testNeededToolWithWork = do
  result <-
    runTools
      (toolRun [nodeGyp, bunBin, openspec])
        { trRecord = emptyFloors {nfNode = Just "22.12.0", nfNodeGyp = Just "13.0.0", nfBun = Just "1.1.0"},
          trPublished = [nodeGyp],
          trDuringGate = gateSeesImage bunBin
        }
  assertEq "all succeed" (sort [nodeGyp, bunBin, openspec]) (packagesDone result)
  assertBefore result ("commit " <> unPackageKey nodeGyp) "image"
  assertBefore result ("gate passed " <> unPackageKey bunBin) "image"
  assertEq "no prediction is needed" 0 (trrAsked result)

testNoPredictionWithoutToolWork :: IO ()
testNoPredictionWithoutToolWork = do
  result <- runTools (toolRun [autolith, denoBin]) {trRecord = emptyFloors {nfBun = Just "1.1.0", nfNodeGyp = Just "13.0.0"}}
  assertEq "both succeed" (sort [autolith, denoBin]) (packagesDone result)
  assertEq "no prediction is needed" 0 (trrAsked result)

testNodeGypArchiveBesideRecordedTool :: IO ()
testNodeGypArchiveBesideRecordedTool =
  forM_ [(jobs, tools) | jobs <- [1, 2], tools <- [[nodeGyp, bunBin], [nodeGyp, bunBin, qlot]]] $ \(jobs, tools) -> do
    result <-
      runTools
        (toolRun (tools <> [autolith]))
          { trJobs = jobs,
            trRecord = emptyFloors {nfBun = Just "1.1.0", nfNodeGyp = Just "13.0.0"},
            trDuringGate = gateSeesImage bunBin
          }
    assertEq (show jobs <> " jobs: all succeed") (sort (tools <> [autolith])) (packagesDone result)
    assertBefore result "bootstrap" "start mndz-mat-"
    forM_ (filter (/= bunBin) tools) $ \tool -> assertBefore result ("commit " <> unPackageKey tool) "image"
    assertBefore result ("gate passed " <> unPackageKey bunBin) "image"

-- | The disk is full while the image waits for a recorded tool. openspec
-- keeps its staged archive until Autolith is done, which waits for the image.
testFullDiskBeforeRebuild :: IO ()
testFullDiskBeforeRebuild =
  forM_ [(bunBin, []), (nodeGyp, [openspec])] $ \(tool, holders) -> do
    full <- newIORef False
    holding <- newEmptyMVar
    let record = emptyFloors {nfBun = Just "1.1.0", nfNodeGyp = Just "13.0.0"}
        work = [tool, autolith] <> holders
        fillDisk = writeIORef full True
        adjust sync deps = do
          gate <-
            newGateScheduler
              GateConfig
                { gcSelected = Set.fromList work,
                  gcDependencies = \req -> pure (Right [autolith | grKey req == openspec]),
                  gcReady = pure (Right ()),
                  gcObservable = \_ _ -> pure ObserveAll,
                  gcRun = \_ -> pure (GatePassed [] []),
                  gcAroundWait = \key reason resume -> do
                    when (key == openspec && reason == WaitDependency autolith) (putMVar holding ())
                    resume
                }
          when (null holders) (putMVar holding ())
          pure
            deps
              { usdDiskProbe =
                  DiskSpaceProbe
                    { dspDeviceId = \path -> pure (Right (if path == usdDistDir deps then 2 else 1)),
                      dspFreeBytes = \path -> do
                        noSpace <- readIORef full
                        pure (Right (if noSpace && path == usdDistDir deps then 0 else 100 * 1024 * 1024 * 1024))
                    },
                usdReleaseOps = holdDownload (usdReleaseOps deps),
                usdMkReleaseOps = \_ -> pure (holdDownload (usdReleaseOps deps)),
                usdEnsureImage = \report lock floors -> writeIORef full False >> usdEnsureImage deps report lock floors,
                usdWithGate = \_ _ action -> do
                  when (tool == bunBin) fillDisk
                  tsNote sync "mutate"
                  action gate (pure Nothing)
              }
        holdDownload ops =
          ops
            { roDownloadAsset = \url dest -> do
                when ("node-gyp" `T.isInfixOf` T.pack dest) (readMVar holding >> fillDisk)
                roDownloadAsset ops url dest
            }
    result <-
      runTools
        (toolRun work)
          { trJobs = 3,
            trRecord = record,
            trRebuild = True,
            trPublished = [nodeGyp, openspec],
            trAdjust = adjust
          }
    assertEq "the packages that wait for the image succeed" (sort (autolith : holders)) (packagesDone result)
    case failureOf tool result of
      [msg] ->
        assertTrue
          (T.unpack msg)
          (("disk admission stalled for " <> unPackageKey tool <> " needed by the materialize image, dev-util/autolith") `T.isInfixOf` msg)
      other -> assertFailure ("expected one failure of the tool, got " <> show other)

-- | The real image step over a Docker that has at most the current image.
data ImageHost = ImageHost
  { ihConfig :: EnsureConfig,
    -- | The overlay ebuilds that each finished build installed.
    ihBuilt :: IORef [[T.Text]]
  }

-- | The image that the record names, there or deleted. A build copies the
-- overlay when it starts and fails when an ebuild that it would install has
-- no entry in its Manifest.
newImageHost ::
  FilePath ->
  NeededFloors ->
  -- | Whether Docker has the recorded image.
  Bool ->
  -- | Runs when a build starts, before the copy. 'Left' fails the build.
  IO (Either String ()) ->
  IO ImageHost
newImageHost tmp record present onBuild = do
  writeSidecarSatisfies (tmp </> "side") "sha256:recorded" record testStage3Digest epoch
  current <- newIORef ["sha256:recorded" | present]
  built <- newIORef []
  cfg <- (\fake -> mkCfg (tmp </> "ov") (tmp </> "side") fake plentyDisk Nothing) =<< mkFakeDocker True "" =<< newIORef []
  let docker req = case prMode req of
        ExecCmd "docker" ("image" : "inspect" : args) -> do
          images <- readIORef current
          pure $ case images of
            iid : _ | last args `elem` [iid, defaultMaterializeImage] -> done iid
            _ -> failed "No such image"
        ExecCmd "docker" ["build", "--help"] -> pure (done "")
        ExecCmd "docker" ("build" : args) ->
          onBuild >>= \case
            Left err -> pure (failed err)
            Right () -> do
              recipe <- TIO.readFile (concat (take 1 (drop 1 (dropWhile (/= "-f") args))))
              installs <- sequence [install cat pn | (cat, pn) <- [("dev-lang", "bun-bin"), ("dev-lisp", "qlot"), ("dev-build", "node-gyp")], (cat <> "/" <> pn) `T.isInfixOf` recipe]
              case sequence installs of
                Left err -> pure (failed err)
                Right names -> do
                  count <- atomicModifyIORef' built (\seen -> (seen <> [names], length seen + 1))
                  writeIORef current ["sha256:built" <> show count]
                  pure (done "")
        _ -> ecRun cfg req
      install cat pn = do
        let dir = tmp </> "ov" </> T.unpack cat </> T.unpack pn
        names <- filter (".ebuild" `isSuffixOf`) <$> listDirectory dir
        manifest <- TIO.readFile (dir </> "Manifest")
        let newest = T.pack (takeBaseName (maximum names))
        pure (if newest `T.isInfixOf` manifest then Right newest else Left ("no Manifest entry for " <> T.unpack newest))
  pure (ImageHost cfg {ecRun = docker} built)
  where
    done out = ProcessResult {prExitCode = ExitSuccess, prStdout = out, prStderr = ""}
    failed err = ProcessResult {prExitCode = ExitFailure 1, prStdout = "", prStderr = err}

-- | Use this image step, and write each Manifest in a container of the image
-- for the Portage tools, as the executable does.
onImageHost :: ImageHost -> UpdateSpineDeps -> IO UpdateSpineDeps
onImageHost host deps = do
  lock <- newTreeLock
  container <- newMVar Nothing
  let cfg = ihConfig host
      toolsContainer = modifyMVar container $ \known -> do
        image <- maybe (ensureToolsImage lock cfg) pure known
        pure (Just image, image)
  pure
    deps
      { usdRecordedToolchains = recordedToolchains cfg,
        usdImageWouldBuild = imageWouldBuild cfg,
        usdToolsImageExists = toolsImageExists cfg,
        usdEnsureToolsImage = \report tree -> void <$> ensureToolsImage tree cfg {ecProgress = report},
        usdEnsureImage = \report tree -> ensureMaterializeImage tree cfg {ecProgress = report},
        usdEbuildRunner = \key dir name -> toolsContainer >>= either (pure . Left) (\_ -> usdEbuildRunner deps key dir name)
      }

testRebuildInstallsUpdatedTool :: IO ()
testRebuildInstallsUpdatedTool = do
  hostVar <- newEmptyMVar
  manifestStarted <- newEmptyMVar
  buildStarted <- newEmptyMVar
  let adjust sync deps0 = do
        let tmp = takeDirectory (tsOverlay sync)
            -- A build that does not wait for bun-bin copies the overlay
            -- between the rename and the new Manifest.
            onBuild = do
              void (timeout 2_000_000 (readMVar manifestStarted))
              void (tryPutMVar buildStarted ())
              pure (Right ())
        writeRuntimeEbuild (tmp </> "gentoo" </> "dev-lisp" </> "sbcl") "sbcl" "2.6.4" "~amd64"
        host <- newImageHost tmp emptyFloors {nfBun = Just "1.1.0", nfSbcl = Just "2.6.2", nfQlot = Just "1.8.4"} True onBuild
        putMVar hostVar host
        deps <- onImageHost host deps0
        pure
          deps
            { usdEbuildRunner = \key dir name -> do
                when (key == bunBin) $ do
                  putMVar manifestStarted ()
                  void (timeout 300_000 (readMVar buildStarted))
                  -- Let a build that has started finish its copy.
                  threadDelay 50_000
                usdEbuildRunner deps key dir name
            }
  runToolsIn (toolRun [bunBin, autolith]) {trAdjust = adjust} $ \result tmp -> do
    host <- takeMVar hostVar
    assertEq ("both succeed: " <> show (trrOutcomes result)) (sort [bunBin, autolith]) (packagesDone result)
    assertEq "one build, with the new bun-bin" [["bun-bin-1.2.0", "qlot-1.8.4"]] =<< readIORef (ihBuilt host)
    side <- readSide (tmp </> "side")
    assertEq "the record names the new bun-bin" (Just "1.2.0") (nfBun (isSatisfies side))

-- | A run whose recorded image is there or deleted, with what each build
-- installed. A build is an event too.
runOnImageHost :: Bool -> NeededFloors -> Either String () -> ToolRun -> (ToolRunResult -> [[T.Text]] -> FilePath -> IO ()) -> IO ()
runOnImageHost present record buildResult run inspect = do
  hostVar <- newEmptyMVar
  let adjust sync deps = do
        let tmp = takeDirectory (tsOverlay sync)
        writeRuntimeEbuild (tmp </> "gentoo" </> "dev-lang" </> "go") "go" "1.27.5" "amd64"
        host <- newImageHost tmp record present (buildResult <$ tsNote sync "build")
        putMVar hostVar host
        onImageHost host deps >>= trAdjust run sync
  runToolsIn run {trAdjust = adjust} $ \result tmp -> do
    host <- takeMVar hostVar
    built <- readIORef (ihBuilt host)
    inspect result built tmp

testMissingImageBeforeToolUpdate :: IO ()
testMissingImageBeforeToolUpdate =
  runOnImageHost False emptyFloors {nfBun = Just "1.1.0"} (Right ()) (toolRun [bunBin]) $ \result built _ -> do
    assertEq ("bun-bin is committed: " <> show (trrOutcomes result)) [bunBin] (packagesDone result)
    assertEq "one build, before the rename" [["bun-bin-1.1.0"]] built
    assertBefore result "build" "manifest dev-lang/bun-bin"
    assertBefore result "manifest dev-lang/bun-bin" "commit dev-lang/bun-bin"

testMissingImageNewerToolchain :: IO ()
testMissingImageNewerToolchain =
  runOnImageHost False emptyFloors {nfGo = Just "1.27.5"} (Right ()) (toolRun [dolt, denoBin]) $ \result built tmp -> do
    assertEq "deno-bin is committed" [denoBin] (packagesDone result)
    case failureOf dolt result of
      [msg] -> assertTrue (T.unpack msg) ("meets floor 1.28.0" `T.isInfixOf` msg)
      other -> assertFailure ("expected one failure of dolt, got " <> show other)
    assertEq "one build" 1 (length built)
    assertBefore result "build" "manifest dev-lang/deno-bin"
    side <- readSide (tmp </> "side")
    assertEq "with the recorded toolchains" emptyFloors {nfGo = Just "1.27.5"} (isSatisfies side)

testExistingToolsImage :: IO ()
testExistingToolsImage =
  runOnImageHost True emptyFloors {nfBun = Just "1.1.0"} (Right ()) (toolRun [denoBin, bunBin]) $ \result built _ -> do
    assertEq "both are committed" (sort [denoBin, bunBin]) (packagesDone result)
    assertEq "no build" [] built

testMissingImageNothingToDo :: IO ()
testMissingImageNothingToDo =
  runOnImageHost False emptyFloors {nfBun = Just "1.1.0"} (Right ()) (toolRun [denoBin]) {trAdjust = \_ deps -> pure deps {usdFetcher = fetching (\_ -> pure (Right (parseEbuildVersion "0.1.0")))}} $ \result built _ -> do
    assertEq "no work" 0 (ocFailed (outcomeCounts (trrOutcomes result)) + ocApplied (outcomeCounts (trrOutcomes result)))
    assertEq "no events" [] (trrEvents result)
    assertEq "no build" [] built

testMissingImageStopsRun :: IO ()
testMissingImageStopsRun =
  forM_
    [ (False, [denoBin, bunBin], "not-needed"),
      (False, [denoBin, autolith], "failed"),
      (True, [autolith], "failed")
    ]
    $ \(rebuild, work, imageCounter) -> do
      (metrics, counters) <- counterCapture
      before <- newEmptyMVar
      let offline = "dial tcp: lookup registry-1.docker.io: no such host"
          run =
            (toolRun work)
              { trRebuildCommand = rebuild,
                trAdjust = \sync deps -> do
                  putMVar before =<< treeFiles (tsOverlay sync)
                  pure
                    deps
                      { usdProgress = (usdProgress deps) {pcMetrics = metrics},
                        usdWithGate = \setup keys action -> tsNote sync "gate session" >> usdWithGate deps setup keys action
                      }
              }
      runOnImageHost False emptyFloors {nfBun = Just "1.1.0"} (Left offline) run $ \result built tmp -> do
        case trrOutcomes result of
          [ApplyHardFail (PackageKey "") msg False False] -> do
            assertTrue (T.unpack msg) ("could not build the image for the Portage tools: " `T.isPrefixOf` msg)
            assertTrue (T.unpack msg) (T.pack offline `T.isInfixOf` msg)
          other -> assertFailure ("expected one failure, got " <> show other)
        assertEq "nothing but the build ran" ["build"] (trrEvents result)
        assertEq "no image" [] built
        assertEq "image counter" (Just (String imageCounter)) =<< lastCounter "image" counters
        unchanged <- takeMVar before
        assertEq "the overlay is unchanged" unchanged =<< treeFiles (tmp </> "ov")

testMissingImageUnreadableTool :: IO ()
testMissingImageUnreadableTool =
  runOnImageHost False emptyFloors {nfNode = Just "22.12.0", nfNodeGyp = Just "13.0.0"} (Right ()) run $ \result built _ -> do
    case trrOutcomes result of
      [ApplyHardFail (PackageKey "") msg False False] -> assertTrue (T.unpack msg) ("node-gyp-13.0.0.ebuild" `T.isInfixOf` msg)
      other -> assertFailure ("expected one failure, got " <> show other)
    assertEq "nothing ran" [] (trrEvents result)
    assertEq "no image" [] built
  where
    run =
      (toolRun [denoBin])
        { trAdjust = \sync deps -> do
            BS.writeFile (tsOverlay sync </> "dev-build" </> "node-gyp" </> "node-gyp-13.0.0.ebuild") "EAPI=8\n\xff\n"
            pure deps
        }

-- | Every file below a directory with its content.
treeFiles :: FilePath -> IO [(FilePath, BS.ByteString)]
treeFiles dir = do
  names <- sort <$> listDirectory dir
  concat
    <$> mapM
      ( \name -> do
          let path = dir </> name
          isDir <- doesDirectoryExist path
          if isDir then treeFiles path else (\body -> [(path, body)]) <$> BS.readFile path
      )
      names

testMissingImageRow :: IO ()
testMissingImageRow = do
  (panel, steps) <- shown False
  forM_ ["Image preparation", "materialize image", "building image", "4/6"] $ \piece ->
    assertTrue ("the panel shows " <> T.unpack piece) (piece `T.isInfixOf` panel)
  assertEq "one image step" [imageStep] (filter (== imageStep) steps)
  (existing, noSteps) <- shown True
  assertTrue "no image panel" (not ("Image preparation" `T.isInfixOf` existing))
  assertEq "no image step" [] (filter (== imageStep) noSteps)
  where
    imageStep = String "Ensuring materialize image"
    shown present =
      withSystemTempDirectory "om-wave-image-row" $ \tmp -> do
        steps <- newIORef []
        let capture = tmp </> "panel"
            metrics =
              noopMetrics
                { mEnabled = True,
                  mSpanStart = \name attrs -> do
                    when (name == "step") $ modifyIORef' steps (<> [value | (key, value) <- attrs, key == "step"])
                    mSpanStart noopMetrics name attrs
                }
        result <- withFile capture WriteMode $ \h ->
          runTools
            (toolRun [denoBin])
              { trAdjust = \sync deps ->
                  pure
                    deps
                      { usdProgress = (usdProgress deps) {pcEnabled = True, pcHandle = h, pcMetrics = metrics},
                        usdToolsImageExists = pure present,
                        usdEnsureToolsImage = \report _ -> do
                          forM_ report $ \send -> send 4 6 "building image" Nothing
                          threadDelay 170_000
                          tsNote sync "build"
                          pure (Right ())
                      }
              }
        assertEq "deno-bin is committed" [denoBin] (packagesDone result)
        assertEq "builds only a missing image" (not present) ("build" `elem` trrEvents result)
        (,) <$> TIO.readFile capture <*> readIORef steps
