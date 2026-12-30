{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TupleSections #-}

-- | Integration coverage for gated publishing over fakes: the gate before
-- any publish or commit, overlay push after each commit, the halt on push
-- failure, held units, published-asset verification, and the new hard-fail
-- messages.
module Test.GatedPublish (tests) where

import CLI.Jobs (GrantState (..), ReadySnapshot (..), StepPriority (..), newReadyPool, newWorkBudget, readySnapshot, withReadyStep)
import CLI.Progress (MultiHandle (..), noopMultiHandle)
import Control.Concurrent.Async (wait, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, newMVar, putMVar, takeMVar, tryReadMVar)
import Control.Concurrent.STM (atomically)
import Control.Monad (forM_, unless, when)
import Data.Aeson (Value (..), decode, toJSON)
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isInfixOf, isSuffixOf, nub)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Text.IO qualified as TIO
import Metrics.Core (noopMetrics)
import Overlay.Version (parseEbuildVersion)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist, getFileSize, listDirectory, removeFile)
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Process (callProcess, readProcess)
import System.Timeout (timeout)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Git (withSignedRepo, withSigningRepo)
import Test.HttpFake (fakeResponse)
import Test.ReleaseRecovery (Fault, Hub (..), fault, hubClient, newHub, refusedWith)
import Test.Support (fakeTagArchive, fullyReleased, mkTestApplyEnv, onlyKeywords, plentyOfSpace, sidecarsDirty, testOverlayTarget, unusedReleaseOps, unusedVendorOps, writeMatchingCachesForPackage)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Apply
  ( ApplyEnv (..),
    HoldRequest (..),
    PublishControl (..),
    foldExitHardFail,
    newPublishControl,
  )
import Update.Apply.Errors (ApplyUnitError (..), applyUnitErrorMessage)
import Update.Apply.TestSupport
  ( AtomClosureTerminal (..),
    ObservableSet (..),
    applyPackagePhase1,
    awaitAtomProvider,
    goPublishAndOverlay,
    materializePlan,
    mkAtomClosureSession,
    mkHold,
    recordAtomClosureTerminal,
    wireAtomClosureDiskWait,
  )
import Update.Assets.Hash (digestSHA512, hashBytes)
import Update.Assets.Layout (vendorTarballName)
import Update.Assets.Release (ReleaseAsset (..), ReleaseCleanup (..), ReleaseFailure (..), ReleaseInfo (..), ReleaseOps (..), TagCleanup (..), productionReleaseOpsWithLatch)
import Update.Assets.Verify
  ( ManifestDist (..),
    assetsDownloadPrefix,
    parseManifestDist,
    verifyPublishedAsset,
    verifyUnitAssets,
  )
import Update.Check (PackageEntry (..))
import Update.DiskSpace (DiskSpaceProbe (..), MaterializeClass (..), diskGateWait, newDiskAdmission, seedWithDiskAdmission, unitPlan, withDiskUnit)
import Update.Distfiles (seedManagerDistfiles)
import Update.Gate (GateFailure (..), GateHandle (..), GateRequest (..), GateResult (..), passThroughGate)
import Update.Git (GitOps (..), gitRevParseHead, overlayRecoveryCommand)
import Update.GitHub (newGitHubLatch)
import Update.Go.Lanes (PlannedEbuild (..), RuntimeLanePlan (..), planFromTargets)
import Update.Go.Plan (PlanOps (..))
import Update.Go.Vendor (VendorOps (..))
import Update.Held (AssetRecord (..), GateRunRecord (..), HeldReason (..), ReleaseRecord (..), renderHeldReason)
import Update.Http (httpLbsEither)
import Update.Process (productionCommandRunner)
import Update.SourceArchive (managerSourceArchives)
import Update.Types (ApplyOutcome (..), PackageKey, SuccessLine (..), fetched, mkPackageKey, packageKeyText)
import Update.UpstreamFile (UpstreamFile (..))
import Update.UpstreamTag (UpstreamTags (..), UpstreamVersion (..))

tests :: TestTree
tests =
  testGroup
    "GatedPublish"
    [ testGroup
        "overlay push"
        [ testCase "commit and push alternate across two units" testCommitPushOrder,
          testCase "push inherits the only grant" (testPushGrant 1),
          testCase "push inherits one of two grants" (testPushGrant 2),
          testCase "push failure keeps the commit, prints no success" testPushFailureNoSuccess,
          testCase "Git Operations outage stops the push and halts" testGitOperationsBeforePush,
          testCase "empty parent advance reuses an identical gated tree" (testGatedParentAdvance IdenticalTree),
          testCase "unrelated package commit keeps the passed gate" (testGatedParentAdvance UnrelatedPackage),
          testCase "newly committed pin rejects a gated rename and restores its paths" (testGatedParentAdvance BrokenClosure),
          testCase "closure rejection preserves a competing worktree edit" (testGatedParentAdvance ConflictingEdit),
          testCase "closure rejection wins over a stale gate" (testGatedParentAdvance BrokenClosureObserved),
          testCase "resolved provider commit re-gates once and signs" (testRegateGitMv providerAdvance),
          testCase "shared path commit re-gates once and signs" (testRegateGitMv sharedAdvance),
          testCase "stale again after the re-gate is held without a third smoke run" testStaleTwiceHeld,
          testCase "a failed re-gate is held as a gate failure" testRegateFailsGitMv,
          testCase "second push fails: first pushed, second kept, third held halted" testHaltAcrossThree
        ],
      testGroup
        "gate"
        [ testCase "GitMv gate failure: no commit, held" testGitMvGateFailureHeld,
          testCase "GitMv container failure: held as container" testGitMvContainerFailureHeld,
          testCase "full path: nothing published before the gate" testFullPathNothingBeforeGate,
          testCase "stale before assets publish re-gates with the staged distfiles" testStaleBeforePublish,
          testCase "stale after assets re-gates against the published release and signs" testStaleAfterRelease,
          testCase "one re-gate covers both checks and the hold reports the assets" testStaleBothChecks,
          testCase "a failed re-gate after publishing is held as gate with the assets published" testRegateFailsAfterPublish,
          testCase "a stale hold with an unsafe capture leaves the changes in place" testStaleHoldCaptureFails,
          testCase "full path: a finished DISTDIR copy does not block the provider it waits for" testFullPathCopyHandoff,
          testCase "full path gate failure publishes nothing and holds" testFullPathGateFailure,
          testCase "Manifest command failure stops before the gate" (testFullPathManifestFailure False),
          testCase "local Manifest mismatch stops before the gate" (testFullPathManifestFailure True),
          testCase "assets push failure captures and restores the unit" (testAssetsPushHold False),
          testCase "failed publish capture leaves the overlay changes" (testAssetsPushHold True),
          testCase "failed releases record their stage, cleanup and certainty" testReleaseFailureRecords,
          testCase "filesystem error writing sidecars holds the unit" testSidecarFailure,
          testCase "reuse gate failure is held with assets published" testReuseGateFailureHeld,
          testCase "verification failure is held as verify" testVerifyFailureHeld
        ],
      testGroup
        "assets repository"
        [ testCase "a second run publishes on the commit of the first" testRepublish,
          testCase "changed checksums are committed" testChangedSidecars,
          testCase "a leftover tag on another commit stops before the release" testWrongLeftoverTag
        ],
      testGroup
        "source archive"
        [ testCase "a cached archive of an earlier commit is downloaded again" testStaleSourceArchive,
          testCase "a current cached archive is kept" testCurrentSourceArchive,
          testCase "a tag that moves during the run fails before the gate" (testSourceArchiveRejected (Just movedCommit) [movedCommit, plannedCommit]),
          testCase "an archive without a commit fails before the gate" (testSourceArchiveRejected Nothing ["could not read the commit of source archive crush-0.84.0.tar.gz"]),
          testCase "a crates.io source gets no commit line" testNoCommitLine,
          testCase "a moved tag refuses a content fix before any write" (testTagChangeRefused (Just plannedCommit) ("moved from commit " <> movedCommit <> " to " <> plannedCommit)),
          testCase "a missing tag refuses a content fix before any write" (testTagChangeRefused Nothing "no longer exists")
        ],
      testGroup
        "verification"
        [ testCase "asset matches its Manifest entry" testVerifyMatch,
          testCase "HTTP 404 fails naming the status" testVerify404,
          testCase "hash mismatch fails naming the hash" testVerifyMismatch,
          testCase "URL comes from the md5-cache SRC_URI" testVerifyUnitUrl,
          testCase "reuse path skips verification" testReuseSkipsVerify
        ],
      testGroup
        "messages"
        [ testCase "one message per new hard-fail class" testMessages,
          testCase "held units are not half-applied" testHeldNotHalfApplied
        ],
      testGroup
        "progress"
        [ testCase "GitMv row: smoke testing after the Manifest, then commit and push" testGitMvStatuses,
          testCase "a re-gate shows its own status without another step" testRegateStatus
        ]
    ]

------------------------------------------------------------------------
-- Fixtures

-- | Ordered record of commits, pushes, holds, gates, and publishes.
type Events = IORef [Text]

note :: Events -> Text -> IO ()
note ev e = modifyIORef' ev (++ [e])

-- | A GitMv package at @1.0@ with matching md5-cache; the fetcher reports
-- @1.1@.
seedGitMv :: FilePath -> Text -> Text -> IO PackageEntry
seedGitMv overlayRoot cat pn = do
  let pkgDir = overlayRoot </> T.unpack cat </> T.unpack pn
      name = T.unpack pn <> "-1.0.ebuild"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile (pkgDir </> name) "EAPI=8\nKEYWORDS=\"~amd64\"\n"
  TIO.writeFile (pkgDir </> "Manifest") "DIST x 1\n"
  writeMatchingCachesForPackage overlayRoot cat pn pkgDir
  pure
    PackageEntry
      { peKey = mkPackageKey cat pn,
        pePN = pn,
        peLocal = parseEbuildVersion "1.0",
        pePath = pkgDir </> name
      }

recordingGit :: Events -> FilePath -> GitOps
recordingGit ev assetsRoot =
  GitOps
    { goIsWorkTree = \_ -> pure True,
      goPathsDirty = sidecarsDirty,
      goAddAndCommit = \root _ msg -> do
        note ev ((if root == assetsRoot then "assets-commit " else "commit ") <> msg)
        pure (Right ()),
      goPush = \_ -> note ev "assets-push" >> pure (Right ()),
      goRevParseHead = \_ -> pure (Right "test-head"),
      goLastCommit = \_ _ -> pure (Right "test-head"),
      goCandidate = Nothing
    }

-- | Base env: recording git, gate, hold, and overlay push. @pushFails@
-- lists commit messages whose push fails.
gatedEnv ::
  Events ->
  FilePath ->
  FilePath ->
  (FilePath -> FilePath -> IO (Either Text ())) ->
  ReleaseOps ->
  VendorOps ->
  (GateRequest -> IO GateResult) ->
  IO ApplyEnv
