-- | Tests of @scripts/TestOnlyCode.hs@. The command runs on HIE files that
-- GHC writes for a few small modules, with a stand-in for weeder that prints a
-- fixed report.
module Test.TestOnlyCode (environmentTests, tests) where

import Control.Exception (try)
import Control.Monad (forM_)
import Data.List (elemIndex, isPrefixOf)
import Data.Set qualified as Set
import Data.Version (showVersion)
import System.Directory (copyFile, createDirectoryIfMissing, removeDirectoryRecursive, removeFile)
import System.Environment (withArgs)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.IO (IOMode (WriteMode), readFile', withFile)
import System.IO.Temp (createTempDirectory, getCanonicalTemporaryDirectory, withSystemTempDirectory)
import System.Info (fullCompilerVersion)
import System.Posix.Files (createSymbolicLink, setFileMode)
import System.Process (CreateProcess (cwd), proc, readCreateProcessWithExitCode)
import Test.Assert (assertEq, assertTrue, withStderr)
import Test.Tasty (TestTree, testGroup, withResource)
import Test.Tasty.HUnit (testCase)
import TestOnlyCode

-- | Replaces the arguments and the standard error of the process, so it runs
-- before every other test.
environmentTests :: [TestTree]
environmentTests = [testCase "Test-only code usage error" testMain]

tests :: TestTree
tests =
  testGroup
    "Test-only code"
    [ testGroup
        "Groups"
        [ testCase "One definition" testOneDefinition,
          testCase "Chain of small definitions" testChain,
          testCase "Unrelated definitions" testUnrelated,
          testCase "Definitions that share a third one" testShared,
          testCase "Binding with two names" testTwoNames,
          testCase "Old paths of 957d533" testOldPaths
        ],
      withResource compileSample removeDirectoryRecursive $ \sample ->
        testGroup "Command" . map (\(name, test) -> testCase name (sample >>= test)) $
          [ ("Definitions in HIE files", testDefinitions),
            ("Nothing reported", testNothingReported),
            ("How weeder runs", testWeederCall),
            ("Groups at the limit", testPass),
            ("Two groups over the limit", testFailure),
            ("Group without a test file", testNoTestFiles),
            ("Weeder fails", testWeederFails),
            ("Unreadable report", testUnreadable),
            ("Empty report", testEmptyReport),
            ("Position without a definition", testUnknownPosition),
            ("Weeder is not installed", testMissingWeeder)
          ]
    ]

------------------------------------------------------------------------
-- Groups
------------------------------------------------------------------------

-- | A definition with this many lines. Every name has a place of its own.
define :: String -> Int -> [String] -> Definition
define name size_ used =
  Definition
    { file = "src/" <> name <> ".hs",
      start = (10, 1),
      lastLine = 9 + size_,
      names = [Name "Sample" name],
      uses = Set.fromList (map (Name "Sample") used)
    }

-- | The size of every group with its names.
sizes :: [Definition] -> [(Int, [String])]
sizes found = [(size g, concatMap (map plainName . names) (members g)) | g <- groups found]

testOneDefinition :: IO ()
testOneDefinition =
  assertEq "the first and the last line both count" [(21, ["f"])] (sizes [define "f" 21 []])

testChain :: IO ()
testChain = do
  let chain = [define ("f" <> show n) 15 ["f" <> show (n + 1) | n < 9] | n <- [0 .. 9 :: Int]]
  assertEq "one group" [(150, ["f" <> show n | n <- [0 .. 9 :: Int]])] (sizes chain)
  assertEq "in any order" (sizes chain) (sizes (reverse chain))

testUnrelated :: IO ()
testUnrelated =
  assertEq
    "two groups, the longer one first"
    [(16, ["g"]), (15, ["f"])]
    (sizes [define "f" 15 [], define "g" 16 []])

testShared :: IO ()
testShared =
  assertEq
    "one group, the longest definition first"
    [(18, ["g", "f", "shared"])]
    (sizes [define "f" 6 ["shared"], define "g" 10 ["shared"], define "shared" 2 []])

testTwoNames :: IO ()
testTwoNames = do
  let binding name = (define "pair" 12 []) {names = [Name "Sample" name]}
  assertEq "counts once" [(12, ["a", "b"])] (sizes [binding "a", binding "b"])
  assertEq
    "both names connect"
    [(15, ["a", "b", "f", "g"])]
    (sizes [binding "a", binding "b", define "f" 2 ["a"], define "g" 1 ["b"]])

-- | The names that only tests reached in commit 957d533: an old way to apply
-- updates, an old Go planner, and two smaller groups.
-- The table was recorded from a release build of that commit.
testOldPaths :: IO ()
testOldPaths = do
  rows <- drop 1 . lines <$> readFile "test/fixtures/test-only-code/957d533.tsv"
  assertEq "every name" 116 (length rows)
  let found = groups (map recorded rows)
  assertEq "the groups over the limit, and the next one" [280, 144, 26, 22, 16] (take 5 (map size found))
  forM_ (zip ["Update.Apply:applyOverlay", "Update.Go.Plan:planGoPackage"] found) $ \(name, group) ->
    assertTrue ("the group has " <> name) (qualified name `elem` concatMap names (members group))
  where
    recorded row = case columns row of
      [path, from, to, name, used] ->
        Definition path (read from, 1) (read to) [qualified name] (Set.fromList (map qualified (words used)))
      _ -> error ("unexpected row: " <> row)
    columns row = case break (== '\t') row of
      (cell, _ : rest) -> cell : columns rest
      (cell, "") -> [cell]
    qualified name = let (from, plain) = break (== ':') name in Name from (drop 1 plain)

------------------------------------------------------------------------
-- Command
------------------------------------------------------------------------

testMain :: IO ()
testMain = do
  (result, err) <- withStderr (try (withArgs ["nonsense"] main))
  assertEq "exit status" (Left (ExitFailure 1)) result
  assertTrue ("prints the usage: " <> err) ("error: usage: scripts/TestOnlyCode.hs [options]" `isPrefixOf` err)

testDefinitions :: FilePath -> IO ()
testDefinitions sample = withRoot sample $ \root -> do
  report root 228 $
    map
      (uncurry (at "src/Sample/Kinds.hs"))
      [((9, 1), "equations"), ((15, 1), "locals"), ((20, 1), "<+>"), ((22, 1), "left"), ((22, 1), "right"), ((27, 2), "spliced"), ((32, 1), "Shape")]
  found <- reported root
  assertEq
    "names, lines and references"
    [ kind "equations" (9, 1) 12 [],
      kind "locals" (15, 1) 17 ["equations"],
      kind "<+>" (20, 1) 20 ["locals"],
      kind "left" (22, 1) 25 ["equations"],
      kind "right" (22, 1) 25 ["equations"],
      kind "spliced" (27, 2) 30 ["equations"],
      kind "Shape" (32, 1) 33 []
    ]
    found
  where
    kind name from to used =
      Definition "src/Sample/Kinds.hs" from to [Name "Sample.Kinds" name] (Set.fromList (map (Name "Sample.Kinds") used))

testNothingReported :: FilePath -> IO ()
testNothingReported sample = withRoot sample $ \root -> do
  report root 0 []
  (passed, out, err) <- run root
  assertTrue "passes" passed
  assertEq "no problems" "" err
  assertEq "result" "The program reaches every library definition that tests use.\n" out

testWeederCall :: FilePath -> IO ()
testWeederCall sample = withRoot sample $ \root -> do
  report root 0 []
  _ <- run root
  arguments <- lines <$> readFile' (root </> "arguments")
  assertEq
    "the repository's roots, and no test files"
    ["--config=.config/weeder.toml", "--hie-directory=dist/release/hie/lib", "--hie-directory=dist/release/hie/exe"]
    arguments

testPass :: FilePath -> IO ()
testPass sample = withRoot sample $ \root -> do
  report root 228 ["", long "atLimit", long "small", ""]
  (passed, out, err) <- run root
  assertEq "no problems" "" err
  assertTrue "20 lines pass" passed
  assertEq
    "result"
    "Only tests reach 2 library definitions in 2 groups. The largest group has 20 lines (limit: 20).\n"
    out

testFailure :: FilePath -> IO ()
testFailure sample = withRoot sample $ \root -> do
  report root 228 (map long ["overLimit", "small", "caller", "callee", "atLimit"])
  (passed, out, err) <- run root
  assertTrue "fails" (not passed)
  assertEq "prints no result" "" out
  assertEq
    "message"
    [ "error: tests reach this library code, but the program never does (limit: 20 lines)",
      "",
      "  27 lines in 2 definitions, used by test/First.hs, test/Second.hs:",
      "    src/Sample/Long.hs:" <> line "callee" <> "  callee  15",
      "    src/Sample/Long.hs:" <> line "caller" <> "  caller  12",
      "",
      "  21 lines in 1 definition, used by test/Second.hs:",
      "    src/Sample/Long.hs:" <> line "overLimit" <> "  overLimit  21",
      "",
      "These tests say nothing about what the program does.",
      "  - If the program does the same job elsewhere, test that code and delete this.",
      "  - If nothing needs it, delete it together with its tests.",
      "  - If it only helps tests, move it to test/.",
      "See \"Code that only tests reach\" in CONTRIBUTING.md."
    ]
    (lines err)
  where
    line = show . longLine

testNoTestFiles :: FilePath -> IO ()
testNoTestFiles sample = withRoot sample $ \root -> do
  removeDirectoryRecursive (root </> "dist/release/hie/test")
  report root 228 [long "overLimit"]
  (passed, _, err) <- run root
  assertTrue "fails" (not passed)
  assertTrue ("names no test file: " <> err) ("  21 lines in 1 definition:" `elem` lines err)

testWeederFails :: FilePath -> IO ()
testWeederFails sample = withRoot sample $ \root -> do
  report root 3 [long "overLimit"]
  writeFile (root </> "problems") "HIE files from another GHC\n"
  stops root ["weeder stopped with exit status 3:", "HIE files from another GHC", long "overLimit"]

testUnreadable :: FilePath -> IO ()
testUnreadable sample = withRoot sample $ \root ->
  forM_ ["two words", "main: src/A.hs:1: f", "main: src/A.hs:1:x: f", "main: src/A.hs:1:1: f g", "main: src/A.hs:1:1: "] $ \line -> do
    report root 228 [long "small", line]
    stops root ["cannot read this line of weeder's report: " <> line]

testEmptyReport :: FilePath -> IO ()
testEmptyReport sample = withRoot sample $ \root -> do
  report root 228 [""]
  stops root ["weeder found unused code, but its report is empty"]

testUnknownPosition :: FilePath -> IO ()
testUnknownPosition sample = withRoot sample $ \root -> do
  let unknown label line position = do
        report root 228 [long "small", line]
        (passed, _, err) <- run root
        assertTrue (label <> " fails") (not passed)
        assertEq label ("error: weeder reports small at " <> position <> ", but the HIE files hold no such definition there\n") err
      small = show (longLine "small")
  unknown "another line" (at "src/Sample/Long.hs" (2, 1) "small") "src/Sample/Long.hs:2:1"
  unknown "another file" (at "src/Gone.hs" (longLine "small", 1) "small") ("src/Gone.hs:" <> small <> ":1")
  unknown "another name" (at "src/Sample/Long.hs" (longLine "caller", 1) "small") ("src/Sample/Long.hs:" <> show (longLine "caller") <> ":1")

testMissingWeeder :: FilePath -> IO ()
testMissingWeeder sample = withRoot sample $ \root -> do
  removeFile (root </> ".tools/bin/weeder")
  stops root [".tools/bin/weeder is missing. Install the project tools: ./scripts/install-dev-tools"]

-- | The check fails with exactly this error.
stops :: FilePath -> [String] -> IO ()
stops root problem = do
  (passed, out, err) <- run root
  assertTrue "fails" (not passed)
  assertEq "prints no result" "" out
  assertEq "names the cause" ("error: " <> unlines problem) err

------------------------------------------------------------------------
-- A small package
------------------------------------------------------------------------

-- | One of each kind of definition. The tests name its lines.
kinds :: [String]
kinds =
  [ "{-# LANGUAGE TemplateHaskell #-}",
    "",
    "module Sample.Kinds where",
    "",
    "import Language.Haskell.TH",
    "",
    "-- | This and the signature do not count.",
    "equations :: Int -> Int",
    "equations 0 = 1",
    "-- A comment between the equations.",
    "",
    "equations n = n",
    "",
    "locals :: Int -> Int",
    "locals n = go n",
    "  where",
    "    go = equations",
    "",
    "(<+>) :: Int -> Int -> Int",
    "a <+> b = locals a + b",
    "",
    "(left, right) =",
    "  ( equations 1,",
    "    2 :: Int",
    "  )",
    "",
    "$( do",
    "     x <- newName \"x\"",
    "     pure [FunD (mkName \"spliced\") [Clause [VarP x] (NormalB (AppE (VarE 'equations) (VarE x))) []]]",
    " )",
    "",
    "class Shape a where",
    "  corners :: a -> Int"
  ]

-- | Definitions of a given length.
longs :: [String]
longs =
  "module Sample.Long where" : concat [sized "small" 5 "0", sized "atLimit" 20 "0", sized "overLimit" 21 "0", sized "caller" 12 "callee", sized "callee" 15 "0"]
  where
    sized name lineTotal first =
      ["", name <> " :: Int", name <> " =", "  sum", "    [ " <> first]
        <> replicate (lineTotal - 4) "    , 1"
        <> ["    ]"]

-- | The first line of a definition in 'longs'.
longLine :: String -> Int
longLine name = maybe (error ("no definition " <> name)) (+ 1) (elemIndex (name <> " =") longs)

-- | Weeder's line for a definition in 'longs'.
long :: String -> String
long name = at "src/Sample/Long.hs" (longLine name, 1) name

at :: FilePath -> (Int, Int) -> String -> String
at path (row, column) name = "main: " <> path <> ":" <> show row <> ":" <> show column <> ": " <> name

-- | A directory with the HIE files of the sample modules in @hie@, and the
-- stand-in for weeder. GHC only checks the modules, so this is fast.
compileSample :: IO FilePath
compileSample = do
  temp <- getCanonicalTemporaryDirectory
  dir <- createTempDirectory temp "test-only-sample"
  writeFile (dir </> "weeder") . unlines $
    [ "#!/bin/sh",
      "printf '%s\\n' \"$@\" > arguments",
      "cat report",
      "cat problems >&2",
      "exit \"$(cat status)\""
    ]
  setFileMode (dir </> "weeder") 0o755
  forM_ sources $ \(path, contents) -> do
    createDirectoryIfMissing True (takeDirectory (dir </> path))
    writeFile (dir </> path) (unlines contents)
  let ghc = "ghc-" <> showVersion fullCompilerVersion
      flags = ["-package-env=-", "-package=template-haskell", "-v0", "-fno-code", "-fwrite-ide-info", "-hiedir=hie", "-isrc"]
  (status, _, err) <- readCreateProcessWithExitCode (proc ghc (flags <> map fst sources)) {cwd = Just dir} ""
  assertEq ("the sample compiles: " <> err) ExitSuccess status
  pure dir
  where
    sources =
      [ ("src/Sample/Kinds.hs", kinds),
        ("src/Sample/Long.hs", longs),
        ("test/First.hs", ["module First where", "import Sample.Long", "first = callee"]),
        ("test/Second.hs", ["module Second where", "import Sample.Long", "second = caller + overLimit"]),
        -- An import alone is not a use.
        ("test/Third.hs", ["module Third where", "import Sample.Long (overLimit, small)", "third = small"])
      ]

-- | A repository root with the HIE files where the release build puts them.
withRoot :: FilePath -> (FilePath -> IO a) -> IO a
withRoot sample action = withSystemTempDirectory "test-only" $ \root -> do
  forM_ [("lib", "Sample/Kinds"), ("lib", "Sample/Long"), ("test", "First"), ("test", "Second"), ("test", "Third")] $ \(component, name) -> do
    let to = root </> "dist/release/hie" </> component </> name <> ".hie"
    createDirectoryIfMissing True (takeDirectory to)
    copyFile (sample </> "hie" </> name <> ".hie") to
  createDirectoryIfMissing True (root </> "dist/release/hie/exe")
  createDirectoryIfMissing True (root </> ".tools/bin")
  createSymbolicLink (sample </> "weeder") (root </> ".tools/bin/weeder")
  action root

-- | What the stand-in prints, and its exit status.
report :: FilePath -> Int -> [String] -> IO ()
report root status contents = do
  writeFile (root </> "report") (unlines contents)
  writeFile (root </> "problems") ""
  writeFile (root </> "status") (show status)

run :: FilePath -> IO (Bool, String, String)
run root = do
  passed <- withFile (root </> "out") WriteMode $ \out ->
    withFile (root </> "err") WriteMode $ \err ->
      gate out err ["--root", root]
  (passed,,) <$> readFile' (root </> "out") <*> readFile' (root </> "err")
