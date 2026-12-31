{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

-- | Unit coverage for materialize-image floors, sidecar, recipe, and ensure IO.
module Test.Ensure
  ( unitTests,
    epoch,
    mkCfg,
    mkFakeDocker,
    readSide,
    testStage3Digest,
    writeRuntimeEbuild,
    writeSidecarSatisfies,
  )
where

import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Concurrent.MVar (modifyMVar_, newMVar)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as B8
import Data.ByteString.Lazy qualified as LBS
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.List (isInfixOf)
import Data.Maybe (isJust, isNothing)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8, encodeUtf8)
import Data.Text.IO qualified as TIO
import Data.Time (UTCTime (..), addUTCTime, fromGregorian)
import Network.HTTP.Client (getUri, method, requestHeaders)
import Overlay.Version (EbuildVersion, parseEbuildVersion)
import System.Directory (createDirectoryIfMissing, createDirectoryLink, doesFileExist)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Timeout (timeout)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.HttpFake (fakeResponse, fakeResponseHeaders)
import Test.Support (renameTo)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Apply
  ( ClassifiedPvUnit (..),
    ClassifyPackageResult (..),
    DepsWork (..),
    PackagePlanResult (..),
    PlannedWork (..),
  )
import Update.Assets.Layout (localAssets)
import Update.DiskSpace
  ( DiskSpaceProbe (..),
    MaterializeClass (..),
  )
import Update.Go.Lanes
  ( CargoFloorCoverage (..),
    CargoTagFloorSnapshot (..),
    LaneTarget (..),
    RuntimeLanePlan (..),
    pattern LaneAmd64Plain,
  )
import Update.Materialize
  ( DockerInfoFacts (..),
    EnsureConfig (..),
    EnsureOutcome (..),
    GentooToolchainMetas (..),
    ImageSidecar (..),
    ImageStoreLayout (..),
    NeededFloors (..),
    RecipeArch (..),
    ResolvedInstall (..),
    ResolvedToolchain (..),
    ToolchainKind (..),
    addToolchainCacheNeedBytes,
    addToolchainLayerNeedBytes,
    addToolchainNeedBytes,
    containerdDumpNeeded,
    containerdRootUnresolvedMessage,
    decodeImageSidecar,
    defaultMaterializeSidecarDirFromEnv,
    emptyFloors,
    encodeImageSidecar,
    ensureFailedMessage,
    ensureMaterializeImage,
    ensureNodeGypBootstrap,
    ensureToolsImage,
    firstImageCacheNeedBytes,
    firstImageLayerNeedBytes,
    firstImageNeedBytes,
    floorsSatisfy,
    fullPathKeysFromClassify,
    imageDiskInsufficientMessage,
    imageSidecarSchemaVersion,
    imageStoreLayout,
    imageStoreUnresolvedMessage,
    imageWouldBuild,
    isBundledContainerdAddress,
    lookupRecipeArch,
    materializeGeneratorId,
    neededFloorsFromClassified,
    newBuildObserver,
    newestOverlayAtoms,
    overlayBunFloorFromMetas,
    overrideUnusableMessage,
    parseContainerdDump,
    parseDockerInfoJson,
    plannedGitMvVersion,
    plannedNewestVersion,
    providerFallbackWarning,
    prunePreviousMaterializeImage,
    readOverlayNodeGypFloor,
    readOverlayQlotFloor,
    recordedToolchains,
    renderMaterializeDockerfile,
    resolveNeededInstalls,
    resolveToolchain,
    sidecarImageJsonPath,
    stage3DigestWith,
    toolsImageExists,
    unionFloors,
    unmappedArchMessage,
    withoutFailedProviders,
  )
import Update.OverlayTree (newTreeLock, withNewTreeLock)
import Update.Process
  ( ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
  )
import Update.Process.Docker
  ( defaultMaterializeImage,
    inspectMaterializeImage,
    materializeImageEnvVar,
    missingImageMessage,
  )
import Update.Runtime.Ceilings (RuntimeEbuildMeta (..), discoverBunBinMetas)
import Update.Types
  ( CargoSource (..),
    EcosystemSpec (..),
    PackageKey,
    UpdateSource (..),
    mkPackageKey,
  )

ensureImage :: EnsureConfig -> NeededFloors -> IO (Either T.Text EnsureOutcome)
ensureImage cfg needed = do
  lock <- newTreeLock
  ensureMaterializeImage lock cfg needed

unitTests :: TestTree
unitTests =
  testGroup
    "Ensure"
    [ testCase "union/satisfy Go floors" testUnionSatisfy,
      testCase "Bun-only first image omits SBCL" testBunOnlyOmitsSbcl,
      testCase "pin-only bun-bin is not SLOT=0 for image floor" testPinOnlyBunBinNotImageFloor,
      testCase "rust-bin preferred over plain rust" testResolvePrefersRustBin,
      testCase "sbcl without -bin picks source and ~amd64 accept" testResolveSbclNoBinTilde,
      testCase "missing ebuilds at floor is a resolve miss" testResolveMissingFloorMiss,
      testCase "floor 0 is unversioned; ~arch only without plain ebuild" testResolveFloorZero,
      testCase "full-path 1.24 + reuse 1.26 → Go floor 1.24" testFullPathFloorIgnoresReuseSibling,
      testCase "Cargo declared tag floor feeds ensure" testCargoDeclaredTagFloorFeedsEnsure,
      testCase "Cargo selection 0.0.0 is not an image floor" testCargoAbsenceNotImageFloor,
      testCase "render contains ::mndz and no official tarball URLs" testRenderMndzNoOfficial,
      testCase "FEATURES keeps Portage sandboxes on" testRenderFeaturesKeepSandboxes,
      testCase "prune RUN follows Go and SBCL toolchain emerges" testRenderPruneAfterToolchains,
      testCase "uname map splits KEYWORDS from OpenRC Hub tag" testLookupRecipeArch,
      testCase "x86_64 recipe uses amd64-openrc FROM and ~amd64 keywords" testAmd64OpenrcRecipe,
      testCase "ppc64le recipe uses ppc64le-openrc FROM and ~ppc64 keywords" testPpc64leOpenrcRecipe,
      testCase "SBCL testing floor is one emerge plus ::gentoo ~amd64" testRenderSbclTestingFloor,
      testCase "i686 SBCL recipe uses /usr/lib/sbcl ENV" testRenderSbclX86Libdir,
      testCase "missing sidecar field is a miss" testMissingSidecarField,
      testCase "the recorded toolchains come from a usable record only" testRecordedToolchains,
      testCase "a tool directory that cannot be read is not absent" testToolDirectory,
      testCase "skip docker build when satisfies" testSkipWhenSatisfies,
      testCase "recipe reads the managed tree and pins stage3" testRecipeManagedTree,
      testCase "Synced tree leaves a satisfying image" testSyncedTreeNoBuild,
      testCase "Docker build progress records" testBuildProgress,
      testCase "Docker single build fallback" testBuildFallback,
      testCase "Build sees the planning tree" testBuildSeesPlanningTree,
      testCase "Newer stage3 rebuilds" testNewerStage3Rebuilds,
      testCase "Same stage3 resets the timer" testSameStage3ResetsTimer,
      testCase "Registry unreachable keeps the image" testRegistryUnreachable,
      testCase "node-gyp bootstrap builds a separate Node image and reuses it" testNodeGypBootstrapImage,
      testCase "Override tag skips the base check" testOverrideSkipsBaseCheck,
      testCase "registry digest: token then HEAD manifest" testRegistryDigest,
      testCase "tools image reuses the recorded image" testToolsImageRecorded,
      testCase "tools image uses the override tag" testToolsImageOverride,
      testCase "GitMv-only update on a fresh host builds a base-only image" testToolsImageBaseOnly,
      testCase "tools image exists only while Docker has it" testToolsImageExists,
      testCase "generator mismatch rebuilds despite floors" (testGeneratorMismatchRebuilds "mndz-overlay-manager-materialize-8"),
      testCase "sandbox opt-out generator rebuilds once" (testGeneratorMismatchRebuilds "mndz-overlay-manager-materialize-10"),
      testCase "newer overlay qlot rebuilds despite language floors" testNewerQlotRebuilds,
      testCase "newer overlay node-gyp rebuilds despite language floors" testNewerNodeGypRebuilds,
      testCase "recorded bun-bin above the overlay is capped on rebuild" testRecordedBunAboveOverlayCapped,
      testCase "recorded bun-bin above the overlay still reuses" testRecordedBunAboveOverlayReuses,
      testCase "recorded overlay tools behind the overlay are raised on rebuild" testRecordedToolRaised,
      testCase "a rebuild takes the newest version that is for this host" testRecordedToolForHost,
      testCase "a recorded tool without a version for this host keeps its version" testRecordedToolNotForHost,
      testCase "the predicted rebuild is what ensure does" testPredictedRebuild,
      testCase "no rebuild is predicted where ensure cannot build" testNoRebuildPredicted,
      testCase "recorded bun-bin with no overlay ebuild stays unsatisfiable" testRecordedBunMissingOverlayUnsatisfiable,
      testCase "failed bun-bin drops the withheld consumer's hypothetical Bun floor" testFailedBunDropsHypoFloor,
      testCase "failed qlot reads its HEAD version, not the planned one" testFailedQlotReadsHead,
      testCase "no failed provider keeps every floor" testNoFailedProviderKeepsFloors,
      testCase "fallback warning names the provider and both versions" testProviderFallbackWarning,
      testCase "bun recipe emerges overlay node-gyp after node" testBunRecipeEmergesNodeGypAfterNode,
      testCase "Go-only recipe omits node-gyp" testGoOnlyOmitsNodeGyp,
      testCase "Uv recipe emerges python slot then uv after rust" testUvRecipePythonAndUv,
      testCase "Pdm recipe emerges python slot then pdm" testPdmRecipePythonAndPdm,
      testCase "unmapped uname hard-fails without docker build" testUnmappedDefaultNoBuild,
      testCase "override on unmapped uname skips generate" testOverrideUnmappedNoBuild,
      testCase "override missing hard-fails without build" testOverrideMissingNoBuild,
      testCase "a raising command runner is a failed ensure" testRaisingRunnerIsFailedEnsure,
      testCase "an asynchronous exception is not a failed ensure" testAsyncExceptionNotFailedEnsure,
      testCase "fake build records union satisfies" testFakeBuildRecordsUnion,
      testCase "parse docker info overlay2 and snapshotter sockets" testParseDockerInfoFixtures,
      testCase "parse containerd dump root and root_path" testParseContainerdDump,
      testCase "pure image store layout classic bundled system" testImageStoreLayout,
      testCase "role bounds combined vs split" testRoleBounds,
      testCase "image disk gate skipped when satisfies" testDiskGateSkippedWhenSatisfies,
      testCase "first build fails early on tiny disk" testFirstBuildDiskFail,
      testCase "system containerd: tight data-root still builds" testSystemDataRootTight,
      testCase "system containerd: tight containerd root fails" testSystemContainerdShort,
      testCase "split store ample overlay tiny still builds" testSplitAmpleOverlayTiny,
      testCase "system snapshotter dump miss fails closed" testSnapshotterDumpMiss,
      testCase "system snapshotter missing root fails closed" testSnapshotterRootMissing,
      testCase "bundled snapshotter does not dump containerd" testBundledSnapshotterNoDump,
      testCase "resolve miss does not invoke docker build" testResolveMissNoBuild,
      testCase "prune rmi unused previous id then image prune -f" testPruneRmiThenPruneF,
      testCase "inspect missing image uses ensure copy not Dockerfile recipe" testInspectMissingMessage,
      testCase "default sidecar path under HOME" testDefaultSidecarPath
    ]

------------------------------------------------------------------------
-- Pure floors / recipe / sidecar
------------------------------------------------------------------------

testUnionSatisfy :: IO ()
testUnionSatisfy = do
  let recorded = emptyFloors {nfGo = Just "1.26.5"}
      needed = emptyFloors {nfGo = Just "1.26.4"}
      bunOnly = emptyFloors {nfBun = Just "1.3.0"}
  assertTrue "1.26.5 satisfies 1.26.4" (floorsSatisfy recorded needed)
  assertTrue "1.26.4 does not satisfy 1.26.5" (not (floorsSatisfy needed recorded))
  assertTrue "missing Go does not satisfy" (not (floorsSatisfy emptyFloors needed))
  let unioned = unionFloors recorded bunOnly
  assertEq "union keeps Go" (Just "1.26.5") (nfGo unioned)
  assertEq "union adds Bun" (Just "1.3.0") (nfBun unioned)
  assertEq "union does not invent SBCL" Nothing (nfSbcl unioned)
  assertEq "union does not invent qlot" Nothing (nfQlot unioned)
  assertEq "union does not invent node-gyp" Nothing (nfNodeGyp unioned)
  let recQlot = emptyFloors {nfQlot = Just "1.8.4"}
      needQlot = emptyFloors {nfQlot = Just "1.8.5"}
  assertTrue "1.8.5 does not satisfy as recorded 1.8.4" (not (floorsSatisfy recQlot needQlot))
  assertTrue "missing recorded qlot is a miss" (not (floorsSatisfy emptyFloors needQlot))
  assertTrue "1.8.5 satisfies 1.8.4" (floorsSatisfy needQlot recQlot)
  let recGyp = emptyFloors {nfNodeGyp = Just "13.0.0"}
      needGyp = emptyFloors {nfNodeGyp = Just "13.0.1"}
  assertTrue "13.0.1 does not satisfy as recorded 13.0.0" (not (floorsSatisfy recGyp needGyp))
  assertTrue "missing recorded node-gyp is a miss" (not (floorsSatisfy emptyFloors needGyp))
  assertTrue "13.0.1 satisfies 13.0.0" (floorsSatisfy needGyp recGyp)
  let oldJson =
        "{\"go\":\"1.26.5\"}"
  case decodeImageSidecar
    ( encodeUtf8
        "{\"version\":1,\"id\":\"sha256:x\",\"tag\":\"t\",\"satisfies\":"
        <> encodeUtf8 oldJson
        <> ",\"generator\":\"g\",\"built_at\":\"2026-01-01T00:00:00Z\"}"
    ) of
    Left err -> assertFailure ("old sidecar decode: " <> err)
    Right side ->
      assertEq "old sidecar nodeGyp missing" Nothing (nfNodeGyp (isSatisfies side))
        >> assertEq "old sidecar pdm missing" Nothing (nfPdm (isSatisfies side))
        >> assertEq "old sidecar has no stage3 digest (base check due)" Nothing (isStage3Digest side)
        >> assertEq "old sidecar has no base check" Nothing (isLastBaseCheck side)

testBunOnlyOmitsSbcl :: IO ()
testBunOnlyOmitsSbcl = do
  let key = mkPackageKey "dev-util" "ralph-tui"
      classify =
        [ ClassifyOk
            key
            [ ClassifiedPvUnit
                { cpuKey = key,
                  cpuPN = "ralph-tui",
                  cpuPV = parseEbuildVersion "1.0.0",
                  cpuEco = Bun,
                  cpuClass = FullNpmBun,
                  cpuTempBaseline = Nothing,
                  cpuDistFetch = 0,
                  cpuFetchWarnings = []
                }
            ]
        ]
      plan =
        [ PlanNeedsWork key $
            PlannedDeps
              DepsWork
                { pdEco = Bun,
                  pdSource = GitHub "subsy" "ralph-tui" "v",
                  pdPlan = bunPlan "1.2.0",
                  pdLanePlan = bunPlan "1.2.0",
                  pdLocalPVs = [],
                  pdContentFix = [parseEbuildVersion "1.0.0"],
                  pdArchitectureChanges = [],
                  pdForceFull = [],
                  pdAssets = localAssets [],
                  pdRefused = [],
                  pdHypoProvider = Nothing
                }
        ]
      needed = neededFloorsFromClassified classify plan (Just "1.2.0") Nothing (Just "13.0.0")
  assertEq "bun floor" (Just "1.2.0") (nfBun needed)
  assertEq "node-gyp floor when bun" (Just "13.0.0") (nfNodeGyp needed)
  assertEq "no SBCL on first bun-only" Nothing (nfSbcl needed)
  assertEq "no qlot on bun-only" Nothing (nfQlot needed)
  assertEq "no Go on bun-only" Nothing (nfGo needed)
  df <- renderMapped "x86_64" [bunInstall "1.2.0" "amd64"]
  assertTrue "recipe has bun-bin" ("dev-lang/bun-bin" `T.isInfixOf` df)
  assertTrue "recipe bun-bin is :0" (">=dev-lang/bun-bin-1.2.0:0::mndz" `T.isInfixOf` df)
  assertTrue "recipe omits sbcl emerge" (not ("dev-lisp/sbcl" `T.isInfixOf` df))
  assertTrue "bun-only omits SBCL_HOME" (not ("SBCL_HOME" `T.isInfixOf` df))
  assertTrue "bun-only omits qlot" (not ("dev-lisp/qlot" `T.isInfixOf` df))
  assertTrue "base still emerges wget" ("net-misc/wget" `T.isInfixOf` df)
  assertGentoolkitInBase "bun-only" df
  assertPortageCacheIds "bun-only" df
  assertPruneRun "bun-only" df

testPinOnlyBunBinNotImageFloor :: IO ()
testPinOnlyBunBinNotImageFloor =
  withSystemTempDirectory "om-ensure-pin-only" $ \tmp -> do
    let pkgDir = tmp </> "dev-lang" </> "bun-bin"
    createDirectoryIfMissing True pkgDir
    TIO.writeFile
      (pkgDir </> "bun-bin-1.3.14.ebuild")
      "EAPI=8\nSLOT=\"1.3.14\"\nKEYWORDS=\"~amd64\"\n"
    metas <- withNewTreeLock $ \tree -> discoverBunBinMetas tree tmp
    case metas of
      Left err -> assertFailure (T.unpack err)
      Right ms -> do
        assertEq "pin slot ignored" [] ms
        assertEq "no overlay bun floor" Nothing (overlayBunFloorFromMetas ms)

