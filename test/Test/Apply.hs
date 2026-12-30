{-# LANGUAGE OverloadedStrings #-}

module Test.Apply (unitTests, integrationTests) where

import CLI.Jobs
  ( GrantState (..),
    ReadySnapshot (..),
    StepPriority (..),
    WaitReason (..),
    cratesSlot,
    newPackSlot,
    newReadyPool,
    newWorkBudget,
    readySnapshot,
    releaseFor,
    resumeReadyStep,
    withPackPool,
    withPackSlot,
    withReadyStep,
  )
import CLI.Parser (ColorMode (..))
import CLI.Progress
  ( ActiveJob (..),
    JobRow (..),
    MultiHandle (..),
    MultiState (..),
    ProgressConfig,
    TerminalSize (..),
    mkProgressConfig,
    noopMultiHandle,
    renderReadyMulti,
  )
import Colog (LogAction (..))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (mapConcurrently, race, withAsync)
import Control.Concurrent.MVar (MVar, newEmptyMVar, newMVar, putMVar, readMVar, tryPutMVar)
import Control.Concurrent.STM (atomically, check)
import Control.Monad (forM_, void, when)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BSC
import Data.ByteString.Lazy qualified as LBS
import Data.Foldable (for_)
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (nub, sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, listToMaybe)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Text.IO qualified as TIO
import Logging.Bootstrap
  ( mkLogHold,
  )
import Metrics.Core (Metrics (..), SpanId (..), noopMetrics)
import Network.HTTP.Client (path)
import Overlay.Version
  ( parseEbuildVersion,
  )
import Process.Owner (Owner (..))
import Process.Priority (defaultEffectivePriority)
import System.Directory (createDirectoryIfMissing, doesFileExist, removeFile)
import System.Exit (ExitCode (..), exitFailure)
import System.FilePath (takeDirectory, (</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Temp (withSystemTempDirectory)
import System.Process (callProcess)
import Test.Assert (assertEq, assertRight, assertTrue)
import Test.HttpFake (fakeResponse)
import Test.Support (fullyReleased, grokBotFeed, mkTestApplyEnv, onlyKeywords, plentyOfSpace, renameTo, reusedReleases, unusedReleaseOps, unusedVendorOps, writeMatchingCachesForPackage)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.Apply
  ( ApplyEnv (..),
    HoldRequest (..),
    MutateEnsure (..),
    OutcomeCounts (..),
    PackagePlanResult (..),
    applyOverlay,
    applyOverlayFromPlan,
    failureReason,
    foldExitHardFail,
    outcomeCounts,
  )
import Update.Apply.TestSupport
  ( applyPackagePhase1,
    contentFixNeeded,
    fullPathMaterializeSteps,
    goPublishAndOverlay,
    markSuccessLinesReused,
    materializePlan,
    materializeStepTotalUpper,
    renderPVNoRev,
    reusePathMaterializeSteps,
    reviseMaterializeStepTotal,
    signedOverlayCommit,
  )
import Update.Assets.Hash (FileDigests (..), digestSHA512, hashBytes)
import Update.Assets.Layout (vendorTarballName)
import Update.Assets.Release
  ( ReleaseAsset (..),
    ReleaseFailure (..),
    ReleaseInfo (..),
    ReleaseOps (..),
  )
import Update.Check (PackageEntry (..))
import Update.Deps.Plan (DepsPlanOps (..))
import Update.DiskSpace (DiskSpaceProbe (..), MaterializeClass (..), newDiskAdmission, unitPlan)
import Update.EbuildEdit
  ( ebuildFileNameWithRev,
    ebuildHasDevLangGoBdepend,
    ebuildNeedsContentFix,
    ensureGoBdepend,
    goBdependMatches,
  )
import Update.Gate (GateFailure (..), GateHandle (..), GateRequest (..), GateResult (..))
import Update.Git (GitOps (..))
import Update.Go.Lanes
  ( PlannedEbuild (..),
    RuntimeLanePlan (..),
  )
import Update.Go.Plan
  ( PlanOps (..),
  )
import Update.Go.Vendor
  ( VendorOps (..),
    VendorProgress (..),
    buildVendorTarball,
    noopVendorProgress,
  )
import Update.Held (HeldReason (..))
import Update.OverlayWaves (imageProviderPaths, overlayProviderCascadeMessage)
import Update.Process
  ( ProcessRequest (..),
    ProcessResult (..),
    plainTeardown,
  )
import Update.Process.Docker
  ( MaterializeDockerCfg (..),
    defaultMaterializeImage,
  )
import Update.Types (ApplyOutcome (..), PackageKey (..), SuccessLine (..), UpdateSource (..), fetched, mkPackageKey)
import Update.UpstreamFile (UpstreamFile (..))

-- | Single-concern helpers (pure apply math / vendor event order).
testApplyPressure :: IO ()
testApplyPressure = do
  spans <- newIORef (0 :: Int)
  let metrics = noopMetrics {mEnabled = True, mSpanStart = \_ _ -> atomicModifyIORef' spans (\n -> (n + 1, SpanId 0))}
  pool <- newReadyPool metrics 2
  slot <- newPackSlot
  start <- newEmptyMVar
  disk <- newEmptyMVar
  finish <- newEmptyMVar
  let step k = withReadyStep pool (Just k) OrdinaryStep
      observe predicate = atomically $ do
        view <- readySnapshot pool
        check (predicate (packageGrants view))
        pure view
      hold = readMVar finish
      packs = ["pack-" <> T.pack (show i) | i <- [1 .. 10 :: Int]]
      smokes = ["smoke-a", "smoke-b"]
      pack k = step k (withPackSlot (if k == "pack-1" then cratesSlot slot else slot) hold)
      row k = JobActive (if k `elem` packs then ActiveJob 9 2 "compressing tarball" else ActiveJob 0 0 "smoke testing")
      jobs = Map.fromList [(k, row k) | k <- packs <> smokes <> ["disk", "a", "b"]]
      panel = MultiState "Updating packages" 15 0 jobs Map.empty Map.empty Nothing Nothing
      render h view state = T.pack (renderReadyMulti ColorOff (Just (TerminalSize h 120)) 0 id (Just view) state)
      block key = step key (readMVar start)
      exercise = withPackPool slot pool $
        withAsync (step "disk" (releaseFor pool DiskSpace >> readMVar disk >> resumeReadyStep pool >> hold)) $ \_ -> do
          void (observe ((== Just (Released DiskSpace)) . Map.lookup "disk"))
          withAsync (mapConcurrently block ["first", "second"]) $ \_ -> do
            void (observe ((== 2) . length . filter (== Executing) . Map.elems))
            withAsync (mapConcurrently (`step` hold) smokes) $ \_ -> do
              void (observe ((== 5) . Map.size))
              withAsync (mapConcurrently pack packs) $ \_ -> do
                void (observe ((== 15) . Map.size))
                putMVar start ()
                void (observe (\m -> all (\k -> Map.lookup k m == Just Executing) smokes))
                putMVar disk ()
                withAsync (mapConcurrently (`step` hold) ["a", "b"]) $ \_ -> do
                  view <- observe (\m -> Map.size m == 15 && Map.lookup "disk" m == Just AwaitExecution)
                  let frame = render 24 view panel
                      folded = render 3 view panel
                      failed = render 24 view panel {msJobs = Map.insert "extra" (JobFailed "full diagnostic") jobs}
                  assertEq "two smoke jobs and thirteen execution waits" (2, 13, 0, 0, 13) (T.count "RUNNING" frame, T.count "WAITING" frame, T.count "waiting to compress tarball" frame, T.count "waiting to pack crates" frame, T.count "waiting for an execution slot" frame)
                  assertTrue "smoke leaves pack idle" ("Updating packages 0/15 [----------] | 2/2 jobs | 0/1 pack" `T.isInfixOf` frame)
                  assertTrue "folded work retains utilization" ("2/2 jobs | 0/1 pack" `T.isInfixOf` folded && "Hidden" `T.isInfixOf` folded)
                  assertTrue "outcomes carry usage and detail" ("1 failed | 2/2 jobs | 0/1 pack" `T.isInfixOf` failed && "full diagnostic" `T.isInfixOf` failed)
                  assertEq "one row budget" 1 (length (T.lines (render 1 view panel)))
                  putMVar finish ()
                  void (observe Map.null)
  assertEq "pressure drains" (Right ()) =<< race (threadDelay 5000000) exercise
  forM_ [("pack-1", AwaitCrates, "waiting to pack crates"), ("pack-2", AwaitPack, "waiting to compress tarball")] $ \(key, reason, label) -> do
    let view = ReadySnapshot 2 2 1 (Map.fromList [("pack-3", Packing), (key, reason)]) []
        small = panel {msJobs = Map.filterWithKey (\k _ -> k == key || k == "pack-3") jobs, msTotal = 2}
        frame = render 10 view small
    assertTrue "one running and one waiting" (T.count "RUNNING" frame == 1 && T.count "WAITING" frame == 1 && T.count "2/9" frame == 1 && label `T.isInfixOf` frame)
    assertTrue "retained jobs under folding" (all (T.isInfixOf "2/2 jobs | 1/1 pack") [frame, render 2 view small])
  assertEq "18 execution and ten pack spans" 28 =<< readIORef spans

unitTests :: TestTree
unitTests =
  testGroup
    "Apply"
    [ testCase "Apply grant pressure" testApplyPressure,
      testCase "New Ebuild File Name" testEbuildFileName,
      testCase "Fold Exit Hard Fail" testFoldExitHardFail,
      testCase "Failure reason and outcome counts" testFailureReason,
      testCase "Mark Success Lines Reused" testMarkSuccessLinesReused,
      testCase "Vendor Progress Event Order" testVendorProgressEventOrder,
      testCase "Materialize Step Budget" testMaterializeStepBudget,
      testCase "Bdepend Mismatch Needs Fix" testBdependMismatchNeedsFix,
      testCase "Bdepend Missing Needs Fix" testBdependMissingNeedsFix
    ]

-- | Multi-module apply/plan/commit spine with ApplyEnv / PlanOps / temp overlays.
integrationTests :: TestTree
integrationTests =
  testGroup
    "Apply"
    [ testCase "Content Fix Manifest" testContentFixManifest,
      testCase "Reuse Vs Full Publish" testReuseVsFullPublish,
      testCase "Git Mv Commits On Success" testGitMvCommitsOnSuccess,
      testCase "Grok Bot GitMv Commit Rewrite" testGrokBotGitMvCommitRewrite,
      testCase "Warden GitMv Preserves Body" testWardenGitMvPreservesBody,
      testCase "Kiro CLI GitMv" testKiroCliGitMv,
      testCase "Kiro IDE GitMv" testKiroIdeGitMv,
      testCase "Claude Desktop GitMv" testClaudeDesktopGitMv,
      testCase "Go Multi Pv Sequential Commits" testGoMultiPvSequentialCommits,
      testCase "Go Multi Pv Stop On Hard Fail" testGoMultiPvStopOnHardFail,
      testCase "Full Path Apply Progress Sequence" testFullPathApplyProgressSequence,
      testCase "Reuse Path Apply Progress Sequence" testReusePathApplyProgressSequence,
      testCase "Overlay Commit Lock" testOverlayCommitLock,
      testCase "Apply Overlay Jobs1 Soft Hard Mix" testApplyOverlayJobs1SoftHardMix,
      testCase "queued overlay writer yields the only package slot" testQueuedWriter,
      testCase "one-slot disk admission starts a known provider before its consumer" testKnownProviderDiskOrder,
      testCase "disk stall behind the image fails the gate key; its image waiters still run" testImageStall,
      testCase "disk stall leaving the gate key dirty fails its image waiters" testDirtyImageStall,
      testCase "disk stall behind a delayed commit fails the gate key" testDelayedCommitStall,
      testCase "clean provider failure keeps the image counted for a disk waiter" testCleanProviderFailureKeepsImage,
      testCase "held node-gyp: Cargo, Go and Npm waiters run (one slot)" (testNodeGypCleanFailureWaitersRun 1),
      testCase "held node-gyp: Cargo, Go and Npm waiters run (several slots)" (testNodeGypCleanFailureWaitersRun 4),
      testCase "held qlot: the SBCL waiter runs" testQlotCleanFailureSbclWaiterRuns,
      testCase "dirty node-gyp fails its waiters with their own message" testNodeGypDirtyFailureBlocksWaiters,
      testCase "node-gyp bootstrap image failure settles clean" testNodeGypBootstrapFailureSettlesClean,
      testCase "node-gyp that could not start settles through the clean check" testMissingNodeGypSettles,
      testCase "bun-bin's gate precedes the image; its commit follows ensure" testBunGatePrecedesImage,
      testCase "failed bun-bin gate: image ensures, withheld consumers cascade" testBunGateFailureEnsuresAndCascades,
      testCase "disk waiter behind the image wakes once another unit releases space" testImageStallRelease,
      testCase "Apply Overlay Jobs Concurrent" testApplyOverlayJobsConcurrent,
      testCase "Git Mv Residual Soft Hard Dirty" testGitMvResidualSoftHardDirty,
      testCase "Atom-closure: usage commits before hk overlay write" testAtomClosureWaitUsageBeforeHk,
      testCase "Atom-closure: targeted hk refuses without applying usage" testAtomClosureRefuseNoExpand,
      testCase "Atom-closure: unversioned usage does not wait" testAtomClosureUnversionedNoWait,
      testCase "Atom-closure: provider hard-fail fails waiting hk" testAtomClosureProviderFail,
      testCase "Atom-closure: wait cycle hard-fails both" testAtomClosureWaitCycle,
      testCase "Atom-closure: bun-bin compile pin add-keeps latest" testAtomClosureBunBinAddKeepPin,
      testCase "Atom-closure: GitMv rename-away usage exact pin fails" testAtomClosureRenameAwayPin,
      testCase "Atom-closure: unreadable consumer ebuild hard-fails" testAtomClosureUnreadableConsumer,
      testCase "Atom-closure: GitMv rename-away >= succeeds" testAtomClosureRenameAwayGe
    ]

testEbuildFileName :: IO ()
testEbuildFileName = do
  assertEq
    "filename"
    "deno-bin-1.17.20.ebuild"
    (ebuildFileNameWithRev "deno-bin" (parseEbuildVersion "1.17.20"))
  assertEq
    "render strips rev for filename base"
    "0.2.99"
    (renderPVNoRev (parseEbuildVersion "0.2.99-r1"))
  assertEq
    "render remote"
    "0.2.101"
    (renderPVNoRev (parseEbuildVersion "0.2.101"))

testFoldExitHardFail :: IO ()
testFoldExitHardFail = do
  let soft =
        [ ApplySoftSkip (PackageKey "a/b") "unsupported",
          ApplySoftSkip (PackageKey "c/d") "not outdated"
        ]
      mixed =
        soft
          <> [ ApplyHardFail (PackageKey "e/f") "dirty" False False,
               ApplySuccess
                 (PackageKey "g/h")
                 [ SuccessLine
                     { slFrom = parseEbuildVersion "1.0",
                       slTo = parseEbuildVersion "1.1",
                       slLabel = Nothing,
                       slAssetsReused = Nothing
                     }
                 ]
                 ["g/h/g-h-1.1.ebuild"]
             ]
  assertEq "soft only" False (foldExitHardFail soft)
  assertEq "mixed" True (foldExitHardFail mixed)

testFailureReason :: IO ()
testFailureReason = do
  let hardFail key msg = ApplyHardFail (PackageKey key) msg False False
      codex = hardFail "dev-util/codex" "manifest failed"
      mise = hardFail "dev-util/mise" "gate failed"
      runLevel = hardFail "" "cannot unlock the signing key"
      skip = ApplySoftSkip (PackageKey "a/b") "not outdated"
      applied = ApplySuccess (PackageKey "c/d") [] []
  assertEq "no failures" Nothing (failureReason [skip, applied])
  assertEq "one package" (Just "1 package failed: dev-util/codex") (failureReason [skip, codex])
  assertEq "outcome order" (Just "2 packages failed: dev-util/mise, dev-util/codex") (failureReason [mise, applied, codex])
  assertEq "two versions, one name" (Just "1 package failed: dev-util/codex") (failureReason [codex, codex])
  assertEq "run-level alone" (Just "cannot unlock the signing key") (failureReason [runLevel])
  assertEq "run-level first" (Just "cannot unlock the signing key\n1 package failed: dev-util/codex") (failureReason [codex, runLevel])
  assertEq "counts" (OutcomeCounts 1 1 2) (outcomeCounts [skip, codex, applied, mise])
  assertEq "a run-level failure is not a package" (OutcomeCounts 0 0 0) (outcomeCounts [runLevel])

testContentFixManifest :: IO ()
testContentFixManifest =
  withSystemTempDirectory "mndz-content-fix-" $ \tmp -> do
    let pkgDir = tmp </> "app-misc" </> "crush"
        pn = "crush" :: T.Text
        pv = parseEbuildVersion "0.84.0"
        ebuildName = "crush-0.84.0.ebuild"
        ebuildBody =
          T.unlines
            [ "EAPI=8",
              "inherit go-module",
              "BDEPEND=\">=dev-lang/go-1.26.5:=\"",
              "KEYWORDS=\"~amd64\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/crush-${PV}/crush-${PV}-vendor.tar.xz\""
            ]
        plan =
          RuntimeLanePlan
            { glpLanes = [],
              glpEbuilds =
                [ PlannedEbuild
                    { pePV = pv,
                      peKeywords = ["~amd64"],
                      peLanes = [],
                      peArchitectures = Nothing
                    }
                ],
              glpUniquePVs = [pv],
              glpRuntimeAtom = "dev-lang/go",
              glpDirectTagFloors = [],
              glpFloorPolicy = Nothing,
              glpUvTags = [],
              glpUpstreamTags = Nothing,
              glpUnreadable = Just []
            }
        planOps =
          PlanOps
            { poGentooTree = "/nonexistent/gentoo-tree",
              poListVersions = \_ -> pure (Left "unused"),
              poReleases = fullyReleased,
              poFetchGoMod = \_ -> pure (FileBody "module x\ngo 1.26.5\n"),
              poWorkBudget = error "unused budget",
              poUnreadableLocalFails = True,
              poOnSkippedEbuilds = \_ -> pure (),
              poCeilingsCache = error "unused ceilings"
            }
        gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
    assetsLock <- newMVar ()
    overlayLock <- newMVar ()
    budget <- newWorkBudget 2
    ceilingsCache <- newMVar Nothing
    let planOps' =
          planOps
            { poWorkBudget = budget,
              poCeilingsCache = ceilingsCache
            }
    env <-
      mkTestApplyEnv
        gitOps
        planOps'
        (\_ _ -> pure (Right ()))
        unusedReleaseOps
        unusedVendorOps
        Nothing
        assetsLock
        overlayLock
    createDirectoryIfMissing True pkgDir
    TIO.writeFile (pkgDir </> ebuildName) ebuildBody
    -- No Manifest → needs work
    fix1 <- contentFixNeeded env "charmbracelet" "crush" "v" Nothing pkgDir pn plan
    assertEq "missing Manifest needs work" [pv] fix1
    -- Manifest without vendor DIST → needs work
    TIO.writeFile (pkgDir </> "Manifest") "DIST crush-0.84.0.tar.gz 1 SHA512 deadbeef\n"
    fix2 <- contentFixNeeded env "charmbracelet" "crush" "v" Nothing pkgDir pn plan
    assertEq "missing vendor DIST needs work" [pv] fix2
    -- Complete Manifest + good ebuild → no content fix
    TIO.writeFile
      (pkgDir </> "Manifest")
      "DIST crush-0.84.0-vendor.tar.xz 123 BLAKE2B aa SHA512 abcdef0123456789\n"
    fix3 <- contentFixNeeded env "charmbracelet" "crush" "v" Nothing pkgDir pn plan
    assertEq "complete Manifest no content fix" [] fix3
    assertEq "ebuild content ok" (Right False) (ebuildNeedsContentFix "crush" ["~amd64"] ebuildBody (Just "1.26.5"))

testMarkSuccessLinesReused :: IO ()
testMarkSuccessLinesReused = do
  let version = SuccessLine (parseEbuildVersion "0.80.0") (parseEbuildVersion "0.84.0") (Just "(dev-lang/go ~amd64)")
      removal = SuccessRemoval (parseEbuildVersion "0.80.0")
  assertEq
    "a version line names the release, a removal stays"
    [version (Just "crush-0.84.0"), removal]
    (markSuccessLinesReused "crush-0.84.0" [version Nothing, removal])

testReuseVsFullPublish :: IO ()
testReuseVsFullPublish =
  withSystemTempDirectory "mndz-reuse-pub-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "app-misc" </> "crush"
        pn = "crush" :: T.Text
        pv = parseEbuildVersion "0.84.0"
        ebuildName = "crush-0.84.0.ebuild"
        ebuildBody =
          T.unlines
            [ "EAPI=8",
              "inherit go-module",
              "BDEPEND=\">=dev-lang/go-1.26.5:=\"",
              "KEYWORDS=\"~amd64\"",
              "SRC_URI=\"https://example/a-${PV}.tar.gz\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/crush-${PV}/crush-${PV}-vendor.tar.xz\""
            ]
        tarballName = vendorTarballName pn "0.84.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey "app-misc" "crush",
              pePN = pn,
              peLocal = pv,
              pePath = pkgDir </> ebuildName
            }
        gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
    vendorCallRef <- newIORef (0 :: Int)
    createDirectoryIfMissing True pkgDir
    createDirectoryIfMissing True assetsRoot
    TIO.writeFile (pkgDir </> ebuildName) ebuildBody
    -- Seed a known asset body for download + Manifest hash match.
    let assetBytes = encodeUtf8 "vendor-tarball-bytes-for-reuse-test"
        digests0 = hashBytes assetBytes
        ebuildRunnerWrong _pkg _name = do
          -- Write Manifest with wrong SHA512 to force hard-fail path later.
          TIO.writeFile
            (pkgDir </> "Manifest")
            ( "DIST "
                <> T.pack tarballName
                <> " 1 SHA512 "
                <> ("0" <> T.replicate 127 "1")
                <> "\n"
            )
          pure (Right ())
        ebuildRunnerOk _pkg _name = do
          TIO.writeFile
            (pkgDir </> "Manifest")
            ( "DIST "
                <> T.pack tarballName
                <> " 1 SHA512 "
                <> digestSHA512 digests0
                <> "\n"
            )
          pure (Right ())
        planOps =
          PlanOps
            { poGentooTree = "/nonexistent/gentoo-tree",
              poListVersions = \_ -> pure (Left "unused"),
              poReleases = fullyReleased,
              poFetchGoMod = \_ ->
                pure (FileBody "module x\ngo 1.26.5\n"),
              poWorkBudget = error "unused budget",
              poUnreadableLocalFails = True,
              poOnSkippedEbuilds = \_ -> pure (),
              poCeilingsCache = error "unused ceilings"
            }
    budget <- newWorkBudget 2
    ceilingsCache <- newMVar Nothing
    let planOps' =
          planOps
            { poWorkBudget = budget,
              poCeilingsCache = ceilingsCache
            }
        vendorOps =
          VendorOps
            { voClone = \_ _ _ -> do
                atomicModifyIORef' vendorCallRef (\n -> (n + 1, ()))
                pure (Left "vendor should not run on reuse"),
              voHostGoVersion = pure (Right "1.26.5"),
              voGoModDownload = \_ -> pure (Left "vendor should not run on reuse"),
              voTarXz = \_ _ _ -> pure (Left "vendor should not run on reuse"),
              voFreeBytes = plentyOfSpace
            }
        -- Partially applied: locks supplied at call sites.
        mkEnv releaseOps ebuildRun =
          mkTestApplyEnv
            gitOps
            planOps'
            ebuildRun
            releaseOps
            vendorOps
            (Just assetsRoot)
        lines_ =
          [ SuccessLine
              { slFrom = parseEbuildVersion "0.80.0",
                slTo = pv,
                slLabel = Just "(dev-lang/go ~amd64)",
                slAssetsReused = Nothing
              }
          ]
        releaseFound =
          ReleaseOps
            { roGetReleaseByTag = \_ _ _ ->
                pure $
                  Right $
                    Just
                      ReleaseInfo
                        { riId = 1,
                          riTag = "crush-0.84.0",
                          riAssets =
                            [ ReleaseAsset
                                { raName = T.pack tarballName,
                                  raBrowserDownloadUrl = "https://example/vendor",
                                  raSize = Nothing
                                }
                            ]
                        },
              roDownloadAsset = \_url dest -> do
                BS.writeFile dest assetBytes
                pure (Right ()),
              roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "should not create on reuse"))
            }
        releaseMissing =
          ReleaseOps
            { roGetReleaseByTag = \_ _ _ -> pure (Right Nothing),
              roDownloadAsset = \_ _ -> pure (Left "should not download"),
              roCreateReleaseWithAssets = \_ _ -> pure (Right ())
            }
    assetsLock <- newMVar ()
    overlayLock <- newMVar ()
    -- Reuse path: no vendor calls; success with assets reused; Manifest matches.
    writeIORef vendorCallRef 0
    stepsDoneReuse <- newIORef (0 :: Int)
    envReuse <- mkEnv releaseFound ebuildRunnerOk assetsLock overlayLock
    outcomeReuse <-
      goPublishAndOverlay
        Nothing
        envReuse
        overlayRoot
        entry
        "charmbracelet"
        "crush"
        "v"
        Nothing
        (onlyKeywords ["~amd64"])
        lines_
        pv
        stepsDoneReuse
        1
    case outcomeReuse of
      ApplySuccess _ sls _ -> do
        assertTrue "reuse marks lines" (all isJust (reusedReleases sls))
        n <- readIORef vendorCallRef
        assertEq "reuse skips vendor" 0 n
      other -> do
        hPutStrLn stderr ("expected reuse success, got: " <> show other)
        exitFailure
    -- Manifest mismatch hard-fails on reuse.
    stepsDoneBad <- newIORef (0 :: Int)
    envBad <- mkEnv releaseFound ebuildRunnerWrong assetsLock overlayLock
    outcomeBad <-
      goPublishAndOverlay
        Nothing
        envBad
        overlayRoot
        entry
        "charmbracelet"
        "crush"
        "v"
        Nothing
        (onlyKeywords ["~amd64"])
        lines_
        pv
        stepsDoneBad
        1
    case outcomeBad of
      ApplyHardFail _ msg _ _ ->
        assertTrue
          "manifest mismatch message"
          ("Manifest SHA512" `T.isInfixOf` msg)
      other -> do
        hPutStrLn stderr ("expected hard fail, got: " <> show other)
        exitFailure
    -- A go.mod that cannot be fetched fails the unit with the fetch error.
    stepsDoneDown <- newIORef (0 :: Int)
    let goModDown = "HTTP 503 from https://raw.githubusercontent.com/charmbracelet/crush/v0.84.0/go.mod after 6 attempts"
        withoutGoMod env = env {aeDepsPlanOps = (aeDepsPlanOps env) {dpoFetchGoMod = \_ -> pure (FileFailed goModDown)}}
    envDown <- withoutGoMod <$> mkEnv releaseFound ebuildRunnerOk assetsLock overlayLock
    outcomeDown <-
      goPublishAndOverlay
        Nothing
        envDown
        overlayRoot
        entry
        "charmbracelet"
        "crush"
        "v"
        Nothing
        (onlyKeywords ["~amd64"])
        lines_
        pv
        stepsDoneDown
        1
    case outcomeDown of
      ApplyHardFail _ msg _ _ -> assertTrue "names the URL" (goModDown `T.isPrefixOf` msg)
      other -> do
        hPutStrLn stderr ("expected a failed go.mod fetch, got: " <> show other)
        exitFailure
    -- Not-found → full path (vendor called). Use lock for full path.
    let vendorOpsFull =
          VendorOps
            { voClone = \_ _ dest -> do
                atomicModifyIORef' vendorCallRef (\n -> (n + 1, ()))
                createDirectoryIfMissing True dest
                TIO.writeFile (dest </> "go.mod") "module x\ngo 1.26.5\n"
                pure (Right ()),
              voHostGoVersion = pure (Right "1.26.5"),
              voGoModDownload = \_ -> pure (Right ()),
              voTarXz = \_goDir _entry outPath -> do
                BS.writeFile outPath assetBytes
                pure (Right ()),
              voFreeBytes = plentyOfSpace
            }
    writeIORef vendorCallRef 0
    stepsDoneFull <- newIORef (0 :: Int)
    envFull0 <- mkEnv releaseMissing ebuildRunnerOk assetsLock overlayLock
    let envFull = envFull0 {aeVendorOps = vendorOpsFull}
    _ <-
      goPublishAndOverlay
        Nothing
        envFull
        overlayRoot
        entry
        "charmbracelet"
        "crush"
        "v"
        Nothing
        (onlyKeywords ["~amd64"])
        lines_
        pv
        stepsDoneFull
        1
    nFull <- readIORef vendorCallRef
    assertTrue "not-found uses full vendor path" (nFull > 0)

-- | GitMv success signs/commits before returning ApplySuccess (no barrier).

-- | GitMv success signs/commits before returning ApplySuccess (no barrier).
testGitMvCommitsOnSuccess :: IO ()
testGitMvCommitsOnSuccess =
  withSystemTempDirectory "mndz-gitmv-commit-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        pkgDir = overlayRoot </> "dev-util" </> "grok-build-bin"
        oldName = "grok-build-bin-0.2.99.ebuild"
        local = parseEbuildVersion "0.2.99"
        remote = parseEbuildVersion "0.2.101"
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "grok-build-bin",
              pePN = "grok-build-bin",
              peLocal = local,
              pePath = pkgDir </> oldName
            }
    commitCount <- newIORef (0 :: Int)
    commitMsgs <- newIORef ([] :: [T.Text])
    commitPaths <- newIORef ([] :: [[FilePath]])
    createDirectoryIfMissing True pkgDir
    TIO.writeFile (pkgDir </> oldName) "EAPI=8\n"
    TIO.writeFile (pkgDir </> "Manifest") "DIST x 1\n"
    writeMatchingCachesForPackage
      overlayRoot
      "dev-util"
      "grok-build-bin"
      pkgDir
    let gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_root paths msg -> do
                atomicModifyIORef' commitCount (\n -> (n + 1, ()))
                atomicModifyIORef' commitMsgs (\ms -> (msg : ms, ()))
                atomicModifyIORef' commitPaths (\ps -> (paths : ps, ()))
                assertTrue "stages paths" (not (null paths))
                pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
        ebuildRun _pkg name = do
          -- Simulate ebuild manifest creating Manifest after rename.
          TIO.writeFile (pkgDir </> "Manifest") ("DIST " <> T.pack name <> " 1\n")
          pure (Right ())
        planOps =
          PlanOps
            { poGentooTree = "/nonexistent/gentoo-tree",
              poListVersions = \_ -> pure (Left "unused"),
              poReleases = fullyReleased,
              poFetchGoMod = \_ -> pure (FileFailed "unused"),
              poWorkBudget = error "unused",
              poUnreadableLocalFails = True,
              poOnSkippedEbuilds = \_ -> pure (),
              poCeilingsCache = error "unused"
            }
    assetsLock <- newMVar ()
    overlayLock <- newMVar ()
    budget <- newWorkBudget 1
    ceilingsCache <- newMVar Nothing
    env0 <-
      mkTestApplyEnv
        gitOps
        planOps {poWorkBudget = budget, poCeilingsCache = ceilingsCache}
        ebuildRun
        unusedReleaseOps
        unusedVendorOps
        Nothing
        assetsLock
        overlayLock
    dockerReqs <- newIORef ([] :: [ProcessRequest])
    let dockerRun req = do
          atomicModifyIORef' dockerReqs (\rs -> (req : rs, ()))
          pure
            ProcessResult
              { prExitCode = ExitFailure 1,
                prStdout = "",
                prStderr = "docker should not run on GitMv"
              }
        dockerCfg =
          MaterializeDockerCfg
            { mdcImage = defaultMaterializeImage,
              mdcUser = "1000:1000",
              mdcRunId = "test-run",
              mdcJobs = 4,
              mdcOwner = Owner 1 (Just 100),
              mdcTimeDir = Nothing,
              mdcGentooTree = "/managed/gentoo",
              mdcPriority = defaultEffectivePriority,
              mdcTeardown = plainTeardown
            }
        env =
          env0
            { aeFetcher = \_ -> pure (Right (fetched remote)),
              aeMaterializeDocker = Just (dockerCfg, dockerRun)
            }
    outcomes <- applyPackagePhase1 env overlayRoot entry
    case outcomes of
      [ApplySuccess _ _ paths] -> do
        dockerCalls <- readIORef dockerReqs
        assertEq "GitMv starts no docker session" 0 (length dockerCalls)
        n <- readIORef commitCount
        assertEq "exactly one signed commit" 1 n
        msgs <- readIORef commitMsgs
        assertTrue
          "commit message format"
          ("dev-util/grok-build-bin: 0.2.101" `elem` msgs)
        assertTrue "paths recorded" (not (null paths))
        assertTrue
          "commit includes md5-cache path"
          (any (("md5-cache" `T.isInfixOf`) . T.pack) paths)
      other -> do
        hPutStrLn stderr ("expected single ApplySuccess, got: " <> show other)
        exitFailure

