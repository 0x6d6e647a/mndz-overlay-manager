{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

module Test.Assets (environmentTests, tests) where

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
import Config.Loader (ConfigError (..), loadConfig, spliceGitHubToken)
import Config.TokenEnvelope
  ( decodeEnvelope,
    isMndz1Envelope,
    testEnvelopeParams,
    wrapTokenWith,
  )
import Config.Types (CheckCacheTtl (..), OverlayConfig (..), defaultCheckCacheTtl, defaultGentooTreeMaxAge, defaultMaterializeBaseCheckInterval, defaultSmokeCompileCacheMaxSize, defaultSmokeImageRefreshInterval, noCountSettings)
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (mapConcurrently, race)
import Control.Concurrent.MVar (MVar, newMVar)
import Control.Exception (SomeException, bracket_, throwIO, try)
import Control.Monad (forever, unless, void)
import Data.Aeson (eitherDecodeStrict')
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BSC
import Data.ByteString.Lazy.Char8 qualified as L8
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (nub, sort, sortBy)
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing)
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
import Network.HTTP.Client (method, path)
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
import Process.Priority (noPriorityRequest)
import System.Directory (createDirectoryIfMissing, doesFileExist, makeAbsolute)
import System.Environment (lookupEnv, setEnv, unsetEnv)
import System.Exit (exitFailure)
import System.FilePath (takeDirectory, (</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.HttpFake (fakeResponse)
import Test.Support
  ( dualArchGoCeilings,
    mkTestApplyEnv,
    mockEgencacheWriteMatching,
    unusedReleaseOps,
    unusedVendorOps,
    writeMatchingCacheFile,
    writeMatchingCachesForPackage,
  )
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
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
import Update.Assets.Layout
  ( DistfileKind (..),
    SidecarPaths (..),
    commitMessage,
    cratesTarballName,
    depsTarballName,
    distfileKindForEcosystem,
    modelsDistfileName,
    packageAssetsDir,
    releaseName,
    releaseTag,
    rustyV8CommitMessage,
    rustyV8DirName,
    rustyV8ReleaseName,
    rustyV8ReleaseTag,
    rustyV8SidecarPaths,
    rustyV8SnapshotBasename,
    sidecarPaths,
    vendorTarballName,
  )
import Update.Assets.Release
  ( ReleaseAsset (..),
    ReleaseCleanup (..),
    ReleaseFailure (..),
    ReleaseInfo (..),
    ReleaseMeta (..),
    ReleaseOps (..),
    createReleaseWithAssetHttpLbs,
    createReleaseWithAssetsHttpLbs,
    downloadReleaseAssetHttpLbs,
    findAssetByName,
    getReleaseByTagHttpLbs,
    lookupNamedAsset,
    lookupNamedAssets,
    parseReleaseInfo,
  )
import Update.Auth
  ( SecretPrompt (..),
    decryptConfigEnvelope,
    envTokenWarnings,
    resolveGitHubToken,
    resolveGitHubTokenWith,
    resolveTokenSource,
  )
import Update.Bun.Cache (productionBunCacheOps)
import Update.Cargo.Crates (productionCargoOps)
import Update.Cargo.Msrv
  ( combineMsrv,
    normalizeRustVersion,
    parseRustMinVerFromEbuild,
    parseRustVersionField,
  )
import Update.Check (PackageEntry (..), groupNewest, requiredAssetBasenames)
import Update.Deps.Plan (DepsPlanOps (..), productionDepsPlanOps)
import Update.EbuildEdit
  ( assetsSrcUriParameterized,
    ebuildHasDevLangGoBdepend,
    ebuildNeedsCargoContentFix,
    ebuildNeedsContentFix,
    ensureCargoAssetsSrcUri,
    ensureGoBdepend,
    ensureNodejsBdepend,
    ensureRustMinVer,
    goBdependAtom,
    goBdependMatches,
    keywordsMatch,
    manifestHasVendorDist,
    nextRevisionVersion,
    nodejsBdependMatches,
    parameterizeAssetsSrcUri,
    parseManifestVendorSHA512,
    setKeywords,
    writeVersionForPlannedPV,
  )
import Update.Engines (parseEnginesMinimum)
import Update.Git (GitOps (..))
import Update.GitHub (parseGitHubOrigin, stripAndParse)
import Update.GitHubToken
  ( GitHubTokenOps (..),
    probeFineGrainedPat,
    requireFineGrainedPat,
    runGitHubTokenCommand,
  )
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
import Update.Hardcoded (lookupHardcoded, lookupPolicy)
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
  )

tests :: TestTree
tests =
  testGroup
    "Assets"
    [ testCase "Token Resolver" testTokenResolver,
      testCase "mndz1 envelope round-trip" testEnvelopeRoundTrip,
      testCase "GitHub origin parse" testParseGitHubOrigin,
      testCase "github-token probe fakes" testGitHubTokenProbe,
      testCase "github-token splice" testGitHubTokenSplice,
      testCase "github-token existing key requires force" testGitHubTokenExistingKey,
      testCase "decrypt envelope fake prompt" testDecryptFakePrompt,
      testCase "Hash Bytes" testHashBytes,
      testCase "Sidecar Line" testSidecarLine,
      testCase "Deps Distfile Names" testDepsDistfileNames,
      testCase "Pin-keyed rusty-v8 layout" testRustyV8Layout,
      testCase "Codex crates required assets exclude rusty-v8" testCodexRequiredAssetsCratesOnly,
      testCase "Opencode required assets are deps-only" testOpencodeRequiredAssetsDepsOnly,
      testCase "Release Lookup" testReleaseLookup,
      testCase "Multi-asset Lookup" testMultiAssetLookup,
      testCase "Release HTTP Get By Tag" testReleaseHttpGetByTag,
      testCase "Release HTTP Download" testReleaseHttpDownload,
      testCase "Release HTTP Create Upload Delete" testReleaseHttpCreateUploadDelete,
      testCase "Release Multi-asset Upload Partial Delete" testReleaseMultiAssetPartialDelete
    ]

-- | Tests that change the environment of the test process. test/Main.hs runs
-- them one at a time, before any other test.
environmentTests :: [TestTree]
environmentTests =
  [testCase "Token Resolver IO" testTokenResolverIO]

testTokenResolver :: IO ()
testTokenResolver = do
  assertEq
    "env wins"
    (Just "from-env")
    (resolveGitHubTokenWith (Just "from-env") (Just "gh") (Just "cfg"))
  assertEq
    "gh token second"
    (Just "from-gh")
    (resolveGitHubTokenWith Nothing (Just "from-gh") (Just "cfg"))
  assertEq
    "config envelope is not a live token"
    Nothing
    (resolveGitHubTokenWith Nothing Nothing (Just "mndz1.cfg"))
  assertEq
    "empty env skipped"
    Nothing
    (resolveGitHubTokenWith (Just "") Nothing (Just "mndz1.cfg"))
  assertEq
    "none"
    Nothing
    (resolveGitHubTokenWith Nothing Nothing Nothing)
  -- whitespace-only is treated as empty; surrounding whitespace is stripped
  assertEq
    "whitespace-only github_token skipped"
    (Just "from-gh")
    (resolveGitHubTokenWith (Just "   ") (Just "from-gh") (Just "mndz1.cfg"))
  assertEq
    "whitespace-only gh_token skipped"
    Nothing
    (resolveGitHubTokenWith Nothing (Just " \t ") (Just "mndz1.cfg"))
  assertEq
    "whitespace-only config skipped"
    Nothing
    (resolveGitHubTokenWith Nothing Nothing (Just "  \n"))
  assertEq
    "strip github_token"
    (Just "tok")
    (resolveGitHubTokenWith (Just "  tok  ") Nothing Nothing)
  assertEq
    "strip gh_token"
    (Just "gh")
    (resolveGitHubTokenWith Nothing (Just "\tgh\n") Nothing)
  assertEq
    "strip config token is not live"
    Nothing
    (resolveGitHubTokenWith Nothing Nothing (Just " mndz1.cfg "))
  assertEq
    "empty gh does not use config envelope as token"
    Nothing
    (resolveGitHubTokenWith Nothing (Just "") (Just "mndz1.cfg"))

-- | Thin IO wrapper over env lookup for GITHUB_TOKEN / GH_TOKEN.
testTokenResolverIO :: IO ()
testTokenResolverIO = do
  let cfg =
        OverlayConfig
          { overlayPath = "/tmp/ov",
            assetsPath = Nothing,
            githubToken = Just "mndz1.from-config",
            distfilesPath = Nothing,
            checkCacheTtl = defaultCheckCacheTtl,
            sshIdentity = Nothing,
            gentooTreeMaxAge = defaultGentooTreeMaxAge,
            materializeBaseCheckInterval = defaultMaterializeBaseCheckInterval,
            smokeCompileCacheMaxSize = defaultSmokeCompileCacheMaxSize,
            smokeImageRefreshInterval = defaultSmokeImageRefreshInterval,
            configPriority = noPriorityRequest,
            configCounts = noCountSettings
          }
  withAuthEnv Nothing Nothing $ do
    assertEq "config envelope not decrypted" Nothing =<< resolveGitHubToken cfg
  withAuthEnv (Just "  env-tok  ") (Just "gh") $ do
    assertEq "GITHUB_TOKEN wins and strips" (Just "env-tok") =<< resolveGitHubToken cfg
  withAuthEnv Nothing (Just "  gh-tok  ") $ do
    assertEq "GH_TOKEN second" (Just "gh-tok") =<< resolveGitHubToken cfg
  withAuthEnv (Just "   ") Nothing $ do
    assertEq "whitespace env skipped, no decrypt" Nothing =<< resolveGitHubToken cfg
  let cfgNoTok =
        OverlayConfig
          { overlayPath = "/tmp/ov",
            assetsPath = Nothing,
            githubToken = Nothing,
            distfilesPath = Nothing,
            checkCacheTtl = defaultCheckCacheTtl,
            sshIdentity = Nothing,
            gentooTreeMaxAge = defaultGentooTreeMaxAge,
            materializeBaseCheckInterval = defaultMaterializeBaseCheckInterval,
            smokeCompileCacheMaxSize = defaultSmokeCompileCacheMaxSize,
            smokeImageRefreshInterval = defaultSmokeImageRefreshInterval,
            configPriority = noPriorityRequest,
            configCounts = noCountSettings
          }
  withAuthEnv Nothing Nothing $ do
    assertEq "none" Nothing =<< resolveGitHubToken cfgNoTok

withAuthEnv :: Maybe String -> Maybe String -> IO a -> IO a
withAuthEnv mGithub mGh action =
  withEnvVar "GITHUB_TOKEN" mGithub $
    withEnvVar "GH_TOKEN" mGh action

-- | Temporarily set or clear an environment variable, restoring afterward.
-- Only for 'environmentTests'.
withEnvVar :: String -> Maybe String -> IO a -> IO a
withEnvVar key mVal action = do
  prev <- lookupEnv key
  let restore = case prev of
        Nothing -> unsetEnv key
        Just v -> setEnv key v
      install = case mVal of
        Nothing -> unsetEnv key
        Just v -> setEnv key v
  bracket_ install restore action

testHashBytes :: IO ()
testHashBytes = do
  let d = hashBytes (encodeUtf8 "hello")
  -- SHA-256 of "hello"
  assertEq
    "sha256 hello"
    "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
    (digestSHA256 d)
  assertTrue "sha512 nonempty" (T.length (digestSHA512 d) == 128)
  assertTrue "blake3 nonempty" (T.length (digestBLAKE3 d) == 64)

testSidecarLine :: IO ()
testSidecarLine = do
  assertEq
    "basename only"
    "abc  crush-0.76.0-vendor.tar.xz"
    (sidecarLine "abc" "/tmp/build/crush-0.76.0-vendor.tar.xz")

testDepsDistfileNames :: IO ()
testDepsDistfileNames = do
  assertEq
    "vendor"
    "crush-0.84.0-vendor.tar.xz"
    (vendorTarballName "crush" "0.84.0")
  assertEq
    "deps"
    "openspec-1.4.2-deps.tar.xz"
    (depsTarballName "openspec" "1.4.2")
  assertEq
    "crates"
    "mise-2026.7.5-crates.tar.xz"
    (cratesTarballName "mise" "2026.7.5")
  assertEq
    "autolith deps"
    "autolith-0.18.0-deps.tar.xz"
    (depsTarballName "autolith" "0.18.0")
  assertEq
    "sbcl kind is deps"
    DepsDist
    (distfileKindForEcosystem Sbcl)
  assertEq
    "models"
    "opencode-1.18.4-models.json"
    (modelsDistfileName "opencode" "1.18.4")

testRustyV8Layout :: IO ()
testRustyV8Layout = do
  let sp = rustyV8SidecarPaths "/assets" "rusty-v8-150.5.0-with-submodules.tar.xz"
      hk = sidecarPaths "/assets" "dev-util" "hk" "hk-1.2.0-crates.tar.xz"
  assertEq "dir" "rusty-v8" rustyV8DirName
  assertEq
    "basename"
    "rusty-v8-150.5.0-with-submodules.tar.xz"
    (rustyV8SnapshotBasename "150.5.0")
  assertEq "tag" "rusty-v8-150.5.0" (rustyV8ReleaseTag "150.5.0")
  assertEq "name equals tag" "rusty-v8-150.5.0" (rustyV8ReleaseName "150.5.0")
  assertEq "commit" "rusty-v8: 150.5.0" (rustyV8CommitMessage "150.5.0")
  assertEq
    "sha256 sidecar"
    "/assets/rusty-v8/rusty-v8-150.5.0-with-submodules.tar.xz.sha256"
    (spSha256 sp)
  assertEq
    "sha512 sidecar"
    "/assets/rusty-v8/rusty-v8-150.5.0-with-submodules.tar.xz.sha512"
    (spSha512 sp)
  assertEq
    "b3 sidecar"
    "/assets/rusty-v8/rusty-v8-150.5.0-with-submodules.tar.xz.b3"
    (spB3 sp)
  assertEq
    "overlay package dir"
    "/assets/dev-util/hk"
    (packageAssetsDir "/assets" "dev-util" "hk")
  assertEq
    "hk sidecar still category/package"
    "/assets/dev-util/hk/hk-1.2.0-crates.tar.xz.sha256"
    (spSha256 hk)
  assertEq "overlay tag" "hk-1.2.0" (releaseTag "hk" "1.2.0")
  assertEq "overlay name" "dev-util/hk-1.2.0" (releaseName "dev-util" "hk" "1.2.0")
  assertEq "overlay commit" "dev-util/hk: 1.2.0" (commitMessage "dev-util" "hk" "1.2.0")

testCodexRequiredAssetsCratesOnly :: IO ()
testCodexRequiredAssetsCratesOnly = do
  let cargo = Cargo (Just "codex-rs") (Just "codex-rs/cli") CargoGitTag
      names =
        requiredAssetBasenames
          (PackageKey "dev-util/codex")
          cargo
          "codex"
          "0.153.4"
  assertEq "crates only" ["codex-0.153.4-crates.tar.xz"] names
  assertTrue
    "no rusty-v8 on crates tag"
    (not (any (("rusty-v8" `T.isInfixOf`) . T.pack) names))

testOpencodeRequiredAssetsDepsOnly :: IO ()
testOpencodeRequiredAssetsDepsOnly = do
  let names =
        requiredAssetBasenames
          (PackageKey "dev-util/opencode")
          Bun
          "opencode"
          "2.0.3"
  assertEq "deps only" ["opencode-2.0.3-deps.tar.xz"] names
  assertTrue
    "models.json is not required"
    (not (any (("models.json" `T.isInfixOf`) . T.pack) names))

------------------------------------------------------------------------
-- Release lookup / reuse / Manifest content-fix
------------------------------------------------------------------------

testReleaseLookup :: IO ()
testReleaseLookup = do
  let jsonFound =
        encodeUtf8
          "{\"id\":42,\"tag_name\":\"beads-1.0.5\",\"assets\":[{\"name\":\"beads-1.0.5-vendor.tar.xz\",\"browser_download_url\":\"https://example/a\",\"size\":1048576},{\"name\":\"other.bin\",\"browser_download_url\":\"https://example/b\"}]}"
      jsonWrongAsset =
        encodeUtf8
          "{\"id\":1,\"tag_name\":\"crush-0.84.0\",\"assets\":[{\"name\":\"notes.txt\",\"browser_download_url\":\"https://example/n\"}]}"
  info <- case eitherDecodeStrict' jsonFound of
    Left err -> do
      hPutStrLn stderr ("decode release json: " <> err)
      exitFailure
    Right val ->
      case parseMaybe parseReleaseInfo val of
        Nothing -> do
          hPutStrLn stderr "parseReleaseInfo failed"
          exitFailure
        Just i -> pure i
  assertEq "tag" "beads-1.0.5" (riTag info)
  assertEq
    "find asset"
    (Just "https://example/a")
    (raBrowserDownloadUrl <$> findAssetByName info "beads-1.0.5-vendor.tar.xz")
  assertEq
    "asset size"
    (Just 1048576)
    (raSize =<< findAssetByName info "beads-1.0.5-vendor.tar.xz")
  assertEq
    "missing size field is Nothing"
    Nothing
    (raSize =<< findAssetByName info "other.bin")
  assertEq
    "missing asset name"
    Nothing
    (findAssetByName info "nope.tar.xz")
  info2 <- case eitherDecodeStrict' jsonWrongAsset of
    Left err -> do
      hPutStrLn stderr ("decode release json2: " <> err)
      exitFailure
    Right val ->
      case parseMaybe parseReleaseInfo val of
        Nothing -> do
          hPutStrLn stderr "parseReleaseInfo2 failed"
          exitFailure
        Just i -> pure i
  assertEq
    "wrong asset name is nothing"
    Nothing
    (findAssetByName info2 "crush-0.84.0-vendor.tar.xz")
  -- Injectable ops: found / missing tag / missing asset name
  let opsFound =
        ReleaseOps
          { roGetReleaseByTag = \_ _ tag ->
              pure $
                if tag == "beads-1.0.5"
                  then Right (Just info)
                  else Right Nothing,
            roDownloadAsset = \_ _ -> pure (Right ()),
            roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "unused create"))
          }
  found <- lookupNamedAsset opsFound "o" "r" "beads-1.0.5" "beads-1.0.5-vendor.tar.xz"
  assertEq "lookup found" (Right (Just "https://example/a")) found
  missingTag <- lookupNamedAsset opsFound "o" "r" "beads-9.9.9" "beads-1.0.5-vendor.tar.xz"
  assertEq "lookup missing tag" (Right Nothing) missingTag
  missingAsset <- lookupNamedAsset opsFound "o" "r" "beads-1.0.5" "wrong-name.tar.xz"
  assertEq "lookup missing asset" (Right Nothing) missingAsset
  -- hard error from ops
  let opsErr =
        ReleaseOps
          { roGetReleaseByTag = \_ _ _ -> pure (Left "auth failed"),
            roDownloadAsset = \_ _ -> pure (Left "unused"),
            roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "unused"))
          }
  hard <- lookupNamedAsset opsErr "o" "r" "t" "a"
  assertEq "lookup hard error" (Left "auth failed") hard