gatedEnv ev overlayRoot assetsRoot ebuildRun releaseOps vendorOps gateFn = do
  assetsLock <- newMVar ()
  overlayLock <- newMVar ()
  budget <- newWorkBudget 2
  ceilings <- newMVar Nothing
  let planOps =
        PlanOps
          { poGentooTree = "/nonexistent/gentoo-tree",
            poListVersions = \_ -> pure (Left "unused"),
            poReleases = fullyReleased,
            poFetchGoMod = \_ -> pure (FileBody "module x\ngo 1.26.5\n"),
            poWorkBudget = budget,
            poUnreadableLocalFails = True,
            poOnSkippedEbuilds = \_ -> pure (),
            poCeilingsCache = ceilings
          }
  env0 <-
    mkTestApplyEnv
      (recordingGit ev assetsRoot)
      planOps
      ebuildRun
      releaseOps
      vendorOps
      (Just assetsRoot)
      assetsLock
      overlayLock
  publish <-
    newPublishControl
      (Just testOverlayTarget)
      ( \root target commit -> do
          assertEq "overlay repository" overlayRoot root
          assertEq "checked publication target" testOverlayTarget target
          assertEq "captured commit ID" "test-head" commit
          note ev "push" >> pure (Right ())
      )
      (\_ _ key _ _ -> note ev ("verify " <> packageKeyText key) >> pure (Right ()))
  pure
    env0
      { aeFetcher = \_ -> pure (Right (fetched (parseEbuildVersion "1.1"))),
        aeGate = passThroughGate {ghGate = \req -> note ev ("gate " <> packageKeyText (grKey req)) >> gateFn req},
        aeHold = \req -> do
          note ev ("hold " <> packageKeyText (hrKey req) <> " " <> renderHeldReason (hrReason req))
          pure (Right ("/held/" <> T.unpack (packageKeyText (hrKey req)))),
        aePublish = publish
      }

manifestWriter :: FilePath -> FilePath -> FilePath -> IO (Either Text ())
manifestWriter _overlay pkgDir name = do
  TIO.writeFile (pkgDir </> "Manifest") ("DIST " <> T.pack name <> " 1\n")
  pure (Right ())

passGate :: GateRequest -> IO GateResult
passGate _ = pure (GatePassed [GateRunRecord Nothing "pass"] [])

failGate :: GateRequest -> IO GateResult
failGate req =
  pure . GateFailed $
    GateFailure
      { gfReason = HeldGate,
        gfMessage = packageKeyText (grKey req) <> "-1.1: fail: build (log: /logs/r1/build.log)",
        gfRuns = [GateRunRecord Nothing "fail: build"],
        gfLogDirs = ["/logs/r1"]
      }

-- | Real GitMv policy keys.
deno, kiroCli, grokBuild :: (Text, Text)
deno = ("dev-lang", "deno-bin")
kiroCli = ("dev-util", "kiro-cli-bin")
grokBuild = ("dev-util", "grok-build-bin")

withGitMv :: [(Text, Text)] -> (FilePath -> [PackageEntry] -> IO a) -> IO a
withGitMv pkgs k =
  withSystemTempDirectory "om-gated-gitmv" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
    entries <- mapM (uncurry (seedGitMv overlayRoot)) pkgs
    k overlayRoot entries

------------------------------------------------------------------------
-- Overlay push

testPushGrant :: Int -> IO ()
testPushGrant capacity = withGitMv [deno] $ \root entries -> do
  events <- newIORef []
  env <- gatedEnv events root (root </> "assets") (manifestWriter root) unusedReleaseOps unusedVendorOps passGate
  pool <- newReadyPool noopMetrics capacity
  started <- newEmptyMVar
  finish <- newEmptyMVar
  let publish = (aePublish env) {pcPushOverlay = \_ _ _ -> putMVar started () >> takeMVar finish >> pure (Right ())}
      run entry = withReadyStep pool (Just (peKey entry)) OrdinaryStep (applyPackagePhase1 env {aePublish = publish} root entry)
  result <- timeout 5000000 $ withAsync (concat <$> mapM run entries) $ \worker -> do
    takeMVar started
    snapshot <- atomically (readySnapshot pool)
    assertEq "push inherits exactly one package grant" (ReadySnapshot capacity 1 0 (Map.singleton denoKey Executing) []) snapshot
    putMVar finish ()
    wait worker
  assertTrue "push finished" (maybe False (any isSuccess) result)
  assertEq "commit released after push" (ReadySnapshot capacity 0 0 Map.empty []) =<< atomically (readySnapshot pool)

testCommitPushOrder :: IO ()
testCommitPushOrder = withGitMv [deno, kiroCli] $ \overlayRoot entries -> do
  ev <- newIORef []
  env <- gatedEnv ev overlayRoot (overlayRoot </> "assets") (manifestWriter overlayRoot) unusedReleaseOps unusedVendorOps passGate
  outs <- concat <$> mapM (applyPackagePhase1 env overlayRoot) entries
  assertTrue "both succeed" (all isSuccess outs && length outs == 2)
  events <- readIORef ev
  assertEq
    "gate, commit, push per unit, in order"
    [ "gate dev-lang/deno-bin",
      "commit dev-lang/deno-bin: 1.1",
      "push",
      "gate dev-util/kiro-cli-bin",
      "commit dev-util/kiro-cli-bin: 1.1",
      "push"
    ]
    events

data ParentAdvance = IdenticalTree | UnrelatedPackage | BrokenClosure | ConflictingEdit | BrokenClosureObserved
  deriving (Eq)

-- | A fake gate that passes the refreshed candidate with the given observable
-- set, after running @advance@ with the 1-based call number.
passCandidate :: ObservableSet -> (Int -> IO ()) -> IORef Int -> GateRequest -> IO GateResult
passCandidate observed advance calls req = do
  refreshed <- assertRight "refreshed candidate" =<< grRefreshCandidate req
  n <- atomicModifyIORef' calls (\c -> (c + 1, c + 1))
  advance n
  case refreshed of
    Just candidate -> pure (GatePassedCandidate [GateRunRecord Nothing "pass"] [] candidate observed)
    Nothing -> assertFailure "the gate has no candidate"

denoKey, kiroKey :: PackageKey
denoKey = mkPackageKey "dev-lang" "deno-bin"
kiroKey = mkPackageKey "dev-util" "kiro-cli-bin"

testGatedParentAdvance :: ParentAdvance -> IO ()
testGatedParentAdvance scenario = withGitMv [deno, kiroCli] $ \root entries -> do
  ev <- newIORef []
  calls <- newIORef 0
  let git args = callProcess "git" (["-C", root] <> args)
      readGit args = T.strip . T.pack <$> readProcess "git" (["-C", root] <> args) ""
      consumer = "dev-util/kiro-cli-bin/kiro-cli-bin-1.0.ebuild"
      old = "dev-lang/deno-bin/deno-bin-1.0.ebuild"
      new = "dev-lang/deno-bin/deno-bin-1.1.ebuild"
      manifest = "dev-lang/deno-bin/Manifest"
      cache = "metadata/md5-cache/dev-lang/deno-bin-1.0"
      readHead = assertRight "HEAD" =<< gitRevParseHead productionCommandRunner root
      observed
        | scenario == BrokenClosureObserved = ObservePackages (Set.fromList [denoKey, kiroKey])
        | otherwise = ObservePackages (Set.singleton denoKey)
  withSigningRepo root (recordingGit ev (root </> "assets")) $ \gitOps -> do
    originalManifest <- TIO.readFile (root </> manifest)
    originalCache <- BS.readFile (root </> cache)
    writeFile (root </> "unrelated") "staged\n"
    git ["add", "unrelated"]
    writeFile (root </> "unrelated") "unstaged\n"
    advanced <- newIORef ""
    env0 <- gatedEnv ev root (root </> "assets") (manifestWriter root) unusedReleaseOps unusedVendorOps passGate
    let advance _ = do
          assertEq "smoke outside repo lock" (Just ()) =<< tryReadMVar (aeOverlayLock env0)
          case scenario of
            IdenticalTree -> git ["commit", "-qm", "empty advance", "--allow-empty", "--only"]
            UnrelatedPackage -> do
              writeFile (root </> consumer) "# changed in HEAD\n"
              git ["commit", "-qm", "unrelated change", "--", consumer]
            _ -> do
              writeFile (root </> consumer) "RDEPEND=\"=dev-lang/deno-bin-1.0\"\n"
              git ["commit", "-qm", "keep old", "--", consumer]
          when (scenario == ConflictingEdit) $
            writeFile (root </> manifest) "conflicting edit\n"
          readHead >>= writeIORef advanced
        publish =
          (aePublish env0)
            { pcPushOverlay = \_ _ commit -> do
                before <- readIORef advanced
                assertEq "push happens after branch advances" commit =<< readHead
                assertEq "signed parent is latest HEAD" before =<< readGit ["show", "-s", "--format=%P", T.unpack commit]
                assertTrue "pushed object is signed" . T.isInfixOf "gpgsig" =<< readGit ["cat-file", "-p", T.unpack commit]
                note ev "push"
                pure (Right ())
            }
        env =
          env0
            { aePublish = publish,
              aeGitOps = gitOps,
              aeGate = passThroughGate {ghGate = \req -> assertTrue "gate receives candidate tree" (isJust (grCandidateTree req)) >> passCandidate observed advance calls req},
              aeEgencacheRunner = \request -> do
                result <- aeEgencacheRunner env0 request
                removeFile (root </> cache)
                pure result
            }
    result <- concat <$> mapM (applyPackagePhase1 env root) (take 1 entries)
    events <- readIORef ev
    gates <- readIORef calls
    case scenario of
      _ | scenario `elem` [IdenticalTree, UnrelatedPackage] -> do
        assertTrue ("the passed gate holds: " <> show result) (any isSuccess result)
        assertEq "exact commit pushed" ["push"] events
        assertEq "one smoke run" 1 gates
      _ -> do
        before <- readIORef advanced
        assertEq "advanced commit preserved" before =<< readHead
        assertEq "nothing pushed on rejection" [] events
        assertEq "closure rejection runs no second smoke" 1 gates
        assertTrue "old ebuild restored" =<< doesFileExist (root </> old)
        assertEq "prepared ebuild removed" False =<< doesFileExist (root </> new)
        assertEq "cache restored" originalCache =<< BS.readFile (root </> cache)
        let expectedManifest = if scenario == ConflictingEdit then "conflicting edit\n" else originalManifest
        assertEq "Manifest ownership respected" expectedManifest =<< TIO.readFile (root </> manifest)
        case result of
          [ApplyHardFail _ msg dirty False] -> do
            assertTrue ("rejection reason: " <> T.unpack msg) ("introduced by candidate" `T.isInfixOf` msg)
            assertEq "only conflict leaves prepared paths" (scenario == ConflictingEdit) dirty
            when dirty (assertTrue "conflicting path reported" (T.pack manifest `T.isInfixOf` msg))
          other -> assertFailure ("expected candidate rejection, got " <> show other)
    assertEq "unrelated index preserved" "staged" =<< readGit ["show", ":unrelated"]
    assertEq "unrelated worktree preserved" "unstaged\n" =<< readFile (root </> "unrelated")

