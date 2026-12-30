{-# LANGUAGE OverloadedStrings #-}

-- | Integration (and light Unit) coverage for Update.Apply.Materialize /
-- applyDepsAndAssets across npm, bun, and cargo — injectable Ops only.
module Test.Materialize
  ( unitTests,
    integrationTests,
    mkDepsPlanOps,
    mkMatEnv,
    cleanGitOps,
    opencodeEbuildBody,
    releaseDepsOnlyOpencode,
    releaseMissing,
    recordingMulti,
    expectHardFail,
    expectSuccess,
    unusedGoMod,
    unusedNpm,
    unusedBun,
    unusedCargo,
    fakeNpmSuccessOps,
    fakeBunSuccessOps,
    fakeCargoSuccessOps,
  )
where

import CLI.Jobs (newWorkBudget)
import CLI.Progress (MultiHandle (..), noopMultiHandle)
import Control.Concurrent.MVar (modifyMVar_, newMVar)
import Control.Monad (forM_, void, when)
import Data.ByteString qualified as BS
import Data.Containers.ListUtils (nubOrd)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isSuffixOf)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Text.IO qualified as TIO
import Metrics.Core (noopMetrics)
import Overlay.Version (EbuildVersion, parseEbuildVersion, renderPV)
import System.Directory (createDirectoryIfMissing, doesFileExist, listDirectory)
import System.Exit (exitFailure)
import System.FilePath (takeBaseName, takeDirectory, takeExtension, takeFileName, (</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Temp (withSystemTempDirectory)
import System.Process (callProcess, readProcess)
import Test.Assert (assertEq, assertRight, assertTrue)
import Test.Git (withSigningRepo)
import Test.Support (dualArchGoCeilings, everyArchitectureStays, fullyReleased, listTagged, mkTestApplyEnv, nearlyFull, onlyKeywords, plentyOfSpace, printedLines, reusedReleases, sidecarsDirty, unusedReleaseOps, unusedVendorOps, writeMatchingCachesForPackage)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Apply
  ( ApplyEnv (..),
    DepsWork (..),
    HoldRequest (..),
    OutcomeCounts (..),
    PublishControl (..),
    applyPackagePhase1,
    outcomeCounts,
  )
import Update.Apply.Errors
  ( ApplyUnitError (..),
    applyUnitErrorMessage,
  )
import Update.Apply.TestSupport
  ( ObservableSet (..),
    WriteSource (..),
    applyDepsAndAssetsFromPlan,
    fullPathMaterializeSteps,
    orderNeedPlannedUnits,
    overlayAfterAssets,
    reusedTail,
    validateCandidateClosure,
  )
import Update.Assets.Hash (digestSHA512, hashBytes, writeSidecars)
import Update.Assets.Layout
  ( SidecarPaths (..),
    cratesTarballName,
    depsTarballName,
    localAssets,
    rustyV8SidecarPaths,
    rustyV8SnapshotBasename,
  )
import Update.Assets.Release
  ( ReleaseAsset (..),
    ReleaseCleanup (..),
    ReleaseFailure (..),
    ReleaseInfo (..),
    ReleaseMeta (..),
    ReleaseOps (..),
  )
import Update.Bun.Cache (BunCacheOps (..), BunPackagingMode (..))
import Update.Cargo.Crates (CargoOps (..))
import Update.Check (PackageEntry (..))
import Update.Deps.Plan (BunProbe (..), DepsPlanOps (..), minimumBunProbe)
import Update.Gate (GateFailure (..), GateHandle (..), GateIdentity (..), GateRequest (..), GateResult (..), passThroughGate)
import Update.Git (GitOps (..), OverlayCandidate (..))
import Update.Go.Lanes (PlannedEbuild (..), RuntimeLanePlan (..), planFromTargets)
import Update.Go.ModFetch (GoModKey (..))
import Update.Go.Plan (PlanOps (..))
import Update.Go.Vendor (VendorOps (..))
import Update.Held (GateRunRecord (..), HeldReason (..), ReleaseRecord (..))
import Update.Npm.Cache (NpmCacheOps (..), NpmEngines (..))
import Update.Process (productionCommandRunner)
import Update.Requirement (Requirement (..))
import Update.Runtime.Ceilings (RuntimeCeilings (..))
import Update.Types (ApplyOutcome (..), ArchitectureChange (..), EcosystemSpec (..), PackageKey, SuccessLine (..), UpdateSource (..), fetched, mkPackageKey)
import Update.UpstreamFile (UpstreamFile (..))

unitTests :: TestTree
unitTests =
  testGroup
    "Materialize"
    [ testCase "npm soft-skip when plan already matches" testNpmSoftSkip,
      testCase "bun soft-skip when plan already matches" testBunSoftSkip,
      testCase "cargo soft-skip when plan already matches" testCargoSoftSkip,
      testCase "npm builder failure hard-fails materialize" testNpmBuilderHardFail,
      testCase "too little free space at admission runs nothing" testNoSpaceAtAdmission,
      testCase "orderNeedPlannedUnits missing before content-fix" testOrderNeedMissingBeforeContentFix,
      testCase "orderNeedPlannedUnits content-fix-only ascending PV" testOrderNeedContentFixOnlyAscending,
      testCase "missing template path hard-fails without IOException" testMissingTemplateHardFail
    ]

integrationTests :: TestTree
integrationTests =
  testGroup
    "Materialize"
    [ testCase "npm full-path applyDepsAndAssets success" testNpmFullPathSuccess,
      testCase "npm reuse-path apply success" testNpmReusePathSuccess,
      testCase "bun full-path applyDepsAndAssets success" testBunFullPathSuccess,
      testCase "bun reuse-path apply success" testBunReusePathSuccess,
      testCase "Bun Reuse Names A Failed Lookup" testBunReuseLookupFails,
      testCase "A Version Whose Requirement Cannot Be Read Is Not Built" testUnreadableNotBuilt,
      testCase "opencode deps-only full path" testOpencodeDepsOnlyFullPath,
      testCase "opencode arm64 build is part of the install step" testOpencodeArm64Progress,
      testCase "opencode is installed and built for the ebuild's folder" testOpencodeFolderFollowsEbuild,
      testCase "opencode failed arm64 build publishes nothing" testOpencodeArm64BuildFails,
      testCase "opencode deps-only reuse path" testOpencodeDepsOnlyReusePath,
      testCase "opencode extra models.json does not block reuse" testOpencodeExtraModelsReuse,
      testCase "a packaging fix keeps the assets revision" testAssetsRevKept,
      testCase "a new version drops the assets revision" testAssetsRevDropped,
      testCase "an ebuild with an assets revision needs no work" testAssetsRevAdequate,
      testCase "an assets revision that is no revision suffix fails" testAssetsRevMalformed,
      testCase "opencode bun-exact rewrite on apply" testOpencodeBunExactRewriteApply,
      testCase "opencode missing compile cwd hard-fails" testOpencodeMissingCompileCwdHardFails,
      testCase "opencode missing build.ts hard-fails" testOpencodeMissingBuildTsHardFails,
      testCase "opencode donor cd is not rewritten" testOpencodeDonorCdNotRewritten,
      testGroup
        "an opencode ebuild that breaks during the run is named"
        [ testCase "before the layout check" (testOpencodeUnreadable True),
          testCase "before the write" (testOpencodeUnreadable False)
        ],
      testCase "cargo full-path applyDepsAndAssets success" testCargoFullPathSuccess,
      testCase "assets target_commitish is sidecar SHA not later HEAD" testTargetCommitishSidecarSha,
      testCase "codex same-pin reuses rusty-v8 and publishes crates" testCodexSamePinReusesRustyV8,
      testCase "codex missing pin harvests rusty-v8 release" testCodexPinChangeHarvestsRustyV8,
      testCase "codex harvest stages both distfiles and publishes after the gate" (testCodexHarvestGated False),
      testCase "codex secondary upload failure records both releases" (testCodexHarvestGated True),
      testCase "hk full-path does not harvest rusty-v8" testHkDoesNotHarvestRustyV8,
      testCase "codex crates tag without rusty-v8 is not partial" testCodexCratesTagWithoutRustyV8NotPartial,
      testCase "cargo full-path staging crates then crates pack" testCargoFullPathStagingStatus,
      testCase "cargo reuse-path apply success" (testCargoReusePath False),
      testCase "cargo reuse rejects conflicting literal before write" (testCargoReusePath True),
      testCase "craft reuse: release packed before vendoring hard-fails" (testCraftReuseLayout False Nothing),
      testCase "craft reuse: vendored release is reused" (testCraftReuseLayout True Nothing),
      testCase "craft reuse: pinned release without language data hard-fails" (testCraftReuseLayout True (Just [])),
      testCase "craft reuse: pinned release writes its languages" (testCraftReuseLayout True (Just ["de", "zh-hant"])),
      testCase "craft app without CRAFT_LANGS is not a gap" testCraftNoLangsNotAGap,
      testCase "cargo harvest above ceiling hard-fails before write" testCargoHarvestAboveCeilingNoWrite,
      testCase "npm full-path materialize progress sequence" testNpmFullPathProgressSequence,
      testCase "go residual applyDepsAndAssets full path" testGoResidualApplyDepsAndAssets,
      testCase "plan fail hard-fails apply" testMaterializePlanFail,
      testCase "missing assets-path hard-fails" testMaterializeMissingAssetsPath,
      testCase "missing github token hard-fails" testMaterializeMissingToken,
      testCase "prune extras on full success" testMaterializePruneExtras,
      testCase "provider-first prune keeps committed pin and converges on a later update" (testMaterializePruneKeepsExactPin ProviderFirst),
      testCase "consumer-first prune can remove the last unpinned provider version" (testMaterializePruneKeepsExactPin ConsumerFirst),
      testCase "failed consumer leaves the committed pin in force" (testMaterializePruneKeepsExactPin ConsumerFailed),
      testCase "held consumer leaves the committed pin in force" (testMaterializePruneKeepsExactPin ConsumerHeld),
      testCase "interrupt during prune preparation holds the deletion" testMaterializePruneInterrupt,
      testCase "prune gates a separate deletion candidate after the PV commit" (testMaterializePruneGate PruneGatePasses),
      testCase "failed prune gate is held and leaves the PV commit intact" (testMaterializePruneGate PruneGateFails),
      testCase "prune commit accepts an identical tree after HEAD advances empty" (testMaterializePruneGate PruneHeadEmpty),
      testCase "prune commit is signed when HEAD advances only in unobserved packages" (testMaterializePruneGate PruneHeadMoved),
      testCase "prune is re-gated once and then held when its gate goes stale twice" (testMaterializePruneGate PruneHeadStale),
      testCase "sidecar SHA512 mismatch hard-fails reuse" testMaterializeSidecarMismatch
    ]

------------------------------------------------------------------------
-- Ceilings / DepsPlanOps helpers (mirror Test.CheckPlan)
------------------------------------------------------------------------

dualArchCeilings :: T.Text -> Maybe T.Text -> Maybe T.Text -> RuntimeCeilings
dualArchCeilings atom plain tilde =
  let base = dualArchGoCeilings plain tilde
   in base {rcAtom = atom}

nodeCeilings :: RuntimeCeilings
nodeCeilings = dualArchCeilings "net-libs/nodejs" (Just "20.0.0") (Just "22.0.0")

bunCeilings :: RuntimeCeilings
bunCeilings = dualArchCeilings "dev-lang/bun-bin" (Just "1.1.0") (Just "1.2.0")

rustCeilings :: RuntimeCeilings
rustCeilings = dualArchCeilings "dev-lang/rust|rust-bin" (Just "1.80.0") (Just "1.85.0")

goCeilings :: RuntimeCeilings
goCeilings = dualArchCeilings "dev-lang/go" (Just "1.26.3") (Just "1.26.5")

sbclCeilings :: RuntimeCeilings
sbclCeilings = dualArchCeilings "dev-lisp/sbcl" (Just "2.6.2") (Just "2.6.6")

mkDepsPlanOps ::
  (UpdateSource -> IO (Either T.Text [EbuildVersion])) ->
  (GoModKey -> IO UpstreamFile) ->
  (T.Text -> T.Text -> IO (Either T.Text NpmEngines)) ->
  (T.Text -> T.Text -> T.Text -> T.Text -> IO (Either T.Text (Requirement BunProbe))) ->
  (T.Text -> T.Text -> T.Text -> T.Text -> Maybe FilePath -> IO UpstreamFile) ->
  Maybe FilePath ->
  IO DepsPlanOps
mkDepsPlanOps listVers fetchGo fetchNpm fetchBun fetchCargo mOverlay = do
  budget <- newWorkBudget 4
  goCache <- newMVar (Just goCeilings)
  nodeCache <- newMVar (Just nodeCeilings)
  bunCache <- newMVar (Just bunCeilings)
  rustCache <- newMVar (Just rustCeilings)
  sbclCache <- newMVar (Just sbclCeilings)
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
        dpoFetchGoMod = fetchGo,
        dpoFetchNpmEngines = fetchNpm,
        dpoFetchBunEngines = fetchBun,
        dpoFetchCargoToml = fetchCargo,
        dpoFetchRustToolchain = \_ _ _ _ _ -> pure FileMissing,
        dpoFetchSbclVersion = \_ _ _ _ -> pure (FileFailed "sbcl.version unused"),
        dpoWorkBudget = budget,
        dpoGoCeilingsCache = goCache,
        dpoNodeCeilingsCache = nodeCache,
        dpoBunCeilingsCache = bunCache,
        dpoRustCeilingsCache = rustCache,
        dpoSbclCeilingsCache = sbclCache,
        dpoOverlayRoot = mOverlay,
        dpoReadEbuildRule = everyArchitectureStays,
        dpoFetchFile = \_ _ _ _ -> pure FileMissing,
        dpoProbeUvSync = \_ _ _ _ _ -> pure (Left "uv sync probe unused")
      }

listFixed :: [T.Text] -> UpdateSource -> IO (Either T.Text [EbuildVersion])
listFixed vers _ = pure (Right (map parseEbuildVersion vers))

unusedGoMod :: GoModKey -> IO UpstreamFile
unusedGoMod _ = pure (FileFailed "go.mod unused")

unusedNpm :: T.Text -> T.Text -> IO (Either T.Text NpmEngines)
unusedNpm _ _ = pure (Left "npm engines unused")

unusedBun :: T.Text -> T.Text -> T.Text -> T.Text -> IO (Either T.Text (Requirement BunProbe))
unusedBun _ _ _ _ = pure (Left "bun engines unused")

unusedCargo ::
  T.Text ->
  T.Text ->
  T.Text ->
  T.Text ->
  Maybe FilePath ->
  IO UpstreamFile
unusedCargo _ _ _ _ _ = pure (FileFailed "cargo toml unused")

------------------------------------------------------------------------
-- Fake eco builders
------------------------------------------------------------------------

-- | Shared tarball payload so hashFile / Manifest digests stay aligned.
npmAssetBytes :: BS.ByteString
npmAssetBytes = encodeUtf8 "npm-deps-tarball-bytes"

bunAssetBytes :: BS.ByteString
bunAssetBytes = encodeUtf8 "bun-deps-tarball-bytes"

cargoAssetBytes :: BS.ByteString
cargoAssetBytes = encodeUtf8 "crates-tarball-bytes"

goAssetBytes :: BS.ByteString
goAssetBytes = encodeUtf8 "vendor-go-residual-bytes"

fakeNpmSuccessOps :: NpmCacheOps
fakeNpmSuccessOps =
  NpmCacheOps
    { ncoHostNodeVersion = pure (Right "22.0.0"),
      ncoNpmPack = \_pkg _pv workDir -> do
        let tgz = workDir </> "pkg.tgz"
        BS.writeFile tgz "packed"
        pure (Right tgz),
      ncoNpmInstallCache = \_tgz _cache -> pure (Right ()),
      ncoTarXz = \_work _entry outPath -> do
        BS.writeFile outPath npmAssetBytes
        pure (Right ())
    }

fakeBunSuccessOps :: BunCacheOps
fakeBunSuccessOps =
  BunCacheOps
    { bcoClone = \_url _tag dest -> do
        createDirectoryIfMissing True dest
        TIO.writeFile (dest </> "bun.lock") "{}"
        pure (Right ()),
      bcoHostBunVersion = pure (Right "1.2.0"),
      -- Materialize a minimal install tree so InstallTree packaging (opencode)
      -- can collect node_modules; BunCache mode ignores these paths when packing.
      bcoBunInstall = \_mode cloneDir _cache -> do
        createDirectoryIfMissing True (cloneDir </> "node_modules" </> "dep")
        pure (Right ()),
      bcoCheckArm64 = \_pv _folder _cache _scratch -> pure (Left "only opencode is built for arm64"),
      bcoTarXz = \_work _entries outPath -> do
        BS.writeFile outPath bunAssetBytes
        pure (Right ()),
      bcoFreeBytes = plentyOfSpace
    }

fakeCargoSuccessOps :: CargoOps
fakeCargoSuccessOps =
  CargoOps
    { coClone = \_url _tag dest -> do
        createDirectoryIfMissing True dest
        TIO.writeFile (dest </> "Cargo.lock") "# lock\n"
        TIO.writeFile
          (dest </> "Cargo.toml")
          "[package]\nname = \"pkg\"\nrust-version = \"1.85.0\"\n"
        pure (Right ()),
      coFetchUnpackCrate = \_pn _pv _dist _src ->
        pure (Left "should not fetch published crate"),
      coGenerateLockfile = \_ ->
        pure (Left "should not generate lockfile"),
      coPycargoebuild = \ebuildPath _lockRoot _outPath _dist -> do
        body <- TIO.readFile ebuildPath
        TIO.writeFile ebuildPath (body <> "\n# pycargoebuild\n")
        pure (Right ()),
      coPackCrates = \_preArchive onStage onArchive _lock _dist _stage outPath -> do
        onStage 1
        onArchive
        BS.writeFile outPath cargoAssetBytes
        pure (Right ()),
      coCloneRecursiveSubmodules = \_ _ _ ->
        pure (Left "rusty_v8 clone should not run"),
      coPackTree = \_ _ ->
        pure (Left "rusty_v8 pack should not run"),
      coVendorGit = \_ _ -> pure (Right ()),
      coCheckVendored = \_ _ -> pure (Right ()),
      coFreeBytes = plentyOfSpace
    }

------------------------------------------------------------------------
-- Shared git / ebuild / release helpers
------------------------------------------------------------------------

cleanGitOps :: GitOps
cleanGitOps =
  GitOps
    { goIsWorkTree = \_ -> pure True,
      goPathsDirty = sidecarsDirty,
      goAddAndCommit = \_ _ _ -> pure (Right ()),
      goPush = \_ -> pure (Right ()),
      goRevParseHead = \_ -> pure (Right "test-head"),
      goLastCommit = \_ _ -> pure (Right "test-head"),
      goCandidate = Nothing
    }

-- | Ebuild runner that writes a DIST line matching the ebuild basename + kind.
-- e.g. openspec-2.0.0.ebuild + "-deps.tar.xz" → openspec-2.0.0-deps.tar.xz
manifestRunner ::
  FilePath ->
  T.Text ->
  BS.ByteString ->
  FilePath ->
  FilePath ->
  IO (Either T.Text ())
manifestRunner pkgDir kindSuffix assetBytes _pkg name = do
  let base = T.pack (takeBaseName name)
      tarballName = base <> kindSuffix
      digests = hashBytes assetBytes
  TIO.writeFile
    (pkgDir </> "Manifest")
    ( "DIST "
        <> tarballName
        <> " 1 SHA512 "
        <> digestSHA512 digests
        <> "\n"
    )
  pure (Right ())

depsKind :: T.Text
depsKind = "-deps.tar.xz"

cratesKind :: T.Text
cratesKind = "-crates.tar.xz"

vendorKind :: T.Text
vendorKind = "-vendor.tar.xz"

releaseMissing :: ReleaseOps
releaseMissing =
  ReleaseOps
    { roGetReleaseByTag = \_ _ _ -> pure (Right Nothing),
      roDownloadAsset = \_ _ -> pure (Left "should not download"),
      roCreateReleaseWithAssets = \_ _ -> pure (Right ())
    }

-- | Release exists for any tag; asset name is @tag <> kindSuffix@.
releaseFound :: T.Text -> BS.ByteString -> ReleaseOps
releaseFound kindSuffix assetBytes =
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
                        { raName = tag <> kindSuffix,
                          raBrowserDownloadUrl = "https://example/" <> tag,
                          raSize = Nothing
                        }
                    ]
                },
      roDownloadAsset = \_url dest -> do
        BS.writeFile dest assetBytes
        pure (Right ()),
      roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "should not create on reuse"))
    }