testMultiAssetLookup :: IO ()
testMultiAssetLookup = do
  let info =
        ReleaseInfo
          { riId = 1,
            riTag = "opencode-1.18.4",
            riAssets =
              [ ReleaseAsset "opencode-1.18.4-deps.tar.xz" "https://example/deps" Nothing,
                ReleaseAsset "opencode-1.18.4-models.json" "https://example/models" Nothing
              ]
          }
      partial =
        info
          { riAssets =
              [ReleaseAsset "opencode-1.18.4-deps.tar.xz" "https://example/deps" Nothing]
          }
      opsFull =
        ReleaseOps
          { roGetReleaseByTag = \_ _ _ -> pure (Right (Just info)),
            roDownloadAsset = \_ _ -> pure (Right ()),
            roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "unused"))
          }
      opsPartial =
        opsFull {roGetReleaseByTag = \_ _ _ -> pure (Right (Just partial))}
  both <-
    lookupNamedAssets
      opsFull
      "o"
      "r"
      "opencode-1.18.4"
      ["opencode-1.18.4-deps.tar.xz", "opencode-1.18.4-models.json"]
  assertEq
    "both present"
    (Right (Just ["https://example/deps", "https://example/models"]))
    both
  missingModels <-
    lookupNamedAssets
      opsPartial
      "o"
      "r"
      "opencode-1.18.4"
      ["opencode-1.18.4-deps.tar.xz", "opencode-1.18.4-models.json"]
  assertEq "partial not reusable" (Right Nothing) missingModels
  single <-
    lookupNamedAssets
      opsFull
      "o"
      "r"
      "opencode-1.18.4"
      ["opencode-1.18.4-deps.tar.xz"]
  assertEq
    "single-asset still works"
    (Right (Just ["https://example/deps"]))
    single