-- | What a stale-gate run observed.
data StaleRun = StaleRun
  { srRoot :: FilePath,
    srResult :: [ApplyOutcome],
    srEvents :: [Text],
    srGates :: [GateRequest],
    srHolds :: [HoldRequest]
  }

-- | A deno-bin unit over a signing repository. The fake gate passes with the
-- observable set after running @advance@ on each 1-based call, and @gateFn@
-- may replace its result.
withStaleGitMv ::
  ObservableSet ->
  (Int -> FilePath -> IO ()) ->
  (Int -> GateResult -> IO GateResult) ->
  (StaleRun -> FilePath -> IO a) ->
  IO a
withStaleGitMv observed advance verdict k = withGitMv [deno, kiroCli] $ \root entries -> do
  ev <- newIORef []
  calls <- newIORef 0
  requests <- newIORef []
  holds <- newIORef []
  let heldRoot = takeDirectory root </> "held"
  withSigningRepo root (recordingGit ev (root </> "assets")) $ \gitOps -> do
    env0 <- gatedEnv ev root (root </> "assets") (manifestWriter root) unusedReleaseOps unusedVendorOps passGate
    let gateFn req = do
          modifyIORef' requests (<> [req])
          n <- (+ 1) <$> readIORef calls
          passed <- passCandidate observed (`advance` root) calls req
          verdict n passed
        env =
          env0
            { aePublish = (aePublish env0) {pcPushOverlay = \_ _ _ -> note ev "push" >> pure (Right ())},
              aeGitOps = gitOps,
              aeGate = passThroughGate {ghGate = \req -> note ev ("gate " <> packageKeyText (grKey req)) >> gateFn req},
              aeHold = \req -> do
                modifyIORef' holds (<> [req])
                note ev ("hold " <> packageKeyText (hrKey req) <> " " <> renderHeldReason (hrReason req))
                mkHold productionCommandRunner (aeTreeLock env0) root heldRoot "fixture" req
            }
    result <- concat <$> mapM (applyPackagePhase1 env root) (take 1 entries)
    run <- StaleRun root result <$> readIORef ev <*> readIORef requests <*> readIORef holds
    k run heldRoot

commitFile :: FilePath -> FilePath -> String -> IO ()
commitFile root path body = do
  createDirectoryIfMissing True (takeDirectory (root </> path))
  writeFile (root </> path) body
  callProcess "git" ["-C", root, "add", path]
  callProcess "git" ["-C", root, "commit", "-qm", "concurrent " <> path, "--", path]

-- | Advance the repository on the first gate only.
providerAdvance, sharedAdvance :: (ObservableSet, Int -> FilePath -> IO ())
providerAdvance = (ObservePackages (Set.fromList [denoKey, kiroKey]), \n root -> when (n == 1) (commitFile root "dev-util/kiro-cli-bin/kiro-cli-bin-1.0.ebuild" "# provider changed\n"))
sharedAdvance = (ObservePackages (Set.singleton denoKey), \n root -> when (n == 1) (commitFile root "eclass/shared.eclass" "# shared changed\n"))

testRegateGitMv :: (ObservableSet, Int -> FilePath -> IO ()) -> IO ()
testRegateGitMv (observed, advance) = withStaleGitMv observed advance (\_ r -> pure r) $ \run _ -> do
  assertTrue ("the re-gate signs: " <> show (srResult run)) (any isSuccess (srResult run))
  assertEq "two smoke runs" 2 (length (srGates run))
  assertEq "no hold" [] (srHolds run)
  assertTrue "committed and pushed" ("push" `elem` srEvents run)

testStaleTwiceHeld :: IO ()
testStaleTwiceHeld = withStaleGitMv (ObservePackages (Set.fromList [denoKey])) advance (\_ r -> pure r) $ \run heldRoot -> do
  assertEq "two smoke runs, never a third" 2 (length (srGates run))
  assertEq "held, nothing pushed" ["gate dev-lang/deno-bin", "gate dev-lang/deno-bin", "hold dev-lang/deno-bin stale-gate"] (srEvents run)
  case (srResult run, srHolds run) of
    ([ApplyHardFail _ msg half published], [req]) -> do
      assertTrue ("names the changed path: " <> T.unpack msg) ("eclass/shared.eclass" `T.isInfixOf` msg)
      assertTrue "names the held entry" ("held in" `T.isInfixOf` msg)
      assertTrue "the old retry message is gone" (not ("retry the update" `T.isInfixOf` msg))
      assertTrue "not half-applied" (not half)
      assertTrue "nothing published" (not published)
      assertEq "reason" HeldStaleGate (hrReason req)
      assertEq "the first gate is recorded" [GateRunRecord Nothing "pass"] (hrFirstRuns req)
      assertEq "the re-gate is recorded" [GateRunRecord Nothing "pass"] (hrRuns req)
    other -> assertFailure ("expected one held hard fail, got " <> show other)
  assertEq "overlay paths match HEAD" "" =<< overlayStatus (srRoot run)
  entry <- listDirectory (heldRoot </> "fixture" </> "dev-lang")
  assertEq "the entry exists" ["deno-bin-1.1"] entry
  where
    advance n root = commitFile root "eclass/shared.eclass" ("# shared " <> show n <> "\n")

testRegateFailsGitMv :: IO ()
testRegateFailsGitMv = uncurry withStaleGitMv sharedAdvance failSecond $ \run _ -> do
  assertEq "two smoke runs" 2 (length (srGates run))
  case (srResult run, srHolds run) of
    ([ApplyHardFail _ msg _ published], [req]) -> do
      assertTrue "reports the gate failure" ("smoke gate failed" `T.isInfixOf` msg)
      assertTrue "nothing published" (not published)
      assertEq "held as a gate failure" HeldGate (hrReason req)
    other -> assertFailure ("expected one held hard fail, got " <> show other)
  assertEq "overlay paths match HEAD" "" =<< overlayStatus (srRoot run)

-- | Pass the first gate and fail the second.
failSecond :: Int -> GateResult -> IO GateResult
failSecond n result
  | n == 2 =
      pure . GateFailed $
        GateFailure
          { gfReason = HeldGate,
            gfMessage = "dev-lang/deno-bin-1.1: fail: build",
            gfRuns = [GateRunRecord Nothing "fail: build"],
            gfLogDirs = []
          }
  | otherwise = pure result