grokBotIuse :: T.Text
grokBotIuse = "IUSE=\"apparmor libnotify pulseaudio suid wayland\""

grokBotEbuild :: Maybe T.Text -> T.Text
grokBotEbuild mCommit =
  T.unlines $
    ["EAPI=8"]
      <> [ "GROK_BOT_COMMIT=\"" <> commit <> "\""
         | Just commit <- [mCommit]
         ]
      <> [ "SRC_URI=\"amd64? ( https://downloads.cursor.com/grokbot/stable/${GROK_BOT_COMMIT}/linux/x64/grok-bot_${PV}_amd64.deb )\"",
           grokBotIuse,
           "src_install() {",
           "\t# install /opt/grok-bot",
           "}"
         ]

-- | Bump grok-bot-bin and report whether manifest ran and the ebuild was renamed.
runGrokBotGitMv ::
  String ->
  T.Text ->
  LBS.ByteString ->
  LBS.ByteString ->
  IO (ApplyOutcome, Int, Bool, Bool, T.Text)
runGrokBotGitMv label body x64Body armBody =
  withSystemTempDirectory label $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        pkgDir = overlayRoot </> "dev-util" </> "grok-bot-bin"
        oldName = "grok-bot-bin-0.61.0.ebuild"
        newName = "grok-bot-bin-0.62.0.ebuild"
        oldPath = pkgDir </> oldName
        newPath = pkgDir </> newName
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "grok-bot-bin",
              pePN = "grok-bot-bin",
              peLocal = parseEbuildVersion "0.61.0",
              pePath = oldPath
            }
    createDirectoryIfMissing True pkgDir
    TIO.writeFile oldPath body
    TIO.writeFile (pkgDir </> "Manifest") "DIST x 1\n"
    writeMatchingCachesForPackage overlayRoot "dev-util" "grok-bot-bin" pkgDir
    manifests <- newIORef (0 :: Int)
    let gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
        ebuildRun dir name = do
          atomicModifyIORef' manifests (\n -> (n + 1, ()))
          TIO.writeFile (dir </> "Manifest") ("DIST " <> T.pack name <> " 1\n")
          pure (Right ())
        planOps =
          PlanOps
            { poGentooTree = "/nonexistent/gentoo-tree",
              poListVersions = \_ -> pure (Left "unused"),
              poReleases = fullyReleased,
              poFetchGoMod = \_ -> pure (FileFailed "unused"),
              poWorkBudget = error "unused",
              poUnreadableLocalFails = True,
              poOnSkippedEbuilds = \_ -> pure (),
              poCeilingsCache = error "unused"
            }
        http req =
          let p = path req
              feed
                | "linux-arm64" `BSC.isInfixOf` p = armBody
                | "linux-x64" `BSC.isInfixOf` p = x64Body
                | otherwise = "{}"
           in pure (Right (fakeResponse 200 feed))
    assetsLock <- newMVar ()
    overlayLock <- newMVar ()
    budget <- newWorkBudget 1
    ceilingsCache <- newMVar Nothing
    env0 <-
      mkTestApplyEnv
        gitOps
        planOps {poWorkBudget = budget, poCeilingsCache = ceilingsCache}
        ebuildRun
        unusedReleaseOps
        unusedVendorOps
        Nothing
        assetsLock
        overlayLock
    let env =
          env0
            { aeFetcher = \_ -> pure (Right (fetched (parseEbuildVersion "0.62.0"))),
              aeHttpLbs = http
            }
    outcomes <- applyPackagePhase1 env overlayRoot entry
    nMan <- readIORef manifests
    oldExists <- doesFileExist oldPath
    newExists <- doesFileExist newPath
    newBody <- if newExists then TIO.readFile newPath else pure ""
    outcome <- case outcomes of
      [one] -> pure one
      other -> do
        hPutStrLn stderr ("expected one grok-bot outcome, got: " <> show other)
        exitFailure
    pure (outcome, nMan, oldExists, newExists, newBody)