testReleaseHttpGetByTag :: IO ()
testReleaseHttpGetByTag = do
  let releaseJson =
        L8.pack
          "{\"id\":7,\"tag_name\":\"v1\",\"assets\":[{\"name\":\"a.tar.xz\",\"browser_download_url\":\"https://example/a\"}]}"
      http404 _ = pure (Right (fakeResponse 404 ""))
      http200 _ = pure (Right (fakeResponse 200 releaseJson))
      http500 _ = pure (Right (fakeResponse 500 "nope"))
      httpNet _ = pure (Left "network down")
      httpBad _ = pure (Right (fakeResponse 200 "{not-json"))
  assertEq
    "404 not found"
    (Right Nothing)
    =<< getReleaseByTagHttpLbs http404 "tok" "o" "r" "missing"
  found <- assertRight "200" =<< getReleaseByTagHttpLbs http200 "tok" "o" "r" "v1"
  case found of
    Just info -> do
      assertEq "id" 7 (riId info)
      assertEq "tag" "v1" (riTag info)
    Nothing -> do
      hPutStrLn stderr "expected Just release"
      exitFailure
  err500 <- assertLeft "500" =<< getReleaseByTagHttpLbs http500 "tok" "o" "r" "v1"
  assertTrue "http 500" ("HTTP 500" `T.isInfixOf` err500)
  errNet <- assertLeft "net" =<< getReleaseByTagHttpLbs httpNet "tok" "o" "r" "v1"
  assertEq "network" "network down" errNet
  errBad <- assertLeft "bad json" =<< getReleaseByTagHttpLbs httpBad "tok" "o" "r" "v1"
  assertTrue "decode err nonempty" (not (T.null errBad))