testRegateStatus :: IO ()
testRegateStatus = withGitMv [deno, kiroCli] $ \root entries -> do
  ev <- newIORef []
  statuses <- newIORef []
  calls <- newIORef 0
  withSigningRepo root (recordingGit ev (root </> "assets")) $ \gitOps -> do
    env0 <- gatedEnv ev root (root </> "assets") (manifestWriter root) unusedReleaseOps unusedVendorOps passGate
    let (observed, advance) = sharedAdvance
        env =
          env0
            { aePublish = (aePublish env0) {pcPushOverlay = \_ _ _ -> pure (Right ())},
              aeGitOps = gitOps,
              aeGate = passThroughGate {ghGate = passCandidate observed (`advance` root) calls},
              aeMulti = noopMultiHandle {mhStatusAt = \_ _ s -> modifyIORef' statuses (<> [s])}
            }
    _ <- concat <$> mapM (applyPackagePhase1 env root) (take 1 entries)
    got <- readIORef statuses
    assertEq
      "status order after the Manifest"
      ["smoke testing", "committing", "smoke testing again: candidate changed", "committing", "pushing overlay"]
      (drop 1 (dropWhile (not . ("manifest" `T.isInfixOf`) . T.toLower) got))

testPushFailureNoSuccess :: IO ()
testPushFailureNoSuccess = withGitMv [deno] $ \overlayRoot entries -> do
  ev <- newIORef []
  env0 <- gatedEnv ev overlayRoot (overlayRoot </> "assets") (manifestWriter overlayRoot) unusedReleaseOps unusedVendorOps passGate
  let env = env0 {aePublish = (aePublish env0) {pcPushOverlay = \_ _ _ -> pure (Left "git push failed: network unreachable")}}
  outs <- concat <$> mapM (applyPackagePhase1 env overlayRoot) entries
  case outs of
    [ApplyHardFail _ msg half _] -> do
      assertTrue "names git push" (overlayRecoveryCommand overlayRoot testOverlayTarget "test-head" `T.isInfixOf` msg)
      assertTrue "commit kept" ("commit is kept" `T.isInfixOf` msg)
      assertTrue "not half-applied" (not half)
    other -> assertFailure ("expected one hard fail, got " <> show other)
  events <- readIORef ev
  assertTrue "commit happened" ("commit dev-lang/deno-bin: 1.1" `elem` events)
  halted <- readIORef (pcHalted (aePublish env))
  assertTrue "publishing halted" (isJust halted)

testGitOperationsBeforePush :: IO ()
testGitOperationsBeforePush = withGitMv [deno] $ \overlayRoot entries -> do
  ev <- newIORef []
  env0 <- gatedEnv ev overlayRoot (overlayRoot </> "assets") (manifestWriter overlayRoot) unusedReleaseOps unusedVendorOps passGate
  let env = env0 {aeGitOperationsHealth = pure (Left "GitHub Git Operations is major_outage")}
  outs <- concat <$> mapM (applyPackagePhase1 env overlayRoot) entries
  events <- readIORef ev
  assertTrue "push not attempted" ("push" `notElem` events)
  assertTrue "hard fail names the outage" (any (\case ApplyHardFail _ m _ _ -> "major_outage" `T.isInfixOf` m; _ -> False) outs)
  let recovery = overlayRecoveryCommand overlayRoot testOverlayTarget "test-head"
  assertTrue "outage includes the same recovery command" (any (\case ApplyHardFail _ m _ _ -> recovery `T.isInfixOf` m; _ -> False) outs)
  halted <- readIORef (pcHalted (aePublish env))
  assertTrue "publishing halted" (isJust halted)

testHaltAcrossThree :: IO ()
testHaltAcrossThree = withGitMv [deno, kiroCli, grokBuild] $ \overlayRoot entries -> do
  ev <- newIORef []
  pushes <- newIORef (0 :: Int)
  env0 <- gatedEnv ev overlayRoot (overlayRoot </> "assets") (manifestWriter overlayRoot) unusedReleaseOps unusedVendorOps passGate
  let push _ _ _ = do
        modifyIORef' pushes (+ 1)
        n <- readIORef pushes
        if n == 2
          then pure (Left "git push failed: rejected")
          else note ev "push" >> pure (Right ())
      env = env0 {aePublish = (aePublish env0) {pcPushOverlay = push}}
  outs <- concat <$> mapM (applyPackagePhase1 env overlayRoot) entries
  events <- readIORef ev
  case outs of
    [ApplySuccess {}, ApplyHardFail _ pushMsg _ _, ApplyHardFail _ haltMsg half _] -> do
      assertTrue "second names git push" ("push" `T.isInfixOf` pushMsg && "git -C" `T.isInfixOf` pushMsg)
      assertTrue "third says halted" ("publishing halted" `T.isInfixOf` haltMsg)
      assertTrue "third names the failed push" ("dev-util/kiro-cli-bin: 1.1" `T.isInfixOf` haltMsg)
      assertTrue "third is not half-applied" (not half)
    other -> assertFailure ("unexpected outcomes " <> show other)
  assertTrue "second committed" ("commit dev-util/kiro-cli-bin: 1.1" `elem` events)
  assertTrue "third not committed" ("commit dev-util/grok-build-bin: 1.1" `notElem` events)
  assertTrue "third gated" ("gate dev-util/grok-build-bin" `elem` events)
  assertTrue "third held halted" ("hold dev-util/grok-build-bin halted" `elem` events)
  assertEq "one successful push" 1 (length (filter (== "push") events))
  assertTrue "exit 1" (foldExitHardFail outs)

------------------------------------------------------------------------
-- Gate

testGitMvGateFailureHeld :: IO ()
testGitMvGateFailureHeld = withGitMv [deno] $ \overlayRoot entries -> do
  ev <- newIORef []
  env <- gatedEnv ev overlayRoot (overlayRoot </> "assets") (manifestWriter overlayRoot) unusedReleaseOps unusedVendorOps (\req -> assertEq "GitMv has no publish tags" [] (grPublishTags req) >> failGate req)
  outs <- concat <$> mapM (applyPackagePhase1 env overlayRoot) entries
  events <- readIORef ev
  assertEq "gate then hold, no commit" ["gate dev-lang/deno-bin", "hold dev-lang/deno-bin gate"] events
  case outs of
    [ApplyHardFail _ msg half published] -> do
      assertTrue "smoke gate failed" ("smoke gate failed" `T.isInfixOf` msg)
      assertTrue "names the stage" ("fail: build" `T.isInfixOf` msg)
      assertTrue "names the log" ("/logs/r1/build.log" `T.isInfixOf` msg)
      assertTrue "names the held entry" ("/held/dev-lang/deno-bin" `T.isInfixOf` msg)
      assertTrue "no half-applied warning" (not half)
      assertTrue "nothing published" (not published)
    other -> assertFailure ("expected one hard fail, got " <> show other)

testGitMvContainerFailureHeld :: IO ()
testGitMvContainerFailureHeld = withGitMv [deno] $ \overlayRoot entries -> do
  ev <- newIORef []
  let gate r =
        failGate r >>= \case
          GateFailed failure ->
            pure (GateFailed failure {gfReason = HeldContainer, gfMessage = packageKeyText (grKey r) <> "-1.1: fail: container (container stopped during build: exit 137)"})
          other -> pure other
  env <- gatedEnv ev overlayRoot (overlayRoot </> "assets") (manifestWriter overlayRoot) unusedReleaseOps unusedVendorOps gate
  outs <- concat <$> mapM (applyPackagePhase1 env overlayRoot) entries
  assertEq "gated once, held, no commit" ["gate dev-lang/deno-bin", "hold dev-lang/deno-bin container"] =<< readIORef ev
  case outs of
    [ApplyHardFail _ msg _ published] -> do
      assertTrue "keeps the gate prefix" ("smoke gate failed: " `T.isPrefixOf` msg)
      assertTrue "names the interrupted step" ("container stopped during build" `T.isInfixOf` msg)
      assertTrue "nothing published" (not published)
    other -> assertFailure ("expected one hard fail, got " <> show other)

-- | A crush full-path unit over fakes, as in the apply progress tests.
withFullPath ::
  (FilePath -> FilePath -> PackageEntry -> (Events -> (GateRequest -> IO GateResult) -> ReleaseOps -> IO ApplyEnv) -> IO a) ->
  IO a
withFullPath k =
  withSystemTempDirectory "om-gated-full" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "app-misc" </> "crush"
        ebuildName = "crush-0.84.0.ebuild"
        tarballName = vendorTarballName "crush" "0.84.0"
        assetBytes = fullPathAssetBytes
        entry =
          PackageEntry
            { peKey = mkPackageKey "app-misc" "crush",
              pePN = "crush",
              peLocal = parseEbuildVersion "0.84.0",
              pePath = pkgDir </> ebuildName
            }
        distDir = fullPathDistDir overlayRoot
        -- Like Portage: hash the DISTDIR copy, or note that it was fetched.
        ebuildRun _pkg _name = do
          seeded <- doesFileExist (distDir </> tarballName)
          bytes <-
            if seeded
              then BS.readFile (distDir </> tarballName)
              else appendFile (fullPathFetchedMarker overlayRoot) tarballName >> pure assetBytes
          TIO.writeFile
            (pkgDir </> "Manifest")
            ("DIST " <> T.pack tarballName <> " 1 SHA512 " <> digestSHA512 (hashBytes bytes) <> "\n")
          pure (Right ())
        vendorOps =
          VendorOps
            { voClone = \_ _ dest -> do
                createDirectoryIfMissing True dest
                TIO.writeFile (dest </> "go.mod") "module x\ngo 1.26.5\n"
                pure (Right ()),
              voHostGoVersion = pure (Right "1.26.5"),
              voGoModDownload = \_ -> pure (Right ()),
              voTarXz = \_ _ outPath -> BS.writeFile outPath assetBytes >> pure (Right ()),
              voFreeBytes = plentyOfSpace
            }
    createDirectoryIfMissing True pkgDir
    createDirectoryIfMissing True assetsRoot
    createDirectoryIfMissing True distDir
    TIO.writeFile
      (pkgDir </> ebuildName)
      ( T.unlines
          [ "EAPI=8",
            "inherit go-module",
            "BDEPEND=\">=dev-lang/go-1.26.5:=\"",
            "KEYWORDS=\"~amd64\"",
            "SRC_URI=\"https://example/a-${PV}.tar.gz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/crush-${PV}/crush-${PV}-vendor.tar.xz\""
          ]
      )
    TIO.writeFile (pkgDir </> "Manifest") "DIST x 1\n"
    writeMatchingCachesForPackage overlayRoot "app-misc" "crush" pkgDir
    k overlayRoot assetsRoot entry $ \ev gateFn releaseOps -> do
      env <- gatedEnv ev overlayRoot assetsRoot ebuildRun releaseOps vendorOps gateFn
      pure env {aeSeedDistfiles = \_ _ -> seedManagerDistfiles distDir}

-- | The manager @DISTDIR@ of a 'withFullPath' fixture.
fullPathDistDir :: FilePath -> FilePath
fullPathDistDir overlayRoot = takeDirectory overlayRoot </> "distfiles"

-- | Written when the fake @ebuild manifest@ had to fetch a distfile.
fullPathFetchedMarker :: FilePath -> FilePath
fullPathFetchedMarker overlayRoot = takeDirectory overlayRoot </> "manifest-fetched"

fullPathAssetBytes :: BS.ByteString
fullPathAssetBytes = encodeUtf8 "vendor-tarball-bytes-for-gated"

runFullPath :: ApplyEnv -> FilePath -> PackageEntry -> IO ApplyOutcome
runFullPath env overlayRoot entry = do
  steps <- newIORef 0
  goPublishAndOverlay
    Nothing
    env
    overlayRoot
    entry
    "charmbracelet"
    "crush"
    "v"
    Nothing
    (onlyKeywords ["~amd64"])
    [SuccessLine (parseEbuildVersion "0.80.0") (parseEbuildVersion "0.84.0") (Just "(dev-lang/go ~amd64)") Nothing]
    (parseEbuildVersion "0.84.0")
    steps
    1

-- | The commit planning saw behind the tag of a 'SourceFix'.
plannedCommit :: Text
plannedCommit = T.replicate 40 "b"

movedCommit :: Text
movedCommit = T.replicate 40 "a"

tagArchiveSrcUri, cratesIoSrcUri :: Text
tagArchiveSrcUri = "https://github.com/charmbracelet/crush/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz"
cratesIoSrcUri = "https://crates.io/api/v1/crates/crush/${PV}/download -> ${P}.crate"

-- | What a content fix of crush 0.84.0 did over fakes.
data SourceFix = SourceFix
  { sfOutcomes :: [ApplyOutcome],
    sfEvents :: [Text],
    -- | Ebuild texts by file name afterwards.
    sfEbuilds :: Map.Map FilePath Text,
    -- | The source archive in the manager @DISTDIR@ afterwards.
    sfArchive :: Maybe BS.ByteString
  }

-- | Fix crush 0.84.0 with the real archive checks. The fake @ebuild manifest@
-- downloads the source archive only when it is not cached.
runSourceFix ::
  -- | Upstream source and commit line of the local ebuild.
  Text ->
  Maybe Text ->
  -- | Commit of the tag when planned; 'Nothing' when the tag is gone.
  Maybe Text ->
  -- | Archive in the cache before the run.
  Maybe BS.ByteString ->
  -- | Archive that upstream serves.
  BS.ByteString ->
  IO SourceFix
runSourceFix srcUri mRecorded mPlanned mCached served = withFullPath $ \overlayRoot _ entry mkEnv -> do
  let distDir = fullPathDistDir overlayRoot
      archive = distDir </> "crush-0.84.0.tar.gz"
      pkgDir = takeDirectory (pePath entry)
      ver = parseEbuildVersion "0.84.0"
      plan =
        (planFromTargets [])
          { glpEbuilds = [PlannedEbuild {pePV = ver, peKeywords = ["~amd64"], peLanes = [], peArchitectures = Nothing}],
            glpUniquePVs = [ver],
            glpUpstreamTags = Just (UpstreamTags [] [UpstreamVersion ver (Just "v0.84.0") (Just c) | c <- maybe [] pure mPlanned] Nothing),
            glpUnreadable = Just []
          }
  body <- TIO.readFile (pePath entry)
  TIO.writeFile (pePath entry) $
    T.replace
      "SRC_URI=\"https://example/a-${PV}.tar.gz\""
      (maybe "" (\c -> "# Upstream commit: " <> c <> "\n") mRecorded <> "SRC_URI=\"" <> srcUri <> "\"")
      body
  writeMatchingCachesForPackage overlayRoot "app-misc" "crush" pkgDir
  mapM_ (BS.writeFile archive) mCached
  ev <- newIORef []
  env0 <- mkEnv ev passGate (recordingRelease ev)
  let env =
        env0
          { aeSourceArchives = managerSourceArchives distDir,
            aeEbuildRunner = \key dir name -> do
              note ev "manifest"
              cached <- doesFileExist archive
              unless cached $ note ev "download" >> BS.writeFile archive served
              aeEbuildRunner env0 key dir name
          }
  outcomes <- materializePlan env overlayRoot entry "charmbracelet" "crush" "v" Nothing plan [ver] [ver] 0
  events <- readIORef ev
  names <- filter (".ebuild" `isSuffixOf`) <$> listDirectory pkgDir
  ebuilds <- Map.fromList <$> mapM (\n -> (n,) <$> TIO.readFile (pkgDir </> n)) names
  kept <- doesFileExist archive
  left <- if kept then Just <$> BS.readFile archive else pure Nothing
  pure (SourceFix outcomes events ebuilds left)

assertFixed :: SourceFix -> IO Text
assertFixed run = do
  case sfOutcomes run of
    [ApplySuccess {}] -> pure ()
    other -> assertFailure ("expected one success, got " <> show other)
  case Map.toList (sfEbuilds run) of
    [("crush-0.84.0-r1.ebuild", body)] -> pure body
    other -> assertFailure ("unexpected ebuilds " <> show (map fst other))

testStaleSourceArchive :: IO ()
testStaleSourceArchive = do
  let fresh = fakeTagArchive (Just plannedCommit)
  run <- runSourceFix tagArchiveSrcUri Nothing (Just plannedCommit) (Just (fakeTagArchive (Just movedCommit))) fresh
  body <- assertFixed run
  assertEq "downloaded once" 1 (length (filter (== "download") (sfEvents run)))
  assertEq "archive replaced" (Just fresh) (sfArchive run)
  assertEq
    "one commit line, directly above SRC_URI"
    ["# Upstream commit: " <> plannedCommit, "SRC_URI=\"" <> tagArchiveSrcUri <> "\""]
    (take 2 (dropWhile (not . T.isPrefixOf "# Upstream commit") (T.lines body)))
  assertEq "no second line" 1 (T.count "# Upstream commit" body)

testCurrentSourceArchive :: IO ()
testCurrentSourceArchive = do
  let cached = fakeTagArchive (Just plannedCommit)
  run <- runSourceFix tagArchiveSrcUri (Just plannedCommit) (Just plannedCommit) (Just cached) "not served"
  body <- assertFixed run
  assertTrue "not downloaded" ("download" `notElem` sfEvents run)
  assertEq "archive kept" (Just cached) (sfArchive run)
  assertEq "still one commit line" 1 (T.count ("# Upstream commit: " <> plannedCommit) body)

testSourceArchiveRejected :: Maybe Text -> [Text] -> IO ()
testSourceArchiveRejected served needles = do
  run <- runSourceFix tagArchiveSrcUri Nothing (Just plannedCommit) Nothing (fakeTagArchive served)
  case sfOutcomes run of
    [ApplyHardFail _ msg _ published] -> do
      forM_ needles $ \needle -> assertTrue ("message has " <> T.unpack needle) (needle `T.isInfixOf` msg)
      assertTrue "nothing published" (not published)
    other -> assertFailure ("expected one hard fail, got " <> show other)
  assertEq "stopped after the Manifest" ["manifest", "download"] (sfEvents run)

testNoCommitLine :: IO ()
testNoCommitLine = do
  run <- runSourceFix cratesIoSrcUri Nothing (Just plannedCommit) Nothing "not served"
  body <- assertFixed run
  assertTrue "no commit line" (not ("Upstream commit" `T.isInfixOf` body))

testTagChangeRefused :: Maybe Text -> Text -> IO ()
testTagChangeRefused planned needle = do
  run <- runSourceFix tagArchiveSrcUri (Just movedCommit) planned Nothing "not served"
  case sfOutcomes run of
    [ApplyHardFail _ msg half published] -> do
      assertTrue "says what changed" (needle `T.isInfixOf` msg)
      assertTrue "names the rebuild command" ("rebuild app-misc/crush" `T.isInfixOf` msg)
      assertTrue "nothing written or published" (not half && not published)
    other -> assertFailure ("expected one hard fail, got " <> show other)
  assertEq "nothing ran" [] (sfEvents run)
  assertEq "the ebuild stays" ["crush-0.84.0.ebuild"] (Map.keys (sfEbuilds run))

-- | No release exists yet: the full path; creating one is recorded.
recordingRelease :: Events -> ReleaseOps
recordingRelease ev =
  ReleaseOps
    { roGetReleaseByTag = \_ _ _ -> pure (Right Nothing),
      roDownloadAsset = \_ _ -> pure (Left "should not download"),
      roCreateReleaseWithAssets = \_ _ -> note ev "release" >> pure (Right ())
    }

-- | The release and its asset exist: the reuse path.
reuseRelease :: BS.ByteString -> ReleaseOps
reuseRelease bytes =
  ReleaseOps
    { roGetReleaseByTag = \_ _ tag ->
        pure . Right . Just $
          ReleaseInfo
            { riId = 1,
              riTag = tag,
              riAssets =
                [ ReleaseAsset
                    { raName = T.pack (vendorTarballName "crush" "0.84.0"),
                      raBrowserDownloadUrl = "https://example/vendor",
                      raSize = Nothing
                    }
                ]
            },
      roDownloadAsset = \_ dest -> BS.writeFile dest bytes >> pure (Right ()),
      roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "should not create on reuse"))
    }