testGrokBotGitMvCommitRewrite :: IO ()
testGrokBotGitMvCommitRewrite = do
  let okX = grokBotFeed "0.62.0" "abc123" "x64" "amd64"
      okA = grokBotFeed "0.62.0" "abc123" "arm64" "arm64"
  (ok, nOk, oldOk, newOk, body) <-
    runGrokBotGitMv
      "mndz-grok-bot-ok-"
      (grokBotEbuild (Just "oldsha"))
      okX
      okA
  case ok of
    ApplySuccess {} -> pure ()
    other -> do
      hPutStrLn stderr ("expected grok-bot success, got: " <> show other)
      exitFailure
  assertEq "manifest ran" 1 nOk
  assertTrue "old ebuild renamed away" (not oldOk)
  assertTrue "new ebuild exists" newOk
  assertTrue "commit abc123" ("GROK_BOT_COMMIT=\"abc123\"" `T.isInfixOf` body)
  assertTrue "IUSE preserved" (grokBotIuse `T.isInfixOf` body)
  assertTrue "install layout preserved" ("/opt/grok-bot" `T.isInfixOf` body)
  assertTrue "old commit replaced" (not ("oldsha" `T.isInfixOf` body))
  -- amd64 is one version ahead, with the commit of that version.
  (ahead, nAhead, oldAhead, newAhead, aheadBody) <-
    runGrokBotGitMv "mndz-grok-bot-ahead-" (grokBotEbuild (Just "oldsha")) (grokBotFeed "0.63.0" "def456" "x64" "amd64") okA
  case ahead of
    ApplySuccess {} -> pure ()
    other -> do
      hPutStrLn stderr ("expected success while amd64 is ahead, got: " <> show other)
      exitFailure
  assertEq "manifest ran once" 1 nAhead
  assertTrue "renamed" (newAhead && not oldAhead)
  assertTrue "the commit of the planned version" ("GROK_BOT_COMMIT=\"abc123\"" `T.isInfixOf` aheadBody)
  -- The feed that reports the planned version has another file name.
  (aheadDrift, nAheadDrift, oldAheadDrift, newAheadDrift, _) <-
    runGrokBotGitMv "mndz-grok-bot-ahead-url-" (grokBotEbuild (Just "oldsha")) (grokBotFeed "0.63.0" "def456" "x64" "amd64") (grokBotFeed "0.62.0" "abc123" "arm64" "aarch64")
  assertHardNoRename "debUrl of the planned version" aheadDrift nAheadDrift oldAheadDrift newAheadDrift
  let mismatchX = grokBotFeed "0.63.0" "abc123" "x64" "amd64"
      mismatchA = grokBotFeed "0.63.0" "abc123" "arm64" "arm64"
  (mismatch, nMis, oldMis, newMis, _) <-
    runGrokBotGitMv
      "mndz-grok-bot-ver-"
      (grokBotEbuild (Just "oldsha"))
      mismatchX
      mismatchA
  assertHardNoRename "feed version" mismatch nMis oldMis newMis
  let badUrl = LBS.fromStrict (encodeUtf8 "{\"version\":\"0.62.0\",\"commitSha\":\"abc123\",\"debUrl\":\"https://example.invalid/grok.deb\"}")
  (drift, nDrift, oldDrift, newDrift, _) <-
    runGrokBotGitMv
      "mndz-grok-bot-url-"
      (grokBotEbuild (Just "oldsha"))
      badUrl
      badUrl
  assertHardNoRename "debUrl" drift nDrift oldDrift newDrift
  assertEq "debUrl does not run manifest" 0 nDrift
  let commitX = grokBotFeed "0.62.0" "abc123" "x64" "amd64"
      commitA = grokBotFeed "0.62.0" "def456" "arm64" "arm64"
  (split, nSplit, oldSplit, newSplit, _) <-
    runGrokBotGitMv
      "mndz-grok-bot-commit-"
      (grokBotEbuild (Just "oldsha"))
      commitX
      commitA
  assertHardNoRename "unequal commits" split nSplit oldSplit newSplit
  (missing, nMissing, oldMissing, newMissing, _) <-
    runGrokBotGitMv
      "mndz-grok-bot-assign-"
      (grokBotEbuild Nothing)
      okX
      okA
  assertHardNoRename "missing assignment" missing nMissing oldMissing newMissing
  assertEq "missing assignment skips manifest" 0 nMissing

wardenIuse :: T.Text
wardenIuse = "IUSE=\"iptables\""

wardenEbuild :: T.Text
wardenEbuild =
  T.unlines
    [ "EAPI=8",
      "KEYWORDS=\"-* ~amd64\"",
      "SRC_URI=\"https://www.witenlabs.com/api/releases/warden/artifacts/witen-warden-${PV}-linux-amd64-glibc.tar.gz\"",
      "SRC_URI+=\" https://www.witenlabs.com/api/releases/warden/artifacts/witen-warden_${PV}-1_amd64.deb\"",
      wardenIuse,
      "src_install() {",
      "\texeinto /usr/bin",
      "\tdoexe usr/bin/warden",
      "}"
    ]

-- | Bump witen-warden-bin and report manifest activity plus the renamed body.
runWardenGitMv :: String -> T.Text -> IO (ApplyOutcome, Int, Bool, Bool, T.Text)
runWardenGitMv label body =
  withSystemTempDirectory label $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        pkgDir = overlayRoot </> "net-analyzer" </> "witen-warden-bin"
        oldName = "witen-warden-bin-0.1.17.ebuild"
        newName = "witen-warden-bin-0.1.19.ebuild"
        oldPath = pkgDir </> oldName
        newPath = pkgDir </> newName
        entry =
          PackageEntry
            { peKey = mkPackageKey "net-analyzer" "witen-warden-bin",
              pePN = "witen-warden-bin",
              peLocal = parseEbuildVersion "0.1.17",
              pePath = oldPath
            }
    createDirectoryIfMissing True pkgDir
    TIO.writeFile oldPath body
    TIO.writeFile (pkgDir </> "Manifest") "DIST x 1\n"
    writeMatchingCachesForPackage overlayRoot "net-analyzer" "witen-warden-bin" pkgDir
    manifests <- newIORef (0 :: Int)
    let gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
        ebuildRun dir name = do
          atomicModifyIORef' manifests (\n -> (n + 1, ()))
          TIO.writeFile (dir </> "Manifest") ("DIST " <> T.pack name <> " 1\n")
          pure (Right ())
        planOps =
          PlanOps
            { poGentooTree = "/nonexistent/gentoo-tree",
              poListVersions = \_ -> pure (Left "unused"),
              poReleases = fullyReleased,
              poFetchGoMod = \_ -> pure (FileFailed "unused"),
              poWorkBudget = error "unused",
              poUnreadableLocalFails = True,
              poOnSkippedEbuilds = \_ -> pure (),
              poCeilingsCache = error "unused"
            }
    assetsLock <- newMVar ()
    overlayLock <- newMVar ()
    budget <- newWorkBudget 1
    ceilingsCache <- newMVar Nothing
    env0 <-
      mkTestApplyEnv
        gitOps
        planOps {poWorkBudget = budget, poCeilingsCache = ceilingsCache}
        ebuildRun
        unusedReleaseOps
        unusedVendorOps
        Nothing
        assetsLock
        overlayLock
    let env =
          env0
            { aeFetcher = \_ -> pure (Right (fetched (parseEbuildVersion "0.1.19"))),
              aeHttpLbs = \_ -> do
                hPutStrLn stderr "warden GitMv must not fetch a commit feed"
                exitFailure
            }
    outcomes <- applyPackagePhase1 env overlayRoot entry
    nMan <- readIORef manifests
    oldExists <- doesFileExist oldPath
    newExists <- doesFileExist newPath
    newBody <- if newExists then TIO.readFile newPath else pure ""
    outcome <- case outcomes of
      [one] -> pure one
      other -> do
        hPutStrLn stderr ("expected one warden outcome, got: " <> show other)
        exitFailure
    pure (outcome, nMan, oldExists, newExists, newBody)

testWardenGitMvPreservesBody :: IO ()
testWardenGitMvPreservesBody = do
  (ok, nOk, oldOk, newOk, body) <-
    runWardenGitMv "mndz-warden-gitmv-" wardenEbuild
  case ok of
    ApplySuccess {} -> pure ()
    other -> do
      hPutStrLn stderr ("expected warden success, got: " <> show other)
      exitFailure
  assertEq "manifest ran" 1 nOk
  assertTrue "old ebuild renamed away" (not oldOk)
  assertTrue "new ebuild exists" newOk
  assertTrue
    "glibc tarball template preserved"
    ("witen-warden-${PV}-linux-amd64-glibc.tar.gz" `T.isInfixOf` body)
  assertTrue
    "deb template preserved"
    ("witen-warden_${PV}-1_amd64.deb" `T.isInfixOf` body)
  assertTrue "IUSE preserved" (wardenIuse `T.isInfixOf` body)
  assertTrue "install layout preserved" ("doexe usr/bin/warden" `T.isInfixOf` body)
  assertEq "body was not rewritten" wardenEbuild body

kiroEbuild :: T.Text
kiroEbuild =
  T.unlines
    [ "EAPI=8",
      "KEYWORDS=\"-* ~amd64 ~arm64\"",
      "SRC_URI=\"",
      "\tamd64? (",
      "\t\telibc_glibc? ( https://desktop-release.q.us-east-1.amazonaws.com/${PV}/kirocli-x86_64-linux.tar.xz )",
      "\t\telibc_musl? ( https://desktop-release.q.us-east-1.amazonaws.com/${PV}/kirocli-x86_64-linux-musl.tar.xz )",
      "\t)",
      "\tarm64? (",
      "\t\telibc_glibc? ( https://desktop-release.q.us-east-1.amazonaws.com/${PV}/kirocli-aarch64-linux.tar.xz )",
      "\t\telibc_musl? ( https://desktop-release.q.us-east-1.amazonaws.com/${PV}/kirocli-aarch64-linux-musl.tar.xz )",
      "\t)",
      "\"",
      "src_install() {",
      "\texeinto /usr/bin",
      "\tdoexe bin/kiro-cli bin/kiro-cli-chat bin/kiro-cli-term",
      "}"
    ]

-- | Bump kiro-cli-bin and report manifest activity plus the renamed body.
runKiroGitMv :: String -> T.Text -> IO (ApplyOutcome, Int, Bool, Bool, T.Text)
runKiroGitMv label body =
  withSystemTempDirectory label $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        pkgDir = overlayRoot </> "dev-util" </> "kiro-cli-bin"
        oldName = "kiro-cli-bin-2.31.1.ebuild"
        newName = "kiro-cli-bin-2.32.0.ebuild"
        oldPath = pkgDir </> oldName
        newPath = pkgDir </> newName
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "kiro-cli-bin",
              pePN = "kiro-cli-bin",
              peLocal = parseEbuildVersion "2.31.1",
              pePath = oldPath
            }
    createDirectoryIfMissing True pkgDir
    TIO.writeFile oldPath body
    TIO.writeFile (pkgDir </> "Manifest") "DIST x 1\n"
    writeMatchingCachesForPackage overlayRoot "dev-util" "kiro-cli-bin" pkgDir
    manifests <- newIORef (0 :: Int)
    let gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
        ebuildRun dir name = do
          atomicModifyIORef' manifests (\n -> (n + 1, ()))
          TIO.writeFile (dir </> "Manifest") ("DIST " <> T.pack name <> " 1\n")
          pure (Right ())
        planOps =
          PlanOps
            { poGentooTree = "/nonexistent/gentoo-tree",
              poListVersions = \_ -> pure (Left "unused"),
              poReleases = fullyReleased,
              poFetchGoMod = \_ -> pure (FileFailed "unused"),
              poWorkBudget = error "unused",
              poUnreadableLocalFails = True,
              poOnSkippedEbuilds = \_ -> pure (),
              poCeilingsCache = error "unused"
            }
    assetsLock <- newMVar ()
    overlayLock <- newMVar ()
    budget <- newWorkBudget 1
    ceilingsCache <- newMVar Nothing
    env0 <-
      mkTestApplyEnv
        gitOps
        planOps {poWorkBudget = budget, poCeilingsCache = ceilingsCache}
        ebuildRun
        unusedReleaseOps
        unusedVendorOps
        Nothing
        assetsLock
        overlayLock
    let env =
          env0
            { aeFetcher = \_ -> pure (Right (fetched (parseEbuildVersion "2.32.0"))),
              aeHttpLbs = \_ -> do
                hPutStrLn stderr "kiro GitMv must not fetch the grok-bot commit feed"
                exitFailure
            }
    outcomes <- applyPackagePhase1 env overlayRoot entry
    nMan <- readIORef manifests
    oldExists <- doesFileExist oldPath
    newExists <- doesFileExist newPath
    newBody <- if newExists then TIO.readFile newPath else pure ""
    outcome <- case outcomes of
      [one] -> pure one
      other -> do
        hPutStrLn stderr ("expected one kiro outcome, got: " <> show other)
        exitFailure
    pure (outcome, nMan, oldExists, newExists, newBody)

testKiroCliGitMv :: IO ()
testKiroCliGitMv = do
  (ok, nOk, oldOk, newOk, body) <-
    runKiroGitMv "mndz-kiro-gitmv-" kiroEbuild
  case ok of
    ApplySuccess {} -> pure ()
    other -> do
      hPutStrLn stderr ("expected kiro success, got: " <> show other)
      exitFailure
  assertEq "manifest ran" 1 nOk
  assertTrue "old ebuild renamed away" (not oldOk)
  assertTrue "new ebuild is kiro-cli-bin-2.32.0.ebuild" newOk
  assertTrue
    "gnu amd64 archive preserved"
    ("kirocli-x86_64-linux.tar.xz" `T.isInfixOf` body)
  assertTrue
    "gnu arm64 archive preserved"
    ("kirocli-aarch64-linux.tar.xz" `T.isInfixOf` body)
  assertTrue
    "musl amd64 archive preserved"
    ("kirocli-x86_64-linux-musl.tar.xz" `T.isInfixOf` body)
  assertTrue
    "musl arm64 archive preserved"
    ("kirocli-aarch64-linux-musl.tar.xz" `T.isInfixOf` body)
  assertTrue
    "install layout preserved"
    ("doexe bin/kiro-cli bin/kiro-cli-chat bin/kiro-cli-term" `T.isInfixOf` body)
  assertEq "body was not rewritten" kiroEbuild body

kiroIdeEbuild :: T.Text
kiroIdeEbuild =
  T.unlines
    [ "EAPI=8",
      "KEYWORDS=\"-* ~amd64 ~arm64\"",
      "IUSE=\"+command-sandbox microsoft-auth\"",
      "SRC_URI=\"",
      "\tamd64? ( https://prod.download.desktop.kiro.dev/releases/stable/linux-x64/signed/${PV}/tar/kiro-ide-${PV}-stable-linux-x64.tar.gz )",
      "\tarm64? ( https://prod.download.desktop.kiro.dev/releases/stable/linux-arm64/signed/${PV}/tar/kiro-ide-${PV}-stable-linux-arm64.tar.gz )",
      "\"",
      "src_install() {",
      "\tcp -a . \"${ED}/opt/kiro/\" || die",
      "\tinsinto /etc/kiro/policy.json",
      "}"
    ]

-- | Bump a @dev-util@ package between two versions and report manifest
-- activity, whether the old and the new ebuild exist, and the new body.
runPlainGitMv :: T.Text -> T.Text -> T.Text -> T.Text -> IO (ApplyOutcome, Int, Bool, Bool, T.Text)
runPlainGitMv pn from to body =
  withSystemTempDirectory ("mndz-gitmv-" <> T.unpack pn) $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        pkgDir = overlayRoot </> "dev-util" </> T.unpack pn
        ebuildAt pv = pkgDir </> T.unpack (pn <> "-" <> pv <> ".ebuild")
        oldPath = ebuildAt from
        newPath = ebuildAt to
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" pn,
              pePN = pn,
              peLocal = parseEbuildVersion from,
              pePath = oldPath
            }
    createDirectoryIfMissing True pkgDir
    TIO.writeFile oldPath body
    TIO.writeFile (pkgDir </> "Manifest") "DIST x 1\n"
    writeMatchingCachesForPackage overlayRoot "dev-util" pn pkgDir
    manifests <- newIORef (0 :: Int)
    let gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
        ebuildRun dir name = do
          atomicModifyIORef' manifests (\n -> (n + 1, ()))
          TIO.writeFile (dir </> "Manifest") ("DIST " <> T.pack name <> " 1\n")
          pure (Right ())
        planOps =
          PlanOps
            { poGentooTree = "/nonexistent/gentoo-tree",
              poListVersions = \_ -> pure (Left "unused"),
              poReleases = fullyReleased,
              poFetchGoMod = \_ -> pure (FileFailed "unused"),
              poWorkBudget = error "unused",
              poUnreadableLocalFails = True,
              poOnSkippedEbuilds = \_ -> pure (),
              poCeilingsCache = error "unused"
            }
    assetsLock <- newMVar ()
    overlayLock <- newMVar ()
    budget <- newWorkBudget 1
    ceilingsCache <- newMVar Nothing
    env0 <-
      mkTestApplyEnv
        gitOps
        planOps {poWorkBudget = budget, poCeilingsCache = ceilingsCache}
        ebuildRun
        unusedReleaseOps
        unusedVendorOps
        Nothing
        assetsLock
        overlayLock
    let env =
          env0
            { aeFetcher = \_ -> pure (Right (fetched (parseEbuildVersion to))),
              aeHttpLbs = \_ -> do
                hPutStrLn stderr (T.unpack pn <> " GitMv must not fetch the grok-bot commit feed")
                exitFailure
            }
    outcomes <- applyPackagePhase1 env overlayRoot entry
    nMan <- readIORef manifests
    oldExists <- doesFileExist oldPath
    newExists <- doesFileExist newPath
    newBody <- if newExists then TIO.readFile newPath else pure ""
    outcome <- case outcomes of
      [one] -> pure one
      other -> do
        hPutStrLn stderr ("expected one outcome, got: " <> show other)
        exitFailure
    pure (outcome, nMan, oldExists, newExists, newBody)

testKiroIdeGitMv :: IO ()
testKiroIdeGitMv = do
  (ok, nOk, oldOk, newOk, body) <-
    runPlainGitMv "kiro-ide-bin" "1.4.5" "1.4.10" kiroIdeEbuild
  case ok of
    ApplySuccess {} -> pure ()
    other -> do
      hPutStrLn stderr ("expected kiro ide success, got: " <> show other)
      exitFailure
  assertEq "manifest ran" 1 nOk
  assertTrue "old ebuild renamed away" (not oldOk)
  assertTrue "new ebuild is kiro-ide-bin-1.4.10.ebuild" newOk
  assertTrue
    "x64 tarball template preserved"
    ("kiro-ide-${PV}-stable-linux-x64.tar.gz" `T.isInfixOf` body)
  assertTrue
    "arm64 tarball template preserved"
    ("kiro-ide-${PV}-stable-linux-arm64.tar.gz" `T.isInfixOf` body)
  assertTrue "command-sandbox default preserved" ("+command-sandbox" `T.isInfixOf` body)
  assertTrue "microsoft-auth preserved" ("microsoft-auth" `T.isInfixOf` body)
  assertTrue "install path preserved" ("/opt/kiro" `T.isInfixOf` body)
  assertTrue "policy file preserved" ("/etc/kiro/policy.json" `T.isInfixOf` body)
  assertEq "body was not rewritten" kiroIdeEbuild body

claudeDesktopEbuild :: T.Text
claudeDesktopEbuild =
  T.unlines
    [ "EAPI=8",
      "KEYWORDS=\"-* ~amd64 ~arm64\"",
      "inherit mndz-prefix-loader prefix unpacker xdg",
      "APT_POOL=\"https://downloads.claude.ai/claude-desktop/apt/stable/pool/main/c/claude-desktop\"",
      "SRC_URI=\"",
      "\tamd64? ( ${APT_POOL}/claude-desktop_${PV}_amd64.deb )",
      "\tarm64? ( ${APT_POOL}/claude-desktop_${PV}_arm64.deb )",
      "\"",
      "IUSE=\"apparmor +command-sandbox cowork gnome libnotify pulseaudio suid wayland\"",
      "RDEPEND=\"cowork? ( app-emulation/virtiofsd )\"",
      "src_install() {",
      "\tcp -a usr/lib/claude-desktop \"${ED}/opt/claude-desktop\" || die",
      "}"
    ]

testClaudeDesktopGitMv :: IO ()
testClaudeDesktopGitMv = do
  (outcome, manifests, oldExists, newExists, body) <-
    runPlainGitMv "claude-desktop-bin" "20.3155.1" "20.3155.2" claudeDesktopEbuild
  case outcome of
    ApplySuccess {} -> pure ()
    other -> do
      hPutStrLn stderr ("expected success, got: " <> show other)
      exitFailure
  assertEq "manifest ran" 1 manifests
  assertTrue "old ebuild is gone" (not oldExists)
  assertTrue "new ebuild is claude-desktop-bin-20.3155.2.ebuild" newExists
  assertEq "body was not rewritten" claudeDesktopEbuild body