testReleaseHttpDownload :: IO ()
testReleaseHttpDownload =
  withSystemTempDirectory "rel-dl" $ \tmp -> do
    let dest = tmp </> "out" </> "asset.bin"
        httpOk _ = pure (Right (fakeResponse 200 "asset-bytes"))
        httpFail _ = pure (Right (fakeResponse 403 "denied"))
        httpNet _ = pure (Left "dl net")
    void $ assertRight "download ok" =<< downloadReleaseAssetHttpLbs httpOk "tok" "https://example/a" dest
    exists <- doesFileExist dest
    assertTrue "wrote dest" exists
    body <- BS.readFile dest
    assertEq "body" (encodeUtf8 "asset-bytes") body
    err403 <-
      assertLeft "403" =<< downloadReleaseAssetHttpLbs httpFail "tok" "https://example/a" (tmp </> "x")
    assertTrue "download http" ("HTTP 403" `T.isInfixOf` err403)
    errNet <-
      assertLeft "net" =<< downloadReleaseAssetHttpLbs httpNet "tok" "https://example/a" (tmp </> "y")
    assertEq "net err" "dl net" errNet

testReleaseHttpCreateUploadDelete :: IO ()
testReleaseHttpCreateUploadDelete =
  withSystemTempDirectory "rel-create" $ \tmp -> do
    let assetPath = tmp </> "pkg.tar.xz"
    BS.writeFile assetPath "xz-bytes"
    methodsRef <- newIORef ([] :: [BS.ByteString])
    let meta =
          ReleaseMeta
            { rmOwner = "o",
              rmRepo = "r",
              rmTag = "t1",
              rmName = "n1",
              rmBody = "b",
              rmTargetCommitish = "main"
            }
        createBody =
          L8.pack
            "{\"id\":99,\"upload_url\":\"https://uploads.example/assets{?name,label}\"}"
        -- Success: create 201 then upload 201
        httpSuccess req = do
          atomicModifyIORef' methodsRef (\xs -> (xs <> [method req], ()))
          pure $
            Right $
              if method req == "POST" && "releases" `BSC.isInfixOf` path req
                then fakeResponse 201 createBody
                else fakeResponse 201 ""
    void $
      assertRight "create+upload"
        =<< createReleaseWithAssetHttpLbs httpSuccess "tok" meta assetPath
    methods <- readIORef methodsRef
    assertEq "create then upload" ["POST", "POST"] methods

    -- Create HTTP failure
    let httpCreateFail _ = pure (Right (fakeResponse 422 "bad"))
    errCreate <-
      assertLeft "create fail"
        =<< createReleaseWithAssetHttpLbs httpCreateFail "tok" meta assetPath
    assertTrue "creating release" (case errCreate of ReleaseCreateFailed msg -> "creating release" `T.isInfixOf` msg; _ -> False)

    -- Create ok, upload fails → DELETE best-effort
    delRef <- newIORef (0 :: Int)
    let httpUploadFail req = do
          case method req of
            "DELETE" -> do
              atomicModifyIORef' delRef (\n -> (n + 1, ()))
              pure (Right (fakeResponse 204 ""))
            "POST"
              | "releases" `BSC.isInfixOf` path req ->
                  pure (Right (fakeResponse 201 createBody))
            "POST" -> pure (Right (fakeResponse 500 "upload boom"))
            _ -> pure (Right (fakeResponse 500 "unexpected"))
    errUp <-
      assertLeft "upload fail"
        =<< createReleaseWithAssetHttpLbs httpUploadFail "tok" meta assetPath
    assertTrue "upload msg" (case errUp of ReleaseUploadFailed msg ReleaseDeleted -> "uploading release asset" `T.isInfixOf` msg; _ -> False)
    deletes <- readIORef delRef
    assertEq "best-effort delete" 1 deletes

    let httpUnconfirmed req
          | method req == "DELETE" = pure (Left "delete net")
          | otherwise = httpUploadFail req
    uncertain <- assertLeft "unconfirmed cleanup" =<< createReleaseWithAssetHttpLbs httpUnconfirmed "tok" meta assetPath
    case uncertain of
      ReleaseUploadFailed _ cleanup -> assertEq "cleanup uncertainty" (ReleaseCleanupUnconfirmed "delete net") cleanup
      other -> assertFailure ("expected upload failure, got " <> show other)

    missing <- assertLeft "missing upload file" =<< createReleaseWithAssetHttpLbs httpUploadFail "tok" meta (tmp </> "missing")
    case missing of
      ReleaseUploadFailed msg ReleaseDeleted -> assertTrue "names missing asset" ("missing" `T.isPrefixOf` msg)
      other -> assertFailure ("expected upload failure with cleanup, got " <> show other)

    -- Create network error
    let httpNet _ = pure (Left "create net")
    errNet <-
      assertLeft "create net"
        =<< createReleaseWithAssetHttpLbs httpNet "tok" meta assetPath
    assertEq "net" (ReleaseCreateFailed "create net") errNet