testFullPathNothingBeforeGate :: IO ()
testFullPathNothingBeforeGate = withFullPath $ \overlayRoot assetsRoot entry mkEnv -> do
  ev <- newIORef []
  sidecarsAtGate <- newIORef (Nothing :: Maybe [FilePath])
  let gateFn req = do
        exists <- doesDirectoryExist (assetsRoot </> "app-misc")
        listed <- if exists then listDirectory (assetsRoot </> "app-misc") else pure []
        modifyIORef' sidecarsAtGate (const (Just listed))
        assertEq "staged tarball" ["crush-0.84.0-vendor.tar.xz"] (map (reverse . takeWhile (/= '/') . reverse) (grStaged req))
        passGate req
  env0 <- mkEnv ev gateFn (recordingRelease ev)
  let git = aeGitOps env0
      env =
        env0
          { aeEbuildRunner = \key dir name -> do
              result <- aeEbuildRunner env0 key dir name
              note ev "manifest"
              pure result,
            aeEgencacheRunner = \req -> do
              result <- aeEgencacheRunner env0 req
              note ev "cache"
              pure result,
            aeGitOps =
              git
                { goAddAndCommit = \root paths msg -> do
                    when (root == assetsRoot) $ do
                      assertEq "three sidecars" 3 (length paths)
                      forM_ paths $ \path ->
                        assertTrue "sidecar exists before commit" =<< doesFileExist (root </> path)
                      note ev "sidecars"
                    goAddAndCommit git root paths msg
                }
          }
  outcome <- runFullPath env overlayRoot entry
  assertTrue "success" (isSuccess outcome)
  events <- readIORef ev
  assertEq
    "gate, then assets commit/push/release, verify, overlay commit, push"
    [ "manifest",
      "cache",
      "gate app-misc/crush",
      "sidecars",
      "assets-commit app-misc/crush: 0.84.0",
      "assets-push",
      "release",
      "verify app-misc/crush",
      "commit app-misc/crush: 0.84.0",
      "push"
    ]
    events
  atGate <- readIORef sidecarsAtGate
  assertEq "no sidecar before the gate" (Just []) atGate
  downloaded <- doesFileExist (fullPathFetchedMarker overlayRoot)
  assertTrue "the Manifest hashed the seeded distfile, fetching nothing" (not downloaded)
  seededBytes <- BS.readFile (fullPathDistDir overlayRoot </> "crush-0.84.0-vendor.tar.xz")
  assertEq "DISTDIR holds the built tarball" fullPathAssetBytes seededBytes

-- | What a full-path stale-gate run observed.
data FullStale = FullStale
  { fsResult :: ApplyOutcome,
    fsEvents :: [Text],
    fsGates :: [GateRequest],
    fsHolds :: [HoldRequest],
    fsRoot :: FilePath
  }

crushKey :: PackageKey
crushKey = mkPackageKey "app-misc" "crush"

-- | The crush full-path unit over a signing repository. @gateAdvance@ runs on
-- each gate call after its candidate is refreshed, @releaseAdvance@ runs while
-- the release is created, and @verdict@ may replace a gate's result.
runFullStale ::
  Bool ->
  (Int -> FilePath -> IO ()) ->
  (FilePath -> IO ()) ->
  (Int -> GateResult -> IO GateResult) ->
  (FullStale -> IO a) ->
  IO a
runFullStale blockCapture gateAdvance releaseAdvance verdict k = withFullPath $ \root assets entry mkEnv -> do
  ev <- newIORef []
  calls <- newIORef 0
  requests <- newIORef []
  holds <- newIORef []
  let heldRoot = takeDirectory root </> "held"
  withSigningRepo root (recordingGit ev assets) $ \gitOps -> do
    let release = recordingRelease ev
        advancing =
          release
            { roCreateReleaseWithAssets = \meta paths -> do
                releaseAdvance root
                roCreateReleaseWithAssets release meta paths
            }
        gateFn req = do
          modifyIORef' requests (<> [req])
          n <- (+ 1) <$> readIORef calls
          passed <- passCandidate (ObservePackages (Set.singleton crushKey)) (`gateAdvance` root) calls req
          verdict n passed
    env0 <- mkEnv ev gateFn advancing
    when blockCapture $ writeFile heldRoot "blocked"
    let env =
          env0
            { aePublish = (aePublish env0) {pcPushOverlay = \_ _ _ -> note ev "push" >> pure (Right ())},
              aeGitOps = gitOps,
              aeHold = \req -> do
                modifyIORef' holds (<> [req])
                note ev ("hold " <> packageKeyText (hrKey req) <> " " <> renderHeldReason (hrReason req))
                mkHold productionCommandRunner (aeTreeLock env0) root heldRoot "fixture" req
            }
    outcome <- runFullPath env root entry
    result <- FullStale outcome <$> readIORef ev <*> readIORef requests <*> readIORef holds <*> pure root
    k result

-- | The first gate call commits a root file.
advanceFirstGate :: Int -> FilePath -> IO ()
advanceFirstGate n root = when (n == 1) (commitFile root "committed-during-gate" "advance\n")

-- | A commit that lands while the release is being created.
advanceDuringRelease :: FilePath -> IO ()
advanceDuringRelease root = commitFile root "committed-during-release" "advance\n"

stagedNames :: GateRequest -> [FilePath]
stagedNames = map (reverse . takeWhile (/= '/') . reverse) . grStaged

testStaleBeforePublish :: IO ()
testStaleBeforePublish = runFullStale False advanceFirstGate (\_ -> pure ()) (\_ r -> pure r) $ \run -> do
  assertTrue ("re-gated and signed: " <> show (fsResult run)) (isSuccess (fsResult run))
  assertEq
    "gate again before anything is published"
    ["gate app-misc/crush", "gate app-misc/crush", "assets-commit app-misc/crush: 0.84.0", "assets-push", "release", "verify app-misc/crush", "push"]
    (fsEvents run)
  assertEq "both gates stage the built distfile" (replicate 2 ["crush-0.84.0-vendor.tar.xz"]) (map stagedNames (fsGates run))
  assertTrue "both gates name the publish tag" (not (any (null . grPublishTags) (fsGates run)))