assertHardNoRename :: String -> ApplyOutcome -> Int -> Bool -> Bool -> IO ()
assertHardNoRename label outcome nMan oldExists newExists = do
  case outcome of
    ApplyHardFail _ _ half _ ->
      assertTrue (label <> " is not half-applied") (not half)
    other -> do
      hPutStrLn stderr (label <> " expected hard fail, got: " <> show other)
      exitFailure
  assertEq (label <> " does not run manifest") 0 nMan
  assertTrue (label <> " does not rename") (oldExists && not newExists)

-- | Two Go PVs: commit after first; second dirty check sees clean tree; two commits.
testGoMultiPvSequentialCommits :: IO ()
testGoMultiPvSequentialCommits =
  withSystemTempDirectory "mndz-multi-pv-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "crush"
        pn = "crush" :: T.Text
        pv1 = parseEbuildVersion "0.82.0"
        pv2 = parseEbuildVersion "0.84.0"
        tip = parseEbuildVersion "0.80.0"
        ebuildBody goAtom =
          T.unlines
            [ "EAPI=8",
              "inherit go-module",
              "BDEPEND=\"" <> goAtom <> "\"",
              "KEYWORDS=\"~amd64\"",
              "SRC_URI=\"https://example/a-${PV}.tar.gz\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/crush-${PV}/crush-${PV}-vendor.tar.xz\""
            ]
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "crush",
              pePN = pn,
              peLocal = tip,
              pePath = pkgDir </> "crush-0.80.0.ebuild"
            }
        plan =
          RuntimeLanePlan
            { glpLanes = [],
              glpEbuilds =
                [ PlannedEbuild {pePV = pv1, peKeywords = ["~amd64"], peLanes = [], peArchitectures = Nothing},
                  PlannedEbuild {pePV = pv2, peKeywords = ["~amd64"], peLanes = [], peArchitectures = Nothing}
                ],
              -- Include tip so prune does not add a third commit in this test.
              glpUniquePVs = [tip, pv1, pv2],
              glpRuntimeAtom = "dev-lang/go",
              glpDirectTagFloors = [],
              glpFloorPolicy = Nothing,
              glpUvTags = [],
              glpUpstreamTags = Nothing,
              glpUnreadable = Just []
            }
        assetBytes = encodeUtf8 "vendor-bytes-multi-pv"
        digests0 = hashBytes assetBytes
    commitMsgs <- newIORef ([] :: [T.Text])
    -- After each commit, paths are clean (simulate HEAD includes them).
    dirtyPaths <- newIORef ([] :: [FilePath])
    createDirectoryIfMissing True pkgDir
    createDirectoryIfMissing True assetsRoot
    TIO.writeFile (pkgDir </> "crush-0.80.0.ebuild") (ebuildBody ">=dev-lang/go-1.26.5:=")
    TIO.writeFile (pkgDir </> "Manifest") "DIST crush-0.80.0.tar.gz 1 SHA512 aa\n"
    writeMatchingCachesForPackage overlayRoot "dev-util" pn pkgDir
    let gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ paths -> do
                dirty <- readIORef dirtyPaths
                pure (Right (any (`elem` dirty) paths)),
              goAddAndCommit = \_root paths msg -> do
                atomicModifyIORef' commitMsgs (\ms -> (msg : ms, ()))
                -- Commit clears dirt for those paths.
                modifyIORef' dirtyPaths (filter (`notElem` paths))
                pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
        ebuildRun _pkg name = do
          let tarball =
                if "0.82.0" `T.isInfixOf` T.pack name
                  then "crush-0.82.0-vendor.tar.xz"
                  else "crush-0.84.0-vendor.tar.xz"
          TIO.writeFile
            (pkgDir </> "Manifest")
            ( "DIST "
                <> T.pack tarball
                <> " 1 SHA512 "
                <> digestSHA512 digests0
                <> "\n"
            )
          -- Mutating Manifest dirties it until commit.
          atomicModifyIORef'
            dirtyPaths
            (\d -> (nub ("dev-util/crush/Manifest" : d), ()))
          pure (Right ())
        planOps =
          PlanOps
            { poGentooTree = "/nonexistent/gentoo-tree",
              poListVersions = \_ -> pure (Left "unused"),
              poReleases = fullyReleased,
              poFetchGoMod = \_ -> pure (FileBody "module x\ngo 1.26.5\n"),
              poWorkBudget = error "unused",
              poUnreadableLocalFails = True,
              poOnSkippedEbuilds = \_ -> pure (),
              poCeilingsCache = error "unused"
            }
        releaseOps =
          ReleaseOps
            { roGetReleaseByTag = \_ _ tag ->
                pure $
                  Right $
                    Just
                      ReleaseInfo
                        { riId = 1,
                          riTag = tag,
                          riAssets =
                            [ ReleaseAsset
                                { raName =
                                    if "0.82.0" `T.isInfixOf` tag
                                      then "crush-0.82.0-vendor.tar.xz"
                                      else "crush-0.84.0-vendor.tar.xz",
                                  raBrowserDownloadUrl = "https://example/v",
                                  raSize = Nothing
                                }
                            ]
                        },
              roDownloadAsset = \_url dest -> do
                BS.writeFile dest assetBytes
                pure (Right ()),
              roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "should not create on reuse"))
            }
    assetsLock <- newMVar ()
    overlayLock <- newMVar ()
    budget <- newWorkBudget 2
    ceilingsCache <- newMVar Nothing
    env <-
      mkTestApplyEnv
        gitOps
        planOps {poWorkBudget = budget, poCeilingsCache = ceilingsCache}
        ebuildRun
        releaseOps
        unusedVendorOps
        (Just assetsRoot)
        assetsLock
        overlayLock
    outcomes <-
      materializePlan
        env
        overlayRoot
        entry
        "charmbracelet"
        "crush"
        "v"
        Nothing
        plan
        [tip]
        [] -- contentFix empty; missing targets drive need
        0
    let successes = [o | o@ApplySuccess {} <- outcomes]
    assertEq "two PV successes" 2 (length successes)
    msgs <- reverse <$> readIORef commitMsgs
    assertEq "two overlay commits" 2 (length msgs)
    assertTrue
      "first PV commit"
      ("dev-util/crush: 0.82.0" `elem` msgs)
    assertTrue
      "second PV commit"
      ("dev-util/crush: 0.84.0" `elem` msgs)
    assertTrue
      "PV commits include md5-cache"
      ( all
          ( \case
              ApplySuccess _ _ paths ->
                any (("md5-cache" `T.isInfixOf`) . T.pack) paths
              _ -> False
          )
          successes
      )

-- | First PV commits; second hard-fails; no prune; later PVs not started.

-- | First PV commits; second hard-fails; no prune; later PVs not started.
testGoMultiPvStopOnHardFail :: IO ()
testGoMultiPvStopOnHardFail =
  withSystemTempDirectory "mndz-multi-pv-fail-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "crush"
        pn = "crush" :: T.Text
        pv1 = parseEbuildVersion "0.82.0"
        pv2 = parseEbuildVersion "0.84.0"
        pv3 = parseEbuildVersion "0.86.0"
        tip = parseEbuildVersion "0.80.0"
        extraName = "crush-0.70.0.ebuild"
        ebuildBody =
          T.unlines
            [ "EAPI=8",
              "inherit go-module",
              "BDEPEND=\">=dev-lang/go-1.26.5:=\"",
              "KEYWORDS=\"~amd64\"",
              "SRC_URI=\"https://example/a-${PV}.tar.gz\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/crush-${PV}/crush-${PV}-vendor.tar.xz\""
            ]
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "crush",
              pePN = pn,
              peLocal = tip,
              pePath = pkgDir </> "crush-0.80.0.ebuild"
            }
        plan =
          RuntimeLanePlan
            { glpLanes = [],
              glpEbuilds =
                [ PlannedEbuild {pePV = pv1, peKeywords = ["~amd64"], peLanes = [], peArchitectures = Nothing},
                  PlannedEbuild {pePV = pv2, peKeywords = ["~amd64"], peLanes = [], peArchitectures = Nothing},
                  PlannedEbuild {pePV = pv3, peKeywords = ["~amd64"], peLanes = [], peArchitectures = Nothing}
                ],
              glpUniquePVs = [pv1, pv2, pv3],
              glpRuntimeAtom = "dev-lang/go",
              glpDirectTagFloors = [],
              glpFloorPolicy = Nothing,
              glpUvTags = [],
              glpUpstreamTags = Nothing,
              glpUnreadable = Just []
            }
        assetBytes = encodeUtf8 "vendor-bytes-fail-test"
        digests0 = hashBytes assetBytes
    commitCount <- newIORef (0 :: Int)
    materializeCount <- newIORef (0 :: Int)
    createDirectoryIfMissing True pkgDir
    createDirectoryIfMissing True assetsRoot
    TIO.writeFile (pkgDir </> "crush-0.80.0.ebuild") ebuildBody
    TIO.writeFile (pkgDir </> extraName) ebuildBody -- would be pruned only on full success
    TIO.writeFile (pkgDir </> "Manifest") "DIST x 1\n"
    writeMatchingCachesForPackage overlayRoot "dev-util" pn pkgDir
    let gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> do
                atomicModifyIORef' commitCount (\n -> (n + 1, ()))
                pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
        ebuildRun _pkg _name = do
          atomicModifyIORef' materializeCount (\n -> (n + 1, ()))
          n <- readIORef materializeCount
          if n >= 2
            then pure (Left "simulated ebuild manifest failure")
            else do
              TIO.writeFile
                (pkgDir </> "Manifest")
                ( "DIST crush-0.82.0-vendor.tar.xz 1 SHA512 "
                    <> digestSHA512 digests0
                    <> "\n"
                )
              pure (Right ())
        planOps =
          PlanOps
            { poGentooTree = "/nonexistent/gentoo-tree",
              poListVersions = \_ -> pure (Left "unused"),
              poReleases = fullyReleased,
              poFetchGoMod = \_ -> pure (FileBody "module x\ngo 1.26.5\n"),
              poWorkBudget = error "unused",
              poUnreadableLocalFails = True,
              poOnSkippedEbuilds = \_ -> pure (),
              poCeilingsCache = error "unused"
            }
        releaseOps =
          ReleaseOps
            { roGetReleaseByTag = \_ _ tag ->
                pure $
                  Right $
                    Just
                      ReleaseInfo
                        { riId = 1,
                          riTag = tag,
                          riAssets =
                            [ ReleaseAsset
                                { raName = T.pack (T.unpack tag <> "-vendor.tar.xz"),
                                  raBrowserDownloadUrl = "https://example/v",
                                  raSize = Nothing
                                }
                            ]
                        },
              roDownloadAsset = \_url dest -> do
                BS.writeFile dest assetBytes
                pure (Right ()),
              roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "should not create on reuse"))
            }
    assetsLock <- newMVar ()
    overlayLock <- newMVar ()
    budget <- newWorkBudget 2
    ceilingsCache <- newMVar Nothing
    env <-
      mkTestApplyEnv
        gitOps
        planOps {poWorkBudget = budget, poCeilingsCache = ceilingsCache}
        ebuildRun
        releaseOps
        unusedVendorOps
        (Just assetsRoot)
        assetsLock
        overlayLock
    outcomes <-
      materializePlan
        env
        overlayRoot
        entry
        "charmbracelet"
        "crush"
        "v"
        Nothing
        plan
        [tip]
        []
        0
    let successes = [o | o@ApplySuccess {} <- outcomes]
        fails = [o | o@ApplyHardFail {} <- outcomes]
    assertEq "one success retained" 1 (length successes)
    assertEq "one hard fail" 1 (length fails)
    nMat <- readIORef materializeCount
    assertEq "stopped after second PV (no third)" 2 nMat
    nCommit <- readIORef commitCount
    assertEq "only first PV committed (no prune commit)" 1 nCommit
    -- Extra ebuild still present (prune not run).
    extraExists <- doesFileExist (pkgDir </> extraName)
    assertTrue "prune not run" extraExists

-- | Vendor progress fires clone → download → compress start/done in order.

-- | Vendor progress fires clone → download → compress start/done in order.
testVendorProgressEventOrder :: IO ()
testVendorProgressEventOrder =
  withSystemTempDirectory "mndz-vendor-progress-" $ \outDir -> do
    events <- newIORef ([] :: [T.Text])
    let logEv e = atomicModifyIORef' events (\es -> (e : es, ()))
        progress =
          VendorProgress
            { vpOnCloneStart = logEv "clone-start",
              vpOnCloneDone = logEv "clone-done",
              vpOnDownloadStart = logEv "download-start",
              vpOnDownloadDone = logEv "download-done",
              vpOnCompressStart = logEv "compress-start",
              vpOnCompressDone = logEv "compress-done"
            }
        ops =
          VendorOps
            { voClone = \_ _ dest -> do
                createDirectoryIfMissing True dest
                TIO.writeFile (dest </> "go.mod") "module x\ngo 1.26.5\n"
                pure (Right ()),
              voHostGoVersion = pure (Right "1.26.5"),
              voGoModDownload = \_ -> pure (Right ()),
              voTarXz = \_goDir _entry outPath -> do
                writeFile outPath "fake-tarball"
                pure (Right ()),
              voFreeBytes = plentyOfSpace
            }
    result <-
      buildVendorTarball
        ops
        progress
        "o"
        "r"
        "v"
        "0.1.0"
        Nothing
        outDir
        outDir
        "pkg-0.1.0-vendor.tar.xz"
    case result of
      Left err -> do
        hPutStrLn stderr ("expected vendor success, got: " <> T.unpack err)
        exitFailure
      Right _ -> pure ()
    evs <- reverse <$> readIORef events
    assertEq
      "vendor progress order"
      [ "clone-start",
        "clone-done",
        "download-start",
        "download-done",
        "compress-start",
        "compress-done"
      ]
      evs
    -- No-op progress still succeeds.
    void $
      buildVendorTarball
        ops
        noopVendorProgress
        "o"
        "r"
        "v"
        "0.1.0"
        Nothing
        outDir
        outDir
        "pkg-0.1.0-vendor-noop.tar.xz"

-- | Full-path apply advances fine-grained status/step events in order.

-- | Full-path apply advances fine-grained status/step events in order.
testFullPathApplyProgressSequence :: IO ()
testFullPathApplyProgressSequence =
  withSystemTempDirectory "mndz-full-progress-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "app-misc" </> "crush"
        pn = "crush" :: T.Text
        pv = parseEbuildVersion "0.84.0"
        ebuildName = "crush-0.84.0.ebuild"
        ebuildBody =
          T.unlines
            [ "EAPI=8",
              "inherit go-module",
              "BDEPEND=\">=dev-lang/go-1.26.5:=\"",
              "KEYWORDS=\"~amd64\"",
              "SRC_URI=\"https://example/a-${PV}.tar.gz\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/crush-${PV}/crush-${PV}-vendor.tar.xz\""
            ]
        tarballName = vendorTarballName pn "0.84.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey "app-misc" "crush",
              pePN = pn,
              peLocal = pv,
              pePath = pkgDir </> ebuildName
            }
        assetBytes = encodeUtf8 "vendor-tarball-bytes-for-full-progress"
        digests0 = hashBytes assetBytes
        lines_ =
          [ SuccessLine
              { slFrom = parseEbuildVersion "0.80.0",
                slTo = pv,
                slLabel = Just "(dev-lang/go ~amd64)",
                slAssetsReused = Nothing
              }
          ]
    events <- newIORef ([] :: [T.Text])
    createDirectoryIfMissing True pkgDir
    createDirectoryIfMissing True assetsRoot
    TIO.writeFile (pkgDir </> ebuildName) ebuildBody
    TIO.writeFile (pkgDir </> "Manifest") "DIST x 1\n"
    writeMatchingCachesForPackage overlayRoot "app-misc" pn pkgDir
    let logEv e = atomicModifyIORef' events (\es -> (e : es, ()))
        mh =
          MultiHandle
            { mhStopRows = pure (),
              mhHolding = \_ -> pure (),
              mhStopping = \_ -> pure (),
              mhWaitingOn = \_ -> pure (),
              mhStart = \_ -> pure (),
              mhReopen = \_ -> pure (),
              mhWaitAt = \_ _ _ -> pure (),
              mhStatusAt = \_ _ name -> logEv ("status:" <> name),
              mhSteps = \_ n -> logEv ("steps:" <> T.pack (show n)),
              mhComplete = \_ name -> logEv ("step:" <> name),
              mhSuccess = \_ -> pure (),
              mhSkip = \_ _ -> pure (),
              mhFail = \_ _ -> pure (),
              mhMetrics = noopMetrics
            }
        gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
        ebuildRun _pkg _name = do
          TIO.writeFile
            (pkgDir </> "Manifest")
            ( "DIST "
                <> T.pack tarballName
                <> " 1 SHA512 "
                <> digestSHA512 digests0
                <> "\n"
            )
          pure (Right ())
        planOps =
          PlanOps
            { poGentooTree = "/nonexistent/gentoo-tree",
              poListVersions = \_ -> pure (Left "unused"),
              poReleases = fullyReleased,
              poFetchGoMod = \_ -> pure (FileBody "module x\ngo 1.26.5\n"),
              poWorkBudget = error "unused",
              poUnreadableLocalFails = True,
              poOnSkippedEbuilds = \_ -> pure (),
              poCeilingsCache = error "unused"
            }
        releaseOps =
          ReleaseOps
            { roGetReleaseByTag = \_ _ _ -> pure (Right Nothing),
              roDownloadAsset = \_ _ -> pure (Left "should not download"),
              roCreateReleaseWithAssets = \_ _ -> pure (Right ())
            }
        vendorOps =
          VendorOps
            { voClone = \_ _ dest -> do
                createDirectoryIfMissing True dest
                TIO.writeFile (dest </> "go.mod") "module x\ngo 1.26.5\n"
                pure (Right ()),
              voHostGoVersion = pure (Right "1.26.5"),
              voGoModDownload = \_ -> pure (Right ()),
              voTarXz = \_goDir _entry outPath -> do
                BS.writeFile outPath assetBytes
                pure (Right ()),
              voFreeBytes = plentyOfSpace
            }
    assetsLock <- newMVar ()
    overlayLock <- newMVar ()
    budget <- newWorkBudget 2
    ceilingsCache <- newMVar Nothing
    stepsDone <- newIORef (0 :: Int)
    env0 <-
      mkTestApplyEnv
        gitOps
        planOps {poWorkBudget = budget, poCeilingsCache = ceilingsCache}
        ebuildRun
        releaseOps
        vendorOps
        (Just assetsRoot)
        assetsLock
        overlayLock
    let env = env0 {aeMulti = mh}
    outcome <-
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
        lines_
        pv
        stepsDone
        1
    case outcome of
      ApplySuccess {} -> pure ()
      other -> do
        hPutStrLn stderr ("expected full-path success, got: " <> show other)
        exitFailure
    evs <- reverse <$> readIORef events
    let statuses = [e | e <- evs, "status:" `T.isPrefixOf` e]
        steps = [e | e <- evs, "step:" `T.isPrefixOf` e]
    assertEq
      "full-path status sequence"
      [ "status:probing release asset",
        "status:cloning upstream",
        "status:go mod download",
        "status:compressing tarball",
        "status:regenerating manifest",
        "status:smoke testing",
        "status:committing assets",
        "status:pushing assets",
        "status:uploading release asset",
        "status:verifying published asset",
        "status:committing",
        "status:pushing overlay"
      ]
      statuses
    assertEq
      "full-path step sequence"
      [ "step:cloning upstream",
        "step:go mod download",
        "step:compressing tarball",
        "step:regenerating manifest",
        "step:smoke testing",
        "step:committing assets",
        "step:pushing assets",
        "step:uploading release asset",
        "step:verifying published asset"
      ]
      steps
    assertTrue
      "no coarse vendoring label"
      (not (any ("vendoring" `T.isInfixOf`) evs))
    assertTrue
      "no coarse publishing assets label"
      (not (any ("publishing assets" `T.isInfixOf`) evs))
    done <- readIORef stepsDone
    assertEq "full path marks 7 steps done" fullPathMaterializeSteps done