recordingMulti :: IORef [T.Text] -> MultiHandle PackageKey
recordingMulti events =
  let logEv e = atomicModifyIORef' events (\es -> (e : es, ()))
   in MultiHandle
        { mhStopRows = pure (),
          mhHolding = \_ -> pure (),
          mhStopping = \_ -> pure (),
          mhWaitingOn = \_ -> pure (),
          mhStart = \_ -> pure (),
          mhReopen = \_ -> pure (),
          mhWaitAt = \_ _ _ -> pure (),
          mhStatusAt = \_ version name -> do
            logEv ("at:" <> fromMaybe "-" version <> ":" <> name)
            logEv ("status:" <> name),
          mhSteps = \_ n -> logEv ("steps:" <> T.pack (show n)),
          mhComplete = \_ name -> logEv ("step:" <> name),
          mhSuccess = \_ -> pure (),
          mhSkip = \_ _ -> pure (),
          mhFail = \_ _ -> pure (),
          mhMetrics = noopMetrics
        }

-- | Build ApplyEnv with injectable deps + eco ops (overrides mkTestApplyEnv defaults).
mkMatEnv ::
  GitOps ->
  FilePath ->
  FilePath ->
  EbuildRunnerLike ->
  ReleaseOps ->
  DepsPlanOps ->
  NpmCacheOps ->
  BunCacheOps ->
  CargoOps ->
  VendorOps ->
  Maybe (MultiHandle PackageKey) ->
  IO ApplyEnv
mkMatEnv gitOps assetsRoot _overlayRoot ebuildRun releaseOps depsOps npmOps bunOps cargoOps vendorOps mMh = do
  assetsLock <- newMVar ()
  overlayLock <- newMVar ()
  budget <- newWorkBudget 2
  ceilingsCache <- newMVar Nothing
  let planOps =
        PlanOps
          { poGentooTree = dpoGentooTree depsOps,
            poListVersions = dpoListVersions depsOps,
            poReleases = dpoReleases depsOps,
            poFetchGoMod = dpoFetchGoMod depsOps,
            poWorkBudget = budget,
            poUnreadableLocalFails = True,
            poOnSkippedEbuilds = \_ -> pure (),
            poCeilingsCache = ceilingsCache
          }
  env0 <-
    mkTestApplyEnv
      gitOps
      planOps
      ebuildRun
      releaseOps
      vendorOps
      (Just assetsRoot)
      assetsLock
      overlayLock
  pure $
    env0
      { aeDepsPlanOps = depsOps,
        aeNpmCacheOps = npmOps,
        aeBunCacheOps = bunOps,
        aeCargoOps = cargoOps,
        aeCargoCommits = mempty,
        aeCargoGitLocks = mempty,
        aeCraftLanguagePins = mempty,
        aeMulti = fromMaybe (aeMulti env0) mMh
      }

type EbuildRunnerLike = FilePath -> FilePath -> IO (Either T.Text ())

expectSuccess :: String -> [ApplyOutcome] -> IO ()
expectSuccess label outcomes =
  case outcomes of
    [ApplySuccess {}] -> pure ()
    other -> do
      hPutStrLn stderr (label <> ": expected ApplySuccess, got " <> show other)
      exitFailure

expectSoftSkip :: String -> T.Text -> [ApplyOutcome] -> IO ()
expectSoftSkip label needle outcomes =
  case outcomes of
    [ApplySoftSkip _ reason] ->
      assertTrue (label <> " reason") (needle `T.isInfixOf` reason)
    other -> do
      hPutStrLn stderr (label <> ": expected SoftSkip, got " <> show other)
      exitFailure

expectHardFail :: String -> T.Text -> [ApplyOutcome] -> IO ()
expectHardFail label needle outcomes =
  case outcomes of
    [ApplyHardFail _ msg _ _] ->
      assertTrue (label <> " message") (needle `T.isInfixOf` msg)
    other -> do
      hPutStrLn stderr (label <> ": expected HardFail, got " <> show other)
      exitFailure

------------------------------------------------------------------------
-- Multi-PV unit order + missing template hard-fail
------------------------------------------------------------------------

planned :: EbuildVersion -> PlannedEbuild
planned pv = PlannedEbuild {pePV = pv, peKeywords = ["~amd64"], peLanes = [], peArchitectures = Nothing}

-- | Missing newer PV before content-fix of older local PV.
testOrderNeedMissingBeforeContentFix :: IO ()
testOrderNeedMissingBeforeContentFix = do
  let older = parseEbuildVersion "0.82.0"
      newer = parseEbuildVersion "0.88.0"
      local = [older]
      -- Input deliberately content-fix-first (today's PV-only sort order).
      input = [planned older, planned newer]
      ordered = orderNeedPlannedUnits local input
  assertEq
    "missing newer PV before content-fix older"
    [newer, older]
    (map pePV ordered)

-- | Content-fix-only multi-PV keeps ascending PV order.
testOrderNeedContentFixOnlyAscending :: IO ()
testOrderNeedContentFixOnlyAscending = do
  let pvLow = parseEbuildVersion "0.10.0"
      pvHigh = parseEbuildVersion "0.20.0"
      local = [pvLow, pvHigh]
      input = [planned pvHigh, planned pvLow]
      ordered = orderNeedPlannedUnits local input
  assertEq
    "content-fix-only ascending PV"
    [pvLow, pvHigh]
    (map pePV ordered)

-- | Missing template/donor path → ApplyHardFail, not uncaught IOException.
testMissingTemplateHardFail :: IO ()
testMissingTemplateHardFail =
  withSystemTempDirectory "mndz-missing-template-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "crush"
        pn = "crush" :: T.Text
        targetVer = parseEbuildVersion "0.88.0"
        missingPath = pkgDir </> "crush-0.82.0-r4.ebuild"
        key = mkPackageKey "dev-util" "crush"
        entry =
          PackageEntry
            { peKey = key,
              pePN = pn,
              peLocal = parseEbuildVersion "0.82.0",
              pePath = missingPath
            }
        digests = hashBytes (encodeUtf8 "unused")
    createDirectoryIfMissing True pkgDir
    createDirectoryIfMissing True assetsRoot
    -- Package dir exists but has no ebuilds; pePath is absent on disk.
    depsOps <-
      mkDepsPlanOps
        (listFixed ["0.88.0"])
        unusedGoMod
        npmEngines
        unusedBun
        unusedCargo
        (Just overlayRoot)
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (\_ _ -> pure (Right ()))
        unusedReleaseOps
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    outcome <-
      overlayAfterAssets
        env
        overlayRoot
        entry
        (Go Nothing)
        (onlyKeywords ["~amd64"])
        []
        targetVer
        [("crush-0.88.0-vendor.tar.xz", digests)]
        (Just "1.26.5")
        (WriteSource Nothing Nothing (localAssets []))
        Nothing
        []
        Nothing
        Nothing
        reusedTail
    case outcome of
      ApplyHardFail k msg _ _ -> do
        assertEq "hard-fail key" key k
        assertEq
          "structured missing-donor message"
          ( applyUnitErrorMessage
              (ApplyMissingDonorTemplate key (renderPV targetVer) missingPath)
          )
          msg
      other -> do
        hPutStrLn stderr ("expected ApplyHardFail, got: " <> show other)
        exitFailure

------------------------------------------------------------------------
-- Ebuild donors
------------------------------------------------------------------------

npmEbuildBody :: T.Text -> T.Text -> T.Text
npmEbuildBody keywords bdepend =
  T.unlines
    [ "EAPI=8",
      "DESCRIPTION=\"openspec test\"",
      "BDEPEND=\"" <> bdepend <> "\"",
      "KEYWORDS=\"" <> keywords <> "\"",
      "SRC_URI=\"https://registry.npmjs.org/@fission-ai/openspec/-/openspec-${PV}.tgz\"",
      "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/openspec-${PV}/openspec-${PV}-deps.tar.xz\""
    ]

bunEbuildBody :: T.Text -> T.Text -> T.Text
bunEbuildBody keywords bdepend =
  T.unlines
    [ "EAPI=8",
      "DESCRIPTION=\"ralph-tui test\"",
      "BDEPEND=\"" <> bdepend <> "\"",
      "KEYWORDS=\"" <> keywords <> "\"",
      "SRC_URI=\"https://github.com/subsy/ralph-tui/archive/v${PV}.tar.gz\"",
      "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/ralph-tui-${PV}/ralph-tui-${PV}-deps.tar.xz\""
    ]

opencodeEbuildBody :: T.Text -> T.Text -> T.Text
opencodeEbuildBody keywords bdepend =
  opencodeEbuildBodyWithCwd keywords bdepend "packages/cli" "bun-1.1.0"

opencodeEbuildBodyWithCwd :: T.Text -> T.Text -> T.Text -> T.Text -> T.Text
opencodeEbuildBodyWithCwd keywords bdepend cwd bunCmd =
  T.unlines
    [ "EAPI=8",
      "inherit shell-completion",
      "DESCRIPTION=\"opencode test\"",
      "BDEPEND=\"" <> bdepend <> "\"",
      "RDEPEND=\"sys-apps/ripgrep\"",
      "KEYWORDS=\"" <> keywords <> "\"",
      "SRC_URI=\"https://github.com/anomalyco/opencode/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
      "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/opencode-${PV}/opencode-${PV}-deps.tar.xz\"",
      "src_compile() {",
      "\tcd " <> cwd <> " || die",
      "\t" <> bunCmd <> " --bun ./script/build.ts --single --skip-install --skip-ripgrep || die",
      "}",
      "src_test() {",
      "\tcd " <> cwd <> " || die",
      "\t" <> bunCmd <> " test --timeout 30000 --only-failures || die",
      "}"
    ]

fakeBunOpencodeOps :: BunCacheOps
fakeBunOpencodeOps =
  fakeBunSuccessOps
    { bcoClone = \_url _tag dest -> do
        createDirectoryIfMissing True dest
        TIO.writeFile (dest </> "bun.lock") "{}"
        createDirectoryIfMissing True (dest </> "packages" </> "cli" </> "script")
        TIO.writeFile (dest </> "packages" </> "cli" </> "script" </> "build.ts") "// build\n"
        pure (Right ()),
      bcoCheckArm64 = \_pv _folder _cache _scratch -> pure (Right ())
    }

cargoEbuildBody :: T.Text -> T.Text -> T.Text
cargoEbuildBody keywords msrv =
  T.unlines
    [ "EAPI=8",
      "inherit cargo",
      "DESCRIPTION=\"hk test\"",
      "RUST_MIN_VER=\"" <> msrv <> "\"",
      "KEYWORDS=\"" <> keywords <> "\"",
      "SRC_URI=\"https://github.com/jdx/hk/archive/v${PV}.tar.gz\"",
      "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/hk-${PV}/hk-${PV}-crates.tar.xz\"",
      "CRATES=\"\""
    ]

goEbuildBody :: T.Text -> T.Text -> T.Text
goEbuildBody keywords goAtom =
  T.unlines
    [ "EAPI=8",
      "inherit go-module",
      "BDEPEND=\"" <> goAtom <> "\"",
      "KEYWORDS=\"" <> keywords <> "\"",
      "SRC_URI=\"https://example/a-${PV}.tar.gz\"",
      "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/crush-${PV}/crush-${PV}-vendor.tar.xz\""
    ]

-- | Tilde dual-arch keywords (overlay tilde-only policy; any lane membership).
kwTilde :: T.Text
kwTilde = "~amd64 ~arm64"

------------------------------------------------------------------------
-- npm
------------------------------------------------------------------------

-- | Local ebuild already matches plan for 1.0.0 (KEYWORDS tilde; plain-ceiling engines); only 2.0.0 is a gap.
seedNpmLocalOk :: FilePath -> FilePath -> T.Text -> IO ()
seedNpmLocalOk overlayRoot pkgDir pn = do
  createDirectoryIfMissing True pkgDir
  TIO.writeFile
    (pkgDir </> "openspec-1.0.0.ebuild")
    (npmEbuildBody kwTilde ">=net-libs/nodejs-20.0.0[npm]")
  TIO.writeFile
    (pkgDir </> "Manifest")
    ("DIST " <> T.pack (depsTarballName pn "1.0.0") <> " 1 SHA512 deadbeef\n")
  writeMatchingCachesForPackage overlayRoot "dev-util" pn pkgDir

npmEngines :: T.Text -> T.Text -> IO (Either T.Text NpmEngines)
npmEngines _pkg pv =
  pure $
    Right $
      EnginesMinimum $
        case pv of
          "1.0.0" -> "20.0.0"
          "2.0.0" -> "22.0.0"
          _ -> "18.0.0"

testNpmFullPathSuccess :: IO ()
testNpmFullPathSuccess =
  withSystemTempDirectory "mndz-mat-npm-full-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "openspec"
        pn = "openspec" :: T.Text
        local = parseEbuildVersion "1.0.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "openspec",
              pePN = pn,
              peLocal = local,
              pePath = pkgDir </> "openspec-1.0.0.ebuild"
            }
    createDirectoryIfMissing True assetsRoot
    seedNpmLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (listFixed ["2.0.0", "1.0.0"])
        unusedGoMod
        npmEngines
        unusedBun
        unusedCargo
        (Just overlayRoot)
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (manifestRunner pkgDir depsKind npmAssetBytes)
        releaseMissing
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectSuccess "npm full" outcomes

testNpmReusePathSuccess :: IO ()
testNpmReusePathSuccess =
  withSystemTempDirectory "mndz-mat-npm-reuse-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "openspec"
        pn = "openspec" :: T.Text
        local = parseEbuildVersion "1.0.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "openspec",
              pePN = pn,
              peLocal = local,
              pePath = pkgDir </> "openspec-1.0.0.ebuild"
            }
    packCalls <- newIORef (0 :: Int)
    createDirectoryIfMissing True assetsRoot
    seedNpmLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (listFixed ["2.0.0", "1.0.0"])
        unusedGoMod
        npmEngines
        unusedBun
        unusedCargo
        (Just overlayRoot)
    let npmOps =
          fakeNpmSuccessOps
            { ncoNpmPack = \_ _ _ -> do
                atomicModifyIORef' packCalls (\n -> (n + 1, ()))
                pure (Left "pack should not run on reuse")
            }
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (manifestRunner pkgDir depsKind npmAssetBytes)
        (releaseFound depsKind npmAssetBytes)
        depsOps
        npmOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    case outcomes of
      [ApplySuccess _ sls _] -> do
        assertTrue "reuse marks lines" (all isJust (reusedReleases sls))
        n <- readIORef packCalls
        assertEq "npm pack skipped on reuse" 0 n
      other -> do
        hPutStrLn stderr ("npm reuse: expected success, got " <> show other)
        exitFailure

testNpmSoftSkip :: IO ()
testNpmSoftSkip =
  withSystemTempDirectory "mndz-mat-npm-skip-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "openspec"
        pn = "openspec" :: T.Text
        local = parseEbuildVersion "2.0.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "openspec",
              pePN = pn,
              peLocal = local,
              pePath = pkgDir </> "openspec-2.0.0.ebuild"
            }
    createDirectoryIfMissing True pkgDir
    createDirectoryIfMissing True assetsRoot
    -- engines 22.0.0 only fits tilde ceiling → ~amd64 ~arm64
    TIO.writeFile
      (pkgDir </> "openspec-2.0.0.ebuild")
      (npmEbuildBody kwTilde ">=net-libs/nodejs-22.0.0[npm]")
    TIO.writeFile
      (pkgDir </> "Manifest")
      ("DIST " <> T.pack (depsTarballName pn "2.0.0") <> " 1 SHA512 deadbeef\n")
    writeMatchingCachesForPackage overlayRoot "dev-util" pn pkgDir
    depsOps <-
      mkDepsPlanOps
        (listFixed ["2.0.0"])
        unusedGoMod
        (\_pkg _pv -> pure (Right (EnginesMinimum "22.0.0")))
        unusedBun
        unusedCargo
        (Just overlayRoot)
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (\_ _ -> pure (Right ()))
        unusedReleaseOps
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectSoftSkip "npm skip" "already matches" outcomes

