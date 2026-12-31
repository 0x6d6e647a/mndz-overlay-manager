module Main (main) where

import Control.Monad (unless)
import System.Environment (setEnv)
import System.IO.Temp (withSystemTempDirectory)
import Test.Apply qualified as Apply
import Test.ArchitecturePlans qualified as ArchitecturePlans
import Test.ArchitectureRuns qualified as ArchitectureRuns
import Test.Architectures qualified as Architectures
import Test.Arm64Check qualified as Arm64Check
import Test.Assets qualified as Assets
import Test.AtomClosure qualified as AtomClosure
import Test.CLI qualified as CLI
import Test.CaddyAnalyzer qualified as CaddyAnalyzer
import Test.ChannelApply qualified as ChannelApply
import Test.Channels qualified as Channels
import Test.CheckCache qualified as CheckCache
import Test.CheckPlan qualified as CheckPlan
import Test.Config qualified as Config
import Test.CoverageGate qualified as CoverageGate
import Test.DependText qualified as DependText
import Test.DiskSpace qualified as DiskSpace
import Test.Distfiles qualified as Distfiles
import Test.EbuildEdit qualified as EbuildEdit
import Test.EbuildText qualified as EbuildText
import Test.Ecosystems qualified as Ecosystems
import Test.Engines qualified as Engines
import Test.Ensure qualified as Ensure
import Test.FailedFetch qualified as FailedFetch
import Test.Gastown qualified as Gastown
import Test.Gate qualified as Gate
import Test.GatedPublish qualified as GatedPublish
import Test.GentooTree qualified as GentooTree
import Test.Git qualified as Git
import Test.GitHubResilience qualified as GitHubResilience
import Test.GitVendor qualified as GitVendor
import Test.Gpg qualified as Gpg
import Test.Hangup qualified as Hangup
import Test.Held qualified as Held
import Test.HttpClient qualified as HttpClient
import Test.Lanes qualified as Lanes
import Test.LanguageData qualified as LanguageData
import Test.LeftoverRuns qualified as LeftoverRuns
import Test.ManifestDist qualified as ManifestDist
import Test.Materialize qualified as Materialize
import Test.Md5Cache qualified as Md5Cache
import Test.Metrics qualified as Metrics
import Test.Overlay qualified as Overlay
import Test.OverlayTree qualified as OverlayTree
import Test.OverlayWaves qualified as OverlayWaves
import Test.Owner qualified as Owner
import Test.Pdm qualified as Pdm
import Test.PdmBuilder qualified as PdmBuilder
import Test.Policy qualified as Policy
import Test.Preflight qualified as Preflight
import Test.Priority qualified as Priority
import Test.Progress qualified as Progress
import Test.PythonPackages qualified as PythonPackages
import Test.Rebuild qualified as Rebuild
import Test.ReleaseRecovery qualified as ReleaseRecovery
import Test.Shutdown qualified as Shutdown
import Test.SmokeCheck qualified as SmokeCheck
import Test.SmokeCompileCache qualified as SmokeCompileCache
import Test.SmokeContainer qualified as SmokeContainer
import Test.SmokeDefinitions qualified as SmokeDefinitions
import Test.SmokeImage qualified as SmokeImage
import Test.SmokePlan qualified as SmokePlan
import Test.SmokePrefix qualified as SmokePrefix
import Test.SmokeRun qualified as SmokeRun
import Test.Ssh qualified as Ssh
import Test.StoredFiles qualified as StoredFiles
import Test.Targets qualified as Targets
import Test.Tasty (DependencyType (AllFinish), TestTree, Timeout (..), adjustOption, after, defaultMain, inOrderTestGroup, mkTimeout, testGroup)
import Test.Tasty.Options (IsOption (defaultValue))
import Test.Tasty.QuickCheck (QuickCheckReplay (..), QuickCheckTests (..))
import Test.TempWorkspace qualified as TempWorkspace
import Test.TestOnlyCode qualified as TestOnlyCode
import Test.ToolsContainer qualified as ToolsContainer
import Test.UpstreamFile qualified as UpstreamFile
import Test.UpstreamStore qualified as UpstreamStore
import Test.UpstreamTag qualified as UpstreamTag
import Test.Uv qualified as Uv
import Test.UvBuilder qualified as UvBuilder
import Test.Waves qualified as Waves
import Update.GpgAgent (takeGpgSessionSupervisor)
import Update.SshAgent (takeSshSessionSupervisor)