-- | Reuse-path apply uses reuse step names only.

-- | Reuse-path apply uses reuse step names only.
testReusePathApplyProgressSequence :: IO ()
testReusePathApplyProgressSequence =
  withSystemTempDirectory "mndz-reuse-progress-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "app-misc" </> "crush"
        pn = "crush" :: T.Text
        pv = parseEbuildVersion "0.84.0"
        ebuildName = "crush-0.84.0.ebuild"
        ebuildBody =
          T.unlines
            [ "EAPI=8",
              "inherit go-module",
              "BDEPEND=\">=dev-lang/go-1.26.5:=\"",
              "KEYWORDS=\"~amd64\"",
              "SRC_URI=\"https://example/a-${PV}.tar.gz\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/crush-${PV}/crush-${PV}-vendor.tar.xz\""
            ]
        tarballName = vendorTarballName pn "0.84.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey "app-misc" "crush",
              pePN = pn,
              peLocal = pv,
              pePath = pkgDir </> ebuildName
            }
        assetBytes = encodeUtf8 "vendor-tarball-bytes-for-reuse-progress"
        digests0 = hashBytes assetBytes
        lines_ =
          [ SuccessLine
              { slFrom = parseEbuildVersion "0.80.0",
                slTo = pv,
                slLabel = Just "(dev-lang/go ~amd64)",
                slAssetsReused = Nothing
              }
          ]
    events <- newIORef ([] :: [T.Text])
    createDirectoryIfMissing True pkgDir
    createDirectoryIfMissing True assetsRoot
    TIO.writeFile (pkgDir </> ebuildName) ebuildBody
    TIO.writeFile (pkgDir </> "Manifest") "DIST x 1\n"
    writeMatchingCachesForPackage overlayRoot "app-misc" pn pkgDir
    let logEv e = atomicModifyIORef' events (\es -> (e : es, ()))
        mh =
          MultiHandle
            { mhStopRows = pure (),
              mhHolding = \_ -> pure (),
              mhStopping = \_ -> pure (),
              mhWaitingOn = \_ -> pure (),
              mhStart = \_ -> pure (),
              mhReopen = \_ -> pure (),
              mhWaitAt = \_ _ _ -> pure (),
              mhStatusAt = \_ _ name -> logEv ("status:" <> name),
              mhSteps = \_ n -> logEv ("steps:" <> T.pack (show n)),
              mhComplete = \_ name -> logEv ("step:" <> name),
              mhSuccess = \_ -> pure (),
              mhSkip = \_ _ -> pure (),
              mhFail = \_ _ -> pure (),
              mhMetrics = noopMetrics
            }
        gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
        ebuildRun _pkg _name = do
          TIO.writeFile
            (pkgDir </> "Manifest")
            ( "DIST "
                <> T.pack tarballName
                <> " 1 SHA512 "
                <> digestSHA512 digests0
                <> "\n"
            )
          pure (Right ())
        planOps =
          PlanOps
            { poGentooTree = "/nonexistent/gentoo-tree",
              poListVersions = \_ -> pure (Left "unused"),
              poReleases = fullyReleased,
              poFetchGoMod = \_ -> pure (FileBody "module x\ngo 1.26.5\n"),
              poWorkBudget = error "unused",
              poUnreadableLocalFails = True,
              poOnSkippedEbuilds = \_ -> pure (),
              poCeilingsCache = error "unused"
            }
        releaseOps =
          ReleaseOps
            { roGetReleaseByTag = \_ _ _ ->
                pure $
                  Right $
                    Just
                      ReleaseInfo
                        { riId = 1,
                          riTag = "crush-0.84.0",
                          riAssets =
                            [ ReleaseAsset
                                { raName = T.pack tarballName,
                                  raBrowserDownloadUrl = "https://example/vendor",
                                  raSize = Nothing
                                }
                            ]
                        },
              roDownloadAsset = \_url dest -> do
                BS.writeFile dest assetBytes
                pure (Right ()),
              roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "should not create on reuse"))
            }
    assetsLock <- newMVar ()
    overlayLock <- newMVar ()
    budget <- newWorkBudget 2
    ceilingsCache <- newMVar Nothing
    stepsDone <- newIORef (0 :: Int)
    env0 <-
      mkTestApplyEnv
        gitOps
        planOps {poWorkBudget = budget, poCeilingsCache = ceilingsCache}
        ebuildRun
        releaseOps
        unusedVendorOps
        (Just assetsRoot)
        assetsLock
        overlayLock
    dockerReqs <- newIORef ([] :: [ProcessRequest])
    let dockerRun req = do
          atomicModifyIORef' dockerReqs (\rs -> (req : rs, ()))
          pure
            ProcessResult
              { prExitCode = ExitFailure 1,
                prStdout = "",
                prStderr = "docker should not run on reuse"
              }
        dockerCfg =
          MaterializeDockerCfg
            { mdcImage = defaultMaterializeImage,
              mdcUser = "1000:1000",
              mdcRunId = "test-run",
              mdcJobs = 4,
              mdcOwner = Owner 1 (Just 100),
              mdcTimeDir = Nothing,
              mdcGentooTree = "/managed/gentoo",
              mdcPriority = defaultEffectivePriority,
              mdcTeardown = plainTeardown
            }
        env =
          env0
            { aeMulti = mh,
              aeMaterializeDocker = Just (dockerCfg, dockerRun)
            }
    outcome <-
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
        lines_
        pv
        stepsDone
        1
    case outcome of
      ApplySuccess _ sls _ -> do
        dockerCalls <- readIORef dockerReqs
        assertEq "reuse starts no docker session" 0 (length dockerCalls)
        assertTrue "reuse marks lines" (all isJust (reusedReleases sls))
      other -> do
        hPutStrLn stderr ("expected reuse success, got: " <> show other)
        exitFailure
    evs <- reverse <$> readIORef events
    let statuses = [e | e <- evs, "status:" `T.isPrefixOf` e]
        steps = [e | e <- evs, "step:" `T.isPrefixOf` e]
        forbidden =
          [ "vendoring",
            "publishing assets",
            "cloning upstream",
            "go mod download",
            "compressing tarball",
            "committing assets",
            "pushing assets",
            "uploading release asset"
          ]
    assertEq
      "reuse status sequence"
      [ "status:probing release asset",
        "status:reusing release assets",
        "status:verifying vendor asset",
        "status:regenerating manifest",
        "status:smoke testing",
        "status:committing",
        "status:pushing overlay"
      ]
      statuses
    assertEq
      "reuse step sequence"
      [ "step:reusing release assets",
        "step:verifying vendor asset",
        "step:regenerating manifest",
        "step:smoke testing"
      ]
      steps
    assertTrue
      "no full-path / coarse names on reuse"
      (not (any (\bad -> any (bad `T.isInfixOf`) evs) forbidden))
    done <- readIORef stepsDone
    assertEq "reuse path marks 3 steps done" reusePathMaterializeSteps done

-- | Step-total upper bound and revise-after-probe math for full vs reuse.

-- | Step-total upper bound and revise-after-probe math for full vs reuse.
testMaterializeStepBudget :: IO ()
testMaterializeStepBudget = do
  assertEq "full path step count" 9 fullPathMaterializeSteps
  assertEq "reuse path step count" 4 reusePathMaterializeSteps
  assertEq
    "upper bound planDone=3 n=2"
    21
    (materializeStepTotalUpper 3 2)
  assertEq
    "single full path total"
    9
    (reviseMaterializeStepTotal 0 fullPathMaterializeSteps 0)
  assertEq
    "single reuse path total"
    4
    (reviseMaterializeStepTotal 0 reusePathMaterializeSteps 0)
  -- Mixed: planDone=3, first PV reuses (4), one PV remains at full upper bound.
  assertEq
    "reuse first of two"
    (3 + 4 + 9)
    (reviseMaterializeStepTotal 3 reusePathMaterializeSteps 1)
  -- After first full path (9), second reuses:
  assertEq
    "reuse second after full"
    (3 + 9 + 4)
    (reviseMaterializeStepTotal (3 + 9) reusePathMaterializeSteps 0)
  -- After first reuse (4), second full:
  assertEq
    "full second after reuse"
    (3 + 4 + 9)
    (reviseMaterializeStepTotal (3 + 4) fullPathMaterializeSteps 0)

-- | Concurrent overlay commits serialize under aeOverlayLock.

-- | Concurrent overlay commits serialize under aeOverlayLock.
testOverlayCommitLock :: IO ()
testOverlayCommitLock = do
  inCritical <- newIORef (0 :: Int)
  maxInCritical <- newIORef (0 :: Int)
  let gitOps =
        GitOps
          { goIsWorkTree = \_ -> pure True,
            goPathsDirty = \_ _ -> pure (Right False),
            goAddAndCommit = \_ _ _ -> do
              n <- atomicModifyIORef' inCritical (\x -> (x + 1, x + 1))
              atomicModifyIORef' maxInCritical (\m -> (max m n, ()))
              threadDelay 30_000
              atomicModifyIORef' inCritical (\x -> (x - 1, ()))
              pure (Right ()),
            goPush = \_ -> pure (Right ()),
            goRevParseHead = \_ -> pure (Right "test-head"),
            goLastCommit = \_ _ -> pure (Right "test-head"),
            goCandidate = Nothing
          }
  assetsLock <- newMVar ()
  overlayLock <- newMVar ()
  budget <- newWorkBudget 2
  ceilingsCache <- newMVar Nothing
  let planOps =
        PlanOps
          { poGentooTree = "/nonexistent/gentoo-tree",
            poListVersions = \_ -> pure (Left "unused"),
            poReleases = fullyReleased,
            poFetchGoMod = \_ -> pure (FileFailed "unused"),
            poWorkBudget = budget,
            poUnreadableLocalFails = True,
            poOnSkippedEbuilds = \_ -> pure (),
            poCeilingsCache = ceilingsCache
          }
  env <-
    mkTestApplyEnv
      gitOps
      planOps
      (\_ _ -> pure (Right ()))
      unusedReleaseOps
      unusedVendorOps
      Nothing
      assetsLock
      overlayLock
  _ <-
    mapConcurrently
      (signedOverlayCommit env "/tmp" ["a.ebuild"])
      ["msg-a" :: T.Text, "msg-b"]
  peak <- readIORef maxInCritical
  assertEq "no overlapping overlay critical section" 1 peak

-- | Presence of wrong-version go BDEPEND still needs content-fix.

-- | Presence of wrong-version go BDEPEND still needs content-fix.
testBdependMismatchNeedsFix :: IO ()
testBdependMismatchNeedsFix = do
  let body =
        T.unlines
          [ "EAPI=8",
            "inherit go-module",
            "BDEPEND=\">=dev-lang/go-1.24.11:=\"",
            "KEYWORDS=\"~amd64\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/crush-${PV}/crush-${PV}-vendor.tar.xz\""
          ]
  assertEq
    "presence alone does not satisfy"
    (Right True)
    (ebuildHasDevLangGoBdepend body)
  assertEq
    "mismatch needs fix"
    (Right True)
    (ebuildNeedsContentFix "crush" ["~amd64"] body (Just "1.26.5"))
  assertEq
    "matching does not need fix"
    (Right False)
    (ebuildNeedsContentFix "crush" ["~amd64"] (T.replace "1.24.11" "1.26.5" body) (Just "1.26.5"))
  assertEq
    "goBdependMatches rejects wrong ver"
    (Right False)
    (goBdependMatches "1.26.5" body)
  -- A kept USE flag must not make every run find work again.
  let withFlags = T.replace "go-1.24.11:=" "go-1.24.11:=[cet,-pie]" body
  fixed <- assertRight "aligned" (ensureGoBdepend "1.26.5" withFlags)
  assertEq "flags kept" (T.replace "1.24.11" "1.26.5" withFlags) fixed
  assertEq "needs fix once" (Right [True, False]) (traverse (\text -> ebuildNeedsContentFix "crush" ["~amd64"] text (Just "1.26.5")) [withFlags, fixed])

-- | Missing BDEPEND with known go.mod still needs-work; ensureGoBdepend still works.

-- | Missing BDEPEND with known go.mod still needs-work; ensureGoBdepend still works.
testBdependMissingNeedsFix :: IO ()
testBdependMissingNeedsFix = do
  let body =
        T.unlines
          [ "EAPI=8",
            "inherit go-module",
            "KEYWORDS=\"~amd64\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/crush-${PV}/crush-${PV}-vendor.tar.xz\""
          ]
  assertEq
    "missing needs fix"
    (Right True)
    (ebuildNeedsContentFix "crush" ["~amd64"] body (Just "1.26.5"))
  inserted <- assertRight "insert" (ensureGoBdepend "1.26.5" body)
  assertEq "matches after insert" (Right True) (goBdependMatches "1.26.5" inserted)
  assertEq
    "no longer needs fix"
    (Right False)
    (ebuildNeedsContentFix "crush" ["~amd64"] inserted (Just "1.26.5"))
  let withOld =
        T.unlines
          [ "EAPI=8",
            "inherit go-module",
            "BDEPEND=\">=dev-lang/go-1.20:=\"",
            "KEYWORDS=\"~amd64\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/crush-${PV}/crush-${PV}-vendor.tar.xz\""
          ]
  replaced <- assertRight "replace" (ensureGoBdepend "1.26.5" withOld)
  assertEq "replace matches" (Right True) (goBdependMatches "1.26.5" replaced)

------------------------------------------------------------------------
-- applyOverlay multi-package orchestration (jobs=1 and jobs>1)
------------------------------------------------------------------------

mkDisabledProgressConfig :: IO ProgressConfig
mkDisabledProgressConfig = do
  hold <- mkLogHold
  mkProgressConfig False ColorOff hold (LogAction (\_ -> pure ()))

-- | Seed a GitMv package tree with matching md5-cache for applyOverlay tests.
seedGitMvPkg ::
  FilePath ->
  T.Text ->
  T.Text ->
  T.Text ->
  IO FilePath
seedGitMvPkg overlayRoot cat pn ver = do
  let pkgDir = overlayRoot </> T.unpack cat </> T.unpack pn
      name = T.unpack pn <> "-" <> T.unpack ver <> ".ebuild"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile (pkgDir </> name) "EAPI=8\nKEYWORDS=\"~amd64 ~arm64\"\n"
  TIO.writeFile (pkgDir </> "Manifest") "DIST x 1\n"
  writeMatchingCachesForPackage overlayRoot cat pn pkgDir
  pure (pkgDir </> name)

-- | Multi-package applyOverlay jobs=1: soft skips + hard fail + success; fold exit.
testApplyOverlayJobs1SoftHardMix :: IO ()
testApplyOverlayJobs1SoftHardMix =
  withSystemTempDirectory "mndz-apply-overlay-j1-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
    grokPath <- seedGitMvPkg overlayRoot "dev-util" "grok-build-bin" "0.2.99"
    openPath <- seedGitMvPkg overlayRoot "dev-lang" "deno-bin" "1.0.0"
    bunPath <- seedGitMvPkg overlayRoot "dev-lang" "bun-bin" "1.0.0"
    let unknownPath = overlayRoot </> "app-misc" </> "unknown" </> "unknown-1.0.ebuild"
    createDirectoryIfMissing True (takeDirectory unknownPath)
    TIO.writeFile unknownPath "EAPI=8\n"
    let entries =
          [ PackageEntry
              { peKey = mkPackageKey "app-misc" "unknown",
                pePN = "unknown",
                peLocal = parseEbuildVersion "1.0",
                pePath = unknownPath
              },
            PackageEntry
              { peKey = mkPackageKey "dev-util" "grok-build-bin",
                pePN = "grok-build-bin",
                peLocal = parseEbuildVersion "0.2.99",
                pePath = grokPath
              },
            PackageEntry
              { peKey = mkPackageKey "dev-lang" "deno-bin",
                pePN = "deno-bin",
                peLocal = parseEbuildVersion "1.0.0",
                pePath = openPath
              },
            PackageEntry
              { peKey = mkPackageKey "dev-lang" "bun-bin",
                pePN = "bun-bin",
                peLocal = parseEbuildVersion "1.0.0",
                pePath = bunPath
              }
          ]
        gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              -- Dirty only for bun-bin paths so that package hard-fails.
              goPathsDirty = \_ paths ->
                pure $
                  Right
                    ( any
                        (\p -> "bun-bin" `T.isInfixOf` T.pack p)
                        paths
                    ),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
        ebuildRun pkgDir name = do
          TIO.writeFile (pkgDir </> "Manifest") ("DIST " <> T.pack name <> " 1\n")
          pure (Right ())
        planOps =
          PlanOps
            { poGentooTree = "/nonexistent/gentoo-tree",
              poListVersions = \_ -> pure (Left "unused"),
              poReleases = fullyReleased,
              poFetchGoMod = \_ -> pure (FileFailed "unused"),
              poWorkBudget = error "unused",
              poUnreadableLocalFails = True,
              poOnSkippedEbuilds = \_ -> pure (),
              poCeilingsCache = error "unused"
            }
    assetsLock <- newMVar ()
    overlayLock <- newMVar ()
    budget <- newWorkBudget 1
    ceilingsCache <- newMVar Nothing
    env0 <-
      mkTestApplyEnv
        gitOps
        planOps {poWorkBudget = budget, poCeilingsCache = ceilingsCache}
        ebuildRun
        unusedReleaseOps
        unusedVendorOps
        Nothing
        assetsLock
        overlayLock
    let env =
          env0
            { aeJobs = 1,
              aeFetcher = \src -> pure $ case src of
                -- grok-build-bin: outdated → success
                Http {} -> Right (fetched (parseEbuildVersion "0.2.101"))
                -- deno-bin: already at latest → soft skip
                GitHub "denoland" "deno" _ ->
                  Right (fetched (parseEbuildVersion "1.0.0"))
                -- bun-bin: outdated but dirty → hard fail
                GitHub "oven-sh" "bun" _ ->
                  Right (fetched (parseEbuildVersion "1.1.0"))
                _ -> Left "unexpected source"
            }
    cfg <- mkDisabledProgressConfig
    outcomes <- applyOverlay cfg env overlayRoot entries Nothing
    let softs = [o | o@ApplySoftSkip {} <- outcomes]
        hards = [o | o@ApplyHardFail {} <- outcomes]
        oks = [o | o@ApplySuccess {} <- outcomes]
    assertEq "one success (grok)" 1 (length oks)
    assertTrue "at least two soft skips" (length softs >= 2)
    assertEq "one hard fail (bun dirty)" 1 (length hards)
    assertTrue "fold exit hard" (foldExitHardFail outcomes)
    -- Soft-only subset must not fold hard.
    assertTrue "soft only no exit" (not (foldExitHardFail softs))
    -- Not a git work tree short-circuits without package work.
    let envNotGit = env {aeGitOps = gitOps {goIsWorkTree = \_ -> pure False}}
    notGit <- applyOverlay cfg envNotGit overlayRoot entries Nothing
    case notGit of
      [ApplyHardFail _ msg _ _] ->
        assertTrue "not git work tree" ("not a git work tree" `T.isInfixOf` msg)
      other -> do
        hPutStrLn stderr ("expected not-git hard fail, got: " <> show other)
        exitFailure