testReleaseMultiAssetPartialDelete :: IO ()
testReleaseMultiAssetPartialDelete =
  withSystemTempDirectory "rel-multi" $ \tmp -> do
    let depsPath = tmp </> "opencode-1.18.4-deps.tar.xz"
        modelsPath = tmp </> "opencode-1.18.4-models.json"
    BS.writeFile depsPath "deps"
    BS.writeFile modelsPath "{}"
    delRef <- newIORef (0 :: Int)
    uploadCount <- newIORef (0 :: Int)
    let meta =
          ReleaseMeta
            { rmOwner = "o",
              rmRepo = "r",
              rmTag = "opencode-1.18.4",
              rmName = "dev-util/opencode-1.18.4",
              rmBody = "dev-util/opencode: 1.18.4",
              rmTargetCommitish = "main"
            }
        createBody =
          L8.pack
            "{\"id\":11,\"upload_url\":\"https://uploads.example/assets{?name,label}\"}"
        http req = do
          case method req of
            "DELETE" -> do
              atomicModifyIORef' delRef (\n -> (n + 1, ()))
              pure (Right (fakeResponse 204 ""))
            "POST"
              | "releases" `BSC.isInfixOf` path req ->
                  pure (Right (fakeResponse 201 createBody))
            "POST" -> do
              n <- atomicModifyIORef' uploadCount (\x -> (x + 1, x + 1))
              if n == 1
                then pure (Right (fakeResponse 201 ""))
                else pure (Right (fakeResponse 500 "second upload fail"))
            _ -> pure (Right (fakeResponse 500 "unexpected"))
    err <-
      assertLeft "second upload fails"
        =<< createReleaseWithAssetsHttpLbs http "tok" meta [depsPath, modelsPath]
    assertTrue "upload err" (case err of ReleaseUploadFailed msg ReleaseDeleted -> "uploading release asset" `T.isInfixOf` msg; _ -> False)
    deletes <- readIORef delRef
    assertEq "delete after partial multi upload" 1 deletes