-- Test taxonomy (Unit vs Integration) — design D3 / CONTRIBUTING.
--
-- Unit: single library concern; no multi-step product pipeline
-- (apply/plan/commit spine); I/O limited to reading small committed fixtures
-- or pure in-memory behavior. Property tests (QuickCheck) are a technique
-- under Unit, not a separate isolation level. They sit in a group named
-- "Properties" in the module of the examples, which `just properties` selects.
--
-- Integration: multi-module workflow; temporary overlay mutation;
-- ApplyEnv / DepsPlanOps / runners / multi-phase apply-plan behavior.
--
-- scripts/coverage runs the top-level group Unit, and then every test outside
-- it, so a test in neither group still runs and counts as Integration.

-- Hang backstop: every test is bounded by this many seconds unless the run
-- sets its own timeout. It is about 20 times the slowest legitimate test, so a
-- loaded machine does not trip it, while a test that never finishes fails by
-- name after one minute instead of stalling the gate.
defaultTestTimeoutSeconds :: Integer
defaultTestTimeoutSeconds = 60

-- Replace only tasty's "no timeout" default. An explicit @--timeout@ or
-- @TASTY_TIMEOUT@ is parsed first and passes through unchanged.
withDefaultTimeout :: Timeout -> Timeout
withDefaultTimeout NoTimeout = mkTimeout (defaultTestTimeoutSeconds * 1000000)
withDefaultTimeout explicit = explicit

-- Property tests repeat: the same seed and number of cases in every run, so
-- that two runs on the same sources test the same inputs and give the same
-- coverage. `just properties` runs them with a random seed. Like the timeout,
-- each default replaces only tasty's own, so an explicit value wins. The one
-- exception is an explicit 100 cases, which looks the same as tasty's default.
defaultPropertySeed, defaultPropertyCases :: Int
defaultPropertySeed = 20261226
defaultPropertyCases = 1000

withDefaultSeed :: QuickCheckReplay -> QuickCheckReplay
withDefaultSeed QuickCheckReplayNone = QuickCheckReplayLegacy defaultPropertySeed
withDefaultSeed explicit = explicit

withDefaultCases :: QuickCheckTests -> QuickCheckTests
withDefaultCases cases
  | cases == defaultValue = QuickCheckTests defaultPropertyCases
  | otherwise = cases

-- Tests that change the whole process: its environment variables, or its
-- arguments and standard error. They run one at a time and before every other
-- test. A program started while a variable is being unset can fail with "Bad
-- address", because the kernel reads the list of variables while it shrinks.
environmentGroup :: TestTree
environmentGroup =
  inOrderTestGroup "Environment" $
    Config.environmentTests <> Assets.environmentTests <> CLI.environmentTests <> CoverageGate.environmentTests <> TestOnlyCode.environmentTests

-- Wait for 'environmentGroup', whether its tests pass or fail. A @-p@ pattern
-- that leaves that group out removes the wait too.
afterEnvironment :: TestTree -> TestTree
afterEnvironment = after AllFinish "$2 == \"Unit\" && $3 == \"Environment\""