-- | Multi-package applyOverlay with jobs>1 exercises concurrent map + overlay lock.
testApplyOverlayJobsConcurrent :: IO ()
testApplyOverlayJobsConcurrent =
  withSystemTempDirectory "mndz-apply-overlay-j2-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
    pathA <- seedGitMvPkg overlayRoot "dev-util" "grok-build-bin" "0.2.99"
    pathB <- seedGitMvPkg overlayRoot "dev-lang" "deno-bin" "0.9.0"
    inCritical <- newIORef (0 :: Int)
    maxInCritical <- newIORef (0 :: Int)
    let entries =
          [ PackageEntry
              { peKey = mkPackageKey "dev-util" "grok-build-bin",
                pePN = "grok-build-bin",
                peLocal = parseEbuildVersion "0.2.99",
                pePath = pathA
              },
            PackageEntry
              { peKey = mkPackageKey "dev-lang" "deno-bin",
                pePN = "deno-bin",
                peLocal = parseEbuildVersion "0.9.0",
                pePath = pathB
              }
          ]
        gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> do
                n <- atomicModifyIORef' inCritical (\x -> (x + 1, x + 1))
                atomicModifyIORef' maxInCritical (\m -> (max m n, ()))
                threadDelay 20_000
                atomicModifyIORef' inCritical (\x -> (x - 1, ()))
                pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
        ebuildRun pkgDir name = do
          TIO.writeFile (pkgDir </> "Manifest") ("DIST " <> T.pack name <> " 1\n")
          pure (Right ())
        planOps =
          PlanOps
            { poGentooTree = "/nonexistent/gentoo-tree",
              poListVersions = \_ -> pure (Left "unused"),
              poReleases = fullyReleased,
              poFetchGoMod = \_ -> pure (FileFailed "unused"),
              poWorkBudget = error "unused",
              poUnreadableLocalFails = True,
              poOnSkippedEbuilds = \_ -> pure (),
              poCeilingsCache = error "unused"
            }
    assetsLock <- newMVar ()
    overlayLock <- newMVar ()
    budget <- newWorkBudget 2
    ceilingsCache <- newMVar Nothing
    env0 <-
      mkTestApplyEnv
        gitOps
        planOps {poWorkBudget = budget, poCeilingsCache = ceilingsCache}
        ebuildRun
        unusedReleaseOps
        unusedVendorOps
        Nothing
        assetsLock
        overlayLock
    let env =
          env0
            { aeJobs = 2,
              aeFetcher = \src -> pure $ case src of
                Http {} -> Right (fetched (parseEbuildVersion "0.2.101"))
                GitHub "denoland" "deno" _ ->
                  Right (fetched (parseEbuildVersion "1.0.0"))
                _ -> Left "unexpected"
            }
    cfg <- mkDisabledProgressConfig
    outcomes <- applyOverlay cfg env overlayRoot entries Nothing
    let oks = [o | o@ApplySuccess {} <- outcomes]
    assertEq "two concurrent successes" 2 (length oks)
    peak <- readIORef maxInCritical
    assertEq "overlay commits serialized under lock" 1 peak
    assertTrue "no hard fail" (not (foldExitHardFail outcomes))

-- | GitMv residual soft/hard arms: EQ/GT soft-skip, dirty, fetch fail, target exists.
testGitMvResidualSoftHardDirty :: IO ()
testGitMvResidualSoftHardDirty =
  withSystemTempDirectory "mndz-gitmv-residual-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        planOps =
          PlanOps
            { poGentooTree = "/nonexistent/gentoo-tree",
              poListVersions = \_ -> pure (Left "unused"),
              poReleases = fullyReleased,
              poFetchGoMod = \_ -> pure (FileFailed "unused"),
              poWorkBudget = error "unused",
              poUnreadableLocalFails = True,
              poOnSkippedEbuilds = \_ -> pure (),
              poCeilingsCache = error "unused"
            }
        cleanGit =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
    assetsLock <- newMVar ()
    overlayLock <- newMVar ()
    budget <- newWorkBudget 1
    ceilingsCache <- newMVar Nothing
    -- Soft skip: already at latest (EQ)
    pathEq <- seedGitMvPkg overlayRoot "dev-lang" "deno-bin" "1.0.0"
    envEq0 <-
      mkTestApplyEnv
        cleanGit
        planOps {poWorkBudget = budget, poCeilingsCache = ceilingsCache}
        (\_ _ -> pure (Right ()))
        unusedReleaseOps
        unusedVendorOps
        Nothing
        assetsLock
        overlayLock
    let envEq =
          envEq0
            { aeFetcher = \_ -> pure (Right (fetched (parseEbuildVersion "1.0.0")))
            }
        entryEq =
          PackageEntry
            { peKey = mkPackageKey "dev-lang" "deno-bin",
              pePN = "deno-bin",
              peLocal = parseEbuildVersion "1.0.0",
              pePath = pathEq
            }
    outEq <- applyPackagePhase1 envEq overlayRoot entryEq
    case outEq of
      [ApplySoftSkip _ reason] ->
        assertTrue "EQ soft skip" ("already at latest" `T.isInfixOf` reason)
      other -> do
        hPutStrLn stderr ("EQ: expected soft skip, got " <> show other)
        exitFailure
    -- Soft skip: local ahead of upstream (GT)
    let envGt =
          envEq0
            { aeFetcher = \_ -> pure (Right (fetched (parseEbuildVersion "0.9.0")))
            }
    outGt <- applyPackagePhase1 envGt overlayRoot entryEq
    case outGt of
      [ApplySoftSkip _ reason] ->
        assertTrue "GT soft skip" ("ahead of upstream" `T.isInfixOf` reason)
      other -> do
        hPutStrLn stderr ("GT: expected soft skip, got " <> show other)
        exitFailure
    -- Fetch failure hard-fails
    let envFetch =
          envEq0
            { aeFetcher = \_ -> pure (Left "network down")
            }
    outFetch <- applyPackagePhase1 envFetch overlayRoot entryEq
    case outFetch of
      [ApplyHardFail _ msg _ _] ->
        assertTrue "fetch fail" ("fetch failed" `T.isInfixOf` msg)
      other -> do
        hPutStrLn stderr ("fetch: expected hard fail, got " <> show other)
        exitFailure
    -- Dirty involved paths
    pathDirty <- seedGitMvPkg overlayRoot "dev-util" "grok-build-bin" "0.2.99"
    let dirtyGit =
          cleanGit
            { goPathsDirty = \_ _ -> pure (Right True)
            }
    envDirty0 <-
      mkTestApplyEnv
        dirtyGit
        planOps {poWorkBudget = budget, poCeilingsCache = ceilingsCache}
        (\_ _ -> pure (Right ()))
        unusedReleaseOps
        unusedVendorOps
        Nothing
        assetsLock
        overlayLock
    let envDirty =
          envDirty0
            { aeFetcher = \_ -> pure (Right (fetched (parseEbuildVersion "0.2.101")))
            }
        entryDirty =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "grok-build-bin",
              pePN = "grok-build-bin",
              peLocal = parseEbuildVersion "0.2.99",
              pePath = pathDirty
            }
    outDirty <- applyPackagePhase1 envDirty overlayRoot entryDirty
    case outDirty of
      [ApplyHardFail _ msg _ _] ->
        assertTrue
          "dirty paths"
          ("dirty" `T.isInfixOf` msg)
      other -> do
        hPutStrLn stderr ("dirty: expected hard fail, got " <> show other)
        exitFailure
    -- Target ebuild already exists
    pathExists <- seedGitMvPkg overlayRoot "dev-lang" "deno-bin" "1.0.0"
    let pkgDirExists = takeDirectory pathExists
        targetName = "deno-bin-1.1.0.ebuild"
    TIO.writeFile (pkgDirExists </> targetName) "EAPI=8\n"
    writeMatchingCachesForPackage overlayRoot "dev-lang" "deno-bin" pkgDirExists
    envExists0 <-
      mkTestApplyEnv
        cleanGit
        planOps {poWorkBudget = budget, poCeilingsCache = ceilingsCache}
        (\_ _ -> pure (Right ()))
        unusedReleaseOps
        unusedVendorOps
        Nothing
        assetsLock
        overlayLock
    let envExists =
          envExists0
            { aeFetcher = \_ -> pure (Right (fetched (parseEbuildVersion "1.1.0")))
            }
        entryExists =
          PackageEntry
            { peKey = mkPackageKey "dev-lang" "deno-bin",
              pePN = "deno-bin",
              peLocal = parseEbuildVersion "1.0.0",
              pePath = pathExists
            }
    outExists <- applyPackagePhase1 envExists overlayRoot entryExists
    case outExists of
      [ApplyHardFail _ msg _ _] ->
        assertTrue
          "target exists"
          ("already exists" `T.isInfixOf` msg)
      other -> do
        hPutStrLn stderr ("exists: expected hard fail, got " <> show other)
        exitFailure

------------------------------------------------------------------------
-- Overlay atom-closure (wait / refuse / cycle / GitMv rename-away)
------------------------------------------------------------------------

emptyMutate :: MutateEnsure
emptyMutate =
  MutateEnsure
    { meFullPathKeys = [],
      meNodeGypBootstrap = Nothing,
      meImagePrerequisiteFailed = const (pure ()),
      meImageEnsure = \_ _ -> pure (Right ()),
      meDelayCommit = Nothing,
      meGateEnsureOnFiles = [],
      meRunEnsure = False
    }

hkKeyA :: PackageKey
hkKeyA = mkPackageKey "dev-util" "hk"

usageKeyA :: PackageKey
usageKeyA = mkPackageKey "dev-util" "usage"

bunKeyA :: PackageKey
bunKeyA = mkPackageKey "dev-lang" "bun-bin"

seedPkgEbuild ::
  FilePath ->
  T.Text ->
  T.Text ->
  T.Text ->
  T.Text ->
  IO FilePath
seedPkgEbuild overlayRoot cat pn ver body = do
  let pkgDir = overlayRoot </> T.unpack cat </> T.unpack pn
      name = T.unpack pn <> "-" <> T.unpack ver <> ".ebuild"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile (pkgDir </> name) body
  TIO.writeFile (pkgDir </> "Manifest") "DIST x 1\n"
  writeMatchingCachesForPackage overlayRoot cat pn pkgDir
  pure (pkgDir </> name)

entryOf :: PackageKey -> T.Text -> T.Text -> FilePath -> PackageEntry
entryOf key pn ver path =
  PackageEntry
    { peKey = key,
      pePN = pn,
      peLocal = parseEbuildVersion ver,
      pePath = path
    }

fakeManifestRun :: FilePath -> FilePath -> IO (Either T.Text ())
fakeManifestRun pkgDir name = do
  TIO.writeFile (pkgDir </> "Manifest") ("DIST " <> T.pack name <> " 1\n")
  pure (Right ())

planOpsUnused :: PlanOps
planOpsUnused =
  PlanOps
    { poGentooTree = "/nonexistent/gentoo-tree",
      poListVersions = \_ -> pure (Left "unused"),
      poReleases = fullyReleased,
      poFetchGoMod = \_ -> pure (FileFailed "unused"),
      poWorkBudget = error "unused",
      poUnreadableLocalFails = True,
      poOnSkippedEbuilds = \_ -> pure (),
      poCeilingsCache = error "unused"
    }

mkClosureEnv ::
  GitOps ->
  MultiHandle PackageKey ->
  Int ->
  MVar () ->
  IO ApplyEnv
mkClosureEnv gitOps mh jobs overlayLock = do
  assetsLock <- newMVar ()
  budget <- newWorkBudget jobs
  ceilingsCache <- newMVar Nothing
  env0 <-
    mkTestApplyEnv
      gitOps
      planOpsUnused {poWorkBudget = budget, poCeilingsCache = ceilingsCache}
      fakeManifestRun
      unusedReleaseOps
      unusedVendorOps
      Nothing
      assetsLock
      overlayLock
  pure env0 {aeJobs = jobs, aeMulti = mh, aeFetcher = \_ -> pure (Left "unused")}

runClosureApply ::
  ApplyEnv ->
  FilePath ->
  [PackageEntry] ->
  [PackagePlanResult] ->
  IO [ApplyOutcome]
runClosureApply env overlayRoot entries plans = do
  cfg <- mkDisabledProgressConfig
  pool <- newReadyPool noopMetrics (aeJobs env)
  applyOverlayFromPlan
    pool
    cfg
    env
    overlayRoot
    entries
    plans
    Map.empty
    (\_ _ _ -> pure [])
    emptyMutate

-- | What A waits for in 'runImageStall'.
data ImageBlocker
  = -- | A unit held until the shared image is ensured. G, which the image
    -- waits on, rolls back cleanly once refused.
    ImageWaiter
  | -- | As 'ImageWaiter', but G leaves its package directory changed.
    DirtyImageWaiter
  | -- | bun-bin, whose signed commit is delayed until the image is ensured.
    DelayedCommit
  | -- | A unit held until the image is ensured. The image waits only on
    -- another provider, which fails and rolls back cleanly. G is no image
    -- prerequisite; it asks for space while the image is being ensured.
    CleanProviderFailure
  deriving (Eq)

-- | A waits at its gate for B, B is held until the shared image is ensured,
-- and the image waits for G's work. G needs more space than is free, and
-- A's staging holds it. With @withRelease@, an independent unit D also
-- holds a claim and frees enough space once G is asking. Returns the
-- outcomes, the image prerequisite failures, and the failed providers each
-- image ensure was given.
runImageStall :: ImageBlocker -> Bool -> IO ([ApplyOutcome], [T.Text], [Set.Set PackageKey])
runImageStall blocker withRelease = withSystemTempDirectory "mndz-image-stall" $ \tmp -> do
  let overlay = tmp </> "overlay"
      workspace = tmp </> "work"
      bigFile = tmp </> "staged" </> "big"
      gKey = mkPackageKey "dev-lang" "deno-bin"
      aKey = hkKeyA
      failedKey = mkPackageKey "dev-util" "kiro-ide-bin"
      bKey = case blocker of
        DelayedCommit -> bunKeyA
        _ -> usageKeyA
      dKey = mkPackageKey "dev-util" "kiro-cli-bin"
      iKey = mkPackageKey "dev-lisp" "qlot"
      cleanFailure = blocker == CleanProviderFailure
      keys = [gKey, aKey, bKey, iKey] <> [dKey | withRelease] <> [failedKey | cleanFailure]
      seed key =
        let (cat, rest) = T.breakOn "/" (unPackageKey key)
            pn = T.drop 1 rest
         in entryOf key pn "1.0.0" <$> seedPkgEbuild overlay cat pn "1.0.0" "EAPI=8\nKEYWORDS=\"~amd64\"\n"
  entries <- mapM seed keys
  createDirectoryIfMissing True (overlay </> "distfiles")
  createDirectoryIfMissing True (takeDirectory bigFile)
  createDirectoryIfMissing True (workspace </> "dev-util" </> "hk")
  writeFile bigFile (replicate 50 'x')
  writeFile (workspace </> "dev-util" </> "hk" </> "kept") (replicate 40 'x')
  free <- newIORef (40 :: Integer)
  probed <- newEmptyMVar
  gAsking <- newIORef False
  gProbed <- newEmptyMVar
  let probe =
        DiskSpaceProbe
          { dspFreeBytes = \_ -> do
              void (tryPutMVar probed ())
              asking <- readIORef gAsking
              when asking (void (tryPutMVar gProbed ()))
              Right <$> readIORef free,
            dspDeviceId = const (pure (Right 1))
          }
      diskPlans = [unitPlan key ReusePath 0 0 | key <- [gKey, aKey] <> [dKey | withRelease]]
  admission <- assertRight "disk admission" =<< newDiskAdmission probe noopMetrics overlay overlay workspace diskPlans
  diskWait <- newIORef (\_ _ -> pure ())
  aRegistered <- newEmptyMVar
  bSettled <- newEmptyMVar
  dHolding <- newEmptyMVar
  ensureStarted <- newEmptyMVar
  gDirty <- newIORef False
  let passed = pure (GatePassed [] [])
      gate req
        | grKey req == aKey = do
            notify <- readIORef diskWait
            notify aKey (Set.singleton bKey)
            putMVar aRegistered ()
            readMVar bSettled
            notify aKey Set.empty
            -- Finishing frees the staging G is waiting for.
            when cleanFailure (writeIORef free 60)
            passed
        | grKey req == gKey = do
            -- Ask only once A holds its claim and waits, and D holds its own.
            readMVar aRegistered
            when withRelease (readMVar dHolding)
            when cleanFailure (readMVar ensureStarted)
            writeIORef gAsking True
            grStageCopy req bigFile (overlay </> "distfiles" </> "big") >>= \case
              Left err -> do
                when (blocker == DirtyImageWaiter) (writeIORef gDirty True)
                pure (GateFailed (GateFailure HeldGate err [] []))
              Right () -> passed
        | withRelease && grKey req == dKey = do
            putMVar dHolding ()
            readMVar probed
            writeIORef free 60
            passed
        | cleanFailure && grKey req == failedKey =
            pure (GateFailed (GateFailure HeldGate "boom" [] []))
        | otherwise = passed
      fakeGate =
        GateHandle
          { ghGate = gate,
            ghTerminal = \key -> when (key == bKey) (void (tryPutMVar bSettled ())),
            ghWireSlots = \_ _ -> pure (),
            ghWireDiskWait = writeIORef diskWait
          }
      gPaths = imageProviderPaths gKey
      git =
        GitOps
          { goIsWorkTree = const (pure True),
            goPathsDirty = \_ paths ->
              if any (`elem` gPaths) paths then Right <$> readIORef gDirty else pure (Right False),
            goAddAndCommit = \_ _ _ -> pure (Right ()),
            goPush = const (pure (Right ())),
            goRevParseHead = const (pure (Right "test-head")),
            goLastCommit = \_ _ -> pure (Right "test-head"),
            goCandidate = Nothing
          }
      plans = [PlanNeedsWork key (renameTo "1.1.0") | key <- keys]
  prerequisiteFailures <- newIORef []
  ensures <- newIORef []
  lock <- newMVar ()
  env <- mkClosureEnv git noopMultiHandle 5 lock
  cfg <- mkDisabledProgressConfig
  pool <- newReadyPool noopMetrics 5
  let mutate =
        emptyMutate
          { meFullPathKeys = case blocker of
              DelayedCommit -> []
              _ -> [bKey],
            meDelayCommit = case blocker of
              DelayedCommit -> Just bKey
              _ -> Nothing,
            meRunEnsure = blocker == DelayedCommit,
            meGateEnsureOnFiles = if cleanFailure then [failedKey] else [gKey],
            meImagePrerequisiteFailed = \err -> modifyIORef' prerequisiteFailures (err :),
            -- With a clean provider failure, the image is ensured only once G
            -- has asked for space and been evaluated.
            meImageEnsure = \failed _ -> do
              modifyIORef' ensures (failed :)
              when cleanFailure (putMVar ensureStarted () >> readMVar gProbed)
              pure (Right ())
          }
  result <-
    race
      (threadDelay 10_000_000)
      ( applyOverlayFromPlan
          pool
          cfg
          env {aeGate = fakeGate, aeDiskAdmission = Just admission}
          overlay
          entries
          plans
          Map.empty
          (\_ _ _ -> pure [])
          mutate
      )
  case result of
    Left () -> fail "disk waiter was never admitted or refused"
    Right outcomes -> (,,) outcomes <$> readIORef prerequisiteFailures <*> readIORef ensures

