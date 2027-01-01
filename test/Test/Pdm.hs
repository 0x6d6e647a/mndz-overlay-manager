{-# LANGUAGE OverloadedStrings #-}

-- | PDM lock parsing, slot planning, pack plan, and ebuild rewrites.
module Test.Pdm (tests) where

import Data.Foldable (for_)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Set qualified as Set
import Data.Text qualified as T
import Overlay.Version (parseEbuildVersion, samePV)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.FakeTools (fixture)
import Test.Support (pythonSlots)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Test.Tasty.QuickCheck
  ( Property,
    checkCoverage,
    conjoin,
    cover,
    elements,
    forAll,
    listOf1,
    resize,
    testProperty,
    (===),
  )
import Update.EbuildEdit (ensurePythonSlot, ensureUvArchiveTag)
import Update.Pdm.Lock
  ( PdmFile (..),
    PdmLock (..),
    PdmPackage (..),
    parsePdmLock,
    pdmLockRequiresPython,
  )
import Update.Pdm.Pack
  ( BackendOffer (..),
    PackedFile (..),
    chooseLockedFile,
    finalizePack,
    parsePdmDryRun,
    pdmArgsAvoidFetch,
    pdmDryRunArgs,
    pdmUseArgs,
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
import Update.Uv.Lock (parsePyprojectRequiresPython)
import Update.Uv.Python
  ( PyVer,
    PythonSlotInventory,
    UvCandidate (..),
    pdmRecordedSync,
    planUvFromCandidates,
    pyVer,
  )

tests :: TestTree
tests =
  testGroup
    "Pdm"
    [ testCase "lock entry without a url" testLockEntry,
      testCase "unreadable lock" testUnreadableLock,
      testCase "requires-python sources" testRequiresSources,
      testCase "recorded slot ignores a missing interpreter" testRecordedSlot,
      testCase "excluded stable slot stays a plain lane" testExcludedCeiling,
      testCase "tilde-only slot has no plain label" testTildeOnlyLabel,
      testCase "shared slot collapses to the newer pv" testCollapse,
      testCase "plain and tilde disagreement keeps both pvs" testDisagreement,
      testCase "3.12 keywords and tilde label" testSlot312Keywords,
      testCase "archive tag and slot rewrite" testRewrite,
      testCase "a source URL and an interpreter in a comment stay" testRewriteComments,
      testCase "slot rewrite keeps BROOT and EPREFIX" testRewritePrefixed,
      testCase "dry-run is the closure authority" testDryRunArgs,
      testCase "dry-run with updates and removals" testDryRunSections,
      testCase "dry-run with colours, markup and links" testStyledReport,
      testCase "pack plan" testPackPlan,
      testCase "a dotted backend name finds the lock entry" testBackendName,
      testCase "order of backend releases" testBackendOrder,
      testGroup "Properties" [testProperty "styling does not change the report" propStyledReport]
    ]

cmakeLock :: IO PdmLock
cmakeLock = assertRight "lock" . parsePdmLock =<< fixture "pdm/cmake-language-server.pdm.lock"

testLockEntry :: IO ()
testLockEntry = do
  lock <- cmakeLock
  let entries name = [p | p <- plPackages lock, ppName p == name]
  assertEq
    "attrs"
    [ PdmPackage
        { ppName = "attrs",
          ppVersion = "23.2.0",
          ppRequiresPython = Just ">=3.7",
          ppExtras = [],
          ppGroups = [],
          ppFiles =
            [ PdmFile "attrs-23.2.0-py3-none-any.whl" "sha256:99b87a485a5820b23b879f04c2305b44b951b502fd64be915879d77a7e8fc6f1" Nothing,
              PdmFile "attrs-23.2.0.tar.gz" "sha256:935dc3b529c262f6cf76e50877d35a4bd3c1de194fd41f47a2b7ae8f19971f30" Nothing
            ]
        }
    ]
    (entries "attrs")
  assertEq "one entry with an extra" [[], ["toml"]] (map ppExtras (entries "coverage"))
  assertEq
    "a pure wheel, or the sdist when every wheel is for one platform"
    [Right "attrs-23.2.0-py3-none-any.whl", Right "coverage-7.4.4.tar.gz", Right "coverage-7.4.4.tar.gz", Right "six-1.16.0-py2.py3-none-any.whl"]
    (map (fmap pfFile . chooseLockedFile) (concatMap entries ["attrs", "coverage", "six"]))
  grouped <- assertRight "lock" . parsePdmLock =<< fixture "pdm/windows-marker.pdm.lock"
  assertEq "groups" (replicate 4 ["default"]) (map ppGroups (plPackages grouped))

-- | Broken documents, which no tool writes.
testUnreadableLock :: IO ()
testUnreadableLock = do
  rejected "this is not [ a lock" "unreadable pdm.lock"
  rejected "package = 3" "unreadable pdm.lock"
  rejected "package = [3]" "unreadable pdm.lock"
  rejected "[[package]]\nversion = \"1\"" "unreadable pdm.lock: missing package name"
  rejected "[[package]]\nname = \"a\"" "unreadable pdm.lock: missing package version"
  rejected (entry <> "files = 3") "unreadable pdm.lock"
  rejected (entry <> "files = [3]") "unreadable pdm.lock"
  rejected (entry <> "files = [{hash = \"sha256:0\"}]") "unreadable pdm.lock: missing distribution filename"
  rejected (entry <> "files = [{file = \"a-1.tar.gz\"}]") "unreadable pdm.lock: missing distribution hash"
  rejected (entry <> "extras = 3") "unreadable pdm.lock"
  rejected (entry <> "groups = [3]") "unreadable pdm.lock"
  where
    entry = "[[package]]\nname = \"a\"\nversion = \"1\"\n"
    rejected doc expected =
      assertEq (T.unpack doc) (Left expected) (parsePdmLock doc)

testRequiresSources :: IO ()
testRequiresSources = do
  withMeta <- assertRight "meta" (parsePdmLock metaLock)
  assertEq "lock specifier" (Just ">=3.8,<3.14") (pdmLockRequiresPython withMeta)
  omitted <- cmakeLock
  assertEq "lock omits specifier" Nothing (pdmLockRequiresPython omitted)
  py <- assertRight "pyproject" (parsePyprojectRequiresPython pyproject)
  assertEq "pyproject specifier" (Just ">=3.8.0,<3.13") py
  assertEq "unrecognized records nothing" Set.empty (pdmRecordedSync pdmInv (Just "python3"))
  assertEq "missing records nothing" Set.empty (pdmRecordedSync pdmInv Nothing)

testRecordedSlot :: IO ()
testRecordedSlot = do
  let narrow = ">=3.8,<3.13"
      wide = ">=3.8,<3.14"
  assertEq "3.12 without a binary" (Set.singleton "3.12") (pdmRecordedSync pdmInv (Just narrow))
  assertEq "3.13 head" (Set.singleton "3.13") (pdmRecordedSync pdmInv (Just wide))
  old <- mustPlan [cand "0.1.10" "v0.1.10" narrow]
  assertTrue "plain lanes selected" (not (null (selectedPlain old)))
  assertTrue "plain records 3.12" (all ((== Just "3.12") . ltRuntimeReq) (selectedPlain old))
  assertTrue "tilde records 3.12" (all ((== Just "3.12") . ltRuntimeReq) (selected old))
  new <- mustPlan [cand "0.1.11" "v0.1.11" wide]
  assertTrue
    "plain lane is 3.13"
    (all ((== Just "3.13") . ltRuntimeReq) (selectedPlain new))
  excluded <-
    assertLeft "excluded" $
      planOf [cand "0.1.10" "v0.1.10" ">=3.20"]
  assertEq "not selected" PlanZeroPlannedPVs excluded

testCollapse :: IO ()
testCollapse = do
  plan <-
    mustPlan
      [ cand "0.1.10" "v0.1.10" ">=3.8,<3.13",
        cand "0.1.11" "v0.1.11" ">=3.8,<3.14"
      ]
  assertEq "newer pv" [parseEbuildVersion "0.1.11"] (rlpUniquePVs plan)
  assertTrue "plain is 3.13" (all ((== Just "3.13") . ltRuntimeReq) (selectedPlain plan))
  assertTrue "tilde is 3.13" (all ((== Just "3.13") . ltRuntimeReq) (selectedTilde plan))
  assertEq
    "raw tag"
    (Just "v0.1.11")
    (lookupUvRawTag plan (parseEbuildVersion "0.1.11"))

testDisagreement :: IO ()
testDisagreement = do
  plan <-
    mustPlan
      [ cand "0.1.10" "v0.1.10" ">=3.8,<3.14",
        cand "0.1.11" "v0.1.11" ">=3.14"
      ]
  assertEq "two pvs" 2 (length (rlpEbuilds plan))
  mapM_ (assertTildeOnly plan) ["0.1.10", "0.1.11"]

testSlot312Keywords :: IO ()
testSlot312Keywords = do
  plan <- mustPlan [cand "0.1.10" "v0.1.10" ">=3.8,<3.13"]
  eb <- case rlpEbuilds plan of
    [one] -> pure one
    other -> fail ("ebuild count " <> show (length other))
  assertTrue "~amd64" ("~amd64" `elem` peKeywords eb)
  assertTrue "~arm64" ("~arm64" `elem` peKeywords eb)
  assertTrue "no bare amd64" ("amd64" `notElem` peKeywords eb)
  assertTrue "no mask" ("-*" `notElem` peKeywords eb)
  let labels = map glLabel (buildGapLines [] (rlpUniquePVs plan) plan)
  assertTrue
    "plain label"
    ("(dev-lang/python:3.12 amd64)" `elem` labels)
  assertTrue
    "tilde label"
    (any (\l -> "dev-lang/python:3.12" `T.isInfixOf` l && "~amd64" `T.isInfixOf` l) labels)

testExcludedCeiling :: IO ()
testExcludedCeiling = do
  let inv =
        pythonSlots
          [ ("3.12", "3.12.12_p3", ["amd64", "arm64"]),
            ("3.13", "3.13.18_p1", ["amd64", "arm64"]),
            ("3.14", "3.14.10", ["amd64", "arm64"]),
            ("3.15", "3.15.3", ["~amd64", "~arm64"])
          ]
      req = ">=3.8,<3.14"
      one =
        UvCandidate
          { ucPV = parseEbuildVersion "0.1.11",
            ucTag = "v0.1.11",
            ucRequires = Just req,
            ucSynced = pdmRecordedSync inv (Just req)
          }
  assertEq "records 3.13" (Set.singleton "3.13") (ucSynced one)
  got <-
    assertRight "plan" $
      planUvFromCandidates inv [] [ucPV one] [one]
  assertTrue "plain selected" (not (null (selectedPlain got)))
  assertTrue "plain is 3.13" (all ((== Just "3.13") . ltRuntimeReq) (selectedPlain got))
  assertTrue "tilde is 3.13" (all ((== Just "3.13") . ltRuntimeReq) (selectedTilde got))

testTildeOnlyLabel :: IO ()
testTildeOnlyLabel = do
  plan <- mustPlan [cand "0.1.12" "v0.1.12" ">=3.15"]
  assertTrue "no plain target" (all ((== Nothing) . ltPackagePV) (plainLanes plan))
  let labels = map glLabel (buildGapLines [] (rlpUniquePVs plan) plan)
  assertTrue
    "tilde label"
    (any (\l -> "dev-lang/python:3.15" `T.isInfixOf` l && "~amd64" `T.isInfixOf` l) labels)
  assertTrue
    "no plain line"
    (all (\l -> not ("3.15 amd64)" `T.isInfixOf` l)) labels)

-- | The old URL and interpreter are in comments too.
testRewriteComments :: IO ()
testRewriteComments = do
  let body tag slot =
        T.unlines
          [ "# https://github.com/regen100/cmake-language-server/archive/refs/tags/v0.1.10.tar.gz has no lock",
            "PYTHON_COMPAT=( python" <> T.replace "." "_" slot <> " )",
            "SRC_URI=\"https://github.com/regen100/cmake-language-server/archive/refs/tags/" <> tag <> ".tar.gz -> ${P}.tar.gz\"",
            "src_install() {",
            "\t# /usr/bin/python3.13 has no pip",
            "\t/usr/bin/python" <> slot <> " -m venv \"${venv}\" || die",
            "}"
          ]
  assertEq "commands and SRC_URI" (Right (body "v0.1.11" "3.14")) (ensureUvArchiveTag "v0.1.11" (body "v0.1.10" "3.13") >>= ensurePythonSlot "3.14")

testRewrite :: IO ()
testRewrite = do
  body <- assertRight "raw tag set" (ensureUvArchiveTag "v0.1.10" seedUri)
  assertTrue "raw tag" ("refs/tags/v0.1.10.tar.gz" `T.isInfixOf` body)
  assertTrue "parameterized assets" ("cmake-language-server-${PV}" `T.isInfixOf` body)
  rewritten <- assertRight "rewritten" (ensurePythonSlot "3.13" donor)
  assertTrue "format flag" ("IUSE=\"+format\"" `T.isInfixOf` rewritten)
  assertTrue "format install" ("cmakelang==0.6.13" `T.isInfixOf` rewritten)
  assertTrue "six pin" ("six==1.16.0" `T.isInfixOf` rewritten)
  assertTrue "cmake-format" ("/usr/bin/cmake-format" `T.isInfixOf` rewritten)
  assertTrue "parse variables" ("test_parse_variables" `T.isInfixOf` rewritten)
  assertTrue "parse modules" ("test_parse_modules" `T.isInfixOf` rewritten)
  assertTrue "find_package" ("find_package(" `T.isInfixOf` rewritten)
  assertTrue "boost" ("Boost" `T.isInfixOf` rewritten)
  assertTrue "slot atom" ("dev-lang/python:3.13" `T.isInfixOf` rewritten)
  assertTrue "compat" ("python3_13" `T.isInfixOf` rewritten)
  assertTrue "interpreter" ("/usr/bin/python3.13" `T.isInfixOf` rewritten)
  assertTrue "old interpreter gone" (not ("/usr/bin/python3.12" `T.isInfixOf` rewritten))

-- | A prefix-aware ebuild names its interpreters under two roots.
testRewritePrefixed :: IO ()
testRewritePrefixed =
  assertEq "both interpreters move to the new slot" (Right (body "3.14")) (ensurePythonSlot "3.14" (body "3.13"))
  where
    body slot =
      T.unlines
        [ "PYTHON_COMPAT=( python" <> T.replace "." "_" slot <> " )",
          "\t\"${BROOT}/usr/bin/python" <> slot <> "\" -c 'import sys' || die",
          "\t\"${EPREFIX}/usr/bin/python" <> slot <> "\" -m venv \"${venv}\" || die"
        ]

testDryRunArgs :: IO ()
testDryRunArgs = do
  assertEq "use" ["use", "-f", "/usr/bin/python3.12"] (pdmUseArgs "3.12")
  assertEq "dry-run" ["sync", "-G", "dev", "--dry-run"] pdmDryRunArgs
  assertTrue "use does not fetch" (pdmArgsAvoidFetch (pdmUseArgs "3.12"))
  assertTrue "dry-run does not fetch" (pdmArgsAvoidFetch pdmDryRunArgs)
  names <- assertRight "summary" . parsePdmDryRun =<< fixture "pdm/cmake-language-server.dry-run"
  assertEq "dev set" devPins names
  synced <- parsePdmDryRun <$> fixture "pdm/nothing-to-do.dry-run"
  assertEq "dev set missing" (Left "pdm sync -G dev did not list the dev set") synced

testDryRunSections :: IO ()
testDryRunSections =
  assertEq
    "an update keeps the new version, and a removal is ignored"
    (Right [("added", "1.0"), ("changed", "0.2")])
    ( parsePdmDryRun $
        T.unlines
          [ "Packages to add:",
            "  - added[extra] 1.0",
            "Packages to update:",
            "  - changed 0.1 -> 0.2",
            "Packages to remove:",
            "  - stale 1.0"
          ]
    )

testStyledReport :: IO ()
testStyledReport = do
  let expected = Right [("requests", "2.32.4"), ("uvicorn", "0.30.0"), ("changed", "0.2")]
      report add update name version =
        T.unlines
          [ add,
            "  - " <> name "requests" <> " " <> version "2.32.4",
            "  - " <> name "uvicorn[standard]" <> " " <> version "0.30.0",
            update,
            "  - " <> name "changed" <> " " <> version "0.1" <> " -> " <> version "0.2"
          ]
      colour code text = "\ESC[" <> code <> "m" <> text <> "\ESC[0m"
      markup tag text = "[" <> tag <> "]" <> text <> "[/]"
  assertEq "plain" expected (parsePdmDryRun (report "Packages to add:" "Packages to update:" id id))
  assertEq
    "colours"
    expected
    (parsePdmDryRun (report (colour "1" "Packages to add" <> ":") (colour "1" "Packages to update" <> ":") (colour "1;32") (colour "33")))
  assertEq
    "markup"
    expected
    (parsePdmDryRun (report (markup "bold" "Packages to add" <> ":") (markup "bold" "Packages to update" <> ":") (markup "req") (markup "warning")))
  assertEq
    "a link"
    (Right [("requests", "2.32.4")])
    (parsePdmDryRun "Packages to add:\n  - \ESC]8;id=1;https://example.org\ESC\\requests\ESC]8;;\a \ESC(B2.32.4\n")

-- | The lines of a report, styled and plain, and its entries.
propStyledReport :: Property
propStyledReport =
  checkCoverage . forAll (resize 4 (listOf1 entry)) $ \entries ->
    let styledReport = report (\(_, styled, _) -> styled)
        report part = "Packages to add:\n" <> T.concat (map part entries)
        expected = Right [found | (_, _, found) <- entries]
     in cover 20 ("\ESC" `T.isInfixOf` styledReport) "colours"
          . cover 20 ("[/" `T.isInfixOf` styledReport) "markup"
          . cover 20 ("[standard]" `T.isInfixOf` styledReport) "extras"
          $ conjoin
            [ parsePdmDryRun (report (\(plain, _, _) -> plain)) === expected,
              parsePdmDryRun styledReport === expected
            ]
  where
    entry = do
      name <- elements ["requests", "ruamel.yaml", "a_b", "info"]
      extras <- elements ["", "", "[standard]", "[info]", "[a,b]"]
      version <- elements ["1.0", "2024.1.dev3", "1!2.0+cu12"]
      let parts = ["  - ", name <> extras, " ", version]
      styled <- traverse style parts
      pure (T.concat parts <> "\n", T.concat styled <> "\n", (name, version))
    style text = do
      code <- elements ["1", "1;32", "38;5;208", "0", ""]
      tag <- elements ["req", "warning", "bold", "success"]
      end <- elements ["/", "/" <> tag]
      elements
        [ text,
          "\ESC[" <> code <> "m" <> text <> "\ESC[0m",
          "[" <> tag <> "]" <> text <> "[" <> end <> "]"
        ]

testPackPlan :: IO ()
testPackPlan = do
  lock <- cmakeLock
  names <- assertRight "summary" . parsePdmDryRun =<< fixture "pdm/cmake-language-server.dry-run"
  files <-
    assertRight "pack" $
      finalizePack
        lock
        "cmake-language-server"
        (("cmake-language-server", "0.1.11") : names)
        python313
        ( Map.fromList
            [ ("coverage", ["setuptools"]),
              ("setuptools", ["wheel"])
            ]
        )
        ["pdm-backend"]
        ( Map.fromList
            [ ("pdm-backend", [backend "pdm_backend" "2.4.3" ">=3.7"]),
              ("setuptools", [backend "setuptools" "69.0.0" ">=3.8", backend "setuptools" "71.0.0" ">=3.14", backend "setuptools" "70.1.0" ">=3.8"]),
              ("wheel", [backend "wheel" "0.43.0" ">=3.8"])
            ]
        )
  assertEq
    "the dev set, then one file for each backend. A wheel adds no backend"
    [ "dists/attrs-23.2.0-py3-none-any.whl",
      "dists/cattrs-23.2.3-py3-none-any.whl",
      "dists/cmakelang-0.6.13-py3-none-any.whl",
      "dists/coverage-7.4.4.tar.gz",
      "dists/iniconfig-2.0.0-py3-none-any.whl",
      "dists/lsprotocol-2023.0.1-py3-none-any.whl",
      "dists/packaging-24.0-py3-none-any.whl",
      "dists/pluggy-1.4.0-py3-none-any.whl",
      "dists/pygls-1.3.1-py3-none-any.whl",
      "dists/pytest-8.1.1-py3-none-any.whl",
      "dists/pytest_cov-5.0.0-py3-none-any.whl",
      "dists/pytest_datadir-1.5.0-py3-none-any.whl",
      "dists/six-1.16.0-py2.py3-none-any.whl",
      "dists/setuptools-70.1.0-py3-none-any.whl",
      "dists/pdm_backend-2.4.3-py3-none-any.whl"
    ]
    (map pkPath files)

testBackendName :: IO ()
testBackendName = do
  lock <- assertRight "lock" . parsePdmLock =<< fixture "pdm/windows-marker.pdm.lock"
  for_ ["dotty.name", "Dotty_Name>=1", "dotty-_name[x]"] $ \requirement ->
    assertEq
      (T.unpack requirement)
      (Right ["dotty.name-1.1.0-py3-none-any.whl"])
      (map pkFile <$> finalizePack lock "demo" [] python313 Map.empty [requirement] Map.empty)

testBackendOrder :: IO ()
testBackendOrder = do
  picks "numbers" ["1.9", "1.10", "1.2.3"] "1.10"
  picks "post releases" ["1.0.post2", "1.0.post10", "1.0"] "1.0.post10"
  picks "a post release belongs to its version" ["1.0.post3", "1.1"] "1.1"
  picks "a missing part is zero" ["2", "2.0.1"] "2.0.1"
  picks "only final releases" ["1.0", "2.0a1", "2.0rc1", "2.0.dev1", "2.0.post1.dev2", "2.0+local"] "1.0"
  assertEq
    "only pre-releases"
    (Left "build backend tool has no final release with a pure wheel for python 3.13.18")
    (choose ["2.0a1", "2.0rc1"])
  where
    picks label versions expected =
      assertEq label (Right ["tool-" <> expected <> "-py3-none-any.whl"]) (choose versions)
    choose versions =
      map pkFile
        <$> finalizePack (PdmLock Nothing []) "demo" [] python313 Map.empty ["tool"] (Map.singleton "tool" [backend "tool" version ">=3.8" | version <- versions])

python313 :: PyVer
python313 = pyVer [3, 13, 18]

-- | A release with one pure wheel.
backend :: T.Text -> T.Text -> T.Text -> BackendOffer
backend file version requires =
  BackendOffer version (Just requires) [PdmFile (file <> "-" <> version <> "-py3-none-any.whl") "sha256:b" Nothing]

metaLock :: T.Text
metaLock =
  T.unlines
    [ "[metadata]",
      "requires_python = \">=3.8,<3.14\"",
      "",
      "[[package]]",
      "name = \"attrs\"",
      "version = \"23.2.0\"",
      "files = [",
      "    {file = \"attrs-23.2.0-py3-none-any.whl\", hash = \"sha256:abc\"},",
      "]"
    ]

pyproject :: T.Text
pyproject =
  T.unlines
    [ "[project]",
      "name = \"cmake-language-server\"",
      "requires-python = \">=3.8.0,<3.13\"",
      "",
      "[build-system]",
      "requires = [\"pdm-backend\"]",
      "build-backend = \"pdm.backend\""
    ]

devPins :: [(T.Text, T.Text)]
devPins =
  [ ("attrs", "23.2.0"),
    ("cattrs", "23.2.3"),
    ("cmakelang", "0.6.13"),
    ("coverage", "7.4.4"),
    ("iniconfig", "2.0.0"),
    ("lsprotocol", "2023.0.1"),
    ("packaging", "24.0"),
    ("pluggy", "1.4.0"),
    ("pygls", "1.3.1"),
    ("pytest", "8.1.1"),
    ("pytest-cov", "5.0.0"),
    ("pytest-datadir", "1.5.0"),
    ("six", "1.16.0")
  ]

seedUri :: T.Text
seedUri =
  T.unlines
    [ "SRC_URI=\"",
      "  https://github.com/regen100/cmake-language-server/archive/refs/tags/v0.0.0.tar.gz -> ${P}.tar.gz",
      "  https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/cmake-language-server-${PV}/cmake-language-server-${PV}-deps.tar.xz",
      "\""
    ]

donor :: T.Text
donor =
  T.unlines
    [ "EAPI=8",
      "PYTHON_COMPAT=( python3_12 )",
      "IUSE=\"+format\"",
      "RDEPEND=\"dev-lang/python:3.12\"",
      "src_test() {",
      "  epytest tests -k 'not test_parse_variables and not test_parse_modules and not find_package( and not Boost'",
      "}",
      "src_install() {",
      "  \"${VIRTUAL_ENV}/bin/pip\" install --no-index 'cmakelang==0.6.13' 'six==1.16.0'",
      "  dosym ../lib/cmake-language-server/bin/cmake-format /usr/bin/cmake-format",
      "  pdm use -f /usr/bin/python3.12",
      "}"
    ]

pdmInv :: PythonSlotInventory
pdmInv =
  pythonSlots
    [ ("3.12", "3.12.12_p3", ["amd64", "arm64"]),
      ("3.12", "3.12.12_p3", ["~amd64", "~arm64"]),
      ("3.13", "3.13.18_p1", ["amd64", "arm64"]),
      ("3.13", "3.13.18_p1", ["~amd64", "~arm64"]),
      ("3.14", "3.14.10", ["~amd64", "~arm64"]),
      ("3.15", "3.15.3", ["~amd64", "~arm64"])
    ]

cand :: T.Text -> T.Text -> T.Text -> UvCandidate
cand pv tag req =
  UvCandidate
    { ucPV = parseEbuildVersion pv,
      ucTag = tag,
      ucRequires = Just req,
      ucSynced = pdmRecordedSync pdmInv (Just req)
    }

planOf :: [UvCandidate] -> Either PlanError RuntimeLanePlan
planOf cands =
  planUvFromCandidates pdmInv [] (map ucPV cands) cands

mustPlan :: [UvCandidate] -> IO RuntimeLanePlan
mustPlan cands = assertRight "plan" (planOf cands)

plainLanes :: RuntimeLanePlan -> [LaneTarget]
plainLanes plan = [t | t <- rlpLanes plan, liTier (ltLane t) == Plain]

selected :: RuntimeLanePlan -> [LaneTarget]
selected plan = [t | t <- rlpLanes plan, isJust (ltPackagePV t)]

selectedPlain :: RuntimeLanePlan -> [LaneTarget]
selectedPlain plan = [t | t <- plainLanes plan, isJust (ltPackagePV t)]

selectedTilde :: RuntimeLanePlan -> [LaneTarget]
selectedTilde plan =
  [t | t <- rlpLanes plan, liTier (ltLane t) == Tilde, isJust (ltPackagePV t)]

assertTildeOnly :: RuntimeLanePlan -> T.Text -> IO ()
assertTildeOnly plan pv = do
  eb <- case [e | e <- rlpEbuilds plan, samePV (pePV e) (parseEbuildVersion pv)] of
    [e] -> pure e
    other -> fail (T.unpack pv <> " count " <> show (length other))
  assertTrue (T.unpack pv <> " tilde") (all ("~" `T.isPrefixOf`) (peKeywords eb))
  assertTrue (T.unpack pv <> " no mask") ("-*" `notElem` peKeywords eb)
  assertTrue (T.unpack pv <> " no bare") (all (T.isPrefixOf "~") (peKeywords eb))
