{-# LANGUAGE OverloadedStrings #-}

-- | Tests of @scripts/CoverageGate.hs@. The commands run on a small package
-- in a temporary directory, with coverage files that the tests write.
module Test.CoverageGate (environmentTests, tests) where

import Control.Exception (bracket, finally, try)
import Control.Monad (forM_, void)
import CoverageGate
import Data.Aeson (Value, eitherDecodeFileStrict, object, (.=))
import Data.List (isInfixOf, isPrefixOf)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Time (UTCTime (..), fromGregorian)
import GHC.IO.Handle (hDuplicate, hDuplicateTo)
import System.Directory (createDirectoryIfMissing, doesFileExist, removeFile)
import System.Environment (withArgs)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.IO (IOMode (WriteMode), hClose, hFlush, readFile', stderr, withFile)
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertRight, assertTrue)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Trace.Hpc.Mix (BoxLabel (..), CondBox (..), Mix (..), mixCreate)
import Trace.Hpc.Tix (Tix (..), TixModule (..), writeTix)
import Trace.Hpc.Util (Hash, toHash, toHpcPos)

-- | Replaces the arguments and the standard error of the process, so it runs
-- before every other test.
environmentTests :: [TestTree]
environmentTests = [testCase "Coverage gate usage error" testMain]

tests :: TestTree
tests =
  testGroup
    "Coverage gate"
    [ testGroup
        "Floor file"
        [ testCase "Example" testExample,
          testGroup "Rejected" (map rejected mistakes),
          testCase "Several problems in one run" testSeveralProblems,
          testCase "Missing file" testMissingFloorFile,
          testCase "Broken syntax" testBrokenSyntax
        ],
      testGroup
        "Rules"
        [ testCase "Overall floors" testOverallFloors,
          testCase "Distance above a floor" testDistance,
          testCase "Suggested floors" testRaises,
          testCase "Per-module floor" testModuleFloor,
          testCase "Exceptions" testExceptions,
          testCase "Every library module is scored or listed" testUnscored
        ],
      testGroup
        "Commands"
        [ testCase "Counts" testCounts,
          testCase "Runs that disagree" testOtherRun,
          testCase "Stale build" testStaleBuild,
          testCase "No library coverage" testNoLibrary,
          testCase "Two failures in one run" testTwoFailures,
          testCase "Percentages are cut off" testCutOff,
          testCase "Floor to raise" testRaiseMessage,
          testCase "Entries to change" testEntryMessages,
          testCase "Changes since the last pass" testChanges,
          testCase "Unreadable record" testUnreadableRecord,
          testCase "The record changes only on a pass" testRecord,
          testCase "Optimized coverage only reports" testOptimized
        ]
    ]

------------------------------------------------------------------------
-- Floor file
------------------------------------------------------------------------

testExample :: IO ()
testExample = withPackage $ \root -> do
  (passed, out, err) <- run root ["hpc-filters"]
  assertEq "no problems" "" err
  assertTrue "passes" passed
  assertEq
    "one include and one exclude argument"
    ["--include=mndz-overlay-manager-0.1.0.0-inplace:", "--exclude=Update.Apply.TestSupport"]
    (lines out)

-- | A label, a line of the example to replace, its replacement, and the
-- problem to report.
mistakes :: [(String, String, String, String)]
mistakes =
  [ ("No colon", "expressions:        83.0", "expressions 83.0", ":5: unknown entry \"expressions\": a floor needs a colon"),
    ("Misspelled floor", "alternatives:       71.0", "alternatives:       71.0\nboolean: 50", ":7: unknown entry \"boolean\""),
    ("Misspelled section", "exception Update.Pdm.Deps", "exceptoin Update.Pdm.Deps", ":10: unknown entry \"exceptoin\""),
    ("Repeated floor", "alternatives:       71.0", "alternatives:       71.0\nexpressions: 84.0", ":7: repeated entry \"expressions\""),
    ("Repeated module", "unscored Build.GitRev", "unscored Update.Pdm.Deps", ":18: repeated entry \"Update.Pdm.Deps\""),
    ("Comment after a value", "expressions:        83.0", "expressions: 83.0 -- note", ":5: \"expressions\" is not a number: \"83.0 -- note\""),
    ("Empty value", "expressions:        83.0", "expressions:", ":5: \"expressions\" is not a number: \"\""),
    ("Negative value", "expressions:        83.0", "expressions: -83.0", ":5: \"expressions\" is not a number: \"-83.0\""),
    ("Value over 100", "expressions:        83.0", "expressions: 830", ":5: \"expressions\" is not between 0 and 100: 830"),
    ("Missing floor", "module-expressions: 60.0", "", ": missing entry \"module-expressions\""),
    ("No reason", "  reason: no tests yet", "", ":10: \"exception\" needs a reason, and nothing else, for Update.Pdm.Deps"),
    ("Empty reason", "  reason: no tests yet", "  reason:", ":10: \"exception\" needs a reason, and nothing else, for Update.Pdm.Deps"),
    ("Two reasons", "  reason: no tests yet", "  reason: one\n  reason: two", ":10: \"exception\" needs a reason, and nothing else, for Update.Pdm.Deps"),
    ("No module name", "excluded Update.Apply.TestSupport", "excluded", ":14: \"excluded\" needs one module name"),
    ("Unknown exception", "exception Update.Pdm.Deps", "exception Update.Gone", ":10: mndz-overlay-manager.cabal has no library module \"Update.Gone\""),
    ("Unknown excluded module", "excluded Update.Apply.TestSupport", "excluded Test.Apply", ":14: mndz-overlay-manager.cabal has no library module \"Test.Apply\""),
    ("Unknown unscored module", "unscored Build.GitRev", "unscored Build.Gone", ":18: mndz-overlay-manager.cabal has no library module \"Build.Gone\"")
  ]

rejected :: (String, String, String, String) -> TestTree
rejected (label, line, replacement, problem) = testCase label . withPackage $ \root -> do
  assertTrue "the example has the line" (line `elem` lines example)
  writeFloors root (unlines [if l == line then replacement else l | l <- lines example])
  (passed, out, err) <- run root ["hpc-filters"]
  assertEq "names the file, the line and the problem" ("error: .config/coverage.floors" <> problem <> "\n") err
  assertEq "prints no arguments" "" out
  assertTrue "fails" (not passed)

testSeveralProblems :: IO ()
testSeveralProblems = withPackage $ \root -> do
  writeFloors root "expressions: 83\nalternatives: x\nother: 1\n"
  (passed, _, err) <- run root ["hpc-filters"]
  assertTrue "fails" (not passed)
  assertEq
    "reports every problem in the order of the file"
    [ "error: .config/coverage.floors:2: \"alternatives\" is not a number: \"x\"",
      "error: .config/coverage.floors:3: unknown entry \"other\"",
      "error: .config/coverage.floors: missing entry \"module-expressions\""
    ]
    (lines err)

testMissingFloorFile :: IO ()
testMissingFloorFile = withPackage $ \root -> do
  removeFile (root </> ".config/coverage.floors")
  writeCoverage root "coverage-dev" healthy
  forM_ ["hpc-filters", "check"] $ \command -> do
    (passed, _, err) <- run root [command]
    assertTrue (command <> " fails") (not passed)
    assertEq (command <> " names the path") "error: .config/coverage.floors is missing\n" err

testBrokenSyntax :: IO ()
testBrokenSyntax = withPackage $ \root -> do
  writeFloors root "expressions: 83.0\n}\n"
  (passed, _, err) <- run root ["hpc-filters"]
  assertTrue "fails" (not passed)
  assertTrue ("names the file and the line: " <> err) ("error: .config/coverage.floors: (line 2, " `isPrefixOf` err)

------------------------------------------------------------------------
-- Rules
------------------------------------------------------------------------

policy :: Policy
policy = Policy 83 71 60 Map.empty

-- | The broken rules of a library that is one module.
overallFailures :: Policy -> Count -> Count -> [Failure]
overallFailures floors e a =
  failures floors (Set.singleton "All") (Map.singleton "All" (Counts e a mempty))

testOverallFloors :: IO ()
testOverallFloors = do
  assertEq "both at their floors" [] (overallFailures policy (Count 8300 10000) (Count 7100 10000))
  assertEq "both above" [] (overallFailures policy (Count 8301 10000) (Count 7101 10000))
  assertEq
    "expressions just below"
    [BelowFloor Expressions (Count 8299 10000)]
    (overallFailures policy (Count 8299 10000) (Count 7100 10000))
  assertEq
    "alternatives just below"
    [BelowFloor Alternatives (Count 7099 10000)]
    (overallFailures policy (Count 8300 10000) (Count 7099 10000))
  assertEq
    "a floor that no count hits exactly"
    [BelowFloor Expressions (Count 2 3)]
    (overallFailures policy {expressionsFloor = 66.67} (Count 2 3) (Count 71 100))

testDistance :: IO ()
testDistance = do
  assertEq "exactly 1.0 point above" [] (overallFailures policy (Count 8400 10000) (Count 7200 10000))
  assertEq
    "expressions just beyond"
    [AboveFloor Expressions (Count 8401 10000)]
    (overallFailures policy (Count 8401 10000) (Count 7200 10000))
  assertEq
    "alternatives just beyond"
    [AboveFloor Alternatives (Count 7201 10000)]
    (overallFailures policy (Count 8400 10000) (Count 7201 10000))

testRaises :: IO ()
testRaises = do
  let raised e a = raises policy (Counts (Count e 10000) (Count a 10000) mempty)
  assertEq "a floor that is too far away" [(Alternatives, 71.5)] (raised 8320 7204)
  assertEq "the other floor, when it can go up too" [(Expressions, 83.5), (Alternatives, 71.5)] (raised 8360 7204)
  assertEq "a value one hit below a half point plus the margin" [(Expressions, 84)] (raised 8459 7100)
  assertEq "a value at a half point plus the margin" [(Expressions, 84.5)] (raised 8460 7100)
  assertEq "never a lower floor" [] (raised 8200 7000)

-- | A library with one module at the given count, in which nothing else is
-- wrong.
moduleFailures :: [(String, Listing)] -> Count -> [Failure]
moduleFailures entries count =
  failures
    policy {listings = Map.fromList entries}
    (Set.fromList ["Rest", "Small"])
    (Map.fromList [("Rest", Counts (Count 84000 100000) (Count 71 100) mempty), ("Small", Counts count mempty mempty)])

testModuleFloor :: IO ()
testModuleFloor = do
  assertEq "just below" [ModuleBelowFloor "Small" (Count 599 1000)] (moduleFailures [] (Count 599 1000))
  assertEq "exactly at the floor" [] (moduleFailures [] (Count 600 1000))
  assertEq "above" [] (moduleFailures [] (Count 601 1000))
  assertEq "a very small module" [ModuleBelowFloor "Small" (Count 0 1)] (moduleFailures [] (Count 0 1))
  assertEq "a module without expressions" [] (moduleFailures [] mempty)

testExceptions :: IO ()
testExceptions = do
  let excepted = moduleFailures [("Small", Excepted)]
  assertEq "below the floor" [] (excepted (Count 0 1000))
  assertEq "at 62%" [] (excepted (Count 620 1000))
  assertEq "at 62% without the exception" [] (moduleFailures [] (Count 620 1000))
  assertEq "at 64.9%" [] (excepted (Count 649 1000))
  assertEq "at 65%" [NeedlessException "Small" (Count 650 1000)] (excepted (Count 650 1000))

testUnscored :: IO ()
testUnscored = do
  let known = Set.fromList ["All", "Other"]
      scored = Map.singleton "All" (Counts (Count 83 100) (Count 71 100) mempty)
      check listing = failures policy {listings = Map.fromList listing} known scored
  assertEq "an unlisted module without coverage data" [NoCoverageData "Other"] (check [])
  assertEq "an exception does not replace the entry" [NoCoverageData "Other"] (check [("Other", Excepted)])
  assertEq "a listed module without coverage data" [] (check [("Other", Unscored)])
  assertEq "an excluded module" [] (check [("Other", Excluded)])
  assertEq
    "a listed module with coverage data"
    [HasCoverageData "All"]
    (check [("Other", Unscored), ("All", Unscored)])

------------------------------------------------------------------------
-- Commands
------------------------------------------------------------------------

testMain :: IO ()
testMain = withSystemTempDirectory "coverage-gate" $ \dir -> do
  let path = dir </> "stderr"
  result <- withFile path WriteMode $ \file ->
    bracket (hFlush stderr *> hDuplicate stderr) hClose $ \saved -> do
      hDuplicateTo file stderr
      try (withArgs ["nonsense"] main) `finally` (hFlush stderr *> hDuplicateTo saved stderr)
  assertEq "exit status" (Left (ExitFailure 1)) result
  err <- readFile' path
  assertTrue ("prints the usage: " <> err) ("error: usage: scripts/CoverageGate.hs (hpc-filters | check)" `isPrefixOf` err)

testCounts :: IO ()
testCounts = withPackage $ \root -> do
  writeCoverage root "coverage-dev" healthy
  writeRow root "unit" goodHash [(name, unhit m) | (name, m) <- healthy]
  (passed, out, err) <- run root ["check"]
  assertEq "no problems" "" err
  assertTrue "passes" passed
  assertEq
    "table"
    [ "Coverage of the library:",
      "                  expressions  alternatives      booleans",
      "  Overall              83.33%        71.42%        50.00%",
      "  Unit                  0.00%         0.00%         0.00%",
      "  Integration          83.33%        71.42%        50.00%",
      "  Overall floor         83.0%         71.0%          none",
      "Every coverage check passed (floors: .config/coverage.floors)."
    ]
    (lines out)
  written <- eitherDecodeFileStrict (root </> "coverage/summary.json") >>= assertRight "summary.json"
  let metric :: Int -> Int -> Double -> Value
      metric c t percent = object ["covered" .= c, "total" .= t, "percent" .= percent]
      row e a b = object ["expressions" .= e, "alternatives" .= a, "booleans" .= b]
      hit = row (metric 250 300 83.33) (metric 5 7 71.42) (metric 2 4 50)
  assertEq
    "summary"
    ( object
        [ "engine" .= ("hpc" :: String),
          "flavor" .= ("coverage-dev" :: String),
          "floors_enforced" .= True,
          "floors" .= object ["expressions" .= (83 :: Double), "alternatives" .= (71 :: Double), "module_expressions" .= (60 :: Double)],
          "excludes" .= ["Update.Apply.TestSupport" :: String],
          "metrics" .= object ["Overall" .= hit, "Unit" .= row (metric 0 300 0) (metric 0 7 0) (metric 0 4 0), "Integration" .= hit]
        ]
    )
    written

testOtherRun :: IO ()
testOtherRun = withPackage $ \root -> do
  writeCoverage root "coverage-dev" healthy
  writeRow root "unit" otherHash healthy
  (passed, _, err) <- run root ["check"]
  assertTrue "fails" (not passed)
  assertTrue ("names the cause: " <> err) ("error: the coverage data does not fit the build: " `isPrefixOf` err)

testStaleBuild :: IO ()
testStaleBuild = withPackage $ \root -> do
  writeCoverage root "coverage-dev" healthy
  forM_ rowNames $ \row -> writeRow root row otherHash healthy
  (passed, out, err) <- run root ["check"]
  assertTrue "fails" (not passed)
  assertEq "no table with wrong numbers" "" out
  assertTrue ("names the cause: " <> err) ("error: the coverage data does not fit the build: " `isPrefixOf` err)
  assertTrue ("names a module and the way out: " <> err) (all (`isInfixOf` err) ["Big", "just clean coverage-dev"])

testNoLibrary :: IO ()
testNoLibrary = withPackage $ \root -> do
  writeCoverage root "coverage-dev" []
  (passed, _, err) <- run root ["check"]
  assertTrue "fails" (not passed)
  assertEq "says so" "error: no coverage data for the library mndz-overlay-manager-0.1.0.0-inplace\n" err

testTwoFailures :: IO ()
testTwoFailures = withPackage $ \root -> do
  writeCoverage root "coverage-dev" (library (820, 1000) (58, 100) (0, 10))
  (passed, _, err) <- run root ["check"]
  assertTrue "fails" (not passed)
  assertEq
    "standard error"
    [ "error: 2 coverage checks failed (floors: .config/coverage.floors)",
      "",
      "  Overall expressions  79.09% (878 of 1110), floor 83.0%: 44 more needed",
      "  Small                58.00% (58 of 100), module floor 60.0%: 2 more needed",
      "",
      "No earlier local pass is recorded in coverage/last-pass, so there is nothing to compare with.",
      "",
      "HTML report: coverage/html/hpc_index.html"
    ]
    (lines err)
  summary <- doesFileExist (root </> "coverage/summary.json")
  assertTrue "the summary of the failed run exists" summary

testCutOff :: IO ()
testCutOff = withPackage $ \root -> do
  -- 454 of 547 is 82.998%.
  writeCoverage root "coverage-dev" (library (444, 527) (0, 0) (10, 20))
  (passed, out, err) <- run root ["check"]
  assertTrue "fails" (not passed)
  assertTrue ("table: " <> out) ("  Overall              82.99%" `isInfixOf` out)
  assertTrue ("failure: " <> err) ("Overall expressions  82.99% (454 of 547), floor 83.0%: 1 more needed" `isInfixOf` err)

testRaiseMessage :: IO ()
testRaiseMessage = withPackage $ \root -> do
  writeCoverage root "coverage-dev" [("Big", Module (8350, 9980) (1801, 2500) []), ("Small", Module (0, 0) (0, 0) []), ("Update.Pdm.Deps", Module (10, 20) (0, 0) [])]
  (passed, _, err) <- run root ["check"]
  assertTrue "fails" (not passed)
  assertEq
    "a new value for both floors"
    [ "error: 1 coverage check failed (floors: .config/coverage.floors)",
      "",
      "  Overall alternatives  72.04% (1801 of 2500) is more than 1.0 point above its floor of 71.0%.",
      "  Set in .config/coverage.floors:",
      "    expressions: 83.5",
      "    alternatives: 71.5"
    ]
    (take 6 (lines err))

testEntryMessages :: IO ()
testEntryMessages = withPackage $ \root -> do
  writeCoverage root "coverage-dev" [("Big", Module (840, 1000) (71, 100) []), ("Update.Pdm.Deps", Module (13, 20) (0, 0) []), ("Build.GitRev", Module (9, 10) (0, 0) [])]
  (passed, _, err) <- run root ["check"]
  assertTrue "fails" (not passed)
  assertEq
    "says what to change"
    [ "  Update.Pdm.Deps  65.00% (13 of 20) is 5.0 points or more above the module floor of 60.0%. Remove \"exception Update.Pdm.Deps\".",
      "  Small            is not scored: it has no coverage data. Test it, or list it as \"unscored Small\" with a reason.",
      "  Build.GitRev     is listed as unscored, but it has coverage data. Remove \"unscored Build.GitRev\"."
    ]
    (take 3 (drop 2 (lines err)))

testChanges :: IO ()
testChanges = withPackage $ \root -> do
  let changes = drop 1 . dropWhile (not . isPrefixOf "Largest changes since the last local pass (") . lines
  writeCoverage root "coverage-dev" (library (840, 1000) (300, 350) (10, 20))
  (first, _, noErr) <- run root ["check"]
  assertEq "no problems" "" noErr
  assertTrue "passes" first
  -- Big loses the tests of 40 expressions, Small loses 200 tested
  -- expressions, and Update.Pdm.Deps gains 60 untested ones.
  writeCoverage root "coverage-dev" (library (800, 1000) (100, 150) (10, 80))
  (second, _, err) <- run root ["check"]
  assertTrue "fails" (not second)
  assertEq
    "the worst effect on Overall first"
    [ "  Update.Pdm.Deps  expressions 10 of 20 -> 10 of 80",
      "  Big              expressions 840 of 1000 -> 800 of 1000",
      "  Small            expressions 300 of 350 -> 100 of 150"
    ]
    (take 3 (changes err))
  writeFile (root </> "coverage/last-pass") "2026-12-25 09:12\nBig 840 1000 71 100\nGone 30 40 0 0\nUpdate.Pdm.Deps 10 80 0 0\n"
  (_, _, moved) <- run root ["check"]
  assertEq
    "new and removed modules"
    [ "Largest changes since the last local pass (2026-12-25 09:12):",
      "  Big    expressions 840 of 1000 -> 800 of 1000",
      "  Small  expressions (new module) -> 100 of 150",
      "  Gone   expressions 30 of 40 -> (removed)"
    ]
    (take 4 (dropWhile (not . isPrefixOf "Largest") (lines moved)))
  -- Alternatives fail alone, so the list is about them.
  writeCoverage root "coverage-dev" [("Big", Module (840, 1000) (60, 100) []), ("Small", Module (0, 0) (0, 0) []), ("Update.Pdm.Deps", Module (10, 20) (0, 0) [])]
  (_, _, alternatives) <- run root ["check"]
  assertEq "the metric that failed" ["  Big  alternatives 71 of 100 -> 60 of 100"] (take 1 (changes alternatives))

testUnreadableRecord :: IO ()
testUnreadableRecord = withPackage $ \root -> do
  writeCoverage root "coverage-dev" (library (0, 10) (0, 0) (0, 10))
  writeFile (root </> "coverage/last-pass") "2026-12-25 09:12\nBig one two\n"
  (passed, _, err) <- run root ["check"]
  assertTrue "fails" (not passed)
  assertTrue ("counts as missing: " <> err) ("No earlier local pass is recorded" `isInfixOf` err)

testRecord :: IO ()
testRecord = withPackage $ \root -> do
  let record = root </> "coverage/last-pass"
  writeCoverage root "coverage-dev" healthy
  void (run root ["check"])
  saved <- readFile' record
  assertEq "the counts of every scored module" ["Big 244 280 5 7", "Small 0 0 0 0", "Update.Pdm.Deps 6 20 0 0"] (drop 1 (lines saved))
  writeCoverage root "coverage-dev" (library (0, 280) (0, 0) (0, 20))
  (passed, _, _) <- run root ["check"]
  assertTrue "fails" (not passed)
  after <- readFile' record
  assertEq "a failure keeps the record" saved after

testOptimized :: IO ()
testOptimized = withPackage $ \root -> do
  writeCoverage root "coverage-release" [("Big", Module (0, 10) (0, 10) [])]
  (passed, out, err) <- run root ["check", "--flavor", "coverage-release"]
  assertEq "no problems" "" err
  assertTrue "passes below every floor" passed
  assertTrue ("says why: " <> out) ("The coverage floors apply to coverage-dev. This coverage-release run only reports." `elem` lines out)
  recorded <- doesFileExist (root </> "coverage/last-pass")
  assertTrue "is not a pass" (not recorded)
  written <- readFile' (root </> "coverage/summary.json")
  assertTrue ("summary: " <> written) (all (`isInfixOf` written) ["\"flavor\": \"coverage-release\"", "\"floors_enforced\": false"])

------------------------------------------------------------------------
-- A small package
------------------------------------------------------------------------

-- | Covered and total expressions, covered and total alternatives, and for
-- every condition whether it was true and whether it was false. Alternatives
-- are expressions too.
data Module = Module (Int, Int) (Int, Int) [(Bool, Bool)]

-- | Modules that pass every check.
healthy :: [(String, Module)]
healthy =
  [ ("Big", Module (244, 280) (5, 7) [(True, True), (True, False), (False, True), (True, True)]),
    ("Small", Module (0, 0) (0, 0) []),
    ("Update.Pdm.Deps", Module (6, 20) (0, 0) [])
  ]

-- | The scored modules with the given expressions. Update.Pdm.Deps is listed
-- as an exception.
library :: (Int, Int) -> (Int, Int) -> (Int, Int) -> [(String, Module)]
library big small pdm =
  [("Big", Module big (71, 100) []), ("Small", Module small (0, 0) []), ("Update.Pdm.Deps", Module pdm (0, 0) [])]

unhit :: Module -> Module
unhit (Module (_, e) (_, a) conditions) = Module (0, e) (0, a) ((False, False) <$ conditions)

-- | The example of the floor file, with entries that fit the package.
example :: String
example =
  unlines
    [ "-- Coverage floors for `just check`. See CONTRIBUTING.md, \"Coverage floors\".",
      "-- Raise them by hand when the gate asks. Lowering a floor or adding an",
      "-- entry below needs an explicit decision.",
      "",
      "expressions:        83.0",
      "alternatives:       71.0",
      "module-expressions: 60.0",
      "",
      "-- Below the per-module floor.",
      "exception Update.Pdm.Deps",
      "  reason: no tests yet",
      "",
      "-- Not product code.",
      "excluded Update.Apply.TestSupport",
      "  reason: test scaffolding",
      "",
      "-- No coverage data.",
      "unscored Build.GitRev",
      "  reason: runs only while compiling"
    ]

-- | Runs an action with the root of a small package and its floor file.
withPackage :: (FilePath -> IO a) -> IO a
withPackage action = withSystemTempDirectory "coverage-gate" $ \root -> do
  writeFile (root </> "mndz-overlay-manager.cabal") . unlines $
    [ "cabal-version: 3.14",
      "name:          mndz-overlay-manager",
      "version:       0.1.0.0",
      "",
      "library",
      "    -- A comment between fields.",
      "    exposed-modules:",
      "        Big",
      "      , Small",
      "      , Update.Apply.TestSupport",
      "    other-modules:",
      "        Build.GitRev",
      "      , Update.Pdm.Deps",
      "",
      "test-suite mndz-overlay-manager-test",
      "    other-modules: Test.Apply"
    ]
  writeFloors root example
  action root

writeFloors :: FilePath -> String -> IO ()
writeFloors root contents = do
  createDirectoryIfMissing True (root </> ".config")
  writeFile (root </> ".config/coverage.floors") contents

-- | Runs a command and returns whether it passed, its standard output and its
-- standard error.
run :: FilePath -> [String] -> IO (Bool, String, String)
run root args = do
  passed <- withFile (root </> "out") WriteMode $ \out ->
    withFile (root </> "err") WriteMode $ \err ->
      gate out err (args <> ["--root", root])
  (passed,,) <$> readFile' (root </> "out") <*> readFile' (root </> "err")

rowNames :: [String]
rowNames = ["overall", "unit", "integration"]

-- | Writes what a build and its test runs leave behind, with the same counts
-- in every row.
writeCoverage :: FilePath -> String -> [(String, Module)] -> IO ()
writeCoverage root flavor modules = do
  let dir = root </> "dist" </> flavor </> "build/hpc/vanilla/mix"
  forM_ (withUncounted modules) $ \(name, m) -> do
    createDirectoryIfMissing True (takeDirectory (dir </> name))
    mixCreate dir name $
      Mix (name <> ".hs") (UTCTime (fromGregorian 2026 12 25) 0) goodHash 8 [(toHpcPos (1, 1, 1, 1), box) | (box, _) <- ticksOf m]
  forM_ rowNames $ \row -> writeRow root row goodHash modules

writeRow :: FilePath -> String -> Hash -> [(String, Module)] -> IO ()
writeRow root row hash modules = do
  createDirectoryIfMissing True (root </> "coverage/tix")
  writeTix (root </> "coverage/tix" </> row <> ".tix") $
    Tix [TixModule name hash (length ticks) (map snd ticks) | (name, m) <- withUncounted modules, let ticks = ticksOf m]

-- | Adds two modules that must never count, an excluded one and one of the
-- test suite, and gives every module the name GHC uses.
withUncounted :: [(String, Module)] -> [(String, Module)]
withUncounted modules =
  [("mndz-overlay-manager-0.1.0.0-inplace/" <> name, m) | (name, m) <- modules <> [("Update.Apply.TestSupport", untested)]]
    <> [("mndz-overlay-manager-0.1.0.0-inplace-mndz-overlay-manager-test/Test.Apply", untested)]
  where
    untested = Module (0, 50) (0, 10) []

-- | The boxes of a module with their hits, and some boxes that do not count.
ticksOf :: Module -> [(BoxLabel, Integer)]
ticksOf (Module (e, eTotal) (a, aTotal) conditions) =
  [(TopLevelBox ["function"], 0), (LocalBox ["function", "local"], 0)]
    <> hits (ExpBox True) a aTotal
    <> [(BinBox GuardBinBox outcome, if hit then 3 else 0) | (yes, no) <- conditions, (outcome, hit) <- [(True, yes), (False, no)]]
    <> hits (ExpBox False) (e - a) (eTotal - aTotal)
  where
    hits box n size = [(box, if i <= n then 2 else 0) | i <- [1 .. size]]

goodHash, otherHash :: Hash
goodHash = toHash (1 :: Int)
otherHash = toHash (2 :: Int)
