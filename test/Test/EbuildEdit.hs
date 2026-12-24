{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

module Test.EbuildEdit (tests) where

import CLI.Jobs
  ( mapConcurrentlyN,
    newWorkBudget,
    withWorkSlot,
    workBudgetCapacity,
  )
import CLI.Parser (ColorMode (..), resolveVerbosity)
import CLI.Parser qualified as V
import CLI.Progress
  ( ActiveJob (..),
    DrawPlan (..),
    JobRow (..),
    MultiHandle (..),
    MultiState (..),
    PanelIO (..),
    ProgressConfig,
    defaultPanelIO,
    mkProgressConfig,
    multiHandle,
    noopMultiHandle,
    pauseActivePanel,
    planDraw,
    renderMulti,
    resumeActivePanel,
    withMultiProgressIO,
    withStepProgressIO,
  )
import Colog (LogAction (..), Message, Msg (..))
import Colog qualified as C
import Config.Loader (ConfigError (..), loadConfig)
import Config.Types (OverlayConfig (..))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (mapConcurrently, race)
import Control.Concurrent.MVar (MVar, newMVar)
import Control.Exception (SomeException, throwIO, try)
import Control.Monad (forM_, forever, unless, void)
import Data.Aeson (eitherDecodeStrict')
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as BS
import Data.Char (isSpace)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (elemIndex, nub, sort, sortBy)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Text.IO qualified as TIO
import GHC.Stack (callStack)
import Logging.Bootstrap
  ( fmtMessageColored,
    mkLogHold,
    showSeverityColored,
    verbosityToSeverity,
  )
import Overlay.Discovery
  ( DiscoveryError (..),
    collectEbuilds,
    parseEbuildFileName,
  )
import Overlay.Types (Ebuild (..), ebuildAtom)
import Overlay.Validation (validateOverlay)
import Overlay.Version
  ( EbuildVersion (..),
    comparePV,
    parseEbuildVersion,
    prettyVersion,
  )
import System.Directory (createDirectoryIfMissing, doesFileExist, makeAbsolute)
import System.Exit (exitFailure)
import System.FilePath (takeDirectory, (</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.Apply
  ( ApplyEnv (..),
    EbuildRunner,
    applyPackagePhase1Tracked,
    foldExitHardFail,
  )
import Update.Apply.Errors
  ( ApplyUnitError (..),
    applyUnitErrorMessage,
    applyUnitHardFail,
  )
import Update.Apply.TestSupport
  ( applyPackagePhase1,
    contentFixNeeded,
    fullPathMaterializeSteps,
    goPublishAndOverlay,
    markSuccessLinesReused,
    materializePlan,
    materializeStepTotalUpper,
    newEbuildFileName,
    renderPVNoRev,
    reusePathMaterializeSteps,
    reviseMaterializeStepTotal,
    signedOverlayCommit,
  )
import Update.Assets.Hash (FileDigests (..), digestSHA512, hashBytes, sidecarLine)
import Update.Assets.Layout (cratesTarballName, depsTarballName, vendorTarballName)
import Update.Assets.Release
  ( ReleaseAsset (..),
    ReleaseInfo (..),
    ReleaseOps (..),
    findAssetByName,
    lookupNamedAsset,
    parseReleaseInfo,
  )
import Update.Auth (resolveGitHubTokenWith)
import Update.Bun.Cache (productionBunCacheOps)
import Update.Cargo.Crates (productionCargoOps)
import Update.Cargo.Msrv
  ( combineMsrv,
    normalizeRustVersion,
    parseRustMinVerFromEbuild,
    parseRustVersionField,
  )
import Update.Check (PackageEntry (..), groupNewest)
import Update.Deps.Plan (DepsPlanOps (..), productionDepsPlanOps)
import Update.EbuildEdit
  ( AssetsHost (..),
    CargoSourceForm (..),
    TagArchive (..),
    assetsOwnedTagCollision,
    assetsSrcUriParameterized,
    assetsSrcUriParameterizedFor,
    bunCompilePinBdependAtom,
    bunFloorBdependAtom,
    cargoCratesSrcUriLine,
    cargoCratesSrcUriLineFor,
    cargoProvenanceMismatch,
    defaultAssetsHost,
    ebuildAssetsRev,
    ebuildHasDevLangGoBdepend,
    ebuildNeedsCargoBodyFix,
    ebuildNeedsCargoContentFix,
    ebuildNeedsContentFix,
    ebuildNeedsContentFixAtom,
    ebuildTagArchive,
    ebuildUpstreamCommit,
    ensureBunBdepend,
    ensureBunBdependFor,
    ensureCargoAssetsSrcUri,
    ensureCargoAssetsSrcUriFor,
    ensureCodexV8Overlay,
    ensureEmptyCrates,
    ensureGoBdepend,
    ensureNodejsBdepend,
    ensureRustMinVer,
    ensureSbclAtom,
    ensureStorytoldGitSourcesHook,
    gitCratesConflict,
    goBdependAtom,
    goBdependMatches,
    hasCleanCratesIoSourceLine,
    keywordsMatch,
    manifestHasVendorDist,
    nextRevisionVersion,
    nodejsBdependMatches,
    parameterizeAssetsSrcUri,
    parameterizeAssetsSrcUriFor,
    parseEbuildSlot,
    parseManifestVendorSHA512,
    parseSrcCompileCd,
    pnCollidesWithPinIdentity,
    rewriteBunExactInvocations,
    rustyV8PinIdentity,
    sbclBdependMatches,
    setAssetsRev,
    setKeywords,
    setSlotField,
    setUpstreamCommit,
    storytoldCraftAppNames,
    stripWindowsOnlyGitCrates,
    writeVersionForPlannedPV,
  )
import Update.Engines (parseEnginesMinimum)
import Update.Git (GitOps (..))
import Update.GitHub (stripAndParse)
import Update.Go.Lanes
  ( GapLine (..),
    LaneId (..),
    LaneTarget (..),
    PlanError (..),
    PlannedEbuild (..),
    RuntimeLanePlan (..),
    VersionCandidate (..),
    assembleKeywords,
    buildGapLines,
    collapsePlannedEbuilds,
    extrasToDelete,
    filterCandidateVersions,
    laneLabel,
    laneLabelWith,
    ltLane,
    maxVersionUnder,
    missingTargets,
    planErrorMessage,
    planFromTargets,
    planNeedsWork,
    selectAllLaneTargets,
    zeroPlannedPVsError,
    pattern LaneAmd64Plain,
    pattern LaneAmd64Tilde,
    pattern LaneArm64Plain,
    pattern LaneArm64Tilde,
  )
import Update.Go.ModFetch (GoModKey (..), withGoModCache)
import Update.Go.Plan
  ( PlanOps (..),
    PlanProgress (..),
    noopPlanProgress,
    planGoPackage,
    planGoPackageWithProgress,
  )
import Update.Go.Vendor
  ( VendorOps (..),
    VendorProgress (..),
    VendorResult (..),
    buildVendorTarball,
    noopVendorProgress,
  )
import Update.Go.Version
  ( compareGoVersions,
    enrichGoModDownloadError,
    goVersionTooOldMessage,
    hostMeetsGoRequirement,
    looksLikeToolchainError,
    parseGoModGoDirective,
    parseGoVersionOutput,
    parseGoVersionToken,
  )
import Update.GpgAgent
  ( GpgAgentOps (..),
    Keygrip (..),
    ensureGpgReady,
    newGpgHandle,
    parseKeyinfoCached,
    parseSignCapableKeygrip,
    pinentryChildEnv,
    teardownGpgHandle,
  )
import Update.Hardcoded (hardcodedPolicies, lookupHardcoded, lookupPolicy)
import Update.Md5Cache
  ( EgencacheRequest (..),
    GencacheAction (..),
    PackageCacheIssue (..),
    VersionCacheStatus (..),
    buildRepositoriesConfiguration,
    cacheFilePath,
    checkLayoutCacheFormats,
    classifyVersionCache,
    decideGencacheAction,
    ebuildFileMd5,
    gencachePackages,
    inspectPackageCache,
    listNonLiveEbuildVersions,
    packageCacheGateError,
    readCacheMd5Field,
  )
import Update.Npm.Cache (productionNpmCacheOps)
import Update.Preflight (checkToolsOnPath, goAssetsRequiredTools, updateRequiredTools)
import Update.Resolve (resolveSource)
import Update.Runtime.Ceilings
  ( ArchCeilings (..),
    RuntimeCeilings (..),
    RuntimeEbuildMeta (..),
    computeCeilings,
    discoverGoCeilingsWith,
    emptyCeilings,
    isLiveRuntimeVersion,
    keywordsHasBare,
    keywordsHasTildeOrBare,
    mergeCeilingsMax,
    normalizeArchToken,
    parseKeywordsField,
    parseRuntimeEbuildMeta,
  )
import Update.SshAgent
  ( SshAgentOps (..),
    SshSession (..),
    ensureSshAgent,
  )
import Update.Targets (TargetError (..), resolveTargetToken, resolveTargets)
import Update.Types
  ( ApplyOutcome (..),
    CargoSource (..),
    EcosystemSpec (..),
    OutdatedLine (..),
    PackageKey (..),
    PackagePolicy (..),
    SuccessLine (..),
    UpdateReport (..),
    UpdateSource (..),
    UpdateStatus (..),
    UpdateTechnique (..),
    mkPackageKey,
    packageKeyText,
    splitPackageKey,
  )

tests :: TestTree
tests =
  testGroup
    "EbuildEdit"
    [ testCase "GitTag literal crate conflicts" testGitCratesConflicts,
      testCase "Upstream commit line" testUpstreamCommitLine,
      testCase "Tag archive of a SRC_URI" testTagArchive,
      testCase "Assets revision of an ebuild" testAssetsRev,
      testCase "Ebuild Edit" testEbuildEdit,
      testCase "Go Version Parse" testGoVersionParse,
      testCase "Go Bdepend Edit" testGoBdependEdit,
      testCase "Bun Bdepend floor and compile pin" testBunBdependEdit,
      testCase "Bun exact invocation rewrite" testBunExactInvocationRewrite,
      testCase "src_compile cd parse" testParseSrcCompileCd,
      testCase "Sbcl Atom Preserve Body" testSbclAtomPreserveBody,
      testCase "Nodejs Bdepend Use Replace" testNodejsBdependUseReplace,
      testCase "Vendor Go Version Gate" testVendorGoVersionGate,
      testCase "Cargo Content Fix" testCargoContentFix,
      testCase "Cargo Empty Crates SrcUri" testCargoEmptyCratesSrcUri,
      testCase "Package owned assets URI" testPackageOwnedAssetsUri,
      testCase "Codex rusty_v8 overlay writes" testCodexV8OverlayWrites,
      testCase "Cargo GitCrates Windows Omit" testCargoGitCratesWindowsOmit,
      testCase "Cargo CratesIo SrcUri" testCargoCratesIoSrcUri,
      testCase "Cargo Provenance Coherence" testCargoProvenanceCoherence,
      testCase "cargo-llvm-cov GitHub source and GIT_CRATES" testCargoLlvmCovSrcUri,
      testCase "cargo-llvm-cov donor body survives rewrite" testCargoLlvmCovDonorPreservation,
      testCase "cargo-llvm-cov donor body survives dropped GIT_CRATES" testCargoLlvmCovDroppedGitCrates,
      testCase "cargo-update donor body survives rewrite" testCargoUpdateDonorPreservation,
      testCase "cargo-outdated donor body survives rewrite" testCargoOutdatedDonorPreservation,
      testCase "sccache donor body survives rewrite" testSccacheDonorPreservation,
      testCase "Go Keywords Assembly" testGoKeywordsAssembly,
      testCase "Set Keywords" testSetKeywords,
      testCase "Origin-derived assets SRC_URI" testOriginAssetsSrcUri,
      testCase "Photocraft donor preservation" testPhotocraftDonorPreservation,
      testCase "Craft app donor preservation" testCraftAppDonorPreservation,
      testCase "gitSourcesHook missing phase gains the hook" testGitSourcesHookMissingPhase,
      testCase "gitSourcesHook donor prepare body survives" testGitSourcesHookExistingPhase,
      testCase "gitSourcesHook old hook is replaced" testGitSourcesHookReplacesOldHook,
      testCase "gitSourcesHook already correct" testGitSourcesHookAlreadyCorrect,
      testCase "gitSourcesHook no git packages" testGitSourcesHookNoGitCrates,
      testCase "gitSourcesHook codex stays on its own layout" testGitSourcesHookCodex,
      testCase "gitSourcesHook missing default hard-fails" testGitSourcesHookMissingDefault,
      testCase "storytold craft app package set" testStorytoldCraftAppPackageSet,
      testCase "craft ebuilds carry no GIT_CRATES" testCraftEbuildsCarryNoGitCrates,
      testCase "craft committed ebuilds rewrite golden" testCraftCommittedEbuildGolden
    ]

testEbuildEdit :: IO ()
testEbuildEdit = do
  let frozen =
        T.unlines
          [ "SRC_URI=\"https://github.com/dolthub/dolt/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/dolt-2.1.6/dolt-2.1.6-vendor.tar.xz\""
          ]
      fixed = parameterizeAssetsSrcUri "dolt" frozen
      already =
        "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/beads-${PV}/beads-${PV}-vendor.tar.xz\"\n"
  assertEq "frozen not parameterized" False (assetsSrcUriParameterized "dolt" frozen)
  assertTrue "fixed parameterized" (assetsSrcUriParameterized "dolt" fixed)
  assertTrue "has ${PV} tag" ("dolt-${PV}/dolt-${PV}-vendor" `T.isInfixOf` fixed)
  -- Regression: intercalate must keep the assets host path (not strip it).
  assertTrue
    "keeps mndz-overlay-assets download path"
    ( "https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/dolt-${PV}/dolt-${PV}-vendor.tar.xz"
        `T.isInfixOf` fixed
    )
  assertTrue
    "does not produce bare user/repo URL"
    (not ("https://github.com/0x6d6e647a/dolt-" `T.isInfixOf` fixed))
  assertEq
    "already parameterized unchanged path"
    already
    (parameterizeAssetsSrcUri "beads" already)
  -- Companion non-assets SRC_URI (e.g. jemalloc USE block) must survive
  -- assets parameterization for packages like dev-db/badger.
  let jemallocCompanion =
        "SRC_URI+=\" jemalloc? ( https://github.com/jemalloc/jemalloc/releases/download/5.3.0/jemalloc-5.3.0.tar.bz2 )\""
      badgerFrozen =
        T.unlines
          [ "SRC_URI=\"https://github.com/dgraph-io/badger/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/badger-4.9.4/badger-4.9.4-vendor.tar.xz\"",
            jemallocCompanion
          ]
      badgerFixed = parameterizeAssetsSrcUri "badger" badgerFrozen
  assertEq "badger frozen not parameterized" False (assetsSrcUriParameterized "badger" badgerFrozen)
  assertTrue "badger fixed parameterized" (assetsSrcUriParameterized "badger" badgerFixed)
  assertTrue
    "badger vendor URL uses ${PV}"
    ( "https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/badger-${PV}/badger-${PV}-vendor.tar.xz"
        `T.isInfixOf` badgerFixed
    )
  assertTrue
    "jemalloc companion unchanged"
    (jemallocCompanion `T.isInfixOf` badgerFixed)
  assertTrue
    "github source archive preserved"
    ( "https://github.com/dgraph-io/badger/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz"
        `T.isInfixOf` badgerFixed
    )
  let rev1 = nextRevisionVersion (parseEbuildVersion "2.1.6")
  assertEq "r1" (Numeric [2, 1, 6] (Just 1)) rev1
  let planned = parseEbuildVersion "2.1.6"
      bare = Numeric [2, 1, 6] Nothing
      r1 = Numeric [2, 1, 6] (Just 1)
      r2 = Numeric [2, 1, 6] (Just 2)
      other = parseEbuildVersion "2.1.7"
  assertEq
    "write version new PV (no local same)"
    bare
    (writeVersionForPlannedPV planned [])
  assertEq
    "write version ignores other PVs"
    bare
    (writeVersionForPlannedPV planned [other])
  assertEq
    "write version bare local → r1"
    r1
    (writeVersionForPlannedPV planned [bare])
  assertEq
    "write version local r1 → r2"
    r2
    (writeVersionForPlannedPV planned [r1])
  assertEq
    "write version max of bare and r1 is r2"
    r2
    (writeVersionForPlannedPV planned [bare, r1, other])
  assertEq
    "write version planned rev ignored when locals present"
    r2
    (writeVersionForPlannedPV r1 [r1])
  let man =
        "DIST dolt-2.1.6-vendor.tar.xz 123 BLAKE2B deadbeef SHA512 abcdef0123456789\n"
  assertEq
    "manifest sha512"
    (Just "abcdef0123456789")
    (parseManifestVendorSHA512 man "dolt-2.1.6-vendor.tar.xz")
  assertTrue
    "manifest has vendor dist"
    (manifestHasVendorDist man "dolt-2.1.6-vendor.tar.xz")
  assertTrue
    "manifest missing other dist"
    (not (manifestHasVendorDist man "crush-0.84.0-vendor.tar.xz"))
  let sidecar =
        "DIST pkg-1-models.json.asc 1 SHA512 abcdef\n"
  assertTrue
    "sidecar does not satisfy exact basename"
    (not (manifestHasVendorDist sidecar "pkg-1-models.json"))
  let distance =
        "DISTANCE pkg-1-models.json 1 SHA512 abcdef\n"
  assertTrue
    "DISTANCE token is not DIST"
    (not (manifestHasVendorDist distance "pkg-1-models.json"))

testGoVersionParse :: IO ()
testGoVersionParse = do
  let modSample =
        T.unlines
          [ "module github.com/charmbracelet/crush",
            "",
            "go 1.26.5",
            "",
            "toolchain go1.26.5",
            "",
            "require (",
            "        github.com/foo/bar v1.0.0",
            ")"
          ]
  assertEq
    "go.mod directive"
    (Just "1.26.5")
    (parseGoModGoDirective modSample)
  assertEq
    "commented go ignored"
    Nothing
    (parseGoModGoDirective "// go 1.99.0\nmodule x\n")
  assertEq
    "missing go line"
    Nothing
    (parseGoModGoDirective "module x\nrequire github.com/a/b v1\n")
  assertEq
    "go version output"
    (Just "1.26.4")
    (parseGoVersionOutput "go version go1.26.4 linux/amd64\n")
  assertEq
    "go version with experiment suffix"
    (Just "1.26.4")
    (parseGoVersionOutput "go version go1.26.4-X:nodwarf5 linux/amd64\n")
  assertEq
    "1.26 pads like 1.26.0"
    (parseGoVersionToken "1.26")
    (parseGoVersionToken "1.26.0")
  assertEq
    "host older"
    (Just LT)
    (compareGoVersions "1.26.4" "1.26.5")
  assertEq
    "host equal"
    (Just EQ)
    (compareGoVersions "1.26.5" "1.26.5")
  assertEq
    "host newer"
    (Just GT)
    (compareGoVersions "1.27.0" "1.26.5")
  assertEq
    "meets requirement"
    (Just True)
    (hostMeetsGoRequirement "1.26.5" "1.26.5")
  assertEq
    "does not meet"
    (Just False)
    (hostMeetsGoRequirement "1.26.4" "1.26.5")
  assertTrue
    "too-old message names versions"
    ( "1.26.4" `T.isInfixOf` goVersionTooOldMessage "1.26.4" "1.26.5"
        && "1.26.5" `T.isInfixOf` goVersionTooOldMessage "1.26.4" "1.26.5"
        && "GOTOOLCHAIN=auto" `T.isInfixOf` goVersionTooOldMessage "1.26.4" "1.26.5"
    )
  assertTrue
    "toolchain stderr detected"
    (looksLikeToolchainError "go: go.mod requires go >= 1.26.5 (running go 1.26.4; GOTOOLCHAIN=local)")
  assertTrue
    "enrich mentions rebuild image"
    ("rebuild the image" `T.isInfixOf` enrichGoModDownloadError "toolchain not available")

testBunBdependEdit :: IO ()
testBunBdependEdit = do
  let base =
        T.unlines
          [ "inherit shell-completion",
            "",
            "DESCRIPTION=\"x\"",
            "RDEPEND=\"sys-apps/ripgrep\""
          ]
  inserted <- assertRight "insert floor" (ensureBunBdepend "1.3.6" base)
  assertTrue "floor atom" (bunFloorBdependAtom "1.3.6" `T.isInfixOf` inserted)
  assertTrue "ripgrep kept" ("sys-apps/ripgrep" `T.isInfixOf` inserted)
  let unqualified =
        T.unlines
          [ "inherit shell-completion",
            "BDEPEND=\">=dev-lang/bun-bin-1.2.0\"",
            "RDEPEND=\"${BDEPEND}\""
          ]
  slotted <- assertRight "replace with :0" (ensureBunBdepend "1.3.6" unqualified)
  assertTrue "new floor" (bunFloorBdependAtom "1.3.6" `T.isInfixOf` slotted)
  assertTrue "old gone" (not (">=dev-lang/bun-bin-1.2.0\"" `T.isInfixOf` slotted))
  assertTrue "RDEPEND copies BDEPEND" ("RDEPEND=\"${BDEPEND}\"" `T.isInfixOf` slotted)
  let opencodeKey = mkPackageKey "dev-util" "opencode"
      opencodeBody =
        T.unlines
          [ "inherit shell-completion",
            "BDEPEND=\">=dev-lang/bun-bin-1.3.14\"",
            "RDEPEND=\"sys-apps/ripgrep\""
          ]
  pinned <-
    assertRight "compile pin" (ensureBunBdependFor opencodeKey "1.3.14" opencodeBody)
  assertTrue "exact atom" (bunCompilePinBdependAtom "1.3.14" `T.isInfixOf` pinned)
  case [ln | ln <- T.lines pinned, "RDEPEND=" `T.isPrefixOf` T.stripStart ln] of
    (rdep : _) ->
      assertTrue "RDEPEND still ripgrep only" ("sys-apps/ripgrep" `T.isInfixOf` rdep && not ("bun-bin" `T.isInfixOf` rdep))
    [] -> do
      hPutStrLn stderr "expected RDEPEND line"
      exitFailure
  let slottedEbuild = setSlotField "1.3.14" "EAPI=8\nSLOT=\"0\"\n"
  assertEq "rewritten pin slot" "1.3.14" (parseEbuildSlot slottedEbuild)
  assertEq "missing SLOT is 0" "0" (parseEbuildSlot "EAPI=8\n")

testBunExactInvocationRewrite :: IO ()
testBunExactInvocationRewrite = do
  let opencodeKey = mkPackageKey "dev-util" "opencode"
      donor =
        T.unlines
          [ "inherit shell-completion",
            "BDEPEND=\">=dev-lang/bun-bin-1.3.14\"",
            "src_compile() {",
            "\t# keep bun-1.3.14 in this comment",
            "\tcd packages/cli || die",
            "\tbun-1.3.14 --bun ./script/build.ts --single --skip-install --skip-ripgrep || die",
            "}",
            "src_test() {",
            "\tcd packages/cli || die",
            "\tbun test --timeout 30000 --only-failures || die",
            "}"
          ]
  withBdepend <-
    assertRight "compile pin bdepend" (ensureBunBdependFor opencodeKey "1.4.2" donor)
  let rewritten = rewriteBunExactInvocations "1.4.2" withBdepend
  assertTrue "exact BDEPEND" (bunCompilePinBdependAtom "1.4.2" `T.isInfixOf` rewritten)
  assertTrue
    "compile bun-exact, options kept"
    ("\tbun-1.4.2 --bun ./script/build.ts --single --skip-install --skip-ripgrep || die" `elem` T.lines rewritten)
  assertTrue "--bun option not versioned" (not ("--bun-1.4.2" `T.isInfixOf` rewritten))
  assertTrue "test bun-exact" ("bun-1.4.2 test" `T.isInfixOf` rewritten)
  assertTrue "comment unchanged" ("# keep bun-1.3.14 in this comment" `T.isInfixOf` rewritten)
  assertTrue "old compile token gone" (not ("bun-1.3.14 --bun" `T.isInfixOf` rewritten))
  assertTrue "unversioned bun test gone" (not ("\tbun test" `T.isInfixOf` rewritten))
  assertEq "cd not rewritten" (Just "packages/cli") (parseSrcCompileCd rewritten)

testParseSrcCompileCd :: IO ()
testParseSrcCompileCd = do
  assertEq
    "plain cd"
    (Just "packages/cli")
    ( parseSrcCompileCd $
        T.unlines
          [ "src_compile() {",
            "\tcd packages/cli || die",
            "\tbun-1.4.2 --bun ./script/build.ts --single --skip-install || die",
            "}"
          ]
    )
  assertEq
    "S-prefixed cd"
    (Just "packages/cli")
    ( parseSrcCompileCd $
        T.unlines
          [ "src_compile() {",
            "\tcd \"${S}/packages/cli\" || die",
            "}"
          ]
    )
  assertEq
    "comment then cd"
    (Just "packages/opencode")
    ( parseSrcCompileCd $
        T.unlines
          [ "src_compile() {",
            "\t# cd packages/cli",
            "\tcd packages/opencode || die",
            "}"
          ]
    )
  assertEq
    "missing function"
    Nothing
    (parseSrcCompileCd "DESCRIPTION=\"x\"\n")

testGoBdependEdit :: IO ()
testGoBdependEdit = do
  let base =
        T.unlines
          [ "# Copyright",
            "EAPI=8",
            "",
            "inherit go-module",
            "",
            "DESCRIPTION=\"x\"",
            "SRC_URI=\"https://example/a-${PV}.tar.gz\""
          ]
  inserted <- assertRight "insert bdepend" (ensureGoBdepend "1.26.5" base)
  assertTrue
    "inserted atom"
    (goBdependAtom "1.26.5" `T.isInfixOf` inserted)
  assertTrue "has go bdepend" (ebuildHasDevLangGoBdepend inserted)
  assertTrue "matches" (goBdependMatches "1.26.5" inserted)
  let withOld =
        T.unlines
          [ "inherit go-module",
            "BDEPEND=\">=dev-lang/go-1.24.11:=\"",
            "BDEPEND+=\" app-arch/unzip\"",
            "DESCRIPTION=\"y\""
          ]
  replaced <- assertRight "replace bdepend" (ensureGoBdepend "1.26.5" withOld)
  assertTrue
    "new atom present"
    (goBdependMatches "1.26.5" replaced)
  assertTrue
    "old atom gone"
    (not (">=dev-lang/go-1.24.11:=" `T.isInfixOf` replaced))
  assertTrue
    "unrelated bdepend kept"
    ("app-arch/unzip" `T.isInfixOf` replaced)
  case ensureGoBdepend "1.26.5" "DESCRIPTION=\"no inherit\"\n" of
    Left msg ->
      assertTrue "no inherit error" ("inherit" `T.isInfixOf` msg)
    Right _ -> do
      hPutStrLn stderr "expected Left when no inherit line"
      exitFailure
  case ensureGoBdepend "" base of
    Left _ -> pure ()
    Right _ -> do
      hPutStrLn stderr "expected Left for empty go version"
      exitFailure

-- | Regression: replacing nodejs atoms must consume full [npm] USE (no [npm]npm]).

-- | Regression: replacing nodejs atoms must consume full [npm] USE (no [npm]npm]).
testSbclAtomPreserveBody :: IO ()
testSbclAtomPreserveBody = do
  let revisedBody =
        T.unlines
          [ "src_compile() {",
            "  einfo private-prefix stamp network-disable",
            "  install -m 0755 \"${FILESDIR}/gentoo-bootstrap\" script/bootstrap",
            "  git commit --message \"Autolith ${PV} Portage source\"",
            "}",
            "src_install() {",
            "  git checkout-index --all --prefix=\"${ED}/usr/share/autolith/\"",
            "  sbcl --script \"${FILESDIR}/validate-install.lisp\"",
            "  doexe \"${FILESDIR}/installed-check\"",
            "  source /usr/lib64/autolith/autolith-runtime-env",
            "  export GIT_CONFIG_COUNT=2",
            "}"
          ]
      template =
        T.unlines
          [ "inherit toolchain-funcs",
            "",
            "DESCRIPTION=\"Live agent\"",
            "SRC_URI=\"https://github.com/luciusmagn/autolith/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/autolith-0.17.2/autolith-0.17.2-deps.tar.xz\"",
            "KEYWORDS=\"~amd64 ~x86\"",
            "IUSE=\"test\"",
            "RESTRICT=\"!test? ( test )\"",
            "RDEPEND=\"",
            ">=dev-lisp/sbcl-2.6.4:=[source]",
            "sys-apps/bubblewrap",
            "\"",
            "BDEPEND=\"",
            "${RDEPEND}",
            "\""
          ]
          <> revisedBody
      withAssets = parameterizeAssetsSrcUri "autolith" template
  fixed <- assertRight "sbcl atom" (ensureSbclAtom "2.6.4" withAssets)
  let withKw = setKeywords ["~amd64", "~ppc", "~x86"] fixed
  assertTrue "floor atom" (sbclBdependMatches "2.6.4" withKw)
  assertTrue "parameterized deps" (assetsSrcUriParameterized "autolith" withKw)
  assertTrue "preserves private body" ("private-prefix stamp network-disable" `T.isInfixOf` withKw)
  assertTrue "preserves IUSE" ("IUSE=\"test\"" `T.isInfixOf` withKw)
  assertTrue "preserves RESTRICT" ("RESTRICT=" `T.isInfixOf` withKw)
  assertTrue "preserves bubblewrap" ("sys-apps/bubblewrap" `T.isInfixOf` withKw)
  bumped <- assertRight "bump floor" (ensureSbclAtom "2.7.0" withKw)
  assertTrue "preserves revised donor body" (revisedBody `T.isSuffixOf` bumped)
  assertTrue "keeps upstream source URI" ("tags/v${PV}.tar.gz -> ${P}.tar.gz" `T.isInfixOf` bumped)
  assertTrue "new floor" (sbclBdependMatches "2.7.0" bumped)
  assertTrue "old floor gone" (not (sbclBdependMatches "2.6.4" bumped))

testNodejsBdependUseReplace :: IO ()
testNodejsBdependUseReplace = do
  let openspecStyle =
        T.unlines
          [ "inherit shell-completion",
            "RDEPEND=\">=net-libs/nodejs-20.19.0[npm]\"",
            "BDEPEND=\"${RDEPEND}\"",
            "DESCRIPTION=\"x\""
          ]
  same <- assertRight "same-version rewrite" (ensureNodejsBdepend "20.19.0" openspecStyle)
  assertTrue
    "exact atom present"
    (nodejsBdependMatches "20.19.0" same)
  assertTrue
    "no mangled USE"
    (not ("[npm]npm]" `T.isInfixOf` same))
  assertTrue
    "RDEPEND line intact form"
    ("RDEPEND=\">=net-libs/nodejs-20.19.0[npm]\"" `T.isInfixOf` same)
  case [ln | ln <- T.lines same, "RDEPEND=" `T.isPrefixOf` ln] of
    (rdep : _) ->
      assertEq "single [npm] on RDEPEND line" 1 (T.count "[npm]" rdep)
    [] -> do
      hPutStrLn stderr "expected RDEPEND line after rewrite"
      exitFailure
  let older =
        T.unlines
          [ "inherit shell-completion",
            "RDEPEND=\">=net-libs/nodejs-18.0.0[npm]\"",
            "BDEPEND=\"${RDEPEND}\""
          ]
  bumped <- assertRight "bump version" (ensureNodejsBdepend "20.19.0" older)
  assertTrue "new version" (nodejsBdependMatches "20.19.0" bumped)
  assertTrue "old version gone" (not (">=net-libs/nodejs-18.0.0" `T.isInfixOf` bumped))
  assertTrue "no mangled USE after bump" (not ("[npm]npm]" `T.isInfixOf` bumped))
  -- Go slot form still works via shared replacer.
  let goLine = "BDEPEND=\">=dev-lang/go-1.24.11:= app-arch/unzip\""
  goFixed <- assertRight "go still ok" (ensureGoBdepend "1.26.5" ("inherit go-module\n" <> goLine <> "\n"))
  assertTrue "go atom" (goBdependMatches "1.26.5" goFixed)
  assertTrue "unzip kept" ("app-arch/unzip" `T.isInfixOf` goFixed)

testVendorGoVersionGate :: IO ()
testVendorGoVersionGate = do
  downloadCalls <- newIORef (0 :: Int)
  let goMod =
        T.unlines
          [ "module example.com/pkg",
            "go 1.26.5"
          ]
      writeClone _url _tag dest = do
        createDirectoryIfMissing True dest
        TIO.writeFile (dest </> "go.mod") goMod
        pure (Right ())
      ops hostVer =
        VendorOps
          { voClone = writeClone,
            voHostGoVersion = pure (Right hostVer),
            voGoModDownload = \_ -> do
              atomicModifyIORef' downloadCalls (\n -> (n + 1, ()))
              pure (Right ()),
            voTarXz = \_goDir _entry outPath -> do
              writeFile outPath "fake-tarball"
              pure (Right ())
          }
  -- Older host: fail before download
  atomicModifyIORef' downloadCalls (const (0, ()))
  older <-
    buildVendorTarball
      (ops "1.26.4")
      noopVendorProgress
      "o"
      "r"
      "v"
      "0.1.0"
      Nothing
      "/tmp"
      "/tmp"
      "pkg-0.1.0-vendor.tar.xz"
  case older of
    Left msg -> do
      assertTrue "names host" ("1.26.4" `T.isInfixOf` msg)
      assertTrue "names required" ("1.26.5" `T.isInfixOf` msg)
      n <- readIORef downloadCalls
      assertEq "download not called when host old" 0 n
    Right _ -> do
      hPutStrLn stderr "expected hard-fail for older host Go"
      exitFailure
  -- Equal host: proceeds
  atomicModifyIORef' downloadCalls (const (0, ()))
  withSystemTempDirectory "mndz-vendor-test-" $ \outDir -> do
    ok <-
      buildVendorTarball
        (ops "1.26.5")
        noopVendorProgress
        "o"
        "r"
        "v"
        "0.1.0"
        Nothing
        outDir
        outDir
        "pkg-0.1.0-vendor.tar.xz"
    case ok of
      Right VendorResult {vrGoModVersion = mVer, vrTarballPath = path} -> do
        assertEq "go.mod version plumbed" (Just "1.26.5") mVer
        n <- readIORef downloadCalls
        assertEq "download called once" 1 n
        assertEq
          "tarball path"
          (outDir </> "pkg-0.1.0-vendor.tar.xz")
          path
      Left err -> do
        hPutStrLn stderr $ "expected success, got " <> T.unpack err
        exitFailure

testCargoContentFix :: IO ()
testCargoContentFix = do
  let listEra =
        T.unlines
          [ "inherit cargo",
            "KEYWORDS=\"~amd64\"",
            "CRATES=\"foo-1 bar-2\"",
            "SRC_URI=\"",
            "\thttps://github.com/jdx/mise/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz",
            "\t${CARGO_CRATE_URIS}",
            "\""
          ]
      fixed0 = ensureCargoAssetsSrcUri "mise" listEra
  assertTrue "no CARGO_CRATE_URIS" (not ("CARGO_CRATE_URIS" `T.isInfixOf` fixed0))
  assertTrue "has crates asset" ("-crates.tar.xz" `T.isInfixOf` fixed0)
  assertTrue "parameterized" ("${PV}" `T.isInfixOf` fixed0)
  assertTrue
    "preserves github source"
    ("github.com/jdx/mise/archive" `T.isInfixOf` fixed0)
  assertTrue
    "SRC_URI+= not nested in string"
    ( not
        ( "SRC_URI=\"\nSRC_URI+=" `T.isInfixOf` fixed0
            || "SRC_URI=\"\r\nSRC_URI+=" `T.isInfixOf` fixed0
        )
    )
  msrvEd <- assertRight "rust min" (ensureRustMinVer "1.88" fixed0)
  assertTrue "RUST_MIN_VER" ("RUST_MIN_VER=\"1.88.0\"" `T.isInfixOf` msrvEd)
  assertTrue
    "list-era needs fix"
    (ebuildNeedsCargoContentFix CargoGitTag "mise" ["~amd64"] listEra (Just "1.88.0"))
  let good =
        T.unlines
          [ "inherit cargo",
            "KEYWORDS=\"~amd64\"",
            "CRATES=\"\"",
            "RUST_MIN_VER=\"1.88.0\"",
            "SRC_URI=\"https://github.com/jdx/mise/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/mise-${PV}/mise-${PV}-crates.tar.xz\""
          ]
  assertTrue
    "tarball form ok"
    (not (ebuildNeedsCargoContentFix CargoGitTag "mise" ["~amd64"] good (Just "1.88.0")))

testCargoEmptyCratesSrcUri :: IO ()
testCargoEmptyCratesSrcUri = do
  let extras =
        T.unlines
          [ "inherit cargo",
            "KEYWORDS=\"-* ~amd64\"",
            "CRATES=\"\"",
            "GIT_CRATES=\"",
            "\tcrossterm;https://github.com/crossterm-rs/crossterm;abc",
            "\"",
            "SRC_URI=\"https://github.com/openai/codex/archive/refs/tags/rust-v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" ${CARGO_CRATE_URIS}\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/codex-${PV}/codex-${PV}-crates.tar.xz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/rusty-v8-150.4.0/rusty-v8-150.4.0-with-submodules.tar.xz\"",
            "SRC_URI+=\" https://commondatastorage.googleapis.com/chromium-browser-clang/Linux_x64/clang-llvmorg-23-init-1234-gdeadbeef-1.tar.xz\"",
            "SRC_URI+=\" https://commondatastorage.googleapis.com/chromium-browser-clang/Linux_x64/rust-toolchain-abc.tar.xz\""
          ]
      fixed = ensureCargoAssetsSrcUri "codex" extras
  assertTrue "keeps CARGO_CRATE_URIS" ("CARGO_CRATE_URIS" `T.isInfixOf` fixed)
  assertTrue "keeps GIT_CRATES" ("GIT_CRATES" `T.isInfixOf` fixed)
  assertTrue "keeps rusty_v8" ("rusty-v8-150.4.0-with-submodules.tar.xz" `T.isInfixOf` fixed)
  assertTrue "keeps clang" ("chromium-browser-clang" `T.isInfixOf` fixed)
  assertTrue "keeps rust-toolchain distfile" ("rust-toolchain-abc" `T.isInfixOf` fixed)
  assertTrue "keeps crates tarball" ("codex-${PV}-crates.tar.xz" `T.isInfixOf` fixed)
  assertTrue "keeps github archive" ("openai/codex/archive" `T.isInfixOf` fixed)
  assertTrue
    "not collapsed to two lines only"
    (length (filter ("SRC_URI" `T.isInfixOf`) (T.lines fixed)) >= 4)
  -- List-era (non-empty CRATES) still rewrites to archive + crates tarball.
  let listEra =
        T.unlines
          [ "CRATES=\"foo-1 bar-2\"",
            "SRC_URI=\"",
            "\thttps://github.com/jdx/hk/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz",
            "\t${CARGO_CRATE_URIS}",
            "\""
          ]
      listFixed = ensureCargoAssetsSrcUri "hk" listEra
  assertTrue "list-era drops CARGO_CRATE_URIS" (not ("CARGO_CRATE_URIS" `T.isInfixOf` listFixed))
  assertTrue "list-era has crates" ("hk-${PV}-crates.tar.xz" `T.isInfixOf` listFixed)
  assertTrue "list-era keeps github" ("github.com/jdx/hk/archive" `T.isInfixOf` listFixed)
  -- pycargoebuild empty CRATES is a multiline CRATES="\\n" block. That is not
  -- list-era: keep GIT_CRATES URIs, the archive -> rename, and rusty_v8 tag.
  let pycargoEmpty =
        T.unlines
          [ "CRATES=\"",
            "\"",
            "SRC_URI=\"",
            "\thttps://github.com/openai/codex/archive/refs/tags/rust-v${PV}.tar.gz",
            "\t\t-> ${P}.tar.gz",
            "\thttps://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/${PN}-${PV}/${PN}-${PV}-crates.tar.xz",
            "\thttps://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/rusty-v8-${RUSTY_V8_VER}/rusty-v8-${RUSTY_V8_VER}-with-submodules.tar.xz",
            "\thttps://commondatastorage.googleapis.com/chromium-browser-clang/Linux_x64/clang.tar.xz",
            "\t${CARGO_CRATE_URIS}",
            "\""
          ]
      emptied = ensureEmptyCrates pycargoEmpty
      fixedPycargo = ensureCargoAssetsSrcUri "codex" emptied
  assertTrue
    "pycargo empty keeps CARGO_CRATE_URIS"
    ("CARGO_CRATE_URIS" `T.isInfixOf` fixedPycargo)
  assertTrue
    "pycargo empty keeps archive rename"
    ("-> ${P}.tar.gz" `T.isInfixOf` fixedPycargo)
  assertTrue
    "pycargo empty does not glue rename onto crates"
    (not ("crates.tar.xz->" `T.isInfixOf` T.filter (/= ' ') fixedPycargo))
  assertTrue
    "pycargo empty keeps rusty_v8 release tag"
    ("/rusty-v8-${RUSTY_V8_VER}/" `T.isInfixOf` fixedPycargo)
  assertTrue
    "pycargo empty does not retag rusty_v8 as codex PV"
    (not ("/codex-${PV}/rusty-v8-" `T.isInfixOf` fixedPycargo))
  -- Two-URL Codex body is adequate for parameterization (pin-keyed rusty-v8
  -- is not a package-owned content fix).
  let adequate =
        T.unlines
          [ "inherit cargo",
            "KEYWORDS=\"-* ~amd64\"",
            "CRATES=\"\"",
            "RUST_MIN_VER=\"1.95.0\"",
            "SRC_URI=\"https://github.com/openai/codex/archive/refs/tags/rust-v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" ${CARGO_CRATE_URIS}\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/codex-${PV}/codex-${PV}-crates.tar.xz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/rusty-v8-${RUSTY_V8_VER}/rusty-v8-${RUSTY_V8_VER}-with-submodules.tar.xz\""
          ]
  assertTrue
    "codex two-url body parameterized"
    (assetsSrcUriParameterized "codex" adequate)
  assertTrue
    "codex two-url body does not need cargo body fix"
    (not (ebuildNeedsCargoBodyFix CargoGitTag "codex" ["-*", "~amd64"] adequate))
  assertTrue
    "codex two-url body does not need cargo content fix"
    ( not
        ( ebuildNeedsCargoContentFix
            CargoGitTag
            "codex"
            ["-*", "~amd64"]
            adequate
            (Just "1.95.0")
        )
    )
  -- A clean donor that newly gained GIT_CRATES still needs the fetch line,
  -- unless it is a Storytold craft app.
  let gainedFor pn =
        T.unlines
          [ "CRATES=\"\"",
            "declare -A GIT_CRATES=(",
            "\t[nucleo]='https://github.com/helix-editor/nucleo;abc;nucleo-%commit%'",
            ")",
            "SRC_URI=\"https://github.com/example/" <> pn <> "/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/" <> pn <> "-${PV}/" <> pn <> "-${PV}-crates.tar.xz\""
          ]
  forM_ ["codex", "cargo-llvm-cov"] $ \pn -> do
    let gainedFixed = ensureCargoAssetsSrcUri pn (gainedFor pn)
    assertTrue
      (T.unpack pn <> ": new GIT_CRATES gains CARGO_CRATE_URIS")
      ("SRC_URI+=\" ${CARGO_CRATE_URIS}\"" `T.isInfixOf` gainedFixed)
    assertTrue
      (T.unpack pn <> ": keeps GIT_CRATES")
      ("declare -A GIT_CRATES=(" `T.isInfixOf` gainedFixed)
    assertTrue
      (T.unpack pn <> ": new GIT_CRATES keeps crates tarball")
      ((pn <> "-${PV}-crates.tar.xz") `T.isInfixOf` gainedFixed)
  -- Storytold craft app drops the git fetch line (cargo-crates-assets).
  let craft =
        T.unlines
          [ "CRATES=\"\"",
            "",
            "declare -A GIT_CRATES=(",
            "\t[craft-ui]='https://github.com/storytold/craft-libs;abc;craft-libs-%commit%/crates/ui'",
            ")",
            "",
            "inherit cargo mndz-cargo desktop xdg",
            "",
            "SRC_URI=\"https://github.com/storytold/cadcraft/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/cadcraft-${PV}/cadcraft-${PV}-crates.tar.xz\"",
            "SRC_URI+=\" ${CARGO_CRATE_URIS}\"",
            "",
            "LICENSE=\"MIT\""
          ]
      craftFixed = ensureCargoAssetsSrcUri "cadcraft" craft
  assertEq
    "craft SRC_URI is the tag archive plus the crates tarball"
    ( T.unlines
        [ "CRATES=\"\"",
          "",
          "inherit cargo mndz-cargo desktop xdg",
          "",
          "SRC_URI=\"https://github.com/storytold/cadcraft/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
          "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/cadcraft-${PV}/cadcraft-${PV}-crates.tar.xz\"",
          "",
          "LICENSE=\"MIT\""
        ]
    )
    craftFixed
  assertTrue "craft has no CARGO_CRATE_URIS" (not ("CARGO_CRATE_URIS" `T.isInfixOf` craftFixed))
  -- A multi-line pycargoebuild SRC_URI with the git URIs inside also drops them.
  let craftMulti =
        T.unlines
          [ "CRATES=\"\"",
            "declare -A GIT_CRATES=( [craft-ui]='https://github.com/storytold/craft-libs;abc;craft-libs-%commit%/crates/ui' )",
            "SRC_URI=\"",
            "\thttps://github.com/storytold/cadcraft/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz",
            "\t${CARGO_CRATE_URIS}",
            "\"",
            "LICENSE=\"MIT\""
          ]
      craftMultiFixed = ensureCargoAssetsSrcUri "cadcraft" craftMulti
  assertTrue "multi-line craft has no CARGO_CRATE_URIS" (not ("CARGO_CRATE_URIS" `T.isInfixOf` craftMultiFixed))
  assertTrue "multi-line craft has no GIT_CRATES" (not ("GIT_CRATES" `T.isInfixOf` craftMultiFixed))
  assertTrue "multi-line craft gains crates tarball" ("cadcraft-${PV}-crates.tar.xz" `T.isInfixOf` craftMultiFixed)
  let craftString =
        T.unlines
          [ "CRATES=\"\"",
            "GIT_CRATES=\"",
            "\tcraft-ui;https://github.com/storytold/craft-libs;abc;craft-libs-%commit%/crates/ui",
            "\"",
            "SRC_URI=\"https://github.com/storytold/cadcraft/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "LICENSE=\"MIT\""
          ]
      craftStringFixed = ensureCargoAssetsSrcUri "cadcraft" craftString
  assertTrue "string-form craft has no GIT_CRATES" (not ("GIT_CRATES" `T.isInfixOf` craftStringFixed))
  assertTrue "string-form craft keeps SRC_URI" ("archive/refs/tags/v${PV}.tar.gz" `T.isInfixOf` craftStringFixed)
  assertTrue "string-form craft keeps LICENSE" ("LICENSE=\"MIT\"" `T.isInfixOf` craftStringFixed)
  let noGit =
        T.unlines
          [ "CRATES=\"\"",
            "SRC_URI=\"https://github.com/storytold/wordcraft/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/wordcraft-${PV}/wordcraft-${PV}-crates.tar.xz\""
          ]
      noGitFixed = ensureCargoAssetsSrcUri "wordcraft" noGit
  assertTrue
    "no GIT_CRATES does not add CARGO_CRATE_URIS"
    (not ("CARGO_CRATE_URIS" `T.isInfixOf` noGitFixed))

testPackageOwnedAssetsUri :: IO ()
testPackageOwnedAssetsUri = do
  let codexBody =
        T.unlines
          [ "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/codex-${PV}/codex-${PV}-crates.tar.xz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/rusty-v8-${RUSTY_V8_VER}/rusty-v8-${RUSTY_V8_VER}-with-submodules.tar.xz\""
          ]
      frozenHk =
        "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/hk-0.50.0/hk-0.50.0-crates.tar.xz\"\n"
      colliding =
        "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/rusty-v8-150.4.0/rusty-v8-150.4.0-with-submodules.tar.xz\"\n"
      mappedPns =
        [ pn
        | Just (_, pn) <- map splitPackageKey (Map.keys hardcodedPolicies)
        ]
  assertTrue
    "codex crates plus rusty-v8 is parameterized"
    (assetsSrcUriParameterized "codex" codexBody)
  assertEq
    "frozen hk crates URL is not parameterized"
    False
    (assetsSrcUriParameterized "hk" frozenHk)
  assertEq
    "all hardcoded keys split"
    (Map.size hardcodedPolicies)
    (length mappedPns)
  assertTrue
    "hardcoded PNs do not collide with rusty-v8"
    (not (any (`pnCollidesWithPinIdentity` rustyV8PinIdentity) mappedPns))
  assertTrue
    "PN rusty collides with rusty-v8"
    (pnCollidesWithPinIdentity "rusty" rustyV8PinIdentity)
  assertTrue
    "PN rusty-v8 collides with itself"
    (pnCollidesWithPinIdentity rustyV8PinIdentity rustyV8PinIdentity)
  assertTrue
    "PN rusty-v8-extra collides (identity prefixes pn)"
    (pnCollidesWithPinIdentity "rusty-v8-extra" rustyV8PinIdentity)
  assertTrue
    "codex does not collide"
    (not (pnCollidesWithPinIdentity "codex" rustyV8PinIdentity))
  assertTrue
    "collision helper flags rusty + rusty-v8 tag"
    (isJust (assetsOwnedTagCollision "rusty" colliding))
  case assetsOwnedTagCollision "rusty" colliding of
    Nothing -> do
      hPutStrLn stderr "expected collision for PN rusty vs rusty-v8 tag"
      exitFailure
    Just err ->
      assertTrue
        "collision names rusty-v8"
        ("rusty-v8" `T.isInfixOf` err)
  let rewritten = parameterizeAssetsSrcUri "rusty" colliding
  assertTrue
    "colliding tag is not rewritten to rusty-${PV}"
    (not ("rusty-${PV}" `T.isInfixOf` rewritten))
  assertTrue
    "colliding rusty-v8 tag is left in place"
    ("/rusty-v8-150.4.0/" `T.isInfixOf` rewritten)
  assertTrue
    "codex does not collide on rusty-v8 tag"
    (isNothing (assetsOwnedTagCollision "codex" colliding))

testCodexV8OverlayWrites :: IO ()
testCodexV8OverlayWrites = do
  let donor =
        T.unlines
          [ "inherit cargo",
            "RUST_MIN_VER=\"1.85.0\"",
            "RUSTY_V8_VER=\"150.4.0\"",
            "CLANG_DIST=\"clang-old.tar.xz\"",
            "RUST_TC_DIST=\"rust-old.tar.xz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/rusty-v8-150.4.0/rusty-v8-150.4.0-with-submodules.tar.xz\""
          ]
      same = ensureCodexV8Overlay "150.4.0" Nothing Nothing donor
      changed =
        ensureCodexV8Overlay
          "150.5.0"
          (Just "clang-llvmorg-new.tar.xz")
          (Just "rust-toolchain-new.tar.xz")
          donor
  assertTrue "same pin keeps ver" ("RUSTY_V8_VER=\"150.4.0\"" `T.isInfixOf` same)
  assertTrue "same pin keeps clang" ("CLANG_DIST=\"clang-old.tar.xz\"" `T.isInfixOf` same)
  assertTrue
    "src uses RUSTY_V8_VER"
    ("/rusty-v8-${RUSTY_V8_VER}/" `T.isInfixOf` same)
  assertTrue "pin change writes ver" ("RUSTY_V8_VER=\"150.5.0\"" `T.isInfixOf` changed)
  assertTrue "pin change writes clang" ("CLANG_DIST=\"clang-llvmorg-new.tar.xz\"" `T.isInfixOf` changed)
  assertTrue "pin change writes rust" ("RUST_TC_DIST=\"rust-toolchain-new.tar.xz\"" `T.isInfixOf` changed)
  assertTrue
    "parameterize does not retag rusty-v8 as codex PV"
    (not ("/codex-${PV}/rusty-v8-" `T.isInfixOf` parameterizeAssetsSrcUri "codex" changed))

testCargoGitCratesWindowsOmit :: IO ()
testCargoGitCratesWindowsOmit = do
  let lock =
        T.unlines
          [ "[[package]]",
            "name = \"crossterm\"",
            "version = \"0.28.0\"",
            "source = \"git+https://github.com/crossterm-rs/crossterm?rev=abc\"",
            "",
            "[[package]]",
            "name = \"mxc\"",
            "version = \"0.1.0\"",
            "source = \"git+https://github.com/microsoft/mxc?rev=def\"",
            "",
            "[[package]]",
            "name = \"nucleo\"",
            "version = \"0.5.0\"",
            "source = \"git+https://github.com/helix-editor/nucleo?rev=aaa\""
          ]
      toml =
        T.unlines
          [ "[package]",
            "name = \"codex-cli\"",
            "[dependencies]",
            "crossterm = { git = \"https://github.com/crossterm-rs/crossterm\" }",
            "nucleo = { git = \"https://github.com/helix-editor/nucleo\" }",
            "[target.'cfg(windows)'.dependencies]",
            "mxc = { git = \"https://github.com/microsoft/mxc\" }"
          ]
      ebuild =
        T.unlines
          [ "GIT_CRATES=\"",
            "\tcrossterm;https://github.com/crossterm-rs/crossterm;abc",
            "\tmxc;https://github.com/microsoft/mxc;def",
            "\tnucleo;https://github.com/helix-editor/nucleo;aaa",
            "\""
          ]
      fixed = stripWindowsOnlyGitCrates "codex" lock [toml] ebuild
  assertTrue "drops mxc" (not ("microsoft/mxc" `T.isInfixOf` fixed))
  assertTrue "keeps crossterm" ("crossterm-rs/crossterm" `T.isInfixOf` fixed)
  assertTrue "keeps nucleo" ("helix-editor/nucleo" `T.isInfixOf` fixed)
  let assoc =
        T.unlines
          [ "declare -A GIT_CRATES=(",
            "\t[crossterm]='https://github.com/crossterm-rs/crossterm;abc;crossterm-%commit%'",
            "\t[mxc]='https://github.com/microsoft/mxc;def;mxc-%commit%'",
            "\t[nucleo]='https://github.com/helix-editor/nucleo;aaa;nucleo-%commit%'",
            ")"
          ]
      assocFixed = stripWindowsOnlyGitCrates "codex" lock [toml] assoc
  assertTrue "assoc drops mxc" (not ("microsoft/mxc" `T.isInfixOf` assocFixed))
  assertTrue "assoc keeps crossterm" ("crossterm-rs/crossterm" `T.isInfixOf` assocFixed)
  assertTrue "assoc keeps nucleo" ("helix-editor/nucleo" `T.isInfixOf` assocFixed)
  let mixedLock =
        T.unlines
          [ "[[package]]",
            "name = \"mxc\"",
            "version = \"0.1.0\"",
            "source = \"git+https://github.com/microsoft/mxc?rev=def\"",
            "",
            "[[package]]",
            "name = \"wasm_only\"",
            "version = \"0.1.0\"",
            "source = \"git+https://example.com/wasm_only?rev=www\"",
            "",
            "[[package]]",
            "name = \"wasm_dev\"",
            "version = \"0.1.0\"",
            "source = \"git+https://example.com/wasm_dev?rev=wdv\"",
            "",
            "[[package]]",
            "name = \"egui\"",
            "version = \"0.37.0\"",
            "source = \"git+https://example.com/egui?rev=egg\"",
            "",
            "[[package]]",
            "name = \"eframe\"",
            "version = \"0.37.0\"",
            "source = \"git+https://example.com/eframe?rev=efr\"",
            "",
            "[[package]]",
            "name = \"craft-update\"",
            "version = \"0.1.0\"",
            "source = \"git+https://example.com/craft-update?rev=cup\"",
            "",
            "[[package]]",
            "name = \"dev_only\"",
            "version = \"0.1.0\"",
            "source = \"git+https://example.com/dev_only?rev=dev\""
          ]
      linuxToml =
        T.unlines
          [ "[package]",
            "name = \"ui\"",
            "[dependencies]",
            "egui = { git = \"https://example.com/egui\" }",
            "craft-update = { git = \"https://example.com/craft-update\" }"
          ]
      wasmToml =
        T.unlines
          [ "[package]",
            "name = \"web\"",
            "[target.'cfg(target_arch = \"wasm32\")'.dependencies]",
            "egui = { git = \"https://example.com/egui\" }",
            "wasm_only = { git = \"https://example.com/wasm_only\" }",
            "wasm_dev = { git = \"https://example.com/wasm_dev\" }",
            "[target.'cfg(windows)'.dependencies]",
            "mxc = { git = \"https://github.com/microsoft/mxc\" }",
            "craft-update = { git = \"https://example.com/craft-update\" }",
            "[dev-dependencies]",
            "wasm_dev = { git = \"https://example.com/wasm_dev\" }",
            "dev_only = { git = \"https://example.com/dev_only\" }"
          ]
      bothToml =
        T.unlines
          [ "[package]",
            "name = \"both\"",
            "[dependencies]",
            "eframe = { git = \"https://example.com/eframe\" }",
            "[target.'cfg(windows)'.dependencies]",
            "eframe = { git = \"https://example.com/eframe\" }"
          ]
      mixed =
        T.unlines
          [ "declare -A GIT_CRATES=(",
            "\t[mxc]='https://github.com/microsoft/mxc;def;mxc-%commit%'",
            "\t[wasm_only]='https://example.com/wasm_only;www;wasm_only-%commit%'",
            "\t[wasm_dev]='https://example.com/wasm_dev;wdv;wasm_dev-%commit%'",
            "\t[egui]='https://example.com/egui;egg;egui-%commit%'",
            "\t[eframe]='https://example.com/eframe;efr;eframe-%commit%'",
            "\t[craft-update]='https://example.com/craft-update;cup;craft-update-%commit%'",
            "\t[dev_only]='https://example.com/dev_only;dev;dev_only-%commit%'",
            ")"
          ]
      codexFixed = stripWindowsOnlyGitCrates "codex" mixedLock [linuxToml, wasmToml, bothToml] mixed
      keptIn body name = ("[" <> name <> "]=") `T.isInfixOf` body
      kept = keptIn codexFixed
  assertTrue "mixed drops mxc" (not (kept "mxc"))
  assertTrue "mixed drops wasm-only" (not (kept "wasm_only"))
  assertTrue "dev-dependency does not keep wasm crate" (not (kept "wasm_dev"))
  assertTrue "linux and wasm edges keep egui" (kept "egui")
  assertTrue "linux and windows edges keep eframe" (kept "eframe")
  assertTrue "cross-manifest edges keep craft-update" (kept "craft-update")
  assertTrue "dev-only crate stays" (kept "dev_only")
  let resolved = stripWindowsOnlyGitCrates "filmcraft" mixedLock [linuxToml, wasmToml, bothToml] mixed
      keptResolved = keptIn resolved
  assertTrue "resolved target edge keeps mxc" (keptResolved "mxc")
  assertTrue "resolved target edge keeps wasm-only" (keptResolved "wasm_only")
  assertTrue "wasm target edge keeps wasm_dev" (keptResolved "wasm_dev")
  assertTrue "resolved edges keep egui" (keptResolved "egui")
  assertTrue "dev-only crate stays for a resolved package" (keptResolved "dev_only")

testGoKeywordsAssembly :: IO ()
testGoKeywordsAssembly = do
  -- All four lanes → tilde tokens only (plain membership does not emit bare)
  assertEq
    "all four lanes tilde both arches"
    ["~amd64", "~arm64"]
    (assembleKeywords [LaneAmd64Plain, LaneAmd64Tilde, LaneArm64Plain, LaneArm64Tilde])
  -- Tilde-only membership
  assertEq "amd64 tilde only" ["~amd64"] (assembleKeywords [LaneAmd64Tilde])
  assertEq "arm64 tilde only" ["~arm64"] (assembleKeywords [LaneArm64Tilde])
  assertEq
    "both arches tilde only"
    ["~amd64", "~arm64"]
    (assembleKeywords [LaneAmd64Tilde, LaneArm64Tilde])
  -- Plain-only membership still emits tilde tokens
  assertEq "amd64 plain only" ["~amd64"] (assembleKeywords [LaneAmd64Plain])
  assertEq "arm64 plain only" ["~arm64"] (assembleKeywords [LaneArm64Plain])
  -- Plain + tilde on same arch → single ~arch (never bare, never both)
  assertEq
    "plain and tilde same arch → ~arch"
    ["~amd64"]
    (assembleKeywords [LaneAmd64Plain, LaneAmd64Tilde])
  -- Deterministic order: amd64 before arm64
  assertEq
    "order ~amd64 then ~arm64"
    ["~amd64", "~arm64"]
    (assembleKeywords [LaneArm64Plain, LaneAmd64Plain])
  -- Staggered tiers across arches: always tilde tokens
  assertEq
    "tilde amd64 + plain arm64 → both tilde"
    ["~amd64", "~arm64"]
    (assembleKeywords [LaneAmd64Tilde, LaneArm64Plain, LaneArm64Tilde])

testSetKeywords :: IO ()
testSetKeywords = do
  let base =
        T.unlines
          [ "inherit go-module",
            "KEYWORDS=\"~amd64\"",
            "DESCRIPTION=\"x\""
          ]
      fixedTilde = setKeywords ["~amd64", "~arm64"] base
  assertTrue "match dual tilde" (keywordsMatch ["~amd64", "~arm64"] fixedTilde)
  assertTrue "writes dual tilde" ("KEYWORDS=\"~amd64 ~arm64\"" `T.isInfixOf` fixedTilde)
  -- setKeywords can still write bare tokens (low-level); plans use tilde only.
  let fixedBare = setKeywords ["amd64", "arm64"] base
  assertTrue "match dual bare" (keywordsMatch ["amd64", "arm64"] fixedBare)
  assertTrue "writes bare amd64" ("KEYWORDS=\"amd64 arm64\"" `T.isInfixOf` fixedBare)
  -- Drift: existing bare vs planned tilde needs content-fix.
  assertTrue
    "bare vs tilde drift"
    (not (keywordsMatch ["~amd64"] (setKeywords ["amd64"] base)))
  assertTrue
    "content-fix on bare → ~ upgrade"
    ( ebuildNeedsContentFix
        "pkg"
        ["~amd64"]
        ( T.unlines
            [ "inherit go-module",
              "KEYWORDS=\"amd64\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/pkg-${PV}/pkg-${PV}-vendor.tar.xz\""
            ]
        )
        Nothing
    )
  let noKw =
        T.unlines
          [ "inherit go-module",
            "",
            "DESCRIPTION=\"y\""
          ]
      inserted = setKeywords ["~amd64"] noKw
  assertTrue "inserted tilde" (keywordsMatch ["~amd64"] inserted)

testCargoCratesIoSrcUri :: IO ()
testCargoCratesIoSrcUri = do
  -- pycargoebuild emits a GitHub archive line (from the manifest repository
  -- field); the manager overrides the primary source line for CratesIo.
  let pycargoBody =
        T.unlines
          [ "EAPI=8",
            "inherit cargo",
            "DESCRIPTION=\"biodiff\"",
            "SRC_URI=\"https://github.com/8051Enthusiast/biodiff/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" ${CARGO_CRATE_URIS}\""
          ]
      fixed = ensureCargoAssetsSrcUriFor CargoCratesIo "biodiff" pycargoBody
  assertTrue
    "crates.io primary source line"
    ( "SRC_URI=\"https://crates.io/api/v1/crates/biodiff/${PV}/download -> biodiff-${PV}.crate\""
        `T.isInfixOf` fixed
    )
  assertTrue
    "assets crates line present"
    ( "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/biodiff-${PV}/biodiff-${PV}-crates.tar.xz\""
        `T.isInfixOf` fixed
    )
  assertTrue
    "github archive gone"
    (not ("github.com/8051Enthusiast/biodiff/archive" `T.isInfixOf` fixed))
  assertTrue
    "no CARGO_CRATE_URIS"
    (not ("CARGO_CRATE_URIS" `T.isInfixOf` fixed))
  assertTrue
    "clean crates.io source detected"
    (hasCleanCratesIoSourceLine fixed)
  -- Idempotent: already-clean parameterized form only parameterizes.
  let clean =
        T.unlines
          [ "KEYWORDS=\"~amd64\"",
            "SRC_URI=\"https://crates.io/api/v1/crates/biodiff/${PV}/download -> biodiff-${PV}.crate\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/biodiff-${PV}/biodiff-${PV}-crates.tar.xz\""
          ]
  assertEq
    "clean form unchanged"
    clean
    (ensureCargoAssetsSrcUriFor CargoCratesIo "biodiff" clean)
  -- Body fix: CratesIo accepts the crates.io form; github form needs work.
  assertTrue
    "crates.io form ok"
    (not (ebuildNeedsCargoBodyFix CargoCratesIo "biodiff" ["~amd64"] clean))
  assertTrue
    "github form needs fix under CratesIo"
    ( ebuildNeedsCargoBodyFix
        CargoCratesIo
        "biodiff"
        ["~amd64"]
        ( T.unlines
            [ "SRC_URI=\"https://github.com/8051Enthusiast/biodiff/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/biodiff-${PV}/biodiff-${PV}-crates.tar.xz\""
            ]
        )
    )
  -- GitTag rewrite byte-identical to the pre-provenance function.
  let gitTagBody =
        T.unlines
          [ "SRC_URI=\"https://github.com/jdx/mise/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" ${CARGO_CRATE_URIS}\""
          ]
  assertEq
    "git tag rewrite unchanged"
    (ensureCargoAssetsSrcUri "mise" gitTagBody)
    (ensureCargoAssetsSrcUriFor CargoGitTag "mise" gitTagBody)
  assertTrue
    "git tag body fix unchanged"
    ( ebuildNeedsCargoBodyFix
        CargoGitTag
        "mise"
        ["~amd64"]
        gitTagBody
    )

testCargoProvenanceCoherence :: IO ()
testCargoProvenanceCoherence = do
  let cratesIo =
        T.unlines
          [ "SRC_URI=\"https://crates.io/api/v1/crates/biodiff/${PV}/download -> biodiff-${PV}.crate\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/biodiff-${PV}/biodiff-${PV}-crates.tar.xz\""
          ]
      githubForm =
        T.unlines
          [ "SRC_URI=\"https://github.com/8051Enthusiast/biodiff/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/biodiff-${PV}/biodiff-${PV}-crates.tar.xz\""
          ]
  -- Coherent CratesIo ebuild admitted.
  assertEq
    "coherent crates-io admits"
    Nothing
    (cargoProvenanceMismatch CargoCratesIo "biodiff-1.2.0" cratesIo)
  -- Coherent GitTag ebuild admitted.
  assertEq
    "coherent github admits"
    Nothing
    (cargoProvenanceMismatch CargoGitTag "hk-1.50.0" githubForm)
  -- CratesIo policy + GitHub archive line hard-fails naming both forms.
  case cargoProvenanceMismatch CargoCratesIo "biodiff-1.2.0" githubForm of
    Nothing -> fail "expected crates-io mismatch"
    Just err -> do
      assertTrue "names policy" ("CargoCratesIo" `T.isInfixOf` err)
      assertTrue "names expected form" ("crates.io/api/v1/crates" `T.isInfixOf` err)
      assertTrue "names observed form" ("GitHub archive" `T.isInfixOf` err)
      assertTrue "names ebuild" ("biodiff-1.2.0" `T.isInfixOf` err)
  -- GitTag policy + crates.io line hard-fails (reverse direction).
  case cargoProvenanceMismatch CargoGitTag "hk-1.50.0" cratesIo of
    Nothing -> fail "expected git-tag mismatch"
    Just err -> do
      assertTrue "names policy" ("CargoGitTag" `T.isInfixOf` err)
      assertTrue "names expected form" ("github.com" `T.isInfixOf` err)
      assertTrue "names observed form" ("crates.io download" `T.isInfixOf` err)
  -- Unrecognized primary form is left alone (no false positive).
  assertEq
    "other form no false positive"
    Nothing
    ( cargoProvenanceMismatch
        CargoCratesIo
        "biodiff-1.2.0"
        "SRC_URI=\"https://example.com/something.tar.gz\"\n"
    )

-- | Lockless Git tag provenance admits a GitHub archive, rejects a crates.io
-- primary line, and keeps the empty-CRATES git-crate fetch line.
testCargoLlvmCovSrcUri :: IO ()
testCargoLlvmCovSrcUri = do
  let github =
        T.unlines
          [ "CRATES=\"\"",
            "declare -A GIT_CRATES=(",
            "\t[test-helper]='https://github.com/taiki-e/test-helper.git;82e3b012a49fb16587e165986674290ef682a5b0;test-helper-%commit%'",
            ")",
            "SRC_URI=\"https://github.com/taiki-e/cargo-llvm-cov/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/cargo-llvm-cov-${PV}/cargo-llvm-cov-${PV}-crates.tar.xz\"",
            "SRC_URI+=\" ${CARGO_CRATE_URIS}\""
          ]
      cratesIo =
        T.unlines
          [ "CRATES=\"\"",
            "SRC_URI=\"https://crates.io/api/v1/crates/cargo-llvm-cov/${PV}/download -> cargo-llvm-cov-${PV}.crate\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/cargo-llvm-cov-${PV}/cargo-llvm-cov-${PV}-crates.tar.xz\""
          ]
  assertEq
    "github archive admitted"
    Nothing
    (cargoProvenanceMismatch CargoGitTagGenerateLock "cargo-llvm-cov-0.9.1.ebuild" github)
  case cargoProvenanceMismatch CargoGitTagGenerateLock "cargo-llvm-cov-0.9.1.ebuild" cratesIo of
    Nothing -> fail "expected crates.io mismatch"
    Just err -> do
      assertTrue "names provenance" ("CargoGitTagGenerateLock" `T.isInfixOf` err)
      assertTrue "names expected form" ("github.com" `T.isInfixOf` err)
      assertTrue "names observed form" ("crates.io download" `T.isInfixOf` err)
      assertTrue "names the ebuild" ("cargo-llvm-cov-0.9.1.ebuild" `T.isInfixOf` err)
      assertTrue "not classified as crates.io provenance" (not ("CargoCratesIo" `T.isInfixOf` err))
  let gained =
        T.unlines
          [ "CRATES=\"\"",
            "declare -A GIT_CRATES=(",
            "\t[test-helper]='https://github.com/taiki-e/test-helper.git;82e3b012a49fb16587e165986674290ef682a5b0;test-helper-%commit%'",
            ")",
            "SRC_URI=\"https://github.com/taiki-e/cargo-llvm-cov/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/cargo-llvm-cov-0.9.0/cargo-llvm-cov-0.9.0-crates.tar.xz\""
          ]
      fixed = ensureCargoAssetsSrcUriFor CargoGitTagGenerateLock "cargo-llvm-cov" gained
  assertTrue
    "primary stays the GitHub tag archive"
    ( "https://github.com/taiki-e/cargo-llvm-cov/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz"
        `T.isInfixOf` fixed
    )
  assertTrue
    "assets crates line"
    ("cargo-llvm-cov-${PV}/cargo-llvm-cov-${PV}-crates.tar.xz" `T.isInfixOf` fixed)
  assertTrue "frozen 0.9.0 URL is parameterized" (not ("cargo-llvm-cov-0.9.0" `T.isInfixOf` fixed))
  assertTrue
    "GIT_CRATES fetch line stays"
    ("SRC_URI+=\" ${CARGO_CRATE_URIS}\"" `T.isInfixOf` fixed)
  assertTrue "GIT_CRATES declaration stays" ("test-helper" `T.isInfixOf` fixed)
  assertTrue "not a crates.io primary" (not ("crates.io/api/v1/crates" `T.isInfixOf` fixed))

-- | A 0.9.0-shaped donor rewritten the way Cargo apply does for PV 0.9.1.
-- pycargoebuild replaces CRATES, GIT_CRATES, and the crate-license block;
-- the manager empties CRATES, parameterizes SRC_URI, and rewrites KEYWORDS
-- and RUST_MIN_VER. The wrapper, test phase, and dependency lines stay.
testCargoLlvmCovDonorPreservation :: IO ()
testCargoLlvmCovDonorPreservation = do
  let oldGen =
        T.unlines
          [ "# Dependent crate licenses",
            "LICENSE+=\"",
            "\tMIT",
            "\tZLIB",
            "\""
          ]
      newGen =
        T.unlines
          [ "# Dependent crate licenses",
            "LICENSE+=\"",
            "\tApache-2.0",
            "\tUnicode-3.0",
            "\""
          ]
      oldGit =
        T.unlines
          [ "declare -A GIT_CRATES=(",
            "\t[old-helper]='https://github.com/example/old-helper;aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa;old-helper-%commit%'",
            ")"
          ]
      newGit =
        T.unlines
          [ "declare -A GIT_CRATES=(",
            "\t[test-helper]='https://github.com/taiki-e/test-helper.git;82e3b012a49fb16587e165986674290ef682a5b0;test-helper-%commit%'",
            ")"
          ]
      donor =
        T.unlines
          [ "EAPI=8",
            "",
            "RUST_MIN_VER=\"1.87.0\"",
            "",
            "CRATES=\"",
            "\toldcrate@1.0.0",
            "\"",
            "",
            oldGit,
            "inherit cargo",
            "",
            "DESCRIPTION=\"Cargo subcommand for LLVM source-based code coverage\"",
            "HOMEPAGE=\"https://github.com/taiki-e/cargo-llvm-cov\"",
            "SRC_URI=\"https://github.com/taiki-e/cargo-llvm-cov/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/cargo-llvm-cov-0.9.0/cargo-llvm-cov-0.9.0-crates.tar.xz\"",
            "",
            "LICENSE=\"|| ( Apache-2.0 MIT )\"",
            oldGen,
            "SLOT=\"0\"",
            "KEYWORDS=\"~amd64\"",
            "IUSE=\"test\"",
            "RESTRICT=\"!test? ( test )\"",
            "",
            "RDEPEND=\"llvm-core/llvm\"",
            "BDEPEND=\"test? ( dev-vcs/git )\"",
            "",
            "QA_FLAGS_IGNORED=\"usr/libexec/cargo-llvm-cov/cargo-llvm-cov\"",
            "",
            "src_prepare() {",
            "\tdefault",
            "\tsed -i -e 's|git = \"https://github.com/taiki-e/test-helper.git\"|path = \"${WORKDIR}/test-helper\"|' Cargo.toml || die",
            "}",
            "",
            "src_test() {",
            "\tgit init",
            "\tsource \"${FILESDIR}/cargo-llvm-cov\"",
            "\tlocal CARGO_SKIP_TESTS=( trybuild ui_test )",
            "\tcargo_src_test",
            "}",
            "",
            "src_install() {",
            "\texeinto /usr/libexec/cargo-llvm-cov",
            "\tnewexe target/release/cargo-llvm-cov cargo-llvm-cov",
            "\tdobin \"${FILESDIR}/cargo-llvm-cov\"",
            "}"
          ]
      simulated = T.replace oldGit newGit (T.replace oldGen newGen donor)
      keywords =
        [ "~amd64",
          "~arm",
          "~arm64",
          "~loong",
          "~mips",
          "~ppc",
          "~ppc64",
          "~riscv",
          "~s390",
          "~sparc",
          "~x86"
        ]
      rewritten0 =
        setKeywords
          keywords
          ( ensureCargoAssetsSrcUriFor
              CargoGitTagGenerateLock
              "cargo-llvm-cov"
              (ensureEmptyCrates simulated)
          )
  rewritten <- assertRight "rust min" (ensureRustMinVer "1.88" rewritten0)
  assertTrue "IUSE survives" ("IUSE=\"test\"" `T.isInfixOf` rewritten)
  assertTrue "RESTRICT survives" ("RESTRICT=\"!test? ( test )\"" `T.isInfixOf` rewritten)
  assertTrue "unslotted llvm survives" ("RDEPEND=\"llvm-core/llvm\"" `T.isInfixOf` rewritten)
  assertTrue "git test dep survives" ("BDEPEND=\"test? ( dev-vcs/git )\"" `T.isInfixOf` rewritten)
  assertTrue
    "wrapper install survives"
    ("dobin \"${FILESDIR}/cargo-llvm-cov\"" `T.isInfixOf` rewritten)
  assertTrue
    "libexec directory survives"
    ("exeinto /usr/libexec/cargo-llvm-cov" `T.isInfixOf` rewritten)
  assertTrue
    "libexec binary survives"
    ("usr/libexec/cargo-llvm-cov/cargo-llvm-cov" `T.isInfixOf` rewritten)
  assertTrue
    "src_test skips survive"
    ("CARGO_SKIP_TESTS=( trybuild ui_test )" `T.isInfixOf` rewritten)
  assertTrue
    "QA_FLAGS_IGNORED survives"
    ( "QA_FLAGS_IGNORED=\"usr/libexec/cargo-llvm-cov/cargo-llvm-cov\""
        `T.isInfixOf` rewritten
    )
  assertTrue
    "test-helper path rewrite survives"
    ("taiki-e/test-helper.git" `T.isInfixOf` rewritten && "src_prepare()" `T.isInfixOf` rewritten)
  assertTrue "CRATES emptied" ("CRATES=\"\"" `T.isInfixOf` rewritten)
  assertTrue "old crate list dropped" (not ("oldcrate@1.0.0" `T.isInfixOf` rewritten))
  assertTrue
    "GIT_CRATES updated"
    ( "82e3b012a49fb16587e165986674290ef682a5b0" `T.isInfixOf` rewritten
        && "test-helper" `T.isInfixOf` rewritten
    )
  assertTrue "old git pin dropped" (not ("old-helper" `T.isInfixOf` rewritten))
  assertTrue
    "git crate fetch line added"
    ("SRC_URI+=\" ${CARGO_CRATE_URIS}\"" `T.isInfixOf` rewritten)
  let (generated, _after) = T.breakOn "SLOT=\"0\"" rewritten
  assertTrue "generated license block changed" ("Unicode-3.0" `T.isInfixOf` generated)
  assertTrue "old generated license dropped" (not ("ZLIB" `T.isInfixOf` generated))
  assertTrue
    "primary license stays"
    ("LICENSE=\"|| ( Apache-2.0 MIT )\"" `T.isInfixOf` rewritten)
  assertTrue "RUST_MIN_VER updated" ("RUST_MIN_VER=\"1.88.0\"" `T.isInfixOf` rewritten)
  assertTrue "old floor dropped" (not ("RUST_MIN_VER=\"1.87.0\"" `T.isInfixOf` rewritten))
  assertTrue
    "KEYWORDS updated"
    ( "KEYWORDS=\"~amd64 ~arm ~arm64 ~loong ~mips ~ppc ~ppc64 ~riscv ~s390 ~sparc ~x86\""
        `T.isInfixOf` rewritten
    )
  assertTrue
    "assets SRC_URI parameterized to the new PV"
    ( "cargo-llvm-cov-${PV}/cargo-llvm-cov-${PV}-crates.tar.xz" `T.isInfixOf` rewritten
        && not ("cargo-llvm-cov-0.9.0" `T.isInfixOf` rewritten)
    )
  assertTrue
    "primary source stays the GitHub tag archive"
    ( "github.com/taiki-e/cargo-llvm-cov/archive/refs/tags/v${PV}.tar.gz"
        `T.isInfixOf` rewritten
    )

-- | A 0.9.2-r1-shaped body after pycargoebuild wrote no @GIT_CRATES@, as for
-- 0.9.4, whose lock has no git packages. The guard in @src_prepare@ names
-- @GIT_CRATES@, so the rewrite must not mistake it for a declaration.
testCargoLlvmCovDroppedGitCrates :: IO ()
testCargoLlvmCovDroppedGitCrates = do
  let phases =
        T.unlines
          [ "src_prepare() {",
            "\tdefault",
            "",
            "\tcp \"${FILESDIR}/cargo-llvm-cov\" \"${T}/cargo-llvm-cov\" || die",
            "\thprefixify \"${T}/cargo-llvm-cov\"",
            "",
            "\tif [[ -v GIT_CRATES[test-helper] ]]; then",
            "\t\tlocal uri commit dir",
            "\t\tIFS=';' read -r uri commit dir <<< \"${GIT_CRATES[test-helper]}\"",
            "\t\t[[ -n ${commit} ]] || die \"test-helper GIT_CRATES entry has no commit\"",
            "\t\tsed -i -e \"s|${needle}|path = \\\"${path}\\\"|\" Cargo.toml || die",
            "\tfi",
            "}",
            "",
            "src_test() {",
            "\t. \"${T}/cargo-llvm-cov\" || die",
            "\tcargo_llvm_cov_lookup || die",
            "\tlocal CARGO_SKIP_TESTS=( trybuild ui_test )",
            "\tcargo_src_test",
            "}",
            "",
            "src_install() {",
            "\texeinto /usr/libexec/cargo-llvm-cov",
            "\tnewexe \"$(cargo_target_dir)/cargo-llvm-cov\" cargo-llvm-cov",
            "\tdobin \"${T}/cargo-llvm-cov\"",
            "}"
          ]
      generated =
        T.unlines
          [ "EAPI=8",
            "",
            "RUST_MIN_VER=\"1.87.0\"",
            "",
            "CRATES=\"\"",
            "",
            "inherit cargo prefix",
            "",
            "DESCRIPTION=\"Cargo subcommand for LLVM source-based code coverage\"",
            "HOMEPAGE=\"https://github.com/taiki-e/cargo-llvm-cov\"",
            "SRC_URI=\"https://github.com/taiki-e/cargo-llvm-cov/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/cargo-llvm-cov-${PV}/cargo-llvm-cov-${PV}-crates.tar.xz\"",
            "SRC_URI+=\" ${CARGO_CRATE_URIS}\"",
            "",
            "LICENSE=\"|| ( Apache-2.0 MIT )\"",
            "SLOT=\"0\"",
            "KEYWORDS=\"~amd64\"",
            ""
          ]
          <> phases
      rewritten0 =
        setKeywords
          ["~amd64", "~arm64"]
          ( ensureCargoAssetsSrcUriFor
              CargoGitTagGenerateLock
              "cargo-llvm-cov"
              (ensureEmptyCrates generated)
          )
  rewritten <- assertRight "rust min" (ensureRustMinVer "1.88" rewritten0)
  let (header, rewrittenPhases) = T.breakOn "src_prepare() {" rewritten
  assertTrue "no GIT_CRATES declaration" (not ("GIT_CRATES" `T.isInfixOf` header))
  assertTrue "prefix eclass survives" ("inherit cargo prefix\n" `T.isInfixOf` header)
  assertEq "src_prepare, src_test and src_install are unchanged" phases rewrittenPhases

-- | A 22.1.0-shaped cargo-update donor rewritten the way Cargo apply does
-- for PV 22.1.1. pycargoebuild replaces the crate-license block; the manager
-- empties CRATES, parameterizes the assets SRC_URI, and rewrites KEYWORDS
-- and RUST_MIN_VER. The USE contract, both programs, and the crates.io
-- primary source stay.
testCargoUpdateDonorPreservation :: IO ()
testCargoUpdateDonorPreservation = do
  let oldGen =
        T.unlines
          [ "# Dependent crate licenses",
            "LICENSE+=\"",
            "\tMIT",
            "\tZLIB",
            "\""
          ]
      newGen =
        T.unlines
          [ "# Dependent crate licenses",
            "LICENSE+=\"",
            "\tApache-2.0",
            "\tUnicode-3.0",
            "\""
          ]
      donor =
        T.unlines
          [ "EAPI=8",
            "",
            "RUST_MIN_VER=\"1.86.0\"",
            "",
            "CRATES=\"",
            "\toldcrate@1.0.0",
            "\"",
            "",
            "inherit cargo",
            "",
            "DESCRIPTION=\"A cargo subcommand for checking and applying updates to installed executables\"",
            "HOMEPAGE=\"https://github.com/nabijaczleweli/cargo-update\"",
            "SRC_URI=\"https://crates.io/api/v1/crates/cargo-update/${PV}/download -> cargo-update-${PV}.crate\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/cargo-update-22.1.0/cargo-update-22.1.0-crates.tar.xz\"",
            "",
            "LICENSE=\"MIT\"",
            oldGen,
            "SLOT=\"0\"",
            "KEYWORDS=\"~amd64\"",
            "IUSE=\"+system-openssl +system-libgit2 +system-libcurl +libsecret +man test\"",
            "REQUIRED_USE=\"system-libcurl? ( system-openssl )\"",
            "RESTRICT=\"!test? ( test )\"",
            "",
            "DEPEND=\"",
            "\tsystem-openssl? ( dev-libs/openssl:= )",
            "\tsystem-libgit2? ( >=dev-libs/libgit2-1.9.0 <dev-libs/libgit2-1.10:= )",
            "\tsystem-libcurl? ( net-misc/curl[http2] )",
            "\tnet-libs/libssh2:=",
            "\tsys-libs/zlib:=",
            "\"",
            "RDEPEND=\"",
            "\t${DEPEND}",
            "\tlibsecret? ( app-crypt/libsecret )",
            "\"",
            "BDEPEND=\"",
            "\tvirtual/pkgconfig",
            "\tdev-build/cmake",
            "\tman? ( app-text/ronn-ng )",
            "\t!system-openssl? ( dev-lang/perl )",
            "\"",
            "",
            "QA_FLAGS_IGNORED=\"usr/bin/cargo-install-update usr/bin/cargo-install-update-config\"",
            "",
            "src_configure() {",
            "\tlocal myfeatures=(",
            "\t\t$(usev !system-openssl vendored-openssl)",
            "\t\t$(usev !system-libgit2 vendored-libgit2)",
            "\t\t$(usev !system-libcurl vendored-libcurl)",
            "\t)",
            "\texport LIBSSH2_SYS_USE_PKG_CONFIG=1",
            "\tif use system-openssl; then",
            "\t\texport OPENSSL_NO_VENDOR=1",
            "\tfi",
            "\tif use system-libgit2; then",
            "\t\texport LIBGIT2_NO_VENDOR=1",
            "\tfi",
            "\tcargo_src_configure",
            "}",
            "",
            "src_test() {",
            "\tcargo_src_test",
            "}",
            "",
            "src_install() {",
            "\tcargo_src_install",
            "\t# /usr/bin/cargo-install-update",
            "\t# /usr/bin/cargo-install-update-config",
            "\tif use man; then",
            "\t\texport HOME=\"${T}\"",
            "\t\texport RUBYOPT=\"-Eutf-8:utf-8\"",
            "\t\tronn -r man/*.md || die",
            "\t\tdoman man/*.1 || die",
            "\tfi",
            "}"
          ]
      simulated = T.replace oldGen newGen donor
      keywords =
        [ "~amd64",
          "~arm",
          "~arm64",
          "~loong",
          "~mips",
          "~ppc",
          "~ppc64",
          "~riscv",
          "~s390",
          "~sparc",
          "~x86"
        ]
      rewritten0 =
        setKeywords
          keywords
          ( ensureCargoAssetsSrcUriFor
              CargoCratesIo
              "cargo-update"
              (ensureEmptyCrates simulated)
          )
  rewritten <- assertRight "rust min" (ensureRustMinVer "1.88" rewritten0)
  assertTrue
    "IUSE survives"
    ( "IUSE=\"+system-openssl +system-libgit2 +system-libcurl +libsecret +man test\""
        `T.isInfixOf` rewritten
    )
  assertTrue
    "REQUIRED_USE survives"
    ( "REQUIRED_USE=\"system-libcurl? ( system-openssl )\""
        `T.isInfixOf` rewritten
    )
  assertTrue
    "cargo-install-update path survives"
    ("# /usr/bin/cargo-install-update\n" `T.isInfixOf` rewritten)
  assertTrue
    "cargo-install-update-config path survives"
    ("# /usr/bin/cargo-install-update-config\n" `T.isInfixOf` rewritten)
  assertTrue
    "QA_FLAGS_IGNORED survives"
    ( "QA_FLAGS_IGNORED=\"usr/bin/cargo-install-update usr/bin/cargo-install-update-config\""
        `T.isInfixOf` rewritten
    )
  assertTrue
    "primary source stays the crates.io download"
    ( "https://crates.io/api/v1/crates/cargo-update/${PV}/download -> cargo-update-${PV}.crate"
        `T.isInfixOf` rewritten
    )
  assertTrue "RESTRICT survives" ("RESTRICT=\"!test? ( test )\"" `T.isInfixOf` rewritten)
  assertTrue
    "system-library configure survives"
    ( "OPENSSL_NO_VENDOR=1" `T.isInfixOf` rewritten
        && "LIBGIT2_NO_VENDOR=1" `T.isInfixOf` rewritten
        && "LIBSSH2_SYS_USE_PKG_CONFIG=1" `T.isInfixOf` rewritten
        && "vendored-openssl" `T.isInfixOf` rewritten
        && "vendored-libgit2" `T.isInfixOf` rewritten
        && "vendored-libcurl" `T.isInfixOf` rewritten
    )
  assertTrue "src_test survives" ("cargo_src_test" `T.isInfixOf` rewritten)
  assertTrue "man install survives" ("ronn -r man/*.md" `T.isInfixOf` rewritten)
  assertTrue "CRATES emptied" ("CRATES=\"\"" `T.isInfixOf` rewritten)
  assertTrue "old crate list dropped" (not ("oldcrate@1.0.0" `T.isInfixOf` rewritten))
  let (generated, _after) = T.breakOn "SLOT=\"0\"" rewritten
  assertTrue "generated license block changed" ("Unicode-3.0" `T.isInfixOf` generated)
  assertTrue "old generated license dropped" (not ("ZLIB" `T.isInfixOf` generated))
  assertTrue "primary license stays" ("LICENSE=\"MIT\"" `T.isInfixOf` rewritten)
  assertTrue "RUST_MIN_VER updated" ("RUST_MIN_VER=\"1.88.0\"" `T.isInfixOf` rewritten)
  assertTrue "old floor dropped" (not ("RUST_MIN_VER=\"1.86.0\"" `T.isInfixOf` rewritten))
  assertTrue
    "KEYWORDS updated"
    ( "KEYWORDS=\"~amd64 ~arm ~arm64 ~loong ~mips ~ppc ~ppc64 ~riscv ~s390 ~sparc ~x86\""
        `T.isInfixOf` rewritten
    )
  assertTrue
    "assets SRC_URI parameterized to the new PV"
    ( "cargo-update-${PV}/cargo-update-${PV}-crates.tar.xz" `T.isInfixOf` rewritten
        && not ("cargo-update-22.1.0" `T.isInfixOf` rewritten)
    )

-- | A 0.18.0-shaped cargo-outdated donor rewritten the way Cargo apply does
-- for PV 0.19.0. The six system-* flags, the four-rule REQUIRED_USE, the
-- system-versus-bundled configure, and the crates.io primary source stay.
testCargoOutdatedDonorPreservation :: IO ()
testCargoOutdatedDonorPreservation = do
  let oldGen =
        T.unlines
          [ "# Dependent crate licenses",
            "LICENSE+=\"",
            "\tMIT",
            "\tZLIB",
            "\""
          ]
      newGen =
        T.unlines
          [ "# Dependent crate licenses",
            "LICENSE+=\"",
            "\tApache-2.0",
            "\tUnicode-3.0",
            "\""
          ]
      requiredUse =
        [ "REQUIRED_USE=\"",
          "\t!system-openssl? ( !system-libcurl !system-libgit2 !system-libssh2 )",
          "\t!system-libcurl? ( !system-openssl )",
          "\tsystem-libgit2? ( system-libssh2 )",
          "\t!system-zlib? ( !system-libcurl )",
          "\""
        ]
      iuse =
        "IUSE=\"+system-openssl +system-libcurl +system-libgit2 +system-libssh2 +system-zlib +system-sqlite +libsecret test\""
      donor =
        T.unlines
          ( [ "EAPI=8",
              "",
              "RUST_MIN_VER=\"1.84.0\"",
              "",
              "CRATES=\"",
              "\toldcrate@1.0.0",
              "\"",
              "",
              "inherit cargo",
              "",
              "DESCRIPTION=\"A cargo subcommand for displaying when Rust dependencies are out of date\"",
              "HOMEPAGE=\"https://github.com/kbknapp/cargo-outdated\"",
              "SRC_URI=\"https://crates.io/api/v1/crates/cargo-outdated/${PV}/download -> cargo-outdated-${PV}.crate\"",
              "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/cargo-outdated-0.18.0/cargo-outdated-0.18.0-crates.tar.xz\"",
              "",
              "LICENSE=\"MIT\"",
              oldGen,
              "SLOT=\"0\"",
              "KEYWORDS=\"~amd64\"",
              iuse
            ]
              <> requiredUse
              <> [ "RESTRICT=\"!test? ( test )\"",
                   "",
                   "BDEPEND=\"",
                   "\tvirtual/pkgconfig",
                   "\t!system-openssl? ( dev-lang/perl )",
                   "\"",
                   "",
                   "QA_FLAGS_IGNORED=\"usr/bin/cargo-outdated\"",
                   "",
                   "src_configure() {",
                   "\tlocal myfeatures=(",
                   "\t\t$(usev !system-openssl vendored-openssl)",
                   "\t\t$(usev !system-libcurl cargo/all-static)",
                   "\t\t$(usev !system-libgit2 cargo/vendored-libgit2)",
                   "\t)",
                   "\tuse system-zlib || export LIBZ_SYS_STATIC=1",
                   "\tuse system-openssl && export OPENSSL_NO_VENDOR=1",
                   "\tuse system-libgit2 && export LIBGIT2_NO_VENDOR=1",
                   "\tcargo_src_configure",
                   "}",
                   "",
                   "src_test() {",
                   "\tcargo_src_test",
                   "}"
                 ]
          )
      simulated = T.replace oldGen newGen donor
      keywords =
        [ "~amd64",
          "~arm",
          "~arm64",
          "~loong",
          "~mips",
          "~ppc",
          "~ppc64",
          "~riscv",
          "~s390",
          "~sparc",
          "~x86"
        ]
      rewritten0 =
        setKeywords
          keywords
          ( ensureCargoAssetsSrcUriFor
              CargoCratesIo
              "cargo-outdated"
              (ensureEmptyCrates simulated)
          )
  rewritten <- assertRight "rust min" (ensureRustMinVer "1.88" rewritten0)
  assertTrue "IUSE survives" (iuse `T.isInfixOf` rewritten)
  assertTrue
    "REQUIRED_USE survives across its lines"
    (T.unlines requiredUse `T.isInfixOf` rewritten)
  assertTrue
    "QA_FLAGS_IGNORED survives"
    ("QA_FLAGS_IGNORED=\"usr/bin/cargo-outdated\"" `T.isInfixOf` rewritten)
  assertTrue
    "primary source stays the crates.io download"
    ( "https://crates.io/api/v1/crates/cargo-outdated/${PV}/download -> cargo-outdated-${PV}.crate"
        `T.isInfixOf` rewritten
    )
  assertTrue "RESTRICT survives" ("RESTRICT=\"!test? ( test )\"" `T.isInfixOf` rewritten)
  assertTrue
    "system-versus-bundled configure survives"
    ( "cargo/all-static" `T.isInfixOf` rewritten
        && "vendored-openssl" `T.isInfixOf` rewritten
        && "cargo/vendored-libgit2" `T.isInfixOf` rewritten
        && "LIBZ_SYS_STATIC=1" `T.isInfixOf` rewritten
    )
  assertTrue "src_test survives" ("cargo_src_test" `T.isInfixOf` rewritten)
  assertTrue "CRATES emptied" ("CRATES=\"\"" `T.isInfixOf` rewritten)
  assertTrue "old crate list dropped" (not ("oldcrate@1.0.0" `T.isInfixOf` rewritten))
  let (generated, _after) = T.breakOn "SLOT=\"0\"" rewritten
  assertTrue "generated license block changed" ("Unicode-3.0" `T.isInfixOf` generated)
  assertTrue "old generated license dropped" (not ("ZLIB" `T.isInfixOf` generated))
  assertTrue "RUST_MIN_VER updated" ("RUST_MIN_VER=\"1.88.0\"" `T.isInfixOf` rewritten)
  assertTrue
    "KEYWORDS updated"
    ( "KEYWORDS=\"~amd64 ~arm ~arm64 ~loong ~mips ~ppc ~ppc64 ~riscv ~s390 ~sparc ~x86\""
        `T.isInfixOf` rewritten
    )
  assertTrue
    "assets SRC_URI parameterized to the new PV"
    ( "cargo-outdated-${PV}/cargo-outdated-${PV}-crates.tar.xz" `T.isInfixOf` rewritten
        && not ("cargo-outdated-0.18.0" `T.isInfixOf` rewritten)
    )

-- | A 0.20.0-shaped sccache donor rewritten the way Cargo apply does for PV
-- 0.20.1. The backend and distributed USE contract, the program, shim, and
-- service installs, the commented skip list, and the crates.io primary source
-- stay; KEYWORDS stays inside the four-arch allowlist.
testSccacheDonorPreservation :: IO ()
testSccacheDonorPreservation = do
  let oldGen =
        T.unlines
          [ "# Dependent crate licenses",
            "LICENSE+=\"",
            "\tMIT",
            "\tZLIB",
            "\""
          ]
      newGen =
        T.unlines
          [ "# Dependent crate licenses",
            "LICENSE+=\"",
            "\tApache-2.0",
            "\tUnicode-3.0",
            "\""
          ]
      iuse =
        "IUSE=\"+system-zstd symlink dist-client dist-server redis memcached s3 gcs azure gha webdav oss cos test\""
      donor =
        T.unlines
          [ "EAPI=8",
            "",
            "RUST_MIN_VER=\"1.91.0\"",
            "",
            "CRATES=\"",
            "\toldcrate@1.0.0",
            "\"",
            "",
            "inherit cargo systemd",
            "",
            "DESCRIPTION=\"Compiler cache that wraps C, C++, and Rust compilers\"",
            "HOMEPAGE=\"https://github.com/mozilla/sccache\"",
            "SRC_URI=\"https://crates.io/api/v1/crates/sccache/${PV}/download -> sccache-${PV}.crate\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/sccache-0.20.0/sccache-0.20.0-crates.tar.xz\"",
            "",
            "LICENSE=\"Apache-2.0\"",
            oldGen,
            "SLOT=\"0\"",
            "KEYWORDS=\"~amd64 ~arm64 ~loong ~ppc64\"",
            iuse,
            "RESTRICT=\"!test? ( test )\"",
            "",
            "DEPEND=\"",
            "\tsystem-zstd? ( app-arch/zstd:= )",
            "\tdist-server? ( dev-libs/openssl:= )",
            "\"",
            "RDEPEND=\"",
            "\t${DEPEND}",
            "\tdist-server? ( sys-apps/bubblewrap )",
            "\"",
            "",
            "QA_FLAGS_IGNORED=\"/usr/bin/sccache /usr/bin/sccache-dist\"",
            "",
            "src_configure() {",
            "\tlocal myfeatures=(",
            "\t\t$(usev dist-client)",
            "\t\t$(usev dist-server)",
            "\t\t$(usev redis)",
            "\t)",
            "\tuse system-zstd && export ZSTD_SYS_USE_PKG_CONFIG=1",
            "\tuse dist-server && export OPENSSL_NO_VENDOR=1",
            "\tcargo_src_configure --no-default-features",
            "}",
            "",
            "src_test() {",
            "\t# tests/test-crate is excluded from the published crate",
            "\tlocal CARGO_SKIP_TESTS=(",
            "\t\tcache_hit_rate",
            "\t\ttest_assembler_affects_cache",
            "\t)",
            "\tcargo_src_test",
            "}",
            "",
            "src_install() {",
            "\tdobin target/release/sccache",
            "\tif use symlink; then",
            "\t\tdosym ../../../bin/sccache /usr/lib/sccache/bin/gcc",
            "\tfi",
            "\tif use dist-server; then",
            "\t\tdobin target/release/sccache-dist",
            "\t\tnewinitd \"${FILESDIR}/sccache-scheduler.initd\" sccache-scheduler",
            "\t\tsystemd_dounit \"${FILESDIR}/sccache-scheduler.service\"",
            "\tfi",
            "}"
          ]
      simulated = T.replace oldGen newGen donor
      keywords = ["~amd64", "~arm64", "~loong", "~ppc64"]
      rewritten0 =
        setKeywords
          keywords
          ( ensureCargoAssetsSrcUriFor
              CargoCratesIo
              "sccache"
              (ensureEmptyCrates simulated)
          )
  rewritten <- assertRight "rust min" (ensureRustMinVer "1.91" rewritten0)
  assertTrue "IUSE survives" (iuse `T.isInfixOf` rewritten)
  assertTrue
    "every backend and distributed flag stays"
    ( all
        (`T.isInfixOf` rewritten)
        [ "redis",
          "memcached",
          "s3",
          "gcs",
          "azure",
          "gha",
          "webdav",
          "oss",
          "cos",
          "dist-client",
          "dist-server",
          "+system-zstd",
          "symlink",
          "test"
        ]
    )
  assertTrue
    "program install survives"
    ("dobin target/release/sccache\n" `T.isInfixOf` rewritten)
  assertTrue
    "server program install survives"
    ("dobin target/release/sccache-dist" `T.isInfixOf` rewritten)
  assertTrue
    "shim install survives"
    ("/usr/lib/sccache/bin/gcc" `T.isInfixOf` rewritten)
  assertTrue
    "service install survives"
    ( "newinitd \"${FILESDIR}/sccache-scheduler.initd\"" `T.isInfixOf` rewritten
        && "systemd_dounit \"${FILESDIR}/sccache-scheduler.service\"" `T.isInfixOf` rewritten
    )
  assertTrue
    "skip list survives"
    ( "CARGO_SKIP_TESTS=(" `T.isInfixOf` rewritten
        && "cache_hit_rate" `T.isInfixOf` rewritten
        && "test_assembler_affects_cache" `T.isInfixOf` rewritten
        && "tests/test-crate is excluded" `T.isInfixOf` rewritten
    )
  assertTrue "RESTRICT survives" ("RESTRICT=\"!test? ( test )\"" `T.isInfixOf` rewritten)
  assertTrue
    "QA_FLAGS_IGNORED survives"
    ( "QA_FLAGS_IGNORED=\"/usr/bin/sccache /usr/bin/sccache-dist\""
        `T.isInfixOf` rewritten
    )
  assertTrue
    "primary source stays the crates.io download"
    ( "https://crates.io/api/v1/crates/sccache/${PV}/download -> sccache-${PV}.crate"
        `T.isInfixOf` rewritten
    )
  assertTrue
    "zstd and openssl selection survives"
    ( "ZSTD_SYS_USE_PKG_CONFIG=1" `T.isInfixOf` rewritten
        && "OPENSSL_NO_VENDOR=1" `T.isInfixOf` rewritten
        && "system-zstd? ( app-arch/zstd:= )" `T.isInfixOf` rewritten
    )
  assertTrue "CRATES emptied" ("CRATES=\"\"" `T.isInfixOf` rewritten)
  assertTrue "old crate list dropped" (not ("oldcrate@1.0.0" `T.isInfixOf` rewritten))
  let (generated, _after) = T.breakOn "SLOT=\"0\"" rewritten
  assertTrue "generated license block changed" ("Unicode-3.0" `T.isInfixOf` generated)
  assertTrue "old generated license dropped" (not ("ZLIB" `T.isInfixOf` generated))
  assertTrue "primary license stays" ("LICENSE=\"Apache-2.0\"" `T.isInfixOf` rewritten)
  assertTrue "RUST_MIN_VER kept" ("RUST_MIN_VER=\"1.91.0\"" `T.isInfixOf` rewritten)
  assertTrue
    "KEYWORDS stay inside the allowlist"
    ("KEYWORDS=\"~amd64 ~arm64 ~loong ~ppc64\"" `T.isInfixOf` rewritten)
  assertTrue
    "assets SRC_URI parameterized to the new PV"
    ( "sccache-${PV}/sccache-${PV}-crates.tar.xz" `T.isInfixOf` rewritten
        && not ("sccache-0.20.0" `T.isInfixOf` rewritten)
    )

testOriginAssetsSrcUri :: IO ()
testOriginAssetsSrcUri = do
  let host =
        AssetsHost
          { ahOwner = "alice",
            ahRepo = "overlay-assets"
          }
      frozenGo =
        "SRC_URI+=\" https://github.com/alice/overlay-assets/releases/download/dolt-2.1.6/dolt-2.1.6-vendor.tar.xz\"\n"
      jemalloc =
        "SRC_URI+=\" jemalloc? ( https://github.com/jemalloc/jemalloc/releases/download/5.3.0/jemalloc-5.3.0.tar.bz2 )\""
      body = frozenGo <> jemalloc
      fixed = parameterizeAssetsSrcUriFor host "dolt" body
  assertEq
    "frozen not parameterized for origin repo"
    False
    (assetsSrcUriParameterizedFor host "dolt" frozenGo)
  assertTrue
    "origin vendor URL"
    ("github.com/alice/overlay-assets/releases/download/dolt-${PV}/dolt-${PV}-vendor.tar.xz" `T.isInfixOf` fixed)
  assertTrue "jemalloc untouched" (jemalloc `T.isInfixOf` fixed)
  let crates = cargoCratesSrcUriLineFor host "hk"
  assertTrue
    "crates origin"
    ("github.com/alice/overlay-assets/releases/download/hk-${PV}/hk-${PV}-crates.tar.xz" `T.isInfixOf` crates)
  let rusty =
        "SRC_URI+=\" https://github.com/alice/overlay-assets/releases/download/rusty-v8-${RUSTY_V8_VER}/rusty-v8-${RUSTY_V8_VER}-with-submodules.tar.xz\"\n"
      cratesOk =
        "SRC_URI+=\" https://github.com/alice/overlay-assets/releases/download/hk-${PV}/hk-${PV}-crates.tar.xz\"\n"
      frozenPn =
        "SRC_URI+=\" https://github.com/alice/overlay-assets/releases/download/hk-1.2.3/hk-1.2.3-crates.tar.xz\"\n"
  assertTrue
    "pin-keyed rusty-v8 is parameterized"
    (assetsSrcUriParameterizedFor host "hk" (cratesOk <> rusty))
  assertEq
    "frozen package-owned still needs work"
    False
    (assetsSrcUriParameterizedFor host "hk" frozenPn)
  assertTrue
    "default crates line still uses mndz-overlay-assets"
    ("mndz-overlay-assets" `T.isInfixOf` cargoCratesSrcUriLine "hk")
  let defaultFrozen =
        "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/dolt-2.1.6/dolt-2.1.6-vendor.tar.xz\"\n"
  assertEq
    "default atom check sees frozen package-owned URL"
    True
    (ebuildNeedsContentFixAtom "dolt" ["~amd64"] defaultFrozen Nothing)

-- | A 0.1.1-shaped photocraft donor rewritten the way Cargo apply does:
-- pycargoebuild replaces the marked crate-license block, then the manager
-- empties CRATES, parameterizes the assets SRC_URI, and rewrites KEYWORDS
-- and RUST_MIN_VER. Phases and the extra LICENSE+= stay.
testPhotocraftDonorPreservation :: IO ()
testPhotocraftDonorPreservation = do
  let oldGen =
        T.unlines
          [ "# Dependent crate licenses",
            "LICENSE+=\"",
            "\tMIT",
            "\tZLIB",
            "\""
          ]
      newGen =
        T.unlines
          [ "# Dependent crate licenses",
            "LICENSE+=\"",
            "\tApache-2.0",
            "\tUnicode-3.0",
            "\""
          ]
      donor =
        T.unlines
          [ "EAPI=8",
            "",
            "RUST_MIN_VER=\"1.90.0\"",
            "",
            "CRATES=\"",
            "\toldcrate@1.0.0",
            "\"",
            "",
            "inherit cargo",
            "",
            "DESCRIPTION=\"Photocraft\"",
            "HOMEPAGE=\"https://github.com/storytold/photocraft\"",
            "SRC_URI=\"https://github.com/storytold/photocraft/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/photocraft-0.1.1/photocraft-0.1.1-crates.tar.xz\"",
            "",
            "LICENSE=\"MIT OR Apache-2.0\"",
            oldGen,
            "LICENSE+=\"OFL-1.1 ISC CC0-1.0 SCOWL\"",
            "SLOT=\"0\"",
            "KEYWORDS=\"-* ~amd64 ~x86 ~arm ~arm64 ~ppc64 ~loong ~riscv ~sparc ~s390\"",
            "IUSE=\"+gui +cli +portal +X +wayland test\"",
            "REQUIRED_USE=\"|| ( gui cli ) gui? ( || ( X wayland ) )\"",
            "RESTRICT=\"!test? ( test )\"",
            "",
            "src_test() {",
            "\tcargo_src_test --workspace --exclude photocraft-web --exclude xtask",
            "}",
            "",
            "src_install() {",
            "\tdomenu packaging/linux/ai.storyteller.photocraft.desktop",
            "}"
          ]
      simulated = T.replace oldGen newGen donor
      rewritten0 = setKeywords ["-*", "~amd64"] (ensureCargoAssetsSrcUri "photocraft" (ensureEmptyCrates simulated))
  rewritten <- assertRight "rust min" (ensureRustMinVer "1.91" rewritten0)
  assertTrue "IUSE survives" ("IUSE=\"+gui +cli +portal +X +wayland test\"" `T.isInfixOf` rewritten)
  assertTrue
    "REQUIRED_USE survives"
    ("REQUIRED_USE=\"|| ( gui cli ) gui? ( || ( X wayland ) )\"" `T.isInfixOf` rewritten)
  assertTrue "workspace excludes survive" ("--exclude photocraft-web --exclude xtask" `T.isInfixOf` rewritten)
  assertTrue
    "desktop install survives"
    ("domenu packaging/linux/ai.storyteller.photocraft.desktop" `T.isInfixOf` rewritten)
  assertTrue
    "extra license line survives"
    ("LICENSE+=\"OFL-1.1 ISC CC0-1.0 SCOWL\"" `T.isInfixOf` rewritten)
  let (generated, after) = T.breakOn "LICENSE+=\"OFL-1.1" rewritten
  assertTrue "generated block changed" ("Unicode-3.0" `T.isInfixOf` generated)
  assertTrue "old generated license dropped" (not ("ZLIB" `T.isInfixOf` generated))
  assertTrue "SCOWL stays outside the generated block" (not ("SCOWL" `T.isInfixOf` generated))
  assertTrue "SCOWL remains after the generated block" ("SCOWL" `T.isInfixOf` after)
  assertTrue "CRATES emptied" ("CRATES=\"\"" `T.isInfixOf` rewritten)
  assertTrue "old crate list dropped" (not ("oldcrate@1.0.0" `T.isInfixOf` rewritten))
  assertTrue "RUST_MIN_VER updated" ("RUST_MIN_VER=\"1.91.0\"" `T.isInfixOf` rewritten)
  assertTrue "old floor dropped" (not ("RUST_MIN_VER=\"1.90.0\"" `T.isInfixOf` rewritten))
  assertTrue "KEYWORDS updated" ("KEYWORDS=\"-* ~amd64\"" `T.isInfixOf` rewritten)
  assertTrue
    "assets SRC_URI parameterized"
    ( "photocraft-${PV}/photocraft-${PV}-crates.tar.xz" `T.isInfixOf` rewritten
        && not ("photocraft-0.1.1" `T.isInfixOf` rewritten)
    )

-- | A craft-app donor that carries every per-app flag the Cargo rewrite must
-- keep, rewritten the same way apply does.
testCraftAppDonorPreservation :: IO ()
testCraftAppDonorPreservation = do
  let oldGen =
        T.unlines
          [ "# Dependent crate licenses",
            "LICENSE+=\"",
            "\tMIT",
            "\tZLIB",
            "\""
          ]
      newGen =
        T.unlines
          [ "# Dependent crate licenses",
            "LICENSE+=\"",
            "\tApache-2.0",
            "\tUnicode-3.0",
            "\""
          ]
      donor =
        T.unlines
          [ "EAPI=8",
            "",
            "RUST_MIN_VER=\"1.90.0\"",
            "",
            "CRATES=\"",
            "\toldcrate@1.0.0",
            "\"",
            "",
            "inherit cargo",
            "",
            "DESCRIPTION=\"Craft app\"",
            "HOMEPAGE=\"https://github.com/storytold/gridcraft\"",
            "SRC_URI=\"https://github.com/storytold/gridcraft/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/gridcraft-0.1.0/gridcraft-0.1.0-crates.tar.xz\"",
            "",
            "LICENSE=\"|| ( MIT Apache-2.0 )\"",
            oldGen,
            "LICENSE+=\"OFL-1.1 CC0-1.0\"",
            "SLOT=\"0\"",
            "KEYWORDS=\"-* ~amd64 ~x86 ~arm ~arm64 ~ppc64 ~loong ~riscv ~sparc ~s390\"",
            "IUSE=\"+gui +cli +portal +X +wayland test +heif rawnind-model cups whisper\"",
            "REQUIRED_USE=\"|| ( gui cli ) gui? ( || ( X wayland ) )\"",
            "RESTRICT=\"!test? ( test )\"",
            "",
            "src_compile() {",
            "\texport CRAFT_FONTS_DIR=/usr/share/craft-fonts",
            "}",
            "",
            "src_test() {",
            "\tcargo_src_test --workspace --exclude gridcraft-web --exclude xtask",
            "}",
            "",
            "src_install() {",
            "\tdomenu packaging/linux/ai.storyteller.gridcraft.desktop",
            "}"
          ]
      simulated = T.replace oldGen newGen donor
      rewritten0 = setKeywords ["-*", "~amd64"] (ensureCargoAssetsSrcUri "gridcraft" (ensureEmptyCrates simulated))
  rewritten <- assertRight "rust min" (ensureRustMinVer "1.95" rewritten0)
  assertTrue
    "IUSE survives"
    ( "IUSE=\"+gui +cli +portal +X +wayland test +heif rawnind-model cups whisper\""
        `T.isInfixOf` rewritten
    )
  assertTrue "heif default survives" ("+heif" `T.isInfixOf` rewritten)
  assertTrue "rawnind-model survives" ("rawnind-model" `T.isInfixOf` rewritten)
  assertTrue "cups survives" ("cups" `T.isInfixOf` rewritten)
  assertTrue "whisper survives" ("whisper" `T.isInfixOf` rewritten)
  assertTrue
    "REQUIRED_USE survives"
    ("REQUIRED_USE=\"|| ( gui cli ) gui? ( || ( X wayland ) )\"" `T.isInfixOf` rewritten)
  assertTrue
    "workspace excludes survive"
    ("--exclude gridcraft-web --exclude xtask" `T.isInfixOf` rewritten)
  assertTrue
    "desktop install survives"
    ("domenu packaging/linux/ai.storyteller.gridcraft.desktop" `T.isInfixOf` rewritten)
  assertTrue
    "font dir export survives"
    ("export CRAFT_FONTS_DIR=/usr/share/craft-fonts" `T.isInfixOf` rewritten)
  assertTrue
    "extra license line survives"
    ("LICENSE+=\"OFL-1.1 CC0-1.0\"" `T.isInfixOf` rewritten)
  let (generated, after) = T.breakOn "LICENSE+=\"OFL-1.1 CC0-1.0\"" rewritten
  assertTrue "generated block changed" ("Unicode-3.0" `T.isInfixOf` generated)
  assertTrue "old generated license dropped" (not ("ZLIB" `T.isInfixOf` generated))
  assertTrue "donor license stays outside the generated block" (not ("CC0-1.0" `T.isInfixOf` generated))
  assertTrue "donor license remains after the generated block" ("CC0-1.0" `T.isInfixOf` after)
  assertTrue "CRATES emptied" ("CRATES=\"\"" `T.isInfixOf` rewritten)
  assertTrue "old crate list dropped" (not ("oldcrate@1.0.0" `T.isInfixOf` rewritten))
  assertTrue "RUST_MIN_VER updated" ("RUST_MIN_VER=\"1.95.0\"" `T.isInfixOf` rewritten)
  assertTrue "old floor dropped" (not ("RUST_MIN_VER=\"1.90.0\"" `T.isInfixOf` rewritten))
  assertTrue "KEYWORDS updated" ("KEYWORDS=\"-* ~amd64\"" `T.isInfixOf` rewritten)
  assertTrue
    "assets SRC_URI parameterized"
    ( "gridcraft-${PV}/gridcraft-${PV}-crates.tar.xz" `T.isInfixOf` rewritten
        && not ("gridcraft-0.1.0" `T.isInfixOf` rewritten)
    )

gitCratesDecl :: T.Text
gitCratesDecl =
  T.unlines
    [ "declare -A GIT_CRATES=(",
      "\t[krilla]='https://github.com/storytold/craft-libs;abc;craft-libs-%commit%/vendor/krilla'",
      ")"
    ]

testGitSourcesHookMissingPhase :: IO ()
testGitSourcesHookMissingPhase = do
  let body =
        T.unlines
          [ "EAPI=8",
            "CRATES=\"\"",
            gitCratesDecl,
            "inherit cargo desktop xdg",
            "src_compile() {",
            "\tcargo_src_compile",
            "}"
          ]
  rewritten <- assertRight "missing phase" (ensureStorytoldGitSourcesHook "deckcraft" body)
  assertTrue
    "inherit gains mndz-cargo after cargo"
    ("inherit cargo mndz-cargo desktop xdg" `T.isInfixOf` rewritten)
  let lns = T.lines rewritten
      prepare = dropWhile (not . isPrepare) lns
  case prepare of
    def : defaultLine : hook : close : _ -> do
      assertEq "phase header" "src_prepare() {" def
      assertEq "default first" "\tdefault" defaultLine
      assertEq "hook after default" "\tmndz-cargo_git_sources" hook
      assertEq "phase closes" "}" close
    other -> do
      hPutStrLn stderr ("src_prepare shape: " <> show other)
      exitFailure
  assertTrue "no old hook" (not ("mndz-cargo_rewrite_patch_git_pins" `T.isInfixOf` rewritten))
  again <- assertRight "idempotent" (ensureStorytoldGitSourcesHook "deckcraft" rewritten)
  assertEq "second pass unchanged" rewritten again
  where
    isPrepare ln = "src_prepare()" `T.isPrefixOf` T.filter (not . isSpace) ln

testGitSourcesHookExistingPhase :: IO ()
testGitSourcesHookExistingPhase = do
  let body =
        T.unlines
          [ "inherit cargo desktop xdg",
            gitCratesDecl,
            "src_prepare() {",
            "\tdefault",
            "",
            "\t# keep the libz edit",
            "\tsed -i 's/libz/libz64/' \"${S}/crates/vst3-host/src/lib.rs\" || die",
            "}"
          ]
  rewritten <- assertRight "existing phase" (ensureStorytoldGitSourcesHook "soundcraft" body)
  let lns = T.lines rewritten
  assertTrue
    "inherit gains mndz-cargo after cargo"
    ("inherit cargo mndz-cargo desktop xdg" `T.isInfixOf` rewritten)
  let edit = "\tsed -i 's/libz/libz64/' \"${S}/crates/vst3-host/src/lib.rs\" || die"
  assertTrue "libz edit survives" (edit `elem` lns)
  assertTrue "comment survives" ("\t# keep the libz edit" `elem` lns)
  let defaultAt = idx "\tdefault" lns
      hookAt = idx "\tmndz-cargo_git_sources" lns
      editAt = idx edit lns
  assertEq "hook is the line after default" (defaultAt + 1) hookAt
  assertTrue "hook precedes the edit" (hookAt < editAt)
  where
    idx :: T.Text -> [T.Text] -> Int
    idx needle lns = fromMaybe (-1) (elemIndex needle lns)

testGitSourcesHookReplacesOldHook :: IO ()
testGitSourcesHookReplacesOldHook = do
  let body =
        T.unlines
          [ "inherit cargo mndz-cargo desktop xdg",
            gitCratesDecl,
            "src_prepare() {",
            "\tdefault",
            "\tmndz-cargo_rewrite_patch_git_pins",
            "\tsed -i 's/libz/libz64/' \"${S}/src/lib.rs\" || die",
            "}"
          ]
      expected =
        T.unlines
          [ "inherit cargo mndz-cargo desktop xdg",
            gitCratesDecl,
            "src_prepare() {",
            "\tdefault",
            "\tmndz-cargo_git_sources",
            "\tsed -i 's/libz/libz64/' \"${S}/src/lib.rs\" || die",
            "}"
          ]
  rewritten <- assertRight "old hook" (ensureStorytoldGitSourcesHook "soundcraft" body)
  assertEq "old call becomes the git-sources call" expected rewritten
  -- An old call placed later in the phase is removed too.
  let late =
        T.unlines
          [ "inherit cargo mndz-cargo desktop xdg",
            "src_prepare() {",
            "\tdefault",
            "\tsed -i 's/libz/libz64/' \"${S}/src/lib.rs\" || die",
            "\tmndz-cargo_rewrite_patch_git_pins",
            "}"
          ]
  lateRewritten <- assertRight "late old hook" (ensureStorytoldGitSourcesHook "soundcraft" late)
  assertEq
    "late old call removed, new call after default"
    ( T.unlines
        [ "inherit cargo mndz-cargo desktop xdg",
          "src_prepare() {",
          "\tdefault",
          "\tmndz-cargo_git_sources",
          "\tsed -i 's/libz/libz64/' \"${S}/src/lib.rs\" || die",
          "}"
        ]
    )
    lateRewritten

testGitSourcesHookAlreadyCorrect :: IO ()
testGitSourcesHookAlreadyCorrect = do
  let body =
        T.unlines
          [ "inherit cargo mndz-cargo desktop xdg",
            "src_prepare() {",
            "\tdefault",
            "\tmndz-cargo_git_sources",
            "\tsed -i 's/libz/libz64/' \"${S}/src/lib.rs\" || die",
            "}"
          ]
  rewritten <- assertRight "already correct" (ensureStorytoldGitSourcesHook "soundcraft" body)
  assertEq "unchanged" body rewritten

testGitSourcesHookNoGitCrates :: IO ()
testGitSourcesHookNoGitCrates = do
  let body =
        T.unlines
          [ "CRATES=\"\"",
            "inherit cargo desktop xdg",
            "src_compile() {",
            "\tcargo_src_compile",
            "}"
          ]
  rewritten <- assertRight "no git crates" (ensureStorytoldGitSourcesHook "wordcraft" body)
  assertEq "unchanged" body rewritten
  assertTrue "no mndz-cargo inherit" (not ("mndz-cargo" `T.isInfixOf` rewritten))

testGitSourcesHookCodex :: IO ()
testGitSourcesHookCodex = do
  let body =
        T.unlines
          [ "CRATES=\"\"",
            gitCratesDecl,
            "inherit cargo",
            "src_compile() {",
            "\tcargo_src_compile",
            "}"
          ]
  forM_ ["codex", "cargo-llvm-cov"] $ \pn -> do
    rewritten <- assertRight (T.unpack pn) (ensureStorytoldGitSourcesHook pn body)
    assertEq (T.unpack pn <> " unchanged") body rewritten
    assertTrue (T.unpack pn <> " does not inherit mndz-cargo") (not ("mndz-cargo" `T.isInfixOf` rewritten))

testGitSourcesHookMissingDefault :: IO ()
testGitSourcesHookMissingDefault = do
  let body =
        T.unlines
          [ "inherit cargo desktop xdg",
            gitCratesDecl,
            "src_prepare() {",
            "\tsed -i 's/a/b/' \"${S}/src/lib.rs\" || die",
            "}"
          ]
  msg <- assertLeft "missing default" (ensureStorytoldGitSourcesHook "deckcraft" body)
  assertEq
    "names the missing default"
    "cannot insert the git-sources hook: src_prepare has no default call"
    msg
  assertTrue "error is not a rewritten ebuild" (not ("mndz-cargo" `T.isInfixOf` msg))
  assertTrue "sed line is not the error body" (not ("sed -i" `T.isInfixOf` msg))

testStorytoldCraftAppPackageSet :: IO ()
testStorytoldCraftAppPackageSet = do
  let fromPolicies =
        Set.fromList
          [ pn
          | (key, policy) <- Map.toList hardcodedPolicies,
            GitHub {ghOwner = "storytold"} <- [policySource policy],
            DepsAndAssets Cargo {cargoSource = CargoGitTag} <- [policyTechnique policy],
            Just (_, pn) <- [splitPackageKey key]
          ]
  assertEq "set matches storytold Cargo GitTag policies" fromPolicies storytoldCraftAppNames
  assertEq "craft-fonts absent" False (Set.member "craft-fonts" storytoldCraftAppNames)
  assertEq "codex absent" False (Set.member "codex" storytoldCraftAppNames)
  assertEq "cargo-llvm-cov absent" False (Set.member "cargo-llvm-cov" storytoldCraftAppNames)

-- | cargo-git-vendor "Craft ebuilds carry no GIT_CRATES": the cadcraft
-- donor, with GIT_CRATES and the fetch line, rewritten into a newer PV.
testCraftEbuildsCarryNoGitCrates :: IO ()
testCraftEbuildsCarryNoGitCrates = do
  let donor =
        T.unlines
          [ "CRATES=\"\"",
            "",
            "declare -A GIT_CRATES=(",
            "\t[craft-ui]='https://github.com/storytold/craft-libs;92d392cff132eaf53e13afff77f38b5c11b73aa0;craft-libs-%commit%/crates/ui'",
            "\t[winit]='https://github.com/storytold/winit;a517b3846ee8457d84ee4975110bfda6797c44dc;winit-%commit%'",
            ")",
            "",
            "inherit cargo mndz-cargo desktop xdg",
            "",
            "SRC_URI=\"https://github.com/storytold/cadcraft/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/cadcraft-${PV}/cadcraft-${PV}-crates.tar.xz\"",
            "SRC_URI+=\" ${CARGO_CRATE_URIS}\"",
            "",
            "LICENSE=\"|| ( MIT Apache-2.0 )\"",
            "# Dependent crate licenses",
            "LICENSE+=\" Apache-2.0 MIT\"",
            "",
            "src_prepare() {",
            "\tdefault",
            "\tmndz-cargo_rewrite_patch_git_pins",
            "}"
          ]
  hooked <- assertRight "hook" (ensureStorytoldGitSourcesHook "cadcraft" donor)
  let rewritten = ensureCargoAssetsSrcUri "cadcraft" hooked
  assertTrue "no GIT_CRATES" (not ("GIT_CRATES" `T.isInfixOf` rewritten))
  assertTrue "no CARGO_CRATE_URIS" (not ("CARGO_CRATE_URIS" `T.isInfixOf` rewritten))
  assertTrue "license block kept" ("LICENSE+=\" Apache-2.0 MIT\"" `T.isInfixOf` rewritten)
  assertTrue "git-sources hook" ("\tmndz-cargo_git_sources" `T.isInfixOf` rewritten)
  assertTrue "no old hook" (not ("mndz-cargo_rewrite_patch_git_pins" `T.isInfixOf` rewritten))
  assertEq
    "SRC_URI is the tag archive plus the crates tarball"
    [ "SRC_URI=\"https://github.com/storytold/cadcraft/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
      "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/cadcraft-${PV}/cadcraft-${PV}-crates.tar.xz\""
    ]
    (filter ("SRC_URI" `T.isPrefixOf`) (T.lines rewritten))

-- | The committed cadcraft 0.20.1 and pdfcraft 0.21.1 ebuilds, rewritten in
-- the OverlayWrite order, change only the git block, the fetch line, and the
-- hook call. The donor body survives.
testCraftCommittedEbuildGolden :: IO ()
testCraftCommittedEbuildGolden =
  forM_ [("cadcraft", "0.20.1"), ("pdfcraft", "0.21.1")] $ \(pn, pv) -> do
    let dir = "test/fixtures/storytold-git-pins"
        stem = T.unpack (pn <> "-" <> pv)
        label = T.unpack pn <> ": "
    committed <- TIO.readFile (dir </> stem <> ".ebuild")
    expected <- TIO.readFile (dir </> stem <> ".vendored.ebuild")
    hooked <- assertRight (label <> "hook") (ensureStorytoldGitSourcesHook pn (ensureEmptyCrates committed))
    let rewritten = ensureCargoAssetsSrcUriFor CargoGitTag pn hooked
    assertEq (label <> "golden") expected rewritten
    forM_ ["src_compile", "src_test", "src_install"] $ \phase -> do
      let before = phaseLines phase committed
      assertTrue (label <> T.unpack phase <> " present") (not (null before))
      assertEq (label <> T.unpack phase <> " survives") before (phaseLines phase rewritten)
    assertEq
      (label <> "IUSE survives")
      (filter ("IUSE=" `T.isPrefixOf`) (T.lines committed))
      (filter ("IUSE=" `T.isPrefixOf`) (T.lines rewritten))
    assertEq
      (label <> "CRAFT_FONTS_DIR survives")
      (T.count "CRAFT_FONTS_DIR" committed)
      (T.count "CRAFT_FONTS_DIR" rewritten)
    again <- assertRight (label <> "hook again") (ensureStorytoldGitSourcesHook pn rewritten)
    assertEq (label <> "second pass unchanged") rewritten (ensureCargoAssetsSrcUriFor CargoGitTag pn again)
  where
    phaseLines phase body =
      case break ((phase <> "() {") ==) (T.lines body) of
        (_, []) -> []
        (_, start : rest) -> start : takeWhile (/= "}") rest

testGitCratesConflicts :: IO ()
testGitCratesConflicts = do
  let pkg = PackageKey "test/pkg"
      check = gitCratesConflict pkg "1.0"
      row = "crate;https://example.org/repo;abc;path"
      changedPath = row <> "2"
  assertEq "missing declaration" Nothing (check "EAPI=8")
  assertEq "identical associative rows" Nothing $
    check "declare -A GIT_CRATES=( [crate]='url;abc;path' [\"crate\"]=\"url;abc;path\" )"
  mapM_
    (assertTrue "distinct checkout values conflict" . (/= Nothing) . check)
    [ "declare -A GIT_CRATES=( [crate]='url1;abc;path' [crate]='url2;abc;path' )",
      "GIT_CRATES=\"" <> row <> " " <> changedPath <> "\"",
      T.unlines ["GIT_CRATES=\"", row, changedPath, "\""]
    ]
  let verify key pn pv blocked = do
        body <- TIO.readFile ("test/fixtures/storytold-git-pins" </> T.unpack (pn <> "-" <> pv <> ".ebuild"))
        let conflict = gitCratesConflict (PackageKey key) pv body
        assertEq "fixture decision" blocked (isJust conflict)
        pure body
  -- The literal check has no package exceptions; callers skip it for
  -- Storytold craft apps, whose rewrite writes no GIT_CRATES.
  _ <- verify "app-text/pdfcraft" "pdfcraft" "0.22.0" True
  _ <- verify "app-office/deckcraft" "deckcraft" "0.19.1" True
  _ <- verify "media-video/effectcraft" "effectcraft" "0.25.1" True
  _ <- verify "app-text/pdfcraft" "pdfcraft" "0.21.1" True
  pure ()

testUpstreamCommitLine :: IO ()
testUpstreamCommitLine = do
  let old = T.replicate 40 "a"
      new = T.replicate 40 "b"
      body line = T.unlines (["EAPI=8", "HOMEPAGE=\"x\""] <> line <> ["SRC_URI=\"", "\thttps://x/y", "\"", "SRC_URI+=\" https://x/z\""])
      commitLine c = ["# Upstream commit: " <> c]
  assertEq "inserted directly above SRC_URI" (body (commitLine new)) (setUpstreamCommit (Just new) (body []))
  assertEq "replaced" (body (commitLine new)) (setUpstreamCommit (Just new) (body (commitLine old)))
  assertEq "written twice, kept once" (body (commitLine new)) (setUpstreamCommit (Just new) (setUpstreamCommit (Just new) (body [])))
  assertEq
    "a misplaced record moves"
    (body (commitLine new))
    (setUpstreamCommit (Just new) (T.unlines (commitLine old) <> body (commitLine old)))
  assertEq "removed" (body []) (setUpstreamCommit Nothing (body (commitLine old)))
  assertEq "nothing to remove" (body []) (setUpstreamCommit Nothing (body []))
  assertEq "read" (Just old) (ebuildUpstreamCommit (body (commitLine old)))
  assertEq "absent" Nothing (ebuildUpstreamCommit (body []))
  assertEq "not a commit" Nothing (ebuildUpstreamCommit (body (commitLine "v1.2.0")))

testAssetsRev :: IO ()
testAssetsRev = do
  let withRev = setAssetsRev defaultAssetsHost
      asset pn kind = "https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/" <> pn <> "-${PV}/" <> pn <> "-${PV}-" <> kind <> ".tar.xz"
      revised pn kind = "https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/" <> pn <> "-${PV}${ASSETS_REV}/" <> pn <> "-${PV}${ASSETS_REV}-" <> kind <> ".tar.xz"
      source pn = "https://github.com/o/" <> pn <> "/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz"
      check label pn before after = do
        assertEq (label <> ": added") after (withRev pn (Just "-r1") before)
        assertEq (label <> ": added once") after (withRev pn (Just "-r1") after)
        assertEq (label <> ": read") (Right (Just "-r1")) (ebuildAssetsRev after)
        assertEq (label <> ": changed") (T.replace "\"-r1\"" "\"-r2\"" after) (withRev pn (Just "-r2") after)
        assertEq (label <> ": removed") before (withRev pn Nothing after)
        assertEq (label <> ": nothing to remove") before (withRev pn Nothing before)
        assertTrue (label <> ": adequate") (assetsSrcUriParameterized pn after)
        assertTrue (label <> ": adequate without one") (assetsSrcUriParameterized pn before)
  -- The ebuilds that name their tarball in src_unpack.
  forM_ ["node-gyp", "rulesync", "ralph-tui", "codex-acp", "openspec", "claude-agent-acp"] $ \pn ->
    check
      (T.unpack pn)
      pn
      (T.unlines ["EAPI=8", "SRC_URI=\"", "\t" <> source pn, "\t" <> asset pn "deps", "\"", "src_unpack() {", "\tdefault_src_unpack", "\tunpack ${P}-deps.tar.xz", "}"])
      (T.unlines ["EAPI=8", "ASSETS_REV=\"-r1\"", "SRC_URI=\"", "\t" <> source pn, "\t" <> revised pn "deps", "\"", "src_unpack() {", "\tdefault_src_unpack", "\tunpack ${P}${ASSETS_REV}-deps.tar.xz", "}"])
  check
    "opencode"
    "opencode"
    (T.unlines ["SRC_URI=\"", "\t" <> source "opencode", "\t" <> asset "opencode" "deps", "\"", "\tunpack ${P}.tar.gz", "\tunpack ${P}-deps.tar.xz"])
    (T.unlines ["ASSETS_REV=\"-r1\"", "SRC_URI=\"", "\t" <> source "opencode", "\t" <> revised "opencode" "deps", "\"", "\tunpack ${P}.tar.gz", "\tunpack ${P}${ASSETS_REV}-deps.tar.xz"])
  check
    "vendor"
    "crush"
    (T.unlines ["SRC_URI=\"" <> source "crush" <> "\"", "SRC_URI+=\" " <> asset "crush" "vendor" <> "\""])
    (T.unlines ["ASSETS_REV=\"-r1\"", "SRC_URI=\"" <> source "crush" <> "\"", "SRC_URI+=\" " <> revised "crush" "vendor" <> "\""])
  let rustyV8 = "\thttps://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/rusty-v8-${RUSTY_V8_VER}/rusty-v8-${RUSTY_V8_VER}-with-submodules.tar.xz"
      codexUrl rev = "\thttps://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/codex-${PV}" <> rev <> "/${PN}-${PV}" <> rev <> "-crates.tar.xz"
  check
    "crates, next to an asset of another version axis"
    "codex"
    (T.unlines ["SRC_URI=\"", codexUrl "", rustyV8, "\""])
    (T.unlines ["ASSETS_REV=\"-r1\"", "SRC_URI=\"", codexUrl "${ASSETS_REV}", rustyV8, "\""])
  let unused = T.unlines ["ASSETS_REV=\"-r1\"", "SRC_URI=\"" <> revised "foo" "deps" <> "\"", "\tunpack ${P}-deps.tar.xz"]
  assertTrue "a use without the revision needs a fix" (not (assetsSrcUriParameterized "foo" unused))
  assertTrue
    "a use without the variable needs a fix"
    (not (assetsSrcUriParameterized "foo" ("SRC_URI=\"" <> revised "foo" "deps" <> "\"\n")))
  assertEq "no variable" (Right Nothing) (ebuildAssetsRev "SRC_URI=\"\"\n")
  assertEq "unquoted" (Right (Just "-r12")) (ebuildAssetsRev "ASSETS_REV=-r12\n")
  forM_ ["_p1", "r1", "-r", "-r1a", ""] $ \value ->
    case ebuildAssetsRev ("ASSETS_REV=\"" <> value <> "\"\n") of
      Left err -> assertTrue ("names " <> T.unpack value) (("\"" <> value <> "\"") `T.isInfixOf` err)
      Right got -> fail ("accepted " <> show value <> " as " <> show got)

testTagArchive :: IO ()
testTagArchive = do
  let archive pn pv = ebuildTagArchive pn pv . T.unlines
      gh = "https://github.com/"
  assertEq
    "renamed download"
    (Just (TagArchive "v1.2.0" "foo-1.2.0.tar.gz"))
    (archive "foo" "1.2.0" ["SRC_URI=\"" <> gh <> "o/foo/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\""])
  assertEq
    "codex names the repository with PN"
    (Just (TagArchive "rust-v0.163.0" "codex-0.163.0.tar.gz"))
    ( archive
        "codex"
        "0.163.0"
        [ "SRC_URI=\"",
          "\t" <> gh <> "openai/${PN}/archive/refs/tags/rust-v${PV}.tar.gz",
          "\t\t-> ${P}.tar.gz",
          "\t" <> gh <> "o/assets/releases/download/codex-${PV}/${PN}-${PV}-crates.tar.xz",
          "\""
        ]
    )
  assertEq
    "literal tag, own file name"
    (Just (TagArchive "v2026.6.29.1" "v2026.6.29.1.tar.gz"))
    (archive "codex-as-mcp" "2026.6.29.1" ["SRC_URI=\"" <> gh <> "kky42/codex-as-mcp/archive/refs/tags/v2026.6.29.1.tar.gz\""])
  assertEq
    "later append"
    (Just (TagArchive "v1.0" "foo-1.0.tar.gz"))
    (archive "foo" "1.0" ["SRC_URI=\"\"", "SRC_URI+=\" " <> gh <> "o/foo/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\""])
  assertEq
    "crates.io and release downloads are not tag archives"
    Nothing
    ( archive
        "foo"
        "1.0"
        [ "SRC_URI=\"https://crates.io/api/v1/crates/${PN}/${PV}/download -> ${P}.crate\"",
          "SRC_URI+=\" " <> gh <> "o/foo/releases/download/v${PV}/foo.tar.gz\""
        ]
    )
  assertEq "comments are ignored" Nothing (archive "foo" "1.0" ["# " <> gh <> "o/foo/archive/refs/tags/v${PV}.tar.gz"])