testNpmBuilderHardFail :: IO ()
testNpmBuilderHardFail =
  withSystemTempDirectory "mndz-mat-npm-fail-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "openspec"
        pn = "openspec" :: T.Text
        local = parseEbuildVersion "1.0.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "openspec",
              pePN = pn,
              peLocal = local,
              pePath = pkgDir </> "openspec-1.0.0.ebuild"
            }
    createDirectoryIfMissing True assetsRoot
    seedNpmLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (listFixed ["2.0.0", "1.0.0"])
        unusedGoMod
        npmEngines
        unusedBun
        unusedCargo
        (Just overlayRoot)
    let npmOps =
          fakeNpmSuccessOps
            { ncoNpmPack = \_ _ _ -> pure (Left "npm pack failed: boom")
            }
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (\_ _ -> pure (Right ()))
        releaseMissing
        depsOps
        npmOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectHardFail "npm pack fail" "boom" outcomes

testNoSpaceAtAdmission :: IO ()
testNoSpaceAtAdmission =
  withSystemTempDirectory "mndz-mat-npm-space-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "openspec"
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "openspec",
              pePN = "openspec",
              peLocal = parseEbuildVersion "1.0.0",
              pePath = pkgDir </> "openspec-1.0.0.ebuild"
            }
    ran <- newIORef ([] :: [T.Text])
    let record name = modifyIORef' ran (name :)
    createDirectoryIfMissing True assetsRoot
    seedNpmLocalOk overlayRoot pkgDir "openspec"
    before <- listDirectory pkgDir
    depsOps <-
      mkDepsPlanOps
        (listFixed ["2.0.0", "1.0.0"])
        unusedGoMod
        npmEngines
        unusedBun
        unusedCargo
        (Just overlayRoot)
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (\_ _ -> Right () <$ record "manifest")
        releaseMissing
        depsOps
        fakeNpmSuccessOps
          { ncoHostNodeVersion = record "node" >> ncoHostNodeVersion fakeNpmSuccessOps,
            ncoNpmPack = \pkg pv work -> record "npm pack" >> ncoNpmPack fakeNpmSuccessOps pkg pv work
          }
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env {aeFreeBytes = nearlyFull} overlayRoot entry
    expectHardFail "too little space" "insufficient free space at full-path admit for temp root " outcomes
    assertEq "nothing runs" [] =<< readIORef ran
    assertEq "no new ebuild" before =<< listDirectory pkgDir
    assertEq "no asset" [] =<< listDirectory assetsRoot

testNpmFullPathProgressSequence :: IO ()
testNpmFullPathProgressSequence =
  withSystemTempDirectory "mndz-mat-npm-prog-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "openspec"
        pn = "openspec" :: T.Text
        local = parseEbuildVersion "1.0.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "openspec",
              pePN = pn,
              peLocal = local,
              pePath = pkgDir </> "openspec-1.0.0.ebuild"
            }
    events <- newIORef ([] :: [T.Text])
    createDirectoryIfMissing True assetsRoot
    seedNpmLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (listFixed ["2.0.0", "1.0.0"])
        unusedGoMod
        npmEngines
        unusedBun
        unusedCargo
        (Just overlayRoot)
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (manifestRunner pkgDir depsKind npmAssetBytes)
        releaseMissing
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        (Just (recordingMulti events))
    -- The unit's disk wait reports on the row it would hold.
    let env' = env {aeWithDiskUnit = \_ status action -> status "waiting for disk space" >> Right <$> action}
    outcomes <- applyPackagePhase1 env' overlayRoot entry
    expectSuccess "npm progress" outcomes
    evs <- reverse <$> readIORef events
    let statuses = [e | e <- evs, "status:" `T.isPrefixOf` e]
        steps = [e | e <- evs, "step:" `T.isPrefixOf` e]
        expectedMat =
          [ "step:npm pack",
            "step:npm cache install",
            "step:compressing tarball",
            "step:regenerating manifest",
            "step:smoke testing",
            "step:committing assets",
            "step:pushing assets",
            "step:uploading release asset",
            "step:verifying published asset"
          ]
        matSteps = filter (`elem` expectedMat) steps
    assertTrue
      "plan ceilings status"
      (any ("discovering nodejs ceilings" `T.isInfixOf`) statuses)
    assertTrue
      "plan list status"
      (any ("listing versions" `T.isInfixOf`) statuses)
    assertTrue "plan probe status" ("status:probing engines.node" `elem` statuses)
    assertTrue
      "plan probe step"
      (any ("probing engines.node" `T.isInfixOf`) steps)
    assertTrue
      "probe release"
      (any ("probing release asset" `T.isInfixOf`) statuses)
    assertEq "npm full-path materialize steps" expectedMat matSteps
    assertEq "nine materialize steps" fullPathMaterializeSteps (length matSteps)
    -- Planning spans the package; materialize through publication writes 2.0.0.
    let labelled = [T.breakOn ":" (T.drop 3 e) | e <- evs, "at:" `T.isPrefixOf` e]
        (planning, work) = break ((== ":waiting for disk space") . snd) labelled
        (unit, prune) = break ((== ":checking for versions to prune") . snd) work
    assertEq "prune inspection is package-wide" [("-", ":checking for versions to prune")] prune
    assertTrue "planning statuses name no version" (not (null planning) && all ((== "-") . fst) planning)
    assertTrue "unit statuses name the written version" (not (null unit) && all ((== "2.0.0") . fst) unit)
    assertTrue "unit disk wait names the version" (take 1 unit == [("2.0.0", ":waiting for disk space")])
    assertTrue "unit publication names the version" (("2.0.0", ":verifying published asset") `elem` unit)

------------------------------------------------------------------------
-- bun
------------------------------------------------------------------------

seedBunLocalOk :: FilePath -> FilePath -> T.Text -> IO ()
seedBunLocalOk overlayRoot pkgDir pn = do
  createDirectoryIfMissing True pkgDir
  TIO.writeFile
    (pkgDir </> "ralph-tui-1.0.0.ebuild")
    (bunEbuildBody kwTilde ">=dev-lang/bun-bin-1.1.0:0")
  TIO.writeFile
    (pkgDir </> "Manifest")
    ("DIST " <> T.pack (depsTarballName pn "1.0.0") <> " 1 SHA512 deadbeef\n")
  writeMatchingCachesForPackage overlayRoot "dev-util" pn pkgDir

bunEngines :: T.Text -> T.Text -> T.Text -> T.Text -> IO (Either T.Text (Requirement BunProbe))
bunEngines _o _r _p pv =
  pure $
    Right $
      Readable $
        minimumBunProbe $
          case pv of
            "1.0.0" -> "1.1.0"
            "1.5.0" -> "1.2.0"
            _ -> "1.0.0"

testBunFullPathSuccess :: IO ()
testBunFullPathSuccess =
  withSystemTempDirectory "mndz-mat-bun-full-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "ralph-tui"
        pn = "ralph-tui" :: T.Text
        local = parseEbuildVersion "1.0.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "ralph-tui",
              pePN = pn,
              peLocal = local,
              pePath = pkgDir </> "ralph-tui-1.0.0.ebuild"
            }
    createDirectoryIfMissing True assetsRoot
    seedBunLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (listFixed ["1.5.0", "1.0.0"])
        unusedGoMod
        unusedNpm
        bunEngines
        unusedCargo
        (Just overlayRoot)
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (manifestRunner pkgDir depsKind bunAssetBytes)
        releaseMissing
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectSuccess "bun full" outcomes

testBunReusePathSuccess :: IO ()
testBunReusePathSuccess =
  withSystemTempDirectory "mndz-mat-bun-reuse-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "ralph-tui"
        pn = "ralph-tui" :: T.Text
        local = parseEbuildVersion "1.0.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "ralph-tui",
              pePN = pn,
              peLocal = local,
              pePath = pkgDir </> "ralph-tui-1.0.0.ebuild"
            }
    cloneCalls <- newIORef (0 :: Int)
    createDirectoryIfMissing True assetsRoot
    seedBunLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (listFixed ["1.5.0", "1.0.0"])
        unusedGoMod
        unusedNpm
        bunEngines
        unusedCargo
        (Just overlayRoot)
    let bunOps =
          fakeBunSuccessOps
            { bcoClone = \_ _ _ -> do
                atomicModifyIORef' cloneCalls (\n -> (n + 1, ()))
                pure (Left "clone should not run on reuse")
            }
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (manifestRunner pkgDir depsKind bunAssetBytes)
        (releaseFound depsKind bunAssetBytes)
        depsOps
        fakeNpmSuccessOps
        bunOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    case outcomes of
      [ApplySuccess _ sls _] -> do
        assertTrue "reuse marks lines" (all isJust (reusedReleases sls))
        n <- readIORef cloneCalls
        assertEq "bun clone skipped on reuse" 0 n
      other -> do
        hPutStrLn stderr ("bun reuse: expected success, got " <> show other)
        exitFailure

-- | The requirement file loads for the plan and then not for the write.
testBunReuseLookupFails :: IO ()
testBunReuseLookupFails =
  withSystemTempDirectory "mndz-mat-bun-reuse-down-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "ralph-tui"
        pn = "ralph-tui" :: T.Text
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "ralph-tui",
              pePN = pn,
              peLocal = parseEbuildVersion "1.0.0",
              pePath = pkgDir </> "ralph-tui-1.0.0.ebuild"
            }
        down = "HTTP 503 from https://raw.githubusercontent.com/subsy/ralph-tui/v1.5.0/package.json after 6 attempts"
        found = releaseFound depsKind bunAssetBytes
    createDirectoryIfMissing True assetsRoot
    seedBunLocalOk overlayRoot pkgDir pn
    downNow <- newIORef False
    depsOps <-
      mkDepsPlanOps
        (listFixed ["1.5.0", "1.0.0"])
        unusedGoMod
        unusedNpm
        (\o r p pv -> readIORef downNow >>= \done -> if done then pure (Left down) else bunEngines o r p pv)
        unusedCargo
        (Just overlayRoot)
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (manifestRunner pkgDir depsKind bunAssetBytes)
        found {roDownloadAsset = \url dest -> atomicModifyIORef' downNow (const (True, ())) >> roDownloadAsset found url dest}
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    case outcomes of
      [ApplyHardFail _ msg _ _] -> assertTrue ("names the URL: " <> T.unpack msg) (down `T.isInfixOf` msg)
      other -> do
        hPutStrLn stderr ("bun reuse: expected a failed lookup, got " <> show other)
        exitFailure

-- | A planned version whose requirement cannot be read is neither built nor
-- written with published assets.
testUnreadableNotBuilt :: IO ()
testUnreadableNotBuilt =
  forM_
    [ ("openspec", NpmEco, Npm "@fission-ai/openspec", npmAssetBytes, seedNpmLocalOk, "cannot read engines.node \"*\""),
      ("ralph-tui", Bun, GitHub "subsy" "ralph-tui" "v", bunAssetBytes, seedBunLocalOk, "no minimum")
    ]
    $ \(pn, eco, src, assetBytes, seed, reason) ->
      forM_ [("build", releaseMissing), ("reuse", releaseFound depsKind assetBytes)] $ \(label, releases) ->
        withSystemTempDirectory "mndz-mat-unreadable-" $ \tmp -> do
          let overlayRoot = tmp </> "overlay"
              assetsRoot = tmp </> "assets"
              pkgDir = overlayRoot </> "dev-util" </> T.unpack pn
              local = parseEbuildVersion "1.0.0"
              next = parseEbuildVersion "2.0.0"
              entry =
                PackageEntry
                  { peKey = mkPackageKey "dev-util" pn,
                    pePN = pn,
                    peLocal = local,
                    pePath = pkgDir </> (T.unpack pn <> "-1.0.0.ebuild")
                  }
              work =
                DepsWork
                  { pdEco = eco,
                    pdSource = src,
                    pdPlan = (planFromTargets []) {glpEbuilds = [planned next], glpUniquePVs = [next]},
                    pdLanePlan = (planFromTargets []) {glpEbuilds = [planned next], glpUniquePVs = [next]},
                    pdLocalPVs = [local],
                    pdContentFix = [],
                    pdArchitectureChanges = [],
                    pdForceFull = [],
                    pdAssets = localAssets [],
                    pdRefused = [],
                    pdHypoProvider = Nothing
                  }
          createDirectoryIfMissing True assetsRoot
          seed overlayRoot pkgDir pn
          depsOps <-
            mkDepsPlanOps
              (listFixed [])
              unusedGoMod
              (\_ _ -> pure (Right (EnginesUnreadable reason)))
              (\_ _ _ _ -> pure (Right (Unreadable reason)))
              unusedCargo
              (Just overlayRoot)
          env <-
            mkMatEnv
              cleanGitOps
              assetsRoot
              overlayRoot
              (manifestRunner pkgDir depsKind assetBytes)
              releases
              depsOps
              fakeNpmSuccessOps
              fakeBunSuccessOps
              fakeCargoSuccessOps
              unusedVendorOps
              Nothing
          outcomes <- applyDepsAndAssetsFromPlan env overlayRoot entry work 0
          expectHardFail (T.unpack pn <> " " <> label) ("cannot read what 2.0.0 needs: " <> reason) outcomes

testBunSoftSkip :: IO ()
testBunSoftSkip =
  withSystemTempDirectory "mndz-mat-bun-skip-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "ralph-tui"
        pn = "ralph-tui" :: T.Text
        local = parseEbuildVersion "1.5.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "ralph-tui",
              pePN = pn,
              peLocal = local,
              pePath = pkgDir </> "ralph-tui-1.5.0.ebuild"
            }
    createDirectoryIfMissing True pkgDir
    createDirectoryIfMissing True assetsRoot
    TIO.writeFile
      (pkgDir </> "ralph-tui-1.5.0.ebuild")
      (bunEbuildBody kwTilde ">=dev-lang/bun-bin-1.2.0:0")
    TIO.writeFile
      (pkgDir </> "Manifest")
      ("DIST " <> T.pack (depsTarballName pn "1.5.0") <> " 1 SHA512 deadbeef\n")
    writeMatchingCachesForPackage overlayRoot "dev-util" pn pkgDir
    depsOps <-
      mkDepsPlanOps
        (listFixed ["1.5.0"])
        unusedGoMod
        unusedNpm
        (\_o _r _p _pv -> pure (Right (Readable (minimumBunProbe "1.2.0"))))
        unusedCargo
        (Just overlayRoot)
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (\_ _ -> pure (Right ()))
        unusedReleaseOps
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectSoftSkip "bun skip" "already matches" outcomes

------------------------------------------------------------------------
-- opencode deps-only (no models companion)
------------------------------------------------------------------------

seedOpencodeLocalOk :: FilePath -> FilePath -> T.Text -> IO ()
seedOpencodeLocalOk overlayRoot pkgDir pn =
  seedOpencodeLocal overlayRoot pkgDir pn (opencodeEbuildBody kwTilde "~dev-lang/bun-bin-1.1.0")

seedOpencodeLocal :: FilePath -> FilePath -> T.Text -> T.Text -> IO ()
seedOpencodeLocal overlayRoot pkgDir pn body = do
  createDirectoryIfMissing True pkgDir
  TIO.writeFile (pkgDir </> "opencode-1.0.0.ebuild") body
  TIO.writeFile
    (pkgDir </> "Manifest")
    ("DIST " <> T.pack (depsTarballName pn "1.0.0") <> " 1 SHA512 deadbeef\n")
  writeMatchingCachesForPackage overlayRoot "dev-util" pn pkgDir

opencodeEngines :: T.Text -> T.Text -> T.Text -> T.Text -> IO (Either T.Text (Requirement BunProbe))
opencodeEngines _o _r _p pv =
  pure $
    Right $
      Readable $
        if pv == "2.0.0"
          then BunProbe {bunProbeMinimum = "1.2.0", bunProbeExactPin = Just "1.4.2"}
          else minimumBunProbe "1.1.0"

releaseDepsOnlyOpencode :: ReleaseOps
releaseDepsOnlyOpencode =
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
                        { raName = tag <> depsKind,
                          raBrowserDownloadUrl = "https://example/" <> tag <> "/deps",
                          raSize = Nothing
                        }
                    ]
                },
      roDownloadAsset = \_ dest -> do
        BS.writeFile dest bunAssetBytes
        pure (Right ()),
      roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "should not create on reuse"))
    }

releaseDepsPlusUnusedModelsOpencode :: ReleaseOps
releaseDepsPlusUnusedModelsOpencode =
  let base = releaseDepsOnlyOpencode
   in base
        { roGetReleaseByTag = \_ _ tag ->
            pure $
              Right $
                Just
                  ReleaseInfo
                    { riId = 1,
                      riTag = tag,
                      riAssets =
                        [ ReleaseAsset
                            { raName = tag <> depsKind,
                              raBrowserDownloadUrl = "https://example/" <> tag <> "/deps",
                              raSize = Nothing
                            },
                          ReleaseAsset
                            { raName = tag <> "-models.json",
                              raBrowserDownloadUrl = "https://example/" <> tag <> "/models",
                              raSize = Nothing
                            }
                        ]
                    }
        }

mkOpencodeEnv ::
  FilePath ->
  FilePath ->
  FilePath ->
  ReleaseOps ->
  BunCacheOps ->
  IO ApplyEnv
mkOpencodeEnv overlayRoot assetsRoot pkgDir releaseOps bunOps = do
  depsOps <-
    mkDepsPlanOps
      (listFixed ["2.0.0", "1.0.0"])
      unusedGoMod
      unusedNpm
      opencodeEngines
      unusedCargo
      (Just overlayRoot)
  mkMatEnv
    cleanGitOps
    assetsRoot
    overlayRoot
    (manifestRunner pkgDir depsKind bunAssetBytes)
    releaseOps
    depsOps
    fakeNpmSuccessOps
    bunOps
    fakeCargoSuccessOps
    unusedVendorOps
    Nothing

opencodeEntry :: FilePath -> T.Text -> PackageEntry
opencodeEntry pkgDir pn =
  PackageEntry
    { peKey = mkPackageKey "dev-util" "opencode",
      pePN = pn,
      peLocal = parseEbuildVersion "1.0.0",
      pePath = pkgDir </> "opencode-1.0.0.ebuild"
    }