hardFailOf :: PackageKey -> [ApplyOutcome] -> Maybe T.Text
hardFailOf key outcomes = listToMaybe [msg | ApplyHardFail k msg _ _ <- outcomes, k == key]

succeededKeys :: [ApplyOutcome] -> [T.Text]
succeededKeys outcomes = sort [unPackageKey k | ApplySuccess k _ _ <- outcomes]

-- | G is refused for the stall and rolled back. That is a clean provider
-- failure: the image is ensured without G and its waiter runs.
testImageStall :: IO ()
testImageStall = do
  (outcomes, prerequisite, ensures) <- runImageStall ImageWaiter False
  let gKey = mkPackageKey "dev-lang" "deno-bin"
  case hardFailOf gKey outcomes of
    Just msg ->
      mapM_
        (\piece -> assertTrue (T.unpack piece <> " in " <> T.unpack msg) (piece `T.isInfixOf` msg))
        [ "disk admission stalled for dev-lang/deno-bin needed by the materialize image, dev-util/usage, dev-util/hk",
          "retained 40 bytes (dev-util/hk 40 bytes)"
        ]
    Nothing -> fail ("the gate key did not fail: " <> show outcomes)
  assertEq "no image prerequisite failure" [] prerequisite
  assertEq "the image is ensured without G" [Set.singleton gKey] ensures
  assertEq
    "the image waiter, A and the independent package complete"
    (sort (map unPackageKey [usageKeyA, hkKeyA, mkPackageKey "dev-lisp" "qlot"]))
    (succeededKeys outcomes)

-- | G is refused for the stall and leaves its package directory changed:
-- the image is not ensured and its waiter fails without starting.
testDirtyImageStall :: IO ()
testDirtyImageStall = do
  (outcomes, prerequisite, ensures) <- runImageStall DirtyImageWaiter False
  let gKey = mkPackageKey "dev-lang" "deno-bin"
  assertTrue "G fails with the stall" (maybe False ("disk admission stalled" `T.isInfixOf`) (hardFailOf gKey outcomes))
  case hardFailOf usageKeyA outcomes of
    Just msg -> do
      assertTrue ("waiter names G and its path: " <> T.unpack msg) ("needs dev-lang/deno-bin" `T.isInfixOf` msg && "dev-lang/deno-bin" `T.isInfixOf` msg)
      assertTrue ("waiter does not copy the stall: " <> T.unpack msg) (not ("disk admission stalled" `T.isInfixOf` msg))
    Nothing -> fail ("the image waiter did not fail: " <> show outcomes)
  assertEq "one image prerequisite failure" 1 (length [() | err <- prerequisite, "needs dev-lang/deno-bin" `T.isInfixOf` err])
  assertEq "the image is not ensured" [] ensures
  assertEq "A and the independent package complete" (sort (map unPackageKey [hkKeyA, mkPackageKey "dev-lisp" "qlot"])) (succeededKeys outcomes)

testDelayedCommitStall :: IO ()
testDelayedCommitStall = do
  (outcomes, prerequisite, ensures) <- runImageStall DelayedCommit False
  let gKey = mkPackageKey "dev-lang" "deno-bin"
  case hardFailOf gKey outcomes of
    Just msg ->
      assertTrue
        ("the chain names the delayed commit in " <> T.unpack msg)
        ("dev-lang/deno-bin needed by the materialize image, dev-lang/bun-bin, dev-util/hk" `T.isInfixOf` msg)
    Nothing -> fail ("the gate key did not fail: " <> show outcomes)
  assertEq "no image prerequisite failure" [] prerequisite
  assertEq "the image is ensured without G" [Set.singleton gKey] ensures
  assertEq
    "the delayed commit, A and the independent package complete"
    (sort (map unPackageKey [bunKeyA, hkKeyA, mkPackageKey "dev-lisp" "qlot"]))
    (succeededKeys outcomes)

-- | A provider fails and rolls back cleanly while G waits for space. The
-- image is still to be ensured, and it and its waiter still count as able
-- to progress: G keeps waiting and is admitted once A finishes, instead of
-- being refused.
testCleanProviderFailureKeepsImage :: IO ()
testCleanProviderFailureKeepsImage = do
  (outcomes, prerequisite, ensures) <- runImageStall CleanProviderFailure False
  let failedKey = mkPackageKey "dev-util" "kiro-ide-bin"
  assertEq "no image prerequisite failure" [] prerequisite
  assertEq "the image is ensured without the failed provider" [Set.singleton failedKey] ensures
  assertTrue "the failing provider keeps its own outcome" (maybe False ("boom" `T.isInfixOf`) (hardFailOf failedKey outcomes))
  assertEq "G was not refused" Nothing (hardFailOf (mkPackageKey "dev-lang" "deno-bin") outcomes)
  assertEq
    "G, the image waiter, A and the independent package complete"
    (sort (map unPackageKey [mkPackageKey "dev-lang" "deno-bin", usageKeyA, hkKeyA, mkPackageKey "dev-lisp" "qlot"]))
    (succeededKeys outcomes)

testImageStallRelease :: IO ()
testImageStallRelease = do
  (outcomes, prerequisite, ensures) <- runImageStall ImageWaiter True
  assertTrue ("no hard fail: " <> show outcomes) (not (foldExitHardFail outcomes))
  assertEq "no prerequisite failure" [] prerequisite
  assertEq "the image is ensured once" [Set.empty] ensures
  assertEq "every unit completed" 5 (length [() | ApplySuccess {} <- outcomes])

-- | How the image provider's unit goes in 'runProviderSettle'.
data ProviderGate
  = ProviderPasses
  | -- | Its gate fails and the hold rolls it back.
    ProviderFailsClean
  | -- | Its gate fails and the hold cannot save, so its changes stay.
    ProviderFailsDirty
  | -- | It is not admitted to run (its setup failed); its paths are clean.
    ProviderMissing
  | -- | Not admitted to run, and its paths differ from HEAD.
    ProviderMissingDirty
  deriving (Eq)

data SettleCase = SettleCase
  { scJobs :: Int,
    scProvider :: PackageKey,
    scGate :: ProviderGate,
    -- | The provider is bun-bin with its commit delayed until ensure.
    scDelayed :: Bool,
    -- | node-gyp's bootstrap image result, when it has one.
    scBootstrap :: Maybe (Either T.Text String),
    -- | Full-path units waiting for the final image.
    scWaiters :: [PackageKey],
    -- | Bun consumers withheld on bun-bin.
    scWithheld :: [PackageKey]
  }

settleCase :: PackageKey -> ProviderGate -> [PackageKey] -> SettleCase
settleCase provider gate waiters = SettleCase 4 provider gate False Nothing waiters []

data SettleRun = SettleRun
  { srOutcomes :: [ApplyOutcome],
    -- | Failed providers each image ensure was given.
    srEnsures :: [Set.Set PackageKey],
    srPrerequisite :: [T.Text],
    -- | Keys a held entry was requested for.
    srHeld :: [PackageKey],
    -- | @gate start@, @gate end@, @ensure@ and @commit@ in order.
    srEvents :: [T.Text]
  }

providerDiagnostic :: T.Text
providerDiagnostic = "smoke: prefix lane failed"

-- | One image provider and the units around it through the scheduler, with
-- every other gate passing.
runProviderSettle :: SettleCase -> IO SettleRun
runProviderSettle sc = withSystemTempDirectory "mndz-provider-settle" $ \overlay -> do
  let provider = scProvider sc
      runs = scGate sc `notElem` [ProviderMissing, ProviderMissingDirty]
      keys = [provider | runs] <> scWaiters sc <> scWithheld sc
      seed key =
        let (cat, rest) = T.breakOn "/" (unPackageKey key)
            pn = T.drop 1 rest
         in entryOf key pn "1.0.0" <$> seedPkgEbuild overlay cat pn "1.0.0" "EAPI=8\nKEYWORDS=\"~amd64\"\n"
  entries <- mapM seed keys
  dirty <- newIORef (scGate sc == ProviderMissingDirty)
  held <- newIORef []
  events <- newIORef []
  ensures <- newIORef []
  prerequisite <- newIORef []
  let note event = atomicModifyIORef' events (\seen -> (seen <> [event], ()))
      gate req
        | grKey req == provider = do
            note ("gate start " <> unPackageKey provider)
            -- Long enough for an image released too early to start.
            threadDelay 50_000
            note ("gate end " <> unPackageKey provider)
            case scGate sc of
              ProviderFailsClean -> failed
              ProviderFailsDirty -> writeIORef dirty True >> failed
              _ -> pure (GatePassed [] [])
        | otherwise = pure (GatePassed [] [])
      failed = pure (GateFailed (GateFailure HeldGate providerDiagnostic [] []))
      fakeGate =
        GateHandle
          { ghGate = gate,
            ghTerminal = \_ -> pure (),
            ghWireSlots = \_ _ -> pure (),
            ghWireDiskWait = \_ -> pure ()
          }
      providerPaths = imageProviderPaths provider
      git =
        GitOps
          { goIsWorkTree = const (pure True),
            goPathsDirty = \_ paths ->
              if any (`elem` providerPaths) paths then Right <$> readIORef dirty else pure (Right False),
            goAddAndCommit = \_ paths _ -> note ("commit " <> T.pack (unwords paths)) >> pure (Right ()),
            goPush = const (pure (Right ())),
            goRevParseHead = const (pure (Right "test-head")),
            goLastCommit = \_ _ -> pure (Right "test-head"),
            goCandidate = Nothing
          }
      hold req = do
        modifyIORef' held (<> [hrKey req])
        stuck <- readIORef dirty
        pure $
          if stuck
            then Left "could not save held entry; changes remain in the overlay"
            else Right ("/held/" <> T.unpack (unPackageKey (hrKey req)))
      plans = [PlanNeedsWork key (renameTo "1.1.0") | key <- keys]
  lock <- newMVar ()
  env <- mkClosureEnv git noopMultiHandle (scJobs sc) lock
  cfg <- mkDisabledProgressConfig
  pool <- newReadyPool noopMetrics (scJobs sc)
  let mutate =
        emptyMutate
          { meFullPathKeys = scWaiters sc,
            meDelayCommit = if scDelayed sc then Just provider else Nothing,
            meRunEnsure = True,
            meGateEnsureOnFiles = [provider],
            meNodeGypBootstrap = pure <$> scBootstrap sc,
            meImagePrerequisiteFailed = \err -> modifyIORef' prerequisite (<> [err]),
            meImageEnsure = \failedProviders _ -> do
              note "ensure"
              modifyIORef' ensures (<> [failedProviders])
              pure (Right ())
          }
  result <-
    race
      (threadDelay 10_000_000)
      ( applyOverlayFromPlan
          pool
          cfg
          env {aeGate = fakeGate, aeHold = hold}
          overlay
          entries
          plans
          Map.empty
          (\_ _ _ -> pure [])
          mutate
      )
  case result of
    Left () -> fail "the scheduler did not finish"
    Right outcomes ->
      SettleRun outcomes
        <$> readIORef ensures
        <*> readIORef prerequisite
        <*> readIORef held
        <*> readIORef events

nodeGypKeyA :: PackageKey
nodeGypKeyA = mkPackageKey "dev-build" "node-gyp"

qlotKeyA :: PackageKey
qlotKeyA = mkPackageKey "dev-lisp" "qlot"

-- | Cargo-only, Go and Npm units that wait for the final image.
nodeGypWaiters :: [PackageKey]
nodeGypWaiters = [mkPackageKey "dev-util" "cargo-update", mkPackageKey "dev-db" "dolt", mkPackageKey "dev-util" "openspec"]

-- | node-gyp is held and rolled back; the image is ensured from its HEAD
-- version and the waiters run on their own evidence.
testNodeGypCleanFailureWaitersRun :: Int -> IO ()
testNodeGypCleanFailureWaitersRun jobs = do
  run <- runProviderSettle (settleCase nodeGypKeyA ProviderFailsClean nodeGypWaiters) {scJobs = jobs}
  case hardFailOf nodeGypKeyA (srOutcomes run) of
    Just msg -> do
      assertTrue ("node-gyp keeps its diagnostic: " <> T.unpack msg) (providerDiagnostic `T.isInfixOf` msg)
      assertTrue ("node-gyp keeps its held entry: " <> T.unpack msg) ("held in /held/dev-build/node-gyp" `T.isInfixOf` msg)
    Nothing -> fail ("node-gyp did not fail: " <> show (srOutcomes run))
  assertEq "the image is ensured once without node-gyp" [Set.singleton nodeGypKeyA] (srEnsures run)
  assertEq "no image prerequisite failure" [] (srPrerequisite run)
  assertEq "every waiter succeeds" (sort (map unPackageKey nodeGypWaiters)) (succeededKeys (srOutcomes run))
  assertEq "only node-gyp is held" [nodeGypKeyA] (srHeld run)
  assertEq
    "the image waits for node-gyp's outcome"
    ["gate start dev-build/node-gyp", "gate end dev-build/node-gyp", "ensure"]
    (filter (\e -> not ("commit" `T.isPrefixOf` e)) (srEvents run))

testQlotCleanFailureSbclWaiterRuns :: IO ()
testQlotCleanFailureSbclWaiterRuns = do
  let autolith = mkPackageKey "dev-util" "autolith"
  run <- runProviderSettle (settleCase qlotKeyA ProviderFailsClean [autolith])
  assertTrue "qlot fails with its own diagnostic" (maybe False (providerDiagnostic `T.isInfixOf`) (hardFailOf qlotKeyA (srOutcomes run)))
  assertEq "the image is ensured without qlot" [Set.singleton qlotKeyA] (srEnsures run)
  assertEq "Autolith succeeds" [unPackageKey autolith] (succeededKeys (srOutcomes run))

-- | node-gyp's hold cannot save, so its changes stay: the image is not
-- ensured, and each waiter fails on its own without a held entry.
testNodeGypDirtyFailureBlocksWaiters :: IO ()
testNodeGypDirtyFailureBlocksWaiters = do
  run <- runProviderSettle (settleCase nodeGypKeyA ProviderFailsDirty nodeGypWaiters)
  assertTrue "node-gyp fails with its own diagnostic" (maybe False (providerDiagnostic `T.isInfixOf`) (hardFailOf nodeGypKeyA (srOutcomes run)))
  assertEq "the image is not ensured" [] (srEnsures run)
  for_ nodeGypWaiters $ \waiter ->
    case hardFailOf waiter (srOutcomes run) of
      Just msg -> do
        let has piece = piece `T.isInfixOf` msg
        assertTrue ("names node-gyp and says not started: " <> T.unpack msg) (has "not started" && has "needs dev-build/node-gyp")
        assertTrue ("names node-gyp's paths: " <> T.unpack msg) (all (has . T.pack) (imageProviderPaths nodeGypKeyA))
        assertTrue ("no provider diagnostic: " <> T.unpack msg) (not (has providerDiagnostic))
        assertTrue ("no held path: " <> T.unpack msg) (not (has "held in") && not (has "held entry"))
      Nothing -> fail ("waiter " <> show waiter <> " did not fail: " <> show (srOutcomes run))
  assertEq "the waiters' message is the image prerequisite failure" 1 (length (srPrerequisite run))
  assertEq "no held entry for waiters" [nodeGypKeyA] (srHeld run)

-- | node-gyp's bootstrap image fails before node-gyp changes anything.
testNodeGypBootstrapFailureSettlesClean :: IO ()
testNodeGypBootstrapFailureSettlesClean = do
  run <- runProviderSettle (settleCase nodeGypKeyA ProviderPasses nodeGypWaiters) {scBootstrap = Just (Left "bootstrap image failed")}
  assertTrue "node-gyp fails with the bootstrap error" (maybe False ("bootstrap image failed" `T.isInfixOf`) (hardFailOf nodeGypKeyA (srOutcomes run)))
  assertEq "the image is ensured without node-gyp" [Set.singleton nodeGypKeyA] (srEnsures run)
  assertEq "every waiter succeeds" (sort (map unPackageKey nodeGypWaiters)) (succeededKeys (srOutcomes run))

-- | node-gyp could not start (its setup failed). It settles through the
-- same check: clean lets the image proceed, dirty fails the waiters.
testMissingNodeGypSettles :: IO ()
testMissingNodeGypSettles = do
  clean <- runProviderSettle (settleCase nodeGypKeyA ProviderMissing nodeGypWaiters) {scBootstrap = Just (Right "unused")}
  assertEq "clean: the image is ensured without node-gyp" [Set.singleton nodeGypKeyA] (srEnsures clean)
  assertEq "clean: every waiter succeeds" (sort (map unPackageKey nodeGypWaiters)) (succeededKeys (srOutcomes clean))
  stuck <- runProviderSettle (settleCase nodeGypKeyA ProviderMissingDirty nodeGypWaiters) {scBootstrap = Just (Right "unused")}
  assertEq "dirty: the image is not ensured" [] (srEnsures stuck)
  for_ nodeGypWaiters $ \waiter ->
    assertTrue
      ("dirty: waiter names node-gyp: " <> show (srOutcomes stuck))
      (maybe False ("needs dev-build/node-gyp" `T.isInfixOf`) (hardFailOf waiter (srOutcomes stuck)))

-- | bun-bin's gate precedes the image, and its delayed commit follows ensure.
testBunGatePrecedesImage :: IO ()
testBunGatePrecedesImage = do
  run <- runProviderSettle (settleCase bunKeyA ProviderPasses [hkKeyA]) {scDelayed = True}
  let events = srEvents run
      position event = lookup event (zip events [0 :: Int ..])
      bunCommit = listToMaybe [i | (e, i) <- zip events [0 ..], "commit" `T.isPrefixOf` e, "dev-lang/bun-bin" `T.isInfixOf` e]
  assertEq "the image is ensured with no failed provider" [Set.empty] (srEnsures run)
  assertTrue ("gate ends before ensure: " <> show events) (position "gate end dev-lang/bun-bin" < position "ensure")
  assertTrue ("commit follows ensure: " <> show events) (isJust bunCommit && position "ensure" < bunCommit)
  assertEq "bun-bin and the waiter succeed" (sort (map unPackageKey [bunKeyA, hkKeyA])) (succeededKeys (srOutcomes run))

-- | bun-bin's gate fails: the image is ensured from bun-bin at HEAD, and the
-- consumers withheld on it still fail as for any provider failure.
testBunGateFailureEnsuresAndCascades :: IO ()
testBunGateFailureEnsuresAndCascades = do
  let opencode = mkPackageKey "dev-util" "opencode"
  run <- runProviderSettle (settleCase bunKeyA ProviderFailsClean [hkKeyA]) {scDelayed = True, scWithheld = [opencode]}
  assertEq "the image is ensured without bun-bin" [Set.singleton bunKeyA] (srEnsures run)
  assertTrue "bun-bin is held" (maybe False ("held in /held/dev-lang/bun-bin" `T.isInfixOf`) (hardFailOf bunKeyA (srOutcomes run)))
  assertEq "withheld consumer cascades" (Just (overlayProviderCascadeMessage bunKeyA)) (hardFailOf opencode (srOutcomes run))
  assertEq "the image waiter succeeds" [unPackageKey hkKeyA] (succeededKeys (srOutcomes run))
  assertTrue "no bun-bin commit" (not (any (\e -> "commit" `T.isPrefixOf` e && "dev-lang/bun-bin" `T.isInfixOf` e) (srEvents run)))