testStaleAfterRelease :: IO ()
testStaleAfterRelease = runFullStale False (\_ _ -> pure ()) advanceDuringRelease (\_ r -> pure r) $ \run -> do
  assertTrue ("re-gated against the release and signed: " <> show (fsResult run)) (isSuccess (fsResult run))
  assertEq
    "assets publish, then the unit is gated again and signs"
    ["gate app-misc/crush", "assets-commit app-misc/crush: 0.84.0", "assets-push", "release", "verify app-misc/crush", "gate app-misc/crush", "push"]
    (fsEvents run)
  case fsGates run of
    [first, second] -> do
      assertEq "first gate stages the built distfile" ["crush-0.84.0-vendor.tar.xz"] (stagedNames first)
      assertTrue "first gate names the publish tag" (not (null (grPublishTags first)))
      assertEq "the re-gate stages nothing" [] (grStaged second)
      assertEq "the re-gate names no publish tag" [] (grPublishTags second)
    other -> assertFailure ("expected two gate requests, got " <> show (length other))
  assertTrue "earlier commit preserved" =<< doesFileExist (fsRoot run </> "committed-during-release")

testStaleBothChecks :: IO ()
testStaleBothChecks = runFullStale False advanceFirstGate advanceDuringRelease (\_ r -> pure r) $ \run -> do
  assertEq "one re-gate, never a third" 2 (length (fsGates run))
  assertEq
    "stale before publishing, stale again after"
    [ "gate app-misc/crush",
      "gate app-misc/crush",
      "assets-commit app-misc/crush: 0.84.0",
      "assets-push",
      "release",
      "verify app-misc/crush",
      "hold app-misc/crush stale-gate"
    ]
    (fsEvents run)
  case (fsResult run, fsHolds run) of
    (ApplyHardFail _ msg half published, [req]) -> do
      assertTrue ("names the changed path: " <> T.unpack msg) ("committed-during-release" `T.isInfixOf` msg)
      assertTrue "names the published asset" ("crush-0.84.0-vendor.tar.xz" `T.isInfixOf` msg)
      assertTrue "not half-applied" (not half)
      assertTrue "assets were published" published
      assertEq "reason" HeldStaleGate (hrReason req)
      assertEq "both gates are recorded" (1, 1) (length (hrFirstRuns req), length (hrRuns req))
      assertEq "assets recorded as published" [AssetRecord "crush-0.84.0-vendor.tar.xz" True] (hrAssets req)
    (other, _) -> assertFailure ("expected a held hard fail, got " <> show other)
  assertEq "overlay paths match HEAD" "" =<< overlayStatus (fsRoot run)

testRegateFailsAfterPublish :: IO ()
testRegateFailsAfterPublish = runFullStale False (\_ _ -> pure ()) advanceDuringRelease failSecond $ \run -> do
  assertEq "two smoke runs" 2 (length (fsGates run))
  case (fsResult run, fsHolds run) of
    (ApplyHardFail _ msg _ published, [req]) -> do
      assertTrue "reports the gate failure" ("smoke gate failed" `T.isInfixOf` msg)
      assertTrue "assets were published" published
      assertEq "held as a gate failure" HeldGate (hrReason req)
      assertEq "assets recorded as published" [AssetRecord "crush-0.84.0-vendor.tar.xz" True] (hrAssets req)
      assertTrue "the published release is recorded as completed" (map rrStatus (hrReleases req) == ["completed"])
    (other, _) -> assertFailure ("expected a held hard fail, got " <> show other)
  assertEq "overlay paths match HEAD" "" =<< overlayStatus (fsRoot run)

testStaleHoldCaptureFails :: IO ()
testStaleHoldCaptureFails = runFullStale True advanceFirstGate advanceDuringRelease (\_ r -> pure r) $ \run -> do
  case fsResult run of
    ApplyHardFail _ msg half _ -> do
      assertTrue "says the work was not rolled back" ("not rolled back" `T.isInfixOf` msg)
      assertTrue "names the changed path" ("committed-during-release" `T.isInfixOf` msg)
      assertTrue "names the unit's paths" ("app-misc/crush" `T.isInfixOf` msg)
      assertTrue "not half-applied" (not half)
    other -> assertFailure ("expected a hard fail, got " <> show other)
  status <- overlayStatus (fsRoot run)
  assertTrue "overlay changes remain" ("app-misc/crush" `isInfixOf` status)

-- | The unit's DISTDIR copy lowers free space, then the unit waits for
-- provider B before its manifest run. B must be admitted: the copy has
-- finished and live free space already reflects it.
testFullPathCopyHandoff :: IO ()
testFullPathCopyHandoff = withFullPath $ \overlayRoot _ entry mkEnv -> do
  ev <- newIORef []
  let a = peKey entry
      b = mkPackageKey "dev-util" "b"
      size = fromIntegral (BS.length fullPathAssetBytes) :: Integer
      tmp = takeDirectory overlayRoot
      quiet = const (pure ())
  free <- newIORef (2 * size + 10)
  let probe = DiskSpaceProbe {dspFreeBytes = \_ -> Right <$> readIORef free, dspDeviceId = const (pure (Right 1))}
      plans = [unitPlan a ReusePath 0 0, unitPlan b ReusePath (size + 5) 0]
  admission <- assertRight "admission" =<< newDiskAdmission probe noopMetrics tmp (fullPathDistDir overlayRoot) (tmp </> "work") plans
  session <- mkAtomClosureSession Map.empty (Set.singleton b) Map.empty
  wireAtomClosureDiskWait session (diskGateWait admission)
  admittedB <- newIORef Nothing
  env0 <- mkEnv ev passGate (recordingRelease ev)
  let manifest = aeEbuildRunner env0 a
      seed paths = do
        seeded <- aeSeedDistfiles env0 a quiet paths
        written <- sum <$> mapM getFileSize paths
        modifyIORef' free (subtract written)
        pure seeded
      -- The provider wait that follows the copy and precedes the manifest run.
      waitThenManifest pkgDir name =
        withAsync (awaitAtomProvider (Just session) noopMultiHandle a b) $ \waiter -> do
          timeout 5000000 (withDiskUnit admission b quiet id (pure ())) >>= writeIORef admittedB
          recordAtomClosureTerminal (Just session) b TerminalOverlayOk
          assertEq "provider wait ended" (Right ()) =<< wait waiter
          manifest pkgDir name
      env =
        env0
          { aeDiskAdmission = Just admission,
            aeSeedDistfiles = \key status -> seedWithDiskAdmission admission key status id seed,
            aeEbuildRunner = const waitThenManifest
          }
  outcome <- withDiskUnit admission a quiet id (runFullPath env overlayRoot entry)
  assertEq "provider admitted while the unit waited" (Just (Right ())) =<< readIORef admittedB
  case outcome of
    Right o -> assertTrue "unit succeeded" (isSuccess o)
    Left err -> assertFailure ("unit was not admitted: " <> T.unpack err)

testFullPathGateFailure :: IO ()
testFullPathGateFailure = withFullPath $ \overlayRoot assetsRoot entry mkEnv -> do
  ev <- newIORef []
  let logs = takeDirectory overlayRoot </> "logs"
      gate req =
        failGate req >>= \case
          GateFailed failure -> pure (GateFailed failure {gfLogDirs = [logs], gfMessage = "expected =dev-lang/go-1.27.5, observed dev-lang/go-1.27.4", gfRuns = [GateRunRecord Nothing "fail: dependencies"]})
          passed -> pure passed
  createDirectoryIfMissing True logs
  writeFile (logs </> "runtime.log") "failure"
  env0 <- mkEnv ev gate (recordingRelease ev)
  hold <- realFixtureHold overlayRoot env0
  let capture req = do
        assertEq
          "gate failure records planned, unattempted release"
          [ReleaseRecord "crush-0.84.0" ["crush-0.84.0-vendor.tar.xz"] "unattempted" [] Nothing Nothing False]
          (hrReleases req)
        aeHold env0 req >> hold req
      env = env0 {aeHold = capture}
  outcome <- runFullPath env overlayRoot entry
  assertEq "overlay restored" "" =<< overlayStatus overlayRoot
  assertEq "held tarball captured" fullPathAssetBytes
    =<< BS.readFile (fixtureHeldEntry overlayRoot </> "distfiles/crush-0.84.0-vendor.tar.xz")
  events <- readIORef ev
  assertEq "gate then hold only" ["gate app-misc/crush", "hold app-misc/crush gate"] events
  sidecars <- doesDirectoryExist (assetsRoot </> "app-misc")
  assertTrue "no sidecar" (not sidecars)
  case outcome of
    ApplyHardFail _ msg _ published -> do
      assertTrue "smoke gate failed" ("smoke gate failed" `T.isInfixOf` msg)
      assertTrue "nothing published" (not published)
    other -> assertFailure ("expected a hard fail, got " <> show other)

testFullPathManifestFailure :: Bool -> IO ()
testFullPathManifestFailure mismatch = withFullPath $ \overlayRoot assetsRoot entry mkEnv -> do
  ev <- newIORef []
  env0 <- mkEnv ev passGate (recordingRelease ev)
  let manifest pkgDir _
        | mismatch = do
            TIO.writeFile (pkgDir </> "Manifest") "DIST crush-0.84.0-vendor.tar.xz 1 SHA512 bad\n"
            pure (Right ())
        | otherwise = pure (Left "injected Manifest command failure")
  outcome <- runFullPath env0 {aeEbuildRunner = const manifest} overlayRoot entry
  case outcome of
    ApplyHardFail _ msg _ False
      | mismatch -> do
          assertTrue "local Manifest mismatch" ("Manifest SHA512 does not match local distfile" `T.isInfixOf` msg)
          assertTrue "names the distfile" ("crush-0.84.0-vendor.tar.xz" `T.isInfixOf` msg)
      | otherwise -> assertTrue "Manifest command failure" ("injected Manifest command failure" `T.isInfixOf` msg)
    other -> assertFailure ("expected local integrity failure, got " <> show other)
  assertEq "no gate, publication, or overlay commit" [] =<< readIORef ev
  assertEq "no sidecars" [] =<< listDirectory assetsRoot

fixtureHeldRoot :: FilePath -> FilePath
fixtureHeldRoot overlayRoot = takeDirectory overlayRoot </> "held"

fixtureHeldEntry :: FilePath -> FilePath
fixtureHeldEntry overlayRoot = fixtureHeldRoot overlayRoot </> "fixture/app-misc/crush-0.84.0"

realFixtureHold :: FilePath -> ApplyEnv -> IO (HoldRequest -> IO (Either Text FilePath))
realFixtureHold overlayRoot env = do
  let git args = callProcess "git" (["-C", overlayRoot, "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false"] <> args)
  git ["init", "-q"]
  git ["add", "."]
  git ["commit", "-qm", "seed"]
  pure (mkHold productionCommandRunner (aeTreeLock env) overlayRoot (fixtureHeldRoot overlayRoot) "fixture")

overlayStatus :: FilePath -> IO String
overlayStatus root = readProcess "git" ["-C", root, "status", "--porcelain"] ""