testOpencodeDepsOnlyFullPath :: IO ()
testOpencodeDepsOnlyFullPath =
  withSystemTempDirectory "mndz-mat-opencode-full-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "opencode"
        pn = "opencode" :: T.Text
    createDirectoryIfMissing True assetsRoot
    seedOpencodeLocalOk overlayRoot pkgDir pn
    env <- mkOpencodeEnv overlayRoot assetsRoot pkgDir releaseMissing fakeBunOpencodeOps
    outcomes <- applyPackagePhase1 env overlayRoot (opencodeEntry pkgDir pn)
    expectSuccess "opencode full deps-only" outcomes
    let sideDir = assetsRoot </> "dev-util" </> "opencode"
    depsSide <- doesFileExist (sideDir </> "opencode-2.0.0-deps.tar.xz.sha512")
    modelsSide <- doesFileExist (sideDir </> "opencode-2.0.0-models.json.sha512")
    assertTrue "deps sidecar" depsSide
    assertTrue "no models sidecar" (not modelsSide)

-- | The arm64 build is a status of the install step, not a step of its own.
testOpencodeArm64Progress :: IO ()
testOpencodeArm64Progress =
  withSystemTempDirectory "mndz-mat-opencode-progress-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "opencode"
        pn = "opencode" :: T.Text
    createDirectoryIfMissing True assetsRoot
    seedOpencodeLocalOk overlayRoot pkgDir pn
    events <- newIORef []
    env <- mkOpencodeEnv overlayRoot assetsRoot pkgDir releaseMissing fakeBunOpencodeOps
    outcomes <- applyPackagePhase1 env {aeMulti = recordingMulti events} overlayRoot (opencodeEntry pkgDir pn)
    expectSuccess "opencode full path" outcomes
    evs <- reverse . filter (not . ("at:" `T.isPrefixOf`)) <$> readIORef events
    let building = takeWhile (/= "step:compressing tarball") (dropWhile (/= "status:cloning upstream") evs)
        completed = length (filter ("step:" `T.isPrefixOf`) evs)
    assertEq
      "install and build"
      [ "status:cloning upstream",
        "step:cloning upstream",
        "status:bun install",
        "status:building for arm64",
        "step:bun install",
        "status:compressing tarball"
      ]
      building
    assertEq "announced steps, the last for the prune" ["steps:3", "steps:12", "steps:12", "steps:0"] (filter ("steps:" `T.isPrefixOf`) evs)
    assertEq "completed steps" 12 completed

-- | The ebuild alone decides which folder is installed for and built.
testOpencodeFolderFollowsEbuild :: IO ()
testOpencodeFolderFollowsEbuild =
  withSystemTempDirectory "mndz-mat-opencode-folder-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "opencode"
        pn = "opencode" :: T.Text
        body = opencodeEbuildBodyWithCwd kwTilde "~dev-lang/bun-bin-1.1.0" "packages/app" "bun-1.1.0"
    installs <- newIORef []
    builds <- newIORef []
    let bunOps =
          fakeBunOpencodeOps
            { bcoClone = \url tag dest -> do
                createDirectoryIfMissing True (dest </> "packages" </> "app" </> "script")
                TIO.writeFile (dest </> "packages" </> "app" </> "script" </> "build.ts") "// build\n"
                bcoClone fakeBunOpencodeOps url tag dest,
              bcoBunInstall = \mode cloneDir cache -> do
                modifyIORef' installs (<> [mode])
                bcoBunInstall fakeBunOpencodeOps mode cloneDir cache,
              bcoCheckArm64 = \pv folder _ _ -> do
                modifyIORef' builds (<> [(pv, "/src/packages/app" `isSuffixOf` folder)])
                pure (Right ())
            }
    createDirectoryIfMissing True assetsRoot
    seedOpencodeLocal overlayRoot pkgDir pn body
    env <- mkOpencodeEnv overlayRoot assetsRoot pkgDir releaseMissing bunOps
    outcomes <- applyPackagePhase1 env overlayRoot (opencodeEntry pkgDir pn)
    expectSuccess "opencode in packages/app" outcomes
    assertEq "installed for the folder" [InstallTree "packages/app"] =<< readIORef installs
    assertEq "built in the folder" [("2.0.0", True)] =<< readIORef builds

testOpencodeArm64BuildFails :: IO ()
testOpencodeArm64BuildFails =
  withSystemTempDirectory "mndz-mat-opencode-arm64-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "opencode"
        pn = "opencode" :: T.Text
    happened <- newIORef ([] :: [T.Text])
    let bunOps =
          fakeBunOpencodeOps
            { bcoCheckArm64 = \_ _ _ _ -> pure (Left "arm64 build failed: exit code 1; end of its output:\nno pty"),
              bcoTarXz = \_ _ _ -> Left "no pack" <$ modifyIORef' happened ("pack" :)
            }
        releaseOps = releaseMissing {roCreateReleaseWithAssets = \_ _ -> Right () <$ modifyIORef' happened ("release" :)}
    createDirectoryIfMissing True assetsRoot
    seedOpencodeLocalOk overlayRoot pkgDir pn
    env <- mkOpencodeEnv overlayRoot assetsRoot pkgDir releaseOps bunOps
    outcomes <- applyPackagePhase1 env overlayRoot (opencodeEntry pkgDir pn)
    expectHardFail "arm64 build" "arm64 build failed: exit code 1; end of its output:\nno pty" outcomes
    assertEq "nothing packed or released" [] =<< readIORef happened
    assertEq "no ebuild written" False =<< doesFileExist (pkgDir </> "opencode-2.0.0.ebuild")

testOpencodeDepsOnlyReusePath :: IO ()
testOpencodeDepsOnlyReusePath =
  withSystemTempDirectory "mndz-mat-opencode-reuse-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "opencode"
        pn = "opencode" :: T.Text
    installCalls <- newIORef (0 :: Int)
    buildCalls <- newIORef (0 :: Int)
    createDirectoryIfMissing True assetsRoot
    seedOpencodeLocalOk overlayRoot pkgDir pn
    let bunOps =
          fakeBunOpencodeOps
            { bcoBunInstall = \_ _ _ -> do
                atomicModifyIORef' installCalls (\n -> (n + 1, ()))
                pure (Left "bun install should not run on reuse"),
              bcoCheckArm64 = \_ _ _ _ -> do
                atomicModifyIORef' buildCalls (\n -> (n + 1, ()))
                pure (Left "the arm64 build should not run on reuse")
            }
    env <- mkOpencodeEnv overlayRoot assetsRoot pkgDir releaseDepsOnlyOpencode bunOps
    outcomes <- applyPackagePhase1 env overlayRoot (opencodeEntry pkgDir pn)
    case outcomes of
      [ApplySuccess _ sls _] -> do
        assertTrue "reuse marks lines" (all isJust (reusedReleases sls))
        n <- readIORef installCalls
        assertEq "bun install skipped on deps-only reuse" 0 n
        assertEq "arm64 build skipped on reuse" 0 =<< readIORef buildCalls
      other -> do
        hPutStrLn stderr ("opencode reuse: expected success, got " <> show other)
        exitFailure

-- | Update an opencode ebuild that has an @ASSETS_REV@. Existing releases are
-- given by tag. Returns the outcomes, the tags that were looked up, and the
-- package directory afterwards.
updateRevisedOpencode ::
  FilePath -> T.Text -> T.Text -> [T.Text] -> IO ([ApplyOutcome], [T.Text], Map.Map FilePath T.Text)
updateRevisedOpencode local assetsRev keywords releases =
  withSystemTempDirectory "mndz-mat-assets-rev-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "opencode"
        version = T.dropEnd 7 (T.drop 9 (T.pack local))
        pv = fst (T.breakOn "-r" version)
        bdepend = if pv == "2.0.0" then "~dev-lang/bun-bin-1.2.0" else "~dev-lang/bun-bin-1.1.0"
        dist name = "DIST " <> name <> " 1 SHA512 " <> digestSHA512 (hashBytes bunAssetBytes) <> "\n"
        body =
          T.replace "-${PV}" "-${PV}${ASSETS_REV}" $
            T.replace "SRC_URI=\"" ("ASSETS_REV=\"" <> assetsRev <> "\"\nSRC_URI=\"") $
              opencodeEbuildBody keywords bdepend
    createDirectoryIfMissing True assetsRoot
    createDirectoryIfMissing True pkgDir
    TIO.writeFile (pkgDir </> local) body
    TIO.writeFile (pkgDir </> "Manifest") (dist ("opencode-" <> pv <> assetsRev <> depsKind))
    writeMatchingCachesForPackage overlayRoot "dev-util" "opencode" pkgDir
    lookups <- newIORef []
    let releaseOps =
          releaseDepsOnlyOpencode
            { roGetReleaseByTag = \owner repo tag -> do
                atomicModifyIORef' lookups (\ts -> (tag : ts, ()))
                if tag `elem` releases
                  then roGetReleaseByTag releaseDepsOnlyOpencode owner repo tag
                  else pure (Right Nothing)
            }
        bunOps = fakeBunOpencodeOps {bcoBunInstall = \_ _ _ -> pure (Left "assets should be reused")}
    env <- mkOpencodeEnv overlayRoot assetsRoot pkgDir releaseOps bunOps
    outcomes <-
      applyPackagePhase1
        env
          { aeEbuildRunner = \_ _ _ -> do
              TIO.writeFile (pkgDir </> "Manifest") (foldMap (dist . (<> depsKind)) releases)
              pure (Right ())
          }
        overlayRoot
        (opencodeEntry pkgDir "opencode") {peLocal = parseEbuildVersion version, pePath = pkgDir </> local}
    tags <- readIORef lookups
    names <- filter (".ebuild" `isSuffixOf`) <$> listDirectory pkgDir
    ebuilds <- mapM (\n -> (n,) <$> TIO.readFile (pkgDir </> n)) names
    pure (outcomes, tags, Map.fromList ebuilds)

testAssetsRevKept :: IO ()
testAssetsRevKept = do
  (outcomes, tags, ebuilds) <- updateRevisedOpencode "opencode-2.0.0-r1.ebuild" "-r1" "~amd64" ["opencode-2.0.0-r1"]
  case outcomes of
    [ApplySuccess _ sls _] ->
      assertEq
        "one line"
        [SuccessArchitectures (ArchitectureChange (parseEbuildVersion "2.0.0-r1") (parseEbuildVersion "2.0.0-r2") "adds arm64")]
        sls
    other -> assertFailure ("expected success, got " <> show other)
  assertEq "only that release was looked up" ["opencode-2.0.0-r1"] (nubOrd tags)
  case Map.toList ebuilds of
    [("opencode-2.0.0-r2.ebuild", body)] -> do
      assertEq "revision kept" ["ASSETS_REV=\"-r1\""] (filter ("ASSETS_REV=" `T.isPrefixOf`) (T.lines body))
      assertTrue "URL kept" ("/opencode-${PV}${ASSETS_REV}/opencode-${PV}${ASSETS_REV}-deps.tar.xz" `T.isInfixOf` body)
      assertTrue "keywords fixed" (("KEYWORDS=\"" <> kwTilde <> "\"") `T.isInfixOf` body)
    other -> assertFailure ("unexpected ebuilds " <> show (map fst other))

testAssetsRevDropped :: IO ()
testAssetsRevDropped = do
  (outcomes, tags, ebuilds) <- updateRevisedOpencode "opencode-1.0.0-r1.ebuild" "-r1" kwTilde ["opencode-2.0.0"]
  expectSuccess "new version" outcomes
  assertEq "release of the plain version" ["opencode-2.0.0"] (nubOrd tags)
  case Map.lookup "opencode-2.0.0.ebuild" ebuilds of
    Just body -> do
      assertTrue "variable and uses gone" (not ("ASSETS_REV" `T.isInfixOf` body))
      assertTrue "plain URL" ("/opencode-${PV}/opencode-${PV}-deps.tar.xz" `T.isInfixOf` body)
    Nothing -> assertFailure ("unexpected ebuilds " <> show (Map.keys ebuilds))

testAssetsRevAdequate :: IO ()
testAssetsRevAdequate = do
  (outcomes, tags, _) <- updateRevisedOpencode "opencode-2.0.0-r1.ebuild" "-r1" kwTilde ["opencode-2.0.0-r1"]
  expectSoftSkip "adequate" "already matches" outcomes
  assertEq "no release lookup" [] tags

testAssetsRevMalformed :: IO ()
testAssetsRevMalformed = do
  (outcomes, tags, ebuilds) <- updateRevisedOpencode "opencode-2.0.0-r1.ebuild" "_p1" kwTilde ["opencode-2.0.0_p1"]
  expectHardFail "malformed" "dev-util/opencode-2.0.0-r1.ebuild: ASSETS_REV=\"_p1\" is not a Gentoo revision suffix" outcomes
  assertEq "no release lookup" [] tags
  assertEq "nothing written" ["opencode-2.0.0-r1.ebuild"] (Map.keys ebuilds)

testOpencodeExtraModelsReuse :: IO ()
testOpencodeExtraModelsReuse =
  withSystemTempDirectory "mndz-mat-opencode-extra-models-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "opencode"
        pn = "opencode" :: T.Text
    installCalls <- newIORef (0 :: Int)
    createDirectoryIfMissing True assetsRoot
    seedOpencodeLocalOk overlayRoot pkgDir pn
    let bunOps =
          fakeBunOpencodeOps
            { bcoBunInstall = \_ _ _ -> do
                atomicModifyIORef' installCalls (\n -> (n + 1, ()))
                pure (Left "bun install should not run on reuse")
            }
    env <-
      mkOpencodeEnv overlayRoot assetsRoot pkgDir releaseDepsPlusUnusedModelsOpencode bunOps
    outcomes <- applyPackagePhase1 env overlayRoot (opencodeEntry pkgDir pn)
    case outcomes of
      [ApplySuccess _ sls _] -> do
        assertTrue "extra models still reuse" (all isJust (reusedReleases sls))
        n <- readIORef installCalls
        assertEq "bun install skipped when models.json is extra" 0 n
      other -> do
        hPutStrLn stderr ("opencode extra models: expected success, got " <> show other)
        exitFailure

testOpencodeBunExactRewriteApply :: IO ()
testOpencodeBunExactRewriteApply =
  withSystemTempDirectory "mndz-mat-opencode-bun-rewrite-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "opencode"
        pn = "opencode" :: T.Text
        body =
          opencodeEbuildBodyWithCwd
            kwTilde
            "~dev-lang/bun-bin-1.1.0"
            "packages/cli"
            "bun-1.3.14"
    createDirectoryIfMissing True assetsRoot
    seedOpencodeLocal overlayRoot pkgDir pn body
    env <- mkOpencodeEnv overlayRoot assetsRoot pkgDir releaseMissing fakeBunOpencodeOps
    outcomes <- applyPackagePhase1 env overlayRoot (opencodeEntry pkgDir pn)
    expectSuccess "opencode bun-exact apply" outcomes
    written <- TIO.readFile (pkgDir </> "opencode-2.0.0.ebuild")
    assertTrue "BDEPEND tracks pin" ("~dev-lang/bun-bin-1.4.2" `T.isInfixOf` written)
    assertTrue
      "compile tracks pin, options kept"
      ("\tbun-1.4.2 --bun ./script/build.ts --single --skip-install --skip-ripgrep || die" `elem` T.lines written)
    assertTrue "--bun option not versioned" (not ("--bun-1.4.2" `T.isInfixOf` written))
    assertTrue "test tracks pin" ("bun-1.4.2 test" `T.isInfixOf` written)
    assertTrue "old compile token gone" (not ("bun-1.3.14 --bun" `T.isInfixOf` written))

-- | The same operations, and how often they installed packages.
countingInstalls :: BunCacheOps -> IO (IORef Int, BunCacheOps)
countingInstalls ops = do
  installs <- newIORef 0
  pure (installs, ops {bcoBunInstall = \mode cloneDir cache -> modifyIORef' installs (+ 1) *> bcoBunInstall ops mode cloneDir cache})

testOpencodeMissingCompileCwdHardFails :: IO ()
testOpencodeMissingCompileCwdHardFails =
  withSystemTempDirectory "mndz-mat-opencode-missing-cwd-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "opencode"
        pn = "opencode" :: T.Text
        body =
          opencodeEbuildBodyWithCwd
            kwTilde
            "~dev-lang/bun-bin-1.1.0"
            "packages/opencode"
            "bun-1.1.0"
    createDirectoryIfMissing True assetsRoot
    seedOpencodeLocal overlayRoot pkgDir pn body
    (installs, bunOps) <- countingInstalls fakeBunOpencodeOps
    env <- mkOpencodeEnv overlayRoot assetsRoot pkgDir releaseMissing bunOps
    outcomes <- applyPackagePhase1 env overlayRoot (opencodeEntry pkgDir pn)
    expectHardFail "missing packages/opencode" "opencode-2.0.0 compile cwd missing: packages/opencode" outcomes
    assertEq "nothing installed" 0 =<< readIORef installs

testOpencodeMissingBuildTsHardFails :: IO ()
testOpencodeMissingBuildTsHardFails =
  withSystemTempDirectory "mndz-mat-opencode-missing-buildts-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "opencode"
        pn = "opencode" :: T.Text
        bunOps =
          fakeBunSuccessOps
            { bcoClone = \_url _tag dest -> do
                createDirectoryIfMissing True dest
                TIO.writeFile (dest </> "bun.lock") "{}"
                createDirectoryIfMissing True (dest </> "packages" </> "cli")
                pure (Right ())
            }
    createDirectoryIfMissing True assetsRoot
    seedOpencodeLocalOk overlayRoot pkgDir pn
    (installs, countedOps) <- countingInstalls bunOps
    env <- mkOpencodeEnv overlayRoot assetsRoot pkgDir releaseMissing countedOps
    outcomes <- applyPackagePhase1 env overlayRoot (opencodeEntry pkgDir pn)
    expectHardFail "missing build.ts" "opencode-2.0.0 missing script/build.ts under packages/cli" outcomes
    assertEq "nothing installed" 0 =<< readIORef installs

-- | The plan reads the ebuild before the clone. Someone edits it then, or
-- after the layout check.
testOpencodeUnreadable :: Bool -> IO ()
testOpencodeUnreadable early =
  withSystemTempDirectory "mndz-mat-opencode-unreadable-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "opencode"
        pn = "opencode" :: T.Text
        body = opencodeEbuildBody kwTilde "~dev-lang/bun-bin-1.1.0"
        broken = "EAPI=8\nDESCRIPTION=\"opencode\n"
        breakIt = TIO.writeFile (pkgDir </> "opencode-1.0.0.ebuild") broken
    cloned <- newIORef False
    let bunOps = fakeBunOpencodeOps {bcoClone = \url tag dest -> bcoClone fakeBunOpencodeOps url tag dest <* writeIORef cloned True <* when early breakIt}
        -- The write asks git right before it reads the ebuild.
        gitOps = cleanGitOps {goPathsDirty = \root paths -> goPathsDirty cleanGitOps root paths <* (readIORef cloned >>= flip when breakIt)}
    createDirectoryIfMissing True assetsRoot
    seedOpencodeLocal overlayRoot pkgDir pn body
    env <- mkOpencodeEnv overlayRoot assetsRoot pkgDir releaseMissing bunOps
    outcomes <- applyPackagePhase1 env {aeGitOps = gitOps} overlayRoot (opencodeEntry pkgDir pn)
    expectHardFail "names ebuild and line" "dev-util/opencode-1.0.0.ebuild:2: cannot read" outcomes
    expectHardFail "names the reason" "a quote is never closed" outcomes
    assertEq "no overlay write" False =<< doesFileExist (pkgDir </> "opencode-2.0.0.ebuild")

testOpencodeDonorCdNotRewritten :: IO ()
testOpencodeDonorCdNotRewritten =
  withSystemTempDirectory "mndz-mat-opencode-no-cd-rewrite-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "opencode"
        pn = "opencode" :: T.Text
        body =
          opencodeEbuildBodyWithCwd
            kwTilde
            "~dev-lang/bun-bin-1.1.0"
            "packages/opencode"
            "bun-1.1.0"
    createDirectoryIfMissing True assetsRoot
    seedOpencodeLocal overlayRoot pkgDir pn body
    env <- mkOpencodeEnv overlayRoot assetsRoot pkgDir releaseMissing fakeBunOpencodeOps
    outcomes <- applyPackagePhase1 env overlayRoot (opencodeEntry pkgDir pn)
    expectHardFail "v2 tree does not rewrite cd" "packages/opencode" outcomes
    stillDonor <- doesFileExist (pkgDir </> "opencode-1.0.0.ebuild")
    assertTrue "donor not replaced" stillDonor
    writtenV2 <- doesFileExist (pkgDir </> "opencode-2.0.0.ebuild")
    assertTrue "no overlay write" (not writtenV2)

------------------------------------------------------------------------
-- cargo
------------------------------------------------------------------------

seedCargoLocalOk :: FilePath -> FilePath -> T.Text -> IO ()
seedCargoLocalOk overlayRoot pkgDir pn = do
  createDirectoryIfMissing True pkgDir
  TIO.writeFile (pkgDir </> "hk-0.40.0.ebuild") (cargoEbuildBody kwTilde "1.80.0")
  TIO.writeFile
    (pkgDir </> "Manifest")
    ("DIST " <> T.pack (cratesTarballName pn "0.40.0") <> " 1 SHA512 deadbeef\n")
  writeMatchingCachesForPackage overlayRoot "dev-util" pn pkgDir

cargoTomls ::
  T.Text ->
  T.Text ->
  T.Text ->
  T.Text ->
  Maybe FilePath ->
  IO UpstreamFile
cargoTomls _o _r _p pv mSub =
  pure $
    case (pv, mSub) of
      ("0.40.0", Nothing) ->
        FileBody " [package]\nrust-version = \"1.80.0\"\n"
      ("0.50.0", Nothing) ->
        FileBody " [package]\nrust-version = \"1.85.0\"\n"
      _ -> FileMissing

testCargoFullPathSuccess :: IO ()
testCargoFullPathSuccess =
  withSystemTempDirectory "mndz-mat-cargo-full-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "hk"
        pn = "hk" :: T.Text
        local = parseEbuildVersion "0.40.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "hk",
              pePN = pn,
              peLocal = local,
              pePath = pkgDir </> "hk-0.40.0.ebuild"
            }
    createDirectoryIfMissing True assetsRoot
    seedCargoLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (listFixed ["0.50.0", "0.40.0"])
        unusedGoMod
        unusedNpm
        unusedBun
        cargoTomls
        (Just overlayRoot)
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (manifestRunner pkgDir cratesKind cargoAssetBytes)
        releaseMissing
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectSuccess "cargo full" outcomes

testCargoFullPathStagingStatus :: IO ()
testCargoFullPathStagingStatus =
  withSystemTempDirectory "mndz-mat-cargo-stage-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "hk"
        pn = "hk" :: T.Text
        local = parseEbuildVersion "0.40.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "hk",
              pePN = pn,
              peLocal = local,
              pePath = pkgDir </> "hk-0.40.0.ebuild"
            }
    events <- newIORef ([] :: [T.Text])
    createDirectoryIfMissing True assetsRoot
    seedCargoLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (listFixed ["0.50.0", "0.40.0"])
        unusedGoMod
        unusedNpm
        unusedBun
        cargoTomls
        (Just overlayRoot)
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (manifestRunner pkgDir cratesKind cargoAssetBytes)
        releaseMissing
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        (Just (recordingMulti events))
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectSuccess "cargo staging" outcomes
    evs <- reverse <$> readIORef events
    let statuses = [e | e <- evs, "status:" `T.isPrefixOf` e]
        steps = [e | e <- evs, "step:" `T.isPrefixOf` e]
        expectedMat =
          [ "step:cloning upstream",
            "step:pycargoebuild",
            "step:crates pack",
            "step:regenerating manifest",
            "step:smoke testing",
            "step:committing assets",
            "step:pushing assets",
            "step:uploading release asset",
            "step:verifying published asset"
          ]
        matSteps = filter (`elem` expectedMat) steps
    assertTrue
      "staging crates label"
      ("status:staging 1 crate" `elem` statuses)
    assertTrue
      "crates pack status after staging"
      ("status:crates pack" `elem` statuses)
    assertEq "nine materialize steps" fullPathMaterializeSteps (length matSteps)

testCargoReusePath :: Bool -> IO ()
testCargoReusePath conflict =
  withSystemTempDirectory "mndz-mat-cargo-reuse-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "hk"
        pn = "hk" :: T.Text
        local = parseEbuildVersion "0.40.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "hk",
              pePN = pn,
              peLocal = local,
              pePath = pkgDir </> "hk-0.40.0.ebuild"
            }
    cloneCalls <- newIORef (0 :: Int)
    pycargoCalls <- newIORef (0 :: Int)
    packCalls <- newIORef (0 :: Int)
    createDirectoryIfMissing True assetsRoot
    seedCargoLocalOk overlayRoot pkgDir pn
    when conflict $ do
      TIO.appendFile (pePath entry) "\nGIT_CRATES=\"example;url;rev1 example;url;rev2\"\n"
      writeMatchingCachesForPackage overlayRoot "dev-util" pn pkgDir
    depsOps <-
      mkDepsPlanOps
        (listFixed ["0.50.0", "0.40.0"])
        unusedGoMod
        unusedNpm
        unusedBun
        cargoTomls
        (Just overlayRoot)
    let cargoOps =
          fakeCargoSuccessOps
            { coClone = \_ _ _ -> do
                atomicModifyIORef' cloneCalls (\n -> (n + 1, ()))
                pure (Left "clone should not run on reuse"),
              coPycargoebuild = \_ _ _ _ -> do
                atomicModifyIORef' pycargoCalls (\n -> (n + 1, ()))
                pure (Left "pycargo should not run on reuse"),
              coPackCrates = \_preArchive _ _ _ _ _ _ -> do
                atomicModifyIORef' packCalls (\n -> (n + 1, ()))
                pure (Left "pack should not run on reuse")
            }
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (if conflict then \_ _ -> fail "conflicting reuse reached Manifest" else manifestRunner pkgDir cratesKind cargoAssetBytes)
        (releaseFound cratesKind cargoAssetBytes)
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        cargoOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    case outcomes of
      [ApplyHardFail _ reason False True] | conflict -> do
        assertTrue "literal conflict" ("example [rev1" `T.isInfixOf` reason)
        assertTrue "workspace retained" ("retained temp unit:" `T.isInfixOf` reason)
        assertEq "target ebuild unwritten" False =<< doesFileExist (pkgDir </> "hk-0.50.0.ebuild")
      [ApplySuccess _ sls _] | not conflict -> do
        assertTrue "reuse marks lines" (all isJust (reusedReleases sls))
        n <- readIORef cloneCalls
        assertEq "cargo clone skipped on reuse" 0 n
        p <- readIORef pycargoCalls
        assertEq "cargo pycargoebuild skipped on reuse" 0 p
        k <- readIORef packCalls
        assertEq "cargo pack skipped on reuse" 0 k
      other -> do
        hPutStrLn stderr ("cargo reuse: expected success, got " <> show other)
        exitFailure