testEnvelopeRoundTrip :: IO ()
testEnvelopeRoundTrip = do
  assertTrue "prefix" (isMndz1Envelope "mndz1.abc")
  assertEq "plaintext not envelope" False (isMndz1Envelope "github_pat_abc")
  assertEq "ghp not envelope" False (isMndz1Envelope "ghp_abc")
  eEnv <- wrapTokenWith testEnvelopeParams "wrap-pass" "github_pat_secret"
  envelope <- assertRight "wrap" eEnv
  assertTrue "starts mndz1." (isMndz1Envelope envelope)
  assertEq
    "round-trip"
    (Right "github_pat_secret")
    (decodeEnvelope "wrap-pass" envelope)
  case decodeEnvelope "wrong-pass" envelope of
    Left err ->
      assertTrue
        "wrong password"
        ("incorrect wrap password" `T.isInfixOf` err)
    Right _ -> do
      hPutStrLn stderr "expected wrong-password failure"
      exitFailure

testParseGitHubOrigin :: IO ()
testParseGitHubOrigin = do
  assertEq
    "ssh scp"
    (Right ("alice", "overlay-assets"))
    (parseGitHubOrigin "git@github.com:alice/overlay-assets.git")
  assertEq
    "ssh url"
    (Right ("alice", "overlay-assets"))
    (parseGitHubOrigin "ssh://git@github.com/alice/overlay-assets.git")
  assertEq
    "https no git"
    (Right ("alice", "overlay-assets"))
    (parseGitHubOrigin "https://github.com/alice/overlay-assets")
  assertEq
    "https git"
    (Right ("bob", "assets"))
    (parseGitHubOrigin "https://github.com/bob/assets.git")
  case parseGitHubOrigin "git@gitlab.com:alice/overlay-assets.git" of
    Left _ -> pure ()
    Right pair -> do
      hPutStrLn stderr $ "expected reject gitlab, got " <> show pair
      exitFailure
  case parseGitHubOrigin "https://example.com/alice/overlay-assets" of
    Left _ -> pure ()
    Right pair -> do
      hPutStrLn stderr $ "expected reject host, got " <> show pair
      exitFailure
  case parseGitHubOrigin "not-a-url" of
    Left _ -> pure ()
    Right pair -> do
      hPutStrLn stderr $ "expected reject unparsable, got " <> show pair
      exitFailure
  case parseGitHubOrigin "" of
    Left _ -> pure ()
    Right pair -> do
      hPutStrLn stderr $ "expected reject empty, got " <> show pair
      exitFailure