testResolvePrefersRustBin :: IO ()
testResolvePrefersRustBin = do
  let binMetas = [meta "1.88.0" ["~amd64"]]
      srcMetas = [meta "1.88.0" ["amd64"]]
  rt <-
    assertResolved "rust-bin" $
      resolveToolchain
        "amd64"
        "1.88.0"
        "dev-lang/rust-bin"
        binMetas
        "dev-lang/rust"
        srcMetas
        "gentoo"
  assertEq "atom" "dev-lang/rust-bin" (rtAtom rt)
  assertEq "emerge" ">=dev-lang/rust-bin-1.88.0" (rtEmergeSpec rt)
  assertEq
    "accept"
    (Just ">=dev-lang/rust-bin-1.88.0::gentoo ~amd64")
    (rtAcceptLine rt)

testResolveSbclNoBinTilde :: IO ()
testResolveSbclNoBinTilde = do
  rt <-
    assertResolved "sbcl" $
      resolveToolchain
        "amd64"
        "2.6.6"
        "dev-lisp/sbcl-bin"
        []
        "dev-lisp/sbcl"
        [meta "2.6.6" ["~amd64"]]
        "gentoo"
  assertEq "atom" "dev-lisp/sbcl" (rtAtom rt)
  assertEq "emerge" ">=dev-lisp/sbcl-2.6.6" (rtEmergeSpec rt)
  assertEq
    "accept"
    (Just ">=dev-lisp/sbcl-2.6.6::gentoo ~amd64")
    (rtAcceptLine rt)

testResolveMissingFloorMiss :: IO ()
testResolveMissingFloorMiss = do
  case resolveToolchain
    "amd64"
    "2.7.0"
    "dev-lisp/sbcl-bin"
    []
    "dev-lisp/sbcl"
    [meta "2.6.6" ["~amd64"]]
    "gentoo" of
    Left msg ->
      assertTrue "names floor" ("2.7.0" `T.isInfixOf` msg)
    Right rt ->
      assertFailure ("expected miss, got " <> show rt)

testResolveFloorZero :: IO ()
testResolveFloorZero = do
  plain <-
    assertResolved "floor0-plain" $
      resolveToolchain
        "amd64"
        "0"
        "dev-lang/go-bin"
        []
        "dev-lang/go"
        [meta "1.26.5" ["amd64"]]
        "gentoo"
  assertEq "unversioned emerge" "dev-lang/go" (rtEmergeSpec plain)
  assertEq "no accept when plain exists" Nothing (rtAcceptLine plain)
  tilde <-
    assertResolved "floor0-tilde" $
      resolveToolchain
        "amd64"
        "0"
        "dev-lang/go-bin"
        []
        "dev-lang/go"
        [meta "1.26.5" ["~amd64"]]
        "gentoo"
  assertEq "unversioned emerge tilde" "dev-lang/go" (rtEmergeSpec tilde)
  assertEq
    "accept without version"
    (Just "dev-lang/go::gentoo ~amd64")
    (rtAcceptLine tilde)

testFullPathFloorIgnoresReuseSibling :: IO ()
testFullPathFloorIgnoresReuseSibling = do
  let key = mkPackageKey "app-misc" "dolt"
      pvFull = parseEbuildVersion "1.0.0"
      pvReuse = parseEbuildVersion "1.1.0"
      classify =
        [ ClassifyOk
            key
            [ ClassifiedPvUnit
                { cpuKey = key,
                  cpuPN = "dolt",
                  cpuPV = pvFull,
                  cpuEco = Go Nothing,
                  cpuClass = FullGo,
                  cpuTempBaseline = Nothing,
                  cpuDistFetch = 0,
                  cpuFetchWarnings = []
                },
              ClassifiedPvUnit
                { cpuKey = key,
                  cpuPN = "dolt",
                  cpuPV = pvReuse,
                  cpuEco = Go Nothing,
                  cpuClass = ReusePath,
                  cpuTempBaseline = Nothing,
                  cpuDistFetch = 0,
                  cpuFetchWarnings = []
                }
            ]
        ]
      lanePlan =
        goPlan
          [ (pvFull, "1.24.0"),
            (pvReuse, "1.26.5")
          ]
      plan =
        [ PlanNeedsWork key $
            PlannedDeps
              DepsWork
                { pdEco = Go Nothing,
                  pdSource = GitHub "dolthub" "dolt" "v",
                  pdPlan = lanePlan,
                  pdLanePlan = lanePlan,
                  pdLocalPVs = [pvFull, pvReuse],
                  pdContentFix = [],
                  pdArchitectureChanges = [],
                  pdForceFull = [],
                  pdAssets = localAssets [],
                  pdRefused = [],
                  pdHypoProvider = Nothing
                }
        ]
      needed = neededFloorsFromClassified classify plan Nothing Nothing (Just "13.0.0")
  assertEq "Go floor from full-path PV only" (Just "1.24.0") (nfGo needed)
  assertEq "no unused toolchains" Nothing (nfSbcl needed)
  assertEq "no qlot without SBCL" Nothing (nfQlot needed)
  assertEq "no node-gyp without bun or node" Nothing (nfNodeGyp needed)

testCargoDeclaredTagFloorFeedsEnsure :: IO ()
testCargoDeclaredTagFloorFeedsEnsure = do
  let key = mkPackageKey "dev-util" "usage"
      pv = parseEbuildVersion "6.4.1"
      classify =
        [ ClassifyOk
            key
            [ ClassifiedPvUnit
                { cpuKey = key,
                  cpuPN = "usage",
                  cpuPV = pv,
                  cpuEco = Cargo Nothing (Just "cli") CargoGitTag,
                  cpuClass = FullCargo,
                  cpuTempBaseline = Nothing,
                  cpuDistFetch = 0,
                  cpuFetchWarnings = []
                }
            ]
        ]
      plan =
        [ PlanNeedsWork key $
            PlannedDeps
              DepsWork
                { pdEco = Cargo Nothing (Just "cli") CargoGitTag,
                  pdSource = GitHub "jdx" "usage" "v",
                  pdPlan = cargoPlan pv (Just "1.91.0") "1.91.0",
                  pdLanePlan = cargoPlan pv (Just "1.91.0") "1.91.0",
                  pdLocalPVs = [],
                  pdContentFix = [pv],
                  pdArchitectureChanges = [],
                  pdForceFull = [pv],
                  pdAssets = localAssets [],
                  pdRefused = [],
                  pdHypoProvider = Nothing
                }
        ]
      needed = neededFloorsFromClassified classify plan Nothing Nothing (Just "13.0.0")
  assertEq "declared tag floor" (Just "1.91.0") (nfRust needed)

testCargoAbsenceNotImageFloor :: IO ()
testCargoAbsenceNotImageFloor = do
  let key = mkPackageKey "dev-util" "hk"
      pv = parseEbuildVersion "0.50.0"
      classify =
        [ ClassifyOk
            key
            [ ClassifiedPvUnit
                { cpuKey = key,
                  cpuPN = "hk",
                  cpuPV = pv,
                  cpuEco = Cargo Nothing Nothing CargoGitTag,
                  cpuClass = FullCargo,
                  cpuTempBaseline = Nothing,
                  cpuDistFetch = 0,
                  cpuFetchWarnings = []
                }
            ]
        ]
      plan =
        [ PlanNeedsWork key $
            PlannedDeps
              DepsWork
                { pdEco = Cargo Nothing Nothing CargoGitTag,
                  pdSource = GitHub "jdx" "hk" "v",
                  pdPlan = cargoPlan pv Nothing "0.0.0",
                  pdLanePlan = cargoPlan pv Nothing "0.0.0",
                  pdLocalPVs = [],
                  pdContentFix = [pv],
                  pdArchitectureChanges = [],
                  pdForceFull = [pv],
                  pdAssets = localAssets [],
                  pdRefused = [],
                  pdHypoProvider = Nothing
                }
        ]
      needed = neededFloorsFromClassified classify plan Nothing Nothing (Just "13.0.0")
  assertTrue "not 0.0.0" (nfRust needed /= Just "0.0.0")
  assertEq "absence is unversioned rust" (Just "0") (nfRust needed)

testRenderFeaturesKeepSandboxes :: IO ()
testRenderFeaturesKeepSandboxes = do
  df <- renderMapped "x86_64" [goInstall "1.26.5"]
  let featureLines = [l | l <- T.lines df, "ENV FEATURES=" `T.isPrefixOf` l]
  case featureLines of
    [line] -> do
      let tokens = T.words (T.filter (/= '"') (T.drop (T.length "ENV FEATURES=") line))
      assertTrue "getbinpkg" ("getbinpkg" `elem` tokens)
      assertTrue "buildpkg" ("buildpkg" `elem` tokens)
      assertTrue
        "no sandbox opt-out"
        (not (any (\t -> "-" `T.isPrefixOf` t && "sandbox" `T.isInfixOf` t) tokens))
      assertTrue "no userpriv opt-out" ("-userpriv" `notElem` tokens)
    other -> assertFailure ("expected one FEATURES line, got " <> show other)

testRenderMndzNoOfficial :: IO ()
testRenderMndzNoOfficial = do
  df <-
    renderMapped
      "x86_64"
      [goInstall "1.26.5", bunInstall "1.2.21" "amd64"]
  assertTrue "::mndz" ("::mndz" `T.isInfixOf` df)
  assertTrue
    "accept_keywords bun-bin"
    (">=dev-lang/bun-bin-1.2.21:0::mndz ~amd64" `T.isInfixOf` df)
  assertTrue "go via portage" ("dev-lang/go" `T.isInfixOf` df)
  assertTrue "no go.dev" (not ("go.dev" `T.isInfixOf` df))
  assertTrue "no nodejs.org" (not ("nodejs.org" `T.isInfixOf` df))
  assertTrue
    "no bun github zip"
    (not ("github.com/oven-sh/bun" `T.isInfixOf` df))
  assertTrue "overlay bind ro" (",ro" `T.isInfixOf` df)
  assertTrue "DISTDIR cache" ("/var/cache/distfiles" `T.isInfixOf` df)
  assertTrue "PKGDIR cache" ("/var/cache/binpkgs" `T.isInfixOf` df)
  assertTrue "buildpkg FEATURES" ("buildpkg" `T.isInfixOf` df)
  assertTrue "usepkg" ("--usepkg" `T.isInfixOf` df)
  assertTrue
    "stable distfiles cache id"
    ("id=mndz-materialize-distfiles" `T.isInfixOf` df)
  assertTrue
    "stable binpkgs cache id"
    ("id=mndz-materialize-binpkgs" `T.isInfixOf` df)
  assertTrue
    "stable binhost cache id"
    ("id=mndz-materialize-binhost" `T.isInfixOf` df)
  assertPortageCacheIds "go+bun" df
  assertGentoolkitInBase "go+bun" df
  assertTrue "no sbcl-bin ||" (not ("sbcl-bin" `T.isInfixOf` df))
  assertTrue "no shell fallback" (not ("|| emerge" `T.isInfixOf` df))
  assertMndzReposSnippet df
  let bunRuns = filter ("dev-lang/bun-bin" `T.isInfixOf`) (dockerfileRuns df)
  assertTrue "bun has a RUN" (not (null bunRuns))
  mapM_ (assertOverlayBindRun "bun") bunRuns
  let goRuns = filter ("dev-lang/go" `T.isInfixOf`) (dockerfileRuns df)
  mapM_ (assertNoMndzBind "go") goRuns

testLookupRecipeArch :: IO ()
testLookupRecipeArch = do
  let rows =
        [ ("x86_64", "amd64", "amd64-openrc"),
          ("amd64", "amd64", "amd64-openrc"),
          ("aarch64", "arm64", "arm64-openrc"),
          ("arm64", "arm64", "arm64-openrc"),
          ("ppc64le", "ppc64", "ppc64le-openrc"),
          ("riscv64", "riscv", "rv64_lp64d-openrc"),
          ("s390x", "s390", "s390x-openrc"),
          ("i686", "x86", "i686-openrc"),
          ("i386", "x86", "i686-openrc"),
          ("armv7l", "arm", "armv7a_hardfp-openrc"),
          ("armv6l", "arm", "armv6j_hardfp-openrc")
        ]
  mapM_ assertMapped rows
  assertTrue "sparc64 is a miss" (isNothing (lookupRecipeArch "sparc64"))
  assertTrue "ppc64 BE is a miss" (isNothing (lookupRecipeArch "ppc64"))
  assertTrue "loongarch64 is a miss" (isNothing (lookupRecipeArch "loongarch64"))
  where
    assertMapped (uname, kw, hub) =
      case lookupRecipeArch uname of
        Nothing -> assertFailure (uname <> " should map")
        Just arch -> do
          assertEq (uname <> " keywords") kw (raKeywords arch)
          assertEq (uname <> " hub") hub (raHubTag arch)

testAmd64OpenrcRecipe :: IO ()
testAmd64OpenrcRecipe = do
  df <- renderMapped "x86_64" [bunInstall "1.2.21" "amd64"]
  assertTrue
    "OpenRC FROM"
    ("FROM gentoo/stage3:amd64-openrc" `T.isInfixOf` df)
  assertTrue
    "not fossil amd64 FROM line"
    (not ("FROM gentoo/stage3:amd64\n" `T.isInfixOf` df))
  assertTrue
    "bun-bin KEYWORDS"
    (">=dev-lang/bun-bin-1.2.21:0::mndz ~amd64" `T.isInfixOf` df)

testPpc64leOpenrcRecipe :: IO ()
testPpc64leOpenrcRecipe = do
  df <- renderMapped "ppc64le" [bunInstall "1.2.21" "ppc64"]
  assertTrue
    "OpenRC FROM"
    ("FROM gentoo/stage3:ppc64le-openrc" `T.isInfixOf` df)
  assertTrue
    "bun-bin KEYWORDS ppc64"
    (">=dev-lang/bun-bin-1.2.21:0::mndz ~ppc64" `T.isInfixOf` df)

testRenderSbclTestingFloor :: IO ()
testRenderSbclTestingFloor = do
  rt <-
    assertResolved "sbcl-render" $
      resolveToolchain
        "amd64"
        "2.6.6"
        "dev-lisp/sbcl-bin"
        []
        "dev-lisp/sbcl"
        [meta "2.6.6" ["~amd64"]]
        "gentoo"
  df <-
    renderMapped
      "x86_64"
      [ rustInstall,
        ResolvedInstall TkSbcl rt,
        overlayQlotInstall "1.8.4" "amd64"
      ]
  assertEq
    "one versioned sbcl emerge"
    1
    (T.count "emerge -n \">=dev-lisp/sbcl-2.6.6\"" df)
  assertTrue
    "accept ::gentoo ~amd64"
    (">=dev-lisp/sbcl-2.6.6::gentoo ~amd64" `T.isInfixOf` df)
  assertTrue "no sbcl-bin" (not ("sbcl-bin" `T.isInfixOf` df))
  assertTrue "no shell || fallback" (not ("|| emerge" `T.isInfixOf` df))
  assertTrue "no source USE" (not ("[source]" `T.isInfixOf` df))
  assertTrue
    "ENV SBCL_HOME lib64"
    ("ENV SBCL_HOME=/usr/lib64/sbcl" `T.isInfixOf` df)
  assertTrue
    "ENV SBCL_SOURCE_ROOT lib64"
    ("ENV SBCL_SOURCE_ROOT=/usr/lib64/sbcl/src" `T.isInfixOf` df)
  let (beforeQlot, _) = T.breakOn "dev-lisp/qlot" df
  assertTrue
    "ENV HOME before qlot"
    ("ENV SBCL_HOME=/usr/lib64/sbcl" `T.isInfixOf` beforeQlot)
  assertTrue
    "ENV SOURCE_ROOT before qlot"
    ("ENV SBCL_SOURCE_ROOT=/usr/lib64/sbcl/src" `T.isInfixOf` beforeQlot)
  assertTrue
    "qlot emerge spec"
    (">=dev-lisp/qlot-1.8.4::mndz" `T.isInfixOf` df)
  assertTrue
    "qlot accept ::mndz ~amd64"
    (">=dev-lisp/qlot-1.8.4::mndz ~amd64" `T.isInfixOf` df)
  assertTrue
    "no Quicklisp installer fetch"
    (not ("beta.quicklisp.org" `T.isInfixOf` df))
  let qlotRuns = filter ("dev-lisp/qlot" `T.isInfixOf`) (dockerfileRuns df)
  assertTrue "qlot has a RUN" (not (null qlotRuns))
  mapM_ (assertOverlayBindRun "qlot") qlotRuns
  assertMndzReposSnippet df
  let cargoRuns = filter ("app-portage/pycargoebuild" `T.isInfixOf`) (dockerfileRuns df)
  assertTrue "pycargoebuild has a RUN" (not (null cargoRuns))
  mapM_ (assertNoMndzBind "pycargoebuild") cargoRuns
  let sbclRuns = filter ("dev-lisp/sbcl" `T.isInfixOf`) (dockerfileRuns df)
  mapM_ (assertNoMndzBind "sbcl") sbclRuns
  assertTrue "base still emerges wget" ("net-misc/wget" `T.isInfixOf` df)
  assertTrue "base still emerges aria2" ("net-misc/aria2" `T.isInfixOf` df)
  assertPortageCacheIds "sbcl+qlot" df
  assertGentoolkitInBase "sbcl+qlot" df
  assertPruneRun "sbcl+qlot" df