-- | cargo-git-vendor "Reuse requires the vendored layout": a craft app's
-- verified crates release must carry cargo_home/git/sources.toml when the
-- PV's lock records git packages.
-- @pinned@ is the catalog locales in the release of a PV that has a
-- craft-i18n.rev.
testCraftReuseLayout :: Bool -> Maybe [T.Text] -> IO ()
testCraftReuseLayout vendored pinned =
  withSystemTempDirectory "mndz-mat-craft-reuse-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "media-gfx" </> "cadcraft"
        pn = "cadcraft" :: T.Text
        key = mkPackageKey "media-gfx" "cadcraft"
        entry =
          PackageEntry
            { peKey = key,
              pePN = pn,
              peLocal = parseEbuildVersion "0.40.0",
              pePath = pkgDir </> "cadcraft-0.40.0.ebuild"
            }
        stage = tmp </> "stage"
        tarball = tmp </> "cadcraft-0.50.0-crates.tar.xz"
        gentooTree = tmp </> "gentoo"
        reused = vendored && pinned /= Just []
    -- A small crates tarball, with the vendored layout when @vendored@.
    createDirectoryIfMissing True (stage </> "cargo_home" </> "gentoo" </> "serde-1.0.200")
    TIO.writeFile (stage </> "cargo_home" </> "gentoo" </> "serde-1.0.200" </> "Cargo.toml") "[package]\n"
    when vendored $ do
      createDirectoryIfMissing True (stage </> "cargo_home" </> "git" </> "craft-libs-92d392cf" </> "craft-ui")
      TIO.writeFile (stage </> "cargo_home" </> "git" </> "sources.toml") "[source.mndz-git-0]\n"
    forM_ (fromMaybe [] pinned) $ \locale -> do
      let dir = stage </> "cargo_home" </> "craft-i18n" </> "locales" </> T.unpack locale
      createDirectoryIfMissing True dir
      TIO.writeFile (dir </> "cadcraft.tsv") "catalog"
    callProcess "tar" ["-cJf", tarball, "-C", stage, "cargo_home"]
    createDirectoryIfMissing True (gentooTree </> "profiles" </> "desc")
    TIO.writeFile
      (gentooTree </> "profiles" </> "desc" </> "l10n.desc")
      "de - German\nzh-HK - Chinese (Hong Kong)\nzh-TW - Chinese (Taiwan)\n"
    assetBytes <- BS.readFile tarball
    createDirectoryIfMissing True pkgDir
    createDirectoryIfMissing True assetsRoot
    TIO.writeFile (pePath entry) (cargoEbuildBody kwTilde "1.80.0")
    TIO.writeFile (pkgDir </> "Manifest") "DIST cadcraft-0.40.0-crates.tar.xz 1 SHA512 deadbeef\n"
    writeMatchingCachesForPackage overlayRoot "media-gfx" pn pkgDir
    depsOps <-
      mkDepsPlanOps
        (listFixed ["0.50.0", "0.40.0"])
        unusedGoMod
        unusedNpm
        unusedBun
        (\_ _ _ _ _ -> pure (FileBody " [package]\nrust-version = \"1.85.0\"\n"))
        (Just overlayRoot)
    calls <- newIORef (0 :: Int)
    let count = atomicModifyIORef' calls (\n -> (n + 1, ()))
        cargoOps =
          fakeCargoSuccessOps
            { coClone = \_ _ _ -> count >> pure (Left "clone should not run on reuse"),
              coPycargoebuild = \_ _ _ _ -> count >> pure (Left "pycargo should not run on reuse"),
              coPackCrates = \_ _ _ _ _ _ _ -> count >> pure (Left "pack should not run on reuse"),
              coVendorGit = \_ _ -> count >> pure (Left "vendor should not run on reuse")
            }
    env0 <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (if reused then manifestRunner pkgDir cratesKind assetBytes else \_ _ -> fail "old-format reuse reached Manifest")
        (releaseFound cratesKind assetBytes)
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        cargoOps
        unusedVendorOps
        Nothing
    let env =
          env0
            { aeCargoGitLocks = Set.singleton (key, "0.50.0"),
              aeCraftLanguagePins = Set.fromList [(key, "0.50.0") | isJust pinned],
              aeDepsPlanOps = (aeDepsPlanOps env0) {dpoGentooTree = gentooTree}
            }
    outcomes <- applyPackagePhase1 env overlayRoot entry
    n <- readIORef calls
    assertEq "no full-path step ran" 0 n
    case outcomes of
      [ApplyHardFail _ reason False True] | not vendored -> do
        assertTrue reason' ("assets release cadcraft-0.50.0 predates vendored git sources" `T.isInfixOf` reason)
        assertTrue reason' ("remove the release cadcraft-0.50.0" `T.isInfixOf` reason)
        assertEq "target ebuild unwritten" False =<< doesFileExist (pkgDir </> "cadcraft-0.50.0.ebuild")
        where
          reason' = T.unpack reason
      [ApplyHardFail _ reason False True] | not reused -> do
        assertTrue reason' ("assets release cadcraft-0.50.0 has no language data" `T.isInfixOf` reason)
        assertTrue reason' ("remove the release cadcraft-0.50.0" `T.isInfixOf` reason)
        assertEq "target ebuild unwritten" False =<< doesFileExist (pkgDir </> "cadcraft-0.50.0.ebuild")
        where
          reason' = T.unpack reason
      [ApplySuccess _ sls _] | reused -> do
        assertTrue "reuse marks lines" (all isJust (reusedReleases sls))
        written <- TIO.readFile (pkgDir </> "cadcraft-0.50.0.ebuild")
        assertEq
          "language list"
          ["CRAFT_LANGS=\"de zh-HK zh-TW\"" | isJust pinned]
          (filter ("CRAFT_LANGS=" `T.isPrefixOf`) (T.lines written))
        assertEq "language hook" (isJust pinned) ("\tmndz-cargo_language_data" `elem` T.lines written)
      other -> do
        hPutStrLn stderr ("craft reuse (vendored=" <> show vendored <> "): got " <> show other)
        exitFailure

testCargoSoftSkip :: IO ()
testCargoSoftSkip = cargoSoftSkip "dev-util" "hk" kwTilde

-- | A committed craft ebuild of a pinned PV that predates CRAFT_LANGS needs no
-- work. @outdated@ and @update@ plan from the same assessment.
testCraftNoLangsNotAGap :: IO ()
testCraftNoLangsNotAGap = cargoSoftSkip "media-gfx" "cadcraft" ("-* " <> kwTilde)

cargoSoftSkip :: T.Text -> T.Text -> T.Text -> IO ()
cargoSoftSkip cat pn keywords =
  withSystemTempDirectory "mndz-mat-cargo-skip-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> T.unpack cat </> T.unpack pn
        ebuildName = T.unpack pn <> "-0.50.0.ebuild"
        local = parseEbuildVersion "0.50.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey cat pn,
              pePN = pn,
              peLocal = local,
              pePath = pkgDir </> ebuildName
            }
    createDirectoryIfMissing True pkgDir
    createDirectoryIfMissing True assetsRoot
    TIO.writeFile (pkgDir </> ebuildName) (T.replace "hk" pn (cargoEbuildBody keywords "1.85.0"))
    TIO.writeFile
      (pkgDir </> "Manifest")
      ("DIST " <> T.pack (cratesTarballName pn "0.50.0") <> " 1 SHA512 deadbeef\n")
    writeMatchingCachesForPackage overlayRoot cat pn pkgDir
    depsOps <-
      mkDepsPlanOps
        (listFixed ["0.50.0"])
        unusedGoMod
        unusedNpm
        unusedBun
        (\_ _ _ _ _ -> pure (FileBody " [package]\nrust-version = \"1.85.0\"\n"))
        (Just overlayRoot)
    env0 <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (\_ _ -> pure (Right ()))
        unusedReleaseOps
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    let env = env0 {aeCraftLanguagePins = Set.singleton (mkPackageKey cat pn, "0.50.0")}
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectSoftSkip "cargo skip" "already matches" outcomes

testCargoHarvestAboveCeilingNoWrite :: IO ()
testCargoHarvestAboveCeilingNoWrite =
  withSystemTempDirectory "mndz-mat-cargo-hceil-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "hk"
        pn = "hk" :: T.Text
        local = parseEbuildVersion "0.40.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "hk",
              pePN = pn,
              peLocal = local,
              pePath = pkgDir </> "hk-0.40.0.ebuild"
            }
    commitCalls <- newIORef (0 :: Int)
    createDirectoryIfMissing True assetsRoot
    seedCargoLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (listFixed ["0.50.0"])
        unusedGoMod
        unusedNpm
        unusedBun
        ( \_o _r _p pv mSub ->
            pure $
              case (pv, mSub) of
                ("0.50.0", Nothing) ->
                  FileBody "[package]\nrust-version = \"1.91\"\n"
                _ -> FileMissing
        )
        (Just overlayRoot)
    modifyMVar_
      (dpoRustCeilingsCache depsOps)
      ( \_ ->
          pure
            ( Just
                ( dualArchCeilings
                    "dev-lang/rust|rust-bin"
                    (Just "1.92.0")
                    (Just "1.92.0")
                )
            )
      )
    let cargoOps =
          fakeCargoSuccessOps
            { coClone = \_ _ dest -> do
                createDirectoryIfMissing True dest
                TIO.writeFile (dest </> "Cargo.lock") "# lock\n"
                TIO.writeFile
                  (dest </> "Cargo.toml")
                  "[package]\nname = \"hk\"\nrust-version = \"1.91\"\n"
                pure (Right ()),
              coPackCrates = \_preArchive _onStage onArchive _lock _dist stage outPath -> do
                let gentoo = stage </> "cargo_home" </> "gentoo" </> "kdl-6.7.1"
                createDirectoryIfMissing True gentoo
                TIO.writeFile
                  (gentoo </> "Cargo.toml")
                  "[package]\nname = \"kdl\"\nrust-version = \"1.95\"\n"
                onArchive
                BS.writeFile outPath cargoAssetBytes
                pure (Right ())
            }
        gitOps =
          cleanGitOps
            { goAddAndCommit = \_ _ _ -> do
                atomicModifyIORef' commitCalls (\n -> (n + 1, ()))
                pure (Right ())
            }
    env <-
      mkMatEnv
        gitOps
        assetsRoot
        overlayRoot
        (manifestRunner pkgDir cratesKind cargoAssetBytes)
        releaseMissing
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        cargoOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectHardFail "harvest vs ceiling" "harvest rust-version" outcomes
    case outcomes of
      [ApplyHardFail _ msg _ _] -> do
        assertTrue "names harvest 1.95" ("1.95" `T.isInfixOf` msg)
        assertTrue "names ceiling 1.92" ("1.92" `T.isInfixOf` msg)
        assertTrue "names tag 1.91" ("1.91" `T.isInfixOf` msg)
        assertTrue "names PV" ("0.50.0" `T.isInfixOf` msg)
      _ -> pure ()
    existsNew <- doesFileExist (pkgDir </> "hk-0.50.0.ebuild")
    assertTrue "no overlay ebuild write" (not existsNew)
    n <- readIORef commitCalls
    assertEq "no git commit" 0 n