testGitHubTokenProbe :: IO ()
testGitHubTokenProbe = do
  case requireFineGrainedPat "ghp_classic" of
    Left err ->
      assertTrue "classic refused" ("github_pat_" `T.isInfixOf` err)
    Right _ -> do
      hPutStrLn stderr "expected classic PAT refusal"
      exitFailure
  tok <- assertRight "fg prefix" (requireFineGrainedPat "github_pat_ok")
  assertEq "stripped" "github_pat_ok" tok
  let owner = "alice"
      repo = "overlay-assets"
      originPath = "/repos/alice/overlay-assets" :: BSC.ByteString
      extraPath = "/repos/alice/other" :: BSC.ByteString
      getOrigin req =
        method req == "GET" && originPath `BSC.isSuffixOf` path req
      getOwned req =
        method req == "GET" && "/user/repos" `BSC.isInfixOf` path req
      postOrigin req =
        method req == "POST"
          && (originPath <> "/releases") `BSC.isSuffixOf` path req
      postExtra req =
        method req == "POST"
          && (extraPath <> "/releases") `BSC.isSuffixOf` path req
      -- Extra listing/write endpoints would 500 or 422; origin-only probe must
      -- still succeed when GET origin is 200 and empty POST origin is 422.
      originOnlyHttp extraReposCode extraReleaseCode originPost req
        | getOrigin req = pure (Right (fakeResponse 200 "{}"))
        | getOwned req =
            pure (Right (fakeResponse extraReposCode "should not list extras"))
        | postExtra req = pure (Right (fakeResponse extraReleaseCode "{}"))
        | postOrigin req =
            pure
              ( Right
                  ( fakeResponse
                      originPost
                      "{\"message\":\"Validation Failed\"}"
                  )
              )
        | otherwise = pure (Right (fakeResponse 500 "unexpected"))
  _ <-
    assertRight "origin only ignores extra listing 500 and extra 422"
      =<< probeFineGrainedPat
        (originOnlyHttp 500 422 422)
        owner
        repo
        "github_pat_ok"
  forb <-
    assertLeft "origin 403"
      =<< probeFineGrainedPat
        (originOnlyHttp 500 422 403)
        owner
        repo
        "github_pat_ok"
  assertTrue "contents write" ("403" `T.isInfixOf` forb)
  let missing req =
        if getOrigin req
          then pure (Right (fakeResponse 404 "{}"))
          else originOnlyHttp 500 422 422 req
  miss <-
    assertLeft "404"
      =<< probeFineGrainedPat missing owner repo "github_pat_ok"
  assertTrue "get failed" ("GET /repos/" `T.isInfixOf` miss)

