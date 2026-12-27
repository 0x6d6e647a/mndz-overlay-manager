{-# LANGUAGE OverloadedStrings #-}

-- | Unit coverage for smoke runtime floor readers, run planning, and the
-- local-tree ceiling loader.
module Test.SmokePlan (tests) where

import Control.Monad (forM_)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Overlay.Types (Ebuild (..))
import Overlay.Version (EbuildVersion, comparePV, parseEbuildVersion)
import Smoke.Ceilings (loadHostCeilings)
import Smoke.Floors
  ( bunFloor,
    cargoFloor,
    ecosystemFloor,
    goFloor,
    nodejsFloor,
    pythonSlot,
    sbclFloor,
  )
import Smoke.Plan
  ( HostCeilings (..),
    LaneRuntime (..),
    PackageInput (..),
    PlannedItem (..),
    RunLanguages (..),
    RuntimeCap (..),
    SmokeRun (..),
    expandTypes,
    hasLanguageFlags,
    itemAtom,
    laneRuntimeFor,
    planPvRuns,
    planSmokeRuns,
    readPackageInput,
    smokeTechnique,
  )
import Smoke.Type (SmokeType (..))
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Runtime.Ceilings qualified as C
import Update.Types
  ( CargoSource (..),
    EcosystemSpec (..),
    UpdateTechnique (..),
    mkPackageKey,
  )

tests :: TestTree
tests =
  testGroup
    "SmokePlan"
    [ testCase "revision ordering and union" testRevisions,
      testCase "Bun pin operators and floors" testPins,
      testCase "account packages get one laneless run without a policy" testAccountPackageRun,
      testGroup
        "floors"
        [ testCase "beads Go floor" $
            assertEq "beads" (Right (Just (v "1.26.5"))) (goFloor beadsText),
          testCase "gastown Go floor" $
            assertEq "gastown" (Right (Just (v "1.25.8"))) (goFloor gastownText),
          testCase "node-gyp Node.js floor" $
            assertEq "node-gyp" (Right (Just (v "22.22.2"))) (nodejsFloor nodeGypText),
          testCase "claude-agent-acp bare-major Node.js floor" $
            assertEq "claude-agent-acp" (Right (Just (v "22"))) (nodejsFloor claudeAgentAcpText),
          testCase "autolith SBCL floor" $
            assertEq "autolith" (Right (Just (v "2.6.6"))) (sbclFloor autolithText),
          testCase "mise RUST_MIN_VER floor" $
            assertEq "mise" (Right (Just (v "1.95.0"))) (cargoFloor miseText),
          testCase "opencode compile pin is its exact version" $
            assertEq "opencode" (Right (Just (v "1.4.4"))) (bunFloor opencodeText),
          testCase "ralph-tui Bun floor" $
            assertEq "ralph-tui" (Right (Just (v "1.3.6"))) (bunFloor ralphTuiText),
          testCase "codex-as-mcp Python slot" $
            assertEq "codex-as-mcp" (Right (Just "3.13")) (pythonSlot codexAsMcpText),
          testCase "Python slot of an array on several lines" $ do
            assertEq "slot" (Right (Just "3.13")) (pythonSlot "PYTHON_COMPAT=(\n\tpython3_13t # not python3_12\n\tpython3_13\n)\n")
            assertEq "only in a comment" (Right Nothing) (pythonSlot "# PYTHON_COMPAT=( python3_13 )\n"),
          testCase "ebuild without a floor" $ do
            assertEq "go" (Right Nothing) (goFloor denoBinText)
            assertEq "cargo" (Right Nothing) (cargoFloor denoBinText)
            assertEq "slot" (Right Nothing) (pythonSlot denoBinText),
          testCase "upper bounds and comments are not floors" $
            assertEq
              "go"
              (Right (Just (v "1.24")))
              (goFloor "# >=dev-lang/go-1.30\nBDEPEND=\"<dev-lang/go-1.29 >=dev-lang/go-1.24:= <=dev-lang/go-1.28\"\n"),
          testCase "go-bootstrap is not a Go floor" $
            assertEq "go" (Right Nothing) (goFloor "BDEPEND=\">=dev-lang/go-bootstrap-1.24\"\n"),
          testCase "Uv and Pdm have no lane floor" $
            assertEq "uv" (Right Nothing) (ecosystemFloor (Uv Nothing) codexAsMcpText)
        ],
      testGroup
        "plan"
        [ testCase "ebuild not keyworded for the host is skipped" testKeywordSkip,
          testCase "binary package gets one unlabeled run" testBinaryOneRun,
          testCase "Uv package gets one run with its slot" testUvOneRun,
          testCase "an array that is never closed fails its version" testUnclosedArray,
          testCase "newest version serves both lanes" testNewestServesBoth,
          testCase "split lanes" testSplitLanes,
          testCase "equal ceilings collapse" testEqualCeilingsCollapse,
          testCase "runtime with only a tilde ceiling" testTildeOnly,
          testCase "ebuild with no floor qualifies under every ceiling" testNoFloorQualifies,
          testCase "retained older version is capped at plain" testRetainedOlder,
          testCase "floor above every ceiling is a plan failure" testFloorAboveEvery,
          testCase "runtime without a host ceiling is a plan failure" testNoHostCeiling,
          testCase "live ebuilds are not tested" testLiveNotTested,
          testCase "stable order: key, version, plain before tilde" testStableOrder,
          testCase "Cargo lane label names the rust union" testCargoLabel
        ],
      testGroup
        "one PV"
        [ testCase "PV serving two ceilings gets two runs" testPvTwoCeilings,
          testCase "equal ceilings give one run" testPvEqualCeilings,
          testCase "PV serving no lane gets one run" testPvNoLane,
          testCase "PV not keyworded for the host is a skip" testPvArchSkip,
          testCase "package input is read from an overlay root" testReadPackageInput
        ],
      testGroup
        "languages"
        [ testCase "flags are recognized from the ebuild text" testLanguageFlags,
          testCase "two ceilings mark the tilde run" testLanguagesTwoCeilings,
          testCase "an only run is marked to be repeated" testLanguagesOneRun,
          testCase "an ebuild that serves no lane is marked by its own text" testLanguagesNoLane,
          testCase "expansion with two ceilings adds no run" testExpandTwoCeilings,
          testCase "expansion with one ceiling adds a native run" testExpandOneCeiling,
          testCase "expansion without language flags is one run per type" testExpandWithoutFlags
        ],
      testGroup
        "ceilings"
        [ testCase "loader reads host-arch ceilings from local trees only" testLoaderLocal,
          testCase "loader joins both Rust providers" testLoaderRust,
          testCase "loader names the runtime it cannot read" testLoaderUnreadable
        ]
    ]

v :: Text -> EbuildVersion
v = parseEbuildVersion

eb :: Text -> Text -> Text -> Ebuild
eb cat pn ver =
  Ebuild
    { ebuildCategory = cat,
      ebuildPackage = pn,
      ebuildVersion = ver,
      ebuildPath = T.unpack ("/ov/" <> cat <> "/" <> pn <> "/" <> pn <> "-" <> ver <> ".ebuild")
    }

goPkg :: Text -> [(Text, Text)] -> PackageInput
goPkg pn vers =
  PackageInput
    { piKey = mkPackageKey "dev-util" pn,
      piTechnique = DepsAndAssets (Go Nothing),
      piEbuilds = [(eb "dev-util" pn ver, goBody floor') | (ver, floor') <- vers]
    }

goBody :: Text -> Text
goBody floor' =
  "BDEPEND=\">=dev-lang/go-" <> floor' <> ":=\"\nKEYWORDS=\"~amd64 ~arm64\"\n"

goCeilings :: Maybe Text -> Maybe Text -> Map.Map LaneRuntime HostCeilings
goCeilings p t = Map.singleton RuntimeGo (HostCeilings [] (v <$> p) (v <$> t))

lines' :: [PlannedItem] -> [Text]
lines' = map describe
  where
    describe item = case item of
      PlannedRun _ -> itemAtom item <> ": run"
      PlannedSkip _ r -> itemAtom item <> ": skip: " <> r
      PlannedFail _ r -> itemAtom item <> ": fail: plan (" <> r <> ")"

testPvTwoCeilings :: IO ()
testPvTwoCeilings =
  assertEq
    "beads 1.3.5 only"
    [ "dev-util/beads-1.3.5 (dev-lang/go amd64): run",
      "dev-util/beads-1.3.5 (dev-lang/go ~amd64): run"
    ]
    ( lines' $
        planPvRuns
          "amd64"
          (goCeilings (Just "1.26.11") (Just "1.27.4"))
          (goPkg "beads" [("1.0.4", "1.26.2"), ("1.3.5", "1.26.5")])
          "1.3.5"
    )

testPvEqualCeilings :: IO ()
testPvEqualCeilings =
  assertEq
    "one run"
    ["dev-util/crush-0.102.0 (dev-lang/go amd64): run"]
    ( lines' $
        planPvRuns
          "amd64"
          (goCeilings (Just "1.27.4") (Just "1.27.4"))
          (goPkg "crush" [("0.101.0", "1.27.3"), ("0.102.0", "1.27.3")])
          "0.102.0"
    )

-- | 1.3.5 serves both lanes, so the older 1.0.4 serves none and gets the
-- one fallback run.
testPvNoLane :: IO ()
testPvNoLane =
  assertEq
    "one run"
    ["dev-util/beads-1.0.4 (dev-lang/go amd64): run"]
    ( lines' $
        planPvRuns
          "amd64"
          (goCeilings (Just "1.26.11") (Just "1.27.4"))
          (goPkg "beads" [("1.0.4", "1.26.2"), ("1.3.5", "1.26.5")])
          "1.0.4"
    )

testPvArchSkip :: IO ()
testPvArchSkip = do
  let pkg =
        PackageInput
          { piKey = mkPackageKey "dev-util" "codex",
            piTechnique = GitMvAndManifest,
            piEbuilds =
              [ (eb "dev-util" "codex" "0.163.0", "KEYWORDS=\"-* ~amd64 ~arm64\"\n"),
                (eb "dev-util" "codex" "0.164.0", "KEYWORDS=\"-* ~amd64\"\n")
              ]
          }
  case planPvRuns "arm64" Map.empty pkg "0.164.0" of
    [PlannedSkip e reason] -> do
      assertEq "the PV" "0.164.0" (ebuildVersion e)
      assertTrue "names arm64" ("arm64" `T.isInfixOf` reason)
    other -> assertFailure ("expected one skip, got " <> show other)

testReadPackageInput :: IO ()
testReadPackageInput =
  withSystemTempDirectory "om-plan-root" $ \root -> do
    let dir = root </> "dev-util" </> "beads"
    createDirectoryIfMissing True (dir </> "files")
    TIO.writeFile (dir </> "beads-1.3.5.ebuild") (goBody "1.26.5")
    TIO.writeFile (dir </> "beads-1.0.4.ebuild") (goBody "1.26.2")
    TIO.writeFile (dir </> "Manifest") "DIST x 1 BLAKE2B 0\n"
    got <- assertRight "read" =<< readPackageInput root (mkPackageKey "dev-util" "beads") (DepsAndAssets (Go Nothing))
    assertEq "versions" ["1.0.4", "1.3.5"] (map (ebuildVersion . fst) (piEbuilds got))
    assertEq "texts" [goBody "1.26.2", goBody "1.26.5"] (map snd (piEbuilds got))
    assertEq "paths under the root" (dir </> "beads-1.3.5.ebuild") (ebuildPath (fst (last (piEbuilds got))))

testKeywordSkip :: IO ()
testKeywordSkip = do
  let pkg =
        PackageInput
          { piKey = mkPackageKey "dev-util" "claude-agent-acp",
            piTechnique = DepsAndAssets NpmEco,
            piEbuilds = [(eb "dev-util" "claude-agent-acp" "0.107.0", claudeAgentAcpText)]
          }
      ceilings = Map.singleton RuntimeNodejs (HostCeilings [] (Just (v "22.22.2")) Nothing)
  case planSmokeRuns "arm64" ceilings [pkg] of
    [PlannedSkip _ reason] -> assertTrue "names arm64" ("arm64" `T.isInfixOf` reason)
    other -> assertFailure ("expected one skip, got " <> show other)

testBinaryOneRun :: IO ()
testBinaryOneRun = do
  let pkg =
        PackageInput
          { piKey = mkPackageKey "dev-lang" "deno-bin",
            piTechnique = GitMvAndManifest,
            piEbuilds = [(eb "dev-lang" "deno-bin" "2.9.8", denoBinText)]
          }
  assertEq
    "one unlabeled run"
    ["dev-lang/deno-bin-2.9.8: run"]
    (lines' (planSmokeRuns "amd64" Map.empty [pkg]))

testUvOneRun :: IO ()
testUvOneRun = do
  let pkg =
        PackageInput
          { piKey = mkPackageKey "dev-util" "codex-as-mcp",
            piTechnique = DepsAndAssets (Uv Nothing),
            piEbuilds = [(eb "dev-util" "codex-as-mcp" "2026.6.29.1", codexAsMcpText)]
          }
  let pdm = pkg {piTechnique = DepsAndAssets (Pdm Nothing)}
  assertEq "Pdm and Uv use the same slot" (planSmokeRuns "amd64" Map.empty [pkg]) (planSmokeRuns "amd64" Map.empty [pdm])
  case planSmokeRuns "amd64" Map.empty [pkg] of
    [PlannedRun run] -> do
      assertEq "slot" (Just "3.13") (srPythonSlot run)
      assertEq "no cap" Nothing (srCap run)
    other -> assertFailure ("expected one run, got " <> show other)

-- | An array that is never closed fails its version, like other values.
testUnclosedArray :: IO ()
testUnclosedArray =
  assertEq
    "one failed item"
    ["dev-util/codex-as-mcp-2026.6.29.1: fail: plan (dev-util/codex-as-mcp-2026.6.29.1.ebuild:2: cannot read PYTHON_COMPAT: its closing parenthesis is missing)"]
    ( lines' $
        planSmokeRuns
          "amd64"
          Map.empty
          [ PackageInput
              { piKey = mkPackageKey "dev-util" "codex-as-mcp",
                piTechnique = DepsAndAssets (Uv Nothing),
                piEbuilds = [(eb "dev-util" "codex-as-mcp" "2026.6.29.1", "KEYWORDS=\"~amd64\"\nPYTHON_COMPAT=(\n\tpython3_13\n")]
              }
          ]
    )

testNewestServesBoth :: IO ()
testNewestServesBoth =
  assertEq
    "beads"
    [ "dev-util/beads-1.0.4 (dev-lang/go amd64): run",
      "dev-util/beads-1.3.4 (dev-lang/go amd64): run",
      "dev-util/beads-1.3.4 (dev-lang/go ~amd64): run"
    ]
    ( lines' $
        planSmokeRuns
          "amd64"
          (goCeilings (Just "1.26.11") (Just "1.27.4"))
          [goPkg "beads" [("1.3.4", "1.26.5"), ("1.0.4", "1.26.2")]]
    )

testSplitLanes :: IO ()
testSplitLanes =
  assertEq
    "split"
    [ "dev-util/beads-1.0.4 (dev-lang/go amd64): run",
      "dev-util/beads-1.3.4 (dev-lang/go ~amd64): run"
    ]
    ( lines' $
        planSmokeRuns
          "amd64"
          (goCeilings (Just "1.26.11") (Just "1.27.4"))
          [goPkg "beads" [("1.0.4", "1.26.2"), ("1.3.4", "1.27.1")]]
    )

testEqualCeilingsCollapse :: IO ()
testEqualCeilingsCollapse =
  assertEq
    "one run"
    ["dev-util/crush-0.101.0 (dev-lang/go amd64): run"]
    ( lines' $
        planSmokeRuns
          "amd64"
          (goCeilings (Just "1.27.4") (Just "1.27.4"))
          [goPkg "crush" [("0.101.0", "1.27.3")]]
    )

testTildeOnly :: IO ()
testTildeOnly = do
  let pkg =
        PackageInput
          { piKey = mkPackageKey "dev-util" "opencode",
            piTechnique = DepsAndAssets Bun,
            piEbuilds = [(eb "dev-util" "opencode" "2.3.0", opencodeText)]
          }
      ceilings = Map.singleton RuntimeBun (HostCeilings [] Nothing (Just (v "1.4.4")))
  assertEq
    "tilde run"
    ["dev-util/opencode-2.3.0 (dev-lang/bun-bin ~amd64): run"]
    (lines' (planSmokeRuns "amd64" ceilings [pkg]))

testNoFloorQualifies :: IO ()
testNoFloorQualifies = do
  let pkg =
        PackageInput
          { piKey = mkPackageKey "dev-util" "nofloor",
            piTechnique = DepsAndAssets (Go Nothing),
            piEbuilds = [(eb "dev-util" "nofloor" "1.0", "KEYWORDS=\"~amd64\"\n")]
          }
  assertEq
    "both lanes"
    [ "dev-util/nofloor-1.0 (dev-lang/go amd64): run",
      "dev-util/nofloor-1.0 (dev-lang/go ~amd64): run"
    ]
    (lines' (planSmokeRuns "amd64" (goCeilings (Just "1.26.11") (Just "1.27.4")) [pkg]))

testRetainedOlder :: IO ()
testRetainedOlder =
  case planSmokeRuns "amd64" (goCeilings (Just "1.26.11") (Just "1.27.4")) [goPkg "beads" [("1.0.4", "1.26.2"), ("1.3.4", "1.26.5")]] of
    PlannedRun run : _ -> do
      assertEq "older version" "1.0.4" (ebuildVersion (srEbuild run))
      assertEq "plain cap" (Just (v "1.26.11")) (fmap capCeiling (srCap run))
    other -> assertFailure ("expected a run first, got " <> show other)

testFloorAboveEvery :: IO ()
testFloorAboveEvery =
  case planSmokeRuns "amd64" (goCeilings (Just "1.26.11") (Just "1.27.4")) [goPkg "beads" [("2.0.0", "1.28.0")]] of
    [PlannedFail _ reason] -> do
      assertTrue "names floor" ("1.28.0" `T.isInfixOf` reason)
      assertTrue "names tilde ceiling" ("1.27.4" `T.isInfixOf` reason)
      assertTrue "names plain ceiling" ("1.26.11" `T.isInfixOf` reason)
    other -> assertFailure ("expected one plan failure, got " <> show other)

testNoHostCeiling :: IO ()
testNoHostCeiling =
  case planSmokeRuns "amd64" Map.empty [goPkg "beads" [("1.3.4", "1.26.5")]] of
    [PlannedFail _ reason] -> assertTrue "names runtime" ("dev-lang/go" `T.isInfixOf` reason)
    other -> assertFailure ("expected one plan failure, got " <> show other)

testLiveNotTested :: IO ()
testLiveNotTested =
  assertEq
    "live dropped"
    ["dev-util/crush-0.101.0 (dev-lang/go amd64): run"]
    ( lines' $
        planSmokeRuns
          "amd64"
          (goCeilings (Just "1.27.4") Nothing)
          [goPkg "crush" [("9999", "1.27.3"), ("0.101.0", "1.27.3")]]
    )

testStableOrder :: IO ()
testStableOrder =
  assertEq
    "order"
    [ "dev-util/beads-1.0.4 (dev-lang/go amd64): run",
      "dev-util/beads-1.3.4 (dev-lang/go amd64): run",
      "dev-util/beads-1.3.4 (dev-lang/go ~amd64): run",
      "dev-util/crush-0.9.0 (dev-lang/go amd64): run",
      "dev-util/crush-0.10.0 (dev-lang/go amd64): run",
      "dev-util/crush-0.10.0 (dev-lang/go ~amd64): run"
    ]
    ( lines' $
        planSmokeRuns
          "amd64"
          (goCeilings (Just "1.26.11") (Just "1.27.4"))
          [ goPkg "crush" [("0.10.0", "1.26.0"), ("0.9.0", "1.26.0")],
            goPkg "beads" [("1.3.4", "1.26.5"), ("1.0.4", "1.26.2")]
          ]
    )

testCargoLabel :: IO ()
testCargoLabel = do
  let pkg =
        PackageInput
          { piKey = mkPackageKey "dev-util" "mise",
            piTechnique = DepsAndAssets (Cargo Nothing Nothing CargoGitTag),
            piEbuilds = [(eb "dev-util" "mise" "2026.11.8", miseText)]
          }
      plain = Just (v "1.95.0")
      tilde = Just (v "1.96.0")
      providers = [("dev-lang/rust-bin", C.ArchCeilings plain plain), ("dev-lang/rust", C.ArchCeilings plain tilde)]
      ceilings = Map.singleton RuntimeRust (HostCeilings providers plain tilde)
  assertEq "binary first, source only at higher tip" [["=dev-lang/rust-bin-1.95.0", "=dev-lang/rust-1.95.0"], ["=dev-lang/rust-1.96.0"]] [capTargets cap | PlannedRun r <- planSmokeRuns "amd64" ceilings [pkg], Just cap <- [srCap r]]
  assertEq
    "labels"
    [ "dev-util/mise-2026.11.8 (dev-lang/rust|rust-bin amd64): run",
      "dev-util/mise-2026.11.8 (dev-lang/rust|rust-bin ~amd64): run"
    ]
    (lines' (planSmokeRuns "amd64" ceilings [pkg]))

-- | The loader's only inputs are two directories: it takes no HTTP manager
-- and no check cache, so planning cannot reach upstream.
testLoaderLocal :: IO ()
testLoaderLocal =
  withSystemTempDirectory "om-smoke-ceilings" $ \tmp -> do
    let gentoo = tmp </> "gentoo"
        overlay = tmp </> "ov"
    writeEbuild (gentoo </> "dev-lang" </> "go") "go-1.26.11.ebuild" "KEYWORDS=\"-* amd64 arm64\"\n"
    writeEbuild (gentoo </> "dev-lang" </> "go") "go-1.27.4.ebuild" "KEYWORDS=\"-* ~amd64 arm64\"\n"
    writeEbuild (gentoo </> "dev-lang" </> "go") "go-9999.ebuild" "KEYWORDS=\"\"\n"
    writeEbuild (overlay </> "dev-lang" </> "bun-bin") "bun-bin-1.4.4.ebuild" "KEYWORDS=\"-* ~amd64 ~arm64\"\n"
    got <- loadHostCeilings "amd64" gentoo overlay [RuntimeGo, RuntimeBun, RuntimeSbcl]
    (skipped, m) <- assertRight "loaded" got
    assertEq "nothing skipped" [] skipped
    assertEq
      "go amd64"
      (Just (HostCeilings [] (Just (v "1.26.11")) (Just (v "1.27.4"))))
      (Map.lookup RuntimeGo m)
    assertEq
      "bun amd64"
      (Just (HostCeilings [] Nothing (Just (v "1.4.4"))))
      (Map.lookup RuntimeBun m)
    assertEq
      "missing sbcl has no ceiling"
      (Just (HostCeilings [] Nothing Nothing))
      (Map.lookup RuntimeSbcl m)
    assertEq "only requested runtimes" Nothing (Map.lookup RuntimeNodejs m)

-- | The merged ceiling is the higher one of each tier. Each provider that has
-- one for the host keeps its own, with the binary package first.
testLoaderRust :: IO ()
testLoaderRust =
  withSystemTempDirectory "om-smoke-ceilings" $ \tmp -> do
    let gentoo = tmp </> "gentoo"
        load arch runtimes = fmap snd <$> loadHostCeilings arch gentoo (tmp </> "ov") runtimes
        rustDir = gentoo </> "dev-lang" </> "rust"
        rustBinDir = gentoo </> "dev-lang" </> "rust-bin"
        none = HostCeilings [] Nothing Nothing
    assertEq "neither provider" (Right (Map.singleton RuntimeRust none)) =<< load "amd64" [RuntimeRust]
    writeEbuild rustBinDir "rust-bin-1.96.0.ebuild" "KEYWORDS=\"amd64 arm64\"\n"
    let bin = ("dev-lang/rust-bin", C.ArchCeilings (Just (v "1.96.0")) (Just (v "1.96.0")))
    assertEq "one provider" (Right (Map.singleton RuntimeRust (HostCeilings [bin] (Just (v "1.96.0")) (Just (v "1.96.0"))))) =<< load "amd64" [RuntimeRust]
    writeEbuild rustDir "rust-1.95.0.ebuild" "KEYWORDS=\"amd64\"\n"
    writeEbuild rustDir "rust-1.97.0.ebuild" "KEYWORDS=\"~amd64\"\n"
    writeEbuild (gentoo </> "net-libs" </> "nodejs") "nodejs-22.22.2.ebuild" "KEYWORDS=\"amd64 ~arm64\"\n"
    writeEbuild (gentoo </> "dev-lisp" </> "sbcl") "sbcl-2.6.6.ebuild" "KEYWORDS=\"~amd64\"\n"
    let src = ("dev-lang/rust", C.ArchCeilings (Just (v "1.95.0")) (Just (v "1.97.0")))
    assertEq
      "both providers, Node.js and SBCL"
      ( Right
          ( Map.fromList
              [ (RuntimeRust, HostCeilings [bin, src] (Just (v "1.96.0")) (Just (v "1.97.0"))),
                (RuntimeNodejs, HostCeilings [] (Just (v "22.22.2")) (Just (v "22.22.2"))),
                (RuntimeSbcl, HostCeilings [] Nothing (Just (v "2.6.6")))
              ]
          )
      )
      =<< load "amd64" [RuntimeRust, RuntimeNodejs, RuntimeSbcl]
    assertEq "no provider for this arch" (Right (Map.singleton RuntimeRust none)) =<< load "riscv" [RuntimeRust]

-- | A directory in place of an ebuild cannot be read. That is not the same as
-- a runtime that the tree does not have.
testLoaderUnreadable :: IO ()
testLoaderUnreadable =
  withSystemTempDirectory "om-smoke-ceilings" $ \tmp -> do
    createDirectoryIfMissing True (tmp </> "dev-lang" </> "bun-bin" </> "bun-bin-1.4.4.ebuild")
    err <- assertLeft "unreadable" =<< loadHostCeilings "amd64" (tmp </> "gentoo") tmp [RuntimeGo, RuntimeBun]
    assertTrue (show err) (("could not read dev-lang/bun-bin ceilings: dev-lang/bun-bin " <> T.pack tmp) `T.isPrefixOf` err)
    assertTrue (show err) ("bun-bin-1.4.4.ebuild" `T.isInfixOf` err)

writeEbuild :: FilePath -> FilePath -> Text -> IO ()
writeEbuild dir name body = do
  createDirectoryIfMissing True dir
  TIO.writeFile (dir </> name) body

------------------------------------------------------------------------
-- Fixture texts copied from the overlay's ebuilds (relevant lines).

beadsText :: Text
beadsText =
  T.unlines
    [ "EAPI=8",
      "inherit go-module",
      "BDEPEND=\">=dev-lang/go-1.26.5:=\"",
      "LICENSE=\"MIT\"",
      "SLOT=\"0\"",
      "KEYWORDS=\"~amd64 ~arm ~arm64 ~loong ~mips ~ppc64 ~riscv ~s390 ~x64-macos ~x64-solaris ~x86\""
    ]

gastownText :: Text
gastownText =
  T.unlines
    [ "EAPI=8",
      "inherit go-module",
      "BDEPEND=\">=dev-lang/go-1.25.8:=\"",
      "KEYWORDS=\"~amd64 ~arm ~arm64 ~loong ~mips ~ppc64 ~riscv ~s390 ~x64-macos ~x64-solaris ~x86\""
    ]

nodeGypText :: Text
nodeGypText =
  T.unlines
    [ "KEYWORDS=\"~amd64 ~arm ~arm64 ~loong ~ppc64 ~riscv ~x64-macos ~x86\"",
      "RDEPEND=\"",
      "\t>=net-libs/nodejs-22.22.2[npm]",
      "\tdev-lang/python",
      "\""
    ]

claudeAgentAcpText :: Text
claudeAgentAcpText =
  T.unlines
    [ "KEYWORDS=\"-* ~amd64\"",
      "RDEPEND=\"",
      "\t>=net-libs/nodejs-22[npm]",
      "\t!bundled-claude? ( !external-claude? ( dev-util/claude-code ) )",
      "\"",
      "BDEPEND=\"${RDEPEND}\""
    ]

autolithText :: Text
autolithText =
  T.unlines
    [ "# Template body owned by seed packaging; manager rewrite may touch KEYWORDS,",
      "KEYWORDS=\"~amd64 ~ppc ~ppc64 ~riscv ~sparc ~x64-macos ~x86\"",
      "BDEPEND=\"",
      "\t>=dev-lisp/sbcl-2.6.6:=[source]",
      "\"",
      "\t\tdie \"host SBCL ${host_pv} is older than Autolith floor ${floor} (need >=dev-lisp/sbcl-2.6.6:=[source]-${floor}[source])\""
    ]

miseText :: Text
miseText =
  T.unlines
    [ "# Autogenerated by pycargoebuild 0.16.0",
      "EAPI=8",
      "RUST_MIN_VER=\"1.95.0\"",
      "inherit cargo",
      "CRATES=\"\"",
      "KEYWORDS=\"~amd64 ~arm ~arm64 ~loong ~mips ~ppc ~ppc64 ~riscv ~s390 ~sparc ~x86\""
    ]

opencodeText :: Text
opencodeText =
  T.unlines
    [ "KEYWORDS=\"~amd64 ~arm64\"",
      "BDEPEND=\"~dev-lang/bun-bin-1.4.4\""
    ]

ralphTuiText :: Text
ralphTuiText =
  T.unlines
    [ "KEYWORDS=\"~amd64 ~arm64\"",
      "BDEPEND=\">=dev-lang/bun-bin-1.3.6:0\""
    ]

codexAsMcpText :: Text
codexAsMcpText =
  T.unlines
    [ "EAPI=8",
      "PYTHON_COMPAT=( python3_13 )",
      "inherit python-single-r1",
      "KEYWORDS=\"~alpha ~amd64 ~arm ~arm64 ~hppa ~loong ~m68k ~mips ~ppc ~ppc64 ~riscv ~s390 ~sparc ~x86\"",
      "RDEPEND=\"",
      "\t${PYTHON_DEPS}",
      "\tdev-lang/python:3.13",
      "\""
    ]

testAccountPackageRun :: IO ()
testAccountPackageRun = do
  let key = mkPackageKey "acct-user" "witen-warden"
  assertEq "an unmapped package is refused" Nothing (smokeTechnique (mkPackageKey "dev-util" "witen-warden"))
  assertEq "a policy package keeps its technique" (Just GitMvAndManifest) (smokeTechnique (mkPackageKey "dev-lang" "deno-bin"))
  case smokeTechnique key of
    Nothing -> assertFailure "an account package was refused"
    Just technique -> do
      assertEq "no lane" Nothing (laneRuntimeFor technique)
      let pkg = PackageInput {piKey = key, piTechnique = technique, piEbuilds = [(eb "acct-user" "witen-warden" "0", "EAPI=8\ninherit acct-user\nKEYWORDS=\"~amd64\"\n")]}
      case planSmokeRuns "amd64" Map.empty [pkg] of
        [PlannedRun run] -> assertEq "no cap" Nothing (srCap run)
        other -> assertFailure ("expected one laneless run, got " <> show other)

testLanguageFlags :: IO ()
testLanguageFlags = do
  let recognized =
        [ ("CRAFT_LANGS", "CRAFT_LANGS=\"de fr\"\n"),
          ("CRAFT_LANGS without quotes", "CRAFT_LANGS=de\n"),
          ("CRAFT_LANGS over several lines", "CRAFT_LANGS=\"\n\tde\n\tfr\n\"\n"),
          ("CRAFT_LANGS before a comment", "CRAFT_LANGS=\"de\" # German\n"),
          ("a direct flag", "IUSE=\"+l10n_de +l10n_fr\"\n")
        ]
      ignored =
        [ ("empty CRAFT_LANGS", "CRAFT_LANGS=\"\"\nIUSE=\"test\"\n"),
          ("blank CRAFT_LANGS", "CRAFT_LANGS=\" \"\n"),
          ("CRAFT_LANGS without a value", "CRAFT_LANGS=\nIUSE=\"test\"\n"),
          ("CRAFT_LANGS that is only read", "for tag in ${CRAFT_LANGS}; do\n\t:\ndone\n"),
          ("a comment line", "# l10n_de\n\t# CRAFT_LANGS=\"de\"\n"),
          ("a trailing comment", "IUSE=\"test\"\t# no l10n_ flags\n"),
          ("no flags", denoBinText)
        ]
  forM_ recognized $ \(name, body) -> assertEq name (Right True) (hasLanguageFlags body)
  forM_ ignored $ \(name, body) -> assertEq name (Right False) (hasLanguageFlags body)

-- | 'goPkg' with language flags in the versions named in @flagged@.
langPkg :: [Text] -> [(Text, Text)] -> PackageInput
langPkg flagged vers =
  base {piEbuilds = [(e, if ebuildVersion e `elem` flagged then "CRAFT_LANGS=\"de fr\"\n" <> body else body) | (e, body) <- piEbuilds base]}
  where
    base = goPkg "langs" vers

twoCeilings, oneCeiling :: Map.Map LaneRuntime HostCeilings
twoCeilings = goCeilings (Just "1.26.11") (Just "1.27.4")
oneCeiling = goCeilings (Just "1.27.4") (Just "1.27.4")

marks :: [PlannedItem] -> [(Text, RunLanguages)]
marks planned = [(itemAtom item, srLanguages run) | item@(PlannedRun run) <- planned]

testLanguagesTwoCeilings :: IO ()
testLanguagesTwoCeilings =
  assertEq
    "marks"
    [ ("dev-util/langs-1.0 (dev-lang/go amd64)", LanguagesDefault),
      ("dev-util/langs-1.0 (dev-lang/go ~amd64)", LanguagesOffInNative)
    ]
    (marks (planSmokeRuns "amd64" twoCeilings [langPkg ["1.0"] [("1.0", "1.26.5")]]))

testLanguagesOneRun :: IO ()
testLanguagesOneRun = do
  assertEq
    "equal ceilings"
    [("dev-util/langs-1.0 (dev-lang/go amd64)", LanguagesOffInExtraNative)]
    (marks (planSmokeRuns "amd64" oneCeiling [langPkg ["1.0"] [("1.0", "1.26.5")]]))
  assertEq
    "tilde only"
    [("dev-util/langs-1.0 (dev-lang/go ~amd64)", LanguagesOffInExtraNative)]
    (marks (planSmokeRuns "amd64" twoCeilings [langPkg ["1.0"] [("1.0", "1.27.1")]]))
  let binary = PackageInput (mkPackageKey "app-office" "bin") GitMvAndManifest [(eb "app-office" "bin" "1", "IUSE=\"+l10n_de\"\nKEYWORDS=\"~amd64\"\n")]
  assertEq
    "no lane"
    [("app-office/bin-1", LanguagesOffInExtraNative)]
    (marks (planSmokeRuns "amd64" Map.empty [binary]))

testLanguagesNoLane :: IO ()
testLanguagesNoLane = do
  let planned flagged = marks (planSmokeRuns "amd64" twoCeilings [langPkg flagged [("1.0", "1.26.2"), ("1.1", "1.26.5")]])
  assertEq
    "the retained version"
    [ ("dev-util/langs-1.0 (dev-lang/go amd64)", LanguagesOffInExtraNative),
      ("dev-util/langs-1.1 (dev-lang/go amd64)", LanguagesDefault),
      ("dev-util/langs-1.1 (dev-lang/go ~amd64)", LanguagesDefault)
    ]
    (planned ["1.0"])
  assertEq
    "the newest version"
    [ ("dev-util/langs-1.0 (dev-lang/go amd64)", LanguagesDefault),
      ("dev-util/langs-1.1 (dev-lang/go amd64)", LanguagesDefault),
      ("dev-util/langs-1.1 (dev-lang/go ~amd64)", LanguagesOffInNative)
    ]
    (planned ["1.1"])

-- | Type, lane tier, and language state of every run of an expanded plan.
expanded :: [SmokeType] -> [PlannedItem] -> [(SmokeType, Maybe C.KeywordTier, RunLanguages)]
expanded types planned =
  [(ty, capTier <$> srCap run, srLanguages run) | (ty, PlannedRun run) <- expandTypes types planned]

testExpandTwoCeilings :: IO ()
testExpandTwoCeilings = do
  let planned = planSmokeRuns "amd64" twoCeilings [langPkg ["1.0"] [("1.0", "1.26.5")]]
      nativePlain = (Native, Just C.Plain, LanguagesDefault)
      nativeTilde = (Native, Just C.Tilde, LanguagesOff)
      prefix tier = (Prefix, Just tier, LanguagesDefault)
  assertEq "all" [nativePlain, prefix C.Plain, nativeTilde, prefix C.Tilde] (expanded [Native, Prefix] planned)
  assertEq "native" [nativePlain, nativeTilde] (expanded [Native] planned)
  assertEq "prefix" [prefix C.Plain, prefix C.Tilde] (expanded [Prefix] planned)

testExpandOneCeiling :: IO ()
testExpandOneCeiling = do
  let planned = planSmokeRuns "amd64" oneCeiling [langPkg ["1.0"] [("1.0", "1.26.5")]]
      run ty languages = (ty, Just C.Plain, languages)
      native = [run Native LanguagesDefault, run Native LanguagesOff]
      prefix = [run Prefix LanguagesDefault]
  assertEq "all" (native <> prefix) (expanded [Native, Prefix] planned)
  assertEq "native" native (expanded [Native] planned)
  assertEq "prefix" prefix (expanded [Prefix] planned)

testExpandWithoutFlags :: IO ()
testExpandWithoutFlags = do
  let planned =
        planSmokeRuns "amd64" twoCeilings [goPkg "beads" [("1.0.4", "1.26.2"), ("1.3.4", "1.26.5"), ("2.0.0", "1.28.0")]]
          <> planSmokeRuns "arm64" Map.empty [PackageInput (mkPackageKey "dev-util" "codex") GitMvAndManifest [(eb "dev-util" "codex" "1", "KEYWORDS=\"~amd64\"\n")]]
  forM_ [[Native, Prefix], [Native], [Prefix]] $ \types ->
    assertEq (show types) [(ty, item) | item <- planned, ty <- types] (expandTypes types planned)

denoBinText :: Text
denoBinText =
  T.unlines
    [ "EAPI=8",
      "SRC_URI=\"amd64? ( https://github.com/denoland/deno/releases/download/v${PV}/deno-x86_64-unknown-linux-gnu.zip -> ${P}-amd64.zip )\"",
      "KEYWORDS=\"-* ~amd64 ~arm64\""
    ]

testRevisions :: IO ()
testRevisions = do
  let tip = v "26.14.0-r10"
      versions = [v "26.14.0", tip, v "26.14.0-r2"]
      ceilings vs = C.computeCeilings "rt" [C.RuntimeEbuildMeta x ["amd64"] | x <- vs]
      plain c = C.ceilingFor c (C.CeilingLane "amd64" C.Plain)
      count t = length (planSmokeRuns "amd64" (goCeilings (Just "26.14.0") (Just t)) [goPkg "example" [("1", "1")]])
  assertEq "maximum" [Just tip, Just tip] (map (plain . ceilings) [versions, reverse versions])
  assertEq "old patch release" (Just (v "1.100.0")) (plain (ceilings [v "1.100.0", v "1.92.0_p1-r1"]))
  assertEq "union" (Just tip) (plain (C.mergeCeilingsMax "rust" (ceilings [v "26.14.0-r2"]) (ceilings [tip])))
  assertEq "omitted revision" 1 (count "26.14.0-r0")
  assertEq "separate revisions" 2 (count "26.14.0-r1")
  assertEq "upstream unchanged" (Just EQ) (comparePV tip (v "26.14.0"))
  assertTrue "live Node.js" (C.isLiveRuntimeVersion (v "99999999"))

testPins :: IO ()
testPins = do
  let plan body ceilingPV = planSmokeRuns "amd64" (Map.singleton RuntimeBun (HostCeilings [] Nothing (Just (v ceilingPV)))) [PackageInput (mkPackageKey "dev-util" "opencode") (DepsAndAssets Bun) [(eb "dev-util" "opencode" "1", body)]]
      targets body = [a | PlannedRun r <- plan body "1.4.5", Just cap <- [srCap r], a <- capTargets cap]
      strict = T.replace "~dev-lang/bun-bin-1.4.4" "=dev-lang/bun-bin-1.4.4-r2" opencodeText
  assertEq "revision tolerant" ["~dev-lang/bun-bin-1.4.4"] (targets opencodeText)
  assertEq "exact" ["=dev-lang/bun-bin-1.4.4-r2"] (targets strict)
  assertEq "floor" ["=dev-lang/bun-bin-1.4.5"] (targets ralphTuiText)
  case plan strict "1.4.4-r1" of
    [PlannedFail _ _] -> pure ()
    other -> assertFailure (show other)