testQueuedWriter :: IO ()
testQueuedWriter = withSystemTempDirectory "mndz-queued-write" $ \overlay -> do
  let seed pn =
        entryOf (mkPackageKey "dev-util" pn) pn "1.0.0"
          <$> seedPkgEbuild overlay "dev-util" pn "1.0.0" "EAPI=8\nKEYWORDS=\"~amd64\"\n"
  entries <- mapM seed ["usage", "hk"]
  -- Release the overlay only after both manifests run. A writer that keeps
  -- the sole execution slot while waiting for egencache deadlocks here.
  lock <- newEmptyMVar
  manifests <- newIORef (0 :: Int)
  let git =
        GitOps
          { goIsWorkTree = const (pure True),
            goPathsDirty = \_ _ -> pure (Right False),
            goAddAndCommit = \_ _ _ -> pure (Right ()),
            goPush = const (pure (Right ())),
            goRevParseHead = const (pure (Right "test-head")),
            goLastCommit = \_ _ -> pure (Right "test-head"),
            goCandidate = Nothing
          }
      manifest dir name = do
        n <- atomicModifyIORef' manifests (\count -> (count + 1, count + 1))
        when (n == 2) (putMVar lock ())
        fakeManifestRun dir name
      plans = [PlanNeedsWork (peKey entry) (renameTo "1.1.0") | entry <- entries]
  env <- mkClosureEnv git noopMultiHandle 1 lock
  result <- race (threadDelay 5_000_000) (runClosureApply env {aeEbuildRunner = const manifest} overlay entries plans)
  case result of
    Left () -> fail "overlay lock waiter occupied the only execution slot"
    Right outcomes -> assertEq "both units completed" 2 (length [() | ApplySuccess {} <- outcomes])

testKnownProviderDiskOrder :: IO ()
testKnownProviderDiskOrder = withSystemTempDirectory "mndz-disk-provider" $ \overlay -> do
  let seed key pn =
        entryOf key pn "1.0.0"
          <$> seedPkgEbuild overlay "dev-util" pn "1.0.0" "EAPI=8\nKEYWORDS=\"~amd64\"\n"
  consumer <- seed hkKeyA "hk"
  provider <- seed usageKeyA "usage"
  TIO.appendFile (overlay </> "metadata/md5-cache/dev-util/hk-1.0.0") "RDEPEND=dev-util/usage\n"
  manifests <- newIORef []
  lock <- newMVar ()
  let git =
        GitOps
          { goIsWorkTree = const (pure True),
            goPathsDirty = \_ _ -> pure (Right False),
            goAddAndCommit = \_ _ _ -> pure (Right ()),
            goPush = const (pure (Right ())),
            goRevParseHead = const (pure (Right "test-head")),
            goLastCommit = \_ _ -> pure (Right "test-head"),
            goCandidate = Nothing
          }
      manifest dir name = do
        modifyIORef' manifests (name :)
        fakeManifestRun dir name
      entries = [consumer, provider]
      plans = [PlanNeedsWork (peKey entry) (renameTo "1.1.0") | entry <- entries]
      diskPlans = [unitPlan (peKey entry) GitMvFetch 0 60 | entry <- entries]
      probe = DiskSpaceProbe (const (pure (Right 100))) (const (pure (Right 1)))
  admitted <- assertRight "disk admission" =<< newDiskAdmission probe noopMetrics overlay overlay overlay diskPlans
  env <- mkClosureEnv git noopMultiHandle 1 lock
  result <- race (threadDelay 5_000_000) (runClosureApply env {aeEbuildRunner = const manifest, aeDiskAdmission = Just admitted} overlay entries plans)
  case result of
    Left () -> fail "provider and consumer stalled with one slot"
    Right outcomes -> assertEq "both units completed" 2 (length [() | ApplySuccess {} <- outcomes])
  assertEq "provider admitted first" ["usage-1.1.0.ebuild", "hk-1.1.0.ebuild"] . reverse =<< readIORef manifests

testAtomClosureWaitUsageBeforeHk :: IO ()
testAtomClosureWaitUsageBeforeHk =
  withSystemTempDirectory "mndz-atom-wait-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
    usagePath <-
      seedPkgEbuild
        overlayRoot
        "dev-util"
        "usage"
        "6.6.1"
        "EAPI=8\n"
    hkPath <-
      seedPkgEbuild
        overlayRoot
        "dev-util"
        "hk"
        "1.0.0"
        "EAPI=8\nRDEPEND=\"=dev-util/usage-6.8.0\"\n"
    commits <- newIORef ([] :: [T.Text])
    overlayLock <- newMVar ()
    let gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ msg -> do
                atomicModifyIORef' commits (\xs -> (msg : xs, ()))
                pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
    env <- mkClosureEnv gitOps noopMultiHandle 1 overlayLock
    let entries =
          [ entryOf usageKeyA "usage" "6.6.1" usagePath,
            entryOf hkKeyA "hk" "1.0.0" hkPath
          ]
        plans =
          [ PlanNeedsWork hkKeyA (renameTo "1.1.0"),
            PlanNeedsWork usageKeyA (renameTo "6.8.0")
          ]
    raced <-
      race
        (threadDelay 15_000_000)
        (runClosureApply env overlayRoot entries plans)
    case raced of
      Left () -> do
        hPutStrLn stderr "atom-closure wait deadlock under jobs=1"
        exitFailure
      Right outcomes -> do
        msgs <- reverse <$> readIORef commits
        assertTrue
          "usage committed"
          (any ("dev-util/usage: 6.8.0" `T.isInfixOf`) msgs)
        assertTrue
          "hk committed"
          (any ("dev-util/hk: 1.1.0" `T.isInfixOf`) msgs)
        let idx p = [i | (i, m) <- zip [0 :: Int ..] msgs, p `T.isInfixOf` m]
        case (idx "dev-util/usage: 6.8.0", idx "dev-util/hk: 1.1.0") of
          (u : _, h : _) ->
            assertTrue "usage commit before hk overlay commit" (u < h)
          _ -> do
            hPutStrLn stderr ("commit order missing: " <> show msgs)
            exitFailure
        assertTrue "no hard fail" (not (foldExitHardFail outcomes))
        usageNew <-
          doesFileExist (overlayRoot </> "dev-util" </> "usage" </> "usage-6.8.0.ebuild")
        hkNew <-
          doesFileExist (overlayRoot </> "dev-util" </> "hk" </> "hk-1.1.0.ebuild")
        assertTrue "usage renamed" usageNew
        assertTrue "hk renamed" hkNew

testAtomClosureRefuseNoExpand :: IO ()
testAtomClosureRefuseNoExpand =
  withSystemTempDirectory "mndz-atom-refuse-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
    usagePath <-
      seedPkgEbuild overlayRoot "dev-util" "usage" "6.6.1" "EAPI=8\n"
    hkPath <-
      seedPkgEbuild
        overlayRoot
        "dev-util"
        "hk"
        "1.0.0"
        "EAPI=8\nRDEPEND=\"=dev-util/usage-6.8.0\"\n"
    overlayLock <- newMVar ()
    let gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
    env <- mkClosureEnv gitOps noopMultiHandle 1 overlayLock
    let entries = [entryOf hkKeyA "hk" "1.0.0" hkPath]
        plans = [PlanNeedsWork hkKeyA (renameTo "1.1.0")]
    outcomes <- runClosureApply env overlayRoot entries plans
    case [m | ApplyHardFail k m _ _ <- outcomes, k == hkKeyA] of
      (msg : _) -> do
        assertTrue "names usage" ("dev-util/usage" `T.isInfixOf` msg)
        assertTrue "names atom" ("=dev-util/usage-6.8.0" `T.isInfixOf` msg)
      [] -> do
        hPutStrLn stderr ("expected hk refuse, got " <> show outcomes)
        exitFailure
    usageStill <- doesFileExist usagePath
    hkOld <- doesFileExist hkPath
    usageNew <-
      doesFileExist (overlayRoot </> "dev-util" </> "usage" </> "usage-6.8.0.ebuild")
    hkNew <-
      doesFileExist (overlayRoot </> "dev-util" </> "hk" </> "hk-1.1.0.ebuild")
    assertTrue "usage not applied" (usageStill && not usageNew)
    assertTrue "hk not mutated" (hkOld && not hkNew)

testAtomClosureUnversionedNoWait :: IO ()
testAtomClosureUnversionedNoWait =
  withSystemTempDirectory "mndz-atom-nowait-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
    usagePath <-
      seedPkgEbuild overlayRoot "dev-util" "usage" "6.6.1" "EAPI=8\n"
    hkPath <-
      seedPkgEbuild
        overlayRoot
        "dev-util"
        "hk"
        "1.0.0"
        "EAPI=8\nRDEPEND=\"dev-util/usage\"\n"
    waits <- newIORef ([] :: [(PackageKey, T.Text)])
    overlayLock <- newMVar ()
    let gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
        mh =
          noopMultiHandle
            { mhWaitAt = \k _ reason ->
                atomicModifyIORef' waits (\xs -> ((k, reason) : xs, ()))
            }
    env <- mkClosureEnv gitOps mh 2 overlayLock
    let entries =
          [ entryOf usageKeyA "usage" "6.6.1" usagePath,
            entryOf hkKeyA "hk" "1.0.0" hkPath
          ]
        plans =
          [ PlanNeedsWork hkKeyA (renameTo "1.1.0"),
            PlanNeedsWork usageKeyA (renameTo "6.8.0")
          ]
    outcomes <- runClosureApply env overlayRoot entries plans
    waited <- readIORef waits
    assertTrue
      "hk did not wait on usage"
      (not (any (\(k, _) -> k == hkKeyA) waited))
    assertTrue "no hard fail" (not (foldExitHardFail outcomes))
    hkNew <-
      doesFileExist (overlayRoot </> "dev-util" </> "hk" </> "hk-1.1.0.ebuild")
    assertTrue "hk overlay-wrote" hkNew

testAtomClosureProviderFail :: IO ()
testAtomClosureProviderFail =
  withSystemTempDirectory "mndz-atom-pfail-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
    usagePath <-
      seedPkgEbuild overlayRoot "dev-util" "usage" "6.6.1" "EAPI=8\n"
    hkPath <-
      seedPkgEbuild
        overlayRoot
        "dev-util"
        "hk"
        "1.0.0"
        "EAPI=8\nRDEPEND=\"=dev-util/usage-6.8.0\"\n"
    overlayLock <- newMVar ()
    let gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ paths ->
                pure $
                  Right (any (\p -> "usage" `T.isInfixOf` T.pack p) paths),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
    env <- mkClosureEnv gitOps noopMultiHandle 1 overlayLock
    let entries =
          [ entryOf usageKeyA "usage" "6.6.1" usagePath,
            entryOf hkKeyA "hk" "1.0.0" hkPath
          ]
        plans =
          [ PlanNeedsWork hkKeyA (renameTo "1.1.0"),
            PlanNeedsWork usageKeyA (renameTo "6.8.0")
          ]
    raced <-
      race
        (threadDelay 15_000_000)
        (runClosureApply env overlayRoot entries plans)
    case raced of
      Left () -> do
        hPutStrLn stderr "provider-fail wait deadlock"
        exitFailure
      Right outcomes -> do
        case [m | ApplyHardFail k m _ _ <- outcomes, k == hkKeyA] of
          (msg : _) ->
            assertTrue "hk names usage" ("dev-util/usage" `T.isInfixOf` msg)
          [] -> do
            hPutStrLn stderr ("expected hk hard-fail, got " <> show outcomes)
            exitFailure
        hkNew <-
          doesFileExist (overlayRoot </> "dev-util" </> "hk" </> "hk-1.1.0.ebuild")
        assertTrue "hk not overlay-mutated" (not hkNew)

testAtomClosureWaitCycle :: IO ()
testAtomClosureWaitCycle =
  withSystemTempDirectory "mndz-atom-cycle-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
    usagePath <-
      seedPkgEbuild
        overlayRoot
        "dev-util"
        "usage"
        "6.6.1"
        "EAPI=8\nRDEPEND=\"=dev-util/hk-1.1.0\"\n"
    hkPath <-
      seedPkgEbuild
        overlayRoot
        "dev-util"
        "hk"
        "1.0.0"
        "EAPI=8\nRDEPEND=\"=dev-util/usage-6.8.0\"\n"
    overlayLock <- newMVar ()
    let gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
    env <- mkClosureEnv gitOps noopMultiHandle 2 overlayLock
    let entries =
          [ entryOf usageKeyA "usage" "6.6.1" usagePath,
            entryOf hkKeyA "hk" "1.0.0" hkPath
          ]
        plans =
          [ PlanNeedsWork hkKeyA (renameTo "1.1.0"),
            PlanNeedsWork usageKeyA (renameTo "6.8.0")
          ]
    raced <-
      race
        (threadDelay 15_000_000)
        (runClosureApply env overlayRoot entries plans)
    case raced of
      Left () -> do
        hPutStrLn stderr "cycle wait deadlock"
        exitFailure
      Right outcomes -> do
        let hards = [m | ApplyHardFail k m _ _ <- outcomes, k `elem` [hkKeyA, usageKeyA]]
        assertTrue "both involved hard-fail" (length hards >= 2)
        assertTrue
          "names cycle"
          (any ("cycle" `T.isInfixOf`) hards)
        hkNew <-
          doesFileExist (overlayRoot </> "dev-util" </> "hk" </> "hk-1.1.0.ebuild")
        usageNew <-
          doesFileExist (overlayRoot </> "dev-util" </> "usage" </> "usage-6.8.0.ebuild")
        assertTrue "neither mutated" (not hkNew && not usageNew)

testAtomClosureBunBinAddKeepPin :: IO ()
testAtomClosureBunBinAddKeepPin =
  withSystemTempDirectory "mndz-atom-addkeep-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
    bunPath <-
      seedPkgEbuild overlayRoot "dev-lang" "bun-bin" "1.3.14" "EAPI=8\nSLOT=\"0\"\n"
    _ <-
      seedPkgEbuild
        overlayRoot
        "dev-util"
        "opencode"
        "1.18.29"
        "EAPI=8\nBDEPEND=\"=dev-lang/bun-bin-1.3.14\"\n"
    overlayLock <- newMVar ()
    let gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
    env <- mkClosureEnv gitOps noopMultiHandle 1 overlayLock
    let entries = [entryOf bunKeyA "bun-bin" "1.3.14" bunPath]
        plans = [PlanNeedsWork bunKeyA (renameTo "1.4.2")]
    outcomes <- runClosureApply env overlayRoot entries plans
    assertTrue "no hard fail" (not (foldExitHardFail outcomes))
    oldStill <- doesFileExist bunPath
    newExists <-
      doesFileExist (overlayRoot </> "dev-lang" </> "bun-bin" </> "bun-bin-1.4.2.ebuild")
    assertTrue "1.3.14 stays" oldStill
    assertTrue "1.4.2 added" newExists
    oldBody <- TIO.readFile bunPath
    newBody <-
      TIO.readFile (overlayRoot </> "dev-lang" </> "bun-bin" </> "bun-bin-1.4.2.ebuild")
    assertTrue "old is pin slot" ("SLOT=\"1.3.14\"" `T.isInfixOf` oldBody)
    assertTrue "new is SLOT 0" ("SLOT=\"0\"" `T.isInfixOf` newBody)

testAtomClosureRenameAwayPin :: IO ()
testAtomClosureRenameAwayPin =
  withSystemTempDirectory "mndz-atom-renpin-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
    usagePath <-
      seedPkgEbuild overlayRoot "dev-util" "usage" "6.6.1" "EAPI=8\n"
    _ <-
      seedPkgEbuild
        overlayRoot
        "dev-util"
        "hk"
        "1.0.0"
        "EAPI=8\nRDEPEND=\"=dev-util/usage-6.6.1\"\n"
    overlayLock <- newMVar ()
    let gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
    env <- mkClosureEnv gitOps noopMultiHandle 1 overlayLock
    let entries = [entryOf usageKeyA "usage" "6.6.1" usagePath]
        plans = [PlanNeedsWork usageKeyA (renameTo "6.8.0")]
    outcomes <- runClosureApply env overlayRoot entries plans
    case [m | ApplyHardFail k m _ _ <- outcomes, k == usageKeyA] of
      (msg : _) ->
        assertTrue "rename-away names atom" ("=dev-util/usage-6.6.1" `T.isInfixOf` msg)
      [] -> do
        hPutStrLn stderr ("expected usage rename-away fail, got " <> show outcomes)
        exitFailure
    oldStill <- doesFileExist usagePath
    newExists <-
      doesFileExist (overlayRoot </> "dev-util" </> "usage" </> "usage-6.8.0.ebuild")
    assertTrue "old PV remains" oldStill
    assertTrue "not renamed" (not newExists)

testAtomClosureUnreadableConsumer :: IO ()
testAtomClosureUnreadableConsumer =
  withSystemTempDirectory "mndz-atom-unreadable-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
    usagePath <-
      seedPkgEbuild overlayRoot "dev-util" "usage" "6.6.1" "EAPI=8\n"
    hkPath <-
      seedPkgEbuild
        overlayRoot
        "dev-util"
        "hk"
        "1.0.0"
        "EAPI=8\nRDEPEND=\"dev-util/usage\"\n"
    removeFile hkPath
    callProcess "ln" ["-s", hkPath <> ".missing", hkPath]
    overlayLock <- newMVar ()
    let gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
    env <- mkClosureEnv gitOps noopMultiHandle 1 overlayLock
    let entries = [entryOf usageKeyA "usage" "6.6.1" usagePath]
        plans = [PlanNeedsWork usageKeyA (renameTo "6.8.0")]
    outcomes <- runClosureApply env overlayRoot entries plans
    case [m | ApplyHardFail k m _ _ <- outcomes, k == usageKeyA] of
      (msg : _) ->
        assertTrue "hard-fail names the missing ebuild" (T.pack hkPath `T.isInfixOf` msg)
      [] -> do
        hPutStrLn stderr ("expected usage hard-fail, got " <> show outcomes)
        exitFailure
    oldStill <- doesFileExist usagePath
    newExists <-
      doesFileExist (overlayRoot </> "dev-util" </> "usage" </> "usage-6.8.0.ebuild")
    assertTrue "provider ebuild not renamed" (oldStill && not newExists)

testAtomClosureRenameAwayGe :: IO ()
testAtomClosureRenameAwayGe =
  withSystemTempDirectory "mndz-atom-renge-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
    bunPath <-
      seedPkgEbuild overlayRoot "dev-lang" "bun-bin" "1.1.0" "EAPI=8\n"
    _ <-
      seedPkgEbuild
        overlayRoot
        "dev-util"
        "ralph-tui"
        "1.0.0"
        "EAPI=8\nBDEPEND=\">=dev-lang/bun-bin-1.1.0\"\n"
    overlayLock <- newMVar ()
    let gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
    env <- mkClosureEnv gitOps noopMultiHandle 1 overlayLock
    let entries = [entryOf bunKeyA "bun-bin" "1.1.0" bunPath]
        plans = [PlanNeedsWork bunKeyA (renameTo "1.2.0")]
    outcomes <- runClosureApply env overlayRoot entries plans
    assertTrue "no hard fail" (not (foldExitHardFail outcomes))
    newExists <-
      doesFileExist (overlayRoot </> "dev-lang" </> "bun-bin" </> "bun-bin-1.2.0.ebuild")
    assertTrue "renamed" newExists