main :: IO ()
main = do
  tookGpg <- takeGpgSessionSupervisor
  tookSsh <- takeSshSessionSupervisor
  probed <- Gpg.takeGpgTtyProbe
  priorityProbed <- Priority.takePriorityProbe
  hangupProbed <- Hangup.takeHangupProbe
  unless (tookGpg || tookSsh || probed || priorityProbed || hangupProbed) $ do
    Git.clearGitLocalEnv
    -- One short temp root per test process, set before any test runs. Run
    -- roots, fixtures, and agent sockets land here instead of the real
    -- temp root, and the directory is removed when the suite exits. The
    -- name stays short so AF_UNIX agent socket paths stay under the limit.
    -- Re-entered probe processes never reach this branch.
    withSystemTempDirectory "omt" $ \procTmp -> do
      setEnv "TMPDIR" procTmp
      defaultMain $
        adjustOption withDefaultTimeout . adjustOption withDefaultSeed . adjustOption withDefaultCases $
          testGroup
            "mndz-overlay-manager"
            [ testGroup "Unit" . (environmentGroup :) . map afterEnvironment $
                [ Overlay.tests,
                  OverlayTree.tests,
                  OverlayWaves.tests,
                  Owner.tests,
                  Architectures.unitTests,
                  AtomClosure.unitTests,
                  Config.tests,
                  CheckCache.tests,
                  Channels.unitTests,
                  GentooTree.tests,
                  ToolsContainer.tests,
                  Distfiles.tests,
                  DiskSpace.tests,
                  TempWorkspace.tests,
                  Policy.tests,
                  HttpClient.tests,
                  FailedFetch.unitTests,
                  ReleaseRecovery.tests,
                  Pdm.tests,
                  PdmBuilder.tests,
                  Uv.tests,
                  UvBuilder.tests,
                  Arm64Check.tests,
                  UpstreamStore.tests,
                  UpstreamFile.tests,
                  UpstreamTag.unitTests,
                  Targets.tests,
                  Preflight.tests,
                  Priority.tests,
                  Assets.tests,
                  EbuildEdit.tests,
                  EbuildText.tests,
                  DependText.tests,
                  GitVendor.tests,
                  LanguageData.tests,
                  Gastown.tests,
                  Ssh.tests,
                  Gpg.tests,
                  Hangup.tests,
                  Shutdown.tests,
                  Git.tests,
                  GitHubResilience.unitTests,
                  CLI.tests,
                  Lanes.unitTests,
                  Progress.unitTests,
                  Apply.unitTests,
                  ManifestDist.tests,
                  Materialize.unitTests,
                  Ensure.unitTests,
                  Md5Cache.unitTests,
                  Metrics.unitTests,
                  Ecosystems.unitTests,
                  CheckPlan.unitTests,
                  CaddyAnalyzer.unitTests,
                  SmokePlan.tests,
                  SmokeImage.tests,
                  SmokeCheck.tests,
                  SmokeCompileCache.tests,
                  SmokeContainer.tests,
                  SmokeDefinitions.tests,
                  SmokePrefix.tests,
                  CoverageGate.tests,
                  TestOnlyCode.tests,
                  Engines.tests
                ],
              afterEnvironment . testGroup "Integration" $
                [ Architectures.integrationTests,
                  ArchitecturePlans.integrationTests,
                  ArchitectureRuns.integrationTests,
                  Lanes.integrationTests,
                  Progress.integrationTests,
                  Apply.integrationTests,
                  Materialize.integrationTests,
                  ChannelApply.integrationTests,
                  Md5Cache.integrationTests,
                  Ecosystems.integrationTests,
                  CheckPlan.integrationTests,
                  PythonPackages.tests,
                  CaddyAnalyzer.integrationTests,
                  UpstreamTag.integrationTests,
                  Rebuild.integrationTests,
                  GitHubResilience.integrationTests,
                  FailedFetch.integrationTests,
                  StoredFiles.integrationTests,
                  Waves.integrationTests,
                  LeftoverRuns.integrationTests,
                  SmokeRun.tests,
                  Gate.tests,
                  GatedPublish.tests,
                  Held.tests
                ]
            ]
