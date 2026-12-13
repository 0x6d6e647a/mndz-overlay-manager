{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

module Test.Ssh (tests) where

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
import Control.Exception (SomeException, finally, throwIO, try)
import Control.Monad (forever, unless, void)
import Data.Aeson (eitherDecodeStrict')
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as BS
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isInfixOf, nub, sort, sortBy)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isNothing)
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
import System.Environment (getEnvironment, getExecutablePath)
import System.Exit (ExitCode (..), exitFailure)
import System.FilePath (takeDirectory, (</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (setFileMode)
import System.Posix.Signals (sigKILL, signalProcess)
import System.Process (CreateProcess (..), proc, readCreateProcessWithExitCode, readProcessWithExitCode)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Support (installStub, procStat, waitGone)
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
import Update.GitHub
  ( AssetsPushTransport (..),
    classifyAssetsPushUrl,
    stripAndParse,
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
import Update.Process
  ( ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
  )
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
  ( OwnedAgent (..),
    SshAgentOps (..),
    SshSession (..),
    ensureSshAgent,
    guardSshIdentityOffered,
    guardSshIdentityOfferedFor,
    mkSshAgentOps,
    parseSshReadyLine,
    prepareSshIdentity,
    resolveSshIdentity,
    spawnSshSessionSupervisorIn,
    teardownSshSession,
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
    "Ssh"
    [ testCase "Resolve ssh-identity" testResolveSshIdentity,
      testCase "Prepare missing ssh-identity file" testPrepareMissingFile,
      testCase "Ssh reuse when the token is present" testSshReuseToken,
      testCase "Ssh other tokens start an owned agent" testSshOtherTokensOwned,
      testCase "Ssh empty agent is not the add target" testSshEmptyAgentOwned,
      testCase "Ssh unreachable socket starts an owned agent" testSshUnreachableOwned,
      testCase "Ssh keygen failure does not ssh-add" testSshKeygenFailure,
      testCase "Ssh add without the token kills the owned agent" testSshAddMissesToken,
      testCase "Ssh add failure kills the owned agent" testSshAddFailsKills,
      testCase "Ssh supervisor failure before ssh-add" testSshSupervisorFailure,
      testCase "Ssh ready line" testSshReadyLine,
      testCase "Ssh supervisor kill records the agent pid" testSshSupervisorKill,
      testCase "Ssh malformed ready line is a start failure" testSshSupervisorBadReady,
      testCase "Ssh owned agent exits after its supervisor is killed" testSshRealAgentDiesWithSupervisor,
      testCase "Ssh teardown reused and owned" testSshTeardownReusedAndOwned,
      testCase "Go missing among assets tools" testGoMissingAmongAssetsTools,
      testCase "Ssh mk CommandRunner success lifecycle" testSshMkCommandRunnerSuccess,
      testCase "Ssh mk CommandRunner failure edges" testSshMkCommandRunnerFailures,
      classifyAssetsPushUrlTests,
      guardSshIdentityOfferedTests
    ]

configuredKey :: FilePath
configuredKey = "/home/u/.ssh/keys/shanty_github_id"

token :: T.Text
token = "SHA256:abc"

baseSshOps :: SshAgentOps
baseSshOps =
  SshAgentOps
    { saoLookupEnv = \_ -> pure Nothing,
      saoSetEnv = \_ _ -> pure (),
      saoUnsetEnv = \_ -> pure (),
      saoStartAgent = pure (Left "should not start"),
      saoSshAdd = \_ -> pure (Left "should not add"),
      saoFingerprint = \_ -> pure (Right token),
      saoListTokens = pure (Right [token]),
      saoKillAgent = \_ -> pure (),
      saoOperatorHome = pure "/home/u",
      saoFileExists = \_ -> pure True
    }

noQuotedPath :: T.Text -> IO ()
noQuotedPath err = do
  assertTrue "names ssh-identity" ("ssh-identity" `T.isInfixOf` err)
  assertTrue "does not quote a path" (not ("\"" `T.isInfixOf` err))
  assertTrue "does not include a path" (not ("/" `T.isInfixOf` err))

testResolveSshIdentity :: IO ()
testResolveSshIdentity = do
  let home = "/home/mndz"
  assertEq
    "tilde key"
    (Right "/home/mndz/.ssh/keys/shanty_github_id")
    (resolveSshIdentity home (Just "~/.ssh/keys/shanty_github_id"))
  rel <- assertLeft "relative" (resolveSshIdentity home (Just "keys/github"))
  assertTrue "relative includes the configured text" ("keys/github" `T.isInfixOf` rel)
  pub <-
    assertLeft "pub" (resolveSshIdentity home (Just "/home/u/.ssh/id_ed25519.pub"))
  assertTrue
    "pub includes the configured text"
    ("/home/u/.ssh/id_ed25519.pub" `T.isInfixOf` pub)
  user <- assertLeft "tilde user" (resolveSshIdentity home (Just "~other/key"))
  assertTrue "tilde user includes the configured text" ("~other/key" `T.isInfixOf` user)
  empty <- assertLeft "empty" (resolveSshIdentity home (Just ""))
  omitted <- assertLeft "omitted" (resolveSshIdentity home Nothing)
  noQuotedPath empty
  noQuotedPath omitted

testPrepareMissingFile :: IO ()
testPrepareMissingFile = do
  let ops = baseSshOps {saoFileExists = \_ -> pure False}
  err <-
    assertLeft "missing file" =<< prepareSshIdentity ops (Just "/no/such/key")
  assertTrue "includes the path" ("/no/such/key" `T.isInfixOf` err)

testSshReuseToken :: IO ()
testSshReuseToken = do
  kills <- newIORef ([] :: [String])
  sets <- newIORef ([] :: [(String, String)])
  adds <- newIORef ([] :: [FilePath])
  starts <- newIORef (0 :: Int)
  let ops =
        baseSshOps
          { saoLookupEnv = \k ->
              pure $ if k == "SSH_AUTH_SOCK" then Just "/tmp/agent" else Nothing,
            saoSetEnv = \k v -> atomicModifyIORef' sets (\xs -> (xs <> [(k, v)], ())),
            saoSshAdd = \path -> do
              atomicModifyIORef' adds (\xs -> (xs <> [path], ()))
              pure (Right ()),
            saoKillAgent = \pid -> atomicModifyIORef' kills (\xs -> (xs <> [pid], ())),
            saoStartAgent = do
              atomicModifyIORef' starts (\n -> (n + 1, ()))
              pure (Left "should not start")
          }
  session <- assertRight "reuse" =<< ensureSshAgent ops configuredKey
  case session of
    SshSessionReused -> pure ()
    SshSessionOwned pid _ -> do
      hPutStrLn stderr $ "expected reuse, owned " <> pid
      exitFailure
  assertEq "add not called" [] =<< readIORef adds
  assertEq "no setEnv" [] =<< readIORef sets
  assertEq "no kill" [] =<< readIORef kills
  assertEq "no agent started" 0 =<< readIORef starts

-- | Existing socket has some other identity. Add only the configured key,
-- and only after the owned socket is current.
testSshOtherTokensOwned :: IO ()
testSshOtherTokensOwned = assertOwnedAdd (Right ["SHA256:other"])

testSshEmptyAgentOwned :: IO ()
testSshEmptyAgentOwned = assertOwnedAdd (Right [])

testSshUnreachableOwned :: IO ()
testSshUnreachableOwned = assertOwnedAdd (Left "exit 2")

assertOwnedAdd :: Either T.Text [T.Text] -> IO ()
assertOwnedAdd firstList = do
  envRef <- newIORef (Map.fromList [("SSH_AUTH_SOCK", "/tmp/existing")])
  listRef <- newIORef (0 :: Int)
  adds <- newIORef ([] :: [(FilePath, Maybe String)])
  kills <- newIORef ([] :: [String])
  order <- newIORef ([] :: [String])
  let ops =
        baseSshOps
          { saoLookupEnv = \k -> Map.lookup k <$> readIORef envRef,
            saoSetEnv = \k v -> modifyIORef' envRef (Map.insert k v),
            saoListTokens = do
              n <- atomicModifyIORef' listRef (\i -> (i + 1, i))
              pure $ if n == 0 then firstList else Right [token],
            saoStartAgent = do
              atomicModifyIORef' order (\xs -> (xs <> ["start"], ()))
              pure (Right (OwnedAgent "5150" "/tmp/owned.sock" (pure ()))),
            saoSshAdd = \path -> do
              sock <- Map.lookup "SSH_AUTH_SOCK" <$> readIORef envRef
              atomicModifyIORef' adds (\xs -> (xs <> [(path, sock)], ()))
              atomicModifyIORef' order (\xs -> (xs <> ["add"], ()))
              pure (Right ()),
            saoKillAgent = \pid -> atomicModifyIORef' kills (\xs -> (xs <> [pid], ()))
          }
  session <- assertRight "owned" =<< ensureSshAgent ops configuredKey
  case session of
    SshSessionOwned pid _ -> assertEq "owned pid" "5150" pid
    SshSessionReused -> do
      hPutStrLn stderr "expected an owned agent"
      exitFailure
  assertEq
    "add only the configured key on the owned socket"
    [(configuredKey, Just "/tmp/owned.sock")]
    =<< readIORef adds
  assertEq "existing agent stays up" [] =<< readIORef kills
  events <- readIORef order
  assertEq
    "supervised agent before ssh-add"
    ["start", "add"]
    events

testSshKeygenFailure :: IO ()
testSshKeygenFailure = do
  lookups <- newIORef (0 :: Int)
  adds <- newIORef (0 :: Int)
  starts <- newIORef (0 :: Int)
  let ops =
        baseSshOps
          { saoLookupEnv = \_ -> do
              atomicModifyIORef' lookups (\n -> (n + 1, ()))
              pure (Just "/tmp/agent"),
            saoFingerprint = \_ -> pure (Left "ssh-keygen: invalid format"),
            saoSshAdd = \_ -> do
              atomicModifyIORef' adds (\n -> (n + 1, ()))
              pure (Right ()),
            saoStartAgent = do
              atomicModifyIORef' starts (\n -> (n + 1, ()))
              pure (Right (OwnedAgent "1" "/tmp/owned.sock" (pure ())))
          }
  err <- assertLeft "keygen" =<< ensureSshAgent ops configuredKey
  assertTrue "stderr" ("invalid format" `T.isInfixOf` err)
  assertEq "no socket choice" 0 =<< readIORef lookups
  assertEq "no ssh-add" 0 =<< readIORef adds
  assertEq "no agent" 0 =<< readIORef starts

testSshAddMissesToken :: IO ()
testSshAddMissesToken = do
  kills <- newIORef ([] :: [String])
  unsets <- newIORef ([] :: [String])
  reaped <- newIORef False
  let ops =
        baseSshOps
          { saoLookupEnv = \_ -> pure Nothing,
            saoStartAgent = pure (Right (OwnedAgent "77" "/tmp/s" (writeIORef reaped True))),
            saoSshAdd = \_ -> pure (Right ()),
            saoListTokens = pure (Right ["SHA256:other"]),
            saoKillAgent = \pid -> atomicModifyIORef' kills (\xs -> (xs <> [pid], ())),
            saoUnsetEnv = \k -> atomicModifyIORef' unsets (\xs -> (xs <> [k], ()))
          }
  err <- assertLeft "token missing" =<< ensureSshAgent ops configuredKey
  assertTrue "not loaded" ("not loaded" `T.isInfixOf` err)
  assertEq "killed owned pid only" ["77"] =<< readIORef kills
  assertTrue "unset sock" . ("SSH_AUTH_SOCK" `elem`) =<< readIORef unsets
  assertTrue "reaped" =<< readIORef reaped

testSshAddFailsKills :: IO ()
testSshAddFailsKills = do
  kills <- newIORef ([] :: [String])
  unsets <- newIORef ([] :: [String])
  let ops =
        baseSshOps
          { saoLookupEnv = \_ -> pure Nothing,
            saoStartAgent = pure (Right (OwnedAgent "77" "/tmp/s" (pure ()))),
            saoSshAdd = \_ -> pure (Left "no keys"),
            saoKillAgent = \pid -> atomicModifyIORef' kills (\xs -> (xs <> [pid], ())),
            saoUnsetEnv = \k -> atomicModifyIORef' unsets (\xs -> (xs <> [k], ()))
          }
  err <- assertLeft "add fail kills" =<< ensureSshAgent ops configuredKey
  assertEq "add error" "no keys" err
  assertEq "killed owned pid only" ["77"] =<< readIORef kills
  unsets' <- readIORef unsets
  assertTrue "unset sock" ("SSH_AUTH_SOCK" `elem` unsets')
  assertTrue "unset pid" ("SSH_AGENT_PID" `elem` unsets')

testSshSupervisorFailure :: IO ()
testSshSupervisorFailure = do
  adds <- newIORef (0 :: Int)
  kills <- newIORef ([] :: [String])
  sets <- newIORef ([] :: [String])
  let ops =
        baseSshOps
          { saoLookupEnv = \_ -> pure Nothing,
            saoStartAgent = pure (Left "SSH supervisor did not become ready"),
            saoSshAdd = \_ -> do
              atomicModifyIORef' adds (\n -> (n + 1, ()))
              pure (Right ()),
            saoKillAgent = \pid -> atomicModifyIORef' kills (\xs -> (xs <> [pid], ())),
            saoSetEnv = \k _ -> atomicModifyIORef' sets (\xs -> (xs <> [k], ()))
          }
  err <- assertLeft "supervisor" =<< ensureSshAgent ops configuredKey
  assertTrue "names supervisor" ("supervisor" `T.isInfixOf` err)
  assertEq "no ssh-add" 0 =<< readIORef adds
  assertEq "no pid to kill" [] =<< readIORef kills
  assertEq "socket vars untouched" [] =<< readIORef sets

testSshReadyLine :: IO ()
testSshReadyLine = do
  assertEq
    "pid and socket"
    (Right ("4242", "/run/user/1000/ssh-agent.sock"))
    (parseSshReadyLine "ready 4242 /run/user/1000/ssh-agent.sock")
  assertEq
    "socket with a space"
    (Right ("7", "/home/a b/.ssh/agent/s.x"))
    (parseSshReadyLine "ready 7 /home/a b/.ssh/agent/s.x")
  mapM_
    (\bad -> void (assertLeft ("malformed: " <> bad) (parseSshReadyLine bad)))
    ["ready", "ready 42", "ready 42 ", "ready x42 /s", "ready  /s", "ok 42 /s", ""]

-- | Stub @ssh-agent@ in @bin@: run @body@, then exec what follows @--@, as
-- the real agent's parent execs the supervisor.
sshAgentStub :: FilePath -> [String] -> IO ()
sshAgentStub bin body =
  installStub bin "ssh-agent" $
    body
      <> [ "while [ $# -gt 0 ] && [ \"$1\" != -- ]; do shift; done",
           "shift",
           "exec \"$@\""
         ]

stubEnv :: FilePath -> FilePath -> IO [(String, String)]
stubEnv tmp bin = do
  env0 <- getEnvironment
  -- A private tix path so this child does not rewrite the suite's .tix.
  pure $
    ("HPCTIXFILE", tmp </> "child.tix")
      : ("PATH", bin <> ":" <> fromMaybe "" (lookup "PATH" env0))
      : filter (\(k, _) -> k /= "PATH" && k /= "HPCTIXFILE") env0

testSshSupervisorKill :: IO ()
testSshSupervisorKill =
  withSystemTempDirectory "mndz-ssh-sup-" $ \tmp -> do
    let bin = tmp </> "bin"
        record = tmp </> "kill-args"
        agentRecord = tmp </> "ssh-agent-args"
        pid = "424242"
        sock = tmp </> "agent sock"
    createDirectoryIfMissing True bin
    installStub bin "kill" ["printf '%s\\n' \"$*\" > " <> show record]
    sshAgentStub
      bin
      [ "printf '%s\\n' \"$*\" > " <> show agentRecord,
        "SSH_AGENT_PID=" <> pid <> "; export SSH_AGENT_PID",
        "SSH_AUTH_SOCK=" <> show sock <> "; export SSH_AUTH_SOCK"
      ]
    env1 <- stubEnv tmp bin
    agent <- assertRight "supervisor started" =<< spawnSshSessionSupervisorIn env1
    assertEq "ready pid" pid (oaPid agent)
    assertEq "ready socket" sock (oaSock agent)
    exe <- getExecutablePath
    agentArgs <- readFile agentRecord
    assertEq "agent wraps the supervisor" ("-- " <> exe <> "\n") agentArgs
    oaReap agent
    body <- readFile record
    assertTrue "kill saw the agent pid" (pid `isInfixOf` body)

testSshSupervisorBadReady :: IO ()
testSshSupervisorBadReady =
  withSystemTempDirectory "mndz-ssh-sup-bad-" $ \tmp -> do
    let bin = tmp </> "bin"
    createDirectoryIfMissing True bin
    installStub bin "ssh-agent" ["echo 'ready not-a-pid /tmp/s'", "exec sleep 30"]
    env1 <- stubEnv tmp bin
    bad <- spawnSshSessionSupervisorIn env1
    errBad <- case bad of
      Left e -> pure e
      Right agent -> oaReap agent >> assertFailure "malformed ready line started"
    assertTrue "names the line" ("not-a-pid" `T.isInfixOf` errBad)
    -- No agent variables: the real supervisor refuses before ready.
    sshAgentStub bin ["unset SSH_AGENT_PID SSH_AUTH_SOCK"]
    missing <- spawnSshSessionSupervisorIn env1
    errMissing <- case missing of
      Left e -> pure e
      Right agent -> oaReap agent >> assertFailure "supervisor without an agent started"
    assertTrue "exited before ready" ("exited before ready" `T.isInfixOf` errMissing)

testSshRealAgentDiesWithSupervisor :: IO ()
testSshRealAgentDiesWithSupervisor =
  -- A short prefix: the agent socket lands under $HOME/.ssh/agent here, and
  -- AF_UNIX paths are limited to 108 bytes.
  withSystemTempDirectory "ssr" $ \tmp -> do
    let bin = tmp </> "bin"
        key = tmp </> "id_test"
        pass = "correct horse battery"
    createDirectoryIfMissing True bin
    (genCode, _, genErr) <-
      readProcessWithExitCode
        "ssh-keygen"
        ["-q", "-t", "ed25519", "-N", pass, "-C", "session-agent-test", "-f", key]
        ""
    assertEq ("ssh-keygen: " <> genErr) ExitSuccess genCode
    installStub bin "askpass" ["echo " <> show pass]
    env0 <- getEnvironment
    let base =
          ("HOME", tmp)
            : filter (\(k, _) -> k `notElem` ["HOME", "SSH_AUTH_SOCK", "SSH_AGENT_PID"]) env0
        env1 = ("HPCTIXFILE", tmp </> "child.tix") : filter (\(k, _) -> k /= "HPCTIXFILE") base
    agent <- assertRight "owned agent started" =<< spawnSshSessionSupervisorIn env1
    let pid = oaPid agent
        clientEnv = ("SSH_AUTH_SOCK", oaSock agent) : base
        sshAdd args extra =
          readCreateProcessWithExitCode
            (proc "ssh-add" args) {env = Just (extra <> clientEnv)}
            ""
    flip finally (oaReap agent >> void (try @SomeException (readProcessWithExitCode "kill" [pid] ""))) $ do
      agentStat <- procStat pid
      supPid <- case agentStat of
        Just (_state : ppid : _) -> pure ppid
        _ -> assertFailure "agent stat unreadable"
      supStat <- procStat supPid
      selfStat <- procStat "self"
      let sessionOf = fmap (!! 3)
      assertEq "supervisor leads its own session" (Just supPid) (sessionOf supStat)
      assertTrue "supervisor is not in the test session" (sessionOf supStat /= sessionOf selfStat)
      (addCode, _, addErr) <-
        sshAdd [key] [("SSH_ASKPASS", bin </> "askpass"), ("SSH_ASKPASS_REQUIRE", "force")]
      assertEq ("ssh-add: " <> addErr) ExitSuccess addCode
      (listCode, listed, _) <- sshAdd ["-l"] []
      assertEq "ssh-add -l" ExitSuccess listCode
      assertTrue "agent holds the key" ("session-agent-test" `isInfixOf` listed)
      signalProcess sigKILL (read supPid)
      oaReap agent
      -- A client connection wakes the agent, which then sees its parent gone.
      void (sshAdd ["-l"] [])
      gone <- waitGone 1000 pid
      assertTrue "agent exits within 1s of its supervisor" gone

testSshTeardownReusedAndOwned :: IO ()
testSshTeardownReusedAndOwned = do
  kills <- newIORef ([] :: [String])
  unsets <- newIORef ([] :: [String])
  reaped <- newIORef False
  let ops =
        baseSshOps
          { saoKillAgent = \pid -> atomicModifyIORef' kills (\xs -> (xs <> [pid], ())),
            saoUnsetEnv = \k -> atomicModifyIORef' unsets (\xs -> (xs <> [k], ()))
          }
  teardownSshSession ops SshSessionReused
  assertEq "no kill reused" [] =<< readIORef kills
  assertEq "no unset reused" [] =<< readIORef unsets
  teardownSshSession ops (SshSessionOwned "1234" (writeIORef reaped True))
  assertEq "kill owned" ["1234"] =<< readIORef kills
  assertTrue "reaped after kill" =<< readIORef reaped
  unsets' <- readIORef unsets
  assertTrue "unset sock owned" ("SSH_AUTH_SOCK" `elem` unsets')
  assertTrue "unset pid owned" ("SSH_AGENT_PID" `elem` unsets')

testGoMissingAmongAssetsTools :: IO ()
testGoMissingAmongAssetsTools = do
  missing <-
    checkToolsOnPath
      ( \name ->
          pure $
            if name == "go"
              then Nothing
              else Just ("/bin/" <> name)
      )
      goAssetsRequiredTools
  assertEq "go missing among assets tools" ["go"] missing

------------------------------------------------------------------------
-- Production mkSshAgentOps via scripted CommandRunner (captured I/O)
------------------------------------------------------------------------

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

execCmd :: ProcessRequest -> Maybe (String, [String])
execCmd req = case prMode req of
  ExecCmd cmd args -> Just (cmd, args)
  ShellCmd _ -> Nothing

mkAgent :: OwnedAgent
mkAgent = OwnedAgent "4242" "/tmp/mk-agent.sock" (pure ())

keygenOut :: String
keygenOut = "256 SHA256:abc filecomment (ED25519)\n"

listOut :: String
listOut = "256 SHA256:abc agentcomment (ED25519)\n"

matchesKeygen :: [String] -> Bool
matchesKeygen args = args == ["-lf", configuredKey, "-E", "sha256"]

matchesList :: [String] -> Bool
matchesList args = args == ["-E", "sha256", "-l"]

testSshMkCommandRunnerSuccess :: IO ()
testSshMkCommandRunnerSuccess = do
  killRef <- newIORef ([] :: [String])
  setRef <- newIORef ([] :: [(String, String)])
  unsetRef <- newIORef ([] :: [String])
  addRef <- newIORef ([] :: [FilePath])
  let lifecycleRun req = case execCmd req of
        Just ("ssh-keygen", args)
          | matchesKeygen args ->
              pure (okResult keygenOut)
        Just ("ssh-add", args)
          | matchesList args ->
              pure (okResult listOut)
        Just ("kill", [pid]) -> do
          atomicModifyIORef' killRef (\xs -> (xs <> [pid], ()))
          pure (okResult "")
        _ -> pure (failResult 1 ("unexpected: " <> show (prMode req)))
      ops =
        (mkSshAgentOps lifecycleRun)
          { saoLookupEnv = \_ -> pure Nothing,
            saoSetEnv = \k v -> atomicModifyIORef' setRef (\xs -> (xs <> [(k, v)], ())),
            saoUnsetEnv = \k -> atomicModifyIORef' unsetRef (\xs -> (xs <> [k], ())),
            saoSshAdd = \path -> do
              atomicModifyIORef' addRef (\xs -> (xs <> [path], ()))
              pure (Right ()),
            saoStartAgent = pure (Right mkAgent)
          }
  session <- assertRight "mk fresh success" =<< ensureSshAgent ops configuredKey
  case session of
    SshSessionOwned pid _ -> assertEq "owned pid" "4242" pid
    SshSessionReused -> do
      hPutStrLn stderr "expected owned session"
      exitFailure
  sets <- readIORef setRef
  assertTrue "set sock" (("SSH_AUTH_SOCK", "/tmp/mk-agent.sock") `elem` sets)
  assertTrue "set pid" (("SSH_AGENT_PID", "4242") `elem` sets)
  assertEq "added the configured path" [configuredKey] =<< readIORef addRef

  -- Reuse: comments differ, the SHA256 token matches, ssh-add is not called.
  let reuseRun req = case execCmd req of
        Just ("ssh-keygen", args)
          | matchesKeygen args ->
              pure (okResult keygenOut)
        Just ("ssh-add", args)
          | matchesList args ->
              pure (okResult listOut)
        _ -> pure (failResult 1 ("unexpected reuse: " <> show (prMode req)))
      opsReuse =
        (mkSshAgentOps reuseRun)
          { saoLookupEnv = \k ->
              pure $ if k == "SSH_AUTH_SOCK" then Just "/tmp/existing" else Nothing,
            saoSetEnv = \k v -> atomicModifyIORef' setRef (\xs -> (xs <> [(k, v)], ())),
            saoSshAdd = \_ -> pure (Left "should not add"),
            saoKillAgent = \pid -> atomicModifyIORef' killRef (\xs -> (xs <> [pid], ()))
          }
  writeIORef setRef []
  writeIORef killRef []
  reused <- assertRight "mk reuse" =<< ensureSshAgent opsReuse configuredKey
  case reused of
    SshSessionReused -> pure ()
    SshSessionOwned pid _ -> do
      hPutStrLn stderr $ "expected reuse, owned " <> pid
      exitFailure
  assertEq "reuse does not setEnv" [] =<< readIORef setRef
  assertEq "reuse does not kill" [] =<< readIORef killRef

  teardownSshSession ops session
  assertEq "killed via CommandRunner" ["4242"] =<< readIORef killRef
  unsets <- readIORef unsetRef
  assertTrue "unset sock" ("SSH_AUTH_SOCK" `elem` unsets)
  assertTrue "unset pid" ("SSH_AGENT_PID" `elem` unsets)

testSshMkCommandRunnerFailures :: IO ()
testSshMkCommandRunnerFailures = do
  let startFailRun req = case execCmd req of
        Just ("ssh-keygen", args)
          | matchesKeygen args ->
              pure (okResult keygenOut)
        _ -> pure (failResult 1 "should not run")
      opsAgentFail =
        (mkSshAgentOps startFailRun)
          { saoLookupEnv = \_ -> pure Nothing,
            saoSshAdd = \_ -> pure (Left "should not add"),
            saoStartAgent = pure (Left "SSH supervisor sent \"junk\"")
          }
  errAgent <- assertLeft "start agent fail" =<< ensureSshAgent opsAgentFail configuredKey
  assertTrue "start error" ("SSH supervisor sent" `T.isInfixOf` errAgent)

  let listFailRun req = case execCmd req of
        Just ("ssh-keygen", args)
          | matchesKeygen args ->
              pure (okResult keygenOut)
        Just ("ssh-add", args)
          | matchesList args ->
              pure (failResult 2 "Cannot connect to agent")
        _ -> pure (failResult 1 ("unexpected: " <> show (prMode req)))
      opsListFail =
        (mkSshAgentOps listFailRun)
          { saoLookupEnv = \k ->
              pure $ if k == "SSH_AUTH_SOCK" then Just "/tmp/stale" else Nothing,
            saoSshAdd = \_ -> pure (Left "should not add"),
            saoStartAgent = pure (Left "SSH supervisor failed to start: ssh-agent: not found")
          }
  errList <- assertLeft "list then agent fail" =<< ensureSshAgent opsListFail configuredKey
  assertTrue "agent after list fail" ("ssh-agent: not found" `T.isInfixOf` errList)

  killRef <- newIORef ([] :: [String])
  let killEdgeRun req = case execCmd req of
        Just ("ssh-keygen", args)
          | matchesKeygen args ->
              pure (okResult keygenOut)
        Just ("kill", [pid]) -> do
          atomicModifyIORef' killRef (\xs -> (xs <> [pid], ()))
          pure (okResult "")
        _ -> pure (failResult 1 ("unexpected: " <> show (prMode req)))
      opsKill =
        (mkSshAgentOps killEdgeRun)
          { saoLookupEnv = \_ -> pure Nothing,
            saoSetEnv = \_ _ -> pure (),
            saoUnsetEnv = \_ -> pure (),
            saoSshAdd = \_ -> pure (Left "no keys on host"),
            saoStartAgent = pure (Right mkAgent)
          }
  errAdd <- assertLeft "add fail kills" =<< ensureSshAgent opsKill configuredKey
  assertEq "add error" "no keys on host" errAdd
  assertEq "kill via runner" ["4242"] =<< readIORef killRef

  let stillEmptyRun req = case execCmd req of
        Just ("ssh-keygen", args)
          | matchesKeygen args ->
              pure (okResult keygenOut)
        Just ("ssh-add", args)
          | matchesList args ->
              pure (failResult 1 "")
        Just ("kill", _) -> pure (okResult "")
        _ -> pure (failResult 1 ("unexpected: " <> show (prMode req)))
      opsEmpty =
        (mkSshAgentOps stillEmptyRun)
          { saoLookupEnv = \_ -> pure Nothing,
            saoSetEnv = \_ _ -> pure (),
            saoUnsetEnv = \_ -> pure (),
            saoSshAdd = \_ -> pure (Right ()),
            saoStartAgent = pure (Right mkAgent)
          }
  errEmpty <- assertLeft "still empty" =<< ensureSshAgent opsEmpty configuredKey
  assertTrue "not loaded" ("not loaded" `T.isInfixOf` errEmpty)

  let keygenFailRun req = case execCmd req of
        Just ("ssh-keygen", args)
          | matchesKeygen args ->
              pure (failResult 1 "not a private key")
        _ -> pure (failResult 1 ("ssh-add or agent ran: " <> show (prMode req)))
      opsKeygen =
        (mkSshAgentOps keygenFailRun)
          { saoLookupEnv = \_ -> pure (Just "/tmp/desktop"),
            saoSshAdd = \_ -> pure (Left "should not add")
          }
  errKeygen <- assertLeft "keygen runner" =<< ensureSshAgent opsKeygen configuredKey
  assertTrue "keygen stderr" ("not a private key" `T.isInfixOf` errKeygen)

------------------------------------------------------------------------
-- Push URL class and offer guard
------------------------------------------------------------------------

classifyAssetsPushUrlTests :: TestTree
classifyAssetsPushUrlTests =
  testGroup
    "classifyAssetsPushUrl"
    [ testCase "git scp" $
        assertEq
          "scp"
          (PushSshGitHub (Just "git"))
          (classifyAssetsPushUrl "git@github.com:alice/overlay-assets.git"),
      testCase "ssh url with user" $
        assertEq
          "ssh user"
          (PushSshGitHub (Just "git"))
          (classifyAssetsPushUrl "ssh://git@github.com/alice/overlay-assets.git"),
      testCase "ssh url without user" $
        assertEq
          "ssh bare"
          (PushSshGitHub Nothing)
          (classifyAssetsPushUrl "ssh://github.com/alice/overlay-assets.git"),
      testCase "https" $
        assertEq
          "https"
          PushWeb
          (classifyAssetsPushUrl "https://github.com/alice/overlay-assets.git"),
      testCase "http" $
        assertEq
          "http"
          PushWeb
          (classifyAssetsPushUrl "http://github.com/alice/overlay-assets.git"),
      testCase "non-github ssh" $
        assertEq
          "other host"
          (PushUnsupported "git@git.example:alice/overlay-assets.git")
          (classifyAssetsPushUrl "git@git.example:alice/overlay-assets.git"),
      testCase "ssh port" $
        assertEq
          "port"
          (PushUnsupported "ssh://git@github.com:22/alice/overlay-assets.git")
          (classifyAssetsPushUrl "ssh://git@github.com:22/alice/overlay-assets.git")
    ]

guardSshIdentityOfferedTests :: TestTree
guardSshIdentityOfferedTests =
  testGroup
    "guardSshIdentityOffered"
    [ testCase "user git" testOfferUserGit,
      testCase "URL without a user" testOfferNoUser,
      testCase "IdentitiesOnly mismatch" testOfferMismatch,
      testCase "tilde match" testOfferTildeMatch,
      testCase "any one of several" testOfferAnyMatch,
      testCase "IdentitiesOnly off" testOfferUnrestricted,
      testCase "GIT_SSH_COMMAND" testOfferGitSshCommand,
      testCase "core.sshCommand" testOfferCoreSshCommand,
      testCase "https ignores GIT_SSH_COMMAND" testOfferHttpsIgnoresOverride,
      testCase "non-github host" testOfferNonGithub,
      testCase "ssh -G failure" testOfferSshGFails,
      testCase "unreadable offered path" testOfferUnreadable,
      testCase "overlay push URL is named as overlay" testOfferOverlayLabel
    ]

data OfferScript = OfferScript
  { osLookup :: String -> IO (Maybe String),
    osFingerprint :: FilePath -> IO (Either T.Text T.Text),
    osGit :: ProcessResult,
    osSsh :: ProcessResult,
    osHome :: FilePath
  }

defaultOfferScript :: OfferScript
defaultOfferScript =
  OfferScript
    { osLookup = \_ -> pure Nothing,
      osFingerprint = \_ -> pure (Right "SHA256:configured"),
      osGit =
        ProcessResult
          { prExitCode = ExitFailure 1,
            prStdout = "",
            prStderr = ""
          },
      osSsh = sshGOut "identitiesonly no\n",
      osHome = "/home/mndz"
    }

sshGOut :: String -> ProcessResult
sshGOut body =
  ProcessResult
    { prExitCode = ExitSuccess,
      prStdout = body,
      prStderr =
        "Pseudo-terminal will not be allocated because stdin is not a terminal.\n"
    }

-- | Run the guard. Returns the result, ssh argvs, git argvs, and fingerprinted paths.
runOffer ::
  T.Text ->
  FilePath ->
  OfferScript ->
  IO (Either T.Text (), [[String]], [[String]], [FilePath])
runOffer url keyPath script = do
  sshSeen <- newIORef ([] :: [[String]])
  gitSeen <- newIORef ([] :: [[String]])
  fingers <- newIORef ([] :: [FilePath])
  let run req = case execCmd req of
        Just ("git", args) -> do
          atomicModifyIORef' gitSeen (\xs -> (xs <> [args], ()))
          pure (osGit script)
        Just ("ssh", args) -> do
          atomicModifyIORef' sshSeen (\xs -> (xs <> [args], ()))
          pure (osSsh script)
        _ ->
          pure (failResult 1 ("unexpected command: " <> show (prMode req)))
      ops =
        baseSshOps
          { saoLookupEnv = osLookup script,
            saoOperatorHome = pure (osHome script),
            saoFingerprint = \path -> do
              atomicModifyIORef' fingers (\xs -> (xs <> [path], ()))
              osFingerprint script path
          }
  result <- guardSshIdentityOffered run ops "/work/assets" keyPath url
  sshs <- readIORef sshSeen
  gits <- readIORef gitSeen
  seenF <- readIORef fingers
  pure (result, sshs, gits, seenF)

assertGitConfig :: [[String]] -> IO ()
assertGitConfig =
  assertEq
    "git config"
    [["-C", "/work/assets", "config", "--get", "core.sshCommand"]]

testOfferUserGit :: IO ()
testOfferUserGit = do
  (result, sshs, gits, _) <-
    runOffer
      "git@github.com:alice/overlay-assets.git"
      configuredKey
      defaultOfferScript
  assertEq "pass" (Right ()) result
  assertEq "ssh -G as git" [["-G", "-l", "git", "github.com"]] sshs
  assertGitConfig gits

testOfferNoUser :: IO ()
testOfferNoUser = do
  (result, sshs, gits, _) <-
    runOffer
      "ssh://github.com/alice/overlay-assets.git"
      configuredKey
      defaultOfferScript
  assertEq "pass" (Right ()) result
  assertEq "ssh -G without a user" [["-G", "github.com"]] sshs
  assertGitConfig gits

testOfferMismatch :: IO ()
testOfferMismatch = do
  let hostel = "/home/mndz/.ssh/keys/shanty_id_ed25519"
      offered = "~/.ssh/keys/shanty_github_id"
      script =
        defaultOfferScript
          { osSsh =
              sshGOut
                "identitiesonly yes\nidentityfile ~/.ssh/keys/shanty_github_id\n",
            osFingerprint = \path ->
              pure $
                if path == hostel
                  then Right "SHA256:hostel"
                  else Right "SHA256:github"
          }
  (result, _, _, _) <-
    runOffer "git@github.com:alice/overlay-assets.git" hostel script
  err <- assertLeft "mismatch" result
  assertTrue "configured path" (T.pack hostel `T.isInfixOf` err)
  assertTrue "offered path" (T.pack offered `T.isInfixOf` err)

testOfferTildeMatch :: IO ()
testOfferTildeMatch = do
  let key = "/home/mndz/.ssh/keys/shanty_github_id"
      script =
        defaultOfferScript
          { osSsh =
              sshGOut
                "identitiesonly yes\nidentityfile none\nidentityfile ~/.ssh/keys/shanty_github_id\n",
            osFingerprint = \_ -> pure (Right "SHA256:same")
          }
  (result, _, _, fingers) <-
    runOffer "ssh://git@github.com/alice/overlay-assets.git" key script
  assertEq "pass" (Right ()) result
  assertTrue "expanded tilde" (key `elem` fingers)
  assertTrue "skipped none" ("none" `notElem` fingers)

testOfferAnyMatch :: IO ()
testOfferAnyMatch = do
  let key = "/keys/cfg"
      match = "/keys/match"
      stop = "/keys/stop"
      script =
        defaultOfferScript
          { osSsh =
              sshGOut
                ( unlines
                    [ "identitiesonly yes",
                      "identityfile /keys/other",
                      "identityfile /keys/match",
                      "identityfile /keys/stop"
                    ]
                ),
            osFingerprint = \path ->
              pure $
                if path == key || path == match
                  then Right "SHA256:want"
                  else Right "SHA256:no"
          }
  (result, _, _, fingers) <-
    runOffer "git@github.com:alice/overlay-assets.git" key script
  assertEq "pass" (Right ()) result
  assertTrue "saw the match" (match `elem` fingers)
  assertTrue "stopped at the first match" (stop `notElem` fingers)

testOfferUnrestricted :: IO ()
testOfferUnrestricted = do
  let script =
        defaultOfferScript
          { osSsh = sshGOut "identitiesonly no\nidentityfile /keys/other\n",
            osFingerprint = \path ->
              pure $
                if path == configuredKey
                  then Right "SHA256:configured"
                  else Right "SHA256:other"
          }
  (result, _, _, fingers) <-
    runOffer "git@github.com:alice/overlay-assets.git" configuredKey script
  assertEq "pass" (Right ()) result
  assertEq "does not fingerprint" [] fingers

testOfferGitSshCommand :: IO ()
testOfferGitSshCommand = do
  let secret = "ssh -o ProxyCommand=secret-proxy"
      script =
        defaultOfferScript
          { osLookup = \k ->
              pure $
                if k == "GIT_SSH_COMMAND"
                  then Just secret
                  else Nothing
          }
  (result, sshs, gits, _) <-
    runOffer "git@github.com:alice/overlay-assets.git" configuredKey script
  err <- assertLeft "env override" result
  assertTrue "names GIT_SSH_COMMAND" ("GIT_SSH_COMMAND" `T.isInfixOf` err)
  assertTrue "does not echo the command" (not (T.pack secret `T.isInfixOf` err))
  assertEq "no ssh" [] sshs
  assertEq "no git config" [] gits

testOfferCoreSshCommand :: IO ()
testOfferCoreSshCommand = do
  let secret = "ssh -o IdentityFile=/tmp/secret-command"
      script =
        defaultOfferScript
          { osGit =
              ProcessResult
                { prExitCode = ExitSuccess,
                  prStdout = secret <> "\n",
                  prStderr = ""
                }
          }
  (result, sshs, gits, _) <-
    runOffer "ssh://git@github.com/alice/overlay-assets.git" configuredKey script
  err <- assertLeft "repo override" result
  assertTrue "names core.sshCommand" ("core.sshCommand" `T.isInfixOf` err)
  assertTrue "does not echo the command" (not (T.pack secret `T.isInfixOf` err))
  assertEq "no ssh" [] sshs
  assertGitConfig gits

testOfferHttpsIgnoresOverride :: IO ()
testOfferHttpsIgnoresOverride = do
  let secret = "ssh -o ProxyCommand=secret-proxy"
      script =
        defaultOfferScript
          { osLookup = \k ->
              pure $
                if k == "GIT_SSH_COMMAND"
                  then Just secret
                  else Nothing
          }
  (result, sshs, gits, _) <-
    runOffer
      "https://github.com/alice/overlay-assets.git"
      configuredKey
      script
  assertEq "pass" (Right ()) result
  assertEq "no ssh" [] sshs
  assertEq "no git config" [] gits

testOfferNonGithub :: IO ()
testOfferNonGithub = do
  let url = "git@git.example:alice/overlay-assets.git"
  (result, sshs, _, _) <- runOffer url configuredKey defaultOfferScript
  err <- assertLeft "unsupported" result
  assertTrue "names the url" (url `T.isInfixOf` err)
  assertEq "no ssh" [] sshs

testOfferSshGFails :: IO ()
testOfferSshGFails = do
  let script =
        defaultOfferScript
          { osSsh =
              ProcessResult
                { prExitCode = ExitFailure 1,
                  prStdout = "",
                  prStderr = "ssh: dump failed\n"
                }
          }
  (result, sshs, _, fingers) <-
    runOffer "git@github.com:alice/overlay-assets.git" configuredKey script
  err <- assertLeft "ssh -G" result
  assertTrue "query failure" ("ssh: dump failed" `T.isInfixOf` err)
  assertEq "queried" [["-G", "-l", "git", "github.com"]] sshs
  assertEq "no fingerprint" [] fingers

testOfferUnreadable :: IO ()
testOfferUnreadable = do
  let offered = "/no/such/offered"
      script =
        defaultOfferScript
          { osSsh =
              sshGOut
                "identitiesonly yes\nidentityfile /no/such/offered\n",
            osFingerprint = \path ->
              pure $
                if path == configuredKey
                  then Right "SHA256:configured"
                  else Left "No such file or directory"
          }
  (result, _, _, _) <-
    runOffer "ssh://github.com/alice/overlay-assets.git" configuredKey script
  err <- assertLeft "unreadable" result
  assertTrue "offered path" (T.pack offered `T.isInfixOf` err)
  assertTrue "fingerprint failure" ("No such file or directory" `T.isInfixOf` err)

testOfferOverlayLabel :: IO ()
testOfferOverlayLabel = do
  let run _ = pure (failResult 1 "no process expected")
  result <- guardSshIdentityOfferedFor "overlay" run baseSshOps "/work/overlay" "/home/mndz/.ssh/id" "file:///srv/overlay.git"
  case result of
    Left err -> do
      assertTrue "names the overlay" ("overlay push URL" `T.isInfixOf` err)
      assertTrue "names the URL" ("file:///srv/overlay.git" `T.isInfixOf` err)
    Right () -> assertFailure "a non-GitHub overlay push URL must fail"
  web <- guardSshIdentityOfferedFor "overlay" run baseSshOps "/work/overlay" "/home/mndz/.ssh/id" "https://github.com/o/mndz-overlay.git"
  assertEq "web URL passes" (Right ()) web

  queried <- newIORef []
  let sshRun req = case execCmd req of
        Just ("git", _) -> pure (osGit defaultOfferScript)
        Just ("ssh", args) -> do
          atomicModifyIORef' queried (\xs -> (xs <> [args], ()))
          pure (sshGOut "identitiesonly no\n")
        _ -> pure (failResult 1 "unexpected command")
  ssh <- guardSshIdentityOfferedFor "overlay" sshRun baseSshOps "/work/overlay" "/home/mndz/.ssh/id" "git@github.com:org/overlay.git"
  assertEq "SSH upstream passes" (Right ()) ssh
  assertEq "SSH upstream queries its host and user" [["-G", "-l", "git", "github.com"]] =<< readIORef queried
