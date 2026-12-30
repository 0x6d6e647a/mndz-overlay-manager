{-# LANGUAGE OverloadedStrings #-}

-- | Release-channel apply for dev-util/claude-code-bin against a real git
-- overlay: one gated, signed unit per channel line, then the shared prune.
module Test.ChannelApply (integrationTests) where

import CLI.Jobs (newWorkBudget)
import Control.Concurrent.MVar (newMVar)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Overlay.Version (parseEbuildVersion)
import System.Directory (createDirectoryIfMissing, listDirectory)
import System.FilePath (takeExtension, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Process (readProcess)
import Test.Assert (assertEq, assertTrue)
import Test.Git (withSigningRepo)
import Test.Support (fetching, fullyReleased, mkTestApplyEnv, printedLines, unusedReleaseOps, unusedVendorOps, writeMatchingCachesForPackage)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Apply (ApplyEnv (..), OutcomeCounts (..), PublishControl (..), outcomeCounts)
import Update.Apply.Errors (ApplyUnitError (..), applyUnitErrorMessage)
import Update.Apply.TestSupport (applyPackagePhase1)
import Update.Check (PackageEntry (..))
import Update.Gate (GateFailure (..), GateHandle (..), GateIdentity (..), GateRequest (..), GateResult (..), passThroughGate)
import Update.Git (GitOps (..))
import Update.Go.Plan (PlanOps (..))
import Update.Held (HeldReason (..))
import Update.Types (ApplyOutcome (..), SuccessLine (..), UpdateSource (..), mkPackageKey)
import Update.UpstreamFile (UpstreamFile (..))

integrationTests :: TestTree
integrationTests =
  testGroup
    "Claude channels"
    [ testCase "latest bump renames in one commit" testLatestBump,
      testCase "old latest becoming stable is kept" testOldLatestKept,
      testCase "both channels leave one version" testBothLeaveOne,
      testCase "a revision body reaches both new versions" testRevisionReachesBoth,
      testCase "dirty template hard-fails without writing" testDirtyTemplate,
      testCase "second unit's dirty check passes after the first commits" testSecondUnitClean,
      testCase "an architecture change is a revision of each version" testArchitectureRevisions,
      testCase "a new version carries an architecture change" testArchitectureWithVersion,
      testCase "a held revision ends the package's work" testArchitectureHeld,
      testGroup
        "Claude channels prune"
        [ testCase "catch-up prunes the old stable version" testPruneCatchUp,
          testCase "leftover after a bump is pruned in its own commit" testPruneAfterBump,
          testCase "a held or unpushed prune prints no removal" testPruneNotPublished,
          testCase "failed latest gate runs no prune" testFailedGateNoPrune
        ]
    ]

------------------------------------------------------------------------
-- Harness
------------------------------------------------------------------------

claudeBody :: T.Text -> T.Text
claudeBody marker =
  T.unlines
    [ "EAPI=8",
      "inherit unpacker verify-sig",
      "# " <> marker,
      "SRC_URI=\"amd64? ( elibc_glibc? ( https://downloads.claude.ai/claude-code-releases/${PV}/linux-x64/claude -> claude-code-${PV}-linux-x64.zst ) )\"",
      "KEYWORDS=\"-* ~amd64 ~arm64\""
    ]

data Run = Run
  { runOutcomes :: [ApplyOutcome],
    -- | Commit subjects after the seed, oldest first.
    runSubjects :: [T.Text],
    -- | Per commit after the seed: its name-status lines for the package.
    runChanges :: [[T.Text]],
    runFiles :: [FilePath],
    runGates :: [GateIdentity],
    runBodies :: [(FilePath, T.Text)]
  }

data Setup = Setup
  { suEbuilds :: [(T.Text, T.Text)],
    suLatest :: T.Text,
    suStable :: T.Text,
    -- | Gate identity that fails.
    suFailGate :: Maybe GateIdentity,
    -- | Edit this ebuild after the seed commit.
    suDirty :: Maybe T.Text,
    suFailPush :: Bool
  }

setup :: [(T.Text, T.Text)] -> T.Text -> T.Text -> Setup
setup ebuilds latest stable = Setup ebuilds latest stable Nothing Nothing False

runChannels :: Setup -> IO Run
runChannels su =
  withSystemTempDirectory "om-claude-apply" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        pkgDir = overlayRoot </> "dev-util" </> "claude-code-bin"
        key = mkPackageKey "dev-util" "claude-code-bin"
        file pv = "claude-code-bin-" <> T.unpack pv <> ".ebuild"
        newest = case suEbuilds su of
          (pv, _) : _ -> pv
          [] -> ""
        entry =
          PackageEntry
            { peKey = key,
              pePN = "claude-code-bin",
              peLocal = parseEbuildVersion newest,
              pePath = pkgDir </> file newest
            }
    createDirectoryIfMissing True pkgDir
    mapM_ (\(pv, body) -> TIO.writeFile (pkgDir </> file pv) body) (suEbuilds su)
    TIO.writeFile (pkgDir </> "Manifest") "DIST seed 1\n"
    writeMatchingCachesForPackage overlayRoot "dev-util" "claude-code-bin" pkgDir
    let base =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
        writeManifest _ _ = do
          names <- listDirectory pkgDir
          TIO.writeFile (pkgDir </> "Manifest") (T.unlines ["DIST " <> T.pack n <> " 1" | n <- sort names, takeExtension n == ".ebuild"])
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
        base
        planOps {poWorkBudget = budget, poCeilingsCache = ceilingsCache}
        writeManifest
        unusedReleaseOps
        unusedVendorOps
        Nothing
        assetsLock
        overlayLock
    withSigningRepo overlayRoot base $ \gitOps -> do
      -- The cache follows the edit, so only the dirty check can catch it.
      for' (suDirty su) $ \pv -> do
        TIO.appendFile (pkgDir </> file pv) "# local edit\n"
        writeMatchingCachesForPackage overlayRoot "dev-util" "claude-code-bin" pkgDir
      gates <- newIORef []
      let feed url
            | url == "https://downloads.claude.ai/claude-code-releases/latest" = Right (parseEbuildVersion (suLatest su))
            | url == "https://downloads.claude.ai/claude-code-releases/stable" = Right (parseEbuildVersion (suStable su))
            | otherwise = Left ("unexpected feed " <> url)
          fetch (Http url _) = pure (feed url)
          fetch other = pure (Left ("unexpected source " <> T.pack (show other)))
          gate request = do
            modifyIORef' gates (<> [grIdentity request])
            pure $
              if Just (grIdentity request) == suFailGate su
                then GateFailed (GateFailure HeldGate "claude-code-bin: fail: version" [] [])
                else GatePassed [] []
          env =
            env0
              { aeGitOps = gitOps,
                aeFetcher = fetching fetch,
                aeGate = passThroughGate {ghGate = gate},
                aeHold = \_ -> pure (Right "/held/claude-code-bin"),
                aePublish =
                  if suFailPush su
                    then (aePublish env0) {pcPushOverlay = \_ _ _ -> pure (Left "remote refused")}
                    else aePublish env0
              }
      seed <- git overlayRoot ["rev-parse", "HEAD"]
      outcomes <- applyPackagePhase1 env overlayRoot entry
      shas <- reverse . lines <$> readProcess "git" ["-C", overlayRoot, "rev-list", seed <> "..HEAD"] ""
      subjects <- mapM (\sha -> T.pack <$> git overlayRoot ["log", "-1", "--format=%s", sha]) shas
      changes <-
        mapM
          (\sha -> filter (T.isInfixOf ".ebuild") . T.lines . T.pack <$> readProcess "git" ["-C", overlayRoot, "show", "--no-renames", "--name-status", "--format=", sha, "--", "dev-util/claude-code-bin"] "")
          shas
      names <- sort . filter ((== ".ebuild") . takeExtension) <$> listDirectory pkgDir
      bodies <- mapM (\n -> (n,) <$> TIO.readFile (pkgDir </> n)) names
      recorded <- readIORef gates
      pure (Run outcomes subjects changes names recorded bodies)
  where
    for' m f = maybe (pure ()) f m
    git root args = trim <$> readProcess "git" (["-C", root] <> args) ""
    trim = reverse . dropWhile (== '\n') . reverse

successLines :: [ApplyOutcome] -> [(T.Text, T.Text, Maybe T.Text)]
successLines outcomes =
  [ (T.pack (show from), T.pack (show to), label)
  | ApplySuccess _ ls _ <- outcomes,
    SuccessLine {slFrom = from, slTo = to, slLabel = label} <- ls
  ]

expectSuccess :: Run -> IO ()
expectSuccess r =
  case [o | o@ApplyHardFail {} <- runOutcomes r] of
    [] -> pure ()
    failures -> assertFailure ("unexpected failure: " <> show failures)

ebuild :: T.Text -> FilePath
ebuild pv = "claude-code-bin-" <> T.unpack pv <> ".ebuild"

added, deleted :: T.Text -> T.Text
added pv = "A\tdev-util/claude-code-bin/" <> T.pack (ebuild pv)
deleted pv = "D\tdev-util/claude-code-bin/" <> T.pack (ebuild pv)

------------------------------------------------------------------------
-- Units
------------------------------------------------------------------------

testLatestBump :: IO ()
testLatestBump = do
  r <- runChannels (setup [("2.1.354", claudeBody "354"), ("2.1.345", claudeBody "345")] "2.1.355" "2.1.345")
  expectSuccess r
  assertEq "one commit" ["dev-util/claude-code-bin: 2.1.355"] (runSubjects r)
  assertEq "rename-like change" [sort [added "2.1.355", deleted "2.1.354"]] (map sort (runChanges r))
  assertEq "files" [ebuild "2.1.345", ebuild "2.1.355"] (runFiles r)
  assertEq "body copied unchanged" (Just (claudeBody "354")) (lookup (ebuild "2.1.355") (runBodies r))
  assertEq "gate tests the target" [GatePV "2.1.355"] (runGates r)
  assertEq
    "labelled success line"
    [(T.pack (show (parseEbuildVersion "2.1.354")), T.pack (show (parseEbuildVersion "2.1.355")), Just "(latest)")]
    (successLines (runOutcomes r))

testOldLatestKept :: IO ()
testOldLatestKept = do
  r <- runChannels (setup [("2.1.355", claudeBody "355")] "2.1.360" "2.1.355")
  expectSuccess r
  assertEq "one commit" ["dev-util/claude-code-bin: 2.1.360"] (runSubjects r)
  assertEq "add only" [[added "2.1.360"]] (runChanges r)
  assertEq "old latest kept for stable" [ebuild "2.1.355", ebuild "2.1.360"] (runFiles r)

testBothLeaveOne :: IO ()
testBothLeaveOne = do
  r <- runChannels (setup [("2.1.355", claudeBody "355")] "2.1.362" "2.1.360")
  expectSuccess r
  assertEq
    "one commit per channel, in policy order"
    ["dev-util/claude-code-bin: 2.1.362", "dev-util/claude-code-bin: 2.1.360"]
    (runSubjects r)
  assertEq
    "latest adds and keeps, stable adds and retires"
    [[added "2.1.362"], sort [added "2.1.360", deleted "2.1.355"]]
    (map sort (runChanges r))
  assertEq "files" [ebuild "2.1.360", ebuild "2.1.362"] (runFiles r)
  assertEq "gates" [GatePV "2.1.362", GatePV "2.1.360"] (runGates r)

testRevisionReachesBoth :: IO ()
testRevisionReachesBoth = do
  r <- runChannels (setup [("2.1.355-r1", claudeBody "355-r1"), ("2.1.352", claudeBody "352")] "2.1.357" "2.1.356")
  expectSuccess r
  assertEq "files" [ebuild "2.1.356", ebuild "2.1.357"] (runFiles r)
  assertEq "latest body" (Just (claudeBody "355-r1")) (lookup (ebuild "2.1.357") (runBodies r))
  assertEq "stable body" (Just (claudeBody "355-r1")) (lookup (ebuild "2.1.356") (runBodies r))

testDirtyTemplate :: IO ()
testDirtyTemplate = do
  r <- runChannels (setup [("2.1.354", claudeBody "354"), ("2.1.345", claudeBody "345")] "2.1.355" "2.1.345") {suDirty = Just "2.1.354"}
  case runOutcomes r of
    [ApplyHardFail _ msg _ _] -> assertEq "dirty involved paths" (applyUnitErrorMessage ApplyDirtyInvolvedPaths) msg
    other -> assertFailure ("expected one hard fail, got " <> show other)
  assertEq "no commit" [] (runSubjects r)
  assertEq "no ebuild written" [ebuild "2.1.345", ebuild "2.1.354"] (runFiles r)
  assertEq "no gate" [] (runGates r)

testSecondUnitClean :: IO ()
testSecondUnitClean = do
  r <- runChannels (setup [("2.1.354", claudeBody "354"), ("2.1.345", claudeBody "345")] "2.1.355" "2.1.352")
  expectSuccess r
  assertEq
    "both units commit"
    ["dev-util/claude-code-bin: 2.1.355", "dev-util/claude-code-bin: 2.1.352"]
    (runSubjects r)
  assertEq
    "each unit retires its own FROM"
    [sort [added "2.1.355", deleted "2.1.354"], sort [added "2.1.352", deleted "2.1.345"]]
    (map sort (runChanges r))
  assertEq "files" [ebuild "2.1.352", ebuild "2.1.355"] (runFiles r)
  assertEq "stable body from the newest local" (Just (claudeBody "354")) (lookup (ebuild "2.1.352") (runBodies r))

------------------------------------------------------------------------
-- Architectures
------------------------------------------------------------------------

-- | An ebuild that names only one of the two listed architectures.
amd64Body :: T.Text -> T.Text
amd64Body = T.replace " ~arm64" "" . claudeBody

testArchitectureRevisions :: IO ()
testArchitectureRevisions = do
  r <- runChannels (setup [("2.1.355", amd64Body "355"), ("2.1.352", amd64Body "352")] "2.1.355" "2.1.352")
  expectSuccess r
  assertEq "one commit for each version" ["dev-util/claude-code-bin: 2.1.355-r1", "dev-util/claude-code-bin: 2.1.352-r1"] (runSubjects r)
  assertEq
    "each replaces its version"
    [sort [added "2.1.355-r1", deleted "2.1.355"], sort [added "2.1.352-r1", deleted "2.1.352"]]
    (map sort (runChanges r))
  assertEq "gates" [GatePV "2.1.355-r1", GatePV "2.1.352-r1"] (runGates r)
  assertEq "the bodies differ only in the architectures" [(ebuild "2.1.352-r1", claudeBody "352"), (ebuild "2.1.355-r1", claudeBody "355")] (runBodies r)
  assertEq
    "lines"
    ["dev-util/claude-code-bin 2.1.355 -> 2.1.355-r1 (adds arm64)", "dev-util/claude-code-bin 2.1.352 -> 2.1.352-r1 (adds arm64)"]
    =<< printedLines (runOutcomes r)

testArchitectureWithVersion :: IO ()
testArchitectureWithVersion = do
  r <- runChannels (setup [("2.1.354", amd64Body "354"), ("2.1.345", amd64Body "345")] "2.1.355" "2.1.345")
  expectSuccess r
  assertEq "no revision of the replaced version" ["dev-util/claude-code-bin: 2.1.355", "dev-util/claude-code-bin: 2.1.345-r1"] (runSubjects r)
  assertEq "bodies" [(ebuild "2.1.345-r1", claudeBody "345"), (ebuild "2.1.355", claudeBody "354")] (runBodies r)
  assertEq
    "lines"
    ["dev-util/claude-code-bin 2.1.354 -> 2.1.355 (latest)", "dev-util/claude-code-bin 2.1.345 -> 2.1.345-r1 (adds arm64)"]
    =<< printedLines (runOutcomes r)

testArchitectureHeld :: IO ()
testArchitectureHeld = do
  r <- runChannels (setup [("2.1.355", amd64Body "355"), ("2.1.352", amd64Body "352")] "2.1.355" "2.1.352") {suFailGate = Just (GatePV "2.1.355-r1")}
  assertEq "one failure" 1 (length [() | ApplyHardFail {} <- runOutcomes r])
  assertEq "gates" [GatePV "2.1.355-r1"] (runGates r)
  assertEq "no commit" [] (runSubjects r)
  assertEq "the stable version is unchanged" (Just (amd64Body "352")) (lookup (ebuild "2.1.352") (runBodies r))

------------------------------------------------------------------------
-- Prune
------------------------------------------------------------------------

testPruneCatchUp :: IO ()
testPruneCatchUp = do
  r <- runChannels (setup [("2.1.356", claudeBody "356"), ("2.1.352", claudeBody "352")] "2.1.356" "2.1.356")
  expectSuccess r
  assertEq "prune commit" ["dev-util/claude-code-bin: prune obsolete ebuilds"] (runSubjects r)
  assertEq "deletes the old stable" [[deleted "2.1.352"]] (runChanges r)
  assertEq "files" [ebuild "2.1.356"] (runFiles r)
  assertEq "the retained version is gated as a prune" [GatePrune] (runGates r)
  assertEq "prints the removal" ["dev-util/claude-code-bin 2.1.352 -> removed"] =<< printedLines (runOutcomes r)

testPruneAfterBump :: IO ()
testPruneAfterBump = do
  r <-
    runChannels
      (setup [("2.1.354", claudeBody "354"), ("2.1.352", claudeBody "352"), ("2.1.345", claudeBody "345")] "2.1.355" "2.1.352")
  expectSuccess r
  assertEq
    "unit then prune"
    ["dev-util/claude-code-bin: 2.1.355", "dev-util/claude-code-bin: prune obsolete ebuilds"]
    (runSubjects r)
  assertEq "prune deletes the leftover" [deleted "2.1.345"] (last (runChanges r))
  assertEq "files" [ebuild "2.1.352", ebuild "2.1.355"] (runFiles r)
  assertEq "gates" [GatePV "2.1.355", GatePrune] (runGates r)
  assertEq
    "removal line after the version line"
    ["dev-util/claude-code-bin 2.1.354 -> 2.1.355 (latest)", "dev-util/claude-code-bin 2.1.345 -> removed"]
    =<< printedLines (runOutcomes r)
  assertEq "the package counts once" (OutcomeCounts 1 0 0) (outcomeCounts (runOutcomes r))

-- | A held prune and one whose push fails print no removal, and leave the
-- package's soft skip out.
testPruneNotPublished :: IO ()
testPruneNotPublished = do
  let catchUp = setup [("2.1.356", claudeBody "356"), ("2.1.352", claudeBody "352")] "2.1.356" "2.1.356"
      failsWithoutLine label su = do
        r <- runChannels su
        assertEq (label <> ": counts") (OutcomeCounts 0 0 1) (outcomeCounts (runOutcomes r))
        assertEq (label <> ": no line") [] =<< printedLines (runOutcomes r)
  failsWithoutLine "gate" catchUp {suFailGate = Just GatePrune}
  failsWithoutLine "push" catchUp {suFailPush = True}

testFailedGateNoPrune :: IO ()
testFailedGateNoPrune = do
  r <-
    runChannels
      (setup [("2.1.354", claudeBody "354"), ("2.1.352", claudeBody "352"), ("2.1.345", claudeBody "345")] "2.1.355" "2.1.352")
        { suFailGate = Just (GatePV "2.1.355")
        }
  case [o | o@ApplyHardFail {} <- runOutcomes r] of
    [_] -> pure ()
    other -> assertFailure ("expected the held latest unit, got " <> show (runOutcomes r) <> " / " <> show other)
  assertEq "no commit" [] (runSubjects r)
  assertEq "no prune gate" [GatePV "2.1.355"] (runGates r)
  assertTrue "leftover stays" (ebuild "2.1.345" `elem` runFiles r)
