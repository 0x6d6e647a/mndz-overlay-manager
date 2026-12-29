{-# LANGUAGE OverloadedStrings #-}

-- | Unit (and light Integration) coverage for npm / bun / cargo DepsAndAssets
-- builders via injectable Ops — no live registry or GitHub network.
module Test.Ecosystems (unitTests, integrationTests) where

import CLI.Jobs (PackSlot, newPackSlot)
import Control.Concurrent.Async (async, cancel, wait)
import Control.Concurrent.MVar
  ( newEmptyMVar,
    newMVar,
    putMVar,
    takeMVar,
    tryPutMVar,
  )
import Control.Exception (SomeException, bracket_, finally, throwIO, try)
import Control.Monad (forM_, unless, void, when)
import Data.ByteString qualified as BS
import Data.Foldable (for_)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (intercalate, isInfixOf, isPrefixOf)
import Data.Maybe (listToMaybe, mapMaybe)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Metrics.Container (productionCgroupRoots)
import Metrics.Core (noopMetrics)
import Process.Owner
import Process.Priority (defaultEffectivePriority)
import System.Directory
  ( Permissions (executable, readable, searchable, writable),
    copyFile,
    createDirectoryIfMissing,
    createFileLink,
    doesDirectoryExist,
    doesFileExist,
    emptyPermissions,
    getSymbolicLinkTarget,
    listDirectory,
    makeAbsolute,
    pathIsSymbolicLink,
    removePathForcibly,
    setPermissions,
  )
import System.Exit (ExitCode (..))
import System.FilePath (isAbsolute, takeDirectory, takeFileName, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Timeout (timeout)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.FakeTools (Fake (..), exec, gitClone, newFake, ok)
import Test.Owner (goneOwner, sampleLabelFlags, withForeignProcess)
import Test.Support
  ( fullyReleased,
    mkTestApplyEnv,
    nearlyFull,
    plentyOfSpace,
    unusedReleaseOps,
    unusedVendorOps,
  )
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Apply (ApplyEnv (..), mkEbuildRunner)
import Update.Bun.Cache
  ( BunCacheOps (..),
    BunCacheProgress (..),
    BunPackagingMode (..),
    BunProbe (..),
    buildBunDepsTarball,
    bunPackagingModeFor,
    bunVersionTooOldMessage,
    collectInstallTreeEntries,
    hostMeetsBunRequirement,
    mkBunCacheOps,
    parseBunProbeFromPackageJson,
    parseEnginesBunFromPackageJson,
    rewriteBunCacheSymlinks,
  )
import Update.Cargo.Crates
  ( CargoOps (..),
    CargoProgress (..),
    CargoResult (..),
    GitCheckout (..),
    RegistryPackage (..),
    V8GcsLinuxDists (..),
    buildCargoCratesTarball,
    cargoChecksumJson,
    crateTarballPrefix,
    cratesIoDownloadEndpoint,
    fetchAndUnpackCrate,
    gitCloneRecursiveSubmodules,
    gitLockConflict,
    harvestCloneFloor,
    harvestRegistryPackageRoots,
    harvestRustyV8Snapshot,
    mkCargoOps,
    packCratesTarball,
    packCratesTarballWith,
    parseGitCheckouts,
    parseRegistryPackages,
    parseV8DepsGcsLinux,
    parseV8RegistryPin,
    rustyV8ReleaseTag,
    rustyV8SnapshotBasename,
  )
import Update.Git (GitOps (..))
import Update.Go.Plan (PlanOps (..))
import Update.Go.Vendor
  ( VendorOps (..),
    VendorResult (..),
    buildVendorTarball,
    mkVendorOps,
    noopVendorProgress,
  )
import Update.Md5Cache
  ( EgencacheRequest (..),
    mkEgencacheRunner,
  )
import Update.Npm.Cache
  ( NpmCacheOps (..),
    NpmCacheProgress (..),
    buildNpmDepsTarball,
    hostMeetsNodeRequirement,
    mkNpmCacheOps,
    nodeVersionTooOldMessage,
    prepareNpmCacheForPack,
  )
import Update.Pack.XzTar
  ( hermeticTarArgs,
    isXzMagic,
    packTarXz,
    packTarXzAtomic,
    verifyXzFile,
    xzMagicPrefix,
    xzOptValue,
  )
import Update.Process
  ( CommandRunner,
    Measure (..),
    ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
    RemovalClock (..),
    plainTeardown,
    productionCommandRunner,
  )
import Update.Process.Docker
  ( MaterializeDockerCfg (..),
    MaterializeUnitRef (..),
    SweepKind (..),
    SweepResult (..),
    SweptItem (..),
    defaultMaterializeImage,
    materializeBuilderHome,
    materializeCreateArgs,
    materializeExecArgs,
    materializeSessionName,
    removeContainer,
    sweepStaleContainers,
    withUnitMaterializeSession,
    wrapMaterializeExecRequest,
  )
import Update.Sbcl.Deps
  ( SbclDepsOps (..),
    SbclDepsProgress (..),
    buildSbclDepsTarball,
    materializeFff,
    materializeHome,
    mkSbclDepsOps,
    parseSbclVersionFloor,
    qlotInstall,
    sanitizeQlotConfs,
    stripUnusedFffTrees,
  )
import Update.TempWorkspace (UnitDirs (..))
import Update.Types (CargoSource (..), PackageKey (..))
import Update.UpstreamFile (UpstreamFile (..))

unitTests :: TestTree
unitTests =
  testGroup
    "Ecosystems"
    [ testGroup
        "npm pure"
        [ testCase "hostMeetsNodeRequirement" testHostMeetsNodeRequirement,
          testCase "nodeVersionTooOldMessage" testNodeVersionTooOldMessage
        ],
      testGroup
        "bun pure"
        [ testCase "parseEnginesBunFromPackageJson" testParseEnginesBun,
          testCase "parseBunProbeFromPackageJson min vs exact" testParseBunProbe,
          testCase "engines.bun has at most three parts" (testBunVersionParts "" (\v -> "{\"engines\":{\"bun\":\"" <> v <> "\"}}") ["", "v", ">="]),
          testCase "packageManager has at most three parts" (testBunVersionParts "bun@" (\v -> "{\"packageManager\":\"" <> v <> "\"}") ["", "v"]),
          testCase "hostMeetsBunRequirement" testHostMeetsBunRequirement,
          testCase "bunVersionTooOldMessage" testBunVersionTooOldMessage,
          testCase "bunPackagingModeFor opencode vs others" testBunPackagingModeFor,
          testCase "collectInstallTreeEntries finds node_modules" testCollectInstallTreeEntries
        ],
      testGroup
        "cargo pure"
        [ testCase "crateTarballPrefix" testCrateTarballPrefix,
          testCase "harvestCloneFloor skips unrelated members" testHarvestCloneFloor,
          testCase "harvestCloneFloor rust-toolchain.toml channel" testHarvestCloneFloorToolchain,
          testCase "harvestCloneFloor with an undecidable target table" testHarvestCloneFloorUndecidable,
          testCase "harvestRegistryPackageRoots skips nested examples" testHarvestRegistryRoots,
          testCase "parseRegistryPackages fixtures" testParseRegistryPackages,
          testCase "parseV8RegistryPin and pack excludes git" testV8PinAndGitExcluded,
          testCase "harvestRustyV8Snapshot reuse vs clone" testHarvestRustyV8Snapshot,
          testCase "recursive submodule clone argv" testGitCloneRecursiveArgv,
          testCase "parse v8/DEPS GCS Linux_x64 objects" testParseV8DepsGcsLinux,
          testCase "cargoChecksumJson shape" testCargoChecksumJson
        ],
      testGroup
        "sbcl pure"
        [ testCase "parseSbclVersionFloor" testParseSbclVersionFloor,
          testCase "buildSbclDepsTarball success + progress" testSbclBuilderSuccess,
          testCase "buildSbclDepsTarball clone failure" testSbclBuilderCloneFail,
          testCase "sanitizeQlotConfs drops builder keys and /home/" testSanitizeQlotConfs,
          testCase "sanitizeQlotConfs leftover /home/ hard-fails" testSanitizeQlotConfsHomeLeftover,
          testCase "stripUnusedFffTrees omits plugin trees" testStripUnusedFffTrees,
          testCase "materializeFff smokes fff-c and strips unused" testMaterializeFffStripAndSmoke,
          testCase "materializeFff cargo smoke failure hard-fails" testMaterializeFffSmokeFail,
          testCase "qlotInstall argv is qlot on PATH" testQlotInstallArgv
        ],
      testGroup
        "too little free space after the clone"
        [ testCase "go" $ testNoSpace [] $ \slot run work out ->
            buildVendorTarball (mkVendorOps 1 slot run) {voFreeBytes = nearlyFull} noopVendorProgress "owner" "repo" "v" "1.0.0" Nothing work out "deps.tar.xz",
          testCase "bun" $ testNoSpace ["bun --version"] $ \slot run work out ->
            buildBunDepsTarball (mkBunCacheOps 1 slot run) {bcoFreeBytes = nearlyFull} noopBunProgress BunCache "owner" "repo" "v" "1.0.0" "1.2.0" work out "deps.tar.xz",
          -- Enough for another Bun package, whose rest needs 1.75 GiB.
          testCase "bun install tree" $ testNoSpace ["bun --version"] $ \slot run work out ->
            buildBunDepsTarball (mkBunCacheOps 1 slot run) {bcoFreeBytes = \_ -> pure (Right (3 * 1024 * 1024 * 1024))} noopBunProgress (InstallTree (\_ -> pure (Right "packages/cli"))) "owner" "repo" "v" "1.0.0" "1.2.0" work out "deps.tar.xz",
          testCase "cargo" $ testNoSpace [] $ \slot run work out ->
            buildCargoCratesTarball (mkCargoOps 1 1 slot run) {coFreeBytes = nearlyFull} noopCargoProgress "owner" "repo" "v" "1.0.0" Nothing Nothing CargoGitTag "" Nothing False (PackageKey "test/pkg") Nothing "pkg" work out "deps.tar.xz",
          testCase "sbcl" $ testNoSpace [] $ \slot run work out ->
            buildSbclDepsTarball (mkSbclDepsOps 1 slot run) {sdoFreeBytes = nearlyFull} noopSbclProgress "owner" "repo" "v" "1.0.0" work out "deps.tar.xz"
        ],
      testGroup
        "npm builder"
        [ testCase "buildNpmDepsTarball success + progress" testNpmBuilderSuccess,
          testCase "buildNpmDepsTarball host too old" testNpmBuilderHostTooOld,
          testCase "buildNpmDepsTarball pack failure" testNpmBuilderPackFail,
          testCase "npm pack omits _logs and _update-notifier" testNpmPackOmitsLogs
        ],
      testGroup
        "bun builder"
        [ testCase "buildBunDepsTarball BunCache success + progress" testBunBuilderSuccess,
          testCase "buildBunDepsTarball InstallTree packs node_modules" testBunBuilderInstallTree,
          testCase "buildBunDepsTarball InstallTree empty tree fails" testBunBuilderInstallTreeEmpty,
          testCase "buildBunDepsTarball host too old" testBunBuilderHostTooOld,
          testCase "buildBunDepsTarball gates on minimum not exact pin" testBunBuilderGatesOnMinimum,
          testCase "buildBunDepsTarball missing lock" testBunBuilderMissingLock,
          testCase "buildBunDepsTarball install failure" testBunBuilderInstallFail,
          testCase "BunCache rewrite unscoped and scoped alias symlinks" testBunCacheRewriteSymlinks,
          testCase "BunCache leftover absolute symlink hard-fails" testBunCacheAbsoluteLeftover
        ],
      testGroup
        "cargo builder"
        [ testCase "Storytold committed lock conflicts" testStorytoldLockConflicts,
          testCase "Cargo git source selectors use the commit fragment" testCargoLockSelectors,
          testCase "GitTag generated conflict stops before pack and uses pinned commit" testCargoLiteralStopsPack,
          testCase "Codex filters a target-only conflict before validation" testCargoLiteralCodexFilter,
          testCase "buildCargoCratesTarball success + progress" testCargoBuilderSuccess,
          testCase "buildCargoCratesTarball vendors git crates for craft apps only" testCargoBuilderCraftVendoring,
          testCase "clone harvest ignores benches and xtask" testCargoCloneHarvestIgnoresBenches,
          testCase "registry harvest raises build floor" testCargoRegistryHarvestRaisesFloor,
          testCase "buildCargoCratesTarball clone failure" testCargoBuilderCloneFail,
          testCase "buildCargoCratesTarball missing Cargo.lock" testCargoBuilderMissingLock,
          testCase "GenerateLock missing lock generates then packs" testGenerateLockMissingThenPacks,
          testCase "GenerateLock existing lock is not regenerated" testGenerateLockKeepsExisting,
          testCase "GenerateLock generate failure does not pack" testGenerateLockFailureSkipsPack,
          testCase "GenerateLock cargo generate-lockfile argv" testGenerateLockfileCommand,
          testCase "buildCargoCratesTarball pycargo failure" testCargoBuilderPycargoFail,
          testCase "buildCargoCratesTarball pack failure" testCargoBuilderPackFail,
          testCase "packCratesTarball tiny fixture" testPackCratesTarballFixture,
          testCase "packCratesTarball missing crate" testPackCratesTarballMissingCrate,
          testCase "packCratesTarball records XZ_OPT and -J / .xz temp" testPackCratesTarballXzArgv,
          testCase "crate staging progress then crates pack" testCargoStagingProgress,
          testCase "crate staging lists missing crates before extract" testCrateStagingMissingListed,
          testCase "crate staging one invocation uses jobs" testCrateStagingOneInvocation,
          testCase "crate staging reports every extract failure" testCrateStagingReportsEveryFailure,
          testCase "crate staging no directory" testCrateStagingNoDirectory,
          testCase "crate staging invocation failure" testCrateStagingInvocationFailure,
          testCase "crate staging archive independent of extract order" testCrateStagingArchiveOrder,
          testCase "crate staging failure log" testCrateStagingFailureLog,
          testCase "crate staging unwritable log" testCrateStagingUnwritableLog,
          testCase "crate staging progress none" testCrateStagingProgressNone,
          testCase "CratesIo lane op sequence" testCargoCratesIoLaneOps,
          testCase "GitTag lane op sequence unchanged" testCargoGitTagLaneOps,
          testCase "fetchAndUnpackCrate edges" testFetchUnpackCrateEdges,
          testCase "CratesIo fixture lock pack" testCargoCratesIoFixtureLockPack
        ],
      testGroup
        "xz pack helpers"
        [ testCase "verifyXzFile rejects plain tar, accepts xz magic" testVerifyXzFile,
          testCase "packTarXzAtomic temp path is not bare .tmp" testPackTarXzAtomicTempSuffix,
          testCase "xzOptValue block size when threads exceed 1" testXzOptValue,
          testCase "packTarXz hermetic owners and XZ_OPT -T1 -9e" testPackTarXzHermetic,
          testCase "packTarXz hermetic XZ_OPT --block-size=64MiB at 2 threads" testPackTarXzTwoThreads,
          testCase "packTarXz XZ_OPT -T4 -9e --block-size=64MiB keeps hermetic flags" testPackTarXzFourThreads,
          testCase "packTarXz runs one tar at a time" testPackTarXzOneAtATime,
          testCase "packTarXz releases the slot when tar fails" testPackTarXzFailureReleasesSlot
        ],
      testGroup
        "production CommandRunner adapters"
        [ testCase "npm mk path success + failure" testNpmMkCommandRunner,
          testCase "bun mk path success + failure" testBunMkCommandRunner,
          testCase "bun install covers other architectures" testBunInstallPlatforms,
          testCase "vendor mk path success + failure" testVendorMkCommandRunner,
          testCase "cargo mk path success + failure" testCargoMkCommandRunner,
          testCase "pycargoFailureSummary" pycargoFailureSummary,
          testCase "ebuild/egencache mk runners" testSimpleRunnersMk,
          testCase "docker create binds unit work/out not run root" testDockerCreateArgs,
          testCase "docker exec go version keeps GOMODCACHE strips secrets" testDockerExecGoVersion,
          testCase "session name sanitizes slash and includes labels" testDockerSessionNameAndLabels,
          testCase "withUnitMaterializeSession create/start/exec/rm bracket" testDockerSessionBracket,
          testCase "session create failure is Left and does not exec" testDockerSessionCreateFail,
          testCase "session configuration failure removes override container" testDockerSessionSetupFail,
          testCase "exec into a dead session hard-fails without a new create" testDockerSessionDeadExec,
          testCase "sequential unit sessions are two create/rm pairs" testDockerSequentialSessions,
          testCase "sweep keeps live owners and removes the rest" testDockerSweep,
          testCase "sweep goes on after a failed removal" testDockerSweepFailures,
          testCase "removal is confirmed by the listing after an error" testConfirmedRemoval
        ]
    ]

integrationTests :: TestTree
integrationTests =
  testGroup
    "Ecosystems"
    [ testCase "ApplyEnv carries injectable eco ops" testApplyEnvFakeEcoOps
    ]

------------------------------------------------------------------------
-- Pure helpers
------------------------------------------------------------------------

testHostMeetsNodeRequirement :: IO ()
testHostMeetsNodeRequirement = do
  assertEq "equal ok" (Just True) (hostMeetsNodeRequirement "20.19.0" "20.19.0")
  assertEq "newer ok" (Just True) (hostMeetsNodeRequirement "22.0.0" "20.19.0")
  assertEq "older fail" (Just False) (hostMeetsNodeRequirement "18.0.0" "20.19.0")
  assertEq "garbage" Nothing (hostMeetsNodeRequirement "not-a-ver" "20.19.0")

testNodeVersionTooOldMessage :: IO ()
testNodeVersionTooOldMessage = do
  let msg = nodeVersionTooOldMessage "18.0.0" "20.19.0"
  assertTrue "names host" ("18.0.0" `T.isInfixOf` msg)
  assertTrue "names required" ("20.19.0" `T.isInfixOf` msg)
  assertTrue "mentions Node" ("Node" `T.isInfixOf` msg)

testParseEnginesBun :: IO ()
testParseEnginesBun = do
  assertEq
    "bare engines.bun"
    (Just "1.2.3")
    (parseEnginesBunFromPackageJson "{\"engines\":{\"bun\":\"1.2.3\"}}")
  assertEq
    ">= engines.bun"
    (Just "1.2.3")
    (parseEnginesBunFromPackageJson "{\"engines\":{\"bun\":\">=1.2.3\"}}")
  assertEq
    "packageManager fallback"
    (Just "1.3.14")
    (parseEnginesBunFromPackageJson "{\"packageManager\":\"bun@1.3.14\"}")
  assertEq
    "packageManager with build metadata"
    (Just "1.3.14")
    (parseEnginesBunFromPackageJson "{\"packageManager\":\"bun@1.3.14+sha512.abc\"}")
  assertEq
    "engines.bun wins over packageManager"
    (Just "1.2.0")
    ( parseEnginesBunFromPackageJson
        "{\"engines\":{\"bun\":\">=1.2.0\"},\"packageManager\":\"bun@1.3.14\"}"
    )
  assertEq
    "missing both"
    Nothing
    (parseEnginesBunFromPackageJson "{\"name\":\"x\"}")
  assertEq
    "invalid json"
    Nothing
    (parseEnginesBunFromPackageJson "not-json")
  assertEq
    "caret engines.bun is unparseable"
    Nothing
    (parseEnginesBunFromPackageJson "{\"engines\":{\"bun\":\"^1.2.3\"}}")
  assertEq
    "star engines falls through without packageManager"
    Nothing
    (parseEnginesBunFromPackageJson "{\"engines\":{\"bun\":\"*\"}}")
  assertEq
    "star engines falls through to packageManager"
    (Just "1.3.14")
    ( parseEnginesBunFromPackageJson
        "{\"engines\":{\"bun\":\"*\"},\"packageManager\":\"bun@1.3.14\"}"
    )

-- | Bun versions have three parts, so four are something else.
testBunVersionParts :: T.Text -> (T.Text -> T.Text) -> [T.Text] -> IO ()
testBunVersionParts name file prefixes =
  for_ prefixes $ \prefix -> do
    let minimumOf v = parseEnginesBunFromPackageJson (file (name <> prefix <> v))
    assertEq (T.unpack prefix <> "1.2.3") (Just "1.2.3") (minimumOf "1.2.3")
    assertEq (T.unpack prefix <> "1.2.3.4") Nothing (minimumOf "1.2.3.4")

testParseBunProbe :: IO ()
testParseBunProbe = do
  assertEq
    "ralph-style >= is minimum only"
    (Just (BunProbe "1.3.6" Nothing))
    (parseBunProbeFromPackageJson "{\"engines\":{\"bun\":\">=1.3.6\"}}")
  assertEq
    "opencode packageManager is min and exact"
    (Just (BunProbe "1.3.14" (Just "1.3.14")))
    (parseBunProbeFromPackageJson "{\"packageManager\":\"bun@1.3.14\"}")
  assertEq
    "engines floor plus packageManager exact"
    (Just (BunProbe "1.2.0" (Just "1.3.14")))
    ( parseBunProbeFromPackageJson
        "{\"engines\":{\"bun\":\">=1.2.0\"},\"packageManager\":\"bun@1.3.14\"}"
    )

testHostMeetsBunRequirement :: IO ()
testHostMeetsBunRequirement = do
  assertEq "equal ok" (Just True) (hostMeetsBunRequirement "1.2.3" "1.2.3")
  assertEq "newer ok" (Just True) (hostMeetsBunRequirement "1.3.0" "1.2.3")
  assertEq "older fail" (Just False) (hostMeetsBunRequirement "1.0.0" "1.2.3")
  assertEq "garbage" Nothing (hostMeetsBunRequirement "x" "1.2.3")

testBunVersionTooOldMessage :: IO ()
testBunVersionTooOldMessage = do
  let msg = bunVersionTooOldMessage "1.0.0" "1.2.3"
  assertTrue "names host" ("1.0.0" `T.isInfixOf` msg)
  assertTrue "names required" ("1.2.3" `T.isInfixOf` msg)
  assertTrue "mentions Bun" ("Bun" `T.isInfixOf` msg)

testBunPackagingModeFor :: IO ()
testBunPackagingModeFor = do
  assertEq
    "opencode is InstallTree"
    (InstallTree ())
    (bunPackagingModeFor (PackageKey "dev-util/opencode"))
  assertEq
    "ralph-tui is BunCache"
    BunCache
    (bunPackagingModeFor (PackageKey "dev-util/ralph-tui"))
  assertEq
    "unknown bun package defaults to BunCache"
    BunCache
    (bunPackagingModeFor (PackageKey "dev-util/other-bun-pkg"))

testCollectInstallTreeEntries :: IO ()
testCollectInstallTreeEntries =
  withSystemTempDirectory "mndz-install-tree-" $ \root -> do
    createDirectoryIfMissing True (root </> "node_modules" </> "pkg")
    createDirectoryIfMissing
      True
      (root </> "packages" </> "opencode" </> "node_modules" </> "dep")
    -- Nested under node_modules must not appear as a separate entry.
    createDirectoryIfMissing
      True
      (root </> "node_modules" </> "pkg" </> "node_modules" </> "nested")
    entries <- collectInstallTreeEntries root
    assertEq
      "top-level install-tree members only"
      ["node_modules", "packages/opencode/node_modules"]
      entries
    createDirectoryIfMissing True (root </> "empty")
    emptyEntries <- collectInstallTreeEntries (root </> "empty")
    assertEq "no node_modules" ([] :: [FilePath]) emptyEntries

testCrateTarballPrefix :: IO ()
testCrateTarballPrefix =
  assertEq "cargo.eclass prefix" "cargo_home/gentoo" crateTarballPrefix

testParseSbclVersionFloor :: IO ()
testParseSbclVersionFloor = do
  assertEq "plain" (Just "2.6.4") (parseSbclVersionFloor "2.6.4")
  assertEq "trim" (Just "2.6.4") (parseSbclVersionFloor "  2.6.4\n")
  assertEq "empty" Nothing (parseSbclVersionFloor "")
  assertEq "garbage" Nothing (parseSbclVersionFloor "not-a-version")
  assertEq "v prefix rejected" Nothing (parseSbclVersionFloor "v2.6.4")

-- | The builder runs these commands and the clone, and then refuses. The uv
-- and pdm builders have the same test next to their other tests.
testNoSpace :: [T.Text] -> (PackSlot -> CommandRunner -> FilePath -> FilePath -> IO (Either T.Text a)) -> IO ()
testNoSpace before build =
  withSystemTempDirectory "no-space" $ \tmp -> do
    slot <- newPackSlot
    let work = tmp </> "work"
        out = tmp </> "out"
        bun req = case exec req of
          Just ("bun", ["--version"]) -> Just (pure (ok "1.2.0\n"))
          _ -> Nothing
    fake <- newFake [(work, "WORK")] Nothing [gitClone [("README.md", "text")], bun]
    result <- build slot (fkRun fake) work out
    case result of
      Right _ -> assertFailure "expected a refusal"
      Left err -> assertTrue (show err) ("work tree after clone exceeds free temp space: " `T.isPrefixOf` err)
    assertEq "nothing after the clone" (before <> ["git clone --depth 1 --branch v1.0.0 https://github.com/owner/repo.git WORK/src"]) =<< fkLog fake
    assertEq "no archive" [] =<< listDirectory out

noopSbclProgress :: SbclDepsProgress
noopSbclProgress =
  SbclDepsProgress
    { sdpOnCloneStart = pure (),
      sdpOnCloneDone = pure (),
      sdpOnQlotStart = pure (),
      sdpOnQlotDone = pure (),
      sdpOnFffStart = pure (),
      sdpOnFffDone = pure (),
      sdpOnCompressStart = pure (),
      sdpOnCompressDone = pure ()
    }

fakeSbclSuccessOps :: FilePath -> SbclDepsOps
fakeSbclSuccessOps _tarballPath =
  SbclDepsOps
    { sdoClone = \_ _ dest -> do
        createDirectoryIfMissing True dest
        TIO.writeFile (dest </> "qlfile") "qlot\n"
        TIO.writeFile (dest </> "qlfile.lock") "lock\n"
        createDirectoryIfMissing True (dest </> "native" </> "fff")
        TIO.writeFile (dest </> "native" </> "fff" </> "commit") "abc\n"
        pure (Right ()),
      sdoQlotInstall = \_ -> pure (Right ()),
      sdoCopyQlot = \_ stage -> do
        createDirectoryIfMissing True (stage </> ".qlot")
        TIO.writeFile (stage </> ".qlot" </> "marker") "ok\n"
        pure (Right ()),
      sdoMaterializeFff = \_ stage -> do
        createDirectoryIfMissing True (stage </> "fff" </> "vendor")
        pure (Right ()),
      sdoPackTarball = \_ outPath -> do
        TIO.writeFile outPath "fake-deps-tarball\n"
        pure (Right ()),
      sdoFreeBytes = plentyOfSpace
    }

testSbclBuilderSuccess :: IO ()
testSbclBuilderSuccess =
  withSystemTempDirectory "mndz-sbcl-build-" $ \tmp -> do
    steps <- newIORef (0 :: Int)
    let progress =
          SbclDepsProgress
            { sdpOnCloneStart = pure (),
              sdpOnCloneDone = atomicModifyIORef' steps (\n -> (n + 1, ())),
              sdpOnQlotStart = pure (),
              sdpOnQlotDone = atomicModifyIORef' steps (\n -> (n + 1, ())),
              sdpOnFffStart = pure (),
              sdpOnFffDone = atomicModifyIORef' steps (\n -> (n + 1, ())),
              sdpOnCompressStart = pure (),
              sdpOnCompressDone = atomicModifyIORef' steps (\n -> (n + 1, ()))
            }
        outDir = tmp </> "out"
        name = "autolith-0.18.0-deps.tar.xz"
    path <-
      assertRight "sbcl build"
        =<< buildSbclDepsTarball
          (fakeSbclSuccessOps (outDir </> name))
          progress
          "luciusmagn"
          "autolith"
          "v"
          "0.18.0"
          outDir
          outDir
          name
    assertTrue "tarball exists" =<< doesFileExist path
    n <- readIORef steps
    assertEq "progress callbacks" 4 n

testSbclBuilderCloneFail :: IO ()
testSbclBuilderCloneFail =
  withSystemTempDirectory "mndz-sbcl-fail-" $ \tmp -> do
    let ops =
          (fakeSbclSuccessOps (tmp </> "x"))
            { sdoClone = \_ _ _ -> pure (Left "clone boom")
            }
    err <-
      assertLeft "clone fail"
        =<< buildSbclDepsTarball
          ops
          noopSbclProgress
          "o"
          "r"
          "v"
          "0.1.0"
          tmp
          tmp
          "x-deps.tar.xz"
    assertTrue "clone err" ("clone boom" `T.isInfixOf` err)

testHarvestCloneFloor :: IO ()
testHarvestCloneFloor =
  withSystemTempDirectory "mndz-cargo-clone-h-" $ \root -> do
    createDirectoryIfMissing True (root </> "cli")
    createDirectoryIfMissing True (root </> "lib")
    createDirectoryIfMissing True (root </> "benches" </> "shadows")
    createDirectoryIfMissing True (root </> "xtask")
    TIO.writeFile
      (root </> "Cargo.toml")
      "[workspace]\nmembers = [\"cli\", \"lib\", \"benches/shadows\", \"xtask\"]\n[workspace.package]\nrust-version = \"1.91\"\n"
    TIO.writeFile
      (root </> "cli" </> "Cargo.toml")
      "[package]\nname = \"usage\"\nrust-version.workspace = true\n[dependencies]\nlib = { path = \"../lib\" }\n"
    TIO.writeFile
      (root </> "lib" </> "Cargo.toml")
      "[package]\nname = \"lib\"\nrust-version = \"1.91\"\n"
    TIO.writeFile
      (root </> "benches" </> "shadows" </> "Cargo.toml")
      "[package]\nname = \"shadows\"\nrust-version = \"1.99\"\n"
    TIO.writeFile
      (root </> "xtask" </> "Cargo.toml")
      "[package]\nname = \"xtask\"\nrust-version = \"1.99\"\n"
    m <-
      assertRight "clone harvest"
        =<< harvestCloneFloor root (Just "cli") Nothing
    assertEq "path closure 1.91 not benches/xtask" (Just "1.91.0") m
    miss <-
      assertLeft "missing clone"
        =<< harvestCloneFloor (root </> "missing") Nothing Nothing
    assertTrue
      "missing clone is incomplete"
      ("not found" `T.isInfixOf` miss || "incomplete" `T.isInfixOf` miss)

testHarvestCloneFloorToolchain :: IO ()
testHarvestCloneFloorToolchain =
  withSystemTempDirectory "mndz-cargo-toolchain-" $ \root -> do
    let ws = root </> "codex-rs"
    createDirectoryIfMissing True (ws </> "cli")
    TIO.writeFile
      (ws </> "cli" </> "Cargo.toml")
      "[package]\nname = \"codex-cli\"\nversion = \"0.153.3\"\n"
    TIO.writeFile
      (ws </> "Cargo.toml")
      "[workspace]\nmembers = [\"cli\"]\n"
    TIO.writeFile
      (ws </> "rust-toolchain.toml")
      "[toolchain]\nchannel = \"1.95.0\"\n"
    dotted <-
      assertRight "dotted channel"
        =<< harvestCloneFloor ws (Just "cli") Nothing
    assertEq "channel 1.95.0" (Just "1.95.0") dotted
    let stableRoot = root </> "stable"
    createDirectoryIfMissing True stableRoot
    TIO.writeFile
      (stableRoot </> "Cargo.toml")
      "[package]\nname = \"p\"\nversion = \"1.0.0\"\n"
    TIO.writeFile
      (stableRoot </> "rust-toolchain.toml")
      "[toolchain]\nchannel = \"stable\"\n"
    stable <-
      assertRight "stable channel"
        =<< harvestCloneFloor stableRoot Nothing Nothing
    assertEq "stable does not invent a floor" Nothing stable

-- | mise's @mimalloc@ table: the condition is unknown, the crate is not local.
testHarvestCloneFloorUndecidable :: IO ()
testHarvestCloneFloorUndecidable =
  withSystemTempDirectory "mndz-cargo-undecidable-" $ \root -> do
    let manifest dep =
          T.unlines
            [ "[package]",
              "name = \"mise\"",
              "rust-version = \"1.97\"",
              "[target.'cfg(all(target_env = \"musl\", target_pointer_width = \"64\"))'.dependencies]",
              dep
            ]
    TIO.writeFile (root </> "Cargo.toml") (manifest "mimalloc = { version = \"0.1\", default-features = false }")
    assertEq "floor of the clone" (Right (Just "1.97.0")) =<< harvestCloneFloor root Nothing Nothing
    TIO.writeFile (root </> "Cargo.toml") (manifest "alloc = { path = \"alloc\" }")
    err <- assertLeft "local crate" =<< harvestCloneFloor root Nothing Nothing
    assertTrue "names the condition" ("cannot evaluate cfg(all(target_env" `T.isInfixOf` err)

testV8PinAndGitExcluded :: IO ()
testV8PinAndGitExcluded = do
  let hkLock =
        T.unlines
          [ "[[package]]",
            "name = \"serde\"",
            "version = \"1.0.200\"",
            "source = \"registry+https://github.com/rust-lang/crates.io-index\"",
            "checksum = \"abc123\""
          ]
      codexLock =
        T.unlines
          [ "[[package]]",
            "name = \"v8\"",
            "version = \"150.4.0\"",
            "source = \"registry+https://github.com/rust-lang/crates.io-index\"",
            "checksum = \"v8sum\"",
            "",
            "[[package]]",
            "name = \"mxc\"",
            "version = \"0.1.0\"",
            "source = \"git+https://github.com/microsoft/mxc?rev=def\""
          ]
  assertEq "hk has no v8 pin" Nothing (parseV8RegistryPin hkLock)
  assertEq "codex v8 pin" (Just "150.4.0") (parseV8RegistryPin codexLock)
  case parseRegistryPackages codexLock of
    Left err -> assertFailure ("parse lock: " <> T.unpack err)
    Right pkgs -> do
      assertTrue "includes registry v8" (any (\p -> rpName p == "v8" && rpVersion p == "150.4.0") pkgs)
      assertTrue "excludes git mxc" (not (any (\p -> rpName p == "mxc") pkgs))
  assertEq "snapshot basename" "rusty-v8-150.4.0-with-submodules.tar.xz" (rustyV8SnapshotBasename "150.4.0")
  assertEq "release tag" "rusty-v8-150.4.0" (rustyV8ReleaseTag "150.4.0")

testHarvestRustyV8Snapshot :: IO ()
testHarvestRustyV8Snapshot =
  withSystemTempDirectory "mndz-rusty-v8-" $ \tmp -> do
    cloneCalls <- newIORef (0 :: Int)
    let work = tmp </> "work"
        out = tmp </> "out"
        reusePath = tmp </> "reuse.tar.xz"
        cloneFn _url _tag dest = do
          atomicModifyIORef' cloneCalls (\n -> (n + 1, ()))
          createDirectoryIfMissing True dest
          TIO.writeFile (dest </> "README.md") "rusty_v8\n"
          pure (Right ())
        packFn _src dest = do
          createDirectoryIfMissing True (takeDirectory dest)
          TIO.writeFile dest "snapshot\n"
          pure (Right ())
    TIO.writeFile reusePath "existing\n"
    reused <-
      assertRight "reuse"
        =<< harvestRustyV8Snapshot cloneFn packFn (Just reusePath) "150.4.0" work out
    assertEq "reuse path" reusePath reused
    n0 <- readIORef cloneCalls
    assertEq "reuse does not clone" 0 n0
    harvested <-
      assertRight "harvest"
        =<< harvestRustyV8Snapshot cloneFn packFn Nothing "150.5.0" work out
    n1 <- readIORef cloneCalls
    assertEq "missing pin clones" 1 n1
    assertTrue
      "harvested basename"
      ("rusty-v8-150.5.0-with-submodules.tar.xz" `T.isSuffixOf` T.pack harvested)

testGitCloneRecursiveArgv :: IO ()
testGitCloneRecursiveArgv = do
  argsRef <- newIORef ([] :: [String])
  let run req = do
        case prMode req of
          ExecCmd "git" args -> atomicModifyIORef' argsRef (const (args, ()))
          _ -> pure ()
        pure
          ProcessResult
            { prExitCode = ExitSuccess,
              prStdout = "",
              prStderr = ""
            }
  void $
    assertRight "clone"
      =<< gitCloneRecursiveSubmodules
        run
        "https://github.com/denoland/rusty_v8"
        "v150.5.0"
        "/tmp/rusty_v8"
  args <- readIORef argsRef
  assertEq
    "clone argv"
    [ "clone",
      "--recurse-submodules",
      "--depth",
      "1",
      "--branch",
      "v150.5.0",
      "https://github.com/denoland/rusty_v8",
      "/tmp/rusty_v8"
    ]
    args

v8Deps15040Excerpt :: T.Text
v8Deps15040Excerpt =
  T.unlines
    [ "vars = {",
      "}",
      "deps = {",
      "  'third_party/llvm-build/Release+Asserts': {",
      "    'dep_type': 'gcs',",
      "    'bucket': 'chromium-browser-clang',",
      "    'objects': [",
      "      {",
      "        'object_name': 'Linux_x64/clang-llvmorg-23-init-10931-g20b6ec66-11.tar.xz',",
      "        'sha256sum': 'abc',",
      "        'size_bytes': 1,",
      "        'generation': 1,",
      "        'condition': 'host_os == \"linux\"',",
      "      },",
      "      {",
      "        'object_name': 'Linux_x64/clang-tidy-llvmorg-23-init-10931-g20b6ec66-11.tar.xz',",
      "        'sha256sum': 'def',",
      "        'size_bytes': 1,",
      "        'generation': 1,",
      "        'condition': 'host_os == \"linux\"',",
      "      },",
      "      {",
      "        'object_name': 'Linux_x64/llvmobjdump-llvmorg-23-init-10931-g20b6ec66-11.tar.xz',",
      "        'sha256sum': 'ghi',",
      "        'size_bytes': 1,",
      "        'generation': 1,",
      "        'condition': 'host_os == \"linux\"',",
      "      },",
      "      {",
      "        'object_name': 'Mac/clang-llvmorg-23-init-10931-g20b6ec66-11.tar.xz',",
      "        'sha256sum': 'jkl',",
      "        'size_bytes': 1,",
      "        'generation': 1,",
      "        'condition': 'host_os == \"mac\" and host_cpu == \"x64\"',",
      "      },",
      "    ],",
      "  },",
      "  'third_party/rust-toolchain': {",
      "    'dep_type': 'gcs',",
      "    'bucket': 'chromium-browser-clang',",
      "    'objects': [",
      "      {",
      "        'object_name': 'Linux_x64/rust-toolchain-4c4205163abcbd08948b3efab796c543ba1ea687-4-llvmorg-23-init-10931-g20b6ec66.tar.xz',",
      "        'sha256sum': 'mno',",
      "        'size_bytes': 1,",
      "        'generation': 1,",
      "        'condition': 'host_os == \"linux\"',",
      "      },",
      "      {",
      "        'object_name': 'Mac/rust-toolchain-4c4205163abcbd08948b3efab796c543ba1ea687-4-llvmorg-23-init-10931-g20b6ec66.tar.xz',",
      "        'sha256sum': 'pqr',",
      "        'size_bytes': 1,",
      "        'generation': 1,",
      "        'condition': 'host_os == \"mac\" and host_cpu == \"x64\"',",
      "      },",
      "    ],",
      "  },",
      "}"
    ]

testParseV8DepsGcsLinux :: IO ()
testParseV8DepsGcsLinux = do
  dists <-
    case parseV8DepsGcsLinux v8Deps15040Excerpt of
      Left err -> assertFailure ("parse 150.4.0 DEPS: " <> T.unpack err)
      Right d -> pure d
  assertEq
    "clang"
    "clang-llvmorg-23-init-10931-g20b6ec66-11.tar.xz"
    (v8ClangDist dists)
  assertEq
    "rust-toolchain"
    "rust-toolchain-4c4205163abcbd08948b3efab796c543ba1ea687-4-llvmorg-23-init-10931-g20b6ec66.tar.xz"
    (v8RustTcDist dists)
  case parseV8DepsGcsLinux (T.replace "'dep_type': 'gcs'" "'dep_type': 'cipd'" v8Deps15040Excerpt) of
    Left err -> assertTrue "non-gcs" ("non-GCS" `T.isInfixOf` err)
    Right _ -> assertFailure "expected non-GCS failure"
  let missingClang =
        T.replace
          "Linux_x64/clang-llvmorg-23-init-10931-g20b6ec66-11.tar.xz"
          "Linux_x64/not-clang.tar.xz"
          v8Deps15040Excerpt
  case parseV8DepsGcsLinux missingClang of
    Left err -> assertTrue "missing keep-set" ("no unique" `T.isInfixOf` err)
    Right _ -> assertFailure "expected missing clang object"
  let dupClang =
        T.replace
          "Linux_x64/clang-tidy-llvmorg-23-init-10931-g20b6ec66-11.tar.xz"
          "Linux_x64/clang-llvmorg-23-init-dup.tar.xz"
          v8Deps15040Excerpt
  case parseV8DepsGcsLinux dupClang of
    Left err -> assertTrue "duplicate keep-set" ("duplicate" `T.isInfixOf` err)
    Right _ -> assertFailure "expected duplicate clang objects"
  case parseV8DepsGcsLinux "deps = {}\n" of
    Left err -> assertTrue "missing key" ("missing DEPS key" `T.isInfixOf` err)
    Right _ -> assertFailure "expected missing block"

testHarvestRegistryRoots :: IO ()
testHarvestRegistryRoots =
  withSystemTempDirectory "mndz-reg-harvest-" $ \root -> do
    let kdl = root </> "kdl-6.7.1"
        nested = kdl </> "examples" </> "fixture"
    createDirectoryIfMissing True nested
    TIO.writeFile
      (kdl </> "Cargo.toml")
      "[package]\nname = \"kdl\"\nrust-version = \"1.95\"\n"
    TIO.writeFile
      (nested </> "Cargo.toml")
      "[package]\nname = \"ex\"\nrust-version = \"1.99\"\n"
    m <- assertRight "registry harvest" =<< harvestRegistryPackageRoots root
    assertEq "package root 1.95 not nested 1.99" (Just "1.95.0") m

testParseRegistryPackages :: IO ()
testParseRegistryPackages = do
  let lock =
        T.unlines
          [ "# This file is automatically @generated by Cargo.",
            "version = 4",
            "",
            "[[package]]",
            "name = \"serde\"",
            "version = \"1.0.200\"",
            "source = \"registry+https://github.com/rust-lang/crates.io-index\"",
            "checksum = \"abc123\"",
            "dependencies = [",
            " \"serde_derive\",",
            "]",
            "",
            "[[package]]",
            "name = \"local-pkg\"",
            "version = \"0.1.0\"",
            "",
            "[[package]]",
            "name = \"git-dep\"",
            "version = \"0.2.0\"",
            "source = \"git+https://github.com/example/git-dep?rev=deadbeef\"",
            "",
            "[[package]]",
            "name = \"bytes\"",
            "version = \"1.6.0\"",
            "source = \"registry+https://github.com/rust-lang/crates.io-index\"",
            "checksum = \"def456\"",
            "",
            "[[package]]",
            "name = \"no-checksum\"",
            "version = \"1.0.0\"",
            "source = \"registry+https://github.com/rust-lang/crates.io-index\""
          ]
  case parseRegistryPackages lock of
    Left err -> assertTrue ("unexpected parse error: " <> T.unpack err) False
    Right pkgs -> do
      assertEq
        "two registry packages with checksums"
        [ RegistryPackage "serde" "1.0.200" "abc123",
          RegistryPackage "bytes" "1.6.0" "def456"
        ]
        pkgs
  case parseRegistryPackages "" of
    Left err -> assertTrue ("empty lock err: " <> T.unpack err) False
    Right pkgs -> assertEq "empty lock" [] pkgs

testCargoChecksumJson :: IO ()
testCargoChecksumJson =
  assertEq
    "checksum json"
    "{\"package\":\"abc123\",\"files\":{}}"
    (cargoChecksumJson "abc123")

------------------------------------------------------------------------
-- Progress helpers
------------------------------------------------------------------------

noopNpmProgress :: NpmCacheProgress
noopNpmProgress =
  NpmCacheProgress
    { ncpOnPackStart = pure (),
      ncpOnPackDone = pure (),
      ncpOnInstallStart = pure (),
      ncpOnInstallDone = pure (),
      ncpOnCompressStart = pure (),
      ncpOnCompressDone = pure ()
    }

noopBunProgress :: BunCacheProgress
noopBunProgress =
  BunCacheProgress
    { bcpOnCloneStart = pure (),
      bcpOnCloneDone = pure (),
      bcpOnInstallStart = pure (),
      bcpOnArm64Start = pure (),
      bcpOnInstallDone = pure (),
      bcpOnCompressStart = pure (),
      bcpOnCompressDone = pure ()
    }

noopCargoProgress :: CargoProgress
noopCargoProgress =
  CargoProgress
    { cgpOnCloneStart = pure (),
      cgpOnCloneDone = pure (),
      cgpOnPycargoStart = pure (),
      cgpOnPycargoDone = pure (),
      cgpOnStageCrate = \_ -> pure (),
      cgpOnVendorStart = pure (),
      cgpOnPackStart = pure (),
      cgpOnPackDone = pure ()
    }

------------------------------------------------------------------------
-- npm builders
------------------------------------------------------------------------

fakeNpmSuccessOps :: NpmCacheOps
fakeNpmSuccessOps =
  NpmCacheOps
    { ncoHostNodeVersion = pure (Right "20.19.0"),
      ncoNpmPack = \_pkg _pv workDir -> do
        let tgz = workDir </> "pkg.tgz"
        writeFile tgz "packed"
        pure (Right tgz),
      ncoNpmInstallCache = \_tgz _cache -> pure (Right ()),
      ncoTarXz = \_work _entry outPath -> do
        writeFile outPath "npm-cache-tarball"
        pure (Right ())
    }

testNpmBuilderSuccess :: IO ()
testNpmBuilderSuccess =
  withSystemTempDirectory "mndz-npm-ok-" $ \outDir -> do
    events <- newIORef ([] :: [T.Text])
    let logEv e = atomicModifyIORef' events (\es -> (e : es, ()))
        progress =
          NpmCacheProgress
            { ncpOnPackStart = logEv "pack-start",
              ncpOnPackDone = logEv "pack-done",
              ncpOnInstallStart = logEv "install-start",
              ncpOnInstallDone = logEv "install-done",
              ncpOnCompressStart = logEv "compress-start",
              ncpOnCompressDone = logEv "compress-done"
            }
    path <-
      assertRight "npm success"
        =<< buildNpmDepsTarball
          fakeNpmSuccessOps
          progress
          "left-pad"
          "1.0.0"
          "18.0.0"
          outDir
          outDir
          "left-pad-1.0.0-npm-cache.tar.xz"
    assertEq "out path" (outDir </> "left-pad-1.0.0-npm-cache.tar.xz") path
    exists <- doesFileExist path
    assertTrue "tarball written" exists
    evs <- reverse <$> readIORef events
    assertEq
      "npm progress order"
      [ "pack-start",
        "pack-done",
        "install-start",
        "install-done",
        "compress-start",
        "compress-done"
      ]
      evs
    -- noop progress still succeeds
    void $
      assertRight "noop progress"
        =<< buildNpmDepsTarball
          fakeNpmSuccessOps
          noopNpmProgress
          "left-pad"
          "1.0.0"
          "18.0.0"
          outDir
          outDir
          "left-pad-1.0.0-npm-cache-noop.tar.xz"

testNpmBuilderHostTooOld :: IO ()
testNpmBuilderHostTooOld = withSystemTempDirectory "mndz-eco-tmp-" $ \tmp -> do
  packCalls <- newIORef (0 :: Int)
  let ops =
        fakeNpmSuccessOps
          { ncoHostNodeVersion = pure (Right "16.0.0"),
            ncoNpmPack = \_ _ _ -> do
              atomicModifyIORef' packCalls (\n -> (n + 1, ()))
              pure (Left "should not pack")
          }
  err <-
    assertLeft "host too old"
      =<< buildNpmDepsTarball
        ops
        noopNpmProgress
        "pkg"
        "1.0.0"
        "20.19.0"
        tmp
        tmp
        "x.tar.xz"
  assertTrue "mentions host" ("16.0.0" `T.isInfixOf` err)
  assertTrue "mentions required" ("20.19.0" `T.isInfixOf` err)
  n <- readIORef packCalls
  assertEq "pack not called" 0 n

testNpmBuilderPackFail :: IO ()
testNpmBuilderPackFail = withSystemTempDirectory "mndz-eco-tmp-" $ \tmp -> do
  let ops =
        fakeNpmSuccessOps
          { ncoNpmPack = \_ _ _ -> pure (Left "npm pack failed: boom")
          }
  err <-
    assertLeft "pack fail"
      =<< buildNpmDepsTarball
        ops
        noopNpmProgress
        "pkg"
        "1.0.0"
        "18.0.0"
        tmp
        tmp
        "x.tar.xz"
  assertTrue "error bubbled" ("boom" `T.isInfixOf` err)

------------------------------------------------------------------------
-- bun builders
------------------------------------------------------------------------

fakeBunSuccessOps :: BunCacheOps
fakeBunSuccessOps =
  BunCacheOps
    { bcoClone = \_url _tag dest -> do
        createDirectoryIfMissing True dest
        TIO.writeFile (dest </> "bun.lock") "{}"
        pure (Right ()),
      bcoHostBunVersion = pure (Right "1.2.3"),
      bcoBunInstall = \_mode _clone _cache -> pure (Right ()),
      bcoCheckArm64 = \_pv _folder _cache _scratch -> pure (Right ()),
      bcoTarXz = \_work _entries outPath -> do
        writeFile outPath "bun-cache-tarball"
        pure (Right ()),
      bcoFreeBytes = plentyOfSpace
    }

-- | Clone + install that materializes a minimal install tree for InstallTree tests.
fakeBunInstallTreeOps :: IORef [(FilePath, [FilePath])] -> BunCacheOps
fakeBunInstallTreeOps tarCalls =
  BunCacheOps
    { bcoClone = \_url _tag dest -> do
        createDirectoryIfMissing True dest
        TIO.writeFile (dest </> "bun.lock") "{}"
        pure (Right ()),
      bcoHostBunVersion = pure (Right "1.2.3"),
      bcoBunInstall = \_mode cloneDir _cache -> do
        createDirectoryIfMissing True (cloneDir </> "node_modules" </> "left-pad")
        createDirectoryIfMissing
          True
          (cloneDir </> "packages" </> "opencode" </> "node_modules" </> "dep")
        pure (Right ()),
      bcoCheckArm64 = \_pv _folder _cache _scratch -> pure (Right ()),
      bcoTarXz = \work entries outPath -> do
        atomicModifyIORef' tarCalls (\cs -> ((work, entries) : cs, ()))
        writeFile outPath "install-tree-tarball"
        pure (Right ()),
      bcoFreeBytes = plentyOfSpace
    }

testBunBuilderSuccess :: IO ()
testBunBuilderSuccess =
  withSystemTempDirectory "mndz-bun-ok-" $ \outDir -> do
    events <- newIORef ([] :: [T.Text])
    tarCalls <- newIORef ([] :: [(FilePath, [FilePath])])
    let logEv e = atomicModifyIORef' events (\es -> (e : es, ()))
        progress =
          BunCacheProgress
            { bcpOnCloneStart = logEv "clone-start",
              bcpOnCloneDone = logEv "clone-done",
              bcpOnInstallStart = logEv "install-start",
              bcpOnArm64Start = logEv "arm64-start",
              bcpOnInstallDone = logEv "install-done",
              bcpOnCompressStart = logEv "compress-start",
              bcpOnCompressDone = logEv "compress-done"
            }
        ops =
          fakeBunSuccessOps
            { bcoTarXz = \work entries outPath -> do
                atomicModifyIORef' tarCalls (\cs -> ((work, entries) : cs, ()))
                writeFile outPath "bun-cache-tarball"
                pure (Right ())
            }
    path <-
      assertRight "bun success"
        =<< buildBunDepsTarball
          ops
          progress
          BunCache
          "owner"
          "repo"
          "v"
          "0.1.0"
          "1.0.0"
          outDir
          outDir
          "repo-0.1.0-deps.tar.xz"
    assertEq "out path" (outDir </> "repo-0.1.0-deps.tar.xz") path
    exists <- doesFileExist path
    assertTrue "tarball written" exists
    evs <- reverse <$> readIORef events
    assertEq
      "bun progress order"
      [ "clone-start",
        "clone-done",
        "install-start",
        "install-done",
        "compress-start",
        "compress-done"
      ]
      evs
    calls <- readIORef tarCalls
    case calls of
      [(_work, entries)] ->
        assertEq "BunCache packs top-level bun-cache only" ["bun-cache"] entries
      other ->
        assertTrue ("expected one tar call, got " <> show other) False
    void $
      assertRight "noop progress"
        =<< buildBunDepsTarball
          fakeBunSuccessOps
          noopBunProgress
          BunCache
          "owner"
          "repo"
          "v"
          "0.1.0"
          "1.0.0"
          outDir
          outDir
          "repo-0.1.0-bun-cache-noop.tar.xz"

testBunBuilderInstallTree :: IO ()
testBunBuilderInstallTree =
  withSystemTempDirectory "mndz-bun-it-" $ \outDir -> do
    tarCalls <- newIORef ([] :: [(FilePath, [FilePath])])
    let ops = fakeBunInstallTreeOps tarCalls
    path <-
      assertRight "install-tree success"
        =<< buildBunDepsTarball
          ops
          noopBunProgress
          (InstallTree (\_ -> pure (Right "packages/opencode")))
          "anomalyco"
          "opencode"
          "v"
          "1.18.5"
          "1.0.0"
          outDir
          outDir
          "opencode-1.18.5-deps.tar.xz"
    assertEq "out path" (outDir </> "opencode-1.18.5-deps.tar.xz") path
    exists <- doesFileExist path
    assertTrue "tarball written" exists
    calls <- readIORef tarCalls
    case calls of
      [(_work, entries)] -> do
        assertTrue "includes root node_modules" ("node_modules" `elem` entries)
        assertTrue
          "includes workspace node_modules"
          ("packages/opencode/node_modules" `elem` entries)
        assertTrue "does not pack bun-cache only" (entries /= ["bun-cache"])
      other ->
        assertTrue ("expected one tar call, got " <> show other) False

testBunBuilderInstallTreeEmpty :: IO ()
testBunBuilderInstallTreeEmpty = withSystemTempDirectory "mndz-eco-tmp-" $ \tmp -> do
  -- Install succeeds but creates no node_modules (pack must hard-fail).
  let ops =
        fakeBunSuccessOps
          { bcoBunInstall = \_ _ _ -> pure (Right ())
          }
  err <-
    assertLeft "empty install tree"
      =<< buildBunDepsTarball
        ops
        noopBunProgress
        (InstallTree (\_ -> pure (Right "packages/opencode")))
        "o"
        "r"
        "v"
        "0.1.0"
        "1.0.0"
        tmp
        tmp
        "x.tar.xz"
  assertTrue "mentions node_modules" ("node_modules" `T.isInfixOf` err)

testBunBuilderHostTooOld :: IO ()
testBunBuilderHostTooOld = withSystemTempDirectory "mndz-eco-tmp-" $ \tmp -> do
  cloneCalls <- newIORef (0 :: Int)
  let ops =
        fakeBunSuccessOps
          { bcoHostBunVersion = pure (Right "0.9.0"),
            bcoClone = \_ _ _ -> do
              atomicModifyIORef' cloneCalls (\n -> (n + 1, ()))
              pure (Left "should not clone")
          }
  err <-
    assertLeft "host too old"
      =<< buildBunDepsTarball
        ops
        noopBunProgress
        BunCache
        "o"
        "r"
        "v"
        "0.1.0"
        "1.2.3"
        tmp
        tmp
        "x.tar.xz"
  assertTrue "names host" ("0.9.0" `T.isInfixOf` err)
  assertTrue "names required" ("1.2.3" `T.isInfixOf` err)
  n <- readIORef cloneCalls
  assertEq "clone not called" 0 n

-- | Image gate uses the probed minimum, not a higher compile-pin exact.
testBunBuilderGatesOnMinimum :: IO ()
testBunBuilderGatesOnMinimum = withSystemTempDirectory "mndz-eco-tmp-" $ \tmp -> do
  let ops =
        fakeBunSuccessOps
          { bcoHostBunVersion = pure (Right "1.2.5")
          }
  path <-
    assertRight "min 1.2.0 is met by 1.2.5 (exact pin 1.3.14 is unused)"
      =<< buildBunDepsTarball
        ops
        noopBunProgress
        BunCache
        "o"
        "r"
        "v"
        "0.1.0"
        "1.2.0"
        tmp
        tmp
        "x.tar.xz"
  assertTrue "wrote tarball" (not (null path))

testBunBuilderMissingLock :: IO ()
testBunBuilderMissingLock = withSystemTempDirectory "mndz-eco-tmp-" $ \tmp -> do
  let ops =
        fakeBunSuccessOps
          { bcoClone = \_ _ dest -> do
              createDirectoryIfMissing True dest
              -- no bun.lock
              pure (Right ())
          }
  err <-
    assertLeft "missing lock"
      =<< buildBunDepsTarball
        ops
        noopBunProgress
        BunCache
        "o"
        "r"
        "v"
        "0.1.0"
        "1.0.0"
        tmp
        tmp
        "x.tar.xz"
  assertTrue "mentions bun.lock" ("bun.lock" `T.isInfixOf` err)

testBunBuilderInstallFail :: IO ()
testBunBuilderInstallFail = withSystemTempDirectory "mndz-eco-tmp-" $ \tmp -> do
  let ops =
        fakeBunSuccessOps
          { bcoBunInstall = \_ _ _ -> pure (Left "bun install failed: offline")
          }
  err <-
    assertLeft "install fail"
      =<< buildBunDepsTarball
        ops
        noopBunProgress
        BunCache
        "o"
        "r"
        "v"
        "0.1.0"
        "1.0.0"
        tmp
        tmp
        "x.tar.xz"
  assertTrue "error bubbled" ("offline" `T.isInfixOf` err)

------------------------------------------------------------------------
-- cargo builders
------------------------------------------------------------------------

donorEbuild :: T.Text
donorEbuild =
  T.unlines
    [ "EAPI=8",
      "inherit cargo",
      "RUST_MIN_VER=\"1.80.0\"",
      "DESCRIPTION=\"test\""
    ]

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
        -- Simulate inplace ebuild update; pack step writes the tarball.
        TIO.writeFile ebuildPath (donorEbuild <> "\n# pycargoebuild\n")
        pure (Right ()),
      coPackCrates = \_preArchive _onStage onArchive _lock _dist _stage outPath -> do
        onArchive
        writeFile outPath "crates-tarball"
        pure (Right ()),
      coCloneRecursiveSubmodules = \_ _ _ ->
        pure (Left "rusty_v8 clone should not run"),
      coPackTree = \_ _ ->
        pure (Left "rusty_v8 pack should not run"),
      coVendorGit = \_ _ -> pure (Right ()),
      coCheckVendored = \_ _ -> pure (Right ()),
      coFreeBytes = plentyOfSpace
    }

testCargoBuilderSuccess :: IO ()
testCargoBuilderSuccess =
  withSystemTempDirectory "mndz-cargo-ok-" $ \outDir -> do
    events <- newIORef ([] :: [T.Text])
    let logEv e = atomicModifyIORef' events (\es -> (e : es, ()))
        progress =
          CargoProgress
            { cgpOnCloneStart = logEv "clone-start",
              cgpOnCloneDone = logEv "clone-done",
              cgpOnPycargoStart = logEv "pycargo-start",
              cgpOnPycargoDone = logEv "pycargo-done",
              cgpOnStageCrate = \n ->
                logEv ("stage-" <> T.pack (show n)),
              cgpOnVendorStart = logEv "vendor-start",
              cgpOnPackStart = logEv "pack-start",
              cgpOnPackDone = logEv "pack-done"
            }
    res <-
      assertRight "cargo success"
        =<< buildCargoCratesTarball
          fakeCargoSuccessOps
          progress
          "owner"
          "repo"
          "v"
          "0.1.0"
          Nothing
          Nothing
          CargoGitTag
          donorEbuild
          Nothing
          False
          (PackageKey "test/pkg")
          Nothing
          "pkg"
          outDir
          outDir
          "pkg-0.1.0-crates.tar.xz"
    assertEq
      "tarball path"
      (outDir </> "pkg-0.1.0-crates.tar.xz")
      (crTarballPath res)
    exists <- doesFileExist (crTarballPath res)
    assertTrue "tarball written" exists
    assertEq "msrv from package.rust-version" "1.85.0" (crMsrv res)
    assertTrue "ebuild body updated" ("pycargoebuild" `T.isInfixOf` crEbuildBody res)
    evs <- reverse <$> readIORef events
    assertEq
      "cargo progress order"
      [ "clone-start",
        "clone-done",
        "pycargo-start",
        "pycargo-done",
        "pack-start",
        "pack-done"
      ]
      evs
    void $
      assertRight "noop progress"
        =<< buildCargoCratesTarball
          fakeCargoSuccessOps
          noopCargoProgress
          "owner"
          "repo"
          "v"
          "0.1.0"
          Nothing
          Nothing
          CargoGitTag
          donorEbuild
          Nothing
          False
          (PackageKey "test/pkg")
          Nothing
          "pkg"
          outDir
          outDir
          "pkg-0.1.0-crates-noop.tar.xz"

-- | A Storytold craft app vendors between staging and the archive, then runs
-- the offline check; any other package does neither.
testCargoBuilderCraftVendoring :: IO ()
testCargoBuilderCraftVendoring = do
  forM_ [("cadcraft", "media-gfx/cadcraft", True), ("pkg", "test/pkg", False)] $ \(pn, key, craft) ->
    withSystemTempDirectory "mndz-cargo-vendor-" $ \outDir -> do
      events <- newIORef ([] :: [T.Text])
      let logEv e = atomicModifyIORef' events (\es -> (e : es, ()))
          ops =
            fakeCargoSuccessOps
              { coPackCrates = \preArchive _onStage onArchive _lock _dist _stage outPath -> do
                  logEv "staged"
                  prepared <- preArchive
                  case prepared of
                    Left err -> pure (Left err)
                    Right () -> do
                      onArchive
                      writeFile outPath "crates-tarball"
                      pure (Right ()),
                coVendorGit = \_lock stage -> do
                  logEv ("vendor " <> T.pack (takeFileName stage))
                  pure (Right ()),
                coCheckVendored = \_lock _stage -> do
                  logEv "check"
                  pure (Right ())
              }
          progress = noopCargoProgress {cgpOnVendorStart = logEv "vendor-start", cgpOnPackStart = logEv "pack-start"}
      void $
        assertRight "build"
          =<< buildCargoCratesTarball
            ops
            progress
            "storytold"
            pn
            "v"
            "0.1.0"
            Nothing
            Nothing
            CargoGitTag
            donorEbuild
            Nothing
            False
            (PackageKey key)
            Nothing
            pn
            outDir
            outDir
            (T.unpack pn <> "-0.1.0-crates.tar.xz")
      evs <- reverse <$> readIORef events
      assertEq
        (T.unpack pn <> " pack order")
        ( if craft
            then ["staged", "vendor-start", "vendor stage", "pack-start", "check"]
            else ["staged", "pack-start"]
        )
        evs
  -- A vendor or check failure fails the build with its message.
  forM_
    [ ( fakeCargoSuccessOps {coPackCrates = \pre _ _ _ _ _ _ -> pre, coVendorGit = \_ _ -> pure (Left "cargo git vendor failed: x")},
        "cargo git vendor failed: x"
      ),
      ( fakeCargoSuccessOps {coCheckVendored = \_ _ -> pure (Left "cargo offline resolve of vendored git sources failed: y")},
        "cargo offline resolve of vendored git sources failed: y"
      )
    ]
    $ \(ops, expected) ->
      withSystemTempDirectory "mndz-cargo-vendor-" $ \outDir -> do
        result <-
          buildCargoCratesTarball
            ops
            noopCargoProgress
            "storytold"
            "cadcraft"
            "v"
            "0.1.0"
            Nothing
            Nothing
            CargoGitTag
            donorEbuild
            Nothing
            False
            (PackageKey "media-gfx/cadcraft")
            Nothing
            "cadcraft"
            outDir
            outDir
            "cadcraft-0.1.0-crates.tar.xz"
        err <- assertLeft "build fails" (crTarballPath <$> result)
        assertEq "error" expected err

testCargoCloneHarvestIgnoresBenches :: IO ()
testCargoCloneHarvestIgnoresBenches =
  withSystemTempDirectory "mndz-cargo-hclone-" $ \outDir -> do
    let ops =
          fakeCargoSuccessOps
            { coClone = \_ _ dest -> do
                createDirectoryIfMissing True (dest </> "cli")
                createDirectoryIfMissing True (dest </> "lib")
                createDirectoryIfMissing True (dest </> "benches" </> "shadows")
                createDirectoryIfMissing True (dest </> "xtask")
                TIO.writeFile (dest </> "Cargo.lock") "# lock\n"
                TIO.writeFile
                  (dest </> "Cargo.toml")
                  "[workspace]\nmembers = [\"cli\", \"lib\", \"benches/shadows\", \"xtask\"]\n"
                TIO.writeFile
                  (dest </> "cli" </> "Cargo.toml")
                  "[package]\nname = \"usage\"\nrust-version = \"1.91\"\n[dependencies]\nlib = { path = \"../lib\" }\n"
                TIO.writeFile
                  (dest </> "lib" </> "Cargo.toml")
                  "[package]\nname = \"lib\"\nrust-version = \"1.91\"\n"
                TIO.writeFile
                  (dest </> "benches" </> "shadows" </> "Cargo.toml")
                  "[package]\nname = \"shadows\"\nrust-version = \"1.99\"\n"
                TIO.writeFile
                  (dest </> "xtask" </> "Cargo.toml")
                  "[package]\nname = \"xtask\"\nrust-version = \"1.99\"\n"
                pure (Right ())
            }
    res <-
      assertRight "clone harvest"
        =<< buildCargoCratesTarball
          ops
          noopCargoProgress
          "jdx"
          "usage"
          "v"
          "6.4.1"
          Nothing
          (Just "cli")
          CargoGitTag
          donorEbuild
          (Just "1.91.0")
          False
          (PackageKey "test/pkg")
          Nothing
          "usage"
          outDir
          outDir
          "usage-6.4.1-crates.tar.xz"
    assertEq "clone harvest 1.91" "1.91.0" (crMsrv res)
    assertEq "harvest field" (Just "1.91.0") (crHarvestFloor res)

testCargoRegistryHarvestRaisesFloor :: IO ()
testCargoRegistryHarvestRaisesFloor =
  withSystemTempDirectory "mndz-cargo-hreg-" $ \outDir -> do
    let ops =
          fakeCargoSuccessOps
            { coClone = \_ _ dest -> do
                createDirectoryIfMissing True dest
                TIO.writeFile (dest </> "Cargo.lock") "# lock\n"
                TIO.writeFile
                  (dest </> "Cargo.toml")
                  "[package]\nname = \"pkg\"\nrust-version = \"1.91\"\n"
                pure (Right ()),
              coPackCrates = \_preArchive _onStage onArchive _lock _dist stage outPath -> do
                let gentoo = stage </> "cargo_home" </> "gentoo" </> "kdl-6.7.1"
                createDirectoryIfMissing True gentoo
                TIO.writeFile
                  (gentoo </> "Cargo.toml")
                  "[package]\nname = \"kdl\"\nrust-version = \"1.95\"\n"
                onArchive
                writeFile outPath "crates-tarball"
                pure (Right ())
            }
    res <-
      assertRight "registry harvest"
        =<< buildCargoCratesTarball
          ops
          noopCargoProgress
          "o"
          "r"
          "v"
          "0.1.0"
          Nothing
          Nothing
          CargoGitTag
          donorEbuild
          (Just "1.91.0")
          False
          (PackageKey "test/pkg")
          Nothing
          "pkg"
          outDir
          outDir
          "pkg-0.1.0-crates.tar.xz"
    assertEq "registry 1.95 raises write floor" "1.95.0" (crMsrv res)
    assertEq "harvest is 1.95" (Just "1.95.0") (crHarvestFloor res)

testCargoBuilderCloneFail :: IO ()
testCargoBuilderCloneFail = withSystemTempDirectory "mndz-eco-tmp-" $ \tmp -> do
  let ops =
        CargoOps
          { coClone = \_ _ _ -> pure (Left "git clone failed: offline"),
            coFetchUnpackCrate = \_ _ _ _ -> pure (Left "should not fetch"),
            coGenerateLockfile = \_ -> pure (Left "should not generate"),
            coPycargoebuild = \_ _ _ _ -> pure (Left "should not run"),
            coPackCrates = \_preArchive _ _ _ _ _ _ -> pure (Left "should not pack"),
            coCloneRecursiveSubmodules = \_ _ _ -> pure (Left "should not harvest"),
            coPackTree = \_ _ -> pure (Left "should not pack tree"),
            coVendorGit = \_ _ -> pure (Left "should not vendor"),
            coCheckVendored = \_ _ -> pure (Left "should not check"),
            coFreeBytes = plentyOfSpace
          }
  result <-
    buildCargoCratesTarball
      ops
      noopCargoProgress
      "o"
      "r"
      "v"
      "0.1.0"
      Nothing
      Nothing
      CargoGitTag
      donorEbuild
      Nothing
      False
      (PackageKey "test/pkg")
      Nothing
      "pkg"
      tmp
      tmp
      "x.tar.xz"
  case result of
    Left err -> assertTrue "error bubbled" ("offline" `T.isInfixOf` err)
    Right _ -> fail "expected clone failure"

testCargoBuilderMissingLock :: IO ()
testCargoBuilderMissingLock = withSystemTempDirectory "mndz-eco-tmp-" $ \tmp -> do
  generateCalls <- newIORef (0 :: Int)
  let ops =
        CargoOps
          { coClone = \_ _ dest -> do
              createDirectoryIfMissing True dest
              pure (Right ()),
            coFetchUnpackCrate = \_ _ _ _ -> pure (Left "should not fetch"),
            coGenerateLockfile = \_ -> do
              atomicModifyIORef' generateCalls (\n -> (n + 1, ()))
              pure (Left "should not generate"),
            coPycargoebuild = \_ _ _ _ -> pure (Left "should not run"),
            coPackCrates = \_preArchive _ _ _ _ _ _ -> pure (Left "should not pack"),
            coCloneRecursiveSubmodules = \_ _ _ -> pure (Left "should not harvest"),
            coPackTree = \_ _ -> pure (Left "should not pack tree"),
            coVendorGit = \_ _ -> pure (Left "should not vendor"),
            coCheckVendored = \_ _ -> pure (Left "should not check"),
            coFreeBytes = plentyOfSpace
          }
  result <-
    buildCargoCratesTarball
      ops
      noopCargoProgress
      "o"
      "r"
      "v"
      "0.1.0"
      Nothing
      Nothing
      CargoGitTag
      donorEbuild
      Nothing
      False
      (PackageKey "test/pkg")
      Nothing
      "pkg"
      tmp
      tmp
      "x.tar.xz"
  case result of
    Left err -> do
      assertTrue "mentions Cargo.lock" ("Cargo.lock" `T.isInfixOf` err)
      assertTrue "names the lock root" (T.pack (tmp </> "src") `T.isInfixOf` err)
      assertTrue
        "does not generate"
        (not ("generate-lockfile" `T.isInfixOf` err))
      n <- readIORef generateCalls
      assertEq "generate not called for CargoGitTag" 0 n
    Right _ -> fail "expected missing Cargo.lock failure"

-- | A lockless Git tag generates Cargo.lock, then pycargoebuild and the pack run.
testGenerateLockMissingThenPacks :: IO ()
testGenerateLockMissingThenPacks =
  withSystemTempDirectory "mndz-genlock-" $ \tmp -> do
    generateCalls <- newIORef (0 :: Int)
    pycargoCalls <- newIORef (0 :: Int)
    let lockSentinel = "version = 4\n# generated\n"
        ops =
          fakeCargoSuccessOps
            { coClone = \_ _ dest -> do
                createDirectoryIfMissing True dest
                TIO.writeFile
                  (dest </> "Cargo.toml")
                  "[package]\nname = \"cargo-llvm-cov\"\nrust-version = \"1.87\"\n"
                pure (Right ()),
              coGenerateLockfile = \lockRoot -> do
                atomicModifyIORef' generateCalls (\n -> (n + 1, ()))
                TIO.writeFile (lockRoot </> "Cargo.lock") lockSentinel
                pure (Right ()),
              coPycargoebuild = \ebuildPath _ _ _ -> do
                atomicModifyIORef' pycargoCalls (\n -> (n + 1, ()))
                TIO.writeFile ebuildPath (donorEbuild <> "\n# pycargoebuild\n")
                pure (Right ())
            }
    res <-
      assertRight "generate then pack"
        =<< buildCargoCratesTarball
          ops
          noopCargoProgress
          "taiki-e"
          "cargo-llvm-cov"
          "v"
          "0.9.0"
          Nothing
          Nothing
          CargoGitTagGenerateLock
          donorEbuild
          Nothing
          False
          (PackageKey "test/pkg")
          Nothing
          "cargo-llvm-cov"
          tmp
          tmp
          "cargo-llvm-cov-0.9.0-crates.tar.xz"
    nGen <- readIORef generateCalls
    nPy <- readIORef pycargoCalls
    assertEq "generated once" 1 nGen
    assertEq "pycargo ran after generate" 1 nPy
    lock <- TIO.readFile (tmp </> "src" </> "Cargo.lock")
    assertEq "pack uses the generated lock" lockSentinel lock
    assertEq "msrv from generated tree" "1.87.0" (crMsrv res)
    exists <- doesFileExist (crTarballPath res)
    assertTrue "tarball written" exists

-- | An existing lock is left byte-for-byte and generate is not called.
testGenerateLockKeepsExisting :: IO ()
testGenerateLockKeepsExisting =
  withSystemTempDirectory "mndz-genlock-keep-" $ \tmp -> do
    generateCalls <- newIORef (0 :: Int)
    let sentinel = "version = 4\n# existing-lock\n"
        ops =
          fakeCargoSuccessOps
            { coClone = \_ _ dest -> do
                createDirectoryIfMissing True dest
                TIO.writeFile (dest </> "Cargo.lock") sentinel
                TIO.writeFile
                  (dest </> "Cargo.toml")
                  "[package]\nname = \"cargo-llvm-cov\"\nrust-version = \"1.87\"\n"
                pure (Right ()),
              coGenerateLockfile = \_ -> do
                atomicModifyIORef' generateCalls (\n -> (n + 1, ()))
                pure (Left "should not generate")
            }
    _ <-
      assertRight "kept lock"
        =<< buildCargoCratesTarball
          ops
          noopCargoProgress
          "taiki-e"
          "cargo-llvm-cov"
          "v"
          "0.9.0"
          Nothing
          Nothing
          CargoGitTagGenerateLock
          donorEbuild
          Nothing
          False
          (PackageKey "test/pkg")
          Nothing
          "cargo-llvm-cov"
          tmp
          tmp
          "cargo-llvm-cov-0.9.0-crates.tar.xz"
    n <- readIORef generateCalls
    assertEq "generate not called" 0 n
    lock <- TIO.readFile (tmp </> "src" </> "Cargo.lock")
    assertEq "lock bytes unchanged" sentinel lock

-- | A non-zero generate names the lock root and does not run pycargoebuild.
testGenerateLockFailureSkipsPack :: IO ()
testGenerateLockFailureSkipsPack =
  withSystemTempDirectory "mndz-genlock-fail-" $ \tmp -> do
    pycargoCalls <- newIORef (0 :: Int)
    packCalls <- newIORef (0 :: Int)
    let ops =
          fakeCargoSuccessOps
            { coClone = \_ _ dest -> do
                createDirectoryIfMissing True dest
                TIO.writeFile
                  (dest </> "Cargo.toml")
                  "[package]\nname = \"cargo-llvm-cov\"\n"
                pure (Right ()),
              coGenerateLockfile = \_ -> pure (Left "resolver offline"),
              coPycargoebuild = \_ _ _ _ -> do
                atomicModifyIORef' pycargoCalls (\n -> (n + 1, ()))
                pure (Left "should not run"),
              coPackCrates = \_preArchive _ _ _ _ _ _ -> do
                atomicModifyIORef' packCalls (\n -> (n + 1, ()))
                pure (Left "should not pack")
            }
    result <-
      buildCargoCratesTarball
        ops
        noopCargoProgress
        "taiki-e"
        "cargo-llvm-cov"
        "v"
        "0.9.0"
        Nothing
        Nothing
        CargoGitTagGenerateLock
        donorEbuild
        Nothing
        False
        (PackageKey "test/pkg")
        Nothing
        "cargo-llvm-cov"
        tmp
        tmp
        "x.tar.xz"
    case result of
      Left err -> do
        assertTrue
          "names generate"
          ("cargo generate-lockfile failed at " `T.isInfixOf` err)
        assertTrue
          "names the lock root"
          (T.pack (tmp </> "src") `T.isInfixOf` err)
        assertTrue "keeps the op error" ("resolver offline" `T.isInfixOf` err)
        nPy <- readIORef pycargoCalls
        nPack <- readIORef packCalls
        assertEq "pycargo not called" 0 nPy
        assertEq "pack not called" 0 nPack
      Right _ -> fail "expected generate failure"

-- | Production wiring runs @cargo generate-lockfile@ in the lock root.
testGenerateLockfileCommand :: IO ()
testGenerateLockfileCommand =
  withSystemTempDirectory "mndz-genlock-cmd-" $ \tmp -> do
    slot <- newPackSlot
    let lockRoot = tmp </> "src"
        run req = case execCmd req of
          Just ("git", "clone" : args) -> do
            let dest = last args
            createDirectoryIfMissing True dest
            TIO.writeFile
              (dest </> "Cargo.toml")
              "[package]\nname = \"cargo-llvm-cov\"\nrust-version = \"1.87\"\n"
            pure (okResult "")
          Just ("cargo", ["generate-lockfile"]) -> do
            assertEq "cwd is the lock root" (Just lockRoot) (prCwd req)
            case prCwd req of
              Just dir ->
                TIO.writeFile (dir </> "Cargo.lock") "version = 4\n# generated\n"
              Nothing -> fail "generate-lockfile without a working directory"
            pure (okResult "")
          Just ("pycargoebuild", args) -> do
            case dropWhile (/= "-i") args of
              ("-i" : ebuildPath : _) ->
                TIO.writeFile ebuildPath (donorEbuild <> "\n# pycargo\n")
              _ -> pure ()
            pure (okResult "")
          Just ("xargs", _) -> productionCommandRunner req
          Just ("tar", _) -> productionCommandRunner req
          _ -> pure (failResult ("unexpected: " <> show (prMode req)))
    res <-
      assertRight "command generate"
        =<< buildCargoCratesTarball
          ((mkCargoOps 1 1 slot run) {coFreeBytes = plentyOfSpace})
          noopCargoProgress
          "taiki-e"
          "cargo-llvm-cov"
          "v"
          "0.9.0"
          Nothing
          Nothing
          CargoGitTagGenerateLock
          donorEbuild
          Nothing
          False
          (PackageKey "test/pkg")
          Nothing
          "cargo-llvm-cov"
          tmp
          tmp
          "cargo-llvm-cov-0.9.0-crates.tar.xz"
    assertEq "msrv" "1.87.0" (crMsrv res)
    exists <- doesFileExist (crTarballPath res)
    assertTrue "tarball written" exists

testCargoBuilderPycargoFail :: IO ()
testCargoBuilderPycargoFail = withSystemTempDirectory "mndz-eco-tmp-" $ \tmp -> do
  packCalls <- newIORef (0 :: Int)
  let ops =
        fakeCargoSuccessOps
          { coPycargoebuild = \_ _ _ _ -> pure (Left "pycargoebuild failed: boom"),
            coPackCrates = \_preArchive _ _ _ _ _ _ -> do
              atomicModifyIORef' packCalls (\n -> (n + 1, ()))
              pure (Left "should not pack after pycargo fail")
          }
  result <-
    buildCargoCratesTarball
      ops
      noopCargoProgress
      "o"
      "r"
      "v"
      "0.1.0"
      Nothing
      Nothing
      CargoGitTag
      donorEbuild
      Nothing
      False
      (PackageKey "test/pkg")
      Nothing
      "pkg"
      tmp
      tmp
      "x.tar.xz"
  case result of
    Left err -> do
      assertTrue "error bubbled" ("boom" `T.isInfixOf` err)
      assertTrue "pycargo prefix" ("pycargoebuild failed" `T.isInfixOf` err)
      n <- readIORef packCalls
      assertEq "pack not called after pycargo fail" 0 n
    Right _ -> fail "expected pycargoebuild failure"

testCargoBuilderPackFail :: IO ()
testCargoBuilderPackFail = withSystemTempDirectory "mndz-eco-tmp-" $ \tmp -> do
  let ops =
        fakeCargoSuccessOps
          { coPackCrates = \_preArchive _ _ _ _ _ _ ->
              pure (Left "cargo crates pack failed: missing registry crate serde-1.0.0.crate")
          }
  result <-
    buildCargoCratesTarball
      ops
      noopCargoProgress
      "o"
      "r"
      "v"
      "0.1.0"
      Nothing
      Nothing
      CargoGitTag
      donorEbuild
      Nothing
      False
      (PackageKey "test/pkg")
      Nothing
      "pkg"
      tmp
      tmp
      "x.tar.xz"
  case result of
    Left err -> do
      assertTrue "pack prefix" ("cargo crates pack failed" `T.isInfixOf` err)
      assertTrue "not only pycargo" (not ("pycargoebuild failed" `T.isInfixOf` err))
    Right _ -> fail "expected pack failure"

-- | Tiny real pack: one registry crate in a fake distdir (no network).
testPackCratesTarballFixture :: IO ()
testPackCratesTarballFixture =
  withSystemTempDirectory "mndz-cargo-pack-" $ \tmp -> do
    slot <- newPackSlot
    let unit = tmp </> "unit"
        work = unit </> "work"
        lockRoot = work </> "src"
        distDir = work </> "distdir"
        stageDir = work </> "stage"
        outPath = tmp </> "pkg-0.1.0-crates.tar.xz"
        crateDir = tmp </> "serde-1.0.200"
        cratePath = distDir </> "serde-1.0.200.crate"
    createDirectoryIfMissing True lockRoot
    createDirectoryIfMissing True distDir
    createDirectoryIfMissing True crateDir
    TIO.writeFile (crateDir </> "Cargo.toml") "[package]\nname = \"serde\"\n"
    -- Build a real .crate (gzipped tar) for extract+pack.
    void $
      productionCommandRunner
        ProcessRequest
          { prMode =
              ExecCmd
                "tar"
                ["-czf", cratePath, "-C", tmp, "serde-1.0.200"],
            prCwd = Nothing,
            prEnv = Nothing,
            prStdin = "",
            prMeasure = Timed
          }
    TIO.writeFile
      (lockRoot </> "Cargo.lock")
      ( T.unlines
          [ "version = 4",
            "[[package]]",
            "name = \"serde\"",
            "version = \"1.0.200\"",
            "source = \"registry+https://github.com/rust-lang/crates.io-index\"",
            "checksum = \"abc123\""
          ]
      )
    assertRight "pack fixture"
      =<< packCratesTarball 1 slot productionCommandRunner lockRoot distDir stageDir outPath
    exists <- doesFileExist outPath
    assertTrue "tarball exists" exists
    -- Final body must be real xz (would fail under the old .tmp bare-suffix bug).
    header <- BS.readFile outPath
    assertTrue "xz magic on packed crates" (isXzMagic header)
    assertRight "verifyXzFile on pack fixture" =<< verifyXzFile outPath
    -- Inspect members via tar -tf
    res <-
      productionCommandRunner
        ProcessRequest
          { prMode = ExecCmd "tar" ["-tf", outPath],
            prCwd = Nothing,
            prEnv = Nothing,
            prStdin = "",
            prMeasure = Timed
          }
    assertEq "tar list exit" ExitSuccess (prExitCode res)
    let listing = T.pack (prStdout res)
    assertTrue
      "checksum member"
      ("cargo_home/gentoo/serde-1.0.200/.cargo-checksum.json" `T.isInfixOf` listing)
    assertTrue
      "crate Cargo.toml member"
      ("cargo_home/gentoo/serde-1.0.200/Cargo.toml" `T.isInfixOf` listing)
    -- Extract checksum JSON and check package field
    void $
      productionCommandRunner
        ProcessRequest
          { prMode =
              ExecCmd
                "tar"
                [ "-xOf",
                  outPath,
                  "cargo_home/gentoo/serde-1.0.200/.cargo-checksum.json"
                ],
            prCwd = Nothing,
            prEnv = Nothing,
            prStdin = "",
            prMeasure = Timed
          }
    checksumBody <-
      prStdout
        <$> productionCommandRunner
          ProcessRequest
            { prMode =
                ExecCmd
                  "tar"
                  [ "-xOf",
                    outPath,
                    "cargo_home/gentoo/serde-1.0.200/.cargo-checksum.json"
                  ],
              prCwd = Nothing,
              prEnv = Nothing,
              prStdin = "",
              prMeasure = Timed
            }
    assertTrue "package field from lock" ("abc123" `T.isInfixOf` T.pack checksumBody)
    logExists <- doesFileExist (unit </> "crate-staging.log")
    assertTrue "success leaves no staging log" (not logExists)

testPackCratesTarballMissingCrate :: IO ()
testPackCratesTarballMissingCrate =
  withSystemTempDirectory "mndz-cargo-pack-miss-" $ \tmp -> do
    slot <- newPackSlot
    let unit = tmp </> "unit"
        work = unit </> "work"
        lockRoot = work </> "src"
        distDir = work </> "distdir"
        stageDir = work </> "stage"
        outPath = tmp </> "out-crates.tar.xz"
        logPath = unit </> "crate-staging.log"
    createDirectoryIfMissing True lockRoot
    createDirectoryIfMissing True distDir
    TIO.writeFile
      (lockRoot </> "Cargo.lock")
      ( T.unlines
          [ "[[package]]",
            "name = \"serde\"",
            "version = \"1.0.200\"",
            "source = \"registry+https://github.com/rust-lang/crates.io-index\"",
            "checksum = \"abc123\""
          ]
      )
    err <-
      assertLeft "missing crate"
        =<< packCratesTarball 1 slot productionCommandRunner lockRoot distDir stageDir outPath
    assertTrue "pack prefix" ("cargo crates pack failed" `T.isInfixOf` err)
    assertTrue "names crate" ("serde-1.0.200.crate" `T.isInfixOf` err)
    assertTrue "singular missing" ("1 registry crate missing" `T.isInfixOf` err)
    assertTrue "names the log" ("crate-staging.log" `T.isInfixOf` err)
    assertTrue "names the unit" (T.pack unit `T.isInfixOf` err)
    exists <- doesFileExist outPath
    assertTrue "no partial final path" (not exists)
    logged <- TIO.readFile logPath
    assertTrue "log kind" ("serde-1.0.200.crate: missing" `T.isInfixOf` logged)

testPackCratesTarballXzArgv :: IO ()
testPackCratesTarballXzArgv =
  withSystemTempDirectory "mndz-cargo-pack-argv-" $ \tmp -> do
    slot <- newPackSlot
    let lockRoot = tmp </> "src"
        distDir = tmp </> "distdir"
        stageDir = tmp </> "stage"
        outPath = tmp </> "pkg-0.1.0-crates.tar.xz"
    createDirectoryIfMissing True lockRoot
    createDirectoryIfMissing True distDir
    TIO.writeFile
      (lockRoot </> "Cargo.lock")
      "version = 4\n"
    reqsRef <- newIORef ([] :: [ProcessRequest])
    let run req = do
          atomicModifyIORef' reqsRef (\rs -> (req : rs, ()))
          case prMode req of
            ExecCmd "xargs" _ ->
              productionCommandRunner req
            ExecCmd "tar" args -> do
              for_ (tarArchivePath args) writeFakeXz
              pure (okResult "")
            _ -> pure (failResult ("unexpected: " <> show (prMode req)))
    assertRight "empty registry pack"
      =<< packCratesTarball 4 slot run lockRoot distDir stageDir outPath
    reqs <- reverse <$> readIORef reqsRef
    let tarReqs =
          [ r
          | r <- reqs,
            case prMode r of
              ExecCmd "tar" _ -> True
              _ -> False
          ]
    assertTrue "at least one tar pack" (not (null tarReqs))
    let packReq = last tarReqs
    case prMode packReq of
      ExecCmd "tar" args -> do
        let hasJ = "-cJf" `elem` args || any ("J" `isInfixOf`) args
            archivePaths = mapMaybe archivePathFromArgs [args]
            allXzOrForced =
              hasJ
                || all
                  ( \p ->
                      ".xz" `T.isSuffixOf` T.pack p
                        || ".xz.partial" `T.isSuffixOf` T.pack p
                  )
                  archivePaths
        assertTrue "forced xz (-J) or archive path ends with .xz" allXzOrForced
        assertTrue
          "no bare .tmp archive path"
          (not (any (\p -> ".tmp" `T.isSuffixOf` T.pack p && not (".xz" `isInfixOf` p)) archivePaths))
      _ -> fail "expected tar ExecCmd"
    case prEnv packReq of
      Nothing -> fail "expected XZ_OPT env on pack tar"
      Just env ->
        case lookup "XZ_OPT" env of
          Nothing -> fail "XZ_OPT missing"
          Just v -> do
            assertTrue "XZ_OPT has -T4" ("-T4" `isInfixOf` v)
            assertTrue "XZ_OPT has -9e" ("-9e" `isInfixOf` v)
            assertEq "XZ_OPT exact preset" (xzOptValue 4) v

testCargoStagingProgress :: IO ()
testCargoStagingProgress =
  withSystemTempDirectory "mndz-cargo-stage-" $ \tmp -> do
    slot <- newPackSlot
    let lockRoot = tmp </> "src"
        distDir = tmp </> "distdir"
        stageDir = tmp </> "stage"
        outPath = tmp </> "pkg-0.1.0-crates.tar.xz"
        crateDir = tmp </> "serde-1.0.200"
        cratePath = distDir </> "serde-1.0.200.crate"
    events <- newIORef ([] :: [T.Text])
    let logEv e = atomicModifyIORef' events (\es -> (e : es, ()))
    createDirectoryIfMissing True lockRoot
    createDirectoryIfMissing True distDir
    createDirectoryIfMissing True crateDir
    TIO.writeFile (crateDir </> "Cargo.toml") "[package]\nname = \"serde\"\n"
    void $
      productionCommandRunner
        ProcessRequest
          { prMode =
              ExecCmd
                "tar"
                ["-czf", cratePath, "-C", tmp, "serde-1.0.200"],
            prCwd = Nothing,
            prEnv = Nothing,
            prStdin = "",
            prMeasure = Timed
          }
    TIO.writeFile
      (lockRoot </> "Cargo.lock")
      ( T.unlines
          [ "version = 4",
            "[[package]]",
            "name = \"serde\"",
            "version = \"1.0.200\"",
            "source = \"registry+https://github.com/rust-lang/crates.io-index\"",
            "checksum = \"abc123\""
          ]
      )
    assertRight "staged pack"
      =<< packCratesTarballWith
        1
        1
        slot
        productionCommandRunner
        (logEv . crateStageEvent)
        (logEv "crates pack")
        lockRoot
        distDir
        stageDir
        outPath
    evs <- reverse <$> readIORef events
    assertEq
      "staging then pack"
      ["staging 1 crate", "crates pack"]
      evs
    exists <- doesFileExist outPath
    assertTrue "tarball exists" exists

-- | Status text the staging hook stands for. Matches 'crateStageStatus'.
crateStageEvent :: Int -> T.Text
crateStageEvent n =
  "staging " <> T.pack (show n) <> if n == 1 then " crate" else " crates"

data CargoPackDirs = CargoPackDirs
  { cpdUnit :: FilePath,
    cpdLock :: FilePath,
    cpdDist :: FilePath,
    cpdStage :: FilePath
  }

newPackDirs :: FilePath -> FilePath -> IO CargoPackDirs
newPackDirs tmp stageName = do
  let unit = tmp </> "unit"
      work = unit </> "work"
      dirs =
        CargoPackDirs
          { cpdUnit = unit,
            cpdLock = work </> "src",
            cpdDist = work </> "distdir",
            cpdStage = work </> stageName
          }
  createDirectoryIfMissing True (cpdLock dirs)
  createDirectoryIfMissing True (cpdDist dirs)
  pure dirs

writeRegistryLock :: FilePath -> [(T.Text, T.Text, T.Text)] -> IO ()
writeRegistryLock lockRoot entries =
  TIO.writeFile (lockRoot </> "Cargo.lock") $
    T.unlines ("version = 4" : concatMap entry entries)
  where
    entry (name, ver, sum_) =
      [ "[[package]]",
        "name = \"" <> name <> "\"",
        "version = \"" <> ver <> "\"",
        "source = \"registry+https://github.com/rust-lang/crates.io-index\"",
        "checksum = \"" <> sum_ <> "\""
      ]

writeRealCrate :: FilePath -> FilePath -> T.Text -> T.Text -> IO ()
writeRealCrate scratch distDir name ver = do
  let dirName = T.unpack (name <> "-" <> ver)
      crateDir = scratch </> dirName
  createDirectoryIfMissing True crateDir
  TIO.writeFile (crateDir </> "Cargo.toml") ("[package]\nname = \"" <> name <> "\"\n")
  void $
    productionCommandRunner
      ProcessRequest
        { prMode =
            ExecCmd
              "tar"
              ["-czf", distDir </> (dirName ++ ".crate"), "-C", scratch, dirName],
          prCwd = Nothing,
          prEnv = Nothing,
          prStdin = "",
          prMeasure = Timed
        }

touchCrate :: FilePath -> T.Text -> T.Text -> IO ()
touchCrate distDir name ver =
  writeFile (distDir </> T.unpack (name <> "-" <> ver <> ".crate")) ""

assertTextBefore :: String -> T.Text -> T.Text -> T.Text -> IO ()
assertTextBefore label earlier later hay = do
  assertTrue (label <> " has earlier") (earlier `T.isInfixOf` hay)
  assertTrue (label <> " has later") (later `T.isInfixOf` hay)
  let earlierAt = T.length (fst (T.breakOn earlier hay))
      laterAt = T.length (fst (T.breakOn later hay))
  assertTrue label (earlierAt < laterAt)

argAfter :: String -> [String] -> Maybe String
argAfter key args = case dropWhile (/= key) args of
  (_ : value : _) -> Just value
  _ -> Nothing

splitNul :: String -> [String]
splitNul = filter (not . null) . go
  where
    go "" = []
    go s =
      case break (== '\0') s of
        (a, "") -> [a]
        (a, _ : rest) -> a : go rest

-- | Three lock entries, two absent. Nothing is extracted; the log lists both
-- missing crates with the earlier lock entry first.
testCrateStagingMissingListed :: IO ()
testCrateStagingMissingListed =
  withSystemTempDirectory "mndz-crate-miss-list-" $ \tmp -> do
    slot <- newPackSlot
    dirs <- newPackDirs tmp "stage"
    reqs <- newIORef ([] :: [ProcessRequest])
    writeRegistryLock
      (cpdLock dirs)
      [("a", "1.0.0", "aa"), ("b", "2.0.0", "bb"), ("c", "3.0.0", "cc")]
    touchCrate (cpdDist dirs) "b" "2.0.0"
    let run req = do
          atomicModifyIORef' reqs (\rs -> (req : rs, ()))
          pure (failResult "extract should not run")
    err <-
      assertLeft "two missing"
        =<< packCratesTarballWith
          4
          4
          slot
          run
          (\_ -> fail "staging hook should not run")
          (fail "archive should not start")
          (cpdLock dirs)
          (cpdDist dirs)
          (cpdStage dirs)
          (tmp </> "out.tar.xz")
    seen <- readIORef reqs
    assertEq "no extraction request" ([] :: [ProcessRequest]) seen
    assertTrue "starts with the pack prefix" ("cargo crates pack failed:" `T.isPrefixOf` err)
    assertTrue "two missing" ("2 registry crates missing" `T.isInfixOf` err)
    assertTrue "names the first" ("first: a-1.0.0.crate" `T.isInfixOf` err)
    assertTrue "names the log" ("crate-staging.log" `T.isInfixOf` err)
    assertTrue "names the unit" (T.pack (cpdUnit dirs) `T.isInfixOf` err)
    logged <- TIO.readFile (cpdUnit dirs </> "crate-staging.log")
    assertTextBefore "missing crates in lock order" "a-1.0.0.crate" "c-3.0.0.crate" logged
    assertTrue "a is missing" ("a-1.0.0.crate: missing" `T.isInfixOf` logged)
    assertTrue "c is missing" ("c-3.0.0.crate: missing" `T.isInfixOf` logged)
    assertTrue "present crate is not listed" (not ("b-2.0.0.crate" `T.isInfixOf` logged))

-- | Several real crates produce one @xargs@ request whose @-P@ is the thread count.
testCrateStagingOneInvocation :: IO ()
testCrateStagingOneInvocation =
  withSystemTempDirectory "mndz-crate-one-exec-" $ \tmp -> do
    slot <- newPackSlot
    dirs <- newPackDirs tmp "stage"
    events <- newIORef ([] :: [T.Text])
    reqs <- newIORef ([] :: [ProcessRequest])
    let names = [("a", "1.0.0", "aa"), ("b", "2.0.0", "bb"), ("c", "3.0.0", "cc")]
        logEv event = atomicModifyIORef' events (\es -> (event : es, ()))
        run req = do
          atomicModifyIORef' reqs (\rs -> (req : rs, ()))
          productionCommandRunner req
    writeRegistryLock (cpdLock dirs) names
    forM_ names $ \(name, ver, _) ->
      writeRealCrate (tmp </> "scratch") (cpdDist dirs) name ver
    assertRight "batched pack"
      =<< packCratesTarballWith
        4
        1
        slot
        run
        (logEv . crateStageEvent)
        (logEv "crates pack")
        (cpdLock dirs)
        (cpdDist dirs)
        (cpdStage dirs)
        (tmp </> "out.tar.xz")
    seen <- reverse <$> readIORef reqs
    let extracts =
          [ req
          | req <- seen,
            case prMode req of
              ExecCmd "xargs" _ -> True
              _ -> False
          ]
    assertEq "one extraction request" (1 :: Int) (length extracts)
    case extracts of
      [req] -> case prMode req of
        ExecCmd "xargs" args -> do
          assertEq "jobs width" (Just "4") (argAfter "-P" args)
          paths <-
            mapM
              (makeAbsolute . (cpdDist dirs </>))
              ["a-1.0.0.crate", "b-2.0.0.crate", "c-3.0.0.crate"]
          assertEq "stdin lock order" (intercalate "\0" paths) (prStdin req)
        _ -> fail "expected xargs"
      _ -> fail "expected one xargs request"
    evs <- reverse <$> readIORef events
    assertEq "staging three then pack" ["staging 3 crates", "crates pack"] evs
    logExists <- doesFileExist (cpdUnit dirs </> "crate-staging.log")
    assertTrue "success leaves no log" (not logExists)

-- | Corrupt neighbours do not stop the good crate. Failures stay in lock order.
testCrateStagingReportsEveryFailure :: IO ()
testCrateStagingReportsEveryFailure =
  withSystemTempDirectory "mndz-crate-fail-all-" $ \tmp -> do
    slot <- newPackSlot
    dirs <- newPackDirs tmp "stage"
    writeRegistryLock
      (cpdLock dirs)
      [("a", "1.0.0", "aa"), ("b", "2.0.0", "bb"), ("c", "3.0.0", "cc")]
    writeFile (cpdDist dirs </> "a-1.0.0.crate") "not a gzip\n"
    writeRealCrate (tmp </> "scratch") (cpdDist dirs) "b" "2.0.0"
    writeFile (cpdDist dirs </> "c-3.0.0.crate") "also not a gzip\n"
    err <-
      assertLeft "two corrupt"
        =<< packCratesTarball
          2
          slot
          productionCommandRunner
          (cpdLock dirs)
          (cpdDist dirs)
          (cpdStage dirs)
          (tmp </> "out.tar.xz")
    good <-
      doesDirectoryExist
        (cpdStage dirs </> "cargo_home" </> "gentoo" </> "b-2.0.0")
    assertTrue "good crate was extracted" good
    assertTrue "pack prefix" ("cargo crates pack failed:" `T.isPrefixOf` err)
    assertTrue "two failures" ("2 crates failed to stage" `T.isInfixOf` err)
    assertTrue "names the first crate" ("first: a-1.0.0.crate" `T.isInfixOf` err)
    assertTrue "names the unit" (T.pack (cpdUnit dirs) `T.isInfixOf` err)
    errBody <-
      TIO.readFile
        (takeDirectory (cpdStage dirs) </> "crate-errors" </> "a-1.0.0.crate.err")
    case T.lines errBody of
      (line : rest) -> do
        assertTrue "summary has the first stderr line" (line `T.isInfixOf` err)
        logged <- TIO.readFile (cpdUnit dirs </> "crate-staging.log")
        assertTextBefore "failures in lock order" "a-1.0.0.crate" "c-3.0.0.crate" logged
        assertTrue "a extract" ("a-1.0.0.crate: extract" `T.isInfixOf` logged)
        assertTrue "c extract" ("c-3.0.0.crate: extract" `T.isInfixOf` logged)
        assertTrue "good crate is not a failure" (not ("b-2.0.0.crate:" `T.isInfixOf` logged))
        forM_ (line : rest) $ \stderrLine ->
          unless (T.null stderrLine) $
            assertTrue "log keeps the stderr line" (stderrLine `T.isInfixOf` logged)
      [] -> fail "expected tar stderr for the corrupt crate"

-- | Exit zero with no crate directory is a no-directory failure.
testCrateStagingNoDirectory :: IO ()
testCrateStagingNoDirectory =
  withSystemTempDirectory "mndz-crate-nodir-" $ \tmp -> do
    slot <- newPackSlot
    dirs <- newPackDirs tmp "stage"
    writeRegistryLock (cpdLock dirs) [("b", "2.0.0", "bb")]
    touchCrate (cpdDist dirs) "b" "2.0.0"
    let run req = case prMode req of
          ExecCmd "xargs" _ -> pure (okResult "")
          _ -> pure (failResult ("unexpected: " <> show (prMode req)))
    err <-
      assertLeft "no directory"
        =<< packCratesTarballWith
          1
          1
          slot
          run
          (\_ -> pure ())
          (fail "archive should not start")
          (cpdLock dirs)
          (cpdDist dirs)
          (cpdStage dirs)
          (tmp </> "out.tar.xz")
    assertTrue "singular" ("1 crate failed to stage" `T.isInfixOf` err)
    assertTrue "names the crate" ("b-2.0.0.crate" `T.isInfixOf` err)
    logged <- TIO.readFile (cpdUnit dirs </> "crate-staging.log")
    assertTrue "no-directory kind" ("b-2.0.0.crate: no directory" `T.isInfixOf` logged)
    created <-
      doesDirectoryExist
        (cpdStage dirs </> "cargo_home" </> "gentoo" </> "b-2.0.0")
    assertTrue "crate directory was not created" (not created)

-- | A non-zero extract invocation with no per-crate @.err@ file.
testCrateStagingInvocationFailure :: IO ()
testCrateStagingInvocationFailure =
  withSystemTempDirectory "mndz-crate-invoke-" $ \tmp -> do
    slot <- newPackSlot
    dirs <- newPackDirs tmp "stage"
    writeRegistryLock (cpdLock dirs) [("a", "1.0.0", "aa")]
    touchCrate (cpdDist dirs) "a" "1.0.0"
    let run req = case prMode req of
          ExecCmd "xargs" _ ->
            pure
              ProcessResult
                { prExitCode = ExitFailure 127,
                  prStdout = "",
                  prStderr = "xargs: not found\n"
                }
          _ -> pure (failResult ("unexpected: " <> show (prMode req)))
    err <-
      assertLeft "invocation"
        =<< packCratesTarball
          1
          slot
          run
          (cpdLock dirs)
          (cpdDist dirs)
          (cpdStage dirs)
          (tmp </> "out.tar.xz")
    assertEq
      "invocation message"
      "cargo crates pack failed: crate extraction invocation exited 127: xargs: not found"
      err
    logExists <- doesFileExist (cpdUnit dirs </> "crate-staging.log")
    assertTrue "invocation failure writes no log" (not logExists)

-- | Same tree packed after extracts finish in two orders: identical archive bytes.
testCrateStagingArchiveOrder :: IO ()
testCrateStagingArchiveOrder =
  withSystemTempDirectory "mndz-crate-order-" $ \tmp -> do
    slot <- newPackSlot
    let names = [("a", "1.0.0", "aa"), ("b", "2.0.0", "bb"), ("c", "3.0.0", "cc")]
    base <- newPackDirs tmp "unused"
    writeRegistryLock (cpdLock base) names
    forM_ names $ \(name, ver, _) ->
      writeRealCrate (tmp </> "scratch") (cpdDist base) name ver
    let packOrder order stageName outName = do
          let stage = takeDirectory (cpdDist base) </> stageName
              outPath = tmp </> outName
              run req = case prMode req of
                ExecCmd "xargs" args -> extractInOrder order args (prStdin req)
                ExecCmd "tar" _ -> productionCommandRunner req
                _ -> pure (failResult ("unexpected: " <> show (prMode req)))
          assertRight "ordered pack"
            =<< packCratesTarball
              1
              slot
              run
              (cpdLock base)
              (cpdDist base)
              stage
              outPath
          pure outPath
    out1 <- packOrder ["a-1.0.0.crate", "b-2.0.0.crate", "c-3.0.0.crate"] "stage-a" "a.tar.xz"
    out2 <- packOrder ["c-3.0.0.crate", "a-1.0.0.crate", "b-2.0.0.crate"] "stage-b" "b.tar.xz"
    bytes1 <- BS.readFile out1
    bytes2 <- BS.readFile out2
    assertEq "byte-identical archives" bytes1 bytes2
  where
    extractInOrder order args stdin = case reverse args of
      (_errDir : gentoo : _) -> do
        let byName = [(takeFileName path, path) | path <- splitNul stdin]
        forM_ order $ \name ->
          case lookup name byName of
            Nothing -> fail ("stdin missing " <> name)
            Just path ->
              void $
                productionCommandRunner
                  ProcessRequest
                    { prMode = ExecCmd "tar" ["-xzf", path, "-C", gentoo],
                      prCwd = Nothing,
                      prEnv = Nothing,
                      prStdin = "",
                      prMeasure = Timed
                    }
        pure (okResult "")
      _ -> pure (failResult "xargs argv missing directories")

-- | Log blocks are lock-ordered and keep each extract's full stderr.
testCrateStagingFailureLog :: IO ()
testCrateStagingFailureLog =
  withSystemTempDirectory "mndz-crate-log-" $ \tmp -> do
    slot <- newPackSlot
    dirs <- newPackDirs tmp "stage"
    writeRegistryLock
      (cpdLock dirs)
      [("a", "1.0.0", "aa"), ("b", "2.0.0", "bb"), ("c", "3.0.0", "cc")]
    touchCrate (cpdDist dirs) "a" "1.0.0"
    touchCrate (cpdDist dirs) "b" "2.0.0"
    touchCrate (cpdDist dirs) "c" "3.0.0"
    let stderrFor name =
          name
            <> ": line one\n"
            <> name
            <> ": line two\n"
        run req = case prMode req of
          ExecCmd "xargs" args -> case reverse args of
            (errDir : _) -> do
              TIO.writeFile
                (errDir </> "a-1.0.0.crate.err")
                (T.pack (stderrFor "a"))
              TIO.writeFile
                (errDir </> "c-3.0.0.crate.err")
                (T.pack (stderrFor "c"))
              pure
                ProcessResult
                  { prExitCode = ExitFailure 123,
                    prStdout = "",
                    prStderr = ""
                  }
            _ -> pure (failResult "xargs argv missing the error directory")
          _ -> pure (failResult ("unexpected: " <> show (prMode req)))
    err <-
      assertLeft "mixed failures"
        =<< packCratesTarball
          1
          slot
          run
          (cpdLock dirs)
          (cpdDist dirs)
          (cpdStage dirs)
          (tmp </> "out.tar.xz")
    assertTrue "pack prefix" ("cargo crates pack failed:" `T.isPrefixOf` err)
    assertTrue "three failures" ("3 crates failed to stage" `T.isInfixOf` err)
    assertTrue "first crate" ("a-1.0.0.crate" `T.isInfixOf` err)
    assertTrue "first stderr line" ("a: line one" `T.isInfixOf` err)
    assertTrue "unit path" (T.pack (cpdUnit dirs) `T.isInfixOf` err)
    logged <- TIO.readFile (cpdUnit dirs </> "crate-staging.log")
    assertTextBefore "a before b" "a-1.0.0.crate" "b-2.0.0.crate" logged
    assertTextBefore "b before c" "b-2.0.0.crate" "c-3.0.0.crate" logged
    assertTrue "a extract" ("a-1.0.0.crate: extract" `T.isInfixOf` logged)
    assertTrue "b no directory" ("b-2.0.0.crate: no directory" `T.isInfixOf` logged)
    assertTrue "c extract" ("c-3.0.0.crate: extract" `T.isInfixOf` logged)
    assertTrue "a stderr" ("    a: line one" `T.isInfixOf` logged)
    assertTrue "a stderr second line" ("    a: line two" `T.isInfixOf` logged)
    assertTrue "c stderr" ("    c: line one" `T.isInfixOf` logged)
    assertTrue "c stderr second line" ("    c: line two" `T.isInfixOf` logged)

-- | An unwritable unit directory still names the first crate.
testCrateStagingUnwritableLog :: IO ()
testCrateStagingUnwritableLog =
  withSystemTempDirectory "mndz-crate-nolog-" $ \tmp -> do
    slot <- newPackSlot
    dirs <- newPackDirs tmp "stage"
    writeRegistryLock (cpdLock dirs) [("a", "1.0.0", "aa")]
    touchCrate (cpdDist dirs) "a" "1.0.0"
    let logPath = cpdUnit dirs </> "crate-staging.log"
        run req = case prMode req of
          ExecCmd "xargs" args -> case reverse args of
            (errDir : _) -> do
              TIO.writeFile
                (errDir </> "a-1.0.0.crate.err")
                "gzip: stdin: not in gzip format\n"
              pure
                ProcessResult
                  { prExitCode = ExitFailure 123,
                    prStdout = "",
                    prStderr = ""
                  }
            _ -> pure (failResult "xargs argv missing the error directory")
          _ -> pure (failResult ("unexpected: " <> show (prMode req)))
    err <-
      bracket_
        (setPermissions (cpdUnit dirs) (stagingDirPerms False))
        (setPermissions (cpdUnit dirs) (stagingDirPerms True))
        $ assertLeft "unwritable log"
          =<< packCratesTarball
            1
            slot
            run
            (cpdLock dirs)
            (cpdDist dirs)
            (cpdStage dirs)
            (tmp </> "out.tar.xz")
    assertTrue "log was not written" ("was not written" `T.isInfixOf` err)
    assertTrue "still names the crate" ("a-1.0.0.crate" `T.isInfixOf` err)
    assertTrue "still quotes stderr" ("gzip: stdin: not in gzip format" `T.isInfixOf` err)
    exists <- doesFileExist logPath
    assertTrue "log file absent" (not exists)
  where
    stagingDirPerms canWrite =
      emptyPermissions
        { readable = True,
          writable = canWrite,
          executable = True,
          searchable = True
        }

-- | No registry crates: no staging status, and the archive step still runs.
testCrateStagingProgressNone :: IO ()
testCrateStagingProgressNone =
  withSystemTempDirectory "mndz-crate-nostage-" $ \tmp -> do
    slot <- newPackSlot
    dirs <- newPackDirs tmp "stage"
    events <- newIORef ([] :: [T.Text])
    TIO.writeFile (cpdLock dirs </> "Cargo.lock") "version = 4\n"
    let logEv event = atomicModifyIORef' events (\es -> (event : es, ()))
    assertRight "empty registry"
      =<< packCratesTarballWith
        1
        1
        slot
        productionCommandRunner
        (logEv . crateStageEvent)
        (logEv "crates pack")
        (cpdLock dirs)
        (cpdDist dirs)
        (cpdStage dirs)
        (tmp </> "out.tar.xz")
    evs <- reverse <$> readIORef events
    assertEq "no staging event" ["crates pack"] evs
    logExists <- doesFileExist (cpdUnit dirs </> "crate-staging.log")
    assertTrue "success leaves no log" (not logExists)

testVerifyXzFile :: IO ()
testVerifyXzFile =
  withSystemTempDirectory "mndz-xz-verify-" $ \tmp -> do
    let plain = tmp </> "plain.tar.xz"
        good = tmp </> "good.tar.xz"
    -- Minimal POSIX ustar-ish bytes (not xz).
    BS.writeFile plain "ustar\0fake-plain-tar-body"
    writeFakeXz good
    err <- assertLeft "plain tar rejected" =<< verifyXzFile plain
    assertTrue "mentions plain tar / non-xz" ("not xz-compressed" `T.isInfixOf` err)
    assertTrue "mentions plain tar" ("plain tar" `T.isInfixOf` err)
    assertRight "xz magic accepted" =<< verifyXzFile good
    assertTrue "isXzMagic pure" (isXzMagic xzMagicPrefix)
    assertTrue "isXzMagic rejects plain" (not (isXzMagic "ustar"))

testPackTarXzAtomicTempSuffix :: IO ()
testPackTarXzAtomicTempSuffix =
  withSystemTempDirectory "mndz-xz-atomic-" $ \tmp -> do
    slot <- newPackSlot
    let stage = tmp </> "stage"
        outPath = tmp </> "out.tar.xz"
        entryDir = stage </> "cargo_home"
    createDirectoryIfMissing True entryDir
    TIO.writeFile (entryDir </> "marker") "ok\n"
    reqsRef <- newIORef ([] :: [ProcessRequest])
    let run req = do
          atomicModifyIORef' reqsRef (\rs -> (req : rs, ()))
          case prMode req of
            ExecCmd "tar" args -> do
              for_ (tarArchivePath args) writeFakeXz
              pure (okResult "")
            _ -> pure (failResult "unexpected")
    assertRight "atomic pack"
      =<< packTarXzAtomic run slot 1 "test pack" Nothing (Just stage) ["cargo_home"] outPath
    reqs <- readIORef reqsRef
    let args =
          concat
            [ a
            | r <- reqs,
              ExecCmd "tar" a <- [prMode r]
            ]
    case tarArchivePath args of
      Nothing -> fail "no archive path in tar argv"
      Just p -> do
        assertTrue "temp keeps .xz before .partial" (".xz.partial" `isInfixOf` p || ".xz" `isInfixOf` p)
        assertTrue "not bare .tmp only" (p /= (outPath <> ".tmp"))
        assertTrue "-cJf present" ("-cJf" `elem` args)
    exists <- doesFileExist outPath
    assertTrue "final path exists" exists

testXzOptValue :: IO ()
testXzOptValue = do
  assertEq "4 threads" "-T4 -9e --block-size=64MiB" (xzOptValue 4)
  assertEq "8 threads" "-T8 -9e --block-size=64MiB" (xzOptValue 8)
  assertEq "1 thread" "-T1 -9e" (xzOptValue 1)
  assertEq "0 clamped" "-T1 -9e" (xzOptValue 0)

testPackTarXzHermetic :: IO ()
testPackTarXzHermetic =
  withSystemTempDirectory "mndz-xz-hermetic-" $ \tmp -> do
    slot <- newPackSlot
    let src = tmp </> "src"
        outPath = tmp </> "out.tar.xz"
    createDirectoryIfMissing True src
    TIO.writeFile (src </> "hello.txt") "hi\n"
    reqsRef <- newIORef ([] :: [ProcessRequest])
    let run req = do
          atomicModifyIORef' reqsRef (\rs -> (req : rs, ()))
          productionCommandRunner req
    assertRight "hermetic pack"
      =<< packTarXz run slot 1 "hermetic pack" (Just src) Nothing ["hello.txt"] outPath
    assertRight "xz magic" =<< verifyXzFile outPath
    reqs <- readIORef reqsRef
    let tarArgs =
          concat
            [ a
            | r <- reqs,
              ExecCmd "tar" a <- [prMode r]
            ]
        tarEnvs = [env | r <- reqs, Just env <- [prEnv r]]
    assertTrue "hermetic flags present" (all (`elem` tarArgs) hermeticTarArgs)
    case tarEnvs of
      [] -> fail "expected XZ_OPT env"
      (env : _) ->
        case lookup "XZ_OPT" env of
          Nothing -> fail "XZ_OPT missing"
          Just v -> do
            assertTrue "XZ_OPT has -T1" ("-T1" `isInfixOf` v)
            assertTrue "XZ_OPT has -9e" ("-9e" `isInfixOf` v)
            assertEq "XZ_OPT exact" (xzOptValue 1) v
    listed <-
      productionCommandRunner
        ProcessRequest
          { prMode = ExecCmd "tar" ["--numeric-owner", "-tvf", outPath],
            prCwd = Nothing,
            prEnv = Nothing,
            prStdin = "",
            prMeasure = Timed
          }
    assertEq "tar -t exit" ExitSuccess (prExitCode listed)
    assertTrue "members are 0/0" ("0/0" `isInfixOf` prStdout listed)

testPackTarXzTwoThreads :: IO ()
testPackTarXzTwoThreads =
  withSystemTempDirectory "mndz-xz-block-" $ \tmp -> do
    slot <- newPackSlot
    let src = tmp </> "src"
        outPath = tmp </> "out.tar.xz"
    createDirectoryIfMissing True src
    TIO.writeFile (src </> "hello.txt") "hi\n"
    reqsRef <- newIORef ([] :: [ProcessRequest])
    let run req = do
          atomicModifyIORef' reqsRef (\rs -> (req : rs, ()))
          productionCommandRunner req
    assertRight "two-thread pack"
      =<< packTarXz run slot 2 "block-size pack" (Just src) Nothing ["hello.txt"] outPath
    assertRight "xz magic" =<< verifyXzFile outPath
    reqs <- readIORef reqsRef
    let tarEnvs = [env | r <- reqs, Just env <- [prEnv r]]
    case tarEnvs of
      [] -> fail "expected XZ_OPT env"
      (env : _) ->
        case lookup "XZ_OPT" env of
          Nothing -> fail "XZ_OPT missing"
          Just v -> assertEq "XZ_OPT exact" (xzOptValue 2) v

-- | How long a pack may sit on the compress slot before the test calls it stuck.
packSlotWaitMicros :: Int
packSlotWaitMicros = 15_000_000

finishWithin :: String -> IO a -> IO a
finishWithin label act = do
  r <- timeout packSlotWaitMicros act
  case r of
    Nothing -> fail (label ++ " blocked on the compress slot")
    Just v -> pure v

testPackTarXzFourThreads :: IO ()
testPackTarXzFourThreads =
  withSystemTempDirectory "mndz-xz-t4-" $ \tmp -> do
    let src = tmp </> "src"
        outPath = tmp </> "out.tar.xz"
    createDirectoryIfMissing True src
    TIO.writeFile (src </> "hello.txt") "hi\n"
    assertXzOptFor src outPath 4 "-T4 -9e --block-size=64MiB"
    assertXzOptFor src (tmp </> "clamped.tar.xz") 0 "-T1 -9e"
  where
    assertXzOptFor src outPath threads expected = do
      slot <- newPackSlot
      reqsRef <- newIORef ([] :: [ProcessRequest])
      let run req = do
            atomicModifyIORef' reqsRef (\rs -> (req : rs, ()))
            case prMode req of
              ExecCmd "tar" args -> do
                for_ (tarArchivePath args) writeFakeXz
                pure (okResult "")
              _ -> pure (failResult "unexpected")
      assertRight "pack"
        =<< packTarXz run slot threads "threads" (Just src) Nothing ["hello.txt"] outPath
      reqs <- readIORef reqsRef
      let tarArgs =
            concat
              [ a
              | r <- reqs,
                ExecCmd "tar" a <- [prMode r]
              ]
          tarEnvs = [env | r <- reqs, Just env <- [prEnv r]]
      assertTrue "hermetic flags unchanged" (all (`elem` tarArgs) hermeticTarArgs)
      assertTrue "-cJf present" ("-cJf" `elem` tarArgs)
      case tarEnvs of
        [] -> fail "expected XZ_OPT env"
        (env : _) ->
          case lookup "XZ_OPT" env of
            Nothing -> fail "XZ_OPT missing"
            Just v -> assertEq "XZ_OPT exact" expected v

testPackTarXzOneAtATime :: IO ()
testPackTarXzOneAtATime =
  withSystemTempDirectory "mndz-xz-serial-" $ \tmp -> do
    slot <- newPackSlot
    let src = tmp </> "src"
        out1 = tmp </> "a.tar.xz"
        out2 = tmp </> "b.tar.xz"
    createDirectoryIfMissing True src
    TIO.writeFile (src </> "hello.txt") "hi\n"
    inFlight <- newIORef (0 :: Int)
    peak <- newIORef (0 :: Int)
    order <- newIORef ([] :: [String])
    seqN <- newIORef (0 :: Int)
    firstEntered <- newEmptyMVar
    releaseFirst <- newEmptyMVar
    let note ev = atomicModifyIORef' order (\xs -> (ev : xs, ()))
        run req = case prMode req of
          ExecCmd "tar" args -> do
            n <- atomicModifyIORef' seqN (\i -> (i + 1, i + 1))
            cur <- atomicModifyIORef' inFlight (\i -> (i + 1, i + 1))
            atomicModifyIORef' peak (\p -> (max p cur, ()))
            if n == 1
              then do
                note "first-enter"
                putMVar firstEntered ()
                takeMVar releaseFirst
                note "first-return"
                atomicModifyIORef' inFlight (\i -> (i - 1, ()))
                for_ (tarArchivePath args) writeFakeXz
                pure (okResult "")
              else do
                note "second-enter"
                atomicModifyIORef' inFlight (\i -> (i - 1, ()))
                for_ (tarArchivePath args) writeFakeXz
                pure (okResult "")
          _ -> pure (failResult "unexpected")
        pack =
          packTarXz run slot 4 "serial" (Just src) Nothing ["hello.txt"]
    a1 <- async (pack out1)
    a2 <- async (pack out2)
    let release = void (tryPutMVar releaseFirst ())
        cleanup = release >> cancel a1 >> cancel a2
    result <-
      timeout packSlotWaitMicros $
        finally
          ( do
              takeMVar firstEntered
              inflightNow <- readIORef inFlight
              assertEq "one tar in flight" (1 :: Int) inflightNow
              early <- reverse <$> readIORef order
              assertEq "second has not entered" ["first-enter"] early
              release
              r1 <- wait a1
              r2 <- wait a2
              pure (r1, r2)
          )
          cleanup
    case result of
      Nothing -> fail "second pack did not start after the first tar returned"
      Just (r1, r2) -> do
        assertRight "pack 1" r1
        assertRight "pack 2" r2
        p <- readIORef peak
        assertEq "peak in-flight tar" (1 :: Int) p
        evs <- reverse <$> readIORef order
        assertEq
          "second starts after first returns"
          ["first-enter", "first-return", "second-enter"]
          evs

testPackTarXzFailureReleasesSlot :: IO ()
testPackTarXzFailureReleasesSlot =
  withSystemTempDirectory "mndz-xz-fail-slot-" $ \tmp -> do
    let src = tmp </> "src"
    createDirectoryIfMissing True src
    TIO.writeFile (src </> "hello.txt") "hi\n"
    nonZeroThenNext src (tmp </> "fail.tar.xz") (tmp </> "ok.tar.xz")
    thrownThenNext src (tmp </> "boom.tar.xz") (tmp </> "after-boom.tar.xz")
  where
    nonZeroThenNext src bad good = do
      slot <- newPackSlot
      nRef <- newIORef (0 :: Int)
      let run req = case prMode req of
            ExecCmd "tar" args -> do
              n <- atomicModifyIORef' nRef (\i -> (i + 1, i + 1))
              if n == 1
                then pure (failResult "xz failed")
                else do
                  for_ (tarArchivePath args) writeFakeXz
                  pure (okResult "")
            _ -> pure (failResult "unexpected")
          pack =
            packTarXz run slot 1 "fail" (Just src) Nothing ["hello.txt"]
      err <-
        assertLeft "tar failure"
          =<< finishWithin "failed tar" (pack bad)
      assertTrue "names tar" ("tar archive" `T.isInfixOf` err)
      assertRight "next pack"
        =<< finishWithin "pack after tar failure" (pack good)
    thrownThenNext src bad good = do
      slot <- newPackSlot
      nRef <- newIORef (0 :: Int)
      let run req = case prMode req of
            ExecCmd "tar" args -> do
              n <- atomicModifyIORef' nRef (\i -> (i + 1, i + 1))
              if n == 1
                then throwIO (userError "tar exploded")
                else do
                  for_ (tarArchivePath args) writeFakeXz
                  pure (okResult "")
            _ -> pure (failResult "unexpected")
          pack =
            packTarXz run slot 1 "boom" (Just src) Nothing ["hello.txt"]
      thrown <-
        finishWithin "thrown tar" $
          try @SomeException (pack bad)
      case thrown of
        Left _ -> pure ()
        Right _ -> fail "expected tar to throw"
      assertRight "pack after throw"
        =<< finishWithin "pack after throw" (pack good)

testNpmPackOmitsLogs :: IO ()
testNpmPackOmitsLogs =
  withSystemTempDirectory "mndz-npm-omit-" $ \tmp -> do
    slot <- newPackSlot
    let cache = tmp </> "npm-cache"
        logs = cache </> "_logs"
        outPath = tmp </> "deps.tar.xz"
    createDirectoryIfMissing True logs
    TIO.writeFile (logs </> "debug.log") "home=/home/operator\n"
    TIO.writeFile (cache </> "_update-notifier-last-checked") "x"
    TIO.writeFile (cache </> "index-v5") "ok\n"
    prepareNpmCacheForPack cache
    assertRight "pack after scrub"
      =<< packTarXz productionCommandRunner slot 1 "npm omit" (Just tmp) Nothing ["npm-cache"] outPath
    listed <-
      productionCommandRunner
        ProcessRequest
          { prMode = ExecCmd "tar" ["-tf", outPath],
            prCwd = Nothing,
            prEnv = Nothing,
            prStdin = "",
            prMeasure = Timed
          }
    assertEq "tar -t exit" ExitSuccess (prExitCode listed)
    let members = prStdout listed
    assertTrue "keeps cache index" ("index-v5" `isInfixOf` members)
    assertTrue "omits _logs" (not ("_logs" `isInfixOf` members))
    assertTrue
      "omits _update-notifier"
      (not ("_update-notifier" `isInfixOf` members))

testBunCacheRewriteSymlinks :: IO ()
testBunCacheRewriteSymlinks =
  withSystemTempDirectory "mndz-bun-rewrite-" $ \tmp -> do
    let cache = tmp </> "bun-cache"
        unscopedDest = cache </> "gifwrap@0.10.1@@@1"
        unscopedLinkDir = cache </> "gifwrap"
        unscopedLink = unscopedLinkDir </> "0.10.1@@@1"
        scopedDest = cache </> "@scope" </> "name@1.0.0@@@1"
        scopedLinkDir = cache </> "@scope" </> "name"
        scopedLink = scopedLinkDir </> "1.0.0@@@1"
    createDirectoryIfMissing True unscopedDest
    createDirectoryIfMissing True unscopedLinkDir
    createDirectoryIfMissing True scopedDest
    createDirectoryIfMissing True scopedLinkDir
    TIO.writeFile (unscopedDest </> "pkg.json") "{}"
    TIO.writeFile (scopedDest </> "pkg.json") "{}"
    createFileLink unscopedDest unscopedLink
    createFileLink scopedDest scopedLink
    assertRight "rewrite" =<< rewriteBunCacheSymlinks cache
    unscopedT <- getSymbolicLinkTarget unscopedLink
    scopedT <- getSymbolicLinkTarget scopedLink
    assertTrue "unscoped relative" (not (isAbsolute unscopedT))
    assertTrue "scoped relative" (not (isAbsolute scopedT))
    assertTrue "unscoped points at @ form" ("gifwrap@0.10.1@@@1" `isInfixOf` unscopedT)
    assertTrue "scoped points at @ form" ("name@1.0.0@@@1" `isInfixOf` scopedT)
    assertTrue "unscoped still a link" =<< pathIsSymbolicLink unscopedLink
    assertTrue "scoped still a link" =<< pathIsSymbolicLink scopedLink

testBunCacheAbsoluteLeftover :: IO ()
testBunCacheAbsoluteLeftover =
  withSystemTempDirectory "mndz-bun-abs-" $ \tmp -> do
    let cache = tmp </> "bun-cache"
        link = cache </> "orphan"
    createDirectoryIfMissing True cache
    createFileLink "/no/such/bun-cache/missing@1@@@1" link
    err <- assertLeft "absolute leftover" =<< rewriteBunCacheSymlinks cache
    assertTrue "mentions bun-cache" ("bun-cache" `T.isInfixOf` err)

testQlotInstallArgv :: IO ()
testQlotInstallArgv =
  withSystemTempDirectory "mndz-qlot-argv-" $ \tmp -> do
    reqsRef <- newIORef ([] :: [ProcessRequest])
    let run req = do
          atomicModifyIORef' reqsRef (\rs -> (req : rs, ()))
          pure (okResult "")
    assertRight "qlot install" =<< qlotInstall run tmp
    reqs <- reverse <$> readIORef reqsRef
    case reqs of
      [req] -> do
        case prMode req of
          ExecCmd cmd args -> do
            assertEq "qlot binary" "qlot" cmd
            assertEq "install argv" ["install"] args
            assertTrue "no --load" ("--load" `notElem` args)
            assertTrue
              "no quicklisp setup"
              (not (any ("quicklisp/setup.lisp" `isInfixOf`) args))
          ShellCmd _ -> fail "expected ExecCmd qlot"
        assertEq "cwd is clone" (Just tmp) (prCwd req)
        case prEnv req of
          Just env ->
            assertEq "HOME is builder" (Just materializeHome) (lookup "HOME" env)
          Nothing -> fail "expected HOME in env"
      other -> fail ("expected one qlot request, got " <> show (length other))

testSanitizeQlotConfs :: IO ()
testSanitizeQlotConfs =
  withSystemTempDirectory "mndz-qlot-sanitize-" $ \tmp -> do
    let qlot = tmp </> ".qlot"
        conf = qlot </> "qlot.conf"
        srcReg = qlot </> "source-registry.conf"
    createDirectoryIfMissing True qlot
    TIO.writeFile
      conf
      "(:qlot-source-directory \"/home/operator/quicklisp/dists/quicklisp/software/qlot-1.8.2/\"\n\
      \ :qlot-version \"1.8.2\"\n\
      \ :setup-file \"/home/operator/quicklisp/setup.lisp\")\n"
    TIO.writeFile
      srcReg
      "(:source-registry\n\
      \ :ignore-inherited-configuration\n\
      \ (:also-exclude \".qlot\")\n\
      \ (:also-exclude \".bundle-libs\")\n\
      \ (:directory #P\"/home/operator/quicklisp/dists/quicklisp/software/qlot-1.8.2/\"))\n"
    assertRight "sanitize" =<< sanitizeQlotConfs tmp
    confBody <- TIO.readFile conf
    srcBody <- TIO.readFile srcReg
    assertTrue "qlot.conf no /home/" (not ("/home/" `T.isInfixOf` confBody))
    assertTrue "source-registry no /home/" (not ("/home/" `T.isInfixOf` srcBody))
    assertTrue "no builder home rewrite" (not ("/home/builder" `T.isInfixOf` confBody))
    assertTrue "dropped qlot-source-directory" (not (":qlot-source-directory" `T.isInfixOf` confBody))
    assertTrue "dropped setup-file" (not (":setup-file" `T.isInfixOf` confBody))
    assertTrue "kept qlot-version" (":qlot-version" `T.isInfixOf` confBody)
    assertTrue "dropped :directory" (not (":directory" `T.isInfixOf` srcBody))
    assertTrue "kept also-exclude qlot" ("(:also-exclude \".qlot\")" `T.isInfixOf` srcBody)
    assertTrue
      "kept also-exclude bundle"
      ("(:also-exclude \".bundle-libs\")" `T.isInfixOf` srcBody)

testSanitizeQlotConfsHomeLeftover :: IO ()
testSanitizeQlotConfsHomeLeftover =
  withSystemTempDirectory "mndz-qlot-leftover-" $ \tmp -> do
    let qlot = tmp </> ".qlot"
        conf = qlot </> "qlot.conf"
    createDirectoryIfMissing True qlot
    TIO.writeFile
      conf
      "(:qlot-version \"1.8.2\"\n\
      \ :notes \"/home/builder/leftover\")\n"
    err <- assertLeft "leftover home" =<< sanitizeQlotConfs tmp
    assertTrue "mentions /home/" ("/home/" `T.isInfixOf` err)

testStripUnusedFffTrees :: IO ()
testStripUnusedFffTrees =
  withSystemTempDirectory "mndz-fff-strip-" $ \tmp -> do
    populateUnusedFffTrees tmp
    createDirectoryIfMissing True (tmp </> "crates" </> "fff-c")
    createDirectoryIfMissing True (tmp </> "vendor")
    createDirectoryIfMissing True (tmp </> ".cargo")
    TIO.writeFile (tmp </> "Cargo.toml") "[workspace]\n"
    stripUnusedFffTrees tmp
    assertTrue "plugin gone" . not =<< doesDirectoryExist (tmp </> "plugin")
    assertTrue "lua gone" . not =<< doesDirectoryExist (tmp </> "lua")
    assertTrue "tests gone" . not =<< doesDirectoryExist (tmp </> "tests")
    assertTrue "github gone" . not =<< doesDirectoryExist (tmp </> ".github")
    assertTrue "packages gone" . not =<< doesDirectoryExist (tmp </> "packages")
    assertTrue "flake.nix gone" . not =<< doesFileExist (tmp </> "flake.nix")
    assertTrue "flake.lock gone" . not =<< doesFileExist (tmp </> "flake.lock")
    assertTrue "crates kept" =<< doesDirectoryExist (tmp </> "crates" </> "fff-c")
    assertTrue "vendor kept" =<< doesDirectoryExist (tmp </> "vendor")
    assertTrue "cargo config dir kept" =<< doesDirectoryExist (tmp </> ".cargo")

populateUnusedFffTrees :: FilePath -> IO ()
populateUnusedFffTrees root = do
  for_ ["plugin", "lua", "tests", ".github", "packages"] $ \rel -> do
    createDirectoryIfMissing True (root </> rel)
    TIO.writeFile (root </> rel </> "marker") "x\n"
  TIO.writeFile (root </> "flake.nix") "{}\n"
  TIO.writeFile (root </> "flake.lock") "{}\n"

testMaterializeFffStripAndSmoke :: IO ()
testMaterializeFffStripAndSmoke =
  withSystemTempDirectory "mndz-fff-smoke-" $ \tmp -> do
    let clone = tmp </> "src"
        stage = tmp </> "stage"
        commit = "abc123def"
    createDirectoryIfMissing True (clone </> "native" </> "fff")
    TIO.writeFile (clone </> "native" </> "fff" </> "commit") (T.pack commit <> "\n")
    cargoBuildArgs <- newIORef ([] :: [[String]])
    let run req = case prMode req of
          ExecCmd "git" args
            | "clone" `elem` args -> do
                populateFffCloneDest (last args)
                pure (okResult "")
            | "rev-parse" `elem` args ->
                pure (okResult (commit <> "\n"))
            | otherwise -> pure (okResult "")
          ExecCmd "cargo" args
            | "vendor" `elem` args -> do
                for_ (prCwd req) $ \cwd ->
                  createDirectoryIfMissing True (cwd </> "vendor")
                pure (okResult "")
            | "build" `elem` args -> do
                atomicModifyIORef' cargoBuildArgs (\rs -> (args : rs, ()))
                pure (okResult "")
            | otherwise ->
                pure (failResult ("unexpected cargo: " <> show args))
          _ -> pure (failResult "unexpected command")
    assertRight "fff" =<< materializeFff run clone stage
    let fff = stage </> "fff"
    assertTrue "plugin gone" . not =<< doesDirectoryExist (fff </> "plugin")
    assertTrue "lua gone" . not =<< doesDirectoryExist (fff </> "lua")
    assertTrue "packages gone" . not =<< doesDirectoryExist (fff </> "packages")
    assertTrue "vendor kept" =<< doesDirectoryExist (fff </> "vendor")
    assertTrue "crates kept" =<< doesDirectoryExist (fff </> "crates" </> "fff-c")
    assertTrue "cargo config kept" =<< doesFileExist (fff </> ".cargo" </> "config.toml")
    reqs <- reverse <$> readIORef cargoBuildArgs
    assertEq
      "cargo smoke argv"
      [["build", "--offline", "--locked", "-p", "fff-c"]]
      reqs

testMaterializeFffSmokeFail :: IO ()
testMaterializeFffSmokeFail =
  withSystemTempDirectory "mndz-fff-smoke-fail-" $ \tmp -> do
    let clone = tmp </> "src"
        stage = tmp </> "stage"
        commit = "abc123def"
    createDirectoryIfMissing True (clone </> "native" </> "fff")
    TIO.writeFile (clone </> "native" </> "fff" </> "commit") (T.pack commit <> "\n")
    let run req = case prMode req of
          ExecCmd "git" args
            | "clone" `elem` args -> do
                populateFffCloneDest (last args)
                pure (okResult "")
            | "rev-parse" `elem` args ->
                pure (okResult (commit <> "\n"))
            | otherwise -> pure (okResult "")
          ExecCmd "cargo" args
            | "vendor" `elem` args -> pure (okResult "")
            | "build" `elem` args ->
                pure (failResult "fff-c missing workspace member")
            | otherwise ->
                pure (failResult ("unexpected cargo: " <> show args))
          _ -> pure (failResult "unexpected command")
    err <- assertLeft "smoke fail" =<< materializeFff run clone stage
    assertTrue
      "names fff-c smoke"
      ("offline cargo build -p fff-c" `T.isInfixOf` err)

populateFffCloneDest :: FilePath -> IO ()
populateFffCloneDest dest = do
  createDirectoryIfMissing True dest
  populateUnusedFffTrees dest
  createDirectoryIfMissing True (dest </> "crates" </> "fff-c")
  TIO.writeFile (dest </> "Cargo.toml") "[workspace]\n"

sampleDockerCfg :: MaterializeDockerCfg
sampleDockerCfg =
  MaterializeDockerCfg
    { mdcImage = defaultMaterializeImage,
      mdcUser = "1000:1000",
      mdcRunId = "20260810T154207-0700-4242.a8f3",
      mdcJobs = 4,
      mdcOwner = Owner 4242 (Just 100),
      mdcTimeDir = Nothing,
      mdcGentooTree = "/managed/gentoo",
      mdcPriority = defaultEffectivePriority,
      mdcTeardown = plainTeardown
    }

sampleUnitRef :: MaterializeUnitRef
sampleUnitRef =
  MaterializeUnitRef
    { murCategory = "dev-util",
      murPackage = "mise",
      murPV = "2026.8.12"
    }

sampleUnitDirs :: FilePath -> UnitDirs
sampleUnitDirs tmp =
  UnitDirs
    { udPath = tmp </> "unit",
      udOut = tmp </> "unit" </> "out",
      udWork = tmp </> "unit" </> "work"
    }

goVersionReq :: ProcessRequest
goVersionReq =
  ProcessRequest
    { prMode = ExecCmd "go" ["version"],
      prCwd = Just "/tmp/mndz/overlay-manager/run1/work",
      prEnv =
        Just
          [ ("HOME", "/home/operator"),
            ("GITHUB_TOKEN", "secret"),
            ("GNUPGHOME", "/home/operator/.gnupg"),
            ("SSH_AUTH_SOCK", "/tmp/ssh.sock"),
            ("SBCL_HOME", "/usr/lib64/sbcl"),
            ("SBCL_SOURCE_ROOT", "/usr/lib64/sbcl/src"),
            ("GOMODCACHE", "/tmp/mndz/overlay-manager/run1/work/go-mod"),
            ("XZ_OPT", "-T1 -9e")
          ],
      prStdin = "",
      prMeasure = Timed
    }

dockerArgv :: ProcessRequest -> Maybe [String]
dockerArgv req = case prMode req of
  ExecCmd "docker" args -> Just args
  _ -> Nothing

isDockerSub :: String -> ProcessRequest -> Bool
isDockerSub sub req =
  case dockerArgv req of
    Just (s : _) -> s == sub
    _ -> False

scriptedDocker ::
  IORef [ProcessRequest] ->
  (ProcessRequest -> IO ProcessResult) ->
  ProcessRequest ->
  IO ProcessResult
scriptedDocker reqsRef handle req = do
  atomicModifyIORef' reqsRef (\rs -> (req : rs, ()))
  handle req

sessionOkHandler :: ProcessRequest -> IO ProcessResult
sessionOkHandler req = case dockerArgv req of
  Just ("create" : _) -> pure (okResult "cid\n")
  Just ("start" : _) -> pure (okResult "")
  Just ("inspect" : _) -> pure (okResult "true\n")
  Just ("exec" : _) -> pure (okResult "go version go1.22.5 linux/amd64\n")
  Just ("rm" : _) -> pure (okResult "")
  Just ("ps" : _) -> pure (okResult "")
  _ -> pure (failResult ("unexpected docker: " <> show (prMode req)))

testDockerCreateArgs :: IO ()
testDockerCreateArgs =
  withSystemTempDirectory "mndz-docker-create-" $ \tmp -> do
    let dirs = sampleUnitDirs tmp
        args = materializeCreateArgs sampleDockerCfg sampleUnitRef dirs
        work = udWork dirs
        out = udOut dirs
        runRoot = tmp
    assertTrue "create not run" ("create" `elem` args)
    assertTrue "--rm" ("--rm" `elem` args)
    assertTrue "no docker run" ("run" `notElem` args)
    assertTrue "no --init" ("--init" `notElem` args)
    assertTrue "no restart" (not (any ("--restart" `isInfixOf`) args))
    assertTrue "--user host uid" (["--user", "1000:1000"] `isInfixOf` args)
    assertTrue
      "HOME=/home/builder"
      (any (("HOME=" <> materializeBuilderHome) `isInfixOf`) args)
    assertTrue
      "npm_config_nodedir=/usr"
      (any ("npm_config_nodedir=/usr" `isInfixOf`) args)
    assertTrue
      "npm_config_python"
      (any ("npm_config_python=/usr/bin/python3" `isInfixOf`) args)
    assertTrue
      "PYTHON=/usr/bin/python3"
      (any ("PYTHON=/usr/bin/python3" `isInfixOf`) args)
    assertTrue
      "no npm_config_offline"
      (not (any ("npm_config_offline" `isInfixOf`) args))
    assertTrue
      "work bind"
      (any (isInfixOf ("type=bind,src=" <> work <> ",dst=" <> work)) args)
    assertTrue
      "out bind"
      (any (isInfixOf ("type=bind,src=" <> out <> ",dst=" <> out)) args)
    assertTrue
      "run root is not a bind"
      (not (any (isInfixOf ("src=" <> runRoot <> ",dst=" <> runRoot)) args))
    assertTrue
      "managed tree read-only at /var/db/repos/gentoo"
      (["--mount", "type=bind,src=/managed/gentoo,dst=/var/db/repos/gentoo,readonly"] `isInfixOf` args)
    assertTrue "PID 1 sleep infinity" (["sleep", "infinity"] `isInfixOf` args)
    assertTrue "image tag" (defaultMaterializeImage `elem` args)
    assertTrue "owner labels" (sampleLabelFlags (mdcRunId sampleDockerCfg) `isInfixOf` args)

testDockerExecGoVersion :: IO ()
testDockerExecGoVersion = do
  let name = materializeSessionName sampleDockerCfg sampleUnitRef
      args = materializeExecArgs sampleDockerCfg name Nothing goVersionReq
      wrapped = wrapMaterializeExecRequest sampleDockerCfg name Nothing goVersionReq
  assertTrue "exec not run" ("exec" `elem` args)
  assertTrue "no docker run" ("run" `notElem` args)
  assertTrue "--user host uid" (["--user", "1000:1000"] `isInfixOf` args)
  assertTrue "workdir" (["--workdir", "/tmp/mndz/overlay-manager/run1/work"] `isInfixOf` args)
  assertTrue "inner go version" (["go", "version"] `isInfixOf` args)
  assertTrue "named session" (name `elem` args)
  assertTrue "no GITHUB_TOKEN" (not (any ("GITHUB_TOKEN" `isInfixOf`) args))
  assertTrue "no GNUPGHOME" (not (any ("GNUPGHOME" `isInfixOf`) args))
  assertTrue "no SSH_AUTH_SOCK" (not (any ("SSH_AUTH_SOCK" `isInfixOf`) args))
  assertTrue "no SBCL_HOME" (not (any ("SBCL_HOME" `isInfixOf`) args))
  assertTrue "no SBCL_SOURCE_ROOT" (not (any ("SBCL_SOURCE_ROOT" `isInfixOf`) args))
  assertTrue "keeps GOMODCACHE" (any ("GOMODCACHE=" `isInfixOf`) args)
  assertTrue "keeps XZ_OPT" (any ("XZ_OPT=" `isInfixOf`) args)
  assertTrue "no -i when stdin empty" ("-i" `notElem` args)
  let withStdin = goVersionReq {prStdin = "payload"}
      iArgs = materializeExecArgs sampleDockerCfg name Nothing withStdin
  assertTrue "-i when stdin non-empty" ("-i" `elem` iArgs)
  assertEq "cwd consumed" Nothing (prCwd wrapped)
  assertEq "env not on host docker" Nothing (prEnv wrapped)

testDockerSessionNameAndLabels :: IO ()
testDockerSessionNameAndLabels =
  withSystemTempDirectory "mndz-docker-name-" $ \tmp -> do
    let slashUnit =
          MaterializeUnitRef
            { murCategory = "dev-lang",
              murPackage = "go/compiler",
              murPV = "1.22.0"
            }
        name = materializeSessionName sampleDockerCfg slashUnit
        args = materializeCreateArgs sampleDockerCfg slashUnit (sampleUnitDirs tmp)
    assertTrue "product prefix" ("mndz-mat-" `isInfixOf` name)
    assertTrue "run id" (mdcRunId sampleDockerCfg `isInfixOf` name)
    assertTrue "category" ("dev-lang" `isInfixOf` name)
    assertTrue "slash became dash" ("go-compiler" `isInfixOf` name)
    assertTrue "no slash in name" ('/' `notElem` name)
    assertTrue "pv" ("1.22.0" `isInfixOf` name)
    assertTrue "owner labels" (sampleLabelFlags (mdcRunId sampleDockerCfg) `isInfixOf` args)

testDockerSessionBracket :: IO ()
testDockerSessionBracket =
  withSystemTempDirectory "mndz-docker-bracket-" $ \tmp -> do
    reqsRef <- newIORef ([] :: [ProcessRequest])
    let run = scriptedDocker reqsRef sessionOkHandler
        dirs = sampleUnitDirs tmp
    result <-
      withUnitMaterializeSession noopMetrics productionCgroupRoots run sampleDockerCfg sampleUnitRef dirs $ \runner -> do
        res <- runner goVersionReq
        assertEq "exec ok" ExitSuccess (prExitCode res)
        pure (Right (prStdout res))
    out <- assertRight "session ok" result
    assertTrue "go version stdout" ("go1.22.5" `isInfixOf` out)
    reqs <- reverse <$> readIORef reqsRef
    let subs = mapMaybe dockerArgv reqs
        heads = mapMaybe listToMaybe subs
    assertTrue "created once" (length (filter (== "create") heads) == 1)
    assertTrue "started" ("start" `elem` heads)
    assertTrue "inspected" ("inspect" `elem` heads)
    case [args | args@("exec" : _) <- subs] of
      [["exec", "--user", "0:0", _, "sh", "-c", script], workload] -> do
        assertTrue "setup uses four jobs" ("(jobs=4;" `isInfixOf` script)
        assertTrue "workload uses operator identity" (["--user", "1000:1000"] `isInfixOf` workload)
      _ -> fail "expected privileged setup before the workload"
    assertTrue "rm -f" (any (\a -> ["rm", "-f"] `isInfixOf` a) subs)
    assertTrue "no per-command run" ("run" `notElem` heads)
    -- Exception path also rm -f.
    reqs2 <- newIORef ([] :: [ProcessRequest])
    let run2 = scriptedDocker reqs2 sessionOkHandler
    threw <-
      try @SomeException $
        withUnitMaterializeSession noopMetrics productionCgroupRoots run2 sampleDockerCfg sampleUnitRef dirs $ \_ ->
          throwIO (userError "boom")
    case threw of
      Left _ -> pure ()
      Right _ -> fail "expected exception"
    reqsEx <- reverse <$> readIORef reqs2
    assertTrue
      "rm after exception"
      (any (isDockerSub "rm") reqsEx)

testDockerSessionCreateFail :: IO ()
testDockerSessionCreateFail =
  withSystemTempDirectory "mndz-docker-create-fail-" $ \tmp -> do
    reqsRef <- newIORef ([] :: [ProcessRequest])
    execRan <- newIORef False
    let handle req = case dockerArgv req of
          Just ("create" : _) -> pure (failResult "image missing")
          Just ("rm" : _) -> pure (okResult "")
          _ -> pure (failResult ("should not continue: " <> show (prMode req)))
        run = scriptedDocker reqsRef handle
    err <-
      assertLeft "create fail"
        =<< withUnitMaterializeSession
          noopMetrics
          productionCgroupRoots
          run
          sampleDockerCfg
          sampleUnitRef
          (sampleUnitDirs tmp)
          ( \_ -> do
              writeIORef execRan True
              pure (Right ())
          )
    assertTrue "create error" ("could not create materialize session" `T.isInfixOf` err)
    ran <- readIORef execRan
    assertTrue "continuation not run" (not ran)
    reqs <- reverse <$> readIORef reqsRef
    let heads =
          mapMaybe
            ( \r -> case dockerArgv r of
                Just (h : _) -> Just h
                _ -> Nothing
            )
            reqs
    assertTrue "no start after create fail" ("start" `notElem` heads)
    assertTrue "no exec after create fail" ("exec" `notElem` heads)

testDockerSessionSetupFail :: IO ()
testDockerSessionSetupFail =
  withSystemTempDirectory "mndz-docker-setup-fail-" $ \tmp -> do
    reqsRef <- newIORef []
    let cfg = sampleDockerCfg {mdcImage = "example/override:local"}
        run = scriptedDocker reqsRef $ \req -> case dockerArgv req of
          Just ("exec" : "--user" : "0:0" : _) -> pure (failResult "read-only file system")
          _ -> sessionOkHandler req
    err <-
      assertLeft "configuration fails"
        =<< withUnitMaterializeSession
          noopMetrics
          productionCgroupRoots
          run
          cfg
          sampleUnitRef
          (sampleUnitDirs tmp)
          (const (fail "workload started after configuration failure" :: IO (Either T.Text ())))
    assertTrue "error names make.conf" ("/etc/portage/make.conf" `T.isInfixOf` err)
    calls <- reverse . mapMaybe dockerArgv <$> readIORef reqsRef
    assertTrue "uses override image" (any (elem "example/override:local") calls)
    assertEq "removes failed setup" ["rm", "-f", materializeSessionName cfg sampleUnitRef] (last calls)

testDockerSessionDeadExec :: IO ()
testDockerSessionDeadExec =
  withSystemTempDirectory "mndz-docker-dead-exec-" $ \tmp -> do
    reqsRef <- newIORef ([] :: [ProcessRequest])
    inspectN <- newIORef (0 :: Int)
    let handle req = case dockerArgv req of
          Just ("create" : _) -> pure (okResult "cid\n")
          Just ("start" : _) -> pure (okResult "")
          Just ("inspect" : _) -> do
            n <- atomicModifyIORef' inspectN (\x -> (x + 1, x + 1))
            if n == 1
              then pure (okResult "true\n")
              else pure (okResult "false\n")
          Just ("exec" : "--user" : "0:0" : _) -> pure (okResult "")
          Just ("exec" : _) -> pure (failResult "container is not running")
          Just ("rm" : _) -> pure (okResult "")
          _ -> pure (failResult ("unexpected: " <> show (prMode req)))
        run = scriptedDocker reqsRef handle
    err <-
      assertLeft "dead exec"
        =<< withUnitMaterializeSession
          noopMetrics
          productionCgroupRoots
          run
          sampleDockerCfg
          sampleUnitRef
          (sampleUnitDirs tmp)
          ( \runner -> do
              res <- runner goVersionReq
              if prExitCode res == ExitSuccess
                then pure (Right ())
                else pure (Left (T.pack (prStderr res)))
          )
    assertTrue "dead session message" ("materialize session is not running" `T.isInfixOf` err)
    reqs <- reverse <$> readIORef reqsRef
    let heads =
          mapMaybe
            ( \r -> case dockerArgv r of
                Just (h : _) -> Just h
                _ -> Nothing
            )
            reqs
    assertEq "still one create" 1 (length (filter (== "create") heads))

testDockerSequentialSessions :: IO ()
testDockerSequentialSessions =
  withSystemTempDirectory "mndz-docker-seq-" $ \tmp -> do
    reqsRef <- newIORef ([] :: [ProcessRequest])
    let run = scriptedDocker reqsRef sessionOkHandler
        unit1 =
          sampleUnitRef {murPV = "0.1.0"}
        unit2 =
          sampleUnitRef {murPV = "0.2.0"}
        dirs1 =
          (sampleUnitDirs tmp)
            { udWork = tmp </> "u1" </> "work",
              udOut = tmp </> "u1" </> "out"
            }
        dirs2 =
          (sampleUnitDirs tmp)
            { udWork = tmp </> "u2" </> "work",
              udOut = tmp </> "u2" </> "out"
            }
    r1 <-
      withUnitMaterializeSession noopMetrics productionCgroupRoots run sampleDockerCfg unit1 dirs1 $ \runner -> do
        _ <- runner goVersionReq
        pure (Right ())
    r2 <-
      withUnitMaterializeSession noopMetrics productionCgroupRoots run sampleDockerCfg unit2 dirs2 $ \runner -> do
        _ <- runner goVersionReq
        pure (Right ())
    _ <- assertRight "pv1" r1
    _ <- assertRight "pv2" r2
    reqs <- reverse <$> readIORef reqsRef
    let heads =
          mapMaybe
            ( \r -> case dockerArgv r of
                Just (h : _) -> Just h
                _ -> Nothing
            )
            reqs
        createNames =
          [ n
          | req <- reqs,
            Just args <- [dockerArgv req],
            "create" : _ <- [args],
            n <- nameFlags args
          ]
        name1 = materializeSessionName sampleDockerCfg unit1
        name2 = materializeSessionName sampleDockerCfg unit2
    assertEq "two creates" 2 (length (filter (== "create") heads))
    assertEq "two rms" 2 (length (filter (== "rm") heads))
    assertTrue "distinct names" (name1 /= name2)
    assertTrue "name1 created" (name1 `elem` createNames)
    assertTrue "name2 created" (name2 `elem` createNames)
    -- First rm must appear before second create.
    let indexed = zip [0 :: Int ..] heads
        firstRm = [i | (i, "rm") <- indexed]
        creates = [i | (i, "create") <- indexed]
    case (firstRm, creates) of
      (r : _, _ : c2 : _) ->
        assertTrue "rm before second create" (r < c2)
      _ -> fail "expected two creates and at least one rm"

nameFlags :: [String] -> [String]
nameFlags [] = []
nameFlags ("--name" : n : rest) = n : nameFlags rest
nameFlags (_ : rest) = nameFlags rest

-- | One line of the sweep's container listing.
sweepRow :: String -> String -> String -> Maybe Owner -> String
sweepRow cid name runId owner =
  intercalate "\t" [cid, name, runId, maybe "" (show . ownerPid) owner, maybe "" show (ownerStart =<< owner)] <> "\n"

testDockerSweep :: IO ()
testDockerSweep = withForeignProcess $ \_ live -> do
  self <- currentOwner
  reqsRef <- newIORef ([] :: [ProcessRequest])
  let reused = live {ownerStart = succ <$> ownerStart live}
      unverified = live {ownerStart = Nothing}
      listing =
        concat
          [ sweepRow "c1" "alive" "r1" (Just live),
            sweepRow "c2" "unverified" "r2" (Just unverified),
            sweepRow "c3" "gone" "r3" (Just goneOwner),
            sweepRow "c4" "reused" "r4" (Just reused),
            sweepRow "c5" "unlabelled" "" Nothing,
            sweepRow "c6" "own" "r6" (Just self),
            "c7\tunreadable\n"
          ]
      handle req = case dockerArgv req of
        Just ("ps" : _) -> pure (okResult listing)
        Just ("rm" : _) -> pure (okResult "")
        _ -> pure (failResult ("unexpected sweep: " <> show (prMode req)))
  swept <- sweepStaleContainers (scriptedDocker reqsRef handle) self
  assertEq
    "every item but the sweeping process's own, with its cause"
    [ SweptItem SweepContainer "alive" (Just "r1") (Just live) OwnerAlive SweepKept,
      SweptItem SweepContainer "unverified" (Just "r2") (Just unverified) OwnerUnverified SweepKept,
      SweptItem SweepContainer "gone" (Just "r3") (Just goneOwner) OwnerGone SweepRemoved,
      SweptItem SweepContainer "reused" (Just "r4") (Just reused) OwnerPidReused SweepRemoved,
      SweptItem SweepContainer "unlabelled" Nothing Nothing OwnerUnrecorded SweepRemoved
    ]
    swept
  calls <- reverse . mapMaybe dockerArgv <$> readIORef reqsRef
  assertEq
    "one listing, then the removals"
    [ [ "ps",
        "-a",
        "--filter",
        "label=mndz.overlay-manager=1",
        "--format",
        "{{.ID}}\t{{.Names}}\t{{.Label \"mndz.overlay-manager.run\"}}\t{{.Label \"mndz.overlay-manager.pid\"}}\t{{.Label \"mndz.overlay-manager.start\"}}"
      ],
      ["rm", "-f", "c3"],
      ["rm", "-f", "c4"],
      ["rm", "-f", "c5"]
    ]
    calls

testDockerSweepFailures :: IO ()
testDockerSweepFailures = do
  self <- currentOwner
  let listing = sweepRow "c1" "first" "r1" (Just goneOwner) <> sweepRow "c2" "second" "r1" (Just goneOwner)
      results handle = map (\i -> (swName i, swResult i)) <$> sweepStaleContainers handle self
      refusing refuse req = case dockerArgv req of
        Just ("ps" : _) -> pure (okResult listing)
        Just ["rm", "-f", "c1"] -> refuse
        _ -> pure (okResult "")
  assertEq "refused removal" [("first", SweepFailed "permission denied"), ("second", SweepRemoved)]
    =<< results (refusing (pure (failResult "permission denied\n")))
  thrown <- results (refusing (throwIO (userError "docker is missing")))
  assertEq "a removal that throws" [("second", SweepRemoved)] (drop 1 thrown)
  reqsRef <- newIORef ([] :: [ProcessRequest])
  assertEq "failed listing" [] =<< results (scriptedDocker reqsRef (\_ -> pure (failResult "docker daemon down")))
  assertEq "nothing after a failed listing" 1 . length =<< readIORef reqsRef
  assertEq "a listing that throws" [] =<< results (\_ -> throwIO (userError "docker is missing"))

-- | 'removeContainer' over a clock that only its own delays move. Each
-- listing is given the seconds waited so far.
testConfirmedRemoval :: IO ()
testConfirmedRemoval = do
  let removal rmResult listing = do
        elapsed <- newIORef (0 :: Int)
        reqsRef <- newIORef ([] :: [ProcessRequest])
        let clock =
              RemovalClock
                { rcNow = (\s -> 7_000_000_000 + fromIntegral s * 1_000_000_000) <$> readIORef elapsed,
                  rcDelay = \us -> assertEq "polls every second" 1_000_000 us >> atomicModifyIORef' elapsed (\s -> (s + 1, ()))
                }
            handle req = case dockerArgv req of
              Just ("rm" : _) -> pure rmResult
              Just ("ps" : _) -> listing <$> readIORef elapsed
              _ -> pure (failResult "unexpected")
        result <- removeContainer clock (scriptedDocker reqsRef handle) "mndz-smoke-r1.a"
        listings <- length . filter (isDockerSub "ps") <$> readIORef reqsRef
        waited <- readIORef elapsed
        pure (result, listings, waited)
      busy = failResult "removal of container mndz-smoke-r1.a is already in progress"
      busyText = "removal of container mndz-smoke-r1.a is already in progress"
      listed = okResult "other\nmndz-smoke-r1.a\n"
  assertEq "success needs no listing" (Right (), 0, 0) =<< removal (okResult "") (const listed)
  assertEq "gone at the first listing" (Right (), 1, 0) =<< removal busy (const (okResult "other\n"))
  assertEq "gone after five seconds" (Right (), 6, 5) =<< removal busy (\s -> if s < 5 then listed else okResult "")
  assertEq "still listed" (Left (busyText <> "; still listed after 60 seconds"), 61, 60) =<< removal busy (const listed)
  assertEq "listings fail" (Left (busyText <> "; could not list containers: daemon down"), 61, 60) =<< removal busy (const (failResult "daemon down"))
  assertEq "a failed listing, then an empty one" (Right (), 2, 1) =<< removal busy (\s -> if s < 1 then failResult "daemon down" else okResult "")
  -- As a pattern, the name matches both of these.
  assertEq "names are compared whole" (Right (), 1, 0) =<< removal busy (const (okResult "mndz-smoke-r1.a-prefix\nmndz-smoke-r1xa\n"))

------------------------------------------------------------------------
-- Production mk*Ops / runners via scripted CommandRunner
------------------------------------------------------------------------

okResult :: String -> ProcessResult
okResult out =
  ProcessResult
    { prExitCode = ExitSuccess,
      prStdout = out,
      prStderr = ""
    }

failResult :: String -> ProcessResult
failResult err =
  ProcessResult
    { prExitCode = ExitFailure 1,
      prStdout = "",
      prStderr = err
    }

execCmd :: ProcessRequest -> Maybe (String, [String])
execCmd req = case prMode req of
  ExecCmd cmd args -> Just (cmd, args)
  ShellCmd _ -> Nothing

-- | Archive path argument after @-cJf@ / @-acf@ / @-f@.
tarArchivePath :: [String] -> Maybe FilePath
tarArchivePath = go
  where
    go [] = Nothing
    go ("-cJf" : p : _) = Just p
    go ("-acf" : p : _) = Just p
    go ("-f" : p : _) = Just p
    go (_ : rest) = go rest

archivePathFromArgs :: [String] -> Maybe FilePath
archivePathFromArgs = tarArchivePath

-- | Minimal bytes that pass 'verifyXzFile' (xz magic only).
writeFakeXz :: FilePath -> IO ()
writeFakeXz path = BS.writeFile path xzMagicPrefix

testNpmMkCommandRunner :: IO ()
testNpmMkCommandRunner =
  withSystemTempDirectory "mndz-npm-mk-" $ \outDir -> do
    slot <- newPackSlot
    reqsRef <- newIORef ([] :: [ProcessRequest])
    let successRun req = do
          atomicModifyIORef' reqsRef (\rs -> (req : rs, ()))
          case execCmd req of
            Just ("node", ["--version"]) -> pure (okResult "v20.19.0\n")
            Just ("npm", args)
              | "pack" `elem` args -> do
                  case prCwd req of
                    Just workDir -> writeFile (workDir </> "pkg-1.0.0.tgz") "packed"
                    Nothing -> pure ()
                  pure (okResult "")
              | "--cache" `elem` args -> pure (okResult "")
              | otherwise -> pure (failResult ("unexpected npm: " <> show args))
            Just ("tar", args) -> do
              for_ (tarArchivePath args) writeFakeXz
              pure (okResult "")
            _ -> pure (failResult ("unexpected: " <> show (prMode req)))
        failRun req = case execCmd req of
          Just ("node", ["--version"]) -> pure (failResult "node missing")
          _ -> pure (failResult "should not run")
    path <-
      assertRight "npm mk success"
        =<< buildNpmDepsTarball
          (mkNpmCacheOps 4 slot successRun)
          noopNpmProgress
          "left-pad"
          "1.0.0"
          "18.0.0"
          outDir
          outDir
          "left-pad-1.0.0-npm-cache.tar.xz"
    assertEq "out path" (outDir </> "left-pad-1.0.0-npm-cache.tar.xz") path
    exists <- doesFileExist path
    assertTrue "tarball written" exists
    -- Non-Cargo pack sees the closed-over thread count on XZ_OPT.
    reqs <- reverse <$> readIORef reqsRef
    let tarReqs =
          [ r
          | r <- reqs,
            case prMode r of
              ExecCmd "tar" _ -> True
              _ -> False
          ]
    case tarReqs of
      [] -> fail "npm pack did not invoke tar"
      (tarReq : _) -> case prEnv tarReq of
        Just env ->
          case lookup "XZ_OPT" env of
            Just v -> do
              assertTrue "npm XZ_OPT -T4" ("-T4" `isInfixOf` v)
              assertTrue "npm XZ_OPT -9e" ("-9e" `isInfixOf` v)
              assertEq "npm XZ_OPT exact" (xzOptValue 4) v
            Nothing -> fail "npm tar missing XZ_OPT"
        Nothing -> fail "npm tar missing env"
    err <-
      assertLeft "npm mk host fail"
        =<< buildNpmDepsTarball
          (mkNpmCacheOps 1 slot failRun)
          noopNpmProgress
          "pkg"
          "1.0.0"
          "18.0.0"
          outDir
          outDir
          "x.tar.xz"
    assertTrue "image node error" ("could not determine materialize image Node version" `T.isInfixOf` err)

testBunMkCommandRunner :: IO ()
testBunMkCommandRunner =
  withSystemTempDirectory "mndz-bun-mk-" $ \outDir -> do
    slot <- newPackSlot
    let successRun req = case execCmd req of
          Just ("bun", ["--version"]) -> pure (okResult "1.2.3\n")
          Just ("git", "clone" : args) -> do
            let dest = last args
            createDirectoryIfMissing True dest
            TIO.writeFile (dest </> "bun.lock") "{}"
            pure (okResult "")
          Just ("bun", "install" : _) -> pure (okResult "")
          Just ("tar", args) -> do
            for_ (tarArchivePath args) writeFakeXz
            pure (okResult "")
          _ -> pure (failResult ("unexpected: " <> show (prMode req)))
        failRun req = case execCmd req of
          Just ("bun", ["--version"]) -> pure (okResult "1.2.3\n")
          Just ("git", "clone" : _) -> pure (failResult "clone offline")
          _ -> pure (failResult "should not run")
    path <-
      assertRight "bun mk success"
        =<< buildBunDepsTarball
          ((mkBunCacheOps 1 slot successRun) {bcoFreeBytes = plentyOfSpace})
          noopBunProgress
          BunCache
          "owner"
          "repo"
          "v"
          "0.1.0"
          "1.0.0"
          outDir
          outDir
          "repo-0.1.0-bun-cache.tar.xz"
    exists <- doesFileExist path
    assertTrue "bun tarball" exists
    err <-
      assertLeft "bun mk clone fail"
        =<< buildBunDepsTarball
          ((mkBunCacheOps 1 slot failRun) {bcoFreeBytes = plentyOfSpace})
          noopBunProgress
          BunCache
          "o"
          "r"
          "v"
          "0.1.0"
          "1.0.0"
          outDir
          outDir
          "x.tar.xz"
    assertTrue "clone error" ("git clone failed" `T.isInfixOf` err)

-- | The BunCache install asks for the Linux packages of every CPU. The
-- InstallTree install asks for those of amd64 and arm64, and only for what the
-- root and the compile folder need.
testBunInstallPlatforms :: IO ()
testBunInstallPlatforms = do
  assertEq "BunCache" ["install", "--frozen-lockfile", "--cache-dir", "CACHE", "--os", "linux", "--cpu", "*"] =<< installArgs BunCache
  forM_ ["packages/cli", "packages/app"] $ \folder ->
    assertEq
      ("InstallTree in " <> folder)
      ["install", "--frozen-lockfile", "--cache-dir", "CACHE", "--os", "linux", "--cpu", "x64", "--cpu", "arm64", "--filter", "./", "--filter", "./" <> folder]
      =<< installArgs (InstallTree (\_ -> pure (Right folder)))
  where
    installArgs mode = withSystemTempDirectory "mndz-bun-platforms-" $ \outDir -> do
      slot <- newPackSlot
      installs <- newIORef []
      let run req = case execCmd req of
            Just ("bun", ["--version"]) -> pure (okResult "1.2.3\n")
            Just ("git", "clone" : args) -> do
              createDirectoryIfMissing True (last args)
              TIO.writeFile (last args </> "bun.lock") "{}"
              pure (okResult "")
            Just ("bun", args@("install" : _)) -> do
              modifyIORef' installs (<> [[if a == outDir </> "bun-cache" then "CACHE" else a | a <- args]])
              for_ (prCwd req) $ \clone -> createDirectoryIfMissing True (clone </> "node_modules")
              pure (okResult "")
            Just ("tar", args) -> do
              for_ (tarArchivePath args) writeFakeXz
              pure (okResult "")
            _ -> pure (failResult ("unexpected: " <> show (prMode req)))
      _ <-
        assertRight "build"
          =<< buildBunDepsTarball ((mkBunCacheOps 1 slot run) {bcoFreeBytes = plentyOfSpace, bcoCheckArm64 = \_ _ _ _ -> pure (Right ())}) noopBunProgress mode "owner" "repo" "v" "0.1.0" "1.0.0" outDir outDir "x.tar.xz"
      calls <- readIORef installs
      case calls of
        [args] -> pure args
        _ -> fail ("expected one bun install, got " <> show calls)

testVendorMkCommandRunner :: IO ()
testVendorMkCommandRunner =
  withSystemTempDirectory "mndz-vendor-mk-" $ \outDir -> do
    slot <- newPackSlot
    let goMod =
          T.unlines
            [ "module example.com/pkg",
              "go 1.22.0"
            ]
        successRun req = case execCmd req of
          Just ("git", "clone" : args) -> do
            let dest = last args
            createDirectoryIfMissing True dest
            TIO.writeFile (dest </> "go.mod") goMod
            pure (okResult "")
          Just ("go", ["version"]) ->
            pure (okResult "go version go1.22.5 linux/amd64\n")
          Just ("go", "mod" : _) -> pure (okResult "")
          Just ("tar", args) -> do
            for_ (tarArchivePath args) writeFakeXz
            pure (okResult "")
          _ -> pure (failResult ("unexpected: " <> show (prMode req)))
        failRun req = case execCmd req of
          Just ("git", "clone" : _) -> pure (failResult "network down")
          _ -> pure (failResult "should not run")
    res <-
      assertRight "vendor mk success"
        =<< buildVendorTarball
          ((mkVendorOps 1 slot successRun) {voFreeBytes = plentyOfSpace})
          noopVendorProgress
          "owner"
          "repo"
          "v"
          "0.1.0"
          Nothing
          outDir
          outDir
          "pkg-0.1.0-vendor.tar.xz"
    assertEq "go.mod version" (Just "1.22.0") (vrGoModVersion res)
    exists <- doesFileExist (vrTarballPath res)
    assertTrue "vendor tarball" exists
    vendorFail <-
      buildVendorTarball
        ((mkVendorOps 1 slot failRun) {voFreeBytes = plentyOfSpace})
        noopVendorProgress
        "o"
        "r"
        "v"
        "0.1.0"
        Nothing
        outDir
        outDir
        "x.tar.xz"
    case vendorFail of
      Left err -> assertTrue "clone error" ("git clone failed" `T.isInfixOf` err)
      Right _ -> fail "expected vendor clone failure"

pycargoFailureSummary :: IO ()
pycargoFailureSummary =
  withSystemTempDirectory "mndz-pycargo-fail-" $ \tmp -> do
    downloadFailure tmp
    checksumFailure tmp
    stdoutAfterStderr tmp
    noErrorSubstring tmp
    successLeavesNoLog tmp
    unwritableLog tmp
  where
    scripted code out err _req =
      pure
        ProcessResult
          { prExitCode = code,
            prStdout = out,
            prStderr = err
          }
    invoke unit code out err = do
      slot <- newPackSlot
      let work = unit </> "work"
          distDir = work </> "distdir"
          logPath = unit </> "pycargoebuild.log"
      createDirectoryIfMissing True distDir
      result <-
        coPycargoebuild
          ((mkCargoOps 1 1 slot (scripted code out err)) {coFreeBytes = plentyOfSpace})
          (work </> "pkg.ebuild")
          (work </> "src")
          (unit </> "out" </> "pkg-crates.tar.xz")
          distDir
      pure (result, logPath)
    assertHas label needle hay =
      assertTrue label (needle `T.isInfixOf` hay)
    assertLacks label needle hay =
      assertTrue label (not (needle `T.isInfixOf` hay))
    assertOrder label earlier later hay = do
      let earlierAt = T.length (fst (T.breakOn earlier hay))
          laterAt = T.length (fst (T.breakOn later hay))
      assertHas (label <> " earlier") earlier hay
      assertHas (label <> " later") later hay
      assertTrue label (earlierAt < laterAt)
    downloadStderr =
      unlines
        [ "!!! Section 'mndz' in repos.conf refers to a nonexistent directory: /var/db/repos/mndz",
          "[#a1b2c3 1.2MiB/3.4MiB(35%)] NOTICE: Download of https://github.com/storytold/egui started",
          "[#a1b2c3 0B/0B(0%)] NOTICE: Download aborted.",
          "[ERROR] CUID#31 - Download aborted.",
          "URI=https://github.com/storytold/egui/archive/6d518fc.tar.gz",
          "Failed to resolve the hostname github.com, cause: Temporary failure in name resolution",
          "subprocess.CalledProcessError: Command 'aria2c' returned non-zero exit status 19."
        ]
    downloadFailure tmp = do
      (result, logPath) <-
        invoke (tmp </> "download") (ExitFailure 1) "" downloadStderr
      err <- assertLeft "download" result
      assertTrue "exit 1" ("pycargoebuild failed (exit 1)" `T.isPrefixOf` err)
      assertHas "indented error" "    [ERROR] CUID#31 - Download aborted." err
      assertHas
        "indented called"
        "    subprocess.CalledProcessError: Command 'aria2c' returned non-zero exit status 19."
        err
      assertOrder
        "error before called"
        "    [ERROR] CUID#31 - Download aborted."
        "CalledProcessError"
        err
      assertHas "log path" ("log: " <> T.pack logPath) err
      assertLacks "no notice" "NOTICE" err
      assertLacks "no section" "!!! Section" err
      assertLacks "no resolve" "Failed to resolve" err
      logged <- TIO.readFile logPath
      assertHas "log notice" "NOTICE" logged
      assertHas "log section" "!!! Section" logged
      assertHas "log resolve" "Failed to resolve" logged
      assertHas "log error" "[ERROR] CUID#31 - Download aborted." logged
      assertHas "log called" "CalledProcessError" logged
      assertHas "log status" "status 19" logged
      assertOrder "stderr before stdout label" "Failed to resolve" "stdout:" logged
    checksumFailure tmp = do
      let stderrOut =
            unlines
              [ "NOTICE: checksum fetch",
                "ChecksumMismatchError: Checksum mismatch for /work/distdir/serde-1.0.200.crate",
                "current: deadbeef",
                "expected: cafebabe"
              ]
      (result, logPath) <-
        invoke (tmp </> "checksum") (ExitFailure 1) "" stderrOut
      err <- assertLeft "checksum" result
      assertHas
        "indented checksum"
        "    ChecksumMismatchError: Checksum mismatch for /work/distdir/serde-1.0.200.crate"
        err
      assertLacks "no notice" "NOTICE" err
      assertLacks "no current" "current:" err
      assertLacks "no expected" "expected:" err
      logged <- TIO.readFile logPath
      assertHas "log keeps checksum context" "expected:" logged
    stdoutAfterStderr tmp = do
      (result, _) <-
        invoke
          (tmp </> "stdout")
          (ExitFailure 1)
          "tool error on stdout\n"
          "[ERROR] Download aborted.\n"
      err <- assertLeft "stdout order" result
      assertOrder
        "stderr quote before stdout quote"
        "    [ERROR] Download aborted."
        "    tool error on stdout"
        err
    noErrorSubstring tmp = do
      (result, logPath) <-
        invoke
          (tmp </> "nosub")
          (ExitFailure 7)
          ""
          "materialize session is not running\n"
      err <- assertLeft "no substring" result
      assertTrue
        "headline"
        ("pycargoebuild failed (exit 7)" `T.isPrefixOf` err)
      assertTrue
        "no indented quote"
        (not (any (T.isPrefixOf "    ") (T.lines err)))
      assertHas "names log" ("log: " <> T.pack logPath) err
      logged <- TIO.readFile logPath
      assertHas "log keeps session line" "materialize session is not running" logged
    successLeavesNoLog tmp = do
      (result, logPath) <-
        invoke (tmp </> "ok") ExitSuccess "error on success is not a failure\n" ""
      assertEq "exit zero" (Right ()) result
      exists <- doesFileExist logPath
      assertTrue "success writes no log" (not exists)
    unwritableLog tmp = do
      slot <- newPackSlot
      let unit = tmp </> "unwritable"
          logPath = unit </> "pycargoebuild.log"
          work = unit </> "work"
          distDir = work </> "distdir"
      createDirectoryIfMissing True distDir
      bracket_
        (setPermissions unit (dirPerms False))
        (setPermissions unit (dirPerms True))
        $ do
          result <-
            coPycargoebuild
              ( mkCargoOps
                  1
                  1
                  slot
                  ( scripted
                      (ExitFailure 1)
                      ""
                      "NOTICE: aria2c notice only\n[ERROR] Download aborted.\n"
                  )
              )
              (work </> "pkg.ebuild")
              (work </> "src")
              (unit </> "out" </> "pkg-crates.tar.xz")
              distDir
          err <- assertLeft "unwritable" result
          assertHas "not written" "was not written" err
          assertHas "still quotes error" "    [ERROR] Download aborted." err
          assertLacks "notice stays out" "NOTICE" err
          exists <- doesFileExist logPath
          assertTrue "log was not created" (not exists)
    dirPerms canWrite =
      emptyPermissions
        { readable = True,
          writable = canWrite,
          executable = True,
          searchable = True
        }

testCargoMkCommandRunner :: IO ()
testCargoMkCommandRunner =
  withSystemTempDirectory "mndz-cargo-mk-" $ \tmp -> do
    slot <- newPackSlot
    let outDir = tmp </> "out"
        -- Shared scratch so scripted git clone can drop a crate into a known
        -- distdir is awkward; instead pack path is exercised by real tar via
        -- productionCommandRunner for extract/archive only when pycargo stub
        -- leaves distdir empty and lock has no registry pkgs → empty stage pack.
        successRun req = case execCmd req of
          Just ("git", "clone" : args) -> do
            let dest = last args
            createDirectoryIfMissing True dest
            TIO.writeFile
              (dest </> "Cargo.lock")
              "# empty registry set\nversion = 4\n"
            TIO.writeFile
              (dest </> "Cargo.toml")
              "[package]\nname = \"pkg\"\nrust-version = \"1.85.0\"\n"
            pure (okResult "")
          Just ("pycargoebuild", args) -> do
            assertTrue
              "use-crate-tarball mode"
              ("--use-crate-tarball" `elem` args)
            for_
              [ "-u",
                "-c",
                "--crate-tarball",
                "--no-write-crate-tarball",
                "-w",
                "--write-crate-tarball"
              ]
              ( \flag ->
                  assertTrue
                    ("absent " <> flag)
                    (flag `notElem` args)
              )
            case dropWhile (/= "-i") args of
              ("-i" : ebuildPath : _) ->
                TIO.writeFile ebuildPath (donorEbuild <> "\n# pycargo\n")
              _ -> pure ()
            -- Deliberately do not write the tarball (manager pack owns it).
            pure (okResult "")
          Just ("tar", _) ->
            -- Real pack: empty registry set → stage only cargo_home/gentoo,
            -- then archive. Delegate so the archive actually lands.
            productionCommandRunner req
          _ -> pure (failResult ("unexpected: " <> show (prMode req)))
        failRun req = case execCmd req of
          Just ("git", "clone" : _) -> pure (failResult "clone refused")
          _ -> pure (failResult "should not run")
    createDirectoryIfMissing True outDir
    res <-
      assertRight "cargo mk success"
        =<< buildCargoCratesTarball
          ((mkCargoOps 1 1 slot successRun) {coFreeBytes = plentyOfSpace})
          noopCargoProgress
          "owner"
          "repo"
          "v"
          "0.1.0"
          Nothing
          Nothing
          CargoGitTag
          donorEbuild
          Nothing
          False
          (PackageKey "test/pkg")
          Nothing
          "pkg"
          outDir
          outDir
          "pkg-0.1.0-crates.tar.xz"
    assertEq "msrv" "1.85.0" (crMsrv res)
    exists <- doesFileExist (crTarballPath res)
    assertTrue "crates tarball" exists
    cargoFail <-
      buildCargoCratesTarball
        ((mkCargoOps 1 1 slot failRun) {coFreeBytes = plentyOfSpace})
        noopCargoProgress
        "o"
        "r"
        "v"
        "0.1.0"
        Nothing
        Nothing
        CargoGitTag
        donorEbuild
        Nothing
        False
        (PackageKey "test/pkg")
        Nothing
        "pkg"
        outDir
        outDir
        "x.tar.xz"
    case cargoFail of
      Left err -> assertTrue "clone error" ("git clone failed" `T.isInfixOf` err)
      Right _ -> fail "expected cargo clone failure"

testSimpleRunnersMk :: IO ()
testSimpleRunnersMk =
  withSystemTempDirectory "mndz-runners-mk-" $ \tmp -> do
    let gentoo = tmp </> "gentoo"
        overlay = tmp </> "overlay"
    createDirectoryIfMissing True gentoo
    createDirectoryIfMissing True overlay
    -- ebuild shell-mode success + failure
    let ebuildOk req = case prMode req of
          ShellCmd cmd
            | "ebuild" `isInfixOf` cmd && "manifest" `isInfixOf` cmd ->
                pure (okResult "")
          _ -> pure (failResult ("unexpected ebuild req: " <> show req))
        ebuildFail _ = pure (failResult "ebuild died")
    assertRight "ebuild ok"
      =<< mkEbuildRunner (tmp </> "distfiles") ebuildOk (PackageKey "dev-util/pkg") overlay "pkg-1.0.ebuild"
    ebuildErr <-
      assertLeft "ebuild fail"
        =<< mkEbuildRunner (tmp </> "distfiles") ebuildFail (PackageKey "dev-util/pkg") overlay "pkg-1.0.ebuild"
    assertTrue "ebuild err" ("ebuild manifest failed" `T.isInfixOf` ebuildErr)
    -- egencache: managed tree location + egencache argv
    let egenOk req = case execCmd req of
          Just ("egencache", args) -> do
            assertTrue "repo mndz" ("--repo" `elem` args && "mndz" `elem` args)
            assertTrue "update" ("--update" `elem` args)
            assertTrue
              "gentoo at the tree path"
              (any (("location = " <> gentoo) `isInfixOf`) args)
            pure (okResult "")
          _ -> pure (failResult ("unexpected egencache req: " <> show req))
        egenFail req = case execCmd req of
          Just ("egencache", _) -> pure (failResult "egencache boom")
          _ -> pure (failResult "unexpected")
    assertRight "egencache ok"
      =<< mkEgencacheRunner
        gentoo
        (tmp </> "egencache-cache")
        egenOk
        EgencacheRequest
          { erOverlayRoot = overlay,
            erAtoms = ["dev-lang/pkg"],
            erJobs = Just 2
          }
    egenErr <-
      assertLeft "egencache fail"
        =<< mkEgencacheRunner
          gentoo
          (tmp </> "egencache-cache")
          egenFail
          EgencacheRequest
            { erOverlayRoot = overlay,
              erAtoms = ["dev-lang/pkg"],
              erJobs = Nothing
            }
    assertTrue "egencache err" ("egencache failed" `T.isInfixOf` egenErr)

------------------------------------------------------------------------
-- Light Integration: ApplyEnv eco ops wiring (not full Materialize)
------------------------------------------------------------------------

testApplyEnvFakeEcoOps :: IO ()
testApplyEnvFakeEcoOps =
  withSystemTempDirectory "mndz-eco-env-" $ \tmp -> do
    assetsLock <- newMVar ()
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
    env0 <-
      mkTestApplyEnv
        gitOps
        planOps
        (\_ _ -> pure (Right ()))
        unusedReleaseOps
        unusedVendorOps
        Nothing
        assetsLock
        overlayLock
    let env =
          env0
            { aeNpmCacheOps = fakeNpmSuccessOps,
              aeBunCacheOps = fakeBunSuccessOps,
              aeCargoOps = fakeCargoSuccessOps
            }
        outDir = tmp </> "out"
    createDirectoryIfMissing True outDir
    -- Drive builders only through ApplyEnv fields (Wave 4 does full apply).
    npmPath <-
      assertRight "env npm"
        =<< buildNpmDepsTarball
          (aeNpmCacheOps env)
          noopNpmProgress
          "pkg"
          "1.0.0"
          "18.0.0"
          outDir
          outDir
          "pkg-npm.tar.xz"
    bunPath <-
      assertRight "env bun"
        =<< buildBunDepsTarball
          (aeBunCacheOps env)
          noopBunProgress
          BunCache
          "o"
          "r"
          "v"
          "0.1.0"
          "1.0.0"
          outDir
          outDir
          "pkg-bun.tar.xz"
    cargoRes <-
      assertRight "env cargo"
        =<< buildCargoCratesTarball
          (aeCargoOps env)
          noopCargoProgress
          "o"
          "r"
          "v"
          "0.1.0"
          Nothing
          Nothing
          CargoGitTag
          donorEbuild
          Nothing
          False
          (PackageKey "test/pkg")
          Nothing
          "pkg"
          outDir
          outDir
          "pkg-crates.tar.xz"
    assertTrue "npm via env" =<< doesFileExist npmPath
    assertTrue "bun via env" =<< doesFileExist bunPath
    assertTrue "cargo via env" =<< doesFileExist (crTarballPath cargoRes)

------------------------------------------------------------------------
-- CratesIo provenance lane (fetch-and-unpack + op sequence)
------------------------------------------------------------------------

-- | CratesIo units run fetch+unpack -> pycargoebuild -> pack and never clone.
-- Registry harvest covers the packed vendor crates when the unpacked published
-- crate declares no rust-version.
testCargoCratesIoLaneOps :: IO ()
testCargoCratesIoLaneOps =
  withSystemTempDirectory "mndz-cargo-cratesio-" $ \outDir -> do
    events <- newIORef ([] :: [T.Text])
    cloneCalls <- newIORef (0 :: Int)
    let logEv e = atomicModifyIORef' events (\es -> (e : es, ()))
        progress =
          CargoProgress
            { cgpOnCloneStart = logEv "source-start",
              cgpOnCloneDone = logEv "source-done",
              cgpOnPycargoStart = logEv "pycargo-start",
              cgpOnPycargoDone = logEv "pycargo-done",
              cgpOnStageCrate = \_ -> pure (),
              cgpOnVendorStart = pure (),
              cgpOnPackStart = logEv "pack-start",
              cgpOnPackDone = logEv "pack-done"
            }
        ops =
          CargoOps
            { coClone = \_ _ _ -> do
                atomicModifyIORef' cloneCalls (\n -> (n + 1, ()))
                pure (Left "should not clone for CratesIo"),
              coFetchUnpackCrate = \pn pv _dist src -> do
                logEv "fetch"
                let dir = src </> T.unpack (pn <> "-" <> pv)
                createDirectoryIfMissing True dir
                -- Published crate: [package] only, no rust-version, ships lock.
                TIO.writeFile (dir </> "Cargo.toml") "[package]\nname = \"biodiff\"\n"
                TIO.writeFile
                  (dir </> "Cargo.lock")
                  ( T.unlines
                      [ "version = 4",
                        "[[package]]",
                        "name = \"hexagex\"",
                        "version = \"0.2.3\"",
                        "source = \"registry+https://github.com/rust-lang/crates.io-index\"",
                        "checksum = \"aa\""
                      ]
                  )
                pure (Right ()),
              coGenerateLockfile = \_ -> pure (Left "should not generate"),
              coPycargoebuild = \ebuildPath _lockRoot _outPath _dist -> do
                logEv "pycargo"
                body <- TIO.readFile ebuildPath
                TIO.writeFile ebuildPath (body <> "\n# pycargo\n")
                pure (Right ()),
              coPackCrates = \_preArchive _onStage onArchive _lock _dist stage outPath -> do
                logEv "pack"
                -- Staged registry crate declares rust-version 1.80.
                let gentoo = stage </> "cargo_home" </> "gentoo" </> "hexagex-0.2.3"
                createDirectoryIfMissing True gentoo
                TIO.writeFile
                  (gentoo </> "Cargo.toml")
                  "[package]\nname = \"hexagex\"\nrust-version = \"1.80\"\n"
                onArchive
                writeFile outPath "crates-tarball"
                pure (Right ()),
              coCloneRecursiveSubmodules = \_ _ _ ->
                pure (Left "rusty_v8 clone should not run"),
              coPackTree = \_ _ ->
                pure (Left "rusty_v8 pack should not run"),
              coVendorGit = \_ _ -> pure (Right ()),
              coCheckVendored = \_ _ -> pure (Right ()),
              coFreeBytes = plentyOfSpace
            }
    res <-
      assertRight "cratesio lane"
        =<< buildCargoCratesTarball
          ops
          progress
          "8051enthusiast"
          "biodiff"
          "v"
          "1.2.1"
          Nothing
          Nothing
          CargoCratesIo
          donorEbuild
          Nothing
          False
          (PackageKey "test/pkg")
          Nothing
          "biodiff"
          outDir
          outDir
          "biodiff-1.2.1-crates.tar.xz"
    evs <- reverse <$> readIORef events
    assertEq
      "cratesio op sequence"
      [ "source-start",
        "fetch",
        "source-done",
        "pycargo-start",
        "pycargo",
        "pycargo-done",
        "pack",
        "pack-start",
        "pack-done"
      ]
      evs
    n <- readIORef cloneCalls
    assertEq "clone never runs for CratesIo" 0 n
    -- Registry harvest raises the floor; written RUST_MIN_VER is 1.80.0.
    assertEq "registry harvest floor" "1.80.0" (crMsrv res)
    assertEq "harvest field" (Just "1.80.0") (crHarvestFloor res)

-- | GitTag units keep the clone flow byte-for-byte: clone -> pycargo -> pack,
-- and never call the crate fetch op.
testCargoGitTagLaneOps :: IO ()
testCargoGitTagLaneOps =
  withSystemTempDirectory "mndz-cargo-gittag-" $ \outDir -> do
    events <- newIORef ([] :: [T.Text])
    fetchCalls <- newIORef (0 :: Int)
    let logEv e = atomicModifyIORef' events (\es -> (e : es, ()))
        progress =
          CargoProgress
            { cgpOnCloneStart = logEv "clone-start",
              cgpOnCloneDone = logEv "clone-done",
              cgpOnPycargoStart = logEv "pycargo-start",
              cgpOnPycargoDone = logEv "pycargo-done",
              cgpOnStageCrate = \_ -> pure (),
              cgpOnVendorStart = pure (),
              cgpOnPackStart = logEv "pack-start",
              cgpOnPackDone = logEv "pack-done"
            }
        ops =
          fakeCargoSuccessOps
            { coFetchUnpackCrate = \_ _ _ _ -> do
                atomicModifyIORef' fetchCalls (\n -> (n + 1, ()))
                pure (Left "should not fetch published crate")
            }
    _ <-
      assertRight "gittag lane"
        =<< buildCargoCratesTarball
          ops
          progress
          "jdx"
          "mise"
          "v"
          "2026.7.5"
          Nothing
          Nothing
          CargoGitTag
          donorEbuild
          Nothing
          False
          (PackageKey "test/pkg")
          Nothing
          "mise"
          outDir
          outDir
          "mise-2026.7.5-crates.tar.xz"
    evs <- reverse <$> readIORef events
    assertEq
      "gittag op sequence"
      [ "clone-start",
        "clone-done",
        "pycargo-start",
        "pycargo-done",
        "pack-start",
        "pack-done"
      ]
      evs
    n <- readIORef fetchCalls
    assertEq "fetch never runs for GitTag" 0 n

-- | Scripted in-container fetch: parse @--dir@ / @--out@ from the aria2c argv
-- and serve a prebuilt @.crate@ file at that destination.
serveCrateFrom :: FilePath -> (ProcessRequest -> IO ProcessResult)
serveCrateFrom crateFile req = case execCmd req of
  Just ("aria2c", args) -> do
    assertTrue
      "no custom user-agent flag"
      (not (any ("--user-agent" `isPrefixOf`) args))
    case parseAria2Out args of
      Just dest -> copyFile crateFile dest
      Nothing -> fail "aria2c script: missing --dir/--out"
    pure (okResult "")
  Just ("tar", _) -> productionCommandRunner req
  _ -> pure (failResult ("unexpected: " <> show (prMode req)))

parseAria2Out :: [String] -> Maybe FilePath
parseAria2Out args =
  case ( [v | (k, v) <- zip args (drop 1 args), k == "--dir"],
         [v | (k, v) <- zip args (drop 1 args), k == "--out"]
       ) of
    (dir : _, out : _) -> Just (dir </> out)
    _ -> Nothing

buildTestCrate ::
  FilePath ->
  -- | Crate root directory name.
  FilePath ->
  -- | @[package].name@ (or Nothing to omit Cargo.toml entirely).
  Maybe T.Text ->
  Bool ->
  -- | Path of the produced @.crate@ file.
  IO FilePath
buildTestCrate tmp dirName mCrateName withLock = do
  -- Isolated build tree: repeated dirName values in one tmp must not reuse a
  -- directory that a previous build populated (e.g. with a Cargo.lock).
  let workRoot = tmp </> (dirName ++ "-build")
      root = workRoot </> dirName
  -- Fresh build tree: repeated dirName values in one tmp must not inherit
  -- files (e.g. Cargo.lock) from a previous build.
  removePathForcibly workRoot
  createDirectoryIfMissing True root
  case mCrateName of
    Just name ->
      TIO.writeFile (root </> "Cargo.toml") ("[package]\nname = \"" <> name <> "\"\n")
    Nothing -> pure ()
  when withLock $
    TIO.writeFile (root </> "Cargo.lock") "version = 4\n"
  let cratePath = tmp </> (dirName ++ ".crate")
  void $
    productionCommandRunner
      ProcessRequest
        { prMode = ExecCmd "tar" ["-czf", cratePath, "-C", workRoot, dirName],
          prCwd = Nothing,
          prEnv = Nothing,
          prStdin = "",
          prMeasure = Timed
        }
  pure cratePath

-- | In-container fetch-and-unpack edges: success posture (default User-Agent,
-- canonical endpoint, lock present), fetch failure naming endpoint + PV,
-- published-name divergence from PN, and missing Cargo.lock.
testFetchUnpackCrateEdges :: IO ()
testFetchUnpackCrateEdges =
  withSystemTempDirectory "mndz-fetch-unpack-" $ \tmp -> do
    let distDir = tmp </> "distdir"
        crateName = "biodiff" :: T.Text
        pv = "1.2.0" :: T.Text
        endpoint = cratesIoDownloadEndpoint crateName pv
    goodCrate <- buildTestCrate tmp "biodiff-1.2.0" (Just "biodiff") True
    assertRight "fetch unpack success"
      =<< fetchAndUnpackCrate (serveCrateFrom goodCrate) crateName pv distDir (tmp </> "src1")
    lockThere <- doesFileExist (tmp </> "src1" </> "biodiff-1.2.0" </> "Cargo.lock")
    assertTrue "lock unpacked" lockThere
    -- Fetch failure names the endpoint and PV.
    let failRun req = case execCmd req of
          Just ("aria2c", _) -> pure (failResult "no such host")
          _ -> pure (failResult "unexpected post-fetch call")
    fetchErr <- fetchAndUnpackCrate failRun crateName pv (tmp </> "d2") (tmp </> "src2")
    case fetchErr of
      Left err -> do
        assertTrue
          "fetch failure names endpoint"
          (endpoint `T.isInfixOf` err)
        assertTrue "fetch failure names PV" ("1.2.0" `T.isInfixOf` err)
      Right () -> fail "expected fetch failure"
    -- Published-name divergence hard-fails naming both.
    divergentCrate <- buildTestCrate tmp "biodiff-1.2.0" (Just "notbiodiff") True
    divRes <-
      fetchAndUnpackCrate
        (serveCrateFrom divergentCrate)
        crateName
        pv
        (tmp </> "d3")
        (tmp </> "src3")
    case divRes of
      Left err -> do
        assertTrue "names published name" ("notbiodiff" `T.isInfixOf` err)
        assertTrue "names overlay pn" (crateName `T.isInfixOf` err)
      Right () -> fail "expected name divergence failure"
    -- Missing Cargo.lock hard-fails.
    locklessCrate <- buildTestCrate tmp "biodiff-1.2.0" (Just "biodiff") False
    locklessRes <-
      fetchAndUnpackCrate
        (serveCrateFrom locklessCrate)
        crateName
        pv
        (tmp </> "d4")
        (tmp </> "src4")
    case locklessRes of
      Left err -> assertTrue "missing lock named" ("Cargo.lock" `T.isInfixOf` err)
      Right () -> fail "expected missing Cargo.lock failure"

-- | Pack from a published-crate-style lock: hexagex-0.2.3 and
-- biodiff-wfa2-sys-2.3.4-cf3eb92 entries packed as registry crates, the -sys
-- crate bundling the WFA2-lib C sources.
testCargoCratesIoFixtureLockPack :: IO ()
testCargoCratesIoFixtureLockPack =
  withSystemTempDirectory "mndz-cargo-pack-io-" $ \tmp -> do
    slot <- newPackSlot
    let lockRoot = tmp </> "crate"
        distDir = tmp </> "distdir"
        stageDir = tmp </> "stage"
        outPath = tmp </> "biodiff-1.2.0-crates.tar.xz"
    createDirectoryIfMissing True distDir
    createDirectoryIfMissing True lockRoot
    forM_ [("hexagex", "0.2.3" :: T.Text), ("biodiff-wfa2-sys", "2.3.4-cf3eb92")] $
      \(name, ver) -> do
        let dirName = T.unpack (name <> "-" <> ver)
            crateDir = tmp </> dirName
        createDirectoryIfMissing True crateDir
        TIO.writeFile (crateDir </> "Cargo.toml") ("[package]\nname = \"" <> name <> "\"\n")
        when (name == "biodiff-wfa2-sys") $ do
          createDirectoryIfMissing True (crateDir </> "WFA2-lib")
          TIO.writeFile
            (crateDir </> "WFA2-lib" </> "CMakeLists.txt")
            "cmake_minimum_required(VERSION 3.15)\n"
        void $
          productionCommandRunner
            ProcessRequest
              { prMode =
                  ExecCmd
                    "tar"
                    ["-czf", distDir </> (dirName ++ ".crate"), "-C", tmp, dirName],
                prCwd = Nothing,
                prEnv = Nothing,
                prStdin = "",
                prMeasure = Timed
              }
    TIO.writeFile
      (lockRoot </> "Cargo.lock")
      ( T.unlines
          [ "version = 4",
            "[[package]]",
            "name = \"hexagex\"",
            "version = \"0.2.3\"",
            "source = \"registry+https://github.com/rust-lang/crates.io-index\"",
            "checksum = \"h1\"",
            "[[package]]",
            "name = \"biodiff-wfa2-sys\"",
            "version = \"2.3.4-cf3eb92\"",
            "source = \"registry+https://github.com/rust-lang/crates.io-index\"",
            "checksum = \"w1\""
          ]
      )
    assertRight "pack fixture cratesio"
      =<< packCratesTarball 1 slot productionCommandRunner lockRoot distDir stageDir outPath
    res <-
      productionCommandRunner
        ProcessRequest
          { prMode = ExecCmd "tar" ["-tf", outPath],
            prCwd = Nothing,
            prEnv = Nothing,
            prStdin = "",
            prMeasure = Timed
          }
    assertEq "tar list exit" ExitSuccess (prExitCode res)
    let listing = T.pack (prStdout res)
    assertTrue
      "hexagex member"
      ("cargo_home/gentoo/hexagex-0.2.3/" `T.isInfixOf` listing)
    assertTrue
      "wfa2-sys member with suffix version"
      ("cargo_home/gentoo/biodiff-wfa2-sys-2.3.4-cf3eb92/" `T.isInfixOf` listing)
    assertTrue
      "bundled WFA2-lib C sources"
      ("biodiff-wfa2-sys-2.3.4-cf3eb92/WFA2-lib/CMakeLists.txt" `T.isInfixOf` listing)

-- | The lock check names every crate with distinct locked commits. It has no
-- package exceptions; the spine skips it for Storytold craft apps.
testStorytoldLockConflicts :: IO ()
testStorytoldLockConflicts = do
  verify "pdfcraft" "0.22.0" 14
  verify "deckcraft" "0.19.1" 2
  verify "effectcraft" "0.25.1" 8
  verify "pdfcraft" "0.21.1" 1
  where
    verify pn pv duplicateCount = do
      body <- TIO.readFile ("test/fixtures/storytold-git-pins" </> T.unpack (pn <> "-" <> pv <> ".lock"))
      rows <- assertRight "Cargo.lock parses" (parseGitCheckouts body)
      case gitLockConflict (PackageKey "dev-util/hk") pv rows of
        Nothing -> fail "expected conflicting git checkouts"
        Just reason -> do
          assertEq "reported names" duplicateCount (T.count " [" reason)
          assertTrue "no exemptions" (not ("(exempt)" `T.isInfixOf` reason))
          assertTrue "no bug pack pointer" (not ("storytold-multi-rev-git-pins" `T.isInfixOf` reason))

testCargoLockSelectors :: IO ()
testCargoLockSelectors = do
  let rev = T.replicate 40 "a"
      repo = "https://example.org/crate"
      pkg name fields = ["[[package]]", "name = \"" <> name <> "\"", "version = \"1.0.0\""] <> fields
      git name selector = pkg name ["source = \"git+" <> repo <> "?" <> selector <> "#" <> rev <> "\""]
      lock =
        T.unlines $
          ["version = 4"]
            <> git "branches" "branch=main"
            <> git "tags" "tag=v1"
            <> git "revs" "rev=abc"
            <> pkg "registry" ["source = \"registry+https://example.org/index\""]
            <> pkg "path" []
  rows <- assertRight "valid lock" (parseGitCheckouts lock)
  assertEq "selectors resolve to fragment" [(name, GitCheckout repo rev "") | name <- ["branches", "tags", "revs"]] rows
  _ <- assertLeft "invalid lock fails" (parseGitCheckouts "not a lock")
  pure ()

testCargoLiteralStopsPack :: IO ()
testCargoLiteralStopsPack =
  withSystemTempDirectory "mndz-cargo-pin" $ \tmp -> do
    let baseClone = coClone fakeCargoSuccessOps
        commit = T.replicate 40 "b"
        ops =
          fakeCargoSuccessOps
            { coClone = \url ref dest -> do
                assertEq "clone uses immutable preflight ref" commit ref
                baseClone url ref dest,
              coPycargoebuild = \ebuildPath _ _ _ -> do
                TIO.writeFile ebuildPath "GIT_CRATES=\"example;url;rev1 example;url;rev2\""
                pure (Right ()),
              coPackCrates = \_preArchive _ _ _ _ _ _ -> fail "conflicting literal reached the packer"
            }
    result <-
      buildCargoCratesTarball
        ops
        noopCargoProgress
        "owner"
        "repo"
        "v"
        "0.1.0"
        Nothing
        Nothing
        CargoGitTag
        donorEbuild
        Nothing
        False
        (PackageKey "test/pkg")
        (Just commit)
        "pkg"
        tmp
        tmp
        "x.tar.xz"
    case result of
      Left reason -> assertTrue "literal conflict identified" ("example [rev1" `T.isInfixOf` reason)
      Right _ -> fail "expected generated ebuild rejection"
    -- Craft app donor with duplicate winprint rows: literal validation does
    -- not reject a Storytold craft app (the rewrite drops GIT_CRATES).
    donor <- TIO.readFile "test/fixtures/storytold-git-pins/pdfcraft-0.21.1.ebuild"
    let craftOps =
          fakeCargoSuccessOps
            { coPycargoebuild = \ebuildPath _ _ _ -> do
                TIO.writeFile ebuildPath donor
                pure (Right ())
            }
    built <-
      buildCargoCratesTarball
        craftOps
        noopCargoProgress
        "storytold"
        "pdfcraft"
        "v"
        "0.22.0"
        Nothing
        Nothing
        CargoGitTag
        donor
        Nothing
        False
        (PackageKey "app-text/pdfcraft")
        Nothing
        "pdfcraft"
        (tmp </> "craft")
        (tmp </> "craft")
        "pdfcraft-0.22.0-crates.tar.xz"
    craftPath <- assertRight "craft literal accepted" (crTarballPath <$> built)
    assertTrue "craft tarball path" ("pdfcraft-0.22.0-crates.tar.xz" `T.isSuffixOf` T.pack craftPath)

testCargoLiteralCodexFilter :: IO ()
testCargoLiteralCodexFilter =
  withSystemTempDirectory "mndz-codex-pin" $ \tmp -> do
    let baseClone = coClone fakeCargoSuccessOps
        ops =
          fakeCargoSuccessOps
            { coClone = \url ref dest -> do
                cloned <- baseClone url ref dest
                TIO.writeFile (dest </> "Cargo.lock") $
                  T.unlines ["[[package]]", "name = \"mxc\"", "source = \"git+https://example.org/mxc#abc\""]
                TIO.appendFile (dest </> "Cargo.toml") $
                  T.unlines ["[target.'cfg(windows)'.dependencies]", "mxc = { git = \"https://example.org/mxc\" }"]
                pure cloned,
              coPycargoebuild = \ebuildPath _ _ _ -> do
                TIO.writeFile ebuildPath $
                  T.unlines
                    [ "declare -A GIT_CRATES=(",
                      "[mxc]='https://example.org/mxc;abc;path'",
                      "[mxc]='https://example.org/mxc;def;path'",
                      ")"
                    ]
                pure (Right ())
            }
    built <-
      assertRight "filtered literal is accepted"
        =<< buildCargoCratesTarball
          ops
          noopCargoProgress
          "openai"
          "codex"
          "v"
          "0.1.0"
          Nothing
          Nothing
          CargoGitTag
          donorEbuild
          (Just "1.85.0")
          False
          (PackageKey "dev-util/codex")
          Nothing
          "codex"
          tmp
          tmp
          "x.tar.xz"
    assertTrue "both target-only entries are removed" (not ("[mxc]" `T.isInfixOf` crEbuildBody built))