testAssetsPushHold :: Bool -> IO ()
testAssetsPushHold breakCapture = withFullPath $ \overlayRoot _ entry mkEnv -> do
  ev <- newIORef []
  env0 <- mkEnv ev passGate (recordingRelease ev)
  hold <- realFixtureHold overlayRoot env0
  let push _ = note ev "assets-push failed" >> pure (Left "rejected")
      release = ReleaseRecord "crush-0.84.0" ["crush-0.84.0-vendor.tar.xz"] "failed" ["sidecars", "commit", "commit-head"] (Just "push") Nothing True
      capture req = do
        assertEq "publication hold" HeldPublish (hrReason req)
        assertEq
          "assets commit observed before push failed"
          [release]
          (hrReleases req)
        aeHold env0 req >> hold req
      env = env0 {aeGitOps = (aeGitOps env0) {goPush = push}, aeHold = capture}
  when breakCapture $ writeFile (fixtureHeldRoot overlayRoot) "blocked"
  outcome <- runFullPath env overlayRoot entry
  assertEq "stops after assets push failure" ["gate app-misc/crush", "assets-commit app-misc/crush: 0.84.0", "assets-push failed", "hold app-misc/crush publish"] =<< readIORef ev
  status <- overlayStatus overlayRoot
  case outcome of
    ApplyHardFail _ msg False False
      | breakCapture -> do
          assertTrue "capture error names changed path" ("app-misc/crush/Manifest" `T.isInfixOf` msg)
          assertTrue "capture error says changes remain" ("not rolled back" `T.isInfixOf` msg)
          assertTrue "overlay changes remain" ("app-misc/crush/Manifest" `isInfixOf` status)
      | otherwise -> do
          assertEq "overlay restored" "" status
          assertTrue "names held entry" ("held in" `T.isInfixOf` msg)
          metadata <- decode <$> LBS.readFile (fixtureHeldEntry overlayRoot </> "held.json")
          case metadata of
            Just (Object fields) -> do
              assertEq "metadata version" (Just (Number 7)) (KM.lookup "version" fields)
              assertEq "on-disk reason" (Just (String "publish")) (KM.lookup "reason" fields)
              assertEq "release stages persisted" (Just (toJSON [release])) (KM.lookup "releases" fields)
            other -> assertFailure ("expected held metadata, got " <> show other)
    other -> assertFailure ("expected assets push failure, got " <> show other)