testRenderSbclX86Libdir :: IO ()
testRenderSbclX86Libdir = do
  let rt =
        ResolvedToolchain
          { rtAtom = "dev-lisp/sbcl",
            rtEmergeSpec = ">=dev-lisp/sbcl-2.6.6",
            rtAcceptLine = Just ">=dev-lisp/sbcl-2.6.6::gentoo ~x86"
          }
  df <-
    renderMapped
      "i686"
      [ResolvedInstall TkSbcl rt, overlayQlotInstall "1.8.4" "x86"]
  assertTrue
    "ENV SBCL_HOME lib"
    ("ENV SBCL_HOME=/usr/lib/sbcl" `T.isInfixOf` df)
  assertTrue
    "ENV SBCL_SOURCE_ROOT lib"
    ("ENV SBCL_SOURCE_ROOT=/usr/lib/sbcl/src" `T.isInfixOf` df)
  assertTrue
    "not lib64 on x86"
    (not ("/usr/lib64/sbcl" `T.isInfixOf` df))
  assertTrue
    "qlot emerge spec"
    (">=dev-lisp/qlot-1.8.4::mndz" `T.isInfixOf` df)
  assertTrue
    "no Quicklisp installer fetch"
    (not ("beta.quicklisp.org" `T.isInfixOf` df))
  let qlotRuns = filter ("dev-lisp/qlot" `T.isInfixOf`) (dockerfileRuns df)
  assertTrue "qlot has a RUN" (not (null qlotRuns))
  mapM_ (assertOverlayBindRun "qlot") qlotRuns
  assertMndzReposSnippet df

renderMapped :: String -> [ResolvedInstall] -> IO T.Text
renderMapped uname installs =
  case lookupRecipeArch uname of
    Nothing -> assertFailure (uname <> " should map")
    Just arch -> pure (renderMaterializeDockerfile arch testStage3Digest installs)

threeCacheIds :: [T.Text]
threeCacheIds =
  [ "id=mndz-materialize-distfiles",
    "id=mndz-materialize-binpkgs",
    "id=mndz-materialize-binhost"
  ]

dockerfileRuns :: T.Text -> [T.Text]
dockerfileRuns = T.splitOn "RUN "

overlayRepoMount :: T.Text
overlayRepoMount =
  "--mount=type=bind,from=overlay,source=/,target=/var/db/repos/mndz,ro"

overlayConfMount :: T.Text
overlayConfMount =
  "--mount=type=bind,from=mndz-repos,source=/mndz.conf,target=/etc/portage/repos.conf/mndz.conf,ro"

-- | Scratch-stage @[mndz]@ snippet sits before the stage3 image and is not
-- written with a shell redirect.
assertMndzReposSnippet :: T.Text -> IO ()
assertMndzReposSnippet df = do
  let (beforeStage3, _) = T.breakOn "FROM gentoo/stage3:" df
  assertTrue
    "scratch stage before stage3"
    ("FROM scratch AS mndz-repos" `T.isInfixOf` beforeStage3)
  assertTrue
    "quoted heredoc copy"
    ("COPY <<'EOF' /mndz.conf" `T.isInfixOf` beforeStage3)
  assertTrue
    "location = /var/db/repos/mndz"
    ("location = /var/db/repos/mndz" `T.isInfixOf` beforeStage3)
  assertTrue
    "master = gentoo"
    ("master = gentoo" `T.isInfixOf` beforeStage3)
  assertTrue
    "auto-sync = no"
    ("auto-sync = no" `T.isInfixOf` beforeStage3)
  assertTrue
    "no shell redirect of mndz.conf"
    (not ("> /etc/portage/repos.conf/mndz.conf" `T.isInfixOf` df))

assertOverlayBindRun :: String -> T.Text -> IO ()
assertOverlayBindRun label run = do
  assertTrue (label <> " from=overlay") ("from=overlay" `T.isInfixOf` run)
  assertTrue (label <> " mounts /var/db/repos/mndz") (overlayRepoMount `T.isInfixOf` run)
  assertTrue (label <> " mounts mndz.conf") (overlayConfMount `T.isInfixOf` run)

assertNoMndzBind :: String -> T.Text -> IO ()
assertNoMndzBind label run = do
  assertTrue
    (label <> " does not mount /var/db/repos/mndz")
    (not ("/var/db/repos/mndz" `T.isInfixOf` run))
  assertTrue
    (label <> " does not mount mndz.conf")
    (not ("/etc/portage/repos.conf/mndz.conf" `T.isInfixOf` run))

isPortageRun :: T.Text -> Bool
isPortageRun r =
  any
    (`T.isInfixOf` r)
    ["emerge", "getuto", "eclean-pkg", "eclean-dist"]

assertPortageCacheIds :: String -> T.Text -> IO ()
assertPortageCacheIds label df = do
  let runs = filter isPortageRun (dockerfileRuns df)
  assertTrue (label <> ": Portage RUNs present") (not (null runs))
  mapM_
    ( \cid ->
        assertTrue
          (label <> ": every Portage RUN has " <> T.unpack cid)
          (all (cid `T.isInfixOf`) runs)
    )
    threeCacheIds

assertGentoolkitInBase :: String -> T.Text -> IO ()
assertGentoolkitInBase label df = do
  let runs = filter isPortageRun (dockerfileRuns df)
  case runs of
    [] -> assertFailure (label <> ": no Portage RUN for gentoolkit")
    (base : _) ->
      do
        assertTrue
          (label <> ": base RUN emerges gentoolkit")
          ("app-portage/gentoolkit" `T.isInfixOf` base)
        assertTrue
          (label <> ": base RUN emerges GNU time")
          ("sys-process/time" `T.isInfixOf` base)

assertPruneRun :: String -> T.Text -> IO ()
assertPruneRun label df = do
  assertTrue
    (label <> ": eclean-pkg --deep")
    ("eclean-pkg --deep" `T.isInfixOf` df)
  assertTrue
    (label <> ": eclean-dist --deep")
    ("eclean-dist --deep" `T.isInfixOf` df)
  assertTrue
    (label <> ": no --package-names")
    (not ("--package-names" `T.isInfixOf` df))
  assertTrue
    (label <> ": du -sh of the three caches twice")
    ( T.count
        "du -sh /var/cache/binhost /var/cache/binpkgs /var/cache/distfiles"
        df
        >= 2
    )
  let (beforeEmerge, _) = T.breakOn "emerge" df
  assertTrue
    (label <> ": no eclean-pkg --deep before first emerge")
    (not ("eclean-pkg --deep" `T.isInfixOf` beforeEmerge))
  assertTrue
    (label <> ": no eclean-dist --deep before first emerge")
    (not ("eclean-dist --deep" `T.isInfixOf` beforeEmerge))
  let pruneRuns = filter ("eclean-pkg --deep" `T.isInfixOf`) (dockerfileRuns df)
  assertTrue (label <> ": prune RUN present") (not (null pruneRuns))
  mapM_
    ( \cid ->
        assertTrue
          (label <> ": prune RUN has " <> T.unpack cid)
          (all (cid `T.isInfixOf`) pruneRuns)
    )
    threeCacheIds

assertNoEcleanDocker :: String -> [[String]] -> IO ()
assertNoEcleanDocker label calls = do
  assertTrue
    (label <> ": no docker run")
    (not (any ("run" `elem`) calls))
  assertTrue
    (label <> ": no eclean in docker args")
    (not (any (any (("eclean" `T.isInfixOf`) . T.pack)) calls))

testRenderPruneAfterToolchains :: IO ()
testRenderPruneAfterToolchains = do
  df <-
    renderMapped
      "x86_64"
      [goInstall "1.26.5", sbclInstall "2.6.6"]
  assertPortageCacheIds "go+sbcl" df
  assertGentoolkitInBase "go+sbcl" df
  assertPruneRun "go+sbcl" df
  let (beforePrune, _) = T.breakOn "eclean-pkg --deep" df
  assertTrue
    "Go emerge before prune"
    ("dev-lang/go" `T.isInfixOf` beforePrune)
  assertTrue
    "SBCL emerge before prune"
    ("dev-lisp/sbcl" `T.isInfixOf` beforePrune)
  assertTrue "go+sbcl has no [mndz] section" (not ("[mndz]" `T.isInfixOf` df))
  let pruneRuns = filter ("eclean-pkg --deep" `T.isInfixOf`) (dockerfileRuns df)
  mapM_ (assertNoMndzBind "prune") pruneRuns

bunInstall :: T.Text -> T.Text -> ResolvedInstall
bunInstall ver kw =
  ResolvedInstall
    TkBun
    ResolvedToolchain
      { rtAtom = "dev-lang/bun-bin",
        rtEmergeSpec = ">=dev-lang/bun-bin-" <> ver <> ":0::mndz",
        rtAcceptLine = Just (">=dev-lang/bun-bin-" <> ver <> ":0::mndz ~" <> kw)
      }

overlayQlotInstall :: T.Text -> T.Text -> ResolvedInstall
overlayQlotInstall ver kw =
  ResolvedInstall
    TkQlot
    ResolvedToolchain
      { rtAtom = "dev-lisp/qlot",
        rtEmergeSpec = ">=dev-lisp/qlot-" <> ver <> "::mndz",
        rtAcceptLine = Just (">=dev-lisp/qlot-" <> ver <> "::mndz ~" <> kw)
      }

goInstall :: T.Text -> ResolvedInstall
goInstall ver =
  ResolvedInstall
    TkGo
    ResolvedToolchain
      { rtAtom = "dev-lang/go",
        rtEmergeSpec = ">=dev-lang/go-" <> ver,
        rtAcceptLine = Nothing
      }

sbclInstall :: T.Text -> ResolvedInstall
sbclInstall ver =
  ResolvedInstall
    TkSbcl
    ResolvedToolchain
      { rtAtom = "dev-lisp/sbcl",
        rtEmergeSpec = ">=dev-lisp/sbcl-" <> ver,
        rtAcceptLine = Nothing
      }

nodeInstall :: T.Text -> ResolvedInstall
nodeInstall ver =
  ResolvedInstall
    TkNode
    ResolvedToolchain
      { rtAtom = "net-libs/nodejs",
        rtEmergeSpec = ">=net-libs/nodejs-" <> ver,
        rtAcceptLine = Nothing
      }

overlayNodeGypInstall :: T.Text -> T.Text -> ResolvedInstall
overlayNodeGypInstall ver kw =
  ResolvedInstall
    TkNodeGyp
    ResolvedToolchain
      { rtAtom = "dev-build/node-gyp",
        rtEmergeSpec = ">=dev-build/node-gyp-" <> ver <> "::mndz",
        rtAcceptLine = Just (">=dev-build/node-gyp-" <> ver <> "::mndz ~" <> kw)
      }

meta :: T.Text -> [T.Text] -> RuntimeEbuildMeta
meta ver kws =
  RuntimeEbuildMeta
    { remPV = parseEbuildVersion ver,
      remKeywords = kws
    }

assertResolved :: String -> Either T.Text ResolvedToolchain -> IO ResolvedToolchain
assertResolved name = \case
  Left err -> assertFailure (name <> ": " <> T.unpack err)
  Right rt -> pure rt

testRecordedToolchains :: IO ()
testRecordedToolchains =
  withSystemTempDirectory "mat-recorded" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        recorded override = do
          fake <- mkFakeDocker True "sha256:old" =<< newIORef []
          recordedToolchains =<< mkCfg overlay sidecar fake plentyDisk override
    assertEq "no record" emptyFloors =<< recorded Nothing
    writeSidecarGo sidecar "sha256:old" "1.26.5"
    assertEq "the recorded tools" emptyFloors {nfGo = Just "1.26.5"} =<< recorded Nothing
    assertEq "an override image is never rebuilt" emptyFloors =<< recorded (Just "custom:tag")
    BS.writeFile (sidecarImageJsonPath sidecar) "{\"version\":"
    assertEq "a damaged record" emptyFloors =<< recorded Nothing

testToolDirectory :: IO ()
testToolDirectory =
  withSystemTempDirectory "mat-tool-dir" $ \overlay -> do
    let dir = overlay </> "dev-build" </> "node-gyp"
        floorOf = withNewTreeLock (`readOverlayNodeGypFloor` overlay)
    assertEq "absent" (Right Nothing) =<< floorOf
    createDirectoryIfMissing True (overlay </> "dev-build")
    createDirectoryLink "gone" dir
    err <- assertLeft "a broken link is not absent" =<< floorOf
    assertEq (T.unpack err) 1 (T.count (T.pack dir) err)

testMissingSidecarField :: IO ()
testMissingSidecarField = do
  let missingId =
        "{\"version\":1,\"tag\":\"t\",\"satisfies\":{},\
        \\"generator\":\"g\",\"built_at\":\"2026-01-01T00:00:00Z\"}"
      bad = decodeImageSidecar (encodeUtf8 missingId)
  assertTrue "missing id is a miss" (case bad of Left _ -> True; Right _ -> False)
  let now = epoch
      full =
        ImageSidecar
          { isVersion = imageSidecarSchemaVersion,
            isId = "sha256:abc",
            isTag = T.pack defaultMaterializeImage,
            isSatisfies = emptyFloors {nfGo = Just "1.26.5"},
            isGenerator = materializeGeneratorId,
            isBuiltAt = now,
            isTreeCommit = Nothing,
            isStage3Digest = Nothing,
            isLastBaseCheck = Nothing
          }
  case decodeImageSidecar (LBS.toStrict (encodeImageSidecar full)) of
    Left err -> assertFailure ("roundtrip failed: " <> err)
    Right got -> do
      assertEq "id" (isId full) (isId got)
      assertEq "go floor" (nfGo (isSatisfies full)) (nfGo (isSatisfies got))
      assertEq "old-format fields stay missing" (Nothing, Nothing, Nothing) (isTreeCommit got, isStage3Digest got, isLastBaseCheck got)
  let withBase =
        full
          { isTreeCommit = Just "15034c13615c2da8b1353a4a784c28d82ef53286",
            isStage3Digest = Just "sha256:d1g3st",
            isLastBaseCheck = Just now
          }
  case decodeImageSidecar (LBS.toStrict (encodeImageSidecar withBase)) of
    Left err -> assertFailure ("tree/base roundtrip failed: " <> err)
    Right got -> assertEq "tree, digest, and base check round-trip" withBase got

epoch :: UTCTime
epoch = UTCTime (fromGregorian 2026 1 1) 0

bunPlan :: T.Text -> RuntimeLanePlan
bunPlan req =
  RuntimeLanePlan
    { glpLanes =
        [ LaneTarget
            { ltLane = LaneAmd64Plain,
              ltCeiling = Just (parseEbuildVersion "1.3.0"),
              ltPackagePV = Just (parseEbuildVersion "1.0.0"),
              ltGoReq = Just req
            }
        ],
      glpEbuilds = [],
      glpUniquePVs = [parseEbuildVersion "1.0.0"],
      glpRuntimeAtom = "dev-lang/bun-bin",
      glpDirectTagFloors = [],
      glpFloorPolicy = Nothing,
      glpUvTags = [],
      glpUpstreamTags = Nothing,
      glpUnreadable = Just []
    }

cargoPlan :: EbuildVersion -> Maybe T.Text -> T.Text -> RuntimeLanePlan
cargoPlan pv mFloor laneReq =
  RuntimeLanePlan
    { glpLanes =
        [ LaneTarget
            { ltLane = LaneAmd64Plain,
              ltCeiling = Just (parseEbuildVersion "1.92.0"),
              ltPackagePV = Just pv,
              ltGoReq = Just laneReq
            }
        ],
      glpEbuilds = [],
      glpUniquePVs = [pv],
      glpRuntimeAtom = "dev-lang/rust|rust-bin",
      glpDirectTagFloors =
        [ CargoTagFloorSnapshot
            { ctfsPV = pv,
              ctfsFloor = mFloor,
              ctfsCoverage = Just CargoCoverageComplete,
              ctfsReasons = [],
              ctfsProvenance = []
            }
        ],
      glpFloorPolicy = Just "2|prefix=v|pkg=|lock=",
      glpUvTags = [],
      glpUpstreamTags = Nothing,
      glpUnreadable = Just []
    }

fullUnit :: PackageKey -> T.Text -> T.Text -> EcosystemSpec -> MaterializeClass -> ClassifyPackageResult
fullUnit key pn pv eco cls =
  ClassifyOk
    key
    [ ClassifiedPvUnit
        { cpuKey = key,
          cpuPN = pn,
          cpuPV = parseEbuildVersion pv,
          cpuEco = eco,
          cpuClass = cls,
          cpuTempBaseline = Nothing,
          cpuDistFetch = 0,
          cpuFetchWarnings = []
        }
    ]

depsWork :: PackageKey -> EcosystemSpec -> UpdateSource -> T.Text -> T.Text -> Maybe (PackageKey, T.Text) -> PackagePlanResult
depsWork key eco src pv req hypo =
  PlanNeedsWork key $
    PlannedDeps
      DepsWork
        { pdEco = eco,
          pdSource = src,
          pdPlan = goPlan [(parseEbuildVersion pv, req)],
          pdLanePlan = goPlan [(parseEbuildVersion pv, req)],
          pdLocalPVs = [],
          pdContentFix = [],
          pdArchitectureChanges = [],
          pdForceFull = [],
          pdAssets = localAssets [],
          pdRefused = [],
          pdHypoProvider = fmap parseEbuildVersion <$> hypo
        }