testGitHubTokenSplice :: IO ()
testGitHubTokenSplice = do
  let original =
        T.unlines
          [ "# keep me",
            "overlay-path = \"/tmp/ov\"",
            "assets-path = \"/tmp/assets\"",
            "github-token = \"ghp_old\"",
            "distfiles-path = \"/tmp/df\""
          ]
  spliced <-
    assertRight "splice replace" (spliceGitHubToken original "mndz1.abc")
  assertTrue "keeps comment" ("# keep me" `T.isInfixOf` spliced)
  assertTrue "keeps sibling" ("distfiles-path = \"/tmp/df\"" `T.isInfixOf` spliced)
  assertTrue "envelope" ("github-token = \"mndz1.abc\"" `T.isInfixOf` spliced)
  assertEq "old gone" False ("ghp_old" `T.isInfixOf` spliced)
  let omitted =
        T.unlines
          [ "overlay-path = \"/tmp/ov\"",
            "assets-path = \"/tmp/assets\""
          ]
  appended <-
    assertRight "splice append" (spliceGitHubToken omitted "mndz1.xyz")
  assertTrue
    "appended key"
    ("github-token = \"mndz1.xyz\"" `T.isInfixOf` appended)

testGitHubTokenExistingKey :: IO ()
testGitHubTokenExistingKey = do
  let cfg =
        OverlayConfig
          { overlayPath = "/tmp/ov",
            assetsPath = Just "/tmp/assets",
            githubToken = Just "mndz1.existing",
            distfilesPath = Nothing,
            checkCacheTtl = defaultCheckCacheTtl,
            sshIdentity = Nothing,
            gentooTreeMaxAge = defaultGentooTreeMaxAge,
            materializeBaseCheckInterval = defaultMaterializeBaseCheckInterval,
            smokeCompileCacheMaxSize = defaultSmokeCompileCacheMaxSize,
            smokeImageRefreshInterval = defaultSmokeImageRefreshInterval,
            configPriority = noPriorityRequest,
            configCounts = noCountSettings
          }
      boom = error "github-token should not prompt or probe without --force"
      ops =
        GitHubTokenOps
          { gtoHttp = const boom,
            gtoPrompt =
              SecretPrompt
                { spControllingTty = boom,
                  spReadSecret = \_ _ -> boom,
                  spPauseUi = boom,
                  spResumeUi = boom
                },
            gtoWrap = \_ _ -> boom,
            gtoOriginUrl = const boom
          }
  err <-
    assertLeft "existing key"
      =<< runGitHubTokenCommand ops "/tmp/c.toml" cfg False
  assertTrue "mentions force" ("--force" `T.isInfixOf` err)
  let noAssets = cfg {githubToken = Nothing, assetsPath = Nothing}
  miss <-
    assertLeft "missing assets-path"
      =<< runGitHubTokenCommand ops "/tmp/c.toml" noAssets False
  assertTrue "names assets-path" ("assets-path" `T.isInfixOf` miss)
  let ttyOps =
        ops
          { gtoPrompt =
              SecretPrompt
                { spControllingTty = pure Nothing,
                  spReadSecret = \_ _ -> boom,
                  spPauseUi = pure (),
                  spResumeUi = pure ()
                }
          }
      withAssets = cfg {githubToken = Nothing}
  noTty <-
    assertLeft "no tty"
      =<< runGitHubTokenCommand ttyOps "/tmp/c.toml" withAssets False
  assertTrue "names terminal" ("terminal" `T.isInfixOf` noTty || "TTY" `T.isInfixOf` noTty)

testDecryptFakePrompt :: IO ()
testDecryptFakePrompt = do
  eEnv <- wrapTokenWith testEnvelopeParams "wrap-pass" "github_pat_secret"
  envelope <- assertRight "wrap" eEnv
  cache <- newIORef Nothing
  pauseN <- newIORef (0 :: Int)
  resumeN <- newIORef (0 :: Int)
  let prompt =
        SecretPrompt
          { spControllingTty = pure (Just "/dev/null"),
            spReadSecret = \_ _ -> pure (Right "wrap-pass"),
            spPauseUi = atomicModifyIORef' pauseN (\n -> (n + 1, ())),
            spResumeUi = atomicModifyIORef' resumeN (\n -> (n + 1, ()))
          }
  tok <- assertRight "decrypt" =<< decryptConfigEnvelope prompt cache envelope
  assertEq "plaintext" "github_pat_secret" tok
  tok2 <- assertRight "cached" =<< decryptConfigEnvelope prompt cache envelope
  assertEq "same" tok tok2
  pauses <- readIORef pauseN
  resumes <- readIORef resumeN
  assertEq "paused once" 1 pauses
  assertEq "resumed once" 1 resumes
  let srcEnv =
        resolveTokenSource (Just "github_pat_env") Nothing (Just envelope)
  assertTrue
    "env warning"
    (any ("GITHUB_TOKEN" `T.isInfixOf`) (envTokenWarnings srcEnv))
  let srcClassic =
        resolveTokenSource (Just "ghp_classic") Nothing (Just envelope)
  assertEq "two warnings" 2 (length (envTokenWarnings srcClassic))
  assertEq
    "outdated skips decrypt"
    Nothing
    (resolveGitHubTokenWith Nothing Nothing (Just envelope))
