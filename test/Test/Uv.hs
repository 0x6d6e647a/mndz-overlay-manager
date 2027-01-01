{-# LANGUAGE OverloadedStrings #-}

-- | Uv lock parsing, pack plan, Python slot lanes, and ebuild rewrites.
module Test.Uv (tests) where

import Data.Aeson (Value (..), toJSON)
import Data.Containers.ListUtils (nubOrd)
import Data.Foldable (for_)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isPrefixOf)
import Data.Maybe (fromMaybe, isJust, isNothing, mapMaybe)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Overlay.Version (parseEbuildVersion, samePV)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.Exit (ExitCode (..))
import System.FilePath (splitDirectories, takeDirectory, takeFileName, (</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue, orFail)
import Test.FakeTools (fixture)
import Test.Support (fromJson, pythonSlots, referenceRows)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Test.Tasty.QuickCheck
  ( Arbitrary (..),
    Gen,
    Property,
    checkCoverage,
    choose,
    chooseInt,
    conjoin,
    counterexample,
    cover,
    elements,
    forAll,
    frequency,
    listOf,
    listOf1,
    resize,
    shrinkList,
    suchThat,
    testProperty,
    vectorOf,
    (===),
  )
import Update.EbuildEdit (ensurePythonSlot, ensureUvArchiveTag)
import Update.PlanReport (newSkippedEbuildReport)
import Update.Process
  ( ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
  )
import Update.Runtime.Ceilings (KeywordTier (..))
import Update.Runtime.Lanes
  ( GapLine (..),
    LaneId (..),
    LaneTarget (..),
    PlanError (..),
    PlannedEbuild (..),
    RuntimeLanePlan (..),
    buildGapLines,
    lookupUvRawTag,
  )
import Update.Uv.Deps (lookupBackendSdist, planBackendSdists)
import Update.Uv.Lock
  ( UvFile (..),
    UvLock (..),
    UvPackage (..),
    UvSource (..),
    lockRequiresPython,
    parseUvLock,
  )
import Update.Uv.Pack
  ( FrozenEntry (..),
    PyprojectBuild (..),
    buildRequiresOf,
    classifyPyprojectBuild,
    frozenUvSyncArgs,
    frozenUvSyncEnv,
    normalizeName,
    parseDryRunSdists,
    parseFreeze,
    requirementName,
    setuptoolsFallbackRequires,
  )
import Update.Uv.Python
  ( ProbeStep (..),
    PythonSlotInventory,
    UvCandidate (..),
    classifyPythonFind,
    discoverPythonSlotInventory,
    inventoryFromRows,
    parseFinalPyVer,
    parseRequiresPython,
    pdmRecordedSync,
    plainCeilingSlot,
    planUvFromCandidates,
    probeOrdered,
    pyVer,
    pythonEbuildRows,
    pythonEbuildSlot,
    slotPythonVersion,
    slotsInProbeOrder,
    tildeCeilingSlot,
    versionSatisfies,
  )

tests :: TestTree
tests =
  testGroup
    "Uv"
    [ testCase "uv.lock from a package index" testLockIndex,
      testCase "uv.lock of the packed project" testLockCodex,
      testCase "uv.lock with a dynamic version" testLockDynamic,
      testCase "uv.lock with every source outside an index" testLockSources,
      testCase "unreadable uv.lock" testLockUnreadable,
      testCase "uv pip freeze lines" testFreeze,
      testCase "distribution names in normalized form" testNormalizeName,
      testCase "frozen sync arguments" testFrozenSync,
      testCase "python slot ceilings" testSlotCeilings,
      testCase "python PYVER slot" testPythonPyverSlot,
      testCase "requires-python chooses one slot" testRequiresPython,
      testCase "requires-python is compared with whole versions" testWholeVersions,
      testCase "packaging gives the same answers" testRequiresReference,
      testCase "tomllib finds the same build requirements" testPyprojectReference,
      testCase "stable and testing versions of a slot differ" testSlotTiers,
      testCase "Gentoo ebuilds that cannot be read are left out" testSkippedPython,
      testCase "sync filter splits and drops plain" testSyncFilter,
      testCase "specifier excludes the newer stable slot" testSpecifierCeiling,
      testCase "probe order and missing interpreter" testProbeOrder,
      testCase "keywords and lane labels" testKeywords,
      testCase "raw archive tag rewrite" testArchiveTag,
      testCase "a source URL in a comment stays" testArchiveTagComment,
      testCase "python slot donor rewrite" testDonorSlot,
      testCase "a comment and a message that name a python slot stay" testSlotMentions,
      testCase "an interpreter in a comment stays, one in a script moves" testInterpreterMentions,
      testCase "an array that cannot be set to one slot is refused" testSlotRefused,
      testCase "build-backend sdist closure" testBuildBackends,
      testCase "backend scratch stays in the work dir" testBackendScratch,
      testGroup
        "Properties"
        [ testProperty "a specifier holds when each clause holds" propClauses,
          testProperty "!= is the opposite of ==" propOpposite,
          testProperty "~=X.Y is >=X.Y,==X.*" propCompatible,
          testProperty "a build-system table is always found" propNoFallback,
          testProperty "each freeze line is one entry or an error" propFreeze,
          testProperty "separators and case do not matter in a name" propNormalizeName
        ]
    ]

fullArches :: [T.Text]
fullArches =
  [ "alpha",
    "amd64",
    "arm",
    "arm64",
    "hppa",
    "loong",
    "m68k",
    "mips",
    "ppc",
    "ppc64",
    "riscv",
    "s390",
    "sparc",
    "x86"
  ]

plainArches :: [T.Text]
plainArches = ["amd64", "arm", "arm64", "ppc", "ppc64", "x86"]

fullKeywords :: T.Text
fullKeywords = T.unwords (map ("~" <>) fullArches)

plainKeywords :: T.Text
plainKeywords = T.unwords (map ("~" <>) plainArches)

fixtureInv :: PythonSlotInventory
fixtureInv =
  pythonSlots
    [ ("3.14", "3.14.10_p1", plainArches),
      ("3.14", "3.14.11", map ("~" <>) fullArches),
      ("3.15", "3.15.3", map ("~" <>) fullArches)
    ]

richInv :: PythonSlotInventory
richInv =
  pythonSlots
    [ ("3.13", "3.13.18_p1", plainArches),
      ("3.13", "3.13.18_p1", map ("~" <>) fullArches),
      ("3.14", "3.14.10_p1", plainArches),
      ("3.14", "3.14.11", map ("~" <>) fullArches),
      ("3.15", "3.15.3", map ("~" <>) fullArches)
    ]

parseFixture :: FilePath -> IO UvLock
parseFixture path = assertRight path . parseUvLock =<< fixture path

-- | Name, version and source of every entry.
entries :: UvLock -> [(T.Text, Maybe T.Text, UvSource)]
entries lock = [(upName p, upVersion p, upSource p) | p <- ulPackages lock]

sdistOf :: UvLock -> T.Text -> [Maybe UvFile]
sdistOf lock name = [upSdist p | p <- ulPackages lock, upName p == name]

testLockIndex :: IO ()
testLockIndex = do
  lock <- parseFixture "uv/index.uv.lock"
  let index = UvRegistry "http://127.0.0.1:8765/simple"
      served file hash = UvFile (Just ("http://127.0.0.1:8765/simple/" <> file)) (Just ("sha256:" <> hash))
  assertEq "version and revision" (1, Just 5) (ulVersion lock, ulRevision lock)
  assertEq "requires" (Just ">=3.11") (lockRequiresPython lock)
  assertEq
    "both versions of the forked name"
    [ ("demo", Just "1.0.0", UvEditable "."),
      ("dotty-name", Just "1.1.0", index),
      ("forked", Just "1.0.0", index),
      ("forked", Just "2.0.0", index),
      ("plain", Just "3.2.1", index)
    ]
    (entries lock)
  assertEq
    "sdists with their hashes"
    [ Just (served "forked/forked-1.0.0.tar.gz" "3dbbad15622aab51292cec1c177e1d1a7ce04283ba981472ccc645f3487fc331"),
      Just (served "forked/forked-2.0.0.tar.gz" "e4710d3523e858b54eb796099ee0980aaf3afc619bc26ad753631d4b4289f4a6")
    ]
    (sdistOf lock "forked")

testLockCodex :: IO ()
testLockCodex = do
  lock <- parseFixture "uv/codex-as-mcp.uv.lock"
  let pypi = UvRegistry "https://pypi.org/simple"
  assertEq "revision" (Just 2) (ulRevision lock)
  assertEq
    "a Windows-only distribution stays in the model"
    [ ("attrs", Just "25.3.0", pypi),
      ("click", Just "8.2.1", pypi),
      ("codex-as-mcp", Just "2026.6.29.1", UvEditable "."),
      ("colorama", Just "0.4.6", pypi),
      ("rpds-py", Just "0.27.0", pypi)
    ]
    (entries lock)
  assertEq "wheels" [1, 1, 0, 1, 2] (map (length . upWheels) (ulPackages lock))

testLockDynamic :: IO ()
testLockDynamic = do
  doc <- fixture "uv/dynamic.uv.lock"
  lock <- assertRight "dynamic" (parseUvLock doc)
  assertEq "no project version" [Nothing] [upVersion p | p <- ulPackages lock, upName p == "demo"]
  err <- assertLeft "index entry" (parseUvLock (T.replace "version = \"3.2.1\"\n" "" doc))
  assertEq "a package index entry needs one" "uv.lock is missing package version for plain" err

testLockSources :: IO ()
testLockSources = do
  sources <- parseFixture "uv/sources.uv.lock"
  assertEq
    "sources"
    [ ("archdep", Just "0.3.0", UvArchive "../arch/archdep-0.3.0.tar.gz"),
      ("demo", Just "1.0.0", UvEditable "."),
      ("localdep", Just "0.0.1", UvDirectory "../local"),
      ("member", Just "1.0", UvEditable "libs/member"),
      ("plain", Just "3.2.1", UvRegistry "http://127.0.0.1:8765/simple"),
      ("tool", Just "0.1.0", UvGit "file:///work/gitsrc?branch=main#4b8652e25cd9aa6dd6f4810b7d0d4b83f068c674")
    ]
    (entries sources)
  assertEq
    "an archive has a hash and no URL"
    [Just (UvFile Nothing (Just "sha256:a895aaec725d21e7ea12971999be3632d5dc67037d11ea387d2ce4a12751d827"))]
    (sdistOf sources "archdep")
  local <- parseFixture "uv/local.uv.lock"
  assertEq
    "local index and direct URL"
    [ ("demo", Just "1.0.0", UvSourceOther),
      ("flatdep", Just "1.4.0", UvRegistry "../flat"),
      ("urldep", Just "2.0.1", UvUrl "http://127.0.0.1:8765/urldep-2.0.1-py3-none-any.whl")
    ]
    (entries local)
  assertEq "a local index records neither" [Just (UvFile Nothing Nothing)] (sdistOf local "flatdep")

-- | Broken documents, which no tool writes.
testLockUnreadable :: IO ()
testLockUnreadable = do
  rejected "version = [" "unreadable uv.lock"
  rejected "revision = 3" "uv.lock is missing version"
  rejected "version = 2" "unsupported uv.lock version"
  rejected "version = -1" "unsupported uv.lock version"
  rejected "version = 1\npackage = 3" "uv.lock package array is unreadable"
  rejected "version = 1\npackage = [3]" "uv.lock package entry is not a table"
  rejected "version = 1\n[[package]]\nversion = \"1\"" "uv.lock is missing package name"
  rejected "version = 1\n[[package]]\nname = \"a\"\nsdist = 3" "uv.lock distribution file is unreadable"
  rejected "version = 1\n[[package]]\nname = \"a\"\nsdist = { url = 3 }" "uv.lock is missing distribution url"
  rejected "version = 1\n[[package]]\nname = \"a\"\nwheels = 3" "uv.lock file list is unreadable"
  where
    rejected doc expected =
      assertEq (T.unpack doc) (Left expected) (parseUvLock doc)

testFreeze :: IO ()
testFreeze = do
  pins <- assertRight "index" . parseFreeze =<< fixture "uv/index.freeze"
  assertEq "pins" [FrozenPin "dotty-name" "1.1.0", FrozenPin "forked" "2.0.0", FrozenPin "plain" "3.2.1"] pins
  sources <- assertRight "sources" . parseFreeze =<< fixture "uv/sources.freeze"
  assertEq
    "every line is one entry"
    [ FrozenDirect "archdep" "file:///work/arch/archdep-0.3.0.tar.gz",
      FrozenDirect "localdep" "file:///work/local",
      FrozenEditable "file:///work/sources/libs/member",
      FrozenPin "plain" "3.2.1",
      FrozenDirect "tool" "git+file:///work/gitsrc@4b8652e25cd9aa6dd6f4810b7d0d4b83f068c674"
    ]
    sources
  assertEq "blank output" (Right []) (parseFreeze "\n  \n")
  assertEq
    "another form is an error"
    [Left "could not read uv pip freeze line: plain", Left "could not read uv pip freeze line: ==1.0", Left "could not read uv pip freeze line: plain=="]
    (map parseFreeze ["plain", "==1.0", "plain=="])
  assertEq
    "more text around a name or a version"
    [Left ("could not read uv pip freeze line: " <> line) | line <- noisy]
    (map parseFreeze noisy)
  where
    noisy = ["a==1 # note", "a==1; python_version > '3'", "note a==1", "a===1", "a b @ https://example.org/a.whl"]

-- | One line of @uv pip freeze@ with its entry, or a line that is not one.
freezeLine :: Gen (T.Text, Maybe FrozenEntry)
freezeLine = do
  name <- elements ["plain", "Dotty.Name", "a_b-c", "x2"]
  version <- elements ["1", "1.0.0", "2.0rc1", "1!2.0", "1.0+cu12", "0.1.dev3"]
  reference <- elements ["file:///work/a", "git+https://example.org/a@4b8652e", "https://example.org/a==1.whl"]
  padding <- elements ["", " ", "\t"]
  (line, entry) <-
    elements
      [ (name <> "==" <> version, Just (FrozenPin name version)),
        (name <> " @ " <> reference, Just (FrozenDirect name reference)),
        ("-e " <> reference, Just (FrozenEditable reference)),
        (name <> " " <> version, Nothing),
        (name <> "==" <> version <> " # note", Nothing),
        ("# " <> name <> "==" <> version, Nothing),
        (name <> "==" <> version <> " @ " <> reference, Nothing)
      ]
  pure (padding <> line <> padding, entry)

propFreeze :: Property
propFreeze =
  checkCoverage . forAll (resize 5 (listOf (frequency [(9, freezeLine `suchThat` (isJust . snd)), (1, freezeLine)]))) $ \picks ->
    let body = T.intercalate "\n\n" (map fst picks)
        refused = any (isNothing . snd) picks
     in cover 10 refused "a line that is not an entry"
          . cover 20 (not (refused || null picks)) "entries only"
          . counterexample (T.unpack body)
          $ case [T.strip line | (line, Nothing) <- picks] of
            [] -> parseFreeze body === Right (mapMaybe snd picks)
            bad : _ -> parseFreeze body === Left ("could not read uv pip freeze line: " <> bad)

propNormalizeName :: Property
propNormalizeName =
  forAll (resize 4 (listOf1 (elements ["a", "B2", "Foo", "9"]))) $ \parts ->
    forAll (vectorOf (length parts) (elements ["-", "_", ".", "--", "-._"])) $ \separators ->
      let name = T.concat (concat (zipWith (\part separator -> [part, separator]) parts separators))
          normal = normalizeName name
       in conjoin
            [ normal === T.intercalate "-" (map T.toLower parts),
              normalizeName normal === normal
            ]

testNormalizeName :: IO ()
testNormalizeName = do
  assertEq
    "case, separators and runs of them"
    ["plain", "dotty-name", "dotty-name", "dotty-name", "a-b-c", "a-b"]
    (map normalizeName ["Plain", "dotty-name", "Dotty_Name", "dotty.name", "A__b.-C", "a-_.b"])
  assertEq "requirement" "ruamel-yaml" (requirementName "ruamel.yaml[jinja2] >=0.18")

-- | Documents that all require only @flit_core@.
buildForms :: [(String, T.Text)]
buildForms =
  [ ("header with spaces", "[ build-system ]\nrequires = [\"flit_core\"]\n"),
    ("dotted key", "build-system.requires = [\"flit_core\"]\n"),
    ("inline table", "build-system = { requires = [\"flit_core\"] }\n"),
    ("quoted keys", "['build-system']\n\"requires\" = [\"flit_core\"]\n"),
    ( "table name inside a text",
      "[project]\ndescription = \"\"\"\n[build-system]\nrequires = [\"wrong\"]\n\"\"\"\n[build-system]\nrequires = [\"flit_core\"]\n"
    )
  ]

testPyprojectReference :: IO ()
testPyprojectReference = do
  rows <- referenceRows "pyproject.tsv"
  assertTrue "has rows" (length rows > 30)
  for_ rows $ \case
    [document, answer] ->
      assertEq (T.unpack document) (fromJson answer) $
        case classifyPyprojectBuild (fromJson document) of
          Left _ -> String "error"
          Right NoBuildSystem -> Null
          Right (BuildRequires requires) -> toJSON requires
    row -> assertEq "two columns" 2 (length row)

-- | A document with a build-system table, with the form of the table and what
-- it requires.
data Pyproject = Pyproject String [T.Text] T.Text
  deriving (Show)

instance Arbitrary Pyproject where
  arbitrary = do
    requires <- resize 4 (listOf (elements ["setuptools>=61.2", "hatchling", "a # b", "flit_core <4,>=3", "x[toml]", "[build-system]"]))
    before <- resize 3 (listOf (elements ["# [build-system]", "", "title = 'x'", "note = \"\"\"\n[build-system]\nrequires = []\n\"\"\"", "requires = ['wrong']"]))
    quote <- elements ["\"", "'"]
    separator <- elements [", ", ",\n  ", " , # why, [\"\n"]
    ending <- elements ["", ",", ",\n"]
    let array = "[" <> T.intercalate separator [quote <> r <> quote | r <- requires] <> (if null requires then "" else ending) <> "]"
    header <- elements ["[build-system]", "[ build-system ]", "\t[build-system] # note", "[\"build-system\"]", "['build-system']"]
    key <- elements ["requires", "\"requires\"", "'requires'"]
    equals <- elements ["=", " = ", "\t=  "]
    (form, table) <-
      elements
        [ ("header", [header, key <> equals <> array]),
          ("header", [header, "build-backend = \"x\"", key <> equals <> array]),
          ("dotted key", ["build-system." <> key <> equals <> array]),
          ("inline table", ["build-system = { " <> key <> equals <> inline requires quote <> " }"])
        ]
    after <- elements [[], ["[project]", "requires = ['wrong']"], ["[tool.build-system]", "requires = ['wrong']"], ["[[tool.x]]", "requires = 1"]]
    newline <- elements ["\n", "\r\n"]
    pure (Pyproject form requires (T.replace "\n" newline (T.unlines (nubOrd before <> table <> after))))
    where
      inline requires quote = "[" <> T.intercalate "," [quote <> r <> quote | r <- requires] <> "]"

propNoFallback :: Property
propNoFallback =
  checkCoverage $ \(Pyproject form requires document) ->
    cover 20 (form == "header") "header"
      . cover 10 (form == "dotted key") "dotted key"
      . cover 10 (form == "inline table") "inline table"
      . cover 5 ("[ build-system ]" `T.isInfixOf` document) "header with spaces"
      $ classifyPyprojectBuild document === Right (BuildRequires requires)

testBuildBackends :: IO ()
testBuildBackends = do
  quoted <-
    assertRight "single quotes" $
      classifyPyprojectBuild $
        T.unlines
          [ "[build-system]",
            "requires = [",
            "  'setuptools>=61.2',",
            "  'setuptools_scm[toml]>=3.4.1', # keep",
            "]"
          ]
  assertEq
    "quoted requires"
    (BuildRequires ["setuptools>=61.2", "setuptools_scm[toml]>=3.4.1"])
    quoted
  assertEq
    "requirement name"
    "setuptools-scm"
    (requirementName "setuptools_scm[toml]>=3.4.1")
  assertEq
    "marker name"
    "typing-extensions"
    (requirementName "typing-extensions >=4.6.0,!=4.7.0")
  assertEq
    "no build-system table"
    (Right NoBuildSystem)
    (classifyPyprojectBuild "[project]\nname = \"h11\"\n")
  assertEq "setuptools fallback" ["setuptools", "wheel"] (buildRequiresOf NoBuildSystem)
  assertEq "exported fallback" ["setuptools", "wheel"] setuptoolsFallbackRequires
  malformed <- assertLeft "malformed requires" $ classifyPyprojectBuild "[build-system]\nrequires = 1\n"
  assertTrue "requires array" ("not an array" `T.isInfixOf` malformed)
  emptyReqs <- assertRight "empty requires" $ classifyPyprojectBuild "[build-system]\nrequires = []\n"
  assertEq "empty list" (BuildRequires []) emptyReqs
  for_ buildForms $ \(label, document) ->
    assertEq label (Right (BuildRequires ["flit_core"])) (classifyPyprojectBuild document)
  assertEq "a document that is not TOML" (Left "unreadable pyproject.toml") (classifyPyprojectBuild "[build-system]\nrequires = [\"flit_core\"\n")
  assertEq "a table without the key" (Left "build-system table has no requires") (classifyPyprojectBuild "[build-system]\n[tool.x]\nrequires = [\"wrong\"]\n")
  captured <- assertRight "captured dry run" . parseDryRunSdists =<< fixture "uv/backend-dry-run.log"
  assertEq
    "hatchling closure"
    [ ("hatchling", "1.32.4", "hatchling-1.32.4.tar.gz"),
      ("packaging", "26.3", "packaging-26.3.tar.gz"),
      ("pathspec", "1.1.1", "pathspec-1.1.1.tar.gz"),
      ("pluggy", "1.7.0", "pluggy-1.7.0.tar.gz"),
      ("tomlkit", "0.15.2", "tomlkit-0.15.2.tar.gz"),
      ("trove-classifiers", "2026.9.21.13", "trove_classifiers-2026.9.21.13.tar.gz")
    ]
    captured
  chosen <-
    assertRight "would install" $
      parseDryRunSdists $
        T.unlines
          [ "DEBUG Selecting: setuptools-scm==10.3.4 [compatible] (setuptools_scm-10.3.4.tar.gz)",
            "DEBUG Selecting: setuptools-scm==8.3.1 [compatible] (setuptools_scm-8.3.1.tar.gz)",
            "DEBUG Selecting: setuptools==84.0.0 [compatible] (setuptools-84.0.0.tar.gz)",
            "Would install 2 packages",
            " + setuptools==84.0.0",
            " + setuptools-scm==8.3.1"
          ]
  assertEq
    "final sdists only"
    [ ("setuptools", "84.0.0", "setuptools-84.0.0.tar.gz"),
      ("setuptools-scm", "8.3.1", "setuptools_scm-8.3.1.tar.gz")
    ]
    chosen
  onlyWheel <-
    assertLeft "would install wheel" $
      parseDryRunSdists $
        T.unlines
          [ "DEBUG Selecting: poetry-core==2.5.0 [compatible] (poetry_core-2.5.0-py3-none-any.whl)",
            "Would install 1 package",
            " + poetry-core==2.5.0"
          ]
  assertTrue "wheel is not packed" ("non-sdist" `T.isInfixOf` onlyWheel)

-- | The materialize container bind-mounts the unit work directory. A fake
-- runner records the paths uv and python are given and reads those files
-- while the call is in progress.
testBackendScratch :: IO ()
testBackendScratch = withSystemTempDirectory "uv-scratch" $ \work -> do
  called <- newIORef False
  empty <- planBackendSdists (mark called) "3.13" [] (work </> "missing")
  assertEq "empty plan" (Right []) empty
  assertEq "empty plan does not run" False =<< readIORef called
  venvRef <- newIORef ""
  reqRef <- newIORef ""
  let dry =
        T.unlines
          [ "DEBUG Selecting: setuptools==84.0.0 [compatible] (setuptools-84.0.0.tar.gz)",
            "Would install 1 package",
            " + setuptools==84.0.0"
          ]
      runPlan req = case prMode req of
        ExecCmd "uv" ["venv", "--python", py, venv] -> do
          assertEq "slot interpreter" "/usr/bin/python3.13" py
          writeIORef venvRef venv
          pure ok
        ExecCmd "uv" args -> do
          let path = flagArg "-r" args
          exists <- doesFileExist path
          body <- TIO.readFile path
          assertTrue "requirements exist when uv runs" exists
          assertEq "requirements body" "setuptools>=61\n" body
          writeIORef reqRef path
          pure ok {prStdout = T.unpack dry}
        other -> assertFailure ("unexpected plan command: " <> show other)
  planned <-
    assertRight "plan" =<< planBackendSdists runPlan "3.13" ["setuptools>=61"] work
  assertEq
    "planned sdist"
    [("setuptools", "84.0.0", "setuptools-84.0.0.tar.gz")]
    planned
  venv <- readIORef venvRef
  reqPath <- readIORef reqRef
  assertTrue "venv under work" (underWork work venv)
  assertTrue "requirements under work" (underWork work reqPath)
  assertEq "same scratch dir" (takeDirectory venv) (takeDirectory reqPath)
  assertTrue
    "plan prefix"
    ("uv-backend-plan-" `isPrefixOf` takeFileName (takeDirectory reqPath))
  scriptRef <- newIORef ""
  let runUrl req = case prMode req of
        ExecCmd "/usr/bin/python3.13" (script : "setuptools" : "84.0.0" : _) -> do
          exists <- doesFileExist script
          body <- TIO.readFile script
          assertTrue "script exists when python runs" exists
          assertTrue "script queries pypi" ("pypi.org" `T.isInfixOf` body)
          writeIORef scriptRef script
          pure
            ok
              { prStdout =
                  "https://files.pythonhosted.org/packages/source/s/setuptools/setuptools-84.0.0.tar.gz\n" <> replicate 64 'a' <> "\n"
              }
        other -> assertFailure ("unexpected url command: " <> show other)
  found <-
    assertRight "url"
      =<< lookupBackendSdist runUrl "3.13" "setuptools" "84.0.0" work
  assertEq
    "sdist url and hash"
    ("https://files.pythonhosted.org/packages/source/s/setuptools/setuptools-84.0.0.tar.gz", T.replicate 64 "a")
    found
  script <- readIORef scriptRef
  assertTrue "script under work" (underWork work script)
  assertEq "script name" "sdist_url.py" (takeFileName script)
  assertTrue
    "url prefix"
    ("uv-sdist-url-" `isPrefixOf` takeFileName (takeDirectory script))
  where
    mark ref _ = do
      writeIORef ref True
      pure ok
    ok =
      ProcessResult
        { prExitCode = ExitSuccess,
          prStdout = "",
          prStderr = ""
        }
    flagArg flag args = case dropWhile (/= flag) args of
      (_ : path : _) -> path
      _ -> ""
    underWork parent path =
      splitDirectories parent `isPrefixOf` splitDirectories path

testFrozenSync :: IO ()
testFrozenSync = do
  assertEq
    "frozen args"
    ["sync", "--frozen", "--all-groups", "--no-install-project", "--python", "3.14"]
    (frozenUvSyncArgs "3.14")
  assertEq "no python downloads" [("UV_PYTHON_DOWNLOADS", "never")] frozenUvSyncEnv

testSlotCeilings :: IO ()
testSlotCeilings = do
  assertEq "amd64 plain" (Just "3.14") (plainCeilingSlot "amd64" fixtureInv)
  assertEq "amd64 tilde" (Just "3.15") (tildeCeilingSlot "amd64" fixtureInv)
  assertEq "alpha plain" Nothing (plainCeilingSlot "alpha" fixtureInv)
  assertEq "alpha tilde" (Just "3.15") (tildeCeilingSlot "alpha" fixtureInv)

testPythonPyverSlot :: IO ()
testPythonPyverSlot = do
  assertEq
    "regular slot"
    (Right (Just "3.14"))
    (pythonEbuildSlot "3.14.7" (pyverEbuild "$(ver_cut 1-2)" "amd64 ~arm"))
  assertEq
    "free-threaded slot"
    (Right Nothing)
    (pythonEbuildSlot "0.3.14.7" (pyverEbuild "\"$(ver_cut 2-3)t\"" "~amd64"))
  let rows =
        concatMap
          orFail
          [ pythonEbuildRows "3.14.7" (pyverEbuild "$(ver_cut 1-2)" "amd64 ~arm"),
            pythonEbuildRows "3.14.8" (pyverEbuild "$(ver_cut 1-2)" "~amd64 ~arm"),
            pythonEbuildRows "3.15.0" (pyverEbuild "$(ver_cut 1-2)" "~amd64 ~arm"),
            pythonEbuildRows "0.3.15.0" (pyverEbuild "\"$(ver_cut 2-3)t\"" "~amd64"),
            pythonEbuildRows "3.14.9999" (pyverEbuild "$(ver_cut 1-2)" "~amd64"),
            pythonEbuildRows "3.16.0_alpha3" (pyverEbuild "$(ver_cut 1-2)" "~amd64"),
            pythonEbuildRows "3.16.0_beta2" (pyverEbuild "$(ver_cut 1-2)" "~amd64"),
            pythonEbuildRows "3.16.0_pre1" (pyverEbuild "$(ver_cut 1-2)" "~amd64"),
            pythonEbuildRows "3.16.0_rc1" (pyverEbuild "$(ver_cut 1-2)" "~amd64")
          ]
      inv = inventoryFromRows rows
  assertEq "pyver plain" (Just "3.14") (plainCeilingSlot "amd64" inv)
  assertEq "pyver tilde" (Just "3.15") (tildeCeilingSlot "amd64" inv)
  where
    pyverEbuild expr keywords =
      T.unlines
        [ "PYVER=" <> expr,
          "SLOT=\"${PYVER}\"",
          "KEYWORDS=\"" <> keywords <> "\""
        ]

testRequiresPython :: IO ()
testRequiresPython = do
  broad <-
    mustPlan
      ">=3.11"
      [cand "2026.2.2.1" "2026.2.2.1" ">=3.11"]
  assertEq "one pv" [parseEbuildVersion "2026.2.2.1"] (rlpUniquePVs broad)
  assertTrue
    "bare slot while 3.14 is stable"
    (all ((== Just "3.14") . ltRuntimeReq) (selected broad))
  onlyNew <-
    mustPlan
      ">=3.15"
      [cand "2026.6.29.1" "v2026.6.29.1" ">=3.15"]
  assertTrue
    "no plain target"
    (all ((== Nothing) . ltPackagePV) (plainLanes onlyNew))
  assertTrue
    "tilde lanes choose 3.15"
    (all ((== Just "3.15") . ltRuntimeReq) (selected onlyNew))
  let narrow =
        planUvFromCandidates
          fixtureInv
          []
          [parseEbuildVersion "2026.2.2.1"]
          [cand "2026.2.2.1" "2026.2.2.1" ">=3.8,<3.14"]
  assertEq "below 3.14 is not selected" (Left PlanZeroPlannedPVs) narrow
  let bad =
        planUvFromCandidates
          fixtureInv
          []
          [parseEbuildVersion "2026.2.2.1"]
          [cand "2026.2.2.1" "2026.2.2.1" "python3"]
  assertEq "unrecognized specifier" (Left PlanZeroPlannedPVs) bad
  split <-
    mustPlan
      "two slots"
      [ cand "2026.2.2.1" "2026.2.2.1" ">=3.11",
        cand "2026.6.29.1" "v2026.6.29.1" ">=3.15"
      ]
  assertEq "two pvs" 2 (length (rlpUniquePVs split))
  one <-
    mustPlan
      "same slot"
      [cand "2026.2.2.1" "2026.2.2.1" ">=3.11"]
  assertEq "one pv when slots agree" 1 (length (rlpUniquePVs one))

-- | A final version and specifier clauses near it.
data Specifiers = Specifiers [Integer] [T.Text]
  deriving (Show)

instance Arbitrary Specifiers where
  arbitrary = do
    version <- numbers
    clauses <- resize 4 (listOf1 (clauseNear version))
    pure (Specifiers version clauses)
    where
      numbers = (\minor patch -> [3, minor, patch]) <$> choose (0, 15) <*> choose (0, 20)
  shrink (Specifiers version clauses) = [Specifiers version kept | kept@(_ : _) <- shrinkList (const []) clauses]

clauseNear :: [Integer] -> Gen T.Text
clauseNear version = do
  size <- chooseInt (1, 3)
  bound <- traverse (\n -> max 0 . (n +) <$> elements [-1, 0, 0, 0, 1]) (take size version)
  (operator, ending) <-
    elements $
      [(op, "") | op <- ["==", "!=", ">=", "<=", ">", "<"]]
        <> [("==", ".*"), ("!=", ".*")]
        <> [("~=", "") | size > 1]
        <> [(op, suffix) | op <- [">=", "<", "!="], suffix <- ["rc1", ".post1", ".dev0"]]
  pure (operator <> dotted bound <> ending)

dotted :: [Integer] -> T.Text
dotted = T.intercalate "." . map (T.pack . show)

admits :: [Integer] -> T.Text -> Either T.Text Bool
admits version spec = versionSatisfies (pyVer version) <$> parseRequiresPython spec

propClauses :: Property
propClauses =
  checkCoverage $ \(Specifiers version clauses) ->
    let joined = T.intercalate ", " clauses
        has text = any (text `T.isInfixOf`) clauses
     in cover 20 (length clauses > 1) "several clauses"
          . cover 10 (has ".*") "prefix"
          . cover 5 (has "~=") "compatible release"
          . cover 5 (any has ["rc", "post", "dev"]) "suffix"
          $ admits version joined === (and <$> traverse (admits version) clauses)

propOpposite :: Specifiers -> Property
propOpposite (Specifiers version clauses) =
  conjoin
    [ counterexample (T.unpack bound) (admits version ("!=" <> bound) === (not <$> admits version ("==" <> bound)))
    | clause <- clauses,
      let bound = T.dropWhile (`elem` ("<>=!~" :: String)) clause
    ]

propCompatible :: Property
propCompatible =
  checkCoverage $
    forAll (choose (0, 3)) $ \minor -> forAll (choose (0, 4)) $ \patch -> forAll (chooseInt (2, 3)) $ \size ->
      forAll ((\major m p -> [major, m, p]) <$> choose (2, 4) <*> choose (0, 4) <*> choose (0, 5)) $ \version ->
        let bound = take size [3, minor, patch]
            compatible = admits version ("~=" <> dotted bound)
         in cover 10 (compatible == Right True) "admitted" $
              compatible === admits version (">=" <> dotted bound <> ",==" <> dotted (init bound) <> ".*")

testWholeVersions :: IO ()
testWholeVersions = do
  slots "a patch release is excluded" ">=3.13,!=3.13.4,<4" ["3.14", "3.13"]
  slots "the upper bound is a minor version" "<=3.13" ["3.12"]
  slots "compatible release with two components" "~=3.10" ["3.14", "3.13", "3.12"]
  slots "compatible release with three components" "~=3.13.4" ["3.13"]
  slots "above a minor version" ">3.12" ["4.0", "3.14", "3.13", "3.12"]
  slots "exactly a minor version" "==3.13" []
  slots "every patch release" "==3.13.*" ["3.13"]
  slots "every minor version" "==3.*" ["3.14", "3.13", "3.12"]
  slots "no version 3" "!=3.*" ["4.0"]
  slots "a pre-release as bound" ">=3.14.0rc1" ["4.0", "3.14"]
  where
    slots label spec expected = assertEq label (Right expected) (slotsInProbeOrder inventory <$> parseRequiresPython spec)
    inventory =
      pythonSlots
        [ ("3.12", "3.12.12_p3", ["amd64"]),
          ("3.13", "3.13.18_p1", ["amd64"]),
          ("3.14", "3.14.10_p1", ["amd64"]),
          ("4.0", "4.0.1", ["amd64"])
        ]

testRequiresReference :: IO ()
testRequiresReference = do
  rows <- referenceRows "requires-python.tsv"
  assertTrue "has rows" (length rows > 200)
  for_ rows $ \case
    [specifier, version, answer] ->
      assertEq (T.unpack (specifier <> " with " <> version)) (expected specifier version answer) $
        case (parseRequiresPython specifier, parseFinalPyVer version) of
          (Right clauses, Just ver) -> yesNo (versionSatisfies ver clauses)
          _ -> "invalid"
    row -> assertEq "three columns" 3 (length row)
  where
    yesNo satisfied = if satisfied then "true" else "false"
    final = parseFinalPyVer
    expected specifier version answer
      -- Compares the text, which no slot can answer.
      | "===" `T.isPrefixOf` specifier = "invalid"
      -- Not in PEP 440, but uv reads it, and published packages have it.
      | Just bound <- final =<< T.stripSuffix ".*" =<< T.stripPrefix ">=" specifier = yesNo (final version >= Just bound)
      | Just bound <- final =<< T.stripSuffix ".*" =<< T.stripPrefix "<" specifier = yesNo (final version < Just bound)
      | otherwise = answer

testSlotTiers :: IO ()
testSlotTiers = do
  let planFor = planUvFromCandidates slots [] [pv]
      pv = parseEbuildVersion "1.0"
      spec = ">=3.14.11"
      target tier arch p = [(ltPackagePV t, ltRuntimeReq t) | t <- rlpLanes p, ltLane t == LaneId arch tier]
  assertEq "a Pdm candidate records the slot" (Set.singleton "3.14") (pdmRecordedSync slots (Just spec))
  plan <- assertRight "plan" (planFor [UvCandidate pv "v1.0" (Just spec) (Set.singleton "3.14")])
  assertEq "tilde lane" [(Just pv, Just "3.14")] (target Tilde "amd64" plan)
  assertEq "plain lane" [(Nothing, Nothing)] (target Plain "amd64" plan)
  assertEq "arch without the testing version" [(Nothing, Nothing)] (target Tilde "arm64" plan)
  clauses <- assertRight "clauses" (parseRequiresPython spec)
  older <- assertRight "clauses" (parseRequiresPython ">=3.9")
  assertEq "packed for the testing version" (parseFinalPyVer "3.14.11") (slotPythonVersion slots clauses "3.14")
  assertEq "packed for the stable version" (parseFinalPyVer "3.14.10") (slotPythonVersion slots older "3.14")
  assertEq "packed for a slot without a stable version" (parseFinalPyVer "3.15.3") (slotPythonVersion (pythonSlots [("3.15", "3.15.3", ["~amd64"])]) older "3.15")
  assertEq "no such slot" Nothing (slotPythonVersion slots older "3.12")
  where
    slots =
      pythonSlots
        [ ("3.14", "3.14.10_p1", ["amd64", "arm64"]),
          ("3.14", "3.14.11", ["~amd64"])
        ]

testSkippedPython :: IO ()
testSkippedPython = withSystemTempDirectory "om-python-" $ \tree -> do
  let dir = tree </> "dev-lang" </> "python"
      write name = TIO.writeFile (dir </> name)
  createDirectoryIfMissing True dir
  write "python-3.13.18_p1.ebuild" "SLOT=\"3.13\"\nKEYWORDS=\"amd64\"\n"
  write "python-3.14.10.ebuild" "SLOT=\"3.14\"\nKEYWORDS=\"~amd64\"${EXTRA}\n"
  write "python-3.15.0_alpha1.ebuild" "SLOT=\"3.15\"\nKEYWORDS=( ~amd64 )\n"
  (skipped, found) <- assertRight "slots" =<< discoverPythonSlotInventory tree
  assertEq "skipped" ["dev-lang/python-3.14.10.ebuild:2: cannot read KEYWORDS: text after the closing quote"] skipped
  assertEq "the others count" (Just "3.13") (tildeCeilingSlot "amd64" found)
  -- Every package that reads the tree finds it. The run says it once.
  warnings <- newIORef []
  report <- newSkippedEbuildReport (\w -> modifyIORef' warnings (<> [w]))
  report skipped >> report skipped
  assertEq "one warning" ["skipped a Gentoo ebuild: dev-lang/python-3.14.10.ebuild:2: cannot read KEYWORDS: text after the closing quote"] =<< readIORef warnings

testSyncFilter :: IO ()
testSyncFilter = do
  only313 <-
    mustPlanOn
      richInv
      "tilde only"
      [ candSynced "2026.2.2.1" "2026.2.2.1" ">=3.11" ["3.13"],
        candSynced "2026.6.29.1" "v2026.6.29.1" ">=3.11" ["3.13"]
      ]
  assertEq
    "newer pv only"
    [parseEbuildVersion "2026.6.29.1"]
    (rlpUniquePVs only313)
  assertTrue
    "plain has no target"
    (all ((== Nothing) . ltPackagePV) (plainLanes only313))
  assertTrue "plain lanes exist" (not (null (plainLanes only313)))
  assertTrue
    "tilde slot 3.13"
    (all ((== Just "3.13") . ltRuntimeReq) (selected only313))
  eb313 <- assertRight "3.13 ebuild" (oneEbuild only313)
  assertEq "full tilde keywords" fullKeywords (T.unwords (peKeywords eb313))
  assertTrue "empty allowlist omits -*" ("-*" `notElem` peKeywords eb313)
  let labels = map glLabel (buildGapLines [] (rlpUniquePVs only313) only313)
  assertTrue
    "tilde label"
    ("(dev-lang/python:3.13 ~amd64)" `elem` labels)
  assertTrue
    "no plain label"
    ("(dev-lang/python:3.13 amd64)" `notElem` labels)
  down <-
    mustPlanOn
      richInv
      "down split"
      [ candSynced "2026.2.2.1" "2026.2.2.1" ">=3.11" ["3.14"],
        candSynced "2026.6.29.1" "v2026.6.29.1" ">=3.11" ["3.13"]
      ]
  assertEq "two pvs down" 2 (length (rlpUniquePVs down))
  assertTrue "plain lanes selected" (not (null (selectedPlain down)))
  assertTrue
    "plain keeps older slot"
    ( all
        ( \t ->
            ltPackagePV t == Just (parseEbuildVersion "2026.2.2.1")
              && ltRuntimeReq t == Just "3.14"
        )
        (selectedPlain down)
    )
  assertTrue
    "tilde takes newer lower slot"
    ( all
        ( \t ->
            ltPackagePV t == Just (parseEbuildVersion "2026.6.29.1")
              && ltRuntimeReq t == Just "3.13"
        )
        (selectedTilde down)
    )
  oldDown <- assertRight "old down" (ebuildFor down "2026.2.2.1")
  newDown <- assertRight "new down" (ebuildFor down "2026.6.29.1")
  assertEq "plain keywords" plainKeywords (T.unwords (peKeywords oldDown))
  assertEq "tilde keywords down" fullKeywords (T.unwords (peKeywords newDown))
  up <-
    mustPlanOn
      richInv
      "up split"
      [ candSynced "2026.2.2.1" "2026.2.2.1" ">=3.11" ["3.14"],
        candSynced "2026.6.29.1" "v2026.6.29.1" ">=3.11" ["3.15"]
      ]
  assertEq "two pvs up" 2 (length (rlpUniquePVs up))
  assertTrue
    "plain keeps 3.14"
    (all ((== Just "3.14") . ltRuntimeReq) (selectedPlain up))
  assertTrue
    "tilde takes 3.15"
    (all ((== Just "3.15") . ltRuntimeReq) (selectedTilde up))

testSpecifierCeiling :: IO ()
testSpecifierCeiling = do
  plan <-
    mustPlanOn
      richInv
      "below 3.14"
      [candSynced "2026.2.2.1" "2026.2.2.1" ">=3.8,<3.14" ["3.13"]]
  assertTrue "plain selected" (not (null (selectedPlain plan)))
  assertTrue
    "plain is 3.13"
    (all ((== Just "3.13") . ltRuntimeReq) (selectedPlain plan))
  assertTrue
    "tilde is 3.13"
    (all ((== Just "3.13") . ltRuntimeReq) (selected plan))
  let labels = map glLabel (buildGapLines [] (rlpUniquePVs plan) plan)
  assertTrue "plain label" ("(dev-lang/python:3.13 amd64)" `elem` labels)

testProbeOrder :: IO ()
testProbeOrder = do
  broad <- assertRight "broad" (parseRequiresPython ">=3.11")
  assertEq
    "bare then tilde"
    ["3.14", "3.13", "3.15"]
    (slotsInProbeOrder richInv broad)
  onlyNew <- assertRight "3.15" (parseRequiresPython ">=3.15")
  assertEq "tilde only order" ["3.15"] (slotsInProbeOrder richInv onlyNew)
  narrow <- assertRight "narrow" (parseRequiresPython ">=3.8,<3.14")
  assertEq "no legal slot" [] (slotsInProbeOrder fixtureInv narrow)
  stopped <-
    runProbe [("3.14", ProbeOk), ("3.13", ProbeReject), ("3.15", ProbeReject)]
  assertEq "stop at bare success" (Right (Set.singleton "3.14"), ["3.14"]) stopped
  fallen <-
    runProbe [("3.14", ProbeReject), ("3.13", ProbeOk), ("3.15", ProbeOk)]
  assertEq "next bare" (Right (Set.singleton "3.13"), ["3.14", "3.13"]) fallen
  tilde <-
    runProbe [("3.14", ProbeReject), ("3.13", ProbeReject), ("3.15", ProbeOk)]
  assertEq
    "tilde after bare"
    (Right (Set.singleton "3.15"), ["3.14", "3.13", "3.15"])
    tilde
  missing <-
    runProbe
      [ ("3.14", ProbeHardFail "python slot 3.14 is not installed"),
        ("3.13", ProbeOk)
      ]
  assertEq
    "missing stops"
    (Left "python slot 3.14 is not installed", ["3.14"])
    missing
  assertEq
    "missing interpreter message"
    (Left "python slot 3.13 is not installed")
    ( classifyPythonFind
        "3.13"
        (ExitFailure 1)
        "error: No interpreter found for Python 3.13\n"
        ""
    )
  assertEq
    "failed to find"
    (Left "python slot 3.13 is not installed")
    ( classifyPythonFind
        "3.13"
        (ExitFailure 1)
        ""
        "Failed to find Python interpreter at /usr/bin/python3.13"
    )
  assertEq
    "other find failure stays a hard failure"
    (Left "error: invalid request")
    (classifyPythonFind "3.13" (ExitFailure 2) "error: invalid request\n" "")
  assertEq
    "find success"
    (Right ())
    (classifyPythonFind "3.14" ExitSuccess "/usr/bin/python3.14\n" "")

testKeywords :: IO ()
testKeywords = do
  plan <-
    mustPlan
      "3.14 keywords"
      [cand "2026.2.2.1" "2026.2.2.1" ">=3.11"]
  eb <- assertRight "ebuild" (oneEbuild plan)
  assertEq "full tilde keywords" fullKeywords (T.unwords (peKeywords eb))
  assertTrue "empty allowlist omits -*" ("-*" `notElem` peKeywords eb)
  let labels = map glLabel (buildGapLines [] (rlpUniquePVs plan) plan)
  assertTrue
    "python slot label"
    (any ("dev-lang/python:3.14" `T.isInfixOf`) labels)
  assertTrue
    "arch tier label"
    ("(dev-lang/python:3.14 amd64)" `elem` labels)
  assertEq
    "raw tag"
    (Just "2026.2.2.1")
    (lookupUvRawTag plan (parseEbuildVersion "2026.2.2.1"))
  split <-
    mustPlan
      "split keywords"
      [ cand "2026.2.2.1" "2026.2.2.1" ">=3.11",
        cand "2026.6.29.1" "v2026.6.29.1" ">=3.15"
      ]
  old <- assertRight "old" (ebuildFor split "2026.2.2.1")
  new <- assertRight "new" (ebuildFor split "2026.6.29.1")
  assertEq "plain arches only" plainKeywords (T.unwords (peKeywords old))
  assertEq "tilde arches" fullKeywords (T.unwords (peKeywords new))
  assertEq
    "v tag"
    (Just "v2026.6.29.1")
    (lookupUvRawTag split (parseEbuildVersion "2026.6.29.1"))
  limited <-
    assertRight "allowlist" $
      planUvFromCandidates
        fixtureInv
        ["amd64"]
        [parseEbuildVersion "2026.2.2.1"]
        [cand "2026.2.2.1" "2026.2.2.1" ">=3.11"]
  lim <- assertRight "limited ebuild" (oneEbuild limited)
  assertEq "allowlist prepends -*" ["-*", "~amd64"] (peKeywords lim)

testArchiveTag :: IO ()
testArchiveTag = do
  let seed =
        T.unlines
          [ "SRC_URI=\"",
            "  https://github.com/kky42/codex-as-mcp/archive/refs/tags/0.0.0.tar.gz -> ${P}.tar.gz",
            "  https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/codex-as-mcp-${PV}/codex-as-mcp-${PV}-deps.tar.xz",
            "\""
          ]
      bare = orFail (ensureUvArchiveTag "2026.2.2.1" seed)
      prefixed = orFail (ensureUvArchiveTag "v2026.6.29.1" seed)
  assertTrue "bare tag" ("refs/tags/2026.2.2.1.tar.gz" `T.isInfixOf` bare)
  assertTrue "v tag" ("refs/tags/v2026.6.29.1.tar.gz" `T.isInfixOf` prefixed)
  assertTrue "assets stay parameterized" ("codex-as-mcp-${PV}" `T.isInfixOf` bare)
  assertTrue "prefixed assets stay parameterized" ("codex-as-mcp-${PV}" `T.isInfixOf` prefixed)
  assertTrue "does not invent v${PV}" (not ("refs/tags/v${PV}.tar.gz" `T.isInfixOf` prefixed))

-- | The old URL is in a comment above the real one.
testArchiveTagComment :: IO ()
testArchiveTagComment = do
  let body tag = "# https://github.com/kky42/codex-as-mcp/archive/refs/tags/v2026.2.2.1.tar.gz moved\nSRC_URI=\"https://github.com/kky42/codex-as-mcp/archive/refs/tags/" <> tag <> ".tar.gz -> ${P}.tar.gz\"\n"
  assertEq "only SRC_URI" (Right (body "v2026.6.29.1")) (ensureUvArchiveTag "v2026.6.29.1" (body "v2026.2.2.1"))
  assertEq "no URL to set" (Right "# archive/refs/tags/v1.tar.gz\nSRC_URI=\"https://example.org/x.tar.gz\"\n") (ensureUvArchiveTag "v2" "# archive/refs/tags/v1.tar.gz\nSRC_URI=\"https://example.org/x.tar.gz\"\n")

testSlotMentions :: IO ()
testSlotMentions =
  assertEq "only the array" (Right (body "( python3_14 python3_13t )")) (ensurePythonSlot "3.14" (body "( python3_12 python3_13t )"))
  where
    body compat =
      T.unlines
        [ "PYTHON_COMPAT=" <> compat <> " # python3_12 fails with foo",
          "src_test() {",
          "\tepytest || die \"python3_12 failed\"",
          "}"
        ]

testInterpreterMentions :: IO ()
testInterpreterMentions =
  assertEq "commands" (Right (body "3.14" "3_14")) (ensurePythonSlot "3.14" (body "3.12" "3_12"))
  where
    body slot compat =
      T.unlines
        [ "PYTHON_COMPAT=( python" <> compat <> " )",
          "# /usr/bin/python3.12 has no pip",
          "src_install() {",
          "\t/usr/bin/python" <> slot <> " -m venv x || die # not /usr/bin/python3.12",
          "\tcat > run <<-EOF || die",
          "\t\t#!/usr/bin/python" <> slot,
          "\tEOF",
          "}"
        ]

testSlotRefused :: IO ()
testSlotRefused =
  for_
    [ ("PYTHON_COMPAT=( python3_{12..14} )\n", "python3_{12..14} is not a single slot"),
      ("PYTHON_COMPAT=( python3_12 pypy3 )\n", "pypy3 is not a single slot"),
      ("PYTHON_COMPAT=( python3_13t )\n", "the ebuild has no array that names a slot"),
      ("# PYTHON_COMPAT=( python3_12 )\nEAPI=8\n", "the ebuild has no array that names a slot"),
      ("PYTHON_COMPAT=\"python3_12\"\n", "the ebuild has no array that names a slot")
    ]
    $ \(text, reason) -> assertEq (T.unpack text) (Left ("cannot set PYTHON_COMPAT: " <> reason)) (ensurePythonSlot "3.14" text)

donor :: T.Text
donor =
  T.unlines
    [ "EAPI=8",
      "PYTHON_COMPAT=( python3_13 python3_13t )",
      "IUSE=\"external-codex test\"",
      "RESTRICT=\"!test? ( test )\"",
      "RDEPEND=\"dev-lang/python:3.13\"",
      "src_test() {",
      "  if [[ -f tests/test_server.py ]]; then",
      "    epytest tests/test_server.py",
      "  fi",
      "}",
      "src_install() {",
      "  uv venv --python /usr/bin/python3.13 \"${venv}\"",
      "  dobin codex-as-mcp",
      "}"
    ]

testDonorSlot :: IO ()
testDonorSlot = do
  let slot314 = orFail (ensurePythonSlot "3.14" donor)
      slot315 = orFail (ensurePythonSlot "3.15" slot314)
  assertDonorPieces slot314 "3.14" "python3_14"
  assertDonorPieces slot315 "3.15" "python3_15"
  assertTrue "3.14 token replaced" (not ("python3_14" `T.isInfixOf` slot315))
  assertTrue "3.13 path replaced" (not ("/usr/bin/python3.13" `T.isInfixOf` slot314))
  assertTrue "3.14 path replaced" (not ("/usr/bin/python3.14" `T.isInfixOf` slot315))
  assertTrue "free-threaded token stays" ("python3_13t" `T.isInfixOf` slot315)
  where
    assertDonorPieces body slot token = do
      assertTrue (T.unpack slot <> " atom") (("dev-lang/python:" <> slot) `T.isInfixOf` body)
      assertTrue (T.unpack token <> " compat") (token `T.isInfixOf` body)
      assertTrue "external-codex" ("external-codex" `T.isInfixOf` body)
      assertTrue "test flag" ("IUSE=\"external-codex test\"" `T.isInfixOf` body)
      assertTrue "pytest body" ("tests/test_server.py" `T.isInfixOf` body)
      assertTrue "wrapper install" ("src_install()" `T.isInfixOf` body)
      assertTrue "dobin" ("dobin codex-as-mcp" `T.isInfixOf` body)
      assertTrue
        "venv interpreter"
        (("/usr/bin/python" <> slot) `T.isInfixOf` body)

cand :: T.Text -> T.Text -> T.Text -> UvCandidate
cand pv tag req =
  candSynced pv tag req ["3.11", "3.12", "3.13", "3.14", "3.15"]

candSynced :: T.Text -> T.Text -> T.Text -> [T.Text] -> UvCandidate
candSynced pv tag req slots =
  UvCandidate
    { ucPV = parseEbuildVersion pv,
      ucTag = tag,
      ucRequires = Just req,
      ucSynced = Set.fromList slots
    }

mustPlan :: String -> [UvCandidate] -> IO RuntimeLanePlan
mustPlan = mustPlanOn fixtureInv

mustPlanOn :: PythonSlotInventory -> String -> [UvCandidate] -> IO RuntimeLanePlan
mustPlanOn inv label cands =
  assertRight label $
    planUvFromCandidates
      inv
      []
      (map ucPV cands)
      cands

runProbe ::
  [(T.Text, ProbeStep)] ->
  IO (Either T.Text (Set.Set T.Text), [T.Text])
runProbe script = do
  asked <- newIORef []
  let step slot = do
        modifyIORef' asked (slot :)
        pure (fromMaybe ProbeReject (lookup slot script))
  result <- probeOrdered step (map fst script)
  seen <- reverse <$> readIORef asked
  pure (result, seen)

selected :: RuntimeLanePlan -> [LaneTarget]
selected plan = [t | t <- rlpLanes plan, isJust (ltPackagePV t)]

plainLanes :: RuntimeLanePlan -> [LaneTarget]
plainLanes plan = [t | t <- rlpLanes plan, liTier (ltLane t) == Plain]

selectedPlain :: RuntimeLanePlan -> [LaneTarget]
selectedPlain plan = [t | t <- plainLanes plan, isJust (ltPackagePV t)]

selectedTilde :: RuntimeLanePlan -> [LaneTarget]
selectedTilde plan =
  [t | t <- rlpLanes plan, liTier (ltLane t) == Tilde, isJust (ltPackagePV t)]

oneEbuild :: RuntimeLanePlan -> Either String PlannedEbuild
oneEbuild plan =
  case rlpEbuilds plan of
    [eb] -> Right eb
    other -> Left ("expected one ebuild, got " <> show (length other))

ebuildFor :: RuntimeLanePlan -> T.Text -> Either String PlannedEbuild
ebuildFor plan pv =
  case [eb | eb <- rlpEbuilds plan, samePV (pePV eb) (parseEbuildVersion pv)] of
    [eb] -> Right eb
    other -> Left ("expected one ebuild for " <> T.unpack pv <> ", got " <> show (length other))