bunKey, opencodeKey, doltKey, qlotKey, autolithKey :: PackageKey
bunKey = mkPackageKey "dev-lang" "bun-bin"
opencodeKey = mkPackageKey "dev-util" "opencode"
doltKey = mkPackageKey "dev-db" "dolt"
qlotKey = mkPackageKey "dev-lisp" "qlot"
autolithKey = mkPackageKey "dev-util" "autolith"

-- | bun-bin moves to 1.4.6; opencode, withheld on it, plans against a
-- hypothetical Bun 1.4.6; dolt is an unrelated Go unit.
bunFixture :: ([(PackageKey, PackageKey)], [ClassifyPackageResult], [PackagePlanResult])
bunFixture =
  ( [(opencodeKey, bunKey)],
    [ fullUnit opencodeKey "opencode" "1.0.0" Bun FullInstallTree,
      fullUnit doltKey "dolt" "1.0.0" (Go Nothing) FullGo
    ],
    [ PlanNeedsWork bunKey (renameTo "1.4.6"),
      depsWork opencodeKey Bun (GitHub "anomalyco" "opencode" "v") "1.0.0" "1.4.6" (Just (bunKey, "1.4.6")),
      depsWork doltKey (Go Nothing) (GitHub "dolthub" "dolt" "v") "1.0.0" "1.24.0" Nothing
    ]
  )

-- | Floors as the spine reads them: a planned GitMv provider version, else
-- the overlay version.
floorsAsSpine :: [ClassifyPackageResult] -> [PackagePlanResult] -> Maybe T.Text -> Maybe T.Text -> NeededFloors
floorsAsSpine classify plans overlayBun overlayQlot =
  neededFloorsFromClassified
    classify
    plans
    (plannedGitMvVersion bunKey plans <|> overlayBun)
    (plannedGitMvVersion qlotKey plans <|> overlayQlot)
    Nothing

