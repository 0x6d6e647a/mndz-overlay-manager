{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

module Test.Config (environmentTests, tests) where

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
import Config.Loader
  ( ConfigError (..),
    configErrorMessage,
    loadConfig,
    loadConfigAllowPlaintextToken,
  )
import Config.Types (CacheMaxSize (..), CheckCacheTtl (..), CountSettings (..), OverlayConfig (..), defaultCheckCacheTtl, defaultGentooTreeMaxAge, defaultMaterializeBaseCheckInterval, defaultSmokeCompileCacheMaxSize, defaultSmokeImageRefreshInterval, noCountSettings, parseByteSizeFor, parseCheckCacheTtl)
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (mapConcurrently, race)
import Control.Concurrent.MVar (MVar, newMVar)
import Control.Exception (SomeException, bracket_, throwIO, try)
import Control.Monad (forM_, forever, unless, void)
import Data.Aeson (eitherDecodeStrict')
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as BS
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (nub, sort, sortBy)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, isNothing)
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
import Process.Priority (IoRequest (..), PriorityRequest (..), noPriorityRequest)
import System.Directory (createDirectoryIfMissing, doesFileExist, makeAbsolute)
import System.Environment (lookupEnv, setEnv, unsetEnv)
import System.Exit (exitFailure)
import System.FilePath (takeDirectory, (</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (createSymbolicLink, setFileMode)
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
    "Config"
    [ testCase "Config Load Success" testConfigLoadSuccess,
      testCase "Config Optional Keys" testConfigOptionalKeys,
      testCase "Config Load Missing" testConfigLoadMissing,
      testCase "Config Load Missing Key" testConfigLoadMissingKey,
      testCase "Config Legacy Keys Rejected" testConfigLegacyKeysRejected,
      testCase "Config Error Messages" testConfigErrorMessages,
      testCase "Config Load Invalid Toml" testConfigLoadInvalidToml,
      testCase "Parse Check Cache TTL" testParseCheckCacheTtl,
      testCase "Config Check Cache TTL Zero" testConfigCheckCacheTtlZero,
      testCase "Config Check Cache TTL Invalid" testConfigCheckCacheTtlInvalid,
      testCase "Config duration keys default" testConfigDurationKeysDefault,
      testCase "Config duration keys valid" testConfigDurationKeysValid,
      testCase "Config duration keys invalid" testConfigDurationKeysInvalid,
      testCase "Parse byte size" testParseByteSize,
      testCase "Config compile cache max size" testConfigCompileCacheMaxSize,
      testCase "Config priority keys" testConfigPriorityKeys,
      testCase "Config count keys" testConfigCountKeys,
      testCase "Config mode 0644 hard-fails" testConfigModeWrong,
      testCase "Config mode 0600 loads" testConfigModeOk,
      testCase "Config unreadable mode hard-fails" testConfigModeUnreadable,
      testCase "Config ssh-identity raw path" testSshIdentityRawPath
    ]

-- | Tests that change the environment of the test process. test/Main.hs runs
-- them one at a time, before any other test.
environmentTests :: [TestTree]
environmentTests =
  [ testCase "Config Default Path Via XDG" testConfigDefaultPathViaXdg,
    testCase "Plaintext github-token hard-fails load" testPlaintextGitHubTokenLoad
  ]

-- | Git does not persist @0600@ on tracked fixtures; temp files follow umask.
chmodConfig600 :: FilePath -> IO ()
chmodConfig600 path = setFileMode path 0o600

testConfigLoadSuccess :: IO ()
testConfigLoadSuccess = do
  chmodConfig600 "test/fixtures/valid-config.toml"
  cfg <- assertRight "valid config" =<< loadConfig (Just "test/fixtures/valid-config.toml")
  assertEq "path key" "test/fixtures/populated-overlay" (overlayPath cfg)
  assertEq "assets optional absent" Nothing (assetsPath cfg)
  assertEq "token optional absent" Nothing (githubToken cfg)
  assertEq "distfiles optional absent" Nothing (distfilesPath cfg)
  assertEq "check-cache-ttl default" defaultCheckCacheTtl (checkCacheTtl cfg)
  assertEq "ssh-identity omitted" Nothing (sshIdentity cfg)

-- | Parse stores the path text. No @~@ expansion and no disk access.
testSshIdentityRawPath :: IO ()
testSshIdentityRawPath =
  withSystemTempDirectory "ssh-id-cfg" $ \tmp -> do
    let absFile = tmp </> "absolute.toml"
        tildeFile = tmp </> "tilde.toml"
        absKey = "/home/u/.ssh/keys/shanty_github_id"
        tildeKey = "~/.ssh/keys/shanty_github_id"
    TIO.writeFile absFile $
      "overlay-path = \"/tmp/ov\"\nssh-identity = \"" <> T.pack absKey <> "\"\n"
    TIO.writeFile tildeFile $
      "overlay-path = \"/tmp/ov\"\nssh-identity = \"" <> T.pack tildeKey <> "\"\n"
    chmodConfig600 absFile
    chmodConfig600 tildeFile
    absCfg <- assertRight "absolute ssh-identity" =<< loadConfig (Just absFile)
    assertEq "absolute path stays raw" (Just absKey) (sshIdentity absCfg)
    tildeCfg <- assertRight "tilde ssh-identity" =<< loadConfig (Just tildeFile)
    assertEq "tilde path stays raw" (Just tildeKey) (sshIdentity tildeCfg)

testConfigOptionalKeys :: IO ()
testConfigOptionalKeys = do
  chmodConfig600 "test/fixtures/full-config.toml"
  cfg <- assertRight "full config" =<< loadConfig (Just "test/fixtures/full-config.toml")
  assertEq "path" "/tmp/overlay" (overlayPath cfg)
  assertEq "assets" (Just "/tmp/assets") (assetsPath cfg)
  assertEq "token" (Just "mndz1.test-envelope") (githubToken cfg)
  assertEq "distfiles" (Just "/tmp/distfiles") (distfilesPath cfg)
  assertEq "check-cache-ttl 1h" (CacheTtl (60 * 60)) (checkCacheTtl cfg)

testConfigLoadMissing :: IO ()
testConfigLoadMissing = do
  err <- assertLeft "missing config" =<< loadConfig (Just "test/fixtures/does-not-exist.toml")
  case err of
    ConfigNotFound path ->
      assertEq "missing path" "test/fixtures/does-not-exist.toml" path
    other -> do
      hPutStrLn stderr $ "expected ConfigNotFound, got " <> show other
      exitFailure

testConfigLoadMissingKey :: IO ()
testConfigLoadMissingKey = do
  chmodConfig600 "test/fixtures/missing-key-config.toml"
  err <- assertLeft "missing key" =<< loadConfig (Just "test/fixtures/missing-key-config.toml")
  case err of
    DecodeError msg ->
      assertTrue "mentions overlay-path" ("overlay-path" `elem` words msg || "overlay-path" `T.isInfixOf` T.pack msg)
    other -> do
      hPutStrLn stderr $ "expected DecodeError, got " <> show other
      exitFailure

testConfigLegacyKeysRejected :: IO ()
testConfigLegacyKeysRejected = do
  chmodConfig600 "test/fixtures/legacy-key-config.toml"
  err <- assertLeft "legacy keys" =<< loadConfig (Just "test/fixtures/legacy-key-config.toml")
  case err of
    DecodeError msg ->
      assertTrue
        "legacy config fails without overlay-path"
        ("overlay-path" `elem` words msg || "overlay-path" `T.isInfixOf` T.pack msg)
    other -> do
      hPutStrLn stderr $ "expected DecodeError for legacy keys, got " <> show other
      exitFailure

------------------------------------------------------------------------
-- Config residual: error messages, default path, decode failure
------------------------------------------------------------------------

testConfigErrorMessages :: IO ()
testConfigErrorMessages = do
  assertEq
    "not found message"
    "config file not found: /tmp/missing.toml"
    (configErrorMessage (ConfigNotFound "/tmp/missing.toml"))
  assertEq
    "decode message"
    "failed to decode config: bad keys"
    (configErrorMessage (DecodeError "bad keys"))
  assertEq
    "wrong mode message"
    "config file /tmp/c.toml is mode 0644; expected mode 0600"
    (configErrorMessage (ConfigModeError "/tmp/c.toml" (Just 0o644)))
  assertEq
    "unreadable mode message"
    "config file /tmp/c.toml: cannot read permission bits; expected mode 0600"
    (configErrorMessage (ConfigModeError "/tmp/c.toml" Nothing))
  assertTrue
    "plaintext token message"
    ("mndz1." `T.isInfixOf` T.pack (configErrorMessage (ConfigPlaintextGitHubToken "/tmp/c.toml")))

-- | Hit 'defaultConfigPath' via 'loadConfig Nothing' under controlled XDG.
testConfigDefaultPathViaXdg :: IO ()
testConfigDefaultPathViaXdg =
  withSystemTempDirectory "om-config-xdg" $ \tmp -> do
    let expected = tmp </> "mndz" </> "overlay-manager.toml"
    withEnvVar "XDG_CONFIG_HOME" (Just tmp) $ do
      err <- assertLeft "default missing" =<< loadConfig Nothing
      case err of
        ConfigNotFound path ->
          assertEq "xdg default path" expected path
        other -> do
          hPutStrLn stderr $ "expected ConfigNotFound for XDG default, got " <> show other
          exitFailure
    -- Success arm: place a valid config at the XDG default path.
    createDirectoryIfMissing True (tmp </> "mndz")
    TIO.writeFile expected "overlay-path = \"/tmp/from-xdg\"\n"
    chmodConfig600 expected
    withEnvVar "XDG_CONFIG_HOME" (Just tmp) $ do
      cfg <- assertRight "default present" =<< loadConfig Nothing
      assertEq "loaded via xdg" "/tmp/from-xdg" (overlayPath cfg)

testConfigLoadInvalidToml :: IO ()
testConfigLoadInvalidToml =
  withSystemTempDirectory "om-config-bad" $ \tmp -> do
    let path = tmp </> "bad.toml"
    TIO.writeFile path "this is not = valid toml [[[\n"
    chmodConfig600 path
    err <- assertLeft "invalid toml" =<< loadConfig (Just path)
    case err of
      DecodeError msg ->
        assertTrue "decode error non-empty" (not (null msg))
      other -> do
        hPutStrLn stderr $ "expected DecodeError for invalid toml, got " <> show other
        exitFailure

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

testParseCheckCacheTtl :: IO ()
testParseCheckCacheTtl = do
  assertEq "5m" (Right (CacheTtl (5 * 60))) (parseCheckCacheTtl "5m")
  assertEq "30s" (Right (CacheTtl 30)) (parseCheckCacheTtl "30s")
  assertEq "1H" (Right (CacheTtl (60 * 60))) (parseCheckCacheTtl "1H")
  assertEq "2d" (Right (CacheTtl (2 * 24 * 60 * 60))) (parseCheckCacheTtl "2d")
  assertEq "0" (Right CacheDisabled) (parseCheckCacheTtl "0")
  assertEq "0s" (Right CacheDisabled) (parseCheckCacheTtl "0s")
  assertEq "0m" (Right CacheDisabled) (parseCheckCacheTtl "0m")
  assertTrue "bare 5 rejected" (case parseCheckCacheTtl "5" of Left _ -> True; Right _ -> False)
  assertTrue "multi rejected" (case parseCheckCacheTtl "1h30m" of Left _ -> True; Right _ -> False)
  assertTrue "empty rejected" (case parseCheckCacheTtl "" of Left _ -> True; Right _ -> False)
  assertTrue "unknown unit" (case parseCheckCacheTtl "3w" of Left _ -> True; Right _ -> False)

testConfigCheckCacheTtlZero :: IO ()
testConfigCheckCacheTtlZero =
  withSystemTempDirectory "om-cache-ttl0" $ \tmp -> do
    let path = tmp </> "c.toml"
    TIO.writeFile path "overlay-path = \"/tmp/ov\"\ncheck-cache-ttl = \"0s\"\n"
    chmodConfig600 path
    cfg <- assertRight "zero ttl" =<< loadConfig (Just path)
    assertEq "disabled" CacheDisabled (checkCacheTtl cfg)

testConfigCheckCacheTtlInvalid :: IO ()
testConfigCheckCacheTtlInvalid =
  withSystemTempDirectory "om-cache-ttl-bad" $ \tmp -> do
    let path = tmp </> "c.toml"
    TIO.writeFile path "overlay-path = \"/tmp/ov\"\ncheck-cache-ttl = \"1h30m\"\n"
    chmodConfig600 path
    err <- assertLeft "invalid ttl" =<< loadConfig (Just path)
    case err of
      DecodeError msg ->
        assertTrue "non-empty decode error" (not (null msg))
      other -> do
        hPutStrLn stderr $ "expected DecodeError, got " <> show other
        exitFailure

testConfigDurationKeysDefault :: IO ()
testConfigDurationKeysDefault =
  withSystemTempDirectory "om-dur-default" $ \tmp -> do
    let path = tmp </> "c.toml"
    TIO.writeFile path "overlay-path = \"/tmp/ov\"\n"
    chmodConfig600 path
    cfg <- assertRight "defaults" =<< loadConfig (Just path)
    assertEq "gentoo-tree-max-age default 6h" (6 * 60 * 60) (gentooTreeMaxAge cfg)
    assertEq "default constant" defaultGentooTreeMaxAge (gentooTreeMaxAge cfg)
    assertEq "materialize-base-check-interval default 3d" (3 * 24 * 60 * 60) (materializeBaseCheckInterval cfg)
    assertEq "default constant" defaultMaterializeBaseCheckInterval (materializeBaseCheckInterval cfg)
    assertEq "smoke-image-refresh-interval default 7d" (7 * 24 * 60 * 60) (smokeImageRefreshInterval cfg)
    assertEq "default constant" defaultSmokeImageRefreshInterval (smokeImageRefreshInterval cfg)

testConfigDurationKeysValid :: IO ()
testConfigDurationKeysValid =
  withSystemTempDirectory "om-dur-valid" $ \tmp -> do
    let path = tmp </> "c.toml"
    TIO.writeFile path $
      "overlay-path = \"/tmp/ov\"\n"
        <> "gentoo-tree-max-age = \"30m\"\n"
        <> "materialize-base-check-interval = \"7d\"\n"
        <> "smoke-image-refresh-interval = \"2d\"\n"
    chmodConfig600 path
    cfg <- assertRight "valid durations" =<< loadConfig (Just path)
    assertEq "smoke-image-refresh-interval 2d" (2 * 24 * 60 * 60) (smokeImageRefreshInterval cfg)
    assertEq "gentoo-tree-max-age 30m" (30 * 60) (gentooTreeMaxAge cfg)
    assertEq "materialize-base-check-interval 7d" (7 * 24 * 60 * 60) (materializeBaseCheckInterval cfg)
    let zeroPath = tmp </> "z.toml"
    TIO.writeFile zeroPath "overlay-path = \"/tmp/ov\"\ngentoo-tree-max-age = \"0s\"\n"
    chmodConfig600 zeroPath
    zeroCfg <- assertRight "zero max age" =<< loadConfig (Just zeroPath)
    assertEq "zero max age" 0 (gentooTreeMaxAge zeroCfg)

testConfigDurationKeysInvalid :: IO ()
testConfigDurationKeysInvalid =
  withSystemTempDirectory "om-dur-bad" $ \tmp -> do
    let check key val = do
          let path = tmp </> (key <> ".toml")
          TIO.writeFile path $
            "overlay-path = \"/tmp/ov\"\n" <> T.pack key <> " = \"" <> val <> "\"\n"
          chmodConfig600 path
          err <- assertLeft (key <> " invalid") =<< loadConfig (Just path)
          case err of
            DecodeError msg ->
              assertTrue ("error names " <> key) (T.pack key `T.isInfixOf` T.pack msg)
            other -> do
              hPutStrLn stderr $ "expected DecodeError, got " <> show other
              exitFailure
    check "gentoo-tree-max-age" "6"
    check "gentoo-tree-max-age" "1h30m"
    check "materialize-base-check-interval" "3w"
    check "materialize-base-check-interval" ""
    check "smoke-image-refresh-interval" "soon"

testParseByteSize :: IO ()
testParseByteSize = do
  let p = parseByteSizeFor "k"
      gib = 1024 * 1024 * 1024
  assertEq "3GiB" (Right (3 * gib)) (p "3GiB")
  assertEq "512MiB" (Right (512 * 1024 * 1024)) (p "512MiB")
  assertEq "1KiB" (Right 1024) (p "1KiB")
  assertEq "plain bytes" (Right 1073741824) (p "1073741824")
  assertEq "case-insensitive" (Right (2 * gib)) (p "2gib")
  assertTrue "lots rejected" (case p "lots" of Left _ -> True; Right _ -> False)
  assertTrue "negative rejected" (case p "-1GiB" of Left _ -> True; Right _ -> False)
  assertTrue "empty rejected" (case p "" of Left _ -> True; Right _ -> False)
  assertTrue "unknown unit rejected" (case p "3GB" of Left _ -> True; Right _ -> False)

testConfigCompileCacheMaxSize :: IO ()
testConfigCompileCacheMaxSize =
  withSystemTempDirectory "om-cc-size" $ \tmp -> do
    let load name body = do
          let path = tmp </> name
          TIO.writeFile path ("overlay-path = \"/tmp/ov\"\n" <> body)
          chmodConfig600 path
          loadConfig (Just path)
        key = "smoke-compile-cache-max-size"
    dflt <- assertRight "omitted" =<< load "d.toml" ""
    assertEq "omitted uses automatic sizing" CacheAuto (smokeCompileCacheMaxSize dflt)
    assertEq "default constant" defaultSmokeCompileCacheMaxSize (smokeCompileCacheMaxSize dflt)
    forM_ [("auto", CacheAuto), ("0", CacheBytes 0), ("13", CacheBytes 13), ("2kib", CacheBytes 2048), ("512MiB", CacheBytes (512 * 1024 * 1024)), ("24GiB", CacheBytes (24 * 1024 * 1024 * 1024))] $ \(val, expected) -> do
      set <- assertRight (T.unpack val) =<< load "s.toml" (key <> " = \"" <> val <> "\"\n")
      assertEq "size policy" expected (smokeCompileCacheMaxSize set)
    _ <- assertLeft "unquoted number" =<< load "number.toml" (key <> " = 12\n")
    forM_ [("lots", "lots"), ("neg", "-5MiB"), ("empty", ""), ("suffix", "3GB")] $ \(name, val) -> do
      err <- assertLeft (name <> " rejected") =<< load (name <> ".toml") (key <> " = \"" <> val <> "\"\n")
      case err of
        DecodeError msg -> assertTrue "error names the key" (key `T.isInfixOf` T.pack msg)
        other -> do
          hPutStrLn stderr $ "expected DecodeError, got " <> show other
          exitFailure

testConfigPriorityKeys :: IO ()
testConfigPriorityKeys =
  withSystemTempDirectory "om-priority" $ \tmp -> do
    let load name body = do
          let path = tmp </> name
          TIO.writeFile path ("overlay-path = \"/tmp/ov\"\n" <> body)
          chmodConfig600 path
          loadConfig (Just path)
        decodeErr label body expect = do
          err <- assertLeft label =<< load (label <> ".toml") body
          case err of
            DecodeError msg -> assertTrue (label <> " names " <> T.unpack expect) (expect `T.isInfixOf` T.pack msg)
            other -> do
              hPutStrLn stderr $ "expected DecodeError, got " <> show other
              exitFailure
    dflt <- assertRight "omitted" =<< load "d.toml" ""
    assertEq "unset" noPriorityRequest (configPriority dflt)
    set <- assertRight "valid keys" =<< load "s.toml" "nice = 10\nionice-class = \"best-effort\"\nionice-level = 5\n"
    assertEq "valid" (PriorityRequest (Just 10) (Just (IoBestEffortReq (Just 5)))) (configPriority set)
    idle <- assertRight "idle" =<< load "i.toml" "ionice-class = \"idle\"\n"
    assertEq "idle" (PriorityRequest Nothing (Just IoIdleReq)) (configPriority idle)
    decodeErr "nice-range" "nice = 25\n" "nice must be between 0 and 19"
    decodeErr "level-range" "ionice-level = 9\n" "ionice-level must be between 0 and 7"
    decodeErr "realtime" "ionice-class = \"realtime\"\n" "ionice-class must be idle or best-effort"
    decodeErr "idle-level" "ionice-class = \"idle\"\nionice-level = 3\n" "idle takes no ionice-level"

testConfigCountKeys :: IO ()
testConfigCountKeys =
  withSystemTempDirectory "om-counts" $ \tmp -> do
    let load name body = do
          let path = tmp </> name
          TIO.writeFile path ("overlay-path = \"/tmp/ov\"\n" <> body)
          chmodConfig600 path
          loadConfig (Just path)
        decodeErr label body key = do
          err <- assertLeft label =<< load (label <> ".toml") body
          case err of
            DecodeError msg -> assertTrue (label <> " names " <> key) (T.pack key `T.isInfixOf` T.pack msg)
            other -> do
              hPutStrLn stderr $ "expected DecodeError, got " <> show other
              exitFailure
    dflt <- assertRight "omitted" =<< load "d.toml" ""
    assertEq "unset" noCountSettings (configCounts dflt)
    set <- assertRight "all keys" =<< load "s.toml" "jobs = 1\nnet-jobs = 6\nmake-jobs = 3\nxz-threads = 12\n"
    assertEq "valid" (CountSettings (Just 1) (Just 6) (Just 3) (Just 12)) (configCounts set)
    one <- assertRight "one key" =<< load "o.toml" "net-jobs = 2\n"
    assertEq "others stay unset" noCountSettings {csNetJobs = Just 2} (configCounts one)
    forM_ ["jobs", "net-jobs", "make-jobs", "xz-threads"] $ \key -> do
      decodeErr (key <> "-zero") (T.pack key <> " = 0\n") key
      decodeErr (key <> "-negative") (T.pack key <> " = -3\n") key
      decodeErr (key <> "-string") (T.pack key <> " = \"four\"\n") key
      decodeErr (key <> "-float") (T.pack key <> " = 1.5\n") key

testConfigModeWrong :: IO ()
testConfigModeWrong =
  withSystemTempDirectory "om-cfg-mode" $ \tmp -> do
    let path = tmp </> "overlay-manager.toml"
    TIO.writeFile path "overlay-path = \"/tmp/ov\"\n"
    setFileMode path 0o644
    err <- assertLeft "0644 hard-fails" =<< loadConfig (Just path)
    case err of
      ConfigModeError p (Just mode) -> do
        assertEq "mode error path" path p
        assertEq "observed mode" 0o644 mode
        assertTrue "names 0600" ("0600" `T.isInfixOf` T.pack (configErrorMessage err))
      other -> do
        hPutStrLn stderr $ "expected ConfigModeError with observed mode, got " <> show other
        exitFailure

testConfigModeOk :: IO ()
testConfigModeOk =
  withSystemTempDirectory "om-cfg-0600" $ \tmp -> do
    let path = tmp </> "overlay-manager.toml"
    TIO.writeFile path "overlay-path = \"/tmp/ov\"\n"
    setFileMode path 0o600
    cfg <- assertRight "0600 loads" =<< loadConfig (Just path)
    assertEq "path loaded" "/tmp/ov" (overlayPath cfg)

-- | Parent mode @000@ makes @stat@ fail with a non-ENOENT error. Restore the
-- directory so temp cleanup can run. A privileged process that can still
-- @stat@ falls back to a symlink loop (also a non-ENOENT @stat@ failure).
testConfigModeUnreadable :: IO ()
testConfigModeUnreadable =
  withSystemTempDirectory "om-cfg-nostat" $ \tmp -> do
    let dir = tmp </> "hidden"
        path = dir </> "overlay-manager.toml"
    createDirectoryIfMissing True dir
    TIO.writeFile path "overlay-path = \"/tmp/ov\"\n"
    chmodConfig600 path
    denied <-
      bracket_
        (setFileMode dir 0o000)
        (setFileMode dir 0o700)
        (loadConfig (Just path))
    err <- case denied of
      Left e -> pure e
      Right _ -> do
        let a = tmp </> "loop-a"
            b = tmp </> "loop-b"
        createSymbolicLink b a
        createSymbolicLink a b
        assertLeft "unreadable mode (stat loop)" =<< loadConfig (Just a)
    case err of
      ConfigModeError _ _ ->
        assertTrue "names 0600" ("0600" `T.isInfixOf` T.pack (configErrorMessage err))
      other -> do
        hPutStrLn stderr $ "expected ConfigModeError for unreadable mode, got " <> show other
        exitFailure

testPlaintextGitHubTokenLoad :: IO ()
testPlaintextGitHubTokenLoad =
  withSystemTempDirectory "om-cfg-pat" $ \tmp -> do
    let path = tmp </> "c.toml"
        writeTok val = do
          TIO.writeFile path $
            "overlay-path = \"/tmp/ov\"\ngithub-token = \"" <> val <> "\"\n"
          chmodConfig600 path
    writeTok "ghp_classic"
    errGhp <- assertLeft "ghp hard-fails" =<< loadConfig (Just path)
    case errGhp of
      ConfigPlaintextGitHubToken p -> assertEq "path" path p
      other -> do
        hPutStrLn stderr $ "expected ConfigPlaintextGitHubToken for ghp_, got " <> show other
        exitFailure
    assertEq
      "secret not in message"
      False
      ("ghp_classic" `T.isInfixOf` T.pack (configErrorMessage errGhp))
    writeTok "github_pat_live"
    errPat <- assertLeft "pat hard-fails" =<< loadConfig (Just path)
    case errPat of
      ConfigPlaintextGitHubToken _ -> pure ()
      other -> do
        hPutStrLn stderr $ "expected ConfigPlaintextGitHubToken for github_pat_, got " <> show other
        exitFailure
    writeTok "mndz1.not-a-real-payload-but-prefix-ok"
    cfg <- assertRight "envelope loads" =<< loadConfig (Just path)
    assertTrue
      "keeps envelope"
      (maybe False ("mndz1." `T.isPrefixOf`) (githubToken cfg))
    writeTok "   "
    cfgBlank <- assertRight "whitespace omitted" =<< loadConfig (Just path)
    assertEq "blank token" Nothing (githubToken cfgBlank)
    writeTok "ghp_classic"
    withEnvVar "GITHUB_TOKEN" (Just "github_pat_env") $ do
      envErr <- assertLeft "env does not excuse" =<< loadConfig (Just path)
      case envErr of
        ConfigPlaintextGitHubToken _ -> pure ()
        other -> do
          hPutStrLn stderr $ "expected plaintext fail with env set, got " <> show other
          exitFailure
    allowed <-
      assertRight "allow plaintext for setter"
        =<< loadConfigAllowPlaintextToken (Just path)
    assertTrue "present" (isJust (githubToken allowed))