------------------------------------------------------------------------
-- Go residual: exercise applyDepsAndAssets (not legacy materializePlan)
------------------------------------------------------------------------

testGoResidualApplyDepsAndAssets :: IO ()
testGoResidualApplyDepsAndAssets =
  withSystemTempDirectory "mndz-mat-go-residual-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "crush"
        pn = "crush" :: T.Text
        local = parseEbuildVersion "0.80.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "crush",
              pePN = pn,
              peLocal = local,
              pePath = pkgDir </> "crush-0.80.0.ebuild"
            }
    createDirectoryIfMissing True pkgDir
    createDirectoryIfMissing True assetsRoot
    -- Local already content-ok (go 1.26.3 plain ceiling; tilde KEYWORDS); remote needs 1.26.5 tilde.
    TIO.writeFile
      (pkgDir </> "crush-0.80.0.ebuild")
      (goEbuildBody kwTilde ">=dev-lang/go-1.26.3:=")
    TIO.writeFile
      (pkgDir </> "Manifest")
      "DIST crush-0.80.0-vendor.tar.xz 1 SHA512 deadbeef\n"
    writeMatchingCachesForPackage overlayRoot "dev-util" pn pkgDir
    depsOps <-
      mkDepsPlanOps
        (listFixed ["0.84.0", "0.80.0"])
        ( \key ->
            pure $
              FileBody $
                case gmkTag key of
                  "v0.80.0" -> "module x\ngo 1.26.3\n"
                  "v0.84.0" -> "module x\ngo 1.26.5\n"
                  _ -> "module x\ngo 1.26.5\n"
        )
        unusedNpm
        unusedBun
        unusedCargo
        (Just overlayRoot)
    let vendorOps =
          VendorOps
            { voClone = \_ _ dest -> do
                createDirectoryIfMissing True dest
                TIO.writeFile (dest </> "go.mod") "module x\ngo 1.26.5\n"
                pure (Right ()),
              voHostGoVersion = pure (Right "1.26.5"),
              voGoModDownload = \_ -> pure (Right ()),
              voTarXz = \_ _ outPath -> do
                BS.writeFile outPath goAssetBytes
                pure (Right ()),
              voFreeBytes = plentyOfSpace
            }
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (manifestRunner pkgDir vendorKind goAssetBytes)
        releaseMissing
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        vendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectSuccess "go residual" outcomes

------------------------------------------------------------------------
-- Residual failure / prune / sidecar arms
------------------------------------------------------------------------

testMaterializePlanFail :: IO ()
testMaterializePlanFail =
  withSystemTempDirectory "mndz-mat-plan-fail-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "openspec"
        pn = "openspec" :: T.Text
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "openspec",
              pePN = pn,
              peLocal = parseEbuildVersion "1.0.0",
              pePath = pkgDir </> "openspec-1.0.0.ebuild"
            }
    createDirectoryIfMissing True assetsRoot
    seedNpmLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (\_ -> pure (Left "registry unreachable"))
        unusedGoMod
        unusedNpm
        unusedBun
        unusedCargo
        (Just overlayRoot)
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (\_ _ -> pure (Right ()))
        unusedReleaseOps
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectHardFail "plan fail" "runtime-lane plan failed" outcomes

testMaterializeMissingAssetsPath :: IO ()
testMaterializeMissingAssetsPath =
  withSystemTempDirectory "mndz-mat-no-assets-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        pkgDir = overlayRoot </> "dev-util" </> "openspec"
        pn = "openspec" :: T.Text
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "openspec",
              pePN = pn,
              peLocal = parseEbuildVersion "1.0.0",
              pePath = pkgDir </> "openspec-1.0.0.ebuild"
            }
    seedNpmLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (listFixed ["2.0.0", "1.0.0"])
        unusedGoMod
        npmEngines
        unusedBun
        unusedCargo
        (Just overlayRoot)
    env0 <-
      mkMatEnv
        cleanGitOps
        (tmp </> "unused-assets")
        overlayRoot
        (\_ _ -> pure (Right ()))
        releaseMissing
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    let env = env0 {aeAssetsRoot = Nothing}
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectHardFail "missing assets-path" "assets-path" outcomes

testMaterializeMissingToken :: IO ()
testMaterializeMissingToken =
  withSystemTempDirectory "mndz-mat-no-token-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "openspec"
        pn = "openspec" :: T.Text
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "openspec",
              pePN = pn,
              peLocal = parseEbuildVersion "1.0.0",
              pePath = pkgDir </> "openspec-1.0.0.ebuild"
            }
    createDirectoryIfMissing True assetsRoot
    seedNpmLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (listFixed ["2.0.0", "1.0.0"])
        unusedGoMod
        npmEngines
        unusedBun
        unusedCargo
        (Just overlayRoot)
    env0 <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (\_ _ -> pure (Right ()))
        releaseMissing
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    let env = env0 {aeGitHubToken = Nothing}
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectHardFail "missing token" "token" outcomes

-- | Extra local ebuild not in plan is pruned after successful materialize.
testMaterializePruneExtras :: IO ()
testMaterializePruneExtras =
  withSystemTempDirectory "mndz-mat-prune-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "openspec"
        pn = "openspec" :: T.Text
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "openspec",
              pePN = pn,
              peLocal = parseEbuildVersion "1.0.0",
              pePath = pkgDir </> "openspec-1.0.0.ebuild"
            }
        extraName = "openspec-0.5.0.ebuild"
    createDirectoryIfMissing True assetsRoot
    seedNpmLocalOk overlayRoot pkgDir pn
    TIO.writeFile
      (pkgDir </> extraName)
      (npmEbuildBody kwTilde ">=net-libs/nodejs-18.0.0[npm]")
    writeMatchingCachesForPackage overlayRoot "dev-util" pn pkgDir
    depsOps <-
      mkDepsPlanOps
        (listFixed ["2.0.0", "1.0.0"])
        unusedGoMod
        npmEngines
        unusedBun
        unusedCargo
        (Just overlayRoot)
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (manifestRunner pkgDir depsKind npmAssetBytes)
        releaseMissing
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    gates <- newIORef []
    let gate request = do
          modifyIORef' gates (++ [(grIdentity request, grStaged request, grPublishTags request)])
          pure (GatePassed [] [])
    outcomes <- applyPackagePhase1 env {aeGate = passThroughGate {ghGate = gate}} overlayRoot entry
    seen <- readIORef gates
    assertTrue "PV gate precedes separate prune gate" (case map (\(identity, _, _) -> identity) seen of [GatePV _, GatePrune] -> True; _ -> False)
    assertTrue "prune stages no assets" (case reverse seen of (_, [], []) : _ -> True; _ -> False)
    assertEq "the package counts once" (OutcomeCounts 1 0 0) (outcomeCounts outcomes)
    assertEq
      "removal line after the version lines"
      [ "dev-util/openspec 0.5.0 -> 2.0.0 (net-libs/nodejs ~amd64)",
        "dev-util/openspec 0.5.0 -> 2.0.0 (net-libs/nodejs ~arm64)",
        "dev-util/openspec 0.5.0 -> removed"
      ]
      =<< printedLines outcomes
    extraExists <- doesFileExist (pkgDir </> extraName)
    assertTrue "extra ebuild pruned" (not extraExists)

-- | Remaining consumer exact pin keeps an unplanned provider PV.
data ConsumerScenario = ProviderFirst | ConsumerFirst | ConsumerFailed | ConsumerHeld
  deriving (Eq)

testMaterializePruneKeepsExactPin :: ConsumerScenario -> IO ()
testMaterializePruneKeepsExactPin scenario =
  withSystemTempDirectory "mndz-mat-prune-pin-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "openspec"
        consumerDir = overlayRoot </> "dev-lang" </> "deno-bin"
        consumerPath = consumerDir </> "deno-bin-1.0.ebuild"
        consumerKey = mkPackageKey "dev-lang" "deno-bin"
        consumer = PackageEntry consumerKey "deno-bin" (parseEbuildVersion "1.0") consumerPath
        pn = "openspec" :: T.Text
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "openspec",
              pePN = pn,
              peLocal = parseEbuildVersion "1.0.0",
              pePath = pkgDir </> "openspec-1.0.0.ebuild"
            }
        extraName = "openspec-0.5.0.ebuild"
    createDirectoryIfMissing True assetsRoot
    createDirectoryIfMissing True consumerDir
    seedNpmLocalOk overlayRoot pkgDir pn
    TIO.writeFile
      (pkgDir </> extraName)
      (npmEbuildBody kwTilde ">=net-libs/nodejs-18.0.0[npm]")
    TIO.writeFile
      consumerPath
      "EAPI=8\nRDEPEND=\"=dev-util/openspec-0.5.0\"\n"
    TIO.writeFile (consumerDir </> "Manifest") "DIST consumer 1\n"
    writeMatchingCachesForPackage overlayRoot "dev-lang" "deno-bin" consumerDir
    writeMatchingCachesForPackage overlayRoot "dev-util" pn pkgDir
    depsOps <-
      mkDepsPlanOps
        (listFixed ["2.0.0", "1.0.0"])
        unusedGoMod
        npmEngines
        unusedBun
        unusedCargo
        (Just overlayRoot)
    let writeProviderManifest _ _ = do
          names <- listDirectory pkgDir
          let d = digestSHA512 (hashBytes npmAssetBytes)
              linesForEbuild = ["DIST " <> T.pack (takeBaseName name) <> depsKind <> " 1 SHA512 " <> d | name <- names, takeExtension name == ".ebuild"]
          TIO.writeFile (pkgDir </> "Manifest") (T.unlines linesForEbuild)
          pure (Right ())
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        writeProviderManifest
        releaseMissing
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    withSigningRepo overlayRoot cleanGitOps $ \gitOps -> do
      held <- newIORef False
      let readGit args = T.strip . T.pack <$> readProcess "git" (["-C", overlayRoot] <> args) ""
          publish =
            (aePublish env)
              { pcPushOverlay = \_ _ commit -> do
                  assertEq "pushed commit is HEAD" commit =<< readGit ["rev-parse", "HEAD"]
                  assertTrue "each provider commit is signed" . T.isInfixOf "gpgsig" =<< readGit ["cat-file", "-p", T.unpack commit]
                  parent <- readGit ["show", "-s", "--format=%P", T.unpack commit]
                  tree <- readGit ["show", "-s", "--format=%T", T.unpack commit]
                  assertRight "each signed tree is closed" =<< validateCandidateClosure productionCommandRunner overlayRoot (OverlayCandidate parent tree [])
                  pure (Right ())
              }
          appliedEnv =
            env
              { aeGitOps = gitOps,
                aePublish = publish,
                aeFetcher = const (pure (Right (fetched (parseEbuildVersion "1.1")))),
                aeEbuildRunner = \key dir name ->
                  if key /= consumerKey
                    then aeEbuildRunner env key dir name
                    else do
                      TIO.writeFile (dir </> name) "EAPI=8\nRDEPEND=\"dev-util/openspec\"\n"
                      if scenario == ConsumerFailed
                        then pure (Left "consumer manifest failed")
                        else pure (Right ()),
                aeGate =
                  passThroughGate
                    { ghGate = \request ->
                        if grKey request == consumerKey && scenario == ConsumerHeld
                          then pure (GateFailed (GateFailure HeldGate "consumer smoke failed" [] []))
                          else pure (GatePassed [] [])
                    },
                aeHold = \_ -> writeIORef held True >> pure (Right "/held/consumer")
              }
          apply = do
            outcomes <- applyPackagePhase1 appliedEnv overlayRoot entry
            let fails = [o | o@ApplyHardFail {} <- outcomes]
            assertEq "provider has no hard fails" [] (map show fails)
          applyConsumer = do
            outcomes <- applyPackagePhase1 appliedEnv overlayRoot consumer
            case (scenario, outcomes) of
              (ConsumerFailed, [ApplyHardFail _ msg _ _]) ->
                assertTrue "consumer fails before its gate" ("consumer manifest failed" `T.isInfixOf` msg)
              (ConsumerHeld, [ApplyHardFail {}]) -> assertTrue "consumer is held" =<< readIORef held
              (_, [ApplySuccess {}]) -> pure ()
              _ -> assertFailure ("unexpected consumer outcome: " <> show outcomes)
      when (scenario /= ProviderFirst) applyConsumer
      apply
      assertEq "prune observes committed consumer" (scenario /= ConsumerFirst) =<< doesFileExist (pkgDir </> extraName)
      when (scenario == ProviderFirst) $ do
        applyConsumer
        assertTrue "consumer commit did not retry provider prune" =<< doesFileExist (pkgDir </> extraName)
        apply
        assertEq "later prune-only update removes obsolete version" False =<< doesFileExist (pkgDir </> extraName)

-- | An interrupt after the first deletion, during Manifest or cache work, finds the
-- prune registered and holds it with its deletions; completion unregisters it.
testMaterializePruneInterrupt :: IO ()
testMaterializePruneInterrupt =
  withSystemTempDirectory "mndz-mat-prune-int-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "openspec"
        pn = "openspec" :: T.Text
        key = mkPackageKey "dev-util" "openspec"
        entry = PackageEntry key pn (parseEbuildVersion "1.0.0") (pkgDir </> "openspec-1.0.0.ebuild")
        extraName = "openspec-0.5.0.ebuild"
    createDirectoryIfMissing True assetsRoot
    seedNpmLocalOk overlayRoot pkgDir pn
    TIO.writeFile (pkgDir </> extraName) (npmEbuildBody kwTilde ">=net-libs/nodejs-18.0.0[npm]")
    writeMatchingCachesForPackage overlayRoot "dev-util" pn pkgDir
    depsOps <-
      mkDepsPlanOps (listFixed ["2.0.0", "1.0.0"]) unusedGoMod npmEngines unusedBun unusedCargo (Just overlayRoot)
    seen <- newIORef []
    held <- newIORef []
    envRef <- newIORef Nothing
    let snapshot stage = do
          Just e <- readIORef envRef
          units <- readIORef (aeInFlight e)
          extraGone <- not <$> doesFileExist (pkgDir </> extraName)
          modifyIORef' seen (++ [(stage, extraGone, key `elem` Map.keys units)])
        manifest _ _ = do
          gone <- not <$> doesFileExist (pkgDir </> extraName)
          when gone (snapshot ("manifest" :: String))
          names <- listDirectory pkgDir
          let d = digestSHA512 (hashBytes npmAssetBytes)
          TIO.writeFile (pkgDir </> "Manifest") (T.unlines ["DIST " <> T.pack (takeBaseName name) <> depsKind <> " 1 SHA512 " <> d | name <- names, takeExtension name == ".ebuild"])
          pure (Right ())
    env0 <-
      mkMatEnv cleanGitOps assetsRoot overlayRoot manifest releaseMissing depsOps fakeNpmSuccessOps fakeBunSuccessOps fakeCargoSuccessOps unusedVendorOps Nothing
    let env =
          env0
            { aeEgencacheRunner = \req -> do
                gone <- not <$> doesFileExist (pkgDir </> extraName)
                when gone (snapshot "cache")
                aeEgencacheRunner env0 req,
              aeHold = \req -> modifyIORef' held (++ [req]) >> pure (Right "/held/openspec/prune")
            }
    writeIORef envRef (Just env)
    outcomes <- applyPackagePhase1 env overlayRoot entry
    assertEq "no hard fail" 0 (length [o | o@ApplyHardFail {} <- outcomes])
    stages <- readIORef seen
    assertTrue "registered during Manifest" (("manifest", True, True) `elem` stages)
    assertTrue "registered during cache" (("cache", True, True) `elem` stages)
    assertEq "unregistered after the commit" False . Map.member key =<< readIORef (aeInFlight env)
    -- Re-run the registered interrupt action from a fresh prune stopped at Manifest.
    TIO.writeFile (pkgDir </> extraName) (npmEbuildBody kwTilde ">=net-libs/nodejs-18.0.0[npm]")
    writeMatchingCachesForPackage overlayRoot "dev-util" pn pkgDir
    interrupted <- newIORef Nothing
    let stopAtManifest _ _ = do
          gone <- not <$> doesFileExist (pkgDir </> extraName)
          if gone
            then do
              Just e <- readIORef envRef
              units <- readIORef (aeInFlight e)
              mapM_ (\act -> void act >> writeIORef interrupted (Just ())) (Map.lookup key units)
              pure (Left "stopped after the first deletion")
            else manifest "" ""
    writeIORef held []
    let envStop = env {aeEbuildRunner = const stopAtManifest}
    writeIORef envRef (Just envStop)
    _ <- applyPackagePhase1 envStop overlayRoot entry
    readIORef interrupted >>= assertEq "interrupt action ran" (Just ())
    requests <- readIORef held
    case [r | r <- requests, hrIdentity r == GatePrune] of
      (req : _) -> do
        assertEq "interrupted reason" HeldInterrupted (hrReason req)
        assertTrue "names the deleted ebuild" (("dev-util/openspec" </> extraName) `elem` hrPaths req)
        assertTrue "names the Manifest" ("dev-util/openspec/Manifest" `elem` hrPaths req)
        assertEq "no assets" [] (hrAssets req)
      [] -> assertFailure "expected the interrupted prune to be held"

-- | A PV unit commits, then the separate prune unit is gated against a candidate
-- tree that holds its deletions and none of the unrelated worktree or index work.
data PruneGateMode = PruneGatePasses | PruneGateFails | PruneHeadEmpty | PruneHeadMoved | PruneHeadStale
  deriving (Eq)