testFailedBunDropsHypoFloor :: IO ()
testFailedBunDropsHypoFloor = do
  let (withheld, classify, plans) = bunFixture
      before = floorsAsSpine classify plans (Just "1.4.5") Nothing
      (classify', plans') = withoutFailedProviders withheld (Set.singleton bunKey) classify plans
      after = floorsAsSpine classify' plans' (Just "1.4.5") Nothing
  assertEq "before: Bun floor is the hypothetical 1.4.6" (Just "1.4.6") (nfBun before)
  assertEq "bun-bin's planned version no longer counts" Nothing (plannedGitMvVersion bunKey plans')
  assertEq "opencode's results are dropped" [doltKey] (fullPathKeysFromClassify classify')
  assertTrue "no Bun floor of 1.4.6" (nfBun after /= Just "1.4.6")
  assertEq "dolt's Go floor stays" (Just "1.24.0") (nfGo after)

testFailedQlotReadsHead :: IO ()
testFailedQlotReadsHead =
  withSystemTempDirectory "om-floors-qlot" $ \tmp -> do
    let overlay = tmp </> "ov"
        classify = [fullUnit autolithKey "autolith" "0.18.0" Sbcl FullSbcl]
        plans =
          [ PlanNeedsWork qlotKey (renameTo "1.8.5"),
            depsWork autolithKey Sbcl (GitHub "luciusmagn" "autolith" "v") "0.18.0" "2.6.4" Nothing
          ]
    -- qlot was held and rolled back: the overlay has 1.8.4 at HEAD.
    writeRuntimeEbuild (overlay </> "dev-lisp" </> "qlot") "qlot" "1.8.4" "~amd64"
    scanned <- assertRight "overlay qlot" =<< withNewTreeLock (`readOverlayQlotFloor` overlay)
    let (classify', plans') = withoutFailedProviders [] (Set.singleton qlotKey) classify plans
        before = floorsAsSpine classify plans Nothing scanned
        after = floorsAsSpine classify' plans' Nothing scanned
    assertEq "before: qlot is the planned 1.8.5" (Just "1.8.5") (nfQlot before)
    assertEq "after: qlot is 1.8.4 from the overlay" (Just "1.8.4") (nfQlot after)
    assertEq "Autolith's SBCL floor stays" (Just "2.6.4") (nfSbcl after)

testNoFailedProviderKeepsFloors :: IO ()
testNoFailedProviderKeepsFloors = do
  let (withheld, classify, plans) = bunFixture
      kept@(classify', plans') = withoutFailedProviders withheld Set.empty classify plans
  assertEq "every result is kept" (classify, plans) kept
  assertEq
    "floors are unchanged"
    (floorsAsSpine classify plans (Just "1.4.5") Nothing)
    (floorsAsSpine classify' plans' (Just "1.4.5") Nothing)

testProviderFallbackWarning :: IO ()
testProviderFallbackWarning = do
  let nodeGyp = mkPackageKey "dev-build" "node-gyp"
      plans = [depsWork nodeGyp NpmEco (Npm "node-gyp") "13.2.0" "22.0.0" Nothing]
      planned = plannedNewestVersion nodeGyp plans
  assertEq "planned version" (Just "13.2.0") planned
  assertEq
    "warning"
    "materialize image: dev-build/node-gyp 13.2.0 failed; ensuring with 13.1.0-r1 from HEAD"
    (providerFallbackWarning nodeGyp planned (Just "13.1.0-r1"))

goPlan :: [(EbuildVersion, T.Text)] -> RuntimeLanePlan
goPlan rows =
  RuntimeLanePlan
    { glpLanes =
        [ LaneTarget
            { ltLane = LaneAmd64Plain,
              ltCeiling = Just (parseEbuildVersion "1.26.5"),
              ltPackagePV = Just pv,
              ltGoReq = Just req
            }
        | (pv, req) <- rows
        ],
      glpEbuilds = [],
      glpUniquePVs = [pv | (pv, _) <- rows],
      glpRuntimeAtom = "dev-lang/go",
      glpDirectTagFloors = [],
      glpFloorPolicy = Nothing,
      glpUvTags = [],
      glpUpstreamTags = Nothing,
      glpUnreadable = Just []
    }

testDefaultSidecarPath :: IO ()
testDefaultSidecarPath = do
  let dir = defaultMaterializeSidecarDirFromEnv Nothing "/home/op"
  assertEq
    "HOME fallback"
    "/home/op/.cache/mndz/overlay-manager/materialize"
    dir
  let xdg = defaultMaterializeSidecarDirFromEnv (Just "/xdg") "/home/op"
  assertEq
    "XDG"
    "/xdg/mndz/overlay-manager/materialize"
    xdg

------------------------------------------------------------------------
-- Ensure IO with fake docker
------------------------------------------------------------------------

plentyDisk :: DiskSpaceProbe
plentyDisk =
  DiskSpaceProbe
    { dspFreeBytes = \_ -> pure (Right (100 * 1024 * 1024 * 1024)),
      dspDeviceId = \_ -> pure (Right 1)
    }

tinyDisk :: DiskSpaceProbe
tinyDisk =
  DiskSpaceProbe
    { dspFreeBytes = \_ -> pure (Right (1024 * 1024)),
      dspDeviceId = \_ -> pure (Right 1)
    }

data FakeDocker = FakeDocker
  { fdInspectOk :: Bool,
    fdInspectId :: String,
    fdBuildShouldRun :: IORef [[String]],
    fdDockerInfoJson :: String,
    fdContainerdDump :: Maybe String,
    fdContainerdCalls :: IORef [[String]]
  }

mkLogRef :: IO (IORef [[String]])
mkLogRef = newIORef []

classicInfoJson :: String
classicInfoJson =
  dockerInfoJson "/var/lib/docker" False "/run/containerd/containerd.sock"

dockerInfoJson :: FilePath -> Bool -> FilePath -> String
dockerInfoJson root snapshotter addr =
  concat
    [ "{\"DockerRootDir\":",
      show root,
      ",\"DriverStatus\":",
      if snapshotter
        then "[[\"driver-type\",\"io.containerd.snapshotter.v1\"]]"
        else "[[\"Backing Filesystem\",\"extfs\"]]",
      ",\"Containerd\":{\"Address\":",
      show addr,
      "}}"
    ]

containerdDumpText :: FilePath -> Maybe FilePath -> String
containerdDumpText root mRootPath =
  unlines
    [ "version = 2",
      "root = '" <> root <> "'",
      "",
      "[plugins.'io.containerd.snapshotter.v1.overlayfs']",
      "  root_path = "
        <> case mRootPath of
          Nothing -> "''"
          Just p -> "'" <> p <> "'"
    ]

mkFakeDocker :: Bool -> String -> IORef [[String]] -> IO FakeDocker
mkFakeDocker ok iid builds = do
  dumps <- mkLogRef
  pure
    FakeDocker
      { fdInspectOk = ok,
        fdInspectId = iid,
        fdBuildShouldRun = builds,
        fdDockerInfoJson = classicInfoJson,
        fdContainerdDump = Nothing,
        fdContainerdCalls = dumps
      }

okResult :: String -> ProcessResult
okResult out =
  ProcessResult
    { prExitCode = ExitSuccess,
      prStdout = out,
      prStderr = ""
    }

failResult :: Int -> String -> ProcessResult
failResult n err =
  ProcessResult
    { prExitCode = ExitFailure n,
      prStdout = "",
      prStderr = err
    }

fakeRunner :: FakeDocker -> ProcessRequest -> IO ProcessResult
fakeRunner fake req = case prMode req of
  ExecCmd "docker" ("image" : "inspect" : rest) -> do
    builds <- readIORef (fdBuildShouldRun fake)
    let built = any ("-t" `elem`) builds
    if fdInspectOk fake
      then pure (okResult (fdInspectId fake <> "\n"))
      else
        if built
          then pure (okResult "sha256:built\n")
          else
            pure (failResult 1 ("Error: No such image: " <> last rest))
  ExecCmd "docker" ["build", "--help"] -> pure (okResult "plain")
  ExecCmd "docker" ("build" : args) -> do
    atomicModifyIORef' (fdBuildShouldRun fake) (\xs -> (args : xs, ()))
    pure (okResult "")
  ExecCmd "docker" ["info", "--format", "{{json .}}"] ->
    pure (okResult (fdDockerInfoJson fake <> "\n"))
  ExecCmd "docker" ("info" : _) ->
    pure (failResult 1 "expected docker info --format '{{json .}}'")
  ExecCmd "docker" ("rmi" : args) -> do
    atomicModifyIORef' (fdBuildShouldRun fake) (\xs -> (("rmi" : args) : xs, ()))
    pure (okResult "")
  ExecCmd "docker" ("image" : "prune" : args) -> do
    atomicModifyIORef'
      (fdBuildShouldRun fake)
      (\xs -> (("image" : "prune" : args) : xs, ()))
    pure (okResult "")
  ExecCmd "containerd" args -> do
    atomicModifyIORef' (fdContainerdCalls fake) (\xs -> (args : xs, ()))
    case (args, fdContainerdDump fake) of
      (["config", "dump"], Just txt) -> pure (okResult txt)
      (["config", "dump"], Nothing) ->
        pure (failResult 127 "containerd: command not found")
      _ -> pure (failResult 127 "unexpected containerd")
  _ ->
    pure (failResult 127 "unexpected")

mkCfg ::
  FilePath ->
  FilePath ->
  FakeDocker ->
  DiskSpaceProbe ->
  Maybe String ->
  IO EnsureConfig
mkCfg overlay sidecar fake probe mOverride =
  mkCfgUname overlay sidecar fake probe mOverride "x86_64"

mkCfgUname ::
  FilePath ->
  FilePath ->
  FakeDocker ->
  DiskSpaceProbe ->
  Maybe String ->
  String ->
  IO EnsureConfig
mkCfgUname overlay sidecar fake probe mOverride uname = do
  prev <- newMVar Nothing
  buildLock <- newMVar ()
  pure
    EnsureConfig
      { ecRun = fakeRunner fake,
        ecProbe = probe,
        ecOverlayRoot = overlay,
        ecSidecarDir = sidecar,
        ecNow = pure epoch,
        ecUname = uname,
        ecOverrideTag = mOverride,
        ecPrevImageId = prev,
        ecGentooTree = takeDirectory overlay </> "gentoo",
        ecGentooCommit = "c0ffee",
        ecStage3Digest = \_ -> pure (Right testStage3Digest),
        ecBaseCheckInterval = 3 * 24 * 60 * 60,
        ecWarn = \_ -> pure (),
        ecOnSkippedEbuilds = \_ -> pure (),
        ecBuildLock = buildLock,
        ecProgress = Nothing
      }

-- | Digest the fake registry reports; sidecar fixtures record it too.
testStage3Digest :: T.Text
testStage3Digest = "sha256:5ta6e3"

writeRuntimeEbuild :: FilePath -> T.Text -> T.Text -> T.Text -> IO ()
writeRuntimeEbuild pkgDir pn ver keywords = do
  createDirectoryIfMissing True pkgDir
  TIO.writeFile
    (pkgDir </> (T.unpack pn <> "-" <> T.unpack ver <> ".ebuild"))
    ("KEYWORDS=\"" <> keywords <> "\"\n")

seedGoAmd64 :: FilePath -> IO ()
seedGoAmd64 gentoo =
  writeRuntimeEbuild (gentoo </> "dev-lang" </> "go") "go" "1.26.5" "amd64"

seedBunOverlay :: FilePath -> T.Text -> T.Text -> IO ()
seedBunOverlay overlay =
  writeRuntimeEbuild
    (overlay </> "dev-lang" </> "bun-bin")
    "bun-bin"

neededGo :: NeededFloors
neededGo = emptyFloors {nfGo = Just "1.26.4"}

writeSidecarGo :: FilePath -> String -> T.Text -> IO ()
writeSidecarGo dir iid goVer =
  writeSidecarGoGen dir iid goVer materializeGeneratorId

writeSidecarGoGen :: FilePath -> String -> T.Text -> T.Text -> IO ()
writeSidecarGoGen dir iid goVer gen = do
  createDirectoryIfMissing True dir
  let side =
        ImageSidecar
          { isVersion = imageSidecarSchemaVersion,
            isId = T.pack iid,
            isTag = T.pack defaultMaterializeImage,
            isSatisfies = emptyFloors {nfGo = Just goVer},
            isGenerator = gen,
            isBuiltAt = epoch,
            isTreeCommit = Nothing,
            isStage3Digest = Just testStage3Digest,
            isLastBaseCheck = Just epoch
          }
  BS.writeFile (sidecarImageJsonPath dir) (LBS.toStrict (encodeImageSidecar side))

-- | Sidecar recording Go @goVer@, tree commit, stage3 digest, and last check.
writeSidecarBase :: FilePath -> String -> T.Text -> Maybe T.Text -> Maybe UTCTime -> IO ()
writeSidecarBase dir iid tree digest lastCheck = do
  createDirectoryIfMissing True dir
  let side =
        ImageSidecar
          { isVersion = imageSidecarSchemaVersion,
            isId = T.pack iid,
            isTag = T.pack defaultMaterializeImage,
            isSatisfies = emptyFloors {nfGo = Just "1.26.5"},
            isGenerator = materializeGeneratorId,
            isBuiltAt = epoch,
            isTreeCommit = Just tree,
            isStage3Digest = digest,
            isLastBaseCheck = lastCheck
          }
  BS.writeFile (sidecarImageJsonPath dir) (LBS.toStrict (encodeImageSidecar side))

readSide :: FilePath -> IO ImageSidecar
readSide dir = do
  bs <- BS.readFile (sidecarImageJsonPath dir)
  either assertFailure pure (decodeImageSidecar bs)

fourDaysBefore :: UTCTime
fourDaysBefore = addUTCTime (-(4 * 24 * 60 * 60)) epoch

testRecipeManagedTree :: IO ()
testRecipeManagedTree = do
  df <- renderMapped "x86_64" [bunInstall "1.2.21" "amd64"]
  assertTrue "no emerge-webrsync" (not ("emerge-webrsync" `T.isInfixOf` df))
  assertTrue "FROM pinned by digest" (("FROM gentoo/stage3:amd64-openrc@" <> testStage3Digest <> "\n") `T.isInfixOf` df)
  let portageRuns =
        [ r
        | r <- drop 1 (dockerfileRuns df),
          any (`T.isInfixOf` r) ["emerge", "eclean", "getuto"]
        ]
      treeBind = "--mount=type=bind,from=gentoo,target=/var/db/repos/gentoo "
  assertTrue "has Portage RUNs" (length portageRuns >= 3)
  mapM_ (\r -> assertTrue ("tree bound in: " <> T.unpack (T.take 80 r)) (treeBind `T.isInfixOf` r)) portageRuns
  assertTrue "tree bind is read-only (no rw)" (not ("from=gentoo,target=/var/db/repos/gentoo,rw" `T.isInfixOf` df))
  let (beforeBun, _) = T.breakOn "dev-lang/bun-bin" df
  assertTrue "@world before the first toolchain" ("emerge --update --deep --newuse @world" `T.isInfixOf` beforeBun)
  mapM_ (\cid -> assertTrue ("cache id " <> T.unpack cid) (cid `T.isInfixOf` df)) threeCacheIds

testSyncedTreeNoBuild :: IO ()
testSyncedTreeNoBuild =
  withSystemTempDirectory "om-ensure-synced" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        iid = "sha256:current"
    createDirectoryIfMissing True overlay
    writeSidecarBase sidecar iid "old-tree-commit" (Just testStage3Digest) (Just epoch)
    builds <- mkLogRef
    fake <- mkFakeDocker True iid builds
    cfg0 <- mkCfg overlay sidecar fake plentyDisk Nothing
    let cfg = cfg0 {ecGentooCommit = "new-tree-commit"}
    got <- ensureImage cfg neededGo
    assertEq "skipped" (Right EnsureSkipped) got
    assertEq "no docker build" [] =<< readIORef builds

testBuildProgress :: IO ()
testBuildProgress = do
  details <- newIORef []
  observe <- newBuildObserver (\detail -> modifyIORef' details (<> [detail]))
  let event body = "{\"vertexes\":[{" <> body <> "}]}\n"
      start key name = event ("\"digest\":\"" <> key <> "\",\"name\":\"" <> name <> "\",\"started\":\"now\"")
      first = start "b" "[1/6] RUN emerge private-token\\u001b"
  observe (BS.take 17 first)
  assertEq "incomplete record" [] =<< readIORef details
  observe (BS.drop 17 first)
  observe (start "a" "COPY /secret")
  observe (event "\"digest\":\"a\",\"cached\":true")
  observe (event "\"digest\":\"b\",\"completed\":\"later\"")
  observe (start "c" "[internal] load build definition")
  observe "invalid\n"
  observe (BS.replicate 65537 120)
  observe first
  observe (start "d" "exporting layers")
  observe BS.empty
  assertEq
    "safe labels with deterministic concurrency and fallback"
    [Just "installing packages", Just "copying files", Just "installing packages", Nothing, Just "reading recipe", Nothing, Just "exporting image", Nothing]
    =<< readIORef details

testBuildFallback :: IO ()
testBuildFallback = mapM_ exercise [Nothing, Just False, Just True]
  where
    exercise support = withSystemTempDirectory "om-build-fallback" $ \tmp -> do
      let overlay = tmp </> "ov"
      createDirectoryIfMissing True overlay
      seedGoAmd64 (tmp </> "gentoo")
      builds <- mkLogRef
      fake <- mkFakeDocker False "" builds
      cfg <- mkCfg overlay (tmp </> "side") fake plentyDisk Nothing
      stages <- newIORef []
      let run req = case prMode req of
            ExecCmd "docker" ["build", "--help"] -> do
              assertTrue "disabled never probes" (isJust support)
              pure (okResult (if support == Just True then "--progress rawjson" else "plain"))
            ExecCmd "docker" ("build" : args) -> do
              modifyIORef' builds (args :)
              pure (failResult 9 "{\"logs\":[{\"data\":\"private\"}]}\nERROR: build failed\n")
            _ -> fakeRunner fake req
          report done total _ _ = modifyIORef' stages (<> [(done, total)])
      got <- ensureImage cfg {ecRun = run, ecProgress = report <$ support} neededGo
      case got of
        Left err -> assertTrue "plain failure without raw records" ("ERROR: build failed" `T.isInfixOf` err && not ("private" `T.isInfixOf` err))
        Right _ -> assertFailure "failed build was accepted"
      assertEq "one build, structured only when supported" [support == Just True] . map (elem "--progress=rawjson") =<< readIORef builds
      assertEq "failure never completes the build" (if isNothing support then [] else [(0, 6), (1, 6), (2, 6), (3, 6), (4, 6)]) =<< readIORef stages

testBuildSeesPlanningTree :: IO ()
testBuildSeesPlanningTree =
  withSystemTempDirectory "om-ensure-tree" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
    createDirectoryIfMissing True overlay
    seedGoAmd64 (tmp </> "gentoo")
    builds <- mkLogRef
    fake <- mkFakeDocker False "" builds
    cfg0 <- mkCfg overlay sidecar fake plentyDisk Nothing
    let cfg = cfg0 {ecGentooCommit = "15034c13615c2da8b1353a4a784c28d82ef53286"}
    stages <- newIORef []
    let reporting = cfg {ecProgress = Just (\d total _ _ -> modifyIORef' stages (<> [(d, total)]))}
    _ <- ensureImage reporting emptyFloors
    assertEq "empty requirements are silent" [] =<< readIORef stages
    got <- ensureImage reporting neededGo
    assertEq "only completed stages advance" [(0, 6), (1, 6), (2, 6), (3, 6), (4, 6), (5, 6), (6, 6)] =<< readIORef stages
    assertEq "built" (Right EnsureBuilt) got
    calls <- readIORef builds
    case [args | args <- calls, "-t" `elem` args] of
      [args] -> assertTrue "gentoo build context is the planning tree" (("gentoo=" <> (tmp </> "gentoo")) `elem` args)
      other -> assertFailure ("expected one build, got " <> show other)
    side <- readSide sidecar
    assertEq "records the resolver's commit" (Just (ecGentooCommit cfg)) (isTreeCommit side)
    assertEq "records the stage3 digest" (Just testStage3Digest) (isStage3Digest side)
    assertEq "records the base check" (Just epoch) (isLastBaseCheck side)

testNewerStage3Rebuilds :: IO ()
testNewerStage3Rebuilds =
  withSystemTempDirectory "om-ensure-newer" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        iid = "sha256:current"
    createDirectoryIfMissing True overlay
    seedGoAmd64 (tmp </> "gentoo")
    writeSidecarBase sidecar iid "tree" (Just "sha256:older") (Just fourDaysBefore)
    builds <- mkLogRef
    fake <- mkFakeDocker True iid builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    got <- ensureImage cfg neededGo
    assertEq "rebuilt though floors satisfy" (Right EnsureBuilt) got
    side <- readSide sidecar
    assertEq "new digest recorded" (Just testStage3Digest) (isStage3Digest side)
    df <- decodeUtf8 <$> BS.readFile (sidecar </> "Dockerfile")
    assertTrue "recipe pins the new digest" (("@" <> testStage3Digest) `T.isInfixOf` df)

testSameStage3ResetsTimer :: IO ()
testSameStage3ResetsTimer =
  withSystemTempDirectory "om-ensure-same" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        iid = "sha256:current"
    createDirectoryIfMissing True overlay
    writeSidecarBase sidecar iid "tree" (Just testStage3Digest) (Just fourDaysBefore)
    builds <- mkLogRef
    fake <- mkFakeDocker True iid builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    got <- ensureImage cfg neededGo
    assertEq "skipped" (Right EnsureSkipped) got
    assertEq "no docker build" [] =<< readIORef builds
    side <- readSide sidecar
    assertEq "check time reset" (Just epoch) (isLastBaseCheck side)

testRegistryUnreachable :: IO ()
testRegistryUnreachable =
  withSystemTempDirectory "om-ensure-offline" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        iid = "sha256:current"
    createDirectoryIfMissing True overlay
    writeSidecarBase sidecar iid "tree" (Just "sha256:older") (Just fourDaysBefore)
    builds <- mkLogRef
    warns <- newIORef []
    fake <- mkFakeDocker True iid builds
    cfg0 <- mkCfg overlay sidecar fake plentyDisk Nothing
    let cfg =
          cfg0
            { ecStage3Digest = \_ -> pure (Left "ConnectionFailure registry-1.docker.io"),
              ecWarn = \w -> modifyIORef' warns (<> [w])
            }
    got <- ensureImage cfg neededGo
    assertEq "keeps the image" (Right EnsureSkipped) got
    assertEq "no docker build" [] =<< readIORef builds
    ws <- readIORef warns
    assertTrue "warns" (any ("base check failed" `T.isInfixOf`) ws)
    side <- readSide sidecar
    assertEq "check stays due" (Just fourDaysBefore) (isLastBaseCheck side)

testNodeGypBootstrapImage :: IO ()
testNodeGypBootstrapImage =
  withSystemTempDirectory "om-node-gyp-ensure" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        node = emptyFloors {nfNode = Just "22.0.0"}
        tag = "mndz-overlay-manager/materialize-node-gyp:local"
    seedBunOverlay overlay "1.1.0" "~amd64"
    writeRuntimeEbuild (tmp </> "gentoo" </> "net-libs" </> "nodejs") "nodejs" "22.12.0" "~amd64"
    builds <- mkLogRef
    fake <- mkFakeDocker False "" builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    lock <- newTreeLock
    assertEq "bootstrap tag" (Right tag) =<< ensureNodeGypBootstrap lock cfg node
    df <- TIO.readFile (sidecar </> "node-gyp-bootstrap" </> "Dockerfile")
    assertTrue "bootstrap installs Node" ("net-libs/nodejs" `T.isInfixOf` df)
    assertTrue "bootstrap omits the overlay node-gyp layer" (not ("dev-build/node-gyp" `T.isInfixOf` df))
    assertEq "final image sidecar untouched" False =<< doesFileExist (sidecar </> "image.json")
    assertEq "bootstrap sidecar permits reuse" (Right tag) =<< ensureNodeGypBootstrap lock cfg node
    recorded <- readIORef builds
    assertEq "one bootstrap build" [[tag]] [take 1 (drop 1 (dropWhile (/= "-t") args)) | args <- recorded]

testOverrideSkipsBaseCheck :: IO ()
testOverrideSkipsBaseCheck =
  withSystemTempDirectory "om-ensure-ovr-base" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
    createDirectoryIfMissing True overlay
    writeSidecarBase sidecar "sha256:x" "tree" Nothing Nothing
    builds <- mkLogRef
    asked <- newIORef (0 :: Int)
    fake <- mkFakeDocker True "sha256:x" builds
    cfg0 <- mkCfg overlay sidecar fake plentyDisk (Just "op/override:tag")
    let cfg = cfg0 {ecStage3Digest = \_ -> modifyIORef' asked (+ 1) >> pure (Right "sha256:new")}
    stages <- newIORef []
    let reporting = cfg {ecProgress = Just (\d total _ _ -> modifyIORef' stages (<> [(d, total)]))}
    _ <- ensureImage reporting emptyFloors
    assertEq "empty requirements are silent" [] =<< readIORef stages
    _ <- ensureImage reporting neededGo
    assertEq "only completed stages advance" [(0, 1), (1, 1)] =<< readIORef stages
    assertEq "registry not asked" 0 =<< readIORef asked

testRegistryDigest :: IO ()
testRegistryDigest = do
  seen <- newIORef []
  let http req = do
        modifyIORef' seen (<> [req])
        let url = show (getUri req)
        pure $
          if "auth.docker.io" `isInfixOf` url
            then Right (fakeResponse 200 "{\"token\":\"tok123\"}")
            else Right (fakeResponseHeaders 200 [("Docker-Content-Digest", "sha256:abc123")] "")
  got <- stage3DigestWith http "amd64-openrc"
  assertEq "digest" (Right "sha256:abc123") got
  reqs <- readIORef seen
  case reqs of
    [tokReq, headReq] -> do
      assertTrue "anonymous pull scope" ("scope=repository:gentoo/stage3:pull" `isInfixOf` show (getUri tokReq))
      assertEq "HEAD, not GET" "HEAD" (method headReq)
      assertTrue "manifest of the tag" ("/v2/gentoo/stage3/manifests/amd64-openrc" `isInfixOf` show (getUri headReq))
      assertEq "bearer token" (Just "Bearer tok123") (lookup "Authorization" (requestHeaders headReq))
      let accept = maybe "" B8.unpack (lookup "Accept" (requestHeaders headReq))
      assertTrue "OCI index accepted" ("application/vnd.oci.image.index.v1+json" `isInfixOf` accept)
      assertTrue "manifest list accepted" ("application/vnd.docker.distribution.manifest.list.v2+json" `isInfixOf` accept)
    other -> assertFailure ("expected token + HEAD, got " <> show (length other))
  noTok <- stage3DigestWith (\_ -> pure (Right (fakeResponse 503 ""))) "amd64-openrc"
  assertTrue "token failure is Left" (either (const True) (const False) noTok)
  noHeader <-
    stage3DigestWith
      (\req -> pure (Right (if "auth.docker.io" `isInfixOf` show (getUri req) then fakeResponse 200 "{\"token\":\"t\"}" else fakeResponse 200 "")))
      "amd64-openrc"
  assertTrue "missing digest header is Left" (either (const True) (const False) noHeader)

testSkipWhenSatisfies :: IO ()
testSkipWhenSatisfies =
  withSystemTempDirectory "om-ensure-skip" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        iid = "sha256:already"
    createDirectoryIfMissing True overlay
    writeSidecarGo sidecar iid "1.26.5"
    builds <- mkLogRef
    fake <- mkFakeDocker True iid builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    stages <- newIORef []
    let reporting = cfg {ecProgress = Just (\d total _ _ -> modifyIORef' stages (<> [(d, total)]))}
    _ <- ensureImage reporting emptyFloors
    assertEq "empty requirements are silent" [] =<< readIORef stages
    got <- ensureImage reporting neededGo
    assertEq "only completed stages advance" [(0, 6), (1, 6), (2, 2)] =<< readIORef stages
    assertEq "skipped" (Right EnsureSkipped) got
    calls <- readIORef builds
    assertEq "no docker build" [] calls
    assertNoEcleanDocker "skip satisfies" calls

testToolsImageRecorded :: IO ()
testToolsImageRecorded =
  withSystemTempDirectory "om-tools-recorded" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        iid = "sha256:recorded"
    createDirectoryIfMissing True overlay
    writeSidecarGo sidecar iid "1.26.5"
    builds <- mkLogRef
    fake <- mkFakeDocker True iid builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    lock <- newTreeLock
    got <- ensureToolsImage lock cfg
    assertEq "recorded image id" (Right iid) got
    assertEq "no docker build" [] =<< readIORef builds

testToolsImageOverride :: IO ()
testToolsImageOverride =
  withSystemTempDirectory "om-tools-override" $ \tmp -> do
    let overlay = tmp </> "ov"
    createDirectoryIfMissing True overlay
    builds <- mkLogRef
    fake <- mkFakeDocker False "" builds
    cfg <- mkCfg overlay (tmp </> "side") fake plentyDisk (Just "op/portage:tag")
    lock <- newTreeLock
    got <- ensureToolsImage lock cfg
    assertEq "override tag" (Right "op/portage:tag") got
    assertEq "no docker build" [] =<< readIORef builds

testToolsImageBaseOnly :: IO ()
testToolsImageBaseOnly =
  withSystemTempDirectory "om-tools-base" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
    createDirectoryIfMissing True overlay
    createDirectoryIfMissing True (tmp </> "gentoo")
    builds <- mkLogRef
    fake <- mkFakeDocker False "" builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    lock <- newTreeLock
    got <- ensureToolsImage lock cfg
    assertEq "built image id" (Right "sha256:built") got
    calls <- readIORef builds
    assertTrue "docker build ran" (any ("-t" `elem`) calls)
    bs <- BS.readFile (sidecarImageJsonPath sidecar)
    case decodeImageSidecar bs of
      Left err -> assertFailure err
      Right side -> assertEq "no toolchain floors" emptyFloors (isSatisfies side)
    df <- decodeUtf8 <$> BS.readFile (sidecar </> "Dockerfile")
    assertTrue "no toolchains emerged" (not (any (`T.isInfixOf` df) ["dev-lang/go", "net-libs/nodejs", "dev-lang/rust", "dev-lisp/sbcl"]))

testToolsImageExists :: IO ()
testToolsImageExists =
  withSystemTempDirectory "om-tools-exists" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        iid = "sha256:recorded"
        raising _ = ioError (userError "docker cannot be started")
    createDirectoryIfMissing True overlay
    builds <- mkLogRef
    present <- mkFakeDocker True iid builds
    gone <- mkFakeDocker False "" builds
    let config fake = mkCfg overlay sidecar fake plentyDisk
    assertEq "no record" False =<< toolsImageExists =<< config present Nothing
    writeSidecarGo sidecar iid "1.26.5"
    cfg <- config present Nothing
    assertEq "image present" True =<< toolsImageExists cfg
    assertEq "image gone" False =<< toolsImageExists =<< config gone Nothing
    override <- config gone (Just "op/portage:tag")
    assertEq "an override image is not checked" True =<< toolsImageExists override {ecRun = raising}
    assertEq "Docker fails" False =<< toolsImageExists cfg {ecRun = raising}
    lock <- newTreeLock
    err <- assertLeft "and the image step gives the reason" =<< ensureToolsImage lock cfg {ecRun = raising}
    assertTrue (T.unpack err) ("docker cannot be started" `T.isInfixOf` err)
    assertEq "nothing was built" [] =<< readIORef builds

-- | A sidecar from an older generator (the pre-GNU-time recipe, or the
-- recipe that disabled Portage's namespace sandboxes) is a miss.
testGeneratorMismatchRebuilds :: T.Text -> IO ()
testGeneratorMismatchRebuilds staleGen =
  withSystemTempDirectory "om-ensure-gen" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        iid = "sha256:stale-gen"
    createDirectoryIfMissing True overlay
    seedGoAmd64 (tmp </> "gentoo")
    writeSidecarGoGen sidecar iid "1.26.5" staleGen
    builds <- mkLogRef
    fake <- mkFakeDocker True iid builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    got <- ensureImage cfg neededGo
    assertEq "rebuilt" (Right EnsureBuilt) got
    calls <- readIORef builds
    assertTrue "docker build ran" (any ("-t" `elem`) calls)
    bs <- BS.readFile (sidecarImageJsonPath sidecar)
    case decodeImageSidecar bs of
      Left err -> assertFailure err
      Right side -> do
        assertEq "records current generator" materializeGeneratorId (isGenerator side)
        assertEq
          "generator is materialize-12"
          "mndz-overlay-manager-materialize-12"
          materializeGeneratorId
    df <- decodeUtf8 <$> BS.readFile (sidecar </> "Dockerfile")
    let (beforeEmerge, _) = T.breakOn "emerge --oneshot" df
    assertTrue "build-local jobs before emerge" ("RUN (jobs=$(nproc);" `T.isInfixOf` beforeEmerge)
    assertPruneRun "generator rebuild" df

testNewerQlotRebuilds :: IO ()
testNewerQlotRebuilds =
  withSystemTempDirectory "om-ensure-qlot" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        iid = "sha256:old-qlot"
        gentoo = tmp </> "gentoo"
    createDirectoryIfMissing True overlay
    writeRuntimeEbuild (gentoo </> "dev-lisp" </> "sbcl") "sbcl" "2.6.6" "~amd64"
    writeRuntimeEbuild (overlay </> "dev-lisp" </> "qlot") "qlot" "1.8.5" "~amd64"
    createDirectoryIfMissing True sidecar
    let side0 =
          ImageSidecar
            { isVersion = imageSidecarSchemaVersion,
              isId = T.pack iid,
              isTag = T.pack defaultMaterializeImage,
              isSatisfies =
                emptyFloors
                  { nfSbcl = Just "2.6.6",
                    nfQlot = Just "1.8.4"
                  },
              isGenerator = materializeGeneratorId,
              isBuiltAt = epoch,
              isTreeCommit = Nothing,
              isStage3Digest = Just testStage3Digest,
              isLastBaseCheck = Just epoch
            }
    BS.writeFile (sidecarImageJsonPath sidecar) (LBS.toStrict (encodeImageSidecar side0))
    builds <- mkLogRef
    fake <- mkFakeDocker True iid builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    let needed =
          emptyFloors
            { nfSbcl = Just "2.6.6",
              nfQlot = Just "1.8.5"
            }
    got <- ensureImage cfg needed
    assertEq "rebuilt for newer qlot" (Right EnsureBuilt) got
    calls <- readIORef builds
    assertTrue "docker build ran" (any ("-t" `elem`) calls)
    bs <- BS.readFile (sidecarImageJsonPath sidecar)
    case decodeImageSidecar bs of
      Left err -> assertFailure err
      Right side ->
        assertEq "records newer qlot" (Just "1.8.5") (nfQlot (isSatisfies side))
    df <- decodeUtf8 <$> BS.readFile (sidecar </> "Dockerfile")
    assertTrue "recipe emerges overlay qlot" (">=dev-lisp/qlot-1.8.5::mndz" `T.isInfixOf` df)
    assertTrue "no Quicklisp fetch" (not ("beta.quicklisp.org" `T.isInfixOf` df))

testNewerNodeGypRebuilds :: IO ()
testNewerNodeGypRebuilds =
  withSystemTempDirectory "om-ensure-node-gyp" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        iid = "sha256:old-node-gyp"
        gentoo = tmp </> "gentoo"
    createDirectoryIfMissing True overlay
    writeRuntimeEbuild (gentoo </> "net-libs" </> "nodejs") "nodejs" "22.22.2" "~amd64"
    writeRuntimeEbuild (overlay </> "dev-build" </> "node-gyp") "node-gyp" "13.0.1" "~amd64"
    createDirectoryIfMissing True sidecar
    let side0 =
          ImageSidecar
            { isVersion = imageSidecarSchemaVersion,
              isId = T.pack iid,
              isTag = T.pack defaultMaterializeImage,
              isSatisfies =
                emptyFloors
                  { nfNode = Just "22.22.2",
                    nfNodeGyp = Just "13.0.0"
                  },
              isGenerator = materializeGeneratorId,
              isBuiltAt = epoch,
              isTreeCommit = Nothing,
              isStage3Digest = Just testStage3Digest,
              isLastBaseCheck = Just epoch
            }
    BS.writeFile (sidecarImageJsonPath sidecar) (LBS.toStrict (encodeImageSidecar side0))
    builds <- mkLogRef
    fake <- mkFakeDocker True iid builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    let needed =
          emptyFloors
            { nfNode = Just "22.22.2",
              nfNodeGyp = Just "13.0.1"
            }
    got <- ensureImage cfg needed
    assertEq "rebuilt for newer node-gyp" (Right EnsureBuilt) got
    calls <- readIORef builds
    assertTrue "docker build ran" (any ("-t" `elem`) calls)
    bs <- BS.readFile (sidecarImageJsonPath sidecar)
    case decodeImageSidecar bs of
      Left err -> assertFailure err
      Right side ->
        assertEq "records newer node-gyp" (Just "13.0.1") (nfNodeGyp (isSatisfies side))
    df <- decodeUtf8 <$> BS.readFile (sidecar </> "Dockerfile")
    assertTrue
      "recipe emerges overlay node-gyp"
      (">=dev-build/node-gyp-13.0.1::mndz" `T.isInfixOf` df)

-- | Sidecar with @satisfies@, a stage3 digest, and a last base check.
writeSidecarSatisfies :: FilePath -> String -> NeededFloors -> T.Text -> UTCTime -> IO ()
writeSidecarSatisfies dir iid satisfies digest lastCheck = do
  createDirectoryIfMissing True dir
  let side =
        ImageSidecar
          { isVersion = imageSidecarSchemaVersion,
            isId = T.pack iid,
            isTag = T.pack defaultMaterializeImage,
            isSatisfies = satisfies,
            isGenerator = materializeGeneratorId,
            isBuiltAt = epoch,
            isTreeCommit = Nothing,
            isStage3Digest = Just digest,
            isLastBaseCheck = Just lastCheck
          }
  BS.writeFile (sidecarImageJsonPath dir) (LBS.toStrict (encodeImageSidecar side))

testRecordedBunAboveOverlayCapped :: IO ()
testRecordedBunAboveOverlayCapped =
  withSystemTempDirectory "om-ensure-bun-cap" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        iid = "sha256:bun-146"
    seedGoAmd64 (tmp </> "gentoo")
    seedBunOverlay overlay "1.4.5" "~amd64"
    writeSidecarSatisfies
      sidecar
      iid
      emptyFloors {nfGo = Just "1.26.5", nfBun = Just "1.4.6"}
      "sha256:older"
      fourDaysBefore
    builds <- mkLogRef
    fake <- mkFakeDocker True iid builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    got <- ensureImage cfg emptyFloors {nfBun = Just "1.4.5"}
    assertEq "rebuilt for the moved stage3" (Right EnsureBuilt) got
    df <- decodeUtf8 <$> BS.readFile (sidecar </> "Dockerfile")
    assertTrue
      "recipe emerges the overlay's bun-bin"
      (">=dev-lang/bun-bin-1.4.5:0::mndz" `T.isInfixOf` df)
    assertTrue "recipe does not ask for 1.4.6" (not ("bun-bin-1.4.6" `T.isInfixOf` df))
    side <- readSide sidecar
    assertEq "records the capped bun" (Just "1.4.5") (nfBun (isSatisfies side))
    assertEq "keeps prior Go" (Just "1.26.5") (nfGo (isSatisfies side))

testRecordedBunAboveOverlayReuses :: IO ()
testRecordedBunAboveOverlayReuses =
  withSystemTempDirectory "om-ensure-bun-reuse" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        iid = "sha256:bun-146"
    seedBunOverlay overlay "1.4.5" "~amd64"
    writeSidecarSatisfies
      sidecar
      iid
      emptyFloors {nfBun = Just "1.4.6"}
      testStage3Digest
      epoch
    builds <- mkLogRef
    fake <- mkFakeDocker True iid builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    got <- ensureImage cfg emptyFloors {nfBun = Just "1.4.5"}
    assertEq "reused" (Right EnsureSkipped) got
    assertEq "no docker build" [] =<< readIORef builds
    side <- readSide sidecar
    assertEq "record unchanged" (Just "1.4.6") (nfBun (isSatisfies side))

-- | An overlay package that the image installs, and its place in the record.
data OverlayTool = OverlayTool
  { otCategory :: FilePath,
    otName :: T.Text,
    -- | What the recipe emerges for a version.
    otAtom :: T.Text -> T.Text,
    otFloor :: NeededFloors -> Maybe T.Text,
    otWithFloor :: T.Text -> NeededFloors
  }

bunTool, qlotTool, nodeGypTool :: OverlayTool
bunTool = OverlayTool "dev-lang" "bun-bin" (\v -> ">=dev-lang/bun-bin-" <> v <> ":0::mndz") nfBun (\v -> emptyFloors {nfBun = Just v})
qlotTool = OverlayTool "dev-lisp" "qlot" (\v -> ">=dev-lisp/qlot-" <> v <> "::mndz") nfQlot (\v -> emptyFloors {nfQlot = Just v})
nodeGypTool = OverlayTool "dev-build" "node-gyp" (\v -> ">=dev-build/node-gyp-" <> v <> "::mndz") nfNodeGyp (\v -> emptyFloors {nfNodeGyp = Just v})

-- | Rebuild an image for a newer Go. The record has the tool at one version,
-- and the overlay has these versions with these keywords.
rebuildWithTool :: OverlayTool -> T.Text -> [(T.Text, T.Text)] -> (Either T.Text EnsureOutcome -> FilePath -> (NeededFloors -> IO (Either T.Text EnsureOutcome, Int)) -> IO ()) -> IO ()
rebuildWithTool tool recorded ebuilds inspect =
  withSystemTempDirectory "om-ensure-tool" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        iid = "sha256:tool"
        need floors cfg builds = do
          got <- ensureImage cfg floors
          (got,) . length <$> readIORef builds
    seedGoAmd64 (tmp </> "gentoo")
    mapM_ (uncurry (writeRuntimeEbuild (overlay </> otCategory tool </> T.unpack (otName tool)) (otName tool))) ebuilds
    writeSidecarSatisfies sidecar iid (otWithFloor tool recorded) {nfGo = Just "1.26.4"} testStage3Digest epoch
    builds <- mkLogRef
    fake <- mkFakeDocker True iid builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    (got, _) <- need emptyFloors {nfGo = Just "1.26.5"} cfg builds
    inspect got sidecar (\floors -> need floors cfg builds)

-- | The rebuild emerges and records this version, and a later need for it
-- does not build again.
assertToolRebuiltAt :: OverlayTool -> T.Text -> [(T.Text, T.Text)] -> T.Text -> IO ()
assertToolRebuiltAt tool recorded ebuilds expected =
  rebuildWithTool tool recorded ebuilds $ \got sidecar again -> do
    let name = T.unpack (otName tool)
    assertEq (name <> " rebuilt") (Right EnsureBuilt) got
    df <- decodeUtf8 <$> BS.readFile (sidecar </> "Dockerfile")
    assertTrue (name <> " in the recipe") (otAtom tool expected `T.isInfixOf` df)
    side <- readSide sidecar
    assertEq (name <> " in the record") (Just expected) (otFloor tool (isSatisfies side))
    assertEq (name <> " is not built again") (Right EnsureSkipped, 1) =<< again (otWithFloor tool expected)

testRecordedToolRaised :: IO ()
testRecordedToolRaised = do
  assertToolRebuiltAt bunTool "1.4.4" [("1.5.0", "~amd64 ~arm64")] "1.5.0"
  assertToolRebuiltAt qlotTool "1.8.4" [("1.8.5", "~amd64")] "1.8.5"
  assertToolRebuiltAt nodeGypTool "13.0.0" [("13.0.0-r1", "~amd64")] "13.0.0-r1"

testRecordedToolForHost :: IO ()
testRecordedToolForHost = do
  assertToolRebuiltAt bunTool "1.4.4" [("1.4.6", "~amd64"), ("1.5.0", "~arm64")] "1.4.6"
  assertToolRebuiltAt qlotTool "1.8.4" [("1.8.5", "amd64"), ("1.9.0", "~arm64")] "1.8.5"
  assertToolRebuiltAt nodeGypTool "13.0.0" [("13.0.0-r1", "~amd64"), ("13.1.0", "~arm64")] "13.0.0-r1"

testRecordedToolNotForHost :: IO ()
testRecordedToolNotForHost =
  mapM_ keeps [(bunTool, "1.4.4", "1.5.0"), (qlotTool, "1.8.4", "1.8.5"), (nodeGypTool, "13.0.0", "13.1.0")]
  where
    keeps (tool, recorded, newer) = do
      let floors = otWithFloor tool recorded
          other = [meta newer ["~arm64"]]
      assertEq "the record keeps its version" floors (newestOverlayAtoms "amd64" other other other floors)
      assertEq "no overlay version" floors (newestOverlayAtoms "amd64" [] [] [] floors)
      assertEq "a tool that is not recorded stays out" emptyFloors (newestOverlayAtoms "arm64" other other other emptyFloors)
      rebuildWithTool tool recorded [(newer, "~arm64")] $ \got _ _ -> do
        err <- assertLeft "nothing to install" got
        assertTrue (T.unpack err) (("meets floor " <> recorded) `T.isInfixOf` err)

testPredictedRebuild :: IO ()
testPredictedRebuild = mapM_ agrees cases
  where
    recordedId = "sha256:recorded"
    cases =
      [ ("reusable", False, True, recordedId, "1.26.5", materializeGeneratorId, Right testStage3Digest),
        ("image gone", True, False, recordedId, "1.26.5", materializeGeneratorId, Right testStage3Digest),
        ("other image id", True, True, "sha256:other", "1.26.5", materializeGeneratorId, Right testStage3Digest),
        ("a need above the record", True, True, recordedId, "1.26.3", materializeGeneratorId, Right testStage3Digest),
        ("another generator", True, True, recordedId, "1.26.5", "mndz-overlay-manager-materialize-8", Right testStage3Digest),
        ("a newer base", True, True, recordedId, "1.26.5", materializeGeneratorId, Right "sha256:newer"),
        ("a failed registry request", False, True, recordedId, "1.26.5", materializeGeneratorId, Left "ConnectionFailure registry-1.docker.io")
      ]
    agrees (name, rebuilds, present, dockerId, goVersion, generator, registry) =
      withSystemTempDirectory "om-ensure-predict" $ \tmp -> do
        let overlay = tmp </> "ov"
            sidecar = tmp </> "side"
        createDirectoryIfMissing True overlay
        seedGoAmd64 (tmp </> "gentoo")
        writeSidecarGoGen sidecar recordedId goVersion generator
        side <- readSide sidecar
        BS.writeFile (sidecarImageJsonPath sidecar) (LBS.toStrict (encodeImageSidecar side {isLastBaseCheck = Just fourDaysBefore}))
        before <- BS.readFile (sidecarImageJsonPath sidecar)
        builds <- mkLogRef
        warns <- newIORef []
        fake <- mkFakeDocker present dockerId builds
        cfg0 <- mkCfg overlay sidecar fake plentyDisk Nothing
        let cfg = cfg0 {ecStage3Digest = \_ -> pure registry, ecWarn = \w -> modifyIORef' warns (<> [w])}
        assertEq (name <> ": prediction") rebuilds =<< imageWouldBuild cfg neededGo
        assertEq (name <> ": the prediction builds nothing") [] =<< readIORef builds
        assertEq (name <> ": the prediction leaves the record alone") before =<< BS.readFile (sidecarImageJsonPath sidecar)
        got <- ensureImage cfg neededGo
        assertEq (name <> ": ensure") (Right (if rebuilds then EnsureBuilt else EnsureSkipped)) got
        assertEq (name <> ": warnings") (either (const 1) (const 0) registry) . length =<< readIORef warns

testNoRebuildPredicted :: IO ()
testNoRebuildPredicted =
  withSystemTempDirectory "om-ensure-no-predict" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
    createDirectoryIfMissing True overlay
    builds <- mkLogRef
    fake <- mkFakeDocker False "" builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    assertEq "no record" True =<< imageWouldBuild cfg neededGo
    assertEq "nothing needed" False =<< imageWouldBuild cfg emptyFloors
    let raising _ = ioError (userError "docker cannot be started")
        override = cfg {ecOverrideTag = Just "op/override:tag"}
    assertEq "an override image is never built" False =<< imageWouldBuild override {ecRun = raising} neededGo
    assertEq "Docker fails" False =<< imageWouldBuild cfg {ecRun = raising} neededGo
    _ <- assertLeft "ensure fails as well" =<< ensureImage cfg {ecRun = raising} neededGo
    assertEq "nothing was built" [] =<< readIORef builds

testRecordedBunMissingOverlayUnsatisfiable :: IO ()
testRecordedBunMissingOverlayUnsatisfiable =
  withSystemTempDirectory "om-ensure-bun-missing" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        iid = "sha256:bun-146"
    createDirectoryIfMissing True overlay
    seedGoAmd64 (tmp </> "gentoo")
    writeSidecarSatisfies
      sidecar
      iid
      emptyFloors {nfGo = Just "1.26.5", nfBun = Just "1.4.6"}
      "sha256:older"
      fourDaysBefore
    builds <- mkLogRef
    fake <- mkFakeDocker True iid builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    got <- ensureImage cfg neededGo
    case got of
      Left err ->
        assertTrue
          ("unsatisfiable at the recorded bun: " <> T.unpack err)
          ("dev-lang/bun-bin" `T.isInfixOf` err && "meets floor 1.4.6" `T.isInfixOf` err)
      Right other -> assertFailure ("expected an unsatisfiable ensure, got " <> show other)
    calls <- readIORef builds
    assertTrue "no docker build" (not (any ("-t" `elem`) calls))

testBunRecipeEmergesNodeGypAfterNode :: IO ()
testBunRecipeEmergesNodeGypAfterNode = do
  df <-
    renderMapped
      "x86_64"
      [ nodeInstall "22.22.2",
        overlayNodeGypInstall "13.0.0" "amd64",
        bunInstall "1.2.0" "amd64"
      ]
  assertTrue
    "node-gyp emerge spec"
    (">=dev-build/node-gyp-13.0.0::mndz" `T.isInfixOf` df)
  assertTrue
    "node-gyp accept ::mndz ~amd64"
    (">=dev-build/node-gyp-13.0.0::mndz ~amd64" `T.isInfixOf` df)
  let (beforeGyp, afterGyp) = T.breakOn "dev-build/node-gyp" df
  assertTrue "Node install before node-gyp" ("net-libs/nodejs" `T.isInfixOf` beforeGyp)
  assertTrue "bun after node-gyp" ("dev-lang/bun-bin" `T.isInfixOf` afterGyp)
  let gypRuns = filter ("dev-build/node-gyp" `T.isInfixOf`) (dockerfileRuns df)
  assertTrue "node-gyp has a RUN" (not (null gypRuns))
  mapM_ (assertOverlayBindRun "node-gyp") gypRuns
  let bunRuns = filter ("dev-lang/bun-bin" `T.isInfixOf`) (dockerfileRuns df)
  mapM_ (assertOverlayBindRun "bun") bunRuns
  let nodeRuns = filter ("net-libs/nodejs" `T.isInfixOf`) (dockerfileRuns df)
  mapM_ (assertNoMndzBind "node") nodeRuns
  assertMndzReposSnippet df

testUvRecipePythonAndUv :: IO ()
testUvRecipePythonAndUv = do
  let key = mkPackageKey "dev-util" "codex-as-mcp"
      pv = parseEbuildVersion "2026.2.2.1"
      classify =
        [ ClassifyOk
            key
            [ ClassifiedPvUnit
                { cpuKey = key,
                  cpuPN = "codex-as-mcp",
                  cpuPV = pv,
                  cpuEco = Uv Nothing,
                  cpuClass = FullUv,
                  cpuTempBaseline = Nothing,
                  cpuDistFetch = 0,
                  cpuFetchWarnings = []
                }
            ]
        ]
      lanePlan =
        RuntimeLanePlan
          { glpLanes =
              [ LaneTarget
                  { ltLane = LaneAmd64Plain,
                    ltCeiling = Just (parseEbuildVersion "3.14"),
                    ltPackagePV = Just pv,
                    ltGoReq = Just "3.14"
                  }
              ],
            glpEbuilds = [],
            glpUniquePVs = [pv],
            glpRuntimeAtom = "dev-lang/python",
            glpDirectTagFloors = [],
            glpFloorPolicy = Nothing,
            glpUvTags = [(pv, "2026.2.2.1")],
            glpUpstreamTags = Nothing,
            glpUnreadable = Just []
          }
      plan =
        [ PlanNeedsWork key $
            PlannedDeps
              DepsWork
                { pdEco = Uv Nothing,
                  pdSource = GitHub "kky42" "codex-as-mcp" "v",
                  pdPlan = lanePlan,
                  pdLanePlan = lanePlan,
                  pdLocalPVs = [],
                  pdContentFix = [],
                  pdArchitectureChanges = [],
                  pdForceFull = [pv],
                  pdAssets = localAssets [],
                  pdRefused = [],
                  pdHypoProvider = Nothing
                }
        ]
      needed = neededFloorsFromClassified classify plan Nothing Nothing Nothing
  assertEq "python slot" ["3.14"] (nfPythonSlots needed)
  assertEq "rust floor" (Just "0") (nfRust needed)
  assertEq "uv floor" (Just "0") (nfUv needed)
  df <-
    renderMapped
      "x86_64"
      [ rustInstall,
        pythonInstall "3.14",
        uvInstall
      ]
  assertTrue "python slot emerge" ("dev-lang/python:3.14" `T.isInfixOf` df)
  assertTrue "rust emerge" ("dev-lang/rust" `T.isInfixOf` df)
  assertTrue "uv emerge" ("dev-python/uv" `T.isInfixOf` df)
  let (beforeUv, _) = T.breakOn "dev-python/uv" df
  assertTrue "rust before uv" ("dev-lang/rust" `T.isInfixOf` beforeUv)
  assertTrue "no python.org tarball" (not ("python.org" `T.isInfixOf` df))
  assertTrue "no astral release" (not ("astral.sh" `T.isInfixOf` df))
  assertTrue "no astral github release" (not ("github.com/astral-sh" `T.isInfixOf` df))

rustInstall :: ResolvedInstall
rustInstall =
  ResolvedInstall
    TkRust
    ResolvedToolchain
      { rtAtom = "dev-lang/rust",
        rtEmergeSpec = "dev-lang/rust",
        rtAcceptLine = Nothing
      }

pythonInstall :: T.Text -> ResolvedInstall
pythonInstall slot =
  ResolvedInstall
    TkPython
    ResolvedToolchain
      { rtAtom = "dev-lang/python",
        rtEmergeSpec = "dev-lang/python:" <> slot,
        rtAcceptLine = Nothing
      }

uvInstall :: ResolvedInstall
uvInstall =
  ResolvedInstall
    TkUv
    ResolvedToolchain
      { rtAtom = "dev-python/uv",
        rtEmergeSpec = "dev-python/uv",
        rtAcceptLine = Nothing
      }

testPdmRecipePythonAndPdm :: IO ()
testPdmRecipePythonAndPdm = do
  let key = mkPackageKey "dev-util" "cmake-language-server"
      pv = parseEbuildVersion "0.1.10"
      classify =
        [ ClassifyOk
            key
            [ ClassifiedPvUnit
                { cpuKey = key,
                  cpuPN = "cmake-language-server",
                  cpuPV = pv,
                  cpuEco = Pdm Nothing,
                  cpuClass = FullPdm,
                  cpuTempBaseline = Nothing,
                  cpuDistFetch = 0,
                  cpuFetchWarnings = []
                }
            ]
        ]
      lanePlan =
        RuntimeLanePlan
          { glpLanes =
              [ LaneTarget
                  { ltLane = LaneAmd64Plain,
                    ltCeiling = Just (parseEbuildVersion "3.13"),
                    ltPackagePV = Just pv,
                    ltGoReq = Just "3.12"
                  }
              ],
            glpEbuilds = [],
            glpUniquePVs = [pv],
            glpRuntimeAtom = "dev-lang/python",
            glpDirectTagFloors = [],
            glpFloorPolicy = Nothing,
            glpUvTags = [(pv, "v0.1.10")],
            glpUpstreamTags = Nothing,
            glpUnreadable = Just []
          }
      plan =
        [ PlanNeedsWork key $
            PlannedDeps
              DepsWork
                { pdEco = Pdm Nothing,
                  pdSource = GitHub "regen100" "cmake-language-server" "v",
                  pdPlan = lanePlan,
                  pdLanePlan = lanePlan,
                  pdLocalPVs = [],
                  pdContentFix = [],
                  pdArchitectureChanges = [],
                  pdForceFull = [pv],
                  pdAssets = localAssets [],
                  pdRefused = [],
                  pdHypoProvider = Nothing
                }
        ]
      needed = neededFloorsFromClassified classify plan Nothing Nothing Nothing
  assertEq "python slot" ["3.12"] (nfPythonSlots needed)
  assertEq "pdm floor" (Just "0") (nfPdm needed)
  assertEq "no rust floor" Nothing (nfRust needed)
  assertEq "no uv floor" Nothing (nfUv needed)
  installs <-
    assertRight "resolve" $
      resolveNeededInstalls
        "amd64"
        needed
        metas
        []
        []
        []
  df <- renderMapped "x86_64" installs
  assertTrue "python slot emerge" ("dev-lang/python:3.12" `T.isInfixOf` df)
  assertTrue "pdm emerge" ("dev-python/pdm" `T.isInfixOf` df)
  assertTrue "package accept keywords" ("package.accept_keywords/mndz-pdm" `T.isInfixOf` df)
  assertTrue "tilde accept line" ("dev-python/pdm::gentoo ~amd64" `T.isInfixOf` df)
  assertTrue
    "pdm dep keywords"
    ( "--autounmask=y --autounmask-continue=y \"dev-python/pdm\""
        `T.isInfixOf` df
    )
  assertTrue
    "python emerge stays plain"
    ("emerge -n \"dev-lang/python:3.12\"" `T.isInfixOf` df)
  assertTrue "no image-wide ACCEPT_KEYWORDS" (not ("ACCEPT_KEYWORDS" `T.isInfixOf` df))
  assertTrue "no rust emerge" (not ("dev-lang/rust" `T.isInfixOf` df))
  assertTrue "no uv emerge" (not ("dev-python/uv" `T.isInfixOf` df))
  assertTrue "no python.org tarball" (not ("python.org" `T.isInfixOf` df))
  assertTrue "no pdm release url" (not ("pdm-project" `T.isInfixOf` df))
  let (beforePdm, _) = T.breakOn "dev-python/pdm" df
  assertTrue "python before pdm" ("dev-lang/python:3.12" `T.isInfixOf` beforePdm)
  where
    metas =
      GentooToolchainMetas
        { gtmGo = [],
          gtmGoBin = [],
          gtmNode = [],
          gtmNodeBin = [],
          gtmRust = [],
          gtmRustBin = [],
          gtmSbcl = [],
          gtmSbclBin = [],
          gtmPython =
            [ RuntimeEbuildMeta
                { remPV = parseEbuildVersion "3.12.12",
                  remKeywords = ["amd64", "arm64"]
                }
            ],
          gtmUv = [],
          gtmUvBin = [],
          gtmPdm =
            [ RuntimeEbuildMeta
                { remPV = parseEbuildVersion "2.29.2",
                  remKeywords = ["~amd64", "~arm64"]
                }
            ]
        }

testGoOnlyOmitsNodeGyp :: IO ()
testGoOnlyOmitsNodeGyp = do
  df <- renderMapped "x86_64" [goInstall "1.26.5"]
  assertTrue "go via portage" ("dev-lang/go" `T.isInfixOf` df)
  assertTrue "Go-only omits node-gyp" (not ("dev-build/node-gyp" `T.isInfixOf` df))
  assertTrue "Go-only has no [mndz] section" (not ("[mndz]" `T.isInfixOf` df))
  assertTrue
    "Go-only does not mount /var/db/repos/mndz"
    (not ("/var/db/repos/mndz" `T.isInfixOf` df))
  assertTrue
    "Go-only does not mount mndz.conf"
    (not ("/etc/portage/repos.conf/mndz.conf" `T.isInfixOf` df))

testUnmappedDefaultNoBuild :: IO ()
testUnmappedDefaultNoBuild =
  withSystemTempDirectory "om-ensure-unmapped" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        uname = "sparc64"
    createDirectoryIfMissing True overlay
    builds <- mkLogRef
    fake <- mkFakeDocker False "" builds
    cfg <- mkCfgUname overlay sidecar fake plentyDisk Nothing uname
    got <- ensureImage cfg neededGo
    case got of
      Left msg -> do
        assertTrue "names sparc64" ("sparc64" `T.isInfixOf` msg)
        assertEq "uses unmapped helper" (ensureFailedMessage (unmappedArchMessage uname)) msg
        assertTrue
          "no host-path fallback copy"
          (not ("host-path" `T.isInfixOf` msg))
      Right o -> assertFailure ("expected unmapped fail, got " <> show o)
    calls <- readIORef builds
    assertEq "no docker build" [] calls
    dfExists <- doesFileExist (sidecar </> "Dockerfile")
    assertTrue "did not write a fossil FROM recipe" (not dfExists)

testOverrideUnmappedNoBuild :: IO ()
testOverrideUnmappedNoBuild =
  withSystemTempDirectory "om-ensure-ovr-unmapped" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        tag = "example/materialize:ci"
    createDirectoryIfMissing True overlay
    builds <- mkLogRef
    fake <- mkFakeDocker True "sha256:override" builds
    cfg <- mkCfgUname overlay sidecar fake plentyDisk (Just tag) "sparc64"
    got <- ensureImage cfg neededGo
    assertEq "inspect-only skip" (Right EnsureSkipped) got
    calls <- readIORef builds
    assertEq "no docker build" [] calls
    assertNoEcleanDocker "override unmapped" calls

testOverrideMissingNoBuild :: IO ()
testOverrideMissingNoBuild =
  withSystemTempDirectory "om-ensure-override" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        tag = "example/materialize:ci"
    createDirectoryIfMissing True overlay
    builds <- mkLogRef
    fake <- mkFakeDocker False "" builds
    cfg <- mkCfg overlay sidecar fake plentyDisk (Just tag)
    got <- ensureImage cfg neededGo
    case got of
      Left msg -> do
        assertTrue "names override" (T.pack tag `T.isInfixOf` msg)
        assertTrue
          "mentions env"
          (T.pack materializeImageEnvVar `T.isInfixOf` msg)
        assertTrue
          "does not tell operator to docker build default"
          (not ("docker/materialize/Dockerfile" `T.isInfixOf` msg))
      Right o -> assertFailure ("expected fail, got " <> show o)
    calls <- readIORef builds
    assertEq "no docker build of override" [] calls
    assertNoEcleanDocker "override missing" calls
    -- Message helper stays aligned with spec copy.
    assertTrue
      "helper names tag"
      (T.pack tag `T.isInfixOf` overrideUnusableMessage tag)

-- | A command runner that raises instead of returning a result (for example
-- @docker@ cannot be started) is a failed ensure, never an uncaught exception.
testRaisingRunnerIsFailedEnsure :: IO ()
testRaisingRunnerIsFailedEnsure =
  withSystemTempDirectory "om-ensure-raise" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        errText = "cannot start docker"
    createDirectoryIfMissing True overlay
    builds <- mkLogRef
    fake <- mkFakeDocker False "" builds
    base <- mkCfg overlay sidecar fake plentyDisk Nothing
    let raising = base {ecRun = \_ -> ioError (userError errText)}
        overridden = raising {ecOverrideTag = Just "example/materialize:ci"}
    lock <- newTreeLock
    ensureMaterializeImage lock raising neededGo
      >>= assertRaisedEnsure "default tag" errText
    ensureMaterializeImage lock overridden neededGo
      >>= assertRaisedEnsure "override tag" errText
    ensureNodeGypBootstrap lock raising neededGo
      >>= assertRaisedEnsure "node-gyp bootstrap" errText
  where
    assertRaisedEnsure :: String -> String -> Either T.Text a -> IO ()
    assertRaisedEnsure label errText = \case
      Left msg -> do
        assertTrue
          (label <> ": ensure failure prefix")
          ("failed to ensure materialize image:" `T.isPrefixOf` msg)
        assertTrue
          (label <> ": carries the error text")
          (T.pack errText `T.isInfixOf` msg)
      Right _ -> assertFailure (label <> ": expected a failed ensure")

-- | Cutting an ensure short is not a failed ensure: the asynchronous exception
-- reaches the caller and no @Left@ is produced.
testAsyncExceptionNotFailedEnsure :: IO ()
testAsyncExceptionNotFailedEnsure =
  withSystemTempDirectory "om-ensure-async" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
    createDirectoryIfMissing True overlay
    builds <- mkLogRef
    fake <- mkFakeDocker False "" builds
    base <- mkCfg overlay sidecar fake plentyDisk Nothing
    let blocking = base {ecRun = \_ -> threadDelay 60000000 >> pure (okResult "")}
    lock <- newTreeLock
    cut <- timeout 100000 (ensureMaterializeImage lock blocking neededGo)
    assertTrue "timed out, not converted to a result" (isNothing cut)
    cutGyp <- timeout 100000 (ensureNodeGypBootstrap lock blocking neededGo)
    assertTrue "node-gyp bootstrap timed out, not converted" (isNothing cutGyp)

testFakeBuildRecordsUnion :: IO ()
testFakeBuildRecordsUnion =
  withSystemTempDirectory "om-ensure-build" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        oldId = "sha256:old"
    createDirectoryIfMissing True overlay
    seedGoAmd64 (tmp </> "gentoo")
    seedBunOverlay overlay "1.3.0" "~amd64"
    writeSidecarGo sidecar oldId "1.26.5"
    builds <- mkLogRef
    fake <- mkFakeDocker True oldId builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    let needed = emptyFloors {nfBun = Just "1.3.0"}
    got <- ensureImage cfg needed
    assertEq "built" (Right EnsureBuilt) got
    calls <- readIORef builds
    assertTrue "docker build ran" (any ("-t" `elem`) calls)
    bs <- BS.readFile (sidecarImageJsonPath sidecar)
    case decodeImageSidecar bs of
      Left err -> assertFailure err
      Right side -> do
        assertEq "keeps prior Go" (Just "1.26.5") (nfGo (isSatisfies side))
        assertEq "adds Bun" (Just "1.3.0") (nfBun (isSatisfies side))
        assertEq "no SBCL paid for" Nothing (nfSbcl (isSatisfies side))
    dfExists <- doesFileExist (sidecar </> "Dockerfile")
    assertTrue "wrote Dockerfile" dfExists
    df <- decodeUtf8 <$> BS.readFile (sidecar </> "Dockerfile")
    assertTrue "recipe ::mndz" ("::mndz" `T.isInfixOf` df)
    assertTrue "recipe still has go" ("dev-lang/go" `T.isInfixOf` df)
    assertPortageCacheIds "union build" df
    assertPruneRun "union build" df

testDiskGateSkippedWhenSatisfies :: IO ()
testDiskGateSkippedWhenSatisfies =
  withSystemTempDirectory "om-ensure-disk" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        iid = "sha256:ok"
    createDirectoryIfMissing True overlay
    writeSidecarGo sidecar iid "1.26.5"
    builds <- mkLogRef
    fake <- mkFakeDocker True iid builds
    cfg <- mkCfg overlay sidecar fake tinyDisk Nothing
    got <- ensureImage cfg neededGo
    assertEq "tiny disk still skip when satisfies" (Right EnsureSkipped) got
    calls <- readIORef builds
    assertEq "no build" [] calls
    assertNoEcleanDocker "disk skip" calls
    let msg =
          imageDiskInsufficientMessage
            "/var/lib/docker"
            (1024 * 1024)
            firstImageNeedBytes
    assertTrue "disk message names path" ("/var/lib/docker" `T.isInfixOf` msg)
    assertTrue "disk message mentions free" ("free:" `T.isInfixOf` msg)
    assertTrue "disk message mentions need" ("need:" `T.isInfixOf` msg)
    assertTrue "add-toolchain bound is below first image" (addToolchainNeedBytes < firstImageNeedBytes)

testFirstBuildDiskFail :: IO ()
testFirstBuildDiskFail =
  withSystemTempDirectory "om-ensure-disk-fail" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
    createDirectoryIfMissing True overlay
    seedGoAmd64 (tmp </> "gentoo")
    builds <- mkLogRef
    fake <- mkFakeDocker False "" builds
    cfg <- mkCfg overlay sidecar fake tinyDisk Nothing
    got <- ensureImage cfg neededGo
    case got of
      Left msg -> do
        assertTrue "names docker path" ("/var/lib/docker" `T.isInfixOf` msg)
        assertTrue "mentions free" ("free:" `T.isInfixOf` msg)
        assertTrue "mentions need" ("need:" `T.isInfixOf` msg)
        assertTrue
          "combined does not invent roles"
          (not ("image layers" `T.isInfixOf` msg))
      Right o -> assertFailure ("expected disk fail, got " <> show o)
    calls <- readIORef builds
    assertEq "no docker build after disk fail" [] calls

testResolveMissNoBuild :: IO ()
testResolveMissNoBuild =
  withSystemTempDirectory "om-ensure-resolve-miss" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        gentoo = tmp </> "gentoo"
    createDirectoryIfMissing True overlay
    writeRuntimeEbuild
      (gentoo </> "dev-lisp" </> "sbcl")
      "sbcl"
      "2.6.6"
      "~amd64"
    builds <- mkLogRef
    fake <- mkFakeDocker False "" builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    got <- ensureImage cfg (emptyFloors {nfSbcl = Just "2.7.0"})
    case got of
      Left msg ->
        assertTrue "names floor" ("2.7.0" `T.isInfixOf` msg)
      Right o -> assertFailure ("expected resolve miss, got " <> show o)
    calls <- readIORef builds
    assertEq "no docker build on resolve miss" [] calls
    dfExists <- doesFileExist (sidecar </> "Dockerfile")
    assertTrue "did not write recipe" (not dfExists)

testPruneRmiThenPruneF :: IO ()
testPruneRmiThenPruneF =
  withSystemTempDirectory "om-ensure-prune" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        oldId = "sha256:old"
        newId = "sha256:new"
    createDirectoryIfMissing True overlay
    builds <- mkLogRef
    fake <- mkFakeDocker True newId builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    modifyMVar_ (ecPrevImageId cfg) (\_ -> pure (Just oldId))
    prunePreviousMaterializeImage cfg
    calls <- readIORef builds
    assertTrue "rmi previous id" (["rmi", oldId] `elem` calls)
    assertTrue "image prune -f" (["image", "prune", "-f"] `elem` calls)
    assertTrue "not prune -a" (not (any ("-a" `elem`) calls))
    assertTrue
      "not builder prune"
      (not (any ("builder" `elem`) calls))

testInspectMissingMessage :: IO ()
testInspectMissingMessage = do
  let tag = "mndz-overlay-manager/materialize:local"
      fake req = case prMode req of
        ExecCmd "docker" ("image" : "inspect" : _) ->
          pure
            ProcessResult
              { prExitCode = ExitFailure 1,
                prStdout = "",
                prStderr = "No such image"
              }
        _ ->
          pure
            ProcessResult
              { prExitCode = ExitFailure 127,
                prStdout = "",
                prStderr = "unexpected"
              }
  got <- inspectMaterializeImage fake tag
  case got of
    Left msg -> do
      assertEq "inspect uses missingImageMessage" (missingImageMessage tag) msg
      assertTrue
        "no in-repo Dockerfile recipe"
        (not ("docker/materialize/Dockerfile" `T.isInfixOf` msg))
      assertTrue "mentions ensure" ("ensures the default tag" `T.isInfixOf` msg)
    Right () -> assertFailure "expected inspect miss"

------------------------------------------------------------------------
-- Image-store layout parse (pure)
------------------------------------------------------------------------

giB :: Integer
giB = 1024 * 1024 * 1024

testParseDockerInfoFixtures :: IO ()
testParseDockerInfoFixtures = do
  overlay2 <-
    case parseDockerInfoJson (T.pack classicInfoJson) of
      Left err -> assertFailure ("overlay2 JSON: " <> T.unpack err)
      Right facts -> pure facts
  assertEq "overlay2 root" "/var/lib/docker" (difDockerRootDir overlay2)
  assertEq "overlay2 not snapshotter" False (difUsesSnapshotter overlay2)
  assertEq
    "overlay2 dump not needed"
    False
    (containerdDumpNeeded overlay2)
  assertEq
    "system socket is not bundled"
    False
    (isBundledContainerdAddress "/run/containerd/containerd.sock")

  let systemJson =
        dockerInfoJson
          "/var/lib/docker"
          True
          "/run/containerd/containerd.sock"
  systemFacts <-
    case parseDockerInfoJson (T.pack systemJson) of
      Left err -> assertFailure ("system JSON: " <> T.unpack err)
      Right facts -> pure facts
  assertEq "system snapshotter" True (difUsesSnapshotter systemFacts)
  assertEq
    "system dump needed"
    True
    (containerdDumpNeeded systemFacts)
  assertEq
    "system address"
    (Just "/run/containerd/containerd.sock")
    (difContainerdAddress systemFacts)

  let bundledJson =
        dockerInfoJson
          "/var/lib/docker"
          True
          "/run/docker/containerd/containerd.sock"
  bundledFacts <-
    case parseDockerInfoJson (T.pack bundledJson) of
      Left err -> assertFailure ("bundled JSON: " <> T.unpack err)
      Right facts -> pure facts
  assertEq "bundled snapshotter" True (difUsesSnapshotter bundledFacts)
  assertTrue
    "bundled address"
    (isBundledContainerdAddress "/run/docker/containerd/containerd.sock")
  assertEq
    "bundled dump not needed"
    False
    (containerdDumpNeeded bundledFacts)

  case parseDockerInfoJson "{\"DriverStatus\":[]}" of
    Left msg ->
      assertEq
        "missing DockerRootDir"
        (imageStoreUnresolvedMessage "docker info did not report DockerRootDir")
        msg
    Right facts ->
      assertFailure ("expected missing root, got " <> show facts)

testParseContainerdDump :: IO ()
testParseContainerdDump = do
  case parseContainerdDump (T.pack (containerdDumpText "/var/lib/containerd" Nothing)) of
    Left err -> assertFailure ("dump root: " <> T.unpack err)
    Right path -> assertEq "top-level root" "/var/lib/containerd" path
  case parseContainerdDump
    (T.pack (containerdDumpText "/var/lib/containerd" (Just "/custom/snap"))) of
    Left err -> assertFailure ("dump root_path: " <> T.unpack err)
    Right path -> assertEq "non-empty root_path wins" "/custom/snap" path
  case parseContainerdDump "version = 2\n" of
    Left msg ->
      assertEq "dump miss" containerdRootUnresolvedMessage msg
    Right path -> assertFailure ("expected dump miss, got " <> path)
  case parseContainerdDump "root = ''\n" of
    Left msg ->
      assertEq "empty root" containerdRootUnresolvedMessage msg
    Right path -> assertFailure ("expected empty root fail, got " <> path)

testImageStoreLayout :: IO ()
testImageStoreLayout = do
  overlay2 <-
    case parseDockerInfoJson (T.pack classicInfoJson) of
      Left err -> assertFailure (T.unpack err)
      Right facts -> pure facts
  case imageStoreLayout overlay2 Nothing of
    Left err -> assertFailure ("classic layout: " <> T.unpack err)
    Right layout -> do
      assertEq "classic layers" ["/var/lib/docker"] (islLayerPaths layout)
      assertEq "classic cache" ["/var/lib/docker"] (islCachePaths layout)

  bundled <-
    case parseDockerInfoJson
      ( T.pack
          ( dockerInfoJson
              "/var/lib/docker"
              True
              "/run/docker/containerd/containerd.sock"
          )
      ) of
      Left err -> assertFailure (T.unpack err)
      Right facts -> pure facts
  case imageStoreLayout bundled Nothing of
    Left err -> assertFailure ("bundled layout: " <> T.unpack err)
    Right layout -> do
      assertEq "bundled layers" ["/var/lib/docker"] (islLayerPaths layout)
      assertEq "bundled cache" ["/var/lib/docker"] (islCachePaths layout)

  systemFacts <-
    case parseDockerInfoJson
      ( T.pack
          ( dockerInfoJson
              "/var/lib/docker"
              True
              "/run/containerd/containerd.sock"
          )
      ) of
      Left err -> assertFailure (T.unpack err)
      Right facts -> pure facts
  case imageStoreLayout systemFacts Nothing of
    Left msg ->
      assertTrue
        "system without root is discovery"
        ("could not resolve the image store" `T.isInfixOf` msg)
    Right layout ->
      assertFailure ("expected discovery miss, got " <> show layout)
  case imageStoreLayout systemFacts (Just "/var/lib/containerd") of
    Left err -> assertFailure ("system layout: " <> T.unpack err)
    Right layout -> do
      assertEq
        "system layers"
        ["/var/lib/containerd"]
        (islLayerPaths layout)
      assertEq "system cache" ["/var/lib/containerd"] (islCachePaths layout)

testRoleBounds :: IO ()
testRoleBounds = do
  assertEq "first combined" (20 * giB) firstImageNeedBytes
  assertEq "add combined" (8 * giB) addToolchainNeedBytes
  assertEq "first layers" (16 * giB) firstImageLayerNeedBytes
  assertEq "first cache" (6 * giB) firstImageCacheNeedBytes
  assertEq "add layers" (6 * giB) addToolchainLayerNeedBytes
  assertEq "add cache" (2 * giB) addToolchainCacheNeedBytes
  assertTrue
    "split first does not sum past combined"
    ( firstImageLayerNeedBytes + firstImageCacheNeedBytes
        > firstImageNeedBytes
    )

------------------------------------------------------------------------
-- Split / discovery ensure IO
------------------------------------------------------------------------

splitProbe ::
  FilePath ->
  FilePath ->
  Integer ->
  Integer ->
  DiskSpaceProbe
splitProbe cachePath layerPath cacheFree layerFree =
  DiskSpaceProbe
    { dspFreeBytes = \p ->
        pure $
          Right $
            if p == cachePath
              then cacheFree
              else
                if p == layerPath
                  then layerFree
                  else 1024 * 1024,
      dspDeviceId = \p ->
        pure $
          Right $
            if p == cachePath
              then 10
              else
                if p == layerPath
                  then 20
                  else 1
    }

systemSnapshotterFake ::
  FilePath ->
  Maybe FilePath ->
  IORef [[String]] ->
  IO FakeDocker
systemSnapshotterFake dockerRoot mLayerRoot builds = do
  fake <- mkFakeDocker False "" builds
  pure
    fake
      { fdDockerInfoJson =
          dockerInfoJson dockerRoot True "/run/containerd/containerd.sock",
        fdContainerdDump =
          fmap (`containerdDumpText` Nothing) mLayerRoot
      }

assertNoBuild :: IORef [[String]] -> IO ()
assertNoBuild builds = do
  calls <- readIORef builds
  assertEq "no docker build" [] calls

testSystemDataRootTight :: IO ()
testSystemDataRootTight =
  withSystemTempDirectory "om-ensure-split-cache" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        dockerRoot = tmp </> "docker"
        layerRoot = tmp </> "containerd"
    createDirectoryIfMissing True overlay
    createDirectoryIfMissing True dockerRoot
    createDirectoryIfMissing True layerRoot
    seedGoAmd64 (tmp </> "gentoo")
    builds <- mkLogRef
    fake <- systemSnapshotterFake dockerRoot (Just layerRoot) builds
    -- BuildKit cache lives in the system containerd, so a tight Docker
    -- data-root does not block the build.
    let probe = splitProbe dockerRoot layerRoot giB (50 * giB)
    cfg <- mkCfg overlay sidecar fake probe Nothing
    got <- ensureImage cfg neededGo
    assertEq "built despite tight data-root" (Right EnsureBuilt) got

testSystemContainerdShort :: IO ()
testSystemContainerdShort =
  withSystemTempDirectory "om-ensure-split-layers" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        dockerRoot = tmp </> "docker"
        layerRoot = tmp </> "containerd"
    createDirectoryIfMissing True overlay
    createDirectoryIfMissing True dockerRoot
    createDirectoryIfMissing True layerRoot
    seedGoAmd64 (tmp </> "gentoo")
    builds <- mkLogRef
    fake <- systemSnapshotterFake dockerRoot (Just layerRoot) builds
    let probe = splitProbe dockerRoot layerRoot (50 * giB) giB
    cfg <- mkCfg overlay sidecar fake probe Nothing
    got <- ensureImage cfg neededGo
    case got of
      Left msg -> do
        assertTrue "names containerd root" (T.pack layerRoot `T.isInfixOf` msg)
        assertTrue "omits data-root" (not (T.pack dockerRoot `T.isInfixOf` msg))
        assertTrue "mentions free" ("free:" `T.isInfixOf` msg)
        assertTrue "mentions need" ("need:" `T.isInfixOf` msg)
      Right o -> assertFailure ("expected containerd-short fail, got " <> show o)
    assertNoBuild builds

testSplitAmpleOverlayTiny :: IO ()
testSplitAmpleOverlayTiny =
  withSystemTempDirectory "om-ensure-split-ok" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        dockerRoot = tmp </> "docker"
        layerRoot = tmp </> "containerd"
    createDirectoryIfMissing True overlay
    createDirectoryIfMissing True dockerRoot
    createDirectoryIfMissing True layerRoot
    seedGoAmd64 (tmp </> "gentoo")
    builds <- mkLogRef
    fake <- systemSnapshotterFake dockerRoot (Just layerRoot) builds
    let probe = splitProbe dockerRoot layerRoot (100 * giB) (100 * giB)
    cfg <- mkCfg overlay sidecar fake probe Nothing
    got <- ensureImage cfg neededGo
    assertEq "built despite tiny overlay" (Right EnsureBuilt) got
    calls <- readIORef builds
    assertTrue "docker build ran" (any ("-t" `elem`) calls)

testSnapshotterDumpMiss :: IO ()
testSnapshotterDumpMiss =
  withSystemTempDirectory "om-ensure-dump-miss" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        dockerRoot = tmp </> "docker"
    createDirectoryIfMissing True overlay
    createDirectoryIfMissing True dockerRoot
    seedGoAmd64 (tmp </> "gentoo")
    builds <- mkLogRef
    fake <- systemSnapshotterFake dockerRoot Nothing builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    got <- ensureImage cfg neededGo
    case got of
      Left msg -> do
        assertTrue
          "unresolved store"
          ("could not resolve the image store" `T.isInfixOf` msg)
        assertTrue
          "dump hint"
          ("containerd config dump must yield a root" `T.isInfixOf` msg)
        assertTrue "not a free-space line" (not ("free:" `T.isInfixOf` msg))
        assertEq
          "helper matches"
          containerdRootUnresolvedMessage
          (sndPrefix msg)
      Right o -> assertFailure ("expected discovery fail, got " <> show o)
    assertNoBuild builds
    dumps <- readIORef (fdContainerdCalls fake)
    assertTrue "invoked dump" (["config", "dump"] `elem` dumps)
    assertTrue
      "no --config"
      (not (any ("--config" `elem`) dumps))
  where
    sndPrefix msg =
      let pfx = ensureFailedMessage ""
          stripped =
            if pfx `T.isPrefixOf` msg
              then T.drop (T.length pfx) msg
              else msg
       in stripped

testSnapshotterRootMissing :: IO ()
testSnapshotterRootMissing =
  withSystemTempDirectory "om-ensure-root-miss" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
        dockerRoot = tmp </> "docker"
        missingRoot = tmp </> "no-such-containerd"
    createDirectoryIfMissing True overlay
    createDirectoryIfMissing True dockerRoot
    seedGoAmd64 (tmp </> "gentoo")
    builds <- mkLogRef
    fake <- systemSnapshotterFake dockerRoot (Just missingRoot) builds
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    got <- ensureImage cfg neededGo
    case got of
      Left msg -> do
        assertTrue
          "unresolved store"
          ("could not resolve the image store" `T.isInfixOf` msg)
        assertTrue "not a free-space line" (not ("free:" `T.isInfixOf` msg))
      Right o -> assertFailure ("expected discovery fail, got " <> show o)
    assertNoBuild builds

testBundledSnapshotterNoDump :: IO ()
testBundledSnapshotterNoDump =
  withSystemTempDirectory "om-ensure-bundled" $ \tmp -> do
    let overlay = tmp </> "ov"
        sidecar = tmp </> "side"
    createDirectoryIfMissing True overlay
    seedGoAmd64 (tmp </> "gentoo")
    builds <- mkLogRef
    fake0 <- mkFakeDocker False "" builds
    let fake =
          fake0
            { fdDockerInfoJson =
                dockerInfoJson
                  "/var/lib/docker"
                  True
                  "/run/docker/containerd/containerd.sock"
            }
    cfg <- mkCfg overlay sidecar fake plentyDisk Nothing
    got <- ensureImage cfg neededGo
    assertEq "bundled still builds" (Right EnsureBuilt) got
    calls <- readIORef builds
    assertTrue "docker build ran" (any ("-t" `elem`) calls)
    dumps <- readIORef (fdContainerdCalls fake)
    assertEq "bundled does not dump" [] dumps