-- | The hold of a unit whose release could not be published.
testReleaseFailureRecords :: IO ()
testReleaseFailureRecords =
  forM_
    [ (ReleaseTagRejected "injected", "create", Nothing, False),
      (ReleaseCreateFailed "injected", "create", Nothing, True),
      upload (ReleaseDeleted TagDeleted) False,
      upload (ReleaseDeleted TagKept) False,
      upload tagLeft True,
      upload releaseLeft True
    ]
    $ \(failure, stage, cleanup, uncertain) -> withFullPath $ \overlayRoot _ entry mkEnv -> do
      ev <- newIORef []
      held <- newIORef []
      env <- mkEnv ev passGate (recordingRelease ev) {roCreateReleaseWithAssets = \_ _ -> pure (Left failure)}
      outcome <- runFullPath env {aeHold = \req -> modifyIORef' held (<> [req]) >> pure (Right "/held/crush")} overlayRoot entry
      case outcome of
        ApplyHardFail _ msg _ _ -> do
          assertTrue "names the stage" (("crush-0.84.0 (" <> stage <> "): injected") `T.isInfixOf` msg)
          assertEq
            ("names what may be left: " <> T.unpack msg)
            [part | (part, True) <- [("the release may still exist", cleanup == Just releaseLeft), ("the tag may still exist", cleanup == Just tagLeft)]]
            [part | part <- ["the release may still exist", "the tag may still exist"], (part <> ", because deleting it failed: HTTP 502") `T.isInfixOf` msg]
        other -> assertFailure ("expected a hard fail, got " <> show other)
      requests <- readIORef held
      let before = takeWhile (/= stage) ["sidecars", "commit", "commit-head", "push", "create", "upload"]
      assertEq
        (show failure)
        [(HeldPublish, [ReleaseRecord "crush-0.84.0" ["crush-0.84.0-vendor.tar.xz"] "failed" before (Just stage) cleanup uncertain])]
        [(hrReason req, hrReleases req) | req <- requests]
  where
    upload cleanup = (ReleaseUploadFailed "injected" cleanup,"upload",Just cleanup,)
    tagLeft = ReleaseDeleted (TagUnconfirmed "HTTP 502")
    releaseLeft = ReleaseCleanupUnconfirmed "HTTP 502"

-- | The crush full-path unit with a real assets repository and remote.
data AssetsFixture = AssetsFixture
  { -- | One @update@ run; a failed unit is held, which restores the overlay.
    afRun :: IO ApplyOutcome,
    afHub :: Hub,
    -- | Git in the assets repository.
    afGit :: [String] -> IO Text,
    afRoot :: FilePath,
    afOverlay :: FilePath,
    afEvents :: Events
  }

withAssetsRepo :: [Fault] -> (AssetsFixture -> IO a) -> IO a
withAssetsRepo faults k = withFullPath $ \overlayRoot assetsRoot entry mkEnv -> do
  let remote = takeDirectory assetsRoot </> "assets.git"
      git args = T.strip . T.pack <$> readProcess "git" (["-C", assetsRoot] <> args) ""
  writeFile (assetsRoot </> "README") "assets\n"
  withSignedRepo assetsRoot $ \assetsOps -> do
    callProcess "git" ["init", "-q", "--bare", "-b", "main", remote]
    _ <- git ["remote", "add", "origin", remote]
    _ <- git ["push", "-qu", "origin", "main"]
    ev <- newIORef []
    hub <- newHub faults
    client <- hubClient hub
    latch <- newGitHubLatch
    env0 <- mkEnv ev passGate (productionReleaseOpsWithLatch (httpLbsEither client) latch "tok")
    hold <- realFixtureHold overlayRoot env0
    let overlayOps = aeGitOps env0
        opsOf dir = if dir == assetsRoot then assetsOps else overlayOps
        ops =
          overlayOps
            { goPathsDirty = \dir -> goPathsDirty (opsOf dir) dir,
              goAddAndCommit = \dir -> goAddAndCommit (opsOf dir) dir,
              goPush = \dir -> goPush (opsOf dir) dir,
              goLastCommit = \dir -> goLastCommit (opsOf dir) dir
            }
    k
      AssetsFixture
        { afRun = runFullPath env0 {aeGitOps = ops, aeHold = \req -> aeHold env0 req >> hold req} overlayRoot entry,
          afHub = hub,
          afGit = git,
          afRoot = assetsRoot,
          afOverlay = overlayRoot,
          afEvents = ev
        }

-- | Commit and push a file in the assets repository.
commitAsset :: AssetsFixture -> FilePath -> Text -> IO Text
commitAsset fx path body = do
  createDirectoryIfMissing True (takeDirectory (afRoot fx </> path))
  TIO.writeFile (afRoot fx </> path) body
  _ <- afGit fx ["add", path]
  _ <- afGit fx ["commit", "-qm", path]
  _ <- afGit fx ["push", "-q"]
  afGit fx ["rev-parse", "HEAD"]

crushSidecar :: FilePath
crushSidecar = "app-misc/crush/crush-0.84.0-vendor.tar.xz.sha256"

testRepublish :: IO ()
testRepublish = withAssetsRepo (replicate 2 (fault "POST" "/assets" (refusedWith 502))) $ \fx -> do
  first <- afRun fx
  case first of
    ApplyHardFail _ msg False False -> do
      assertTrue "names the stage" ("crush-0.84.0 (upload)" `T.isInfixOf` msg)
      assertTrue "names both uploads" ("the first upload failed too" `T.isInfixOf` msg)
    other -> assertFailure ("expected a failed upload, got " <> show other)
  assertEq "overlay restored" "" =<< overlayStatus (afOverlay fx)
  assertEq "nothing left on GitHub" (0, mempty) =<< ((,) . length <$> readIORef (hubReleases (afHub fx)) <*> readIORef (hubTags (afHub fx)))
  checksums <- afGit fx ["rev-parse", "HEAD"]
  assertEq "checksums committed" "app-misc/crush: 0.84.0" =<< afGit fx ["log", "-1", "--format=%s"]
  assertEq "and pushed" checksums =<< afGit fx ["rev-parse", "origin/main"]
  other <- commitAsset fx "dev-db/dolt/dolt-2.9.1-vendor.tar.xz.sha256" "x\n"

  writeIORef (afEvents fx) []
  second <- afRun fx
  assertTrue ("published: " <> show second) (isSuccess second)
  assertEq "no assets commit" other =<< afGit fx ["rev-parse", "HEAD"]
  assertEq "assets clean" "" =<< afGit fx ["status", "--porcelain"]
  assertEq "released on the commit of the first run" (Map.singleton "crush-0.84.0" ("commit", checksums)) =<< readIORef (hubTags (afHub fx))
  assertEq
    "gate, verification and overlay commit"
    ["gate app-misc/crush", "verify app-misc/crush", "commit app-misc/crush: 0.84.0", "push"]
    =<< readIORef (afEvents fx)

testChangedSidecars :: IO ()
testChangedSidecars = withAssetsRepo [] $ \fx -> do
  old <- commitAsset fx crushSidecar "checksum of another tarball\n"
  outcome <- afRun fx
  assertTrue ("published: " <> show outcome) (isSuccess outcome)
  assertEq "one new commit" old =<< afGit fx ["rev-parse", "HEAD~1"]
  assertEq "of the checksums" "app-misc/crush: 0.84.0" =<< afGit fx ["log", "-1", "--format=%s"]
  new <- afGit fx ["rev-parse", "HEAD"]
  assertEq "released on it" (Map.singleton "crush-0.84.0" ("commit", new)) =<< readIORef (hubTags (afHub fx))

testWrongLeftoverTag :: IO ()
testWrongLeftoverTag = withAssetsRepo [] $ \fx -> do
  old <- afGit fx ["rev-parse", "HEAD"]
  modifyIORef' (hubTags (afHub fx)) (Map.insert "crush-0.84.0" ("commit", old))
  outcome <- afRun fx
  checksums <- afGit fx ["rev-parse", "HEAD"]
  case outcome of
    ApplyHardFail _ msg False False ->
      forM_ ["crush-0.84.0 (create)", old, checksums, "delete the tag"] $ \part ->
        assertTrue ("names " <> T.unpack part) (part `T.isInfixOf` msg)
    other -> assertFailure ("expected a rejected tag, got " <> show other)
  assertEq "no release" 0 . length =<< readIORef (hubReleases (afHub fx))
  assertEq "tag unchanged" (Map.singleton "crush-0.84.0" ("commit", old)) =<< readIORef (hubTags (afHub fx))
  assertEq "no overlay commit" ["gate app-misc/crush", "hold app-misc/crush publish"] =<< readIORef (afEvents fx)

testSidecarFailure :: IO ()
testSidecarFailure = withFullPath $ \overlayRoot assetsRoot entry mkEnv -> do
  ev <- newIORef []
  writeFile (assetsRoot </> "app-misc") "blocks sidecar directory creation"
  env <- mkEnv ev passGate (recordingRelease ev)
  outcome <- runFullPath env overlayRoot entry
  case outcome of
    ApplyHardFail _ msg False False -> assertTrue "names sidecar stage" ("crush-0.84.0 (sidecars)" `T.isInfixOf` msg)
    other -> assertFailure ("expected sidecar failure, got " <> show other)
  assertEq "gate then hold only" ["gate app-misc/crush", "hold app-misc/crush publish"] =<< readIORef ev

testReuseGateFailureHeld :: IO ()
testReuseGateFailureHeld = withFullPath $ \overlayRoot _ entry mkEnv -> do
  ev <- newIORef []
  held <- newIORef ([] :: [HoldRequest])
  env0 <- mkEnv ev (\req -> assertEq "reuse has no publish tags" [] (grPublishTags req) >> failGate req) (reuseRelease fullPathAssetBytes)
  let env = env0 {aeHold = \req -> modifyIORef' held (++ [req]) >> pure (Right "/held/crush")}
  outcome <- runFullPath env overlayRoot entry
  events <- readIORef ev
  assertTrue "no commit at all" (not (any ("commit" `T.isInfixOf`) events))
  reqs <- readIORef held
  case (outcome, reqs) of
    (ApplyHardFail _ _ half published, [req]) -> do
      assertTrue "assets were already published" published
      assertTrue "not half-applied" (not half)
      assertEq "reason" HeldGate (hrReason req)
      assertEq "reuse path" (Just "reuse") (hrPath req)
      assertTrue "assets recorded as published" (not (null (hrAssets req)) && all arPublished (hrAssets req))
      assertEq "nothing staged" [] (hrDistfiles req)
    other -> assertFailure ("unexpected " <> show (fst other))

testVerifyFailureHeld :: IO ()
testVerifyFailureHeld = withFullPath $ \overlayRoot _ entry mkEnv -> do
  ev <- newIORef []
  held <- newIORef ([] :: [HoldRequest])
  env0 <- mkEnv ev passGate (recordingRelease ev)
  let env =
        env0
          { aePublish = (aePublish env0) {pcVerify = \_ _ _ _ _ -> pure (Left ("https://github.com/o/a/releases/download/crush-0.84.0/crush-0.84.0-vendor.tar.xz", "SHA512 mismatch"))},
            aeHold = \req -> modifyIORef' held (++ [req]) >> pure (Right "/held/crush")
          }
  outcome <- runFullPath env overlayRoot entry
  events <- readIORef ev
  assertTrue "no overlay commit" (not (any ("commit app-misc" `T.isPrefixOf`) events))
  reqs <- readIORef held
  case (outcome, reqs) of
    (ApplyHardFail _ msg _ published, [req]) -> do
      assertTrue "names the URL" ("crush-0.84.0-vendor.tar.xz" `T.isInfixOf` msg)
      assertTrue "names the mismatch" ("SHA512 mismatch" `T.isInfixOf` msg)
      assertTrue "assets were published" published
      assertEq "held as verify" HeldVerify (hrReason req)
      assertTrue "assets recorded as published" (not (null (hrAssets req)) && all arPublished (hrAssets req))
    other -> assertFailure ("unexpected " <> show (fst other))

------------------------------------------------------------------------
-- Verification

assetDist :: BS.ByteString -> ManifestDist
assetDist b =
  ManifestDist
    { mdSize = fromIntegral (BS.length b),
      mdHashes = [("SHA512", digestSHA512 (hashBytes b))]
    }

testVerifyMatch :: IO ()
testVerifyMatch = do
  let body = "the published tarball"
  got <- verifyPublishedAsset (\_ -> pure (Right (fakeResponse 200 (LBS.fromStrict body)))) "https://github.com/o/a/releases/download/t/x.tar.xz" (assetDist body)
  assertEq "match" (Right ()) got

testVerify404 :: IO ()
testVerify404 = do
  err <- assertLeft "404" =<< verifyPublishedAsset (\_ -> pure (Right (fakeResponse 404 ""))) "https://github.com/o/a/releases/download/t/x.tar.xz" (assetDist "x")
  assertTrue "names the status" ("404" `T.isInfixOf` err)

testVerifyMismatch :: IO ()
testVerifyMismatch = do
  let expected = assetDist "the published tarball"
  err <- assertLeft "mismatch" =<< verifyPublishedAsset (\_ -> pure (Right (fakeResponse 200 "the published tarbalL"))) "https://github.com/o/a/releases/download/t/x.tar.xz" expected
  assertTrue "names the hash" ("SHA512" `T.isInfixOf` err)
  errSize <- assertLeft "size" =<< verifyPublishedAsset (\_ -> pure (Right (fakeResponse 200 "short"))) "https://github.com/o/a/releases/download/t/x.tar.xz" expected
  assertTrue "names the size" ("size" `T.isInfixOf` errSize)

testVerifyUnitUrl :: IO ()
testVerifyUnitUrl =
  withSystemTempDirectory "om-verify-unit" $ \root -> do
    let body = "tarball bytes" :: BS.ByteString
        prefix = assetsDownloadPrefix "o" "mndz-overlay-assets"
        url = prefix <> "hk-2.13.0/hk-2.13.0-crates.tar.xz"
        dist = assetDist body
    createDirectoryIfMissing True (root </> "dev-util" </> "hk")
    createDirectoryIfMissing True (root </> "metadata" </> "md5-cache" </> "dev-util")
    TIO.writeFile
      (root </> "dev-util" </> "hk" </> "Manifest")
      ( "DIST hk-2.13.0-crates.tar.xz "
          <> T.pack (show (mdSize dist))
          <> T.concat [" " <> n <> " " <> v | (n, v) <- mdHashes dist]
          <> "\n"
      )
    TIO.writeFile
      (root </> "metadata" </> "md5-cache" </> "dev-util" </> "hk-2.13.0")
      ("EAPI=8\nSRC_URI=https://github.com/jdx/hk/archive/v2.13.0.tar.gz -> hk-2.13.0.tar.gz " <> url <> "\n")
    seen <- newIORef []
    let verifyOne u d = modifyIORef' seen (++ [(u, d)]) >> pure (Right ())
    assertRight "verified" =<< verifyUnitAssets verifyOne prefix root (mkPackageKey "dev-util" "hk") "2.13.0" ["hk-2.13.0-crates.tar.xz"]
    calls <- readIORef seen
    assertEq "exact URL and Manifest entry" [(url, dist)] calls
    assertEq "Manifest parse" (Just dist) . flip parseManifestDist "hk-2.13.0-crates.tar.xz" =<< TIO.readFile (root </> "dev-util" </> "hk" </> "Manifest")
    (failedUrl, why) <- assertLeft "unnamed asset" =<< verifyUnitAssets verifyOne prefix root (mkPackageKey "dev-util" "hk") "2.13.0" ["hk-2.13.0-crate.tar.xz"]
    assertEq "names the asset" "hk-2.13.0-crate.tar.xz" failedUrl
    assertTrue "says not named" ("does not name" `T.isInfixOf` why)

testReuseSkipsVerify :: IO ()
testReuseSkipsVerify = withFullPath $ \overlayRoot _ entry mkEnv -> do
  ev <- newIORef []
  let reuse = reuseRelease fullPathAssetBytes
      ops = reuse {roDownloadAsset = \url dest -> note ev url >> roDownloadAsset reuse url dest}
  env <- mkEnv ev passGate ops
  outcome <- runFullPath env overlayRoot entry
  assertTrue "reuse succeeds" (isSuccess outcome)
  events <- readIORef ev
  assertEq "gate, overlay commit, push; no verification" ["https://example/vendor", "gate app-misc/crush", "commit app-misc/crush: 0.84.0", "push"] events

------------------------------------------------------------------------
-- Messages

testMessages :: IO ()
testMessages = do
  let gate = applyUnitErrorMessage (ApplyGateFailed "dev-util/hk-2.13.0: fail: build (log: /l/build.log)")
      verify = applyUnitErrorMessage (ApplyVerifyFailed "https://x/hk.tar.xz" "HTTP 404")
      push = applyUnitErrorMessage (ApplyOverlayPushFailed "rejected")
      halted = applyUnitErrorMessage (ApplyPublishingHalted "the overlay push of \"dev-util/hk: 2.13.0\" failed: rejected")
  assertTrue "gate" ("smoke gate failed" `T.isInfixOf` gate && "fail: build" `T.isInfixOf` gate && "/l/build.log" `T.isInfixOf` gate)
  assertTrue "verify" ("verification failed" `T.isInfixOf` verify && "https://x/hk.tar.xz" `T.isInfixOf` verify && "HTTP 404" `T.isInfixOf` verify)
  assertTrue "push" ("rejected" `T.isInfixOf` push && "commit is kept" `T.isInfixOf` push)
  assertTrue "halted" ("publishing halted" `T.isInfixOf` halted && "dev-util/hk: 2.13.0" `T.isInfixOf` halted)

testHeldNotHalfApplied :: IO ()
testHeldNotHalfApplied = withGitMv [deno] $ \overlayRoot entries -> do
  ev <- newIORef []
  env <- gatedEnv ev overlayRoot (overlayRoot </> "assets") (manifestWriter overlayRoot) unusedReleaseOps unusedVendorOps failGate
  outs <- concat <$> mapM (applyPackagePhase1 env overlayRoot) entries
  assertTrue "held outcome is not half-applied" (all (\case ApplyHardFail _ _ half _ -> not half; _ -> True) outs)

isSuccess :: ApplyOutcome -> Bool
isSuccess = \case
  ApplySuccess {} -> True
  _ -> False

testGitMvStatuses :: IO ()
testGitMvStatuses = withGitMv [deno] $ \overlayRoot entries -> do
  ev <- newIORef []
  statuses <- newIORef []
  env0 <- gatedEnv ev overlayRoot (overlayRoot </> "assets") (manifestWriter overlayRoot) unusedReleaseOps unusedVendorOps passGate
  let env = env0 {aeMulti = noopMultiHandle {mhStatusAt = \_ v s -> modifyIORef' statuses (++ [(v, s)])}}
  _ <- concat <$> mapM (applyPackagePhase1 env overlayRoot) entries
  labelled <- readIORef statuses
  let got = map snd labelled
  assertEq
    "status order after the Manifest"
    ["smoke testing", "committing", "pushing overlay"]
    (drop 1 (dropWhile (not . ("manifest" `T.isInfixOf`) . T.toLower) got))
  -- Fetching precedes the chosen version; every later step writes 1.1.
  assertEq "fetching names no version" [(Nothing, "fetching")] (take 1 labelled)
  assertEq "version-scoped steps name 1.1" [Just "1.1"] (nub (map fst (drop 1 labelled)))