testMaterializePruneGate :: PruneGateMode -> IO ()
testMaterializePruneGate mode =
  withSystemTempDirectory "mndz-mat-prune-gate-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "openspec"
        pn = "openspec" :: T.Text
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "openspec",
              pePN = pn,
              peLocal = parseEbuildVersion "1.0.0",
              pePath = pkgDir </> "openspec-1.0.0.ebuild"
            }
        extraName = "openspec-0.5.0.ebuild"
        extraRel = "dev-util/openspec" </> extraName
        otherRel = "dev-lang/other/metadata.xml"
        stagedRel = "dev-lang/staged/new.txt"
    createDirectoryIfMissing True assetsRoot
    createDirectoryIfMissing True (takeDirectory (overlayRoot </> otherRel))
    TIO.writeFile (overlayRoot </> otherRel) "clean\n"
    seedNpmLocalOk overlayRoot pkgDir pn
    TIO.writeFile (pkgDir </> extraName) (npmEbuildBody kwTilde ">=net-libs/nodejs-18.0.0[npm]")
    writeMatchingCachesForPackage overlayRoot "dev-util" pn pkgDir
    depsOps <-
      mkDepsPlanOps
        (listFixed ["2.0.0", "1.0.0"])
        unusedGoMod
        npmEngines
        unusedBun
        unusedCargo
        (Just overlayRoot)
    let writeManifest _ _ = do
          names <- listDirectory pkgDir
          let d = digestSHA512 (hashBytes npmAssetBytes)
          TIO.writeFile (pkgDir </> "Manifest") (T.unlines ["DIST " <> T.pack (takeBaseName name) <> depsKind <> " 1 SHA512 " <> d | name <- names, takeExtension name == ".ebuild"])
          pure (Right ())
    env <-
      mkMatEnv cleanGitOps assetsRoot overlayRoot writeManifest releaseMissing depsOps fakeNpmSuccessOps fakeBunSuccessOps fakeCargoSuccessOps unusedVendorOps Nothing
    withSigningRepo overlayRoot cleanGitOps $ \gitOps -> do
      let treeFiles tree = lines <$> readProcess "git" ["-C", overlayRoot, "ls-tree", "-r", "--name-only", T.unpack tree] ""
      -- Unrelated unstaged and staged work stays out of every candidate.
      TIO.writeFile (overlayRoot </> otherRel) "dirty\n"
      createDirectoryIfMissing True (takeDirectory (overlayRoot </> stagedRel))
      TIO.writeFile (overlayRoot </> stagedRel) "staged\n"
      callProcess "git" ["-C", overlayRoot, "add", stagedRel]
      gates <- newIORef []
      rowStatuses <- newIORef []
      pushed <- newIORef []
      held <- newIORef []
      let readGit args = T.strip . T.pack <$> readProcess "git" (["-C", overlayRoot] <> args) ""
          gatePasses = mode /= PruneGateFails
          advance = case mode of
            PruneHeadEmpty -> do
              -- A commit with HEAD's own tree, so the staged unrelated file stays in the index.
              tree <- readGit ["rev-parse", "HEAD^{tree}"]
              parent <- readGit ["rev-parse", "HEAD"]
              new <- readGit ["-c", "user.name=t", "-c", "user.email=t@example.test", "commit-tree", T.unpack tree, "-p", T.unpack parent, "-m", "empty advance"]
              callProcess "git" ["-C", overlayRoot, "update-ref", "HEAD", T.unpack new]
            PruneHeadMoved -> do
              let movedRel = "dev-lang/moved/x"
              createDirectoryIfMissing True (takeDirectory (overlayRoot </> movedRel))
              TIO.writeFile (overlayRoot </> movedRel) "moved\n"
              callProcess "git" ["-C", overlayRoot, "add", movedRel]
              callProcess "git" ["-C", overlayRoot, "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "unrelated advance", "--", movedRel]
            PruneHeadStale -> do
              -- A shared path the prune gate always observes, changed on every gate.
              let sharedRel = "eclass/x.eclass"
              n <- length <$> readIORef gates
              createDirectoryIfMissing True (takeDirectory (overlayRoot </> sharedRel))
              TIO.writeFile (overlayRoot </> sharedRel) (T.pack (show n) <> "\n")
              callProcess "git" ["-C", overlayRoot, "add", sharedRel]
              callProcess "git" ["-C", overlayRoot, "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "shared advance", "--", sharedRel]
            _ -> pure ()
      let publish =
            (aePublish env)
              { pcPushOverlay = \_ _ commit -> modifyIORef' pushed (++ [commit]) >> pure (Right ())
              }
          gate request = case grIdentity request of
            GatePV _ -> do
              modifyIORef' gates (++ [(GatePV "", [], [])])
              pure (GatePassed [] [])
            GatePrune -> do
              grStatus request Nothing "waiting for an execution slot"
              grStatus request (Just "2.0.0") "native smoke testing"
              tree <- maybe (assertFailure "prune gate has a candidate tree") pure (grCandidateTree request)
              files <- treeFiles tree
              modifyIORef' gates (++ [(GatePrune, files, grPublishTags request)])
              refreshed <- assertRight "refreshed candidate" =<< grRefreshCandidate request
              advance
              pure $
                if gatePasses
                  then case refreshed of
                    Just candidate
                      | mode `elem` [PruneHeadMoved, PruneHeadStale] ->
                          GatePassedCandidate [PruneGateRunRecord "2.0.0" Nothing "pass"] [] candidate (ObservePackages (Set.singleton (mkPackageKey "dev-util" "openspec")))
                    _ -> GatePassed [PruneGateRunRecord "2.0.0" Nothing "pass"] []
                  else GateFailed (GateFailure HeldGate "openspec-2.0.0: fail: check" [PruneGateRunRecord "2.0.0" Nothing "fail: check"] ["/logs/prune"])
          appliedEnv =
            env
              { aeGitOps = gitOps,
                aePublish = publish,
                aeFetcher = const (pure (Right (fetched (parseEbuildVersion "1.1")))),
                aeGate = passThroughGate {ghGate = gate},
                aeHold = \req -> modifyIORef' held (++ [req]) >> pure (Right "/held/openspec/prune"),
                aeMulti = noopMultiHandle {mhStatusAt = \_ v status -> modifyIORef' rowStatuses (++ [(v, status)])}
              }
      parentBefore <- readGit ["rev-parse", "HEAD"]
      outcomes <- applyPackagePhase1 appliedEnv overlayRoot entry
      recorded <- readIORef gates
      when (mode == PruneGatePasses) $ do
        -- The PV unit names its version; the prune unit is package-wide
        -- except for each retained-version run.
        labelled <- readIORef rowStatuses
        assertEq
          "PV unit publication names its version"
          [(Just "2.0.0", "committing"), (Just "2.0.0", "pushing overlay")]
          [l | l@(_, st) <- takeWhile ((/= Nothing) . fst) (dropWhile ((/= Just "2.0.0") . fst) labelled), st `elem` ["committing", "pushing overlay"]]
        assertEq
          "prune unit rows"
          [ (Nothing, "smoke testing"),
            (Nothing, "waiting for an execution slot"),
            (Just "2.0.0", "native smoke testing"),
            (Nothing, "committing"),
            (Nothing, "pushing overlay")
          ]
          (drop (length labelled - 5) labelled)
      case [(files, tags) | (GatePrune, files, tags) <- recorded] of
        (files, tags) : rest -> do
          assertEq "prune gates" (if mode == PruneHeadStale then 2 else 1) (1 + length rest)
          assertTrue "candidate deletes the extra ebuild" (extraRel `notElem` files)
          assertTrue "candidate keeps the committed PV" ("dev-util/openspec/openspec-2.0.0.ebuild" `elem` files)
          assertEq "candidate sees unrelated file at the parent" True (otherRel `elem` files)
          assertEq "candidate omits staged unrelated work" True (stagedRel `notElem` files)
          assertEq "prune publishes no assets" [] tags
        [] -> assertFailure "expected a prune gate"
      assertEq "PV gate precedes prune gate" True (case map (\(i, _, _) -> i) recorded of GatePV _ : GatePrune : more -> all (== GatePrune) more; _ -> False)
      pushedCommits <- readIORef pushed
      headNow <- readGit ["rev-parse", "HEAD"]
      pvCommit <- case mode of
        PruneGatePasses -> readGit ["rev-parse", "HEAD~1"]
        PruneHeadEmpty -> readGit ["rev-parse", "HEAD~2"]
        PruneHeadMoved -> readGit ["rev-parse", "HEAD~2"]
        PruneHeadStale -> readGit ["rev-parse", "HEAD~2"]
        PruneGateFails -> readGit ["rev-parse", "HEAD"]
      assertEq "PV commit sits on the seed" parentBefore =<< readGit ["rev-parse", T.unpack pvCommit <> "~1"]
      pvTreeFiles <- treeFiles =<< readGit ["rev-parse", T.unpack pvCommit <> "^{tree}"]
      assertTrue "PV commit still holds the extra ebuild" (extraRel `elem` pvTreeFiles)
      assertEq "unrelated unstaged edit survives" "dirty\n" =<< TIO.readFile (overlayRoot </> otherRel)
      assertTrue "unrelated staged file still staged" . (T.pack stagedRel `T.isInfixOf`) =<< readGit ["diff", "--cached", "--name-only"]
      readIORef held >>= \requests -> case mode of
        PruneGateFails ->
          case requests of
            [req] -> do
              assertEq "held as a prune" GatePrune (hrIdentity req)
              assertEq "prune holds no assets" [] (hrAssets req)
              assertEq "prune holds no releases" [] (hrReleases req)
              assertEq "gate logs are kept" ["/logs/prune"] (hrLogDirs req)
              assertTrue "hold names the deleted ebuild" (extraRel `elem` hrPaths req)
            other -> assertFailure ("expected one held prune, got " <> show (length other))
        PruneHeadStale ->
          case requests of
            [req] -> do
              assertEq "held as a prune" GatePrune (hrIdentity req)
              assertEq "reason" HeldStaleGate (hrReason req)
              assertEq "both gates are recorded" (1, 1) (length (hrFirstRuns req), length (hrRuns req))
              assertEq "prune holds no assets" [] (hrAssets req)
            other -> assertFailure ("expected one held prune, got " <> show (length other))
        _ -> assertEq "nothing held" 0 (length requests)
      let fails = [o | o@ApplyHardFail {} <- outcomes]
          pruned = mode `notElem` [PruneGateFails, PruneHeadStale]
      printed <- printedLines outcomes
      assertEq "removal lines only for a pushed prune" pruned (any (" -> removed" `T.isSuffixOf`) printed)
      case mode of
        PruneGateFails -> do
          assertEq "only the PV commit was pushed" 1 (length pushedCommits)
          assertEq "HEAD is the PV commit" pvCommit headNow
          assertEq "one hard fail for the prune" 1 (length fails)
        PruneHeadStale -> do
          assertEq "prune was not pushed" 1 (length pushedCommits)
          case fails of
            [ApplyHardFail _ msg _ _] -> do
              assertTrue "names the changed path" ("eclass/x.eclass" `T.isInfixOf` msg)
              assertTrue "names the held entry" ("/held/openspec/prune" `T.isInfixOf` msg)
            other -> assertFailure ("expected one hold, got " <> show other)
          headFiles <- treeFiles =<< readGit ["rev-parse", "HEAD^{tree}"]
          assertTrue "HEAD keeps the extra ebuild" (extraRel `elem` headFiles)
        _ -> do
          assertEq "PV and prune commits pushed in order" 2 (length pushedCommits)
          headTree <- treeFiles =<< readGit ["rev-parse", "HEAD^{tree}"]
          assertTrue "prune commit removed the extra ebuild" (extraRel `notElem` headTree)
          assertTrue "prune commit is signed" . T.isInfixOf "gpgsig" =<< readGit ["cat-file", "-p", T.unpack headNow]
          assertEq "no hard fail" 0 (length fails)

-- | Reuse path: assets-repo sidecar disagrees with downloaded release asset.
testMaterializeSidecarMismatch :: IO ()
testMaterializeSidecarMismatch =
  withSystemTempDirectory "mndz-mat-sidecar-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "openspec"
        pn = "openspec" :: T.Text
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "openspec",
              pePN = pn,
              peLocal = parseEbuildVersion "1.0.0",
              pePath = pkgDir </> "openspec-1.0.0.ebuild"
            }
        tarballName = depsTarballName pn "2.0.0"
        sidecarDir =
          assetsRoot </> "dev-util" </> "openspec"
    createDirectoryIfMissing True assetsRoot
    createDirectoryIfMissing True sidecarDir
    -- Wrong sidecar SHA512 for the release asset name.
    TIO.writeFile
      (sidecarDir </> (tarballName <> ".sha512"))
      (T.replicate 128 "0" <> "  " <> T.pack tarballName <> "\n")
    seedNpmLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (listFixed ["2.0.0", "1.0.0"])
        unusedGoMod
        npmEngines
        unusedBun
        unusedCargo
        (Just overlayRoot)
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (manifestRunner pkgDir depsKind npmAssetBytes)
        (releaseFound depsKind npmAssetBytes)
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectHardFail "sidecar mismatch" "sidecar SHA512" outcomes

------------------------------------------------------------------------
-- rusty-v8 identity / Codex harvest
------------------------------------------------------------------------

rustyV8Bytes :: BS.ByteString
rustyV8Bytes = encodeUtf8 "rusty-v8-snapshot-bytes"

v8Lock :: T.Text -> T.Text
v8Lock ver =
  T.unlines
    [ "[[package]]",
      "name = \"v8\"",
      "version = \"" <> ver <> "\"",
      "source = \"registry+https://github.com/rust-lang/crates.io-index\"",
      "checksum = \"v8sum\""
    ]

codexEbuildBody :: T.Text -> T.Text
codexEbuildBody msrv =
  T.unlines
    [ "EAPI=8",
      "inherit cargo",
      "DESCRIPTION=\"codex test\"",
      "RUST_MIN_VER=\"" <> msrv <> "\"",
      "RUSTY_V8_VER=\"150.4.0\"",
      "CLANG_DIST=\"clang-old.tar.xz\"",
      "RUST_TC_DIST=\"rust-old.tar.xz\"",
      "KEYWORDS=\"-* ~amd64\"",
      "CRATES=\"\"",
      "SRC_URI=\"https://github.com/openai/codex/archive/refs/tags/rust-v${PV}.tar.gz -> ${P}.tar.gz\"",
      "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/codex-${PV}/codex-${PV}-crates.tar.xz\"",
      "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/rusty-v8-${RUSTY_V8_VER}/rusty-v8-${RUSTY_V8_VER}-with-submodules.tar.xz\""
    ]

seedCodexLocalOk :: FilePath -> FilePath -> T.Text -> IO ()
seedCodexLocalOk overlayRoot pkgDir pn = do
  createDirectoryIfMissing True pkgDir
  TIO.writeFile (pkgDir </> "codex-0.153.3.ebuild") (codexEbuildBody "1.80.0")
  TIO.writeFile
    (pkgDir </> "Manifest")
    ("DIST " <> T.pack (cratesTarballName pn "0.153.3") <> " 1 SHA512 deadbeef\n")
  writeMatchingCachesForPackage overlayRoot "dev-util" pn pkgDir

codexTomls ::
  T.Text ->
  T.Text ->
  T.Text ->
  T.Text ->
  Maybe FilePath ->
  IO UpstreamFile
codexTomls _o _r _p _pv mSub =
  pure $
    case mSub of
      Just "codex-rs/cli" ->
        FileBody "[package]\nrust-version = \"1.85.0\"\n"
      _ -> FileMissing

codexCloneWithPin :: T.Text -> FilePath -> IO (Either T.Text ())
codexCloneWithPin ver dest = do
  let lockRoot = dest </> "codex-rs"
      pkg = lockRoot </> "cli"
  createDirectoryIfMissing True pkg
  TIO.writeFile (dest </> "Cargo.toml") "[workspace]\n"
  TIO.writeFile (lockRoot </> "Cargo.toml") "[package]\nname = \"codex-rs\"\n"
  TIO.writeFile
    (pkg </> "Cargo.toml")
    "[package]\nname = \"codex-cli\"\nrust-version = \"1.85.0\"\n"
  TIO.writeFile (lockRoot </> "Cargo.lock") (v8Lock ver)
  pure (Right ())

writeRustyV8Sidecars :: FilePath -> T.Text -> BS.ByteString -> IO ()
writeRustyV8Sidecars assetsRoot ver bytes = do
  let base = rustyV8SnapshotBasename ver
      sp = rustyV8SidecarPaths assetsRoot base
      digests = hashBytes bytes
  createDirectoryIfMissing True (takeDirectory (spSha256 sp))
  writeSidecars ("dummy" </> base) digests (spSha256 sp) (spSha512 sp) (spB3 sp)

rustyV8ReleaseOps ::
  Bool ->
  BS.ByteString ->
  IORef [ReleaseMeta] ->
  ReleaseOps
rustyV8ReleaseOps present bytes metas =
  ReleaseOps
    { roGetReleaseByTag = \_ _ tag ->
        if "rusty-v8-" `T.isPrefixOf` tag && present
          then
            pure $
              Right $
                Just
                  ReleaseInfo
                    { riId = 9,
                      riTag = tag,
                      riAssets =
                        [ ReleaseAsset
                            { raName = tag <> "-with-submodules.tar.xz",
                              raBrowserDownloadUrl = "https://example/" <> tag,
                              raSize = Nothing
                            }
                        ]
                    }
          else pure (Right Nothing),
      roDownloadAsset = \_url dest -> do
        BS.writeFile dest bytes
        pure (Right ()),
      roCreateReleaseWithAssets = \meta _ -> do
        atomicModifyIORef' metas (\xs -> (xs <> [meta], ()))
        pure (Right ())
    }

v8DepsExcerpt :: T.Text
v8DepsExcerpt =
  T.unlines
    [ "deps = {",
      "  'third_party/llvm-build/Release+Asserts': {",
      "    'dep_type': 'gcs',",
      "    'objects': [",
      "      {",
      "        'object_name': 'Linux_x64/clang-llvmorg-23-init-10931-g20b6ec66-11.tar.xz',",
      "        'condition': 'host_os == \"linux\"',",
      "      },",
      "    ],",
      "  },",
      "  'third_party/rust-toolchain': {",
      "    'dep_type': 'gcs',",
      "    'objects': [",
      "      {",
      "        'object_name': 'Linux_x64/rust-toolchain-4c4205163abcbd08948b3efab796c543ba1ea687-4-llvmorg-23-init-10931-g20b6ec66.tar.xz',",
      "        'condition': 'host_os == \"linux\"',",
      "      },",
      "    ],",
      "  },",
      "}"
    ]

testTargetCommitishSidecarSha :: IO ()
testTargetCommitishSidecarSha =
  withSystemTempDirectory "mndz-mat-commitish-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "hk"
        pn = "hk" :: T.Text
        local = parseEbuildVersion "0.40.0"
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "hk",
              pePN = pn,
              peLocal = local,
              pePath = pkgDir </> "hk-0.40.0.ebuild"
            }
    headRef <- newIORef ("sidecar-sha" :: T.Text)
    metas <- newIORef ([] :: [ReleaseMeta])
    createDirectoryIfMissing True assetsRoot
    seedCargoLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (listFixed ["0.50.0", "0.40.0"])
        unusedGoMod
        unusedNpm
        unusedBun
        cargoTomls
        (Just overlayRoot)
    let gitOps =
          cleanGitOps
            { goLastCommit = \_ _ -> Right <$> readIORef headRef,
              goPush = \_ -> writeIORef headRef "later-head" >> pure (Right ())
            }
        releaseOps =
          releaseMissing
            { roCreateReleaseWithAssets = \meta _ -> do
                atomicModifyIORef' metas (\xs -> (xs <> [meta], ()))
                pure (Right ())
            }
    env <-
      mkMatEnv
        gitOps
        assetsRoot
        overlayRoot
        (manifestRunner pkgDir cratesKind cargoAssetBytes)
        releaseOps
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectSuccess "commitish" outcomes
    recorded <- readIORef metas
    case recorded of
      [meta] -> do
        assertEq "target_commitish is sidecar SHA" "sidecar-sha" (rmTargetCommitish meta)
        later <- readIORef headRef
        assertEq "HEAD moved after capture" "later-head" later
      other -> do
        hPutStrLn stderr ("expected one release, got " <> show (length other))
        exitFailure

testCodexSamePinReusesRustyV8 :: IO ()
testCodexSamePinReusesRustyV8 =
  withSystemTempDirectory "mndz-mat-codex-reuse-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "codex"
        pn = "codex" :: T.Text
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "codex",
              pePN = pn,
              peLocal = parseEbuildVersion "0.153.3",
              pePath = pkgDir </> "codex-0.153.3.ebuild"
            }
    cloneV8 <- newIORef (0 :: Int)
    metas <- newIORef ([] :: [ReleaseMeta])
    createDirectoryIfMissing True assetsRoot
    seedCodexLocalOk overlayRoot pkgDir pn
    writeRustyV8Sidecars assetsRoot "150.4.0" rustyV8Bytes
    depsOps <-
      mkDepsPlanOps
        (listFixed ["0.153.4", "0.153.3"])
        unusedGoMod
        unusedNpm
        unusedBun
        codexTomls
        (Just overlayRoot)
    let cargoOps =
          fakeCargoSuccessOps
            { coClone = \_ _ dest -> codexCloneWithPin "150.4.0" dest,
              coCloneRecursiveSubmodules = \_ _ _ -> do
                atomicModifyIORef' cloneV8 (\n -> (n + 1, ()))
                pure (Left "should not clone rusty_v8 on same pin")
            }
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (manifestRunner pkgDir cratesKind cargoAssetBytes)
        (rustyV8ReleaseOps True rustyV8Bytes metas)
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        cargoOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectSuccess "codex same pin" outcomes
    n <- readIORef cloneV8
    assertEq "same pin does not clone rusty_v8" 0 n
    recorded <- readIORef metas
    assertTrue
      "published crates tag"
      (any (\m -> rmTag m == "codex-0.153.4") recorded)
    assertTrue
      "did not attach rusty-v8 to crates tag"
      (not (any (\m -> rmTag m == "rusty-v8-150.4.0") recorded))
    body <- TIO.readFile (pkgDir </> "codex-0.153.4.ebuild")
    assertTrue "RUSTY_V8_VER" ("RUSTY_V8_VER=\"150.4.0\"" `T.isInfixOf` body)
    assertTrue "copied clang" ("CLANG_DIST=\"clang-old.tar.xz\"" `T.isInfixOf` body)
    assertTrue
      "rusty-v8 src tag"
      ("/rusty-v8-${RUSTY_V8_VER}/" `T.isInfixOf` body)

codexHarvestManifest :: FilePath -> EbuildRunnerLike
codexHarvestManifest pkgDir pkg name = do
  result <- manifestRunner pkgDir cratesKind cargoAssetBytes pkg name
  TIO.appendFile
    (pkgDir </> "Manifest")
    ("DIST " <> T.pack (rustyV8SnapshotBasename "150.5.0") <> " 1 SHA512 " <> digestSHA512 (hashBytes rustyV8Bytes) <> "\n")
  pure result

testCodexPinChangeHarvestsRustyV8 :: IO ()
testCodexPinChangeHarvestsRustyV8 =
  withSystemTempDirectory "mndz-mat-codex-harvest-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "codex"
        pn = "codex" :: T.Text
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "codex",
              pePN = pn,
              peLocal = parseEbuildVersion "0.153.3",
              pePath = pkgDir </> "codex-0.153.3.ebuild"
            }
    cloneV8 <- newIORef (0 :: Int)
    metas <- newIORef ([] :: [ReleaseMeta])
    createDirectoryIfMissing True assetsRoot
    seedCodexLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (listFixed ["0.153.4", "0.153.3"])
        unusedGoMod
        unusedNpm
        unusedBun
        codexTomls
        (Just overlayRoot)
    let cargoOps =
          fakeCargoSuccessOps
            { coClone = \_ _ dest -> codexCloneWithPin "150.5.0" dest,
              coCloneRecursiveSubmodules = \_url tag dest -> do
                atomicModifyIORef' cloneV8 (\n -> (n + 1, ()))
                assertEq "rusty_v8 tag" "v150.5.0" tag
                createDirectoryIfMissing True (dest </> "v8")
                TIO.writeFile (dest </> "v8" </> "DEPS") v8DepsExcerpt
                pure (Right ()),
              coPackTree = \_src dest -> do
                createDirectoryIfMissing True (takeDirectory dest)
                BS.writeFile dest rustyV8Bytes
                pure (Right ())
            }
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (codexHarvestManifest pkgDir)
        (rustyV8ReleaseOps False rustyV8Bytes metas)
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        cargoOps
        unusedVendorOps
        Nothing
    let gate =
          passThroughGate
            { ghGate = \request -> do
                case grIdentity request of
                  GatePV _ -> do
                    assertEq "crates and newly harvested V8 tags" ["codex-0.153.4", "rusty-v8-150.5.0"] (grPublishTags request)
                    assertEq "neither release published before the gate" [] =<< readIORef metas
                  GatePrune -> assertEq "prune has no release tags" [] (grPublishTags request)
                pure (GatePassed [] [])
            }
    outcomes <- applyPackagePhase1 env {aeGate = gate} overlayRoot entry
    expectSuccess "codex harvest" outcomes
    n <- readIORef cloneV8
    assertEq "missing pin clones rusty_v8" 1 n
    recorded <- readIORef metas
    assertTrue
      "published crates"
      (any (\m -> rmTag m == "codex-0.153.4") recorded)
    assertTrue
      "published rusty-v8 tag"
      (any (\m -> rmTag m == "rusty-v8-150.5.0") recorded)
    assertTrue
      "rusty-v8 name equals tag"
      (any (\m -> rmName m == "rusty-v8-150.5.0") recorded)
    body <- TIO.readFile (pkgDir </> "codex-0.153.4.ebuild")
    assertTrue "wrote pin" ("RUSTY_V8_VER=\"150.5.0\"" `T.isInfixOf` body)
    assertTrue
      "wrote clang from DEPS"
      ("CLANG_DIST=\"clang-llvmorg-23-init-10931-g20b6ec66-11.tar.xz\"" `T.isInfixOf` body)
    rustySide <-
      doesFileExist
        (assetsRoot </> "rusty-v8" </> (rustyV8SnapshotBasename "150.5.0" <> ".sha256"))
    assertTrue "rusty-v8 sidecars under rusty-v8/" rustySide
    cratesSide <-
      doesFileExist
        (assetsRoot </> "dev-util" </> "codex" </> "codex-0.153.4-crates.tar.xz.sha256")
    assertTrue "crates sidecars stay under category/package" cratesSide

testHkDoesNotHarvestRustyV8 :: IO ()
testHkDoesNotHarvestRustyV8 =
  withSystemTempDirectory "mndz-mat-hk-v8-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "hk"
        pn = "hk" :: T.Text
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "hk",
              pePN = pn,
              peLocal = parseEbuildVersion "0.40.0",
              pePath = pkgDir </> "hk-0.40.0.ebuild"
            }
    cloneV8 <- newIORef (0 :: Int)
    createDirectoryIfMissing True assetsRoot
    seedCargoLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (listFixed ["0.50.0", "0.40.0"])
        unusedGoMod
        unusedNpm
        unusedBun
        cargoTomls
        (Just overlayRoot)
    let cargoOps =
          fakeCargoSuccessOps
            { coClone = \_ _ dest -> do
                createDirectoryIfMissing True dest
                TIO.writeFile (dest </> "Cargo.lock") (v8Lock "150.4.0")
                TIO.writeFile
                  (dest </> "Cargo.toml")
                  "[package]\nname = \"hk\"\nrust-version = \"1.85.0\"\n"
                pure (Right ()),
              coCloneRecursiveSubmodules = \_ _ _ -> do
                atomicModifyIORef' cloneV8 (\n -> (n + 1, ()))
                pure (Left "hk must not harvest rusty_v8")
            }
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (manifestRunner pkgDir cratesKind cargoAssetBytes)
        releaseMissing
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        cargoOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectSuccess "hk ignores v8 pin" outcomes
    n <- readIORef cloneV8
    assertEq "hk does not clone rusty_v8" 0 n

testCodexCratesTagWithoutRustyV8NotPartial :: IO ()
testCodexCratesTagWithoutRustyV8NotPartial =
  withSystemTempDirectory "mndz-mat-codex-partial-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "codex"
        pn = "codex" :: T.Text
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "codex",
              pePN = pn,
              peLocal = parseEbuildVersion "0.153.3",
              pePath = pkgDir </> "codex-0.153.3.ebuild"
            }
    cloneV8 <- newIORef (0 :: Int)
    pycargo <- newIORef (0 :: Int)
    createDirectoryIfMissing True assetsRoot
    seedCodexLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (listFixed ["0.153.4", "0.153.3"])
        unusedGoMod
        unusedNpm
        unusedBun
        codexTomls
        (Just overlayRoot)
    let cargoOps =
          fakeCargoSuccessOps
            { coCloneRecursiveSubmodules = \_ _ _ -> do
                atomicModifyIORef' cloneV8 (\n -> (n + 1, ()))
                pure (Left "reuse must not clone rusty_v8"),
              coPycargoebuild = \_ _ _ _ -> do
                atomicModifyIORef' pycargo (\n -> (n + 1, ()))
                pure (Left "should not pycargo on crates reuse")
            }
        cratesFound = releaseFound cratesKind cargoAssetBytes
        cratesOnly =
          cratesFound
            { roGetReleaseByTag = \o r tag ->
                if "rusty-v8-" `T.isPrefixOf` tag
                  then pure (Right Nothing)
                  else roGetReleaseByTag cratesFound o r tag
            }
    env <-
      mkMatEnv
        cleanGitOps
        assetsRoot
        overlayRoot
        (manifestRunner pkgDir cratesKind cargoAssetBytes)
        cratesOnly
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        cargoOps
        unusedVendorOps
        Nothing
    outcomes <- applyPackagePhase1 env overlayRoot entry
    expectSuccess "crates tag complete without rusty-v8" outcomes
    n <- readIORef cloneV8
    assertEq "reuse does not clone rusty_v8" 0 n
    p <- readIORef pycargo
    assertEq "reuse does not pycargo" 0 p

-- | Both the crates tarball and the harvested rusty_v8 snapshot are staged
-- for one gate, and no release exists while the gate runs.
testCodexHarvestGated :: Bool -> IO ()
testCodexHarvestGated failSecondary =
  withSystemTempDirectory "mndz-mat-codex-gated-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        assetsRoot = tmp </> "assets"
        pkgDir = overlayRoot </> "dev-util" </> "codex"
        pn = "codex" :: T.Text
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" "codex",
              pePN = pn,
              peLocal = parseEbuildVersion "0.153.3",
              pePath = pkgDir </> "codex-0.153.3.ebuild"
            }
    metas <- newIORef ([] :: [ReleaseMeta])
    events <- newIORef ([] :: [T.Text])
    held <- newIORef ([] :: [HoldRequest])
    let note event = modifyIORef' events (++ [event])
        cratesTag = "codex-0.153.4"
        rustyTag = "rusty-v8-150.5.0"
        cratesFile = "codex-0.153.4-crates.tar.xz"
        rustyFile = rustyV8SnapshotBasename "150.5.0"
        releases = rustyV8ReleaseOps False rustyV8Bytes metas
        releaseOps =
          releases
            { roCreateReleaseWithAssets = \meta paths -> do
                let tag = rmTag meta
                assertEq "release gets its own distfile" [if tag == cratesTag then cratesFile else rustyFile] (map takeFileName paths)
                note ("release " <> tag)
                if failSecondary && tag == rustyTag
                  then pure (Left (ReleaseUploadFailed "injected upload failure" (ReleaseCleanupUnconfirmed "delete response lost")))
                  else roCreateReleaseWithAssets releases meta paths
            }
        git =
          cleanGitOps
            { goAddAndCommit = \root paths msg -> do
                if root == assetsRoot
                  then do
                    assertEq "three checksum sidecars per cycle" 3 (length paths)
                    mapM_ (\path -> assertTrue "sidecar exists before commit" =<< doesFileExist (root </> path)) paths
                    note ("sidecars " <> msg)
                    note ("assets commit " <> msg)
                  else note ("overlay commit " <> msg)
                pure (Right ()),
              goPush = \_ -> note "assets push" >> pure (Right ())
            }
        manifest pkg name = do
          result <- codexHarvestManifest pkgDir pkg name
          note "manifest"
          pure result
    createDirectoryIfMissing True assetsRoot
    seedCodexLocalOk overlayRoot pkgDir pn
    depsOps <-
      mkDepsPlanOps
        (listFixed ["0.153.4", "0.153.3"])
        unusedGoMod
        unusedNpm
        unusedBun
        codexTomls
        (Just overlayRoot)
    let cargoOps =
          fakeCargoSuccessOps
            { coClone = \_ _ dest -> codexCloneWithPin "150.5.0" dest,
              coCloneRecursiveSubmodules = \_url _tag dest -> do
                createDirectoryIfMissing True (dest </> "v8")
                TIO.writeFile (dest </> "v8" </> "DEPS") v8DepsExcerpt
                pure (Right ()),
              coPackTree = \_src dest -> do
                createDirectoryIfMissing True (takeDirectory dest)
                BS.writeFile dest rustyV8Bytes
                pure (Right ())
            }
    env0 <-
      mkMatEnv
        git
        assetsRoot
        overlayRoot
        manifest
        releaseOps
        depsOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        cargoOps
        unusedVendorOps
        Nothing
    let gate =
          passThroughGate
            { ghGate = \req -> do
                case grIdentity req of
                  GatePV _ -> do
                    assertEq "both distfiles reach one gate" [cratesFile, rustyFile] (map takeFileName (grStaged req))
                    assertEq "both release tags reach one gate" [cratesTag, rustyTag] (grPublishTags req)
                    assertEq "nothing published at the gate" [] =<< readIORef metas
                    assertEq "no sidecar directory at the gate" [] =<< listDirectory assetsRoot
                    note "gate"
                  GatePrune -> do
                    assertEq "prune has no distfiles" [] (grStaged req)
                    assertEq "prune has no release tags" [] (grPublishTags req)
                    note "prune gate"
                pure (GatePassed [] [])
            }
        publish =
          (aePublish env0)
            { pcVerify = \_ _ _ _ names -> do
                assertEq "both published distfiles verified" [T.pack cratesFile, T.pack rustyFile] names
                note "verify"
                pure (Right ()),
              pcPushOverlay = \_ _ _ -> note "overlay push" >> pure (Right ())
            }
        env =
          env0
            { aeGate = gate,
              aePublish = publish,
              aeEgencacheRunner = \req -> do
                result <- aeEgencacheRunner env0 req
                note "cache"
                pure result,
              aeHold = \req -> do
                modifyIORef' held (++ [req])
                note "hold"
                pure (Right "/held/codex")
            }
        cycles =
          [ "manifest",
            "cache",
            "gate",
            "sidecars dev-util/codex: 0.153.4",
            "assets commit dev-util/codex: 0.153.4",
            "assets push",
            "release " <> cratesTag,
            "sidecars rusty-v8: 150.5.0",
            "assets commit rusty-v8: 150.5.0",
            "assets push",
            "release " <> rustyTag
          ]
    outcomes <- applyPackagePhase1 env overlayRoot entry
    if failSecondary
      then do
        expectHardFail "secondary upload" "rusty-v8-150.5.0 (upload)" outcomes
        assertEq "stops before download verification and overlay commit" (cycles ++ ["hold"]) =<< readIORef events
        assertEq "only primary release completed" [cratesTag] . map rmTag =<< readIORef metas
        requests <- readIORef held
        case requests of
          [req] -> do
            assertEq "publish hold" HeldPublish (hrReason req)
            assertEq "both staged distfiles captured" [cratesFile, rustyFile] (map takeFileName (hrDistfiles req))
            assertEq
              "records completed primary and uncertain secondary"
              [ ReleaseRecord cratesTag [T.pack cratesFile] "completed" ["sidecars", "commit", "commit-head", "push", "create", "upload"] Nothing Nothing False,
                ReleaseRecord rustyTag [T.pack rustyFile] "failed" ["sidecars", "commit", "commit-head", "push", "create"] (Just "upload") (Just (ReleaseCleanupUnconfirmed "delete response lost")) True
              ]
              (hrReleases req)
          other -> assertFailure ("expected one held unit, got " <> show other)
      else do
        expectSuccess "codex gated harvest" outcomes
        let unitEvents = cycles ++ ["verify", "overlay commit dev-util/codex: 0.153.4", "overlay push"]
        assertEq "both cycles finish before verification and overlay publication" unitEvents . take (length unitEvents) =<< readIORef events
        assertEq "both releases completed" [cratesTag, rustyTag] . map rmTag =<< readIORef metas
