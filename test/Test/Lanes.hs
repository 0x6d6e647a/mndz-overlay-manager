{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

module Test.Lanes (unitTests, integrationTests) where

import CLI.Jobs
  ( newWorkBudget,
  )
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (mapConcurrently)
import Control.Concurrent.MVar (newMVar, readMVar)
import Data.ByteString qualified as BS
import Data.Foldable (for_)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sortBy)
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Text.IO qualified as TIO
import Overlay.Version
  ( EbuildVersion (..),
    comparePV,
    parseEbuildVersion,
  )
import System.Directory (createDirectoryIfMissing, emptyPermissions, setPermissions)
import System.Exit (exitFailure)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertRight, assertTrue, orFail)
import Test.Support (dualArchGoCeilings, fullyReleased, listTagged, referenceRows)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Test.Tasty.QuickCheck
  ( Arbitrary (..),
    Property,
    checkCoverage,
    choose,
    cover,
    elements,
    frequency,
    ioProperty,
    property,
    scale,
    sized,
    testProperty,
    vectorOf,
    (===),
  )
import Update.Apply.TestSupport
  ( harvestVsLaneCeiling,
    renderPVNoRev,
  )
import Update.Cargo.Msrv
  ( TagFloorResult (..),
    combineMsrv,
    maxRustVersion,
    normalizeRustVersion,
    orderedCargoTomlProbePaths,
    parseRustVersionField,
    probeDirectTagFloor,
    probePolicyTagFloor,
  )
import Update.Check
  ( InventoryFile (..),
    selectCanonicalSamePV,
    selectHighestNonLive,
  )
import Update.EbuildEdit (ebuildKeywords, ebuildRustMinVer)
import Update.Engines (parseEnginesMinimum)
import Update.GitHub (stripAndParse)
import Update.Go.Lanes
  ( GapLine (..),
    LaneId (..),
    LaneTarget (..),
    PlanError (..),
    PlannedEbuild (..),
    RuntimeLanePlan (..),
    VersionCandidate (..),
    assembleKeywordsFor,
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
    planFromTargetsWithAtomFor,
    planNeedsWork,
    selectAllLaneTargets,
    selectAllLaneTargetsFor,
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
import Update.Hardcoded (lookupArches)
import Update.OverlayTree (withNewTreeLock)
import Update.PlanReport (newSkippedEbuildReport)
import Update.Runtime.Ceilings
  ( ArchCeilings (..),
    RuntimeCeilings (..),
    RuntimeEbuildMeta (..),
    computeCeilings,
    discoverBunBinCeilings,
    discoverGoCeilingsWith,
    discoverNodejsCeilingsWith,
    discoverRustUnionCeilingsWith,
    discoverSbclCeilingsWith,
    emptyCeilings,
    isLiveRuntimeVersion,
    keywordsHasBare,
    keywordsHasTildeOrBare,
    mergeCeilingsMax,
    normalizeArchToken,
    parseRuntimeEbuildMeta,
  )
import Update.Types
  ( PackageKey (..),
    UpdateSource (..),
  )
import Update.UpstreamFile (UpstreamFile (..))

-- | Pure / single-concern lane ceilings, filters, and cache helpers.
unitTests :: TestTree
unitTests =
  testGroup
    "Lanes"
    [ testCase "Go Tree Ceilings" testGoTreeCeilings,
      testCase "Gentoo ceilings ignore the host tree" testCeilingsIgnoreHostTree,
      testCase "Multi Arch Ceilings" testMultiArchCeilings,
      testCase "Tilde Only Bun Ceilings" testTildeOnlyBunCeilings,
      testCase "Candidate Version Filter" testCandidateVersionFilter,
      testCase "Engines Minimum Parse" testEnginesMinimumParse,
      testCase "Cargo Msrv And Ceilings" testCargoMsrvAndCeilings,
      testCase "Cargo Toml Probe Order" testCargoTomlProbeOrder,
      testCase "Cargo Policy Tag Floor Walker" testPolicyTagFloorWalker,
      testCase "cargoTargetCfg" testCargoTargetCfg,
      testCase "Cargo undecidable target tables" testCargoUndecidableTargets,
      testCase "Cargo condition forms" testCargoConditionForms,
      testCase "rustc evaluates conditions the same way" testCargoConditionReference,
      testGroup "Properties" [testProperty "conditions follow the rules of not, any and all" propConditionRules],
      testCase "Canonical Ebuild Revision" testCanonicalEbuildRevision,
      testCase "Go Lane Selection" testGoLaneSelection,
      testCase "Go Lane Collapse" testGoLaneCollapse,
      testCase "Lane Arch Allowlist" testLaneArchAllowlist,
      testCase "claude-agent-acp has no riscv lane" testClaudeAgentAcpLanes,
      testCase "Go Gap Lines" testGoGapLines,
      testCase "Go Strip And Parse List" testGoStripAndParseList,
      testCase "Go Mod Cache Concurrent Distinct Keys" testGoModCacheConcurrentDistinctKeys,
      testCase "Go Mod Cache Hit No Refetch" testGoModCacheHitNoRefetch
    ]

-- | PlanOps-driven go plan / probe workflows (multi-phase planning).
integrationTests :: TestTree
integrationTests =
  testGroup
    "Lanes"
    [ testCase "Go Plan Integration Mocked" testGoPlanIntegrationMocked,
      testCase "a Gentoo ebuild that is not UTF-8 is skipped" $
        testGentooFile (`BS.writeFile` "# \xFF\nKEYWORDS=\"~amd64\"\n") "Cannot decode byte '\\xff': Data.Text.Encoding: Invalid UTF-8 stream: invalid argument",
      testCase "a Gentoo ebuild that cannot be opened is skipped" $
        testGentooFile (\path -> BS.writeFile path "KEYWORDS=\"~amd64\"\n" >> setPermissions path emptyPermissions) "withBinaryFile: permission denied (Permission denied)",
      testCase "Go Mod Probe Early Exit Tip Fills All" testGoModProbeEarlyExitTipFillsAll,
      testCase "Go Mod Probe Early Exit Plain Older" testGoModProbeEarlyExitPlainOlder,
      testCase "Go Mod Probe Early Exit Matches Full Probe" testGoModProbeEarlyExitMatchesFullProbe,
      testCase "Go Mod Probe Early Exit Skips Unparseable Tip" testGoModProbeEarlyExitSkipsUnparseableTip,
      testCase "Go Plan Progress Coarse Steps" testGoPlanProgressCoarseSteps,
      testCase "Runtime Ceiling Discover Residual Empty Cache" testRuntimeCeilingDiscoverResidual
    ]

------------------------------------------------------------------------
-- Go tree-lane planner
------------------------------------------------------------------------

testGoTreeCeilings :: IO ()
testGoTreeCeilings = do
  let kwPlain = orFail (ebuildKeywords "KEYWORDS=\"amd64 ~arm64\"\n")
      kwTilde = orFail (ebuildKeywords "KEYWORDS=\"~amd64 ~arm64\"\n")
  assertTrue "bare amd64" (keywordsHasBare "amd64" kwPlain)
  assertTrue "not bare when tilde only" (not (keywordsHasBare "amd64" kwTilde))
  assertTrue "tilde or bare for ~amd64" (keywordsHasTildeOrBare "amd64" kwTilde)
  assertTrue "tilde or bare for bare" (keywordsHasTildeOrBare "amd64" kwPlain)
  assertTrue "live 9999" (isLiveRuntimeVersion (parseEbuildVersion "9999"))
  assertTrue "not live" (not (isLiveRuntimeVersion (parseEbuildVersion "1.26.3")))
  assertEq "live go ebuild" (Right Nothing) (parseRuntimeEbuildMeta "/x/go-9999.ebuild" "KEYWORDS=\"~amd64\"\n")
  let metas =
        [ RuntimeEbuildMeta (parseEbuildVersion "1.26.3") ["amd64", "arm64"],
          RuntimeEbuildMeta (parseEbuildVersion "1.26.4") ["~amd64", "~arm64"],
          RuntimeEbuildMeta (parseEbuildVersion "1.25.0") ["~amd64"]
        ]
      ceilings = computeCeilings "dev-lang/go" metas
  assertEq "amd64 plain" (Just (parseEbuildVersion "1.26.3")) (acPlain (Map.findWithDefault (ArchCeilings Nothing Nothing) "amd64" (rcByArch ceilings)))
  assertEq "amd64 tilde" (Just (parseEbuildVersion "1.26.4")) (acTilde (Map.findWithDefault (ArchCeilings Nothing Nothing) "amd64" (rcByArch ceilings)))
  assertEq "arm64 plain" (Just (parseEbuildVersion "1.26.3")) (acPlain (Map.findWithDefault (ArchCeilings Nothing Nothing) "arm64" (rcByArch ceilings)))
  assertEq "arm64 tilde" (Just (parseEbuildVersion "1.26.4")) (acTilde (Map.findWithDefault (ArchCeilings Nothing Nothing) "arm64" (rcByArch ceilings)))
  assertEq "empty ceilings" (emptyCeilings "dev-lang/go") (computeCeilings "dev-lang/go" [])

testMultiArchCeilings :: IO ()
testMultiArchCeilings = do
  let metas =
        [ RuntimeEbuildMeta (parseEbuildVersion "20.0.0") ["amd64", "~loong"],
          RuntimeEbuildMeta (parseEbuildVersion "22.0.0") ["~amd64", "~loong", "arm64"]
        ]
      ceilings = computeCeilings "net-libs/nodejs" metas
  assertTrue "has loong" (Map.member "loong" (rcByArch ceilings))
  assertTrue "has amd64" (Map.member "amd64" (rcByArch ceilings))
  assertTrue "has arm64" (Map.member "arm64" (rcByArch ceilings))
  assertEq
    "loong plain absent"
    Nothing
    (acPlain (rcByArch ceilings Map.! "loong"))
  assertEq
    "loong tilde"
    (Just (parseEbuildVersion "22.0.0"))
    (acTilde (rcByArch ceilings Map.! "loong"))
  assertEq
    "arm64 plain"
    (Just (parseEbuildVersion "22.0.0"))
    (acPlain (rcByArch ceilings Map.! "arm64"))

testTildeOnlyBunCeilings :: IO ()
testTildeOnlyBunCeilings = do
  let metas =
        [ RuntimeEbuildMeta (parseEbuildVersion "1.3.6") ["~amd64", "~arm64"]
        ]
      ceilings = computeCeilings "dev-lang/bun-bin" metas
      targets = selectAllLaneTargets ceilings []
  assertTrue "no plain amd64 ceiling" (isNothing (acPlain (rcByArch ceilings Map.! "amd64")))
  assertEq
    "tilde amd64 ceiling"
    (Just (parseEbuildVersion "1.3.6"))
    (acTilde (rcByArch ceilings Map.! "amd64"))
  -- Lanes exist for tilde only
  assertTrue
    "tilde lanes present"
    (any (\t -> ltLane t == LaneAmd64Tilde) targets)

testCandidateVersionFilter :: IO ()
testCandidateVersionFilter = do
  let local = [parseEbuildVersion "1.4.1"]
      upstream =
        [ parseEbuildVersion "1.4.0",
          parseEbuildVersion "1.4.1",
          parseEbuildVersion "1.5.0",
          parseEbuildVersion "1.6.0"
        ]
  case filterCandidateVersions local upstream of
    Left err -> do
      hPutStrLn stderr (T.unpack (planErrorMessage err))
      exitFailure
    Right cs -> do
      assertTrue "has local 1.4.1" (parseEbuildVersion "1.4.1" `elem` cs)
      assertTrue "has 1.5.0" (parseEbuildVersion "1.5.0" `elem` cs)
      assertTrue "has 1.6.0" (parseEbuildVersion "1.6.0" `elem` cs)
      assertTrue "no 1.4.0" (parseEbuildVersion "1.4.0" `notElem` cs)
  case filterCandidateVersions [] upstream of
    Left PlanNoNonLiveLocal -> pure ()
    Left other -> do
      hPutStrLn stderr ("expected PlanNoNonLiveLocal, got: " <> show other)
      exitFailure
    Right _ -> do
      hPutStrLn stderr "expected hard-fail for empty local"
      exitFailure

  -- Pretty-printers stay stable for known plan failure classes
  assertEq
    "zero planned PVs message"
    zeroPlannedPVsError
    (planErrorMessage PlanZeroPlannedPVs)
  assertTrue
    "no non-live local mentions first import"
    ("first import" `T.isInfixOf` planErrorMessage PlanNoNonLiveLocal)

testEnginesMinimumParse :: IO ()
testEnginesMinimumParse = do
  assertEq ">= form" (Just "20.19.0") (parseEnginesMinimum ">=20.19.0")
  assertEq "bare" (Just "1.3.6") (parseEnginesMinimum "1.3.6")
  assertEq "v prefix" (Just "1.2.3") (parseEnginesMinimum "v1.2.3")
  assertEq "caret" (Just "22.22.2") (parseEnginesMinimum "^22.22.2")
  assertEq
    "node-gyp disjunction"
    (Just "22.22.2")
    (parseEnginesMinimum "^22.22.2 || ^24.15.0 || >=26.0.0")
  assertEq "or lowest bound" (Just "18.0.0") (parseEnginesMinimum ">=18.0.0 || >=20.0.0")
  assertEq "star" Nothing (parseEnginesMinimum "*")
  assertEq "empty" Nothing (parseEnginesMinimum "")
  assertEq "hyphen range" Nothing (parseEnginesMinimum "1.0.0 - 2.0.0")
  assertEq "less-than" Nothing (parseEnginesMinimum "<20.0.0")

testCargoMsrvAndCeilings :: IO ()
testCargoMsrvAndCeilings = do
  assertEq "normalize short" (Just "1.91.0") (normalizeRustVersion "1.91")
  assertEq "normalize full" (Just "1.88.0") (normalizeRustVersion "1.88.0")
  assertEq
    "parse rust-version"
    (Right (Just "1.88.0"))
    (parseRustVersionField "[package]\nname = \"hk\"\nrust-version = \"1.88.0\"\n")
  assertEq
    "package precedes workspace.package"
    (Right (Just "1.91.0"))
    ( parseRustVersionField
        "[package]\nrust-version = \"1.91\"\n[workspace.package]\nrust-version = \"1.95\"\n"
    )
  assertEq
    "workspace.package used when package absent"
    (Right (Just "1.70.0"))
    ( parseRustVersionField
        "[workspace.package]\nrust-version = \"1.70\"\n"
    )
  assertEq
    "inheritance marker is absent not malformed"
    (Right Nothing)
    ( parseRustVersionField
        "[package]\nrust-version.workspace = true\n"
    )
  assertEq
    "wrong-table rust-version ignored"
    (Right Nothing)
    ( parseRustVersionField
        "[dependencies]\nrust-version = \"1.99\"\n"
    )
  assertEq
    "malformed TOML fails"
    True
    ( case parseRustVersionField "[[[ not toml" of
        Left _ -> True
        Right _ -> False
    )
  assertEq
    "malformed present value fails"
    True
    ( case parseRustVersionField "[package]\nrust-version = \"not-a-version\"\n" of
        Left _ -> True
        Right _ -> False
    )
  assertEq
    "numeric 1.100 > 1.99"
    (Just "1.100.0")
    (maxRustVersion "1.100" "1.99")
  assertEq
    "parse RUST_MIN_VER"
    (Right (Just "1.95.0"))
    (ebuildRustMinVer "RUST_MIN_VER=\"1.95.0\"\n")
  -- max(root missing, deps 1.90, donor 1.95) = 1.95
  assertEq
    "max deps vs donor"
    (Just "1.95.0")
    (combineMsrv Nothing (Just "1.90.0") (Just "1.95.0"))
  assertEq
    "max root over deps"
    (Just "1.92.0")
    (combineMsrv (Just "1.92") (Just "1.90.0") Nothing)
  assertEq
    "missing all hard-fail signal"
    Nothing
    (combineMsrv Nothing Nothing Nothing)
  -- U1 max: rust-bin ahead on plain amd64
  let rustCeil =
        RuntimeCeilings
          { rcAtom = "dev-lang/rust",
            rcByArch =
              Map.fromList
                [ ( "amd64",
                    ArchCeilings
                      { acPlain = Just (parseEbuildVersion "1.95.0"),
                        acTilde = Just (parseEbuildVersion "1.96.0")
                      }
                  )
                ]
          }
      binCeil =
        RuntimeCeilings
          { rcAtom = "dev-lang/rust-bin",
            rcByArch =
              Map.fromList
                [ ( "amd64",
                    ArchCeilings
                      { acPlain = Just (parseEbuildVersion "1.96.1"),
                        acTilde = Just (parseEbuildVersion "1.96.1")
                      }
                  )
                ]
          }
      merged = mergeCeilingsMax "dev-lang/rust|rust-bin" rustCeil binCeil
  assertEq "union atom" "dev-lang/rust|rust-bin" (rcAtom merged)
  assertEq
    "U1 max plain"
    (Just (parseEbuildVersion "1.96.1"))
    (acPlain (rcByArch merged Map.! "amd64"))
  assertEq
    "U1 max tilde"
    (Just (parseEbuildVersion "1.96.1"))
    (acTilde (rcByArch merged Map.! "amd64"))
  assertEq
    "lane label union"
    "(dev-lang/rust|rust-bin ~amd64)"
    (laneLabelWith "dev-lang/rust|rust-bin" LaneAmd64Tilde)
  -- rust-bin-style KEYWORDS with trailing shell comment must not invent arches
  let rustBinKw =
        orFail (ebuildKeywords "KEYWORDS=\"~amd64 ~arm64 ~x86\" # \"~mips ~sparc\"\n")
  assertTrue "has amd64" ("~amd64" `elem` rustBinKw || "amd64" `elem` rustBinKw)
  assertTrue "no hash token" ("#" `notElem` rustBinKw)
  assertTrue "no quoted mips" (not (any ("mips" `T.isInfixOf`) (filter (T.isPrefixOf "\"") rustBinKw)))
  assertEq
    "normalize rejects hash"
    Nothing
    (normalizeArchToken "#")
  assertEq
    "normalize rejects quote junk"
    Nothing
    (normalizeArchToken "x86\"")

testCargoTomlProbeOrder :: IO ()
testCargoTomlProbeOrder = do
  assertEq
    "package then lock then root"
    [Just "cli", Just "lock", Nothing]
    (orderedCargoTomlProbePaths (Just "cli") (Just "lock"))
  assertEq
    "effective package is lock when package unset"
    [Just "lock", Nothing]
    (orderedCargoTomlProbePaths Nothing (Just "lock"))
  assertEq
    "dedup identical package and lock"
    [Just "cli", Nothing]
    (orderedCargoTomlProbePaths (Just "cli") (Just "cli"))
  logRef <- newIORef ([] :: [Maybe FilePath])
  let fetch mSub = do
        modifyIORef' logRef (<> [mSub])
        pure FileMissing
  r <- probeDirectTagFloor (Just "cli") (Just "lock") fetch
  assertEq "all missing is absent" (Right Nothing) r
  got <- readIORef logRef
  assertEq "fetch order" [Just "cli", Just "lock", Nothing] got
  rFail <-
    probeDirectTagFloor Nothing Nothing $ \mSub ->
      pure $
        if isNothing mSub
          then FileFailed "boom"
          else FileMissing
  assertEq "fetch error fails closed" (Left "boom") rFail
  rParse <-
    probeDirectTagFloor (Just "cli") Nothing $ \mSub ->
      pure $
        case mSub of
          Just "cli" -> FileBody "[[[ not toml"
          _ -> FileBody "[package]\nrust-version = \"1.91\"\n"
  assertEq
    "parse error does not fall through"
    True
    ( case rParse of
        Left _ -> True
        Right _ -> False
    )
  rOk <-
    probeDirectTagFloor (Just "cli") Nothing $ \mSub ->
      pure $
        case mSub of
          Just "cli" -> FileMissing
          Nothing -> FileBody "[package]\nrust-version = \"1.91\"\n"
          _ -> FileMissing
  assertEq "fallback after missing" (Right (Just "1.91.0")) rOk

fetchMap :: [(Maybe FilePath, T.Text)] -> Maybe FilePath -> IO UpstreamFile
fetchMap xs k = pure $ maybe FileMissing FileBody (lookup k xs)

runFloor ::
  Maybe FilePath ->
  Maybe FilePath ->
  [(Maybe FilePath, T.Text)] ->
  IO TagFloorResult
runFloor pkg lock files =
  probePolicyTagFloor pkg lock Nothing (fetchMap files)

pkgToml :: T.Text -> T.Text -> T.Text
pkgToml name ver =
  "[package]\nname = \"" <> name <> "\"\nrust-version = \"" <> ver <> "\"\n"

testPolicyTagFloorWalker :: IO ()
testPolicyTagFloorWalker = do
  -- 1.2 inheritance
  inh <-
    runFloor
      (Just "cli")
      Nothing
      [ ( Just "cli",
          "[package]\nname = \"cli\"\nrust-version.workspace = true\n"
        ),
        ( Nothing,
          "[workspace]\nmembers = [\"cli\"]\n[workspace.package]\nrust-version = \"1.91\"\n"
        )
      ]
  case inh of
    TagFloorComplete (Just v) _ -> assertEq "resolved inheritance" "1.91.0" v
    other -> assertFailure ("inheritance: " <> show other)
  missingWs <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          "[package]\nname = \"p\"\nrust-version.workspace = true\n"
        )
      ]
  case missingWs of
    TagFloorIncomplete reasons _ ->
      assertTrue "missing workspace doc" (any ("workspace" `T.isInfixOf`) reasons)
    other -> assertFailure ("missing ws: " <> show other)
  escapeWs <-
    runFloor
      (Just "cli")
      Nothing
      [ ( Just "cli",
          "[package]\nname = \"cli\"\nworkspace = \"../..\"\nrust-version.workspace = true\n"
        )
      ]
  case escapeWs of
    TagFloorFailed err ->
      assertTrue "workspace escape names path" ("escapes" `T.isInfixOf` err)
    other -> assertFailure ("ws escape: " <> show other)
  sameFile <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          "[package]\nname = \"p\"\nrust-version = \"1.91\"\n[workspace.package]\nrust-version = \"1.95\"\n"
        )
      ]
  case sameFile of
    TagFloorComplete (Just v) _ ->
      assertEq "package field precedes workspace.package" "1.91.0" v
    other -> assertFailure ("same-file: " <> show other)
  -- 1.3 path closure
  usage <-
    runFloor
      (Just "cli")
      Nothing
      [ ( Just "cli",
          T.unlines
            [ "[package]",
              "name = \"usage\"",
              "rust-version = \"1.91\"",
              "[dependencies]",
              "usage-rs = { path = \"../usage-rs\" }",
              "lib = { path = \"../lib\" }",
              "usage-derive = { path = \"../derive\", optional = true }",
              "[features]",
              "default = [\"derive\"]",
              "derive = [\"dep:usage-derive\"]"
            ]
        ),
        (Just "usage-rs", pkgToml "usage-rs" "1.91"),
        (Just "lib", pkgToml "lib" "1.91"),
        (Just "derive", pkgToml "usage-derive" "1.91"),
        (Just "benches/shadows", pkgToml "shadows" "1.99"),
        (Just "xtask", pkgToml "xtask" "1.99")
      ]
  case usage of
    TagFloorComplete (Just v) prov -> do
      assertEq "usage-style floor" "1.91.0" v
      let paths = map fst prov
      assertTrue "includes cli" (any (("cli" `T.isInfixOf`) . T.pack) paths)
      assertTrue
        "excludes benches"
        (not (any (("benches" `T.isInfixOf`) . T.pack) paths))
      assertTrue
        "excludes xtask"
        (not (any (("xtask" `T.isInfixOf`) . T.pack) paths))
    other -> assertFailure ("usage: " <> show other)
  optOn <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[dependencies]",
              "extra = { path = \"extra\", optional = true }",
              "[features]",
              "default = [\"extra\"]",
              "extra = [\"dep:extra\"]"
            ]
        ),
        (Just "extra", pkgToml "extra" "1.92")
      ]
  case optOn of
    TagFloorComplete (Just v) _ ->
      assertEq "default-on optional raises" "1.92.0" v
    other -> assertFailure ("opt-on: " <> show other)
  wsDep <-
    runFloor
      (Just "cli")
      Nothing
      [ ( Just "cli",
          T.unlines
            [ "[package]",
              "name = \"cli\"",
              "rust-version = \"1.91\"",
              "[dependencies]",
              "lib = { workspace = true }"
            ]
        ),
        ( Nothing,
          T.unlines
            [ "[workspace]",
              "members = [\"cli\", \"lib\"]",
              "[workspace.dependencies]",
              "lib = { path = \"lib\" }"
            ]
        ),
        (Just "lib", pkgToml "lib" "1.93")
      ]
  case wsDep of
    TagFloorComplete (Just v) _ ->
      assertEq "workspace.dependencies path" "1.93.0" v
    other -> assertFailure ("ws dep: " <> show other)
  nsFeat <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"mise\"",
              "rust-version = \"1.85\"",
              "[dependencies]",
              "vfox = { path = \"crates/vfox\", default-features = false }",
              "[features]",
              "default = [\"native-tls\", \"vfox/vendored-lua\"]",
              "native-tls = []"
            ]
        ),
        ( Just "crates/vfox",
          T.unlines
            [ "[package]",
              "name = \"vfox\"",
              "rust-version = \"1.85\"",
              "[features]",
              "default = [\"vendored-lua\"]",
              "vendored-lua = [\"mlua/vendored\"]"
            ]
        )
      ]
  case nsFeat of
    TagFloorComplete (Just v) _ ->
      assertEq "mise-style namespaced feature completes" "1.85.0" v
    other -> assertFailure ("namespaced: " <> show other)
  usageNs <-
    runFloor
      (Just "cli")
      Nothing
      [ ( Just "cli",
          T.unlines
            [ "[package]",
              "name = \"usage-cli\"",
              "rust-version = \"1.91\"",
              "[dependencies]",
              "usage-rs = { path = \"../usage-rs\", features = [\"completions\"] }"
            ]
        ),
        ( Just "usage-rs",
          T.unlines
            [ "[package]",
              "name = \"usage-rs\"",
              "rust-version = \"1.91\"",
              "[dependencies]",
              "usage-argv = { path = \"../argv\" }",
              "usage-derive = { path = \"../derive\", optional = true }",
              "usage-test = { path = \"../test\", optional = true }",
              "[features]",
              "default = [\"spec\"]",
              "spec = [\"usage-argv/spec\", \"dep:usage-derive\"]",
              "completions = [\"spec\", \"usage-test?/completions\"]"
            ]
        ),
        (Just "argv", pkgToml "usage-argv" "1.91"),
        (Just "derive", pkgToml "usage-derive" "1.91"),
        (Just "test", pkgToml "usage-test" "1.99")
      ]
  case usageNs of
    TagFloorComplete (Just v) _ ->
      assertEq "usage-argv/spec completes; weak test does not raise" "1.91.0" v
    other -> assertFailure ("usage ns: " <> show other)
  weakNs <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[dependencies]",
              "extra = { path = \"extra\", optional = true }",
              "[features]",
              "default = [\"extra?/hot\"]"
            ]
        ),
        (Just "extra", pkgToml "extra" "1.99")
      ]
  case weakNs of
    TagFloorComplete (Just v) _ ->
      assertEq "weak namespaced does not enable optional" "1.91.0" v
    other -> assertFailure ("weak ns: " <> show other)
  depQ <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[features]",
              "default = [\"dep:foo?\"]"
            ]
        )
      ]
  case depQ of
    TagFloorIncomplete reasons _ ->
      assertTrue "dep:foo? unreadable" (any ("feature" `T.isInfixOf`) reasons)
    other -> assertFailure ("dep:foo?: " <> show other)
  devOnly <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[dev-dependencies]",
              "devcrate = { path = \"devcrate\" }"
            ]
        ),
        (Just "devcrate", pkgToml "devcrate" "1.99")
      ]
  case devOnly of
    TagFloorComplete (Just v) _ ->
      assertEq "dev-only excluded" "1.91.0" v
    other -> assertFailure ("dev-only: " <> show other)
  cycleR <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"a\"",
              "rust-version = \"1.80\"",
              "[dependencies]",
              "b = { path = \"b\" }"
            ]
        ),
        ( Just "b",
          T.unlines
            [ "[package]",
              "name = \"b\"",
              "rust-version = \"1.81\"",
              "[dependencies]",
              "a = { path = \"..\" }"
            ]
        )
      ]
  case cycleR of
    TagFloorComplete (Just v) _ -> assertEq "cycle max" "1.81.0" v
    other -> assertFailure ("cycle: " <> show other)
  missingPath <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[dependencies]",
              "gone = { path = \"gone\" }"
            ]
        )
      ]
  case missingPath of
    TagFloorIncomplete reasons _ ->
      assertTrue "in-tree missing" (any ("gone" `T.isInfixOf`) reasons)
    other -> assertFailure ("missing path: " <> show other)
  -- 1.4 targets
  winOnly <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[target.'cfg(windows)'.dependencies]",
              "wincrate = { path = \"wincrate\" }"
            ]
        ),
        (Just "wincrate", pkgToml "wincrate" "1.99")
      ]
  case winOnly of
    TagFloorComplete (Just v) _ ->
      assertEq "windows-only ignored" "1.91.0" v
    other -> assertFailure ("windows: " <> show other)
  watchedRaiseR <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[target.'cfg(target_os = \"macos\")'.dependencies]",
              "mac = { path = \"mac\" }"
            ]
        ),
        (Just "mac", pkgToml "mac" "1.95")
      ]
  case watchedRaiseR of
    TagFloorFailed err -> do
      assertTrue "names watched path" ("mac" `T.isInfixOf` err)
      assertTrue "names watched floor" ("1.95" `T.isInfixOf` err)
      assertTrue "names active floor" ("1.91" `T.isInfixOf` err)
    other -> assertFailure ("watched raise: " <> show other)
  watchedEq <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[target.'cfg(target_os = \"macos\")'.dependencies]",
              "mac = { path = \"mac\" }"
            ]
        ),
        (Just "mac", pkgToml "mac" "1.91")
      ]
  case watchedEq of
    TagFloorComplete (Just v) _ ->
      assertEq "watched equal succeeds" "1.91.0" v
    other -> assertFailure ("watched eq: " <> show other)
  unixInc <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[target.'cfg(unix)'.dependencies]",
              "unixc = { path = \"unixc\" }"
            ]
        ),
        (Just "unixc", pkgToml "unixc" "1.93")
      ]
  case unixInc of
    TagFloorComplete (Just v) _ ->
      assertEq "unix included" "1.93.0" v
    other -> assertFailure ("unix: " <> show other)
  unparsed <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[target.'cfg(weirdness)'.dependencies]",
              "x = { path = \"x\" }"
            ]
        ),
        (Just "x", pkgToml "x" "1.80")
      ]
  case unparsed of
    TagFloorIncomplete reasons _ ->
      assertEq "unparsed cfg" ["cannot evaluate cfg(weirdness) in Cargo.toml"] reasons
    other -> assertFailure ("unparsed: " <> show other)
  androidNot <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[target.'cfg(not(target_os = \"android\"))'.dependencies]",
              "tui = { path = \"tui\" }"
            ]
        ),
        (Just "tui", pkgToml "tui" "1.93")
      ]
  case androidNot of
    TagFloorComplete (Just v) _ ->
      assertEq "not-android is active linux" "1.93.0" v
    other -> assertFailure ("not-android: " <> show other)
  -- 1.5 escape, virtual, patch
  escapeDep <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[dependencies]",
              "out = { path = \"../out\" }"
            ]
        )
      ]
  case escapeDep of
    TagFloorFailed err ->
      assertTrue "escape names path" ("escapes" `T.isInfixOf` err)
    other -> assertFailure ("escape dep: " <> show other)
  virt <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          "[workspace]\nmembers = [\"cli\"]\n"
        )
      ]
  case virt of
    TagFloorFailed err ->
      assertTrue
        "virtual asks for subdirectory"
        ("subdirectory" `T.isInfixOf` err || "package" `T.isInfixOf` err)
    other -> assertFailure ("virtual: " <> show other)
  patchOk <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.80\"",
              "[patch.crates-io]",
              "foo = { path = \"vendor/foo\" }"
            ]
        ),
        (Just "vendor/foo", pkgToml "foo" "1.88")
      ]
  case patchOk of
    TagFloorComplete (Just v) _ ->
      assertEq "in-tree patch followed" "1.88.0" v
    other -> assertFailure ("patch: " <> show other)
  patchEsc <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.80\"",
              "[patch.crates-io]",
              "foo = { path = \"../escape\" }"
            ]
        )
      ]
  case patchEsc of
    TagFloorFailed err ->
      assertTrue "patch escape" ("escapes" `T.isInfixOf` err)
    other -> assertFailure ("patch escape: " <> show other)

-- | target_env and CPU target_arch floors, next to the 1.4 target-table cases.
testCargoTargetCfg :: IO ()
testCargoTargetCfg = do
  musl <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[target.'cfg(all(target_os = \"linux\", target_env = \"musl\"))'.dependencies]",
              "muslcrate = { path = \"muslcrate\" }"
            ]
        ),
        (Just "muslcrate", pkgToml "muslcrate" "1.99")
      ]
  case musl of
    TagFloorComplete (Just v) _ ->
      assertEq "musl-only path crate ignored" "1.91.0" v
    other -> assertFailure ("musl: " <> show other)
  gnu <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[target.'cfg(all(target_os = \"linux\", target_env = \"gnu\"))'.dependencies]",
              "gnucrate = { path = \"gnucrate\" }"
            ]
        ),
        (Just "gnucrate", pkgToml "gnucrate" "1.92")
      ]
  case gnu of
    TagFloorComplete (Just v) _ ->
      assertEq "gnu path crate is active on linux" "1.92.0" v
    other -> assertFailure ("gnu: " <> show other)
  msvc <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[target.'cfg(all(target_os = \"windows\", target_env = \"msvc\"))'.dependencies]",
              "msvccrate = { path = \"msvccrate\" }"
            ]
        ),
        (Just "msvccrate", pkgToml "msvccrate" "1.99")
      ]
  case msvc of
    TagFloorComplete (Just v) _ ->
      assertEq "msvc-only path crate ignored" "1.91.0" v
    other -> assertFailure ("msvc: " <> show other)
  sgx <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[target.'cfg(target_env = \"sgx\")'.dependencies]",
              "sgxcrate = { path = \"sgxcrate\" }"
            ]
        ),
        (Just "sgxcrate", pkgToml "sgxcrate" "1.99")
      ]
  case sgx of
    TagFloorComplete (Just v) _ ->
      assertEq "unknown target_env ignored" "1.91.0" v
    other -> assertFailure ("sgx: " <> show other)
  win7 <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[target.'cfg(all(windows, not(target_vendor = \"win7\")))'.dependencies]",
              "win7crate = { path = \"win7crate\" }"
            ]
        ),
        (Just "win7crate", pkgToml "win7crate" "1.99")
      ]
  case win7 of
    TagFloorComplete (Just v) _ ->
      assertEq "win7 vendor table ignored" "1.91.0" v
    other -> assertFailure ("win7: " <> show other)
  win7open <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[target.'cfg(not(target_vendor = \"win7\"))'.dependencies]",
              "opencrate = { path = \"opencrate\" }"
            ]
        ),
        (Just "opencrate", pkgToml "opencrate" "1.94")
      ]
  case win7open of
    TagFloorComplete (Just v) _ ->
      assertEq "non-win7 table is active" "1.94.0" v
    other -> assertFailure ("win7 open: " <> show other)
  apple <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.86\"",
              "[target.'cfg(target_vendor = \"apple\")'.dependencies]",
              "applecrate = { path = \"applecrate\" }"
            ]
        ),
        (Just "applecrate", pkgToml "applecrate" "1.99")
      ]
  case apple of
    TagFloorComplete (Just v) _ ->
      assertEq "apple vendor table ignored" "1.86.0" v
    other -> assertFailure ("apple: " <> show other)
  appleUnix <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.86\"",
              "[target.'cfg(all(unix, not(target_vendor = \"apple\")))'.dependencies]",
              "unixcrate = { path = \"unixcrate\" }"
            ]
        ),
        (Just "unixcrate", pkgToml "unixcrate" "1.94")
      ]
  case appleUnix of
    TagFloorComplete (Just v) _ ->
      assertEq "unix non-apple table is active" "1.94.0" v
    other -> assertFailure ("apple unix: " <> show other)
  vendorUnknown <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[target.'cfg(target_vendor = \"unknown\")'.dependencies]",
              "unk = { path = \"unk\" }"
            ]
        ),
        (Just "unk", pkgToml "unk" "1.99")
      ]
  case vendorUnknown of
    TagFloorComplete mFloor _ ->
      assertFailure
        ("target_vendor unknown selected as " <> show mFloor)
    TagFloorIncomplete reasons _ ->
      assertEq "unknown vendor unparsed" ["cannot evaluate cfg(target_vendor = \"unknown\") in Cargo.toml"] reasons
    other -> assertFailure ("target_vendor unknown: " <> show other)
  codex <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[target.'cfg(all(target_os = \"linux\", target_env = \"musl\", any(target_arch = \"x86_64\", target_arch = \"aarch64\")))'.dependencies]",
              "tikv-jemallocator = { path = \"jemalloc\" }"
            ]
        ),
        (Just "jemalloc", pkgToml "tikv-jemallocator" "1.99")
      ]
  case codex of
    TagFloorComplete (Just v) _ ->
      assertEq "codex musl allocator table ignored" "1.91.0" v
    other -> assertFailure ("codex musl: " <> show other)
  x64 <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[target.'cfg(target_arch = \"x86_64\")'.dependencies]",
              "archcrate = { path = \"archcrate\" }"
            ]
        ),
        (Just "archcrate", pkgToml "archcrate" "1.93")
      ]
  case x64 of
    TagFloorComplete (Just v) _ ->
      assertEq "x86_64 path crate raises the floor" "1.93.0" v
    other -> assertFailure ("x86_64: " <> show other)
  wasm <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[target.'cfg(target_arch = \"wasm32\")'.dependencies]",
              "wasmcrate = { path = \"wasmcrate\" }"
            ]
        ),
        (Just "wasmcrate", pkgToml "wasmcrate" "1.99")
      ]
  case wasm of
    TagFloorComplete (Just v) _ ->
      assertEq "wasm32-only path crate ignored" "1.91.0" v
    other -> assertFailure ("wasm32: " <> show other)
  nvptx <-
    runFloor
      Nothing
      Nothing
      [ ( Nothing,
          T.unlines
            [ "[package]",
              "name = \"root\"",
              "rust-version = \"1.91\"",
              "[target.'cfg(target_arch = \"nvptx64\")'.dependencies]",
              "nv = { path = \"nv\" }"
            ]
        ),
        (Just "nv", pkgToml "nv" "1.99")
      ]
  case nvptx of
    TagFloorComplete mFloor _ ->
      assertFailure
        ("nvptx64 selected as " <> show mFloor <> ", not requirement 0.0.0")
    TagFloorIncomplete reasons _ ->
      assertTrue "nvptx64 unparsed cfg" (any ("nvptx64" `T.isInfixOf`) reasons)
    other -> assertFailure ("nvptx64: " <> show other)

-- | A target table that cannot be evaluated matters only for local crates.
testCargoUndecidableTargets :: IO ()
testCargoUndecidableTargets = do
  let muslPointer = "cfg(all(target_env = \"musl\", target_pointer_width = \"64\"))"
      pointer = "cfg(target_pointer_width = \"64\")"
      -- A package at @cli/@ with one target table.
      cli target deps rest =
        ( Just "cli",
          T.unlines
            ( ["[package]", "name = \"cli\"", "rust-version = \"1.97\"", "[target.'" <> target <> "'.dependencies]"]
                <> deps
                <> rest
            )
        )
      workspace deps = (Nothing, T.unlines (["[workspace]", "members = [\"cli\"]", "[workspace.dependencies]"] <> deps))
      helper = (Just "helper", pkgToml "helper" "1.99")
      floorOf = runFloor (Just "cli") Nothing
      complete label expected files =
        floorOf files >>= \case
          TagFloorComplete got _ -> assertEq label (Just expected) got
          other -> assertFailure (label <> ": " <> show other)
      incomplete label expected files =
        floorOf files >>= \case
          TagFloorIncomplete reasons _ -> assertEq label [expected] reasons
          other -> assertFailure (label <> ": " <> show other)
  complete
    "mise's mimalloc table"
    "1.97.0"
    [cli muslPointer ["mimalloc = { version = \"0.1\", default-features = false }"] []]
  complete "git crate" "1.97.0" [cli pointer ["g = { git = \"https://example.org/g\" }"] []]
  incomplete
    "local crate"
    "cannot evaluate cfg(target_pointer_width = \"64\") in cli/Cargo.toml"
    [cli pointer ["helper = { path = \"../helper\" }"] [], helper]
  incomplete
    "local crate behind a target name"
    "cannot evaluate target x86_64-unknown-illumos in cli/Cargo.toml"
    [cli "x86_64-unknown-illumos" ["helper = { path = \"../helper\" }"] [], helper]
  complete "registry crate behind a target name" "1.97.0" [cli "x86_64-unknown-illumos" ["libc = \"0.2\""] []]
  incomplete
    "workspace dependency with a path"
    "cannot evaluate cfg(target_pointer_width = \"64\") in cli/Cargo.toml"
    [cli pointer ["helper = { workspace = true }"] [], workspace ["helper = { path = \"helper\" }"], helper]
  complete
    "workspace dependency from the registry"
    "1.97.0"
    [cli pointer ["libc = { workspace = true }"] [], workspace ["libc = \"0.2\""]]
  floorOf [cli pointer ["libc = { workspace = true }"] []] >>= \case
    TagFloorIncomplete [reason] _ ->
      assertTrue "workspace document missing" ("unknown workspace document" `T.isPrefixOf` reason)
    other -> assertFailure ("workspace document missing: " <> show other)
  complete
    "optional local crate that is not enabled"
    "1.97.0"
    [cli pointer ["helper = { path = \"../helper\", optional = true }"] [], helper]
  incomplete
    "optional local crate that is enabled"
    "cannot evaluate cfg(target_pointer_width = \"64\") in cli/Cargo.toml"
    [cli pointer ["helper = { path = \"../helper\", optional = true }"] ["[features]", "default = [\"dep:helper\"]"], helper]
  complete
    "registry crate patched to a local path is still walked"
    "1.99.0"
    [cli pointer ["helper = \"1\""] ["[patch.crates-io]", "helper = { path = \"../helper\" }"], helper]

-- | What the walk does with a crate that is reachable only through this
-- condition.
conditionClass :: T.Text -> IO T.Text
conditionClass condition =
  runFloor
    Nothing
    Nothing
    [ ( Nothing,
        T.unlines
          [ "[package]",
            "name = \"root\"",
            "rust-version = \"1.91\"",
            "[target.'" <> condition <> "'.dependencies]",
            "dep = { path = \"dep\" }"
          ]
      ),
      (Just "dep", pkgToml "dep" "1.99")
    ]
    >>= \case
      TagFloorComplete (Just "1.99.0") _ -> pure "active"
      TagFloorComplete (Just "1.91.0") _ -> pure "ignored"
      TagFloorFailed _ -> pure "watched"
      TagFloorIncomplete [reason] _
        | reason == "cannot evaluate " <> condition <> " in Cargo.toml" -> pure "refused"
      other -> assertFailure (T.unpack condition <> ": " <> show other)

-- | The class of a condition that holds or does not on Linux, macOS and BSD.
classOf :: Bool -> Bool -> Bool -> T.Text
classOf linux macos bsd
  | linux = "active"
  | macos || bsd = "watched"
  | otherwise = "ignored"

testCargoConditionForms :: IO ()
testCargoConditionForms = do
  let floorWith condition version =
        runFloor
          Nothing
          Nothing
          [ (Nothing, "[package]\nname = \"root\"\nrust-version = \"1.91\"\n[target.'" <> condition <> "'.dependencies]\ndep = { path = \"dep\" }\n"),
            (Just "dep", pkgToml "dep" version)
          ]
  floorWith "cfg(any(unix,))" "1.93" >>= \case
    TagFloorComplete floor' _ -> assertEq "comma at the end of the list" (Just "1.93.0") floor'
    other -> assertFailure ("comma at the end: " <> show other)
  floorWith "cfg(false)" "1.99" >>= \case
    TagFloorComplete floor' _ -> assertEq "condition that never holds" (Just "1.91.0") floor'
    other -> assertFailure ("cfg(false): " <> show other)
  assertEq "condition that always holds" "active" =<< conditionClass "cfg(true)"
  assertEq "comma after one negated condition" "ignored" =<< conditionClass "cfg(not(unix,))"

testCargoConditionReference :: IO ()
testCargoConditionReference = do
  rows <- referenceRows "cfg.tsv"
  assertTrue "has rows" (length rows > 60)
  for_ rows $ \case
    [condition, answers]
      | [linux, macos, bsd, _windows, _wasm] <- T.words answers ->
          assertEq (T.unpack condition) (if linux == "invalid" then "refused" else classOf (linux == "true") (macos == "true") (bsd == "true"))
            =<< conditionClass condition
    row -> assertFailure ("unexpected row: " <> show row)

-- | A condition, and whether it holds on Linux, macOS and BSD.
data Condition = Condition T.Text [Bool]
  deriving (Show)

instance Arbitrary Condition where
  arbitrary = scale (`div` 10) (sized condition)
    where
      condition size
        | size <= 0 = atom
        | otherwise = frequency [(1, atom), (3, combined (size `div` 2))]
      atom =
        elements
          [ Condition "true" [True, True, True],
            Condition "false" [False, False, False],
            Condition "unix" [True, True, True],
            Condition "windows" [False, False, False],
            Condition "target_os = \"linux\"" [True, False, False],
            Condition "target_os=\"macos\"" [False, True, False],
            Condition "target_os = \"freebsd\"" [False, False, True],
            Condition "target_env = \"gnu\"" [True, False, False]
          ]
      combined size = do
        (name, rule) <- elements [("not", map not . concat), ("any", columns or), ("all", columns and)]
        count <- if name == "not" then pure 1 else choose (0, 3)
        parts <- vectorOf count (condition size)
        spaces <- vectorOf 4 (elements ["", " "])
        comma <- if null parts then pure "" else elements ["", ",", ", "]
        let gap i = spaces !! i
            list = T.intercalate (gap 0 <> "," <> gap 1) [text | Condition text _ <- parts]
        pure (Condition (name <> "(" <> gap 2 <> list <> comma <> gap 3 <> ")") (rule [holds | Condition _ holds <- parts]))
      columns rule parts = [rule (map (!! i) parts) | i <- [0 .. 2]]

propConditionRules :: Property
propConditionRules = checkCoverage $ \(Condition text holds) ->
  cover 5 ("not(" `T.isInfixOf` text) "not"
    . cover 5 ("any(" `T.isInfixOf` text) "any"
    . cover 5 ("all(" `T.isInfixOf` text) "all"
    . cover 5 (any (`T.isInfixOf` text) [",)", ", )", ",  )"]) "comma at the end"
    . ioProperty
    $ do
      found <- conditionClass ("cfg(" <> text <> ")")
      pure $ case holds of
        [linux, macos, bsd] -> found === classOf linux macos bsd
        _ -> property False

testCanonicalEbuildRevision :: IO ()
testCanonicalEbuildRevision = do
  let mk v = InventoryFile (parseEbuildVersion v)
      files =
        [ mk "1.0.0-r2" "b.ebuild",
          mk "1.0.0" "a.ebuild",
          mk "1.0.0-r10" "c.ebuild",
          mk "9999" "live.ebuild",
          mk "2.0.0" "other.ebuild"
        ]
  case selectCanonicalSamePV (parseEbuildVersion "1.0.0") files of
    Right (Just f) -> assertEq "highest rev r10" "c.ebuild" (invPath f)
    other -> assertFailure ("expected r10, got " <> show other)
  case selectHighestNonLive files of
    Right (Just f) -> assertEq "highest non-live PV" "other.ebuild" (invPath f)
    other -> assertFailure ("expected 2.0.0, got " <> show other)
  case selectCanonicalSamePV (parseEbuildVersion "1.0.0") [mk "9999" "live.ebuild"] of
    Right Nothing -> pure ()
    other -> assertFailure ("live excluded, got " <> show other)
  case selectHighestNonLive [mk "1.0.0" "a.ebuild", mk "foo" "raw.ebuild"] of
    Left _ -> pure ()
    other -> assertFailure ("incomparable should fail, got " <> show other)

-- | Gentoo's nodejs also runs on riscv, which has no Claude CLI.
testClaudeAgentAcpLanes :: IO ()
testClaudeAgentAcpLanes = do
  let arches = lookupArches (PackageKey "dev-util/claude-agent-acp")
      node = Just (parseEbuildVersion "24.12.0")
      base = dualArchGoCeilings (Just "24.12.0") (Just "24.12.0")
      ceilings = base {rcByArch = Map.insert "riscv" (ArchCeilings node node) (rcByArch base)}
      plan = planFromTargetsWithAtomFor arches "net-libs/nodejs" (selectAllLaneTargetsFor arches ceilings [VersionCandidate (parseEbuildVersion "0.120.1") (Just "22")])
  assertTrue "nodejs has riscv" (any ((== "riscv") . liArch . ltLane) (selectAllLaneTargets ceilings []))
  assertEq "lanes" (Set.fromList ["amd64", "arm64"]) (Set.fromList (map (liArch . ltLane) (glpLanes plan)))
  assertEq "keywords" [["-*", "~amd64", "~arm64"]] (map peKeywords (glpEbuilds plan))

testLaneArchAllowlist :: IO ()
testLaneArchAllowlist = do
  let rustCeilings = dualArchGoCeilings (Just "1.80.0") (Just "1.85.0")
      -- amd64 ceilings stay high; arm64 is lower so a mid harvest would bind
      -- only if arm64 lanes participated.
      rustArmLower =
        let base = dualArchGoCeilings (Just "1.90.0") (Just "1.90.0")
            arm =
              ArchCeilings
                (Just (parseEbuildVersion "1.80.0"))
                (Just (parseEbuildVersion "1.81.0"))
         in base {rcByArch = Map.insert "arm64" arm (rcByArch base)}
      candidates =
        [ VersionCandidate (parseEbuildVersion "0.153.3") (Just "1.95.0"),
          VersionCandidate (parseEbuildVersion "0.50.0") (Just "1.80.0")
        ]
      lowCandidates =
        [ VersionCandidate (parseEbuildVersion "0.50.0") (Just "1.80.0")
        ]
  -- Codex: amd64-only, KEYWORDS -* ~amd64, no arm64 lanes.
  let codexTargets = selectAllLaneTargetsFor ["amd64"] rustCeilings lowCandidates
      codexPlan = planFromTargetsWithAtomFor ["amd64"] "dev-lang/rust|rust-bin" codexTargets
  assertEq "codex unique" 1 (length (glpUniquePVs codexPlan))
  assertTrue
    "no arm64 lane"
    (not (any (\t -> liArch (ltLane t) == "arm64") (glpLanes codexPlan)))
  case glpEbuilds codexPlan of
    [pe] -> assertEq "codex keywords" ["-*", "~amd64"] (peKeywords pe)
    other -> assertFailure ("codex ebuilds: " <> show other)
  assertEq
    "assemble allowlist"
    ["-*", "~amd64"]
    (assembleKeywordsFor ["amd64"] [LaneAmd64Plain, LaneAmd64Tilde])
  -- Harvest 1.85 vs amd64 1.90 succeeds; arm64 1.81 is not a selecting lane.
  let harvestPlan =
        planFromTargetsWithAtomFor
          ["amd64"]
          "dev-lang/rust|rust-bin"
          (selectAllLaneTargetsFor ["amd64"] rustArmLower lowCandidates)
  case harvestVsLaneCeiling harvestPlan (parseEbuildVersion "0.50.0") (Just "1.80.0") (Just "1.85.0") of
    Right () -> pure ()
    Left err -> assertFailure ("codex harvest should ignore arm64 ceiling: " <> T.unpack err)
  -- Same harvest against an unfiltered plan (arm64 1.81 binds) hard-fails.
  let fullPlan =
        planFromTargetsWithAtomFor
          []
          "dev-lang/rust|rust-bin"
          (selectAllLaneTargets rustArmLower lowCandidates)
  case harvestVsLaneCeiling fullPlan (parseEbuildVersion "0.50.0") (Just "1.80.0") (Just "1.85.0") of
    Left err ->
      assertTrue "names arm64 ceiling" ("1.81" `T.isInfixOf` err || "1.80" `T.isInfixOf` err)
    Right () -> assertFailure "expected harvest vs arm64 ceiling to fail"
  -- hk: every rust arch, no -* from the allowlist requirement.
  let hkTargets = selectAllLaneTargets rustCeilings lowCandidates
      hkPlan = planFromTargetsWithAtomFor [] "dev-lang/rust|rust-bin" hkTargets
  assertTrue
    "hk has arm64"
    (any (\t -> liArch (ltLane t) == "arm64") (glpLanes hkPlan))
  case glpEbuilds hkPlan of
    [pe] -> do
      assertTrue "hk has ~amd64" ("~amd64" `elem` peKeywords pe)
      assertTrue "hk has ~arm64" ("~arm64" `elem` peKeywords pe)
      assertTrue "hk no -*" ("-*" `notElem` peKeywords pe)
    other -> assertFailure ("hk ebuilds: " <> show other)
  -- silence unused
  assertEq "candidates kept" 2 (length candidates)

testGoLaneSelection :: IO ()
testGoLaneSelection = do
  let ceilings = dualArchGoCeilings (Just "1.26.3") (Just "1.26.5")
      candidates =
        [ VersionCandidate (parseEbuildVersion "0.82.0") (Just "1.26.3"),
          VersionCandidate (parseEbuildVersion "0.84.0") (Just "1.26.5"),
          VersionCandidate (parseEbuildVersion "0.85.0") Nothing
        ]
  assertEq
    "max under plain"
    (Just (parseEbuildVersion "0.82.0", "1.26.3"))
    (maxVersionUnder (parseEbuildVersion "1.26.3") candidates)
  assertEq
    "max under tilde"
    (Just (parseEbuildVersion "0.84.0", "1.26.5"))
    (maxVersionUnder (parseEbuildVersion "1.26.5") candidates)
  let targets = selectAllLaneTargets ceilings candidates
      plan = planFromTargets targets
  assertEq "two unique PVs" 2 (length (glpUniquePVs plan))
  case [ltPackagePV t | t <- targets, ltLane t == LaneAmd64Plain] of
    [Just pv] -> assertEq "plain lane" (parseEbuildVersion "0.82.0") pv
    other -> do
      hPutStrLn stderr $ "plain lane target: " <> show other
      exitFailure
  case [ltPackagePV t | t <- targets, ltLane t == LaneAmd64Tilde] of
    [Just pv] -> assertEq "tilde lane" (parseEbuildVersion "0.84.0") pv
    other -> do
      hPutStrLn stderr $ "tilde lane target: " <> show other
      exitFailure

testGoLaneCollapse :: IO ()
testGoLaneCollapse = do
  let allSame =
        [ LaneTarget LaneAmd64Plain (Just (parseEbuildVersion "1.26.5")) (Just (parseEbuildVersion "0.84.0")) (Just "1.26.5"),
          LaneTarget LaneAmd64Tilde (Just (parseEbuildVersion "1.26.5")) (Just (parseEbuildVersion "0.84.0")) (Just "1.26.5"),
          LaneTarget LaneArm64Plain (Just (parseEbuildVersion "1.26.5")) (Just (parseEbuildVersion "0.84.0")) (Just "1.26.5"),
          LaneTarget LaneArm64Tilde (Just (parseEbuildVersion "1.26.5")) (Just (parseEbuildVersion "0.84.0")) (Just "1.26.5")
        ]
      collapsed = collapsePlannedEbuilds allSame
  assertEq "single PV collapse" 1 (length collapsed)
  case collapsed of
    [pe] -> do
      assertEq "pv" (parseEbuildVersion "0.84.0") (pePV pe)
      assertEq "tilde dual keywords" ["~amd64", "~arm64"] (peKeywords pe)
      assertTrue "no bare amd64" ("amd64" `notElem` peKeywords pe)
      assertTrue "no bare arm64" ("arm64" `notElem` peKeywords pe)
    _ -> exitFailure
  let divergent =
        [ LaneTarget LaneAmd64Plain (Just (parseEbuildVersion "1.26.5")) (Just (parseEbuildVersion "0.84.0")) (Just "1.26.5"),
          LaneTarget LaneAmd64Tilde (Just (parseEbuildVersion "1.26.5")) (Just (parseEbuildVersion "0.84.0")) (Just "1.26.5"),
          LaneTarget LaneArm64Plain (Just (parseEbuildVersion "1.26.3")) (Just (parseEbuildVersion "0.82.0")) (Just "1.26.3"),
          LaneTarget LaneArm64Tilde (Just (parseEbuildVersion "1.26.3")) (Just (parseEbuildVersion "0.82.0")) (Just "1.26.3")
        ]
      divCollapsed = collapsePlannedEbuilds divergent
  assertEq "arch divergent count" 2 (length divCollapsed)
  case [pe | pe <- divCollapsed, pePV pe == parseEbuildVersion "0.84.0"] of
    [pe] -> do
      assertEq "0.84 ~amd64" ["~amd64"] (peKeywords pe)
      assertTrue "0.84 no arm64" ("arm64" `notElem` peKeywords pe)
      assertTrue "0.84 no ~arm64" ("~arm64" `notElem` peKeywords pe)
      assertTrue "0.84 no bare amd64" ("amd64" `notElem` peKeywords pe)
    other -> do
      hPutStrLn stderr $ "0.84 ebuild: " <> show other
      exitFailure
  case [pe | pe <- divCollapsed, pePV pe == parseEbuildVersion "0.82.0"] of
    [pe] -> do
      assertEq "0.82 ~arm64" ["~arm64"] (peKeywords pe)
      assertTrue "0.82 no amd64" ("amd64" `notElem` peKeywords pe)
      assertTrue "0.82 no bare arm64" ("arm64" `notElem` peKeywords pe)
    other -> do
      hPutStrLn stderr $ "0.82 ebuild: " <> show other
      exitFailure
  -- Tilde-only: only amd64 tilde lane targets PV
  let tildeOnly =
        [ LaneTarget LaneAmd64Tilde (Just (parseEbuildVersion "1.26.5")) (Just (parseEbuildVersion "0.84.0")) (Just "1.26.5")
        ]
  case collapsePlannedEbuilds tildeOnly of
    [pe] -> assertEq "tilde-only keywords" ["~amd64"] (peKeywords pe)
    other -> do
      hPutStrLn stderr $ "tilde-only ebuild: " <> show other
      exitFailure
  -- Staggered plain vs tilde: plain amd64 → 0.75; tilde amd64 + both arm64 → 0.82
  let staggered =
        [ LaneTarget LaneAmd64Plain (Just (parseEbuildVersion "1.26.3")) (Just (parseEbuildVersion "0.75.0")) (Just "1.26.3"),
          LaneTarget LaneAmd64Tilde (Just (parseEbuildVersion "1.26.5")) (Just (parseEbuildVersion "0.82.0")) (Just "1.26.5"),
          LaneTarget LaneArm64Plain (Just (parseEbuildVersion "1.26.5")) (Just (parseEbuildVersion "0.82.0")) (Just "1.26.5"),
          LaneTarget LaneArm64Tilde (Just (parseEbuildVersion "1.26.5")) (Just (parseEbuildVersion "0.82.0")) (Just "1.26.5")
        ]
      stagCollapsed = collapsePlannedEbuilds staggered
  assertEq "staggered count" 2 (length stagCollapsed)
  case [pe | pe <- stagCollapsed, pePV pe == parseEbuildVersion "0.75.0"] of
    [pe] -> assertEq "0.75 ~amd64 only" ["~amd64"] (peKeywords pe)
    other -> do
      hPutStrLn stderr $ "0.75 ebuild: " <> show other
      exitFailure
  case [pe | pe <- stagCollapsed, pePV pe == parseEbuildVersion "0.82.0"] of
    [pe] -> assertEq "0.82 ~amd64 + ~arm64" ["~amd64", "~arm64"] (peKeywords pe)
    other -> do
      hPutStrLn stderr $ "0.82 staggered ebuild: " <> show other
      exitFailure
  let fourDistinct =
        [ LaneTarget LaneAmd64Plain Nothing (Just (parseEbuildVersion "0.80.0")) (Just "1.0"),
          LaneTarget LaneAmd64Tilde Nothing (Just (parseEbuildVersion "0.81.0")) (Just "1.0"),
          LaneTarget LaneArm64Plain Nothing (Just (parseEbuildVersion "0.82.0")) (Just "1.0"),
          LaneTarget LaneArm64Tilde Nothing (Just (parseEbuildVersion "0.83.0")) (Just "1.0")
        ]
  assertEq "four ebuilds" 4 (length (collapsePlannedEbuilds fourDistinct))
  case collapsePlannedEbuilds fourDistinct of
    pes ->
      assertEq
        "four keywords always tilde by arch membership"
        [ ["~amd64"],
          ["~amd64"],
          ["~arm64"],
          ["~arm64"]
        ]
        (map peKeywords (sortByPv pes))
  let plan = planFromTargets allSame
      locals = [parseEbuildVersion "0.80.0", parseEbuildVersion "0.82.0"]
  assertEq "missing target" [parseEbuildVersion "0.84.0"] (missingTargets locals plan)
  assertEq
    "extras"
    [parseEbuildVersion "0.80.0", parseEbuildVersion "0.82.0"]
    (extrasToDelete locals plan)
  assertTrue "needs work" (planNeedsWork locals [] plan)
  assertTrue "satisfied" (not (planNeedsWork [parseEbuildVersion "0.84.0"] [] plan))
  where
    sortByPv =
      sortBy
        ( \a b ->
            case comparePV (pePV a) (pePV b) of
              Just o -> o
              Nothing -> compare (show (pePV a)) (show (pePV b))
        )

testGoGapLines :: IO ()
testGoGapLines = do
  assertEq
    "labels"
    "(dev-lang/go amd64)"
    (laneLabel LaneAmd64Plain)
  assertEq
    "tilde label"
    "(dev-lang/go ~amd64)"
    (laneLabel LaneAmd64Tilde)
  let planSplit =
        planFromTargets
          [ LaneTarget LaneAmd64Plain (Just (parseEbuildVersion "1.26.3")) (Just (parseEbuildVersion "0.82.0")) (Just "1.26.3"),
            LaneTarget LaneAmd64Tilde (Just (parseEbuildVersion "1.26.5")) (Just (parseEbuildVersion "0.84.0")) (Just "1.26.5")
          ]
      locals1 = [parseEbuildVersion "0.80.0"]
      needs = [parseEbuildVersion "0.82.0", parseEbuildVersion "0.84.0"]
      linesSplit = buildGapLines locals1 needs planSplit
  assertEq "split line count" 2 (length linesSplit)
  assertTrue
    "split from 0.80"
    (all (\g -> glFrom g == parseEbuildVersion "0.80.0") linesSplit)
  assertTrue
    "has 0.82"
    (any (\g -> glTo g == parseEbuildVersion "0.82.0") linesSplit)
  assertTrue
    "has 0.84"
    (any (\g -> glTo g == parseEbuildVersion "0.84.0") linesSplit)
  let planConverge =
        planFromTargets
          [ LaneTarget LaneAmd64Plain (Just (parseEbuildVersion "1.26.5")) (Just (parseEbuildVersion "0.84.0")) (Just "1.26.5"),
            LaneTarget LaneAmd64Tilde (Just (parseEbuildVersion "1.26.5")) (Just (parseEbuildVersion "0.84.0")) (Just "1.26.5")
          ]
      locals2 = [parseEbuildVersion "0.80.0", parseEbuildVersion "0.82.0"]
      linesConv = buildGapLines locals2 [parseEbuildVersion "0.84.0"] planConverge
  assertEq "converge line count" 2 (length linesConv)
  assertTrue
    "converge has 0.80"
    (any (\g -> glFrom g == parseEbuildVersion "0.80.0") linesConv)
  assertTrue
    "converge has 0.82"
    (any (\g -> glFrom g == parseEbuildVersion "0.82.0") linesConv)
  assertTrue
    "converge to 0.84"
    (all (\g -> glTo g == parseEbuildVersion "0.84.0") linesConv)

testGoStripAndParseList :: IO ()
testGoStripAndParseList = do
  case stripAndParse "v" "v0.80.0" of
    Right v -> assertEq "prefix v" (parseEbuildVersion "0.80.0") v
    Left err -> do
      hPutStrLn stderr (T.unpack err)
      exitFailure
  case stripAndParse "bun-v" "bun-v1.2.3" of
    Right v -> assertEq "bun prefix" (parseEbuildVersion "1.2.3") v
    Left err -> do
      hPutStrLn stderr (T.unpack err)
      exitFailure
  -- Empty prefix leaves the tag unchanged.
  case stripAndParse "" "1.2.3" of
    Right v -> assertEq "empty prefix" (parseEbuildVersion "1.2.3") v
    Left err -> do
      hPutStrLn stderr (T.unpack err)
      exitFailure
  -- Non-matching prefix still returns the original tag body (no strip).
  case stripAndParse "v" "release-1.0.0" of
    Right v -> assertEq "non-matching tag" (parseEbuildVersion "release-1.0.0") v
    Left err -> do
      hPutStrLn stderr (T.unpack err)
      exitFailure
  case stripAndParse "v" "v" of
    Left msg ->
      assertTrue
        "empty after strip"
        ("empty version after stripping" `T.isInfixOf` msg)
    Right v -> do
      hPutStrLn stderr $ "expected Left for empty strip, got " <> show v
      exitFailure
  case stripAndParse "v" "vnot-numeric" of
    Right (Raw t) -> assertEq "bad version becomes Raw" "not-numeric" t
    other -> do
      hPutStrLn stderr $ "expected Raw version, got " <> show other
      exitFailure
  case stripAndParse "v" "v2.0.0-r1" of
    Right v -> assertEq "revision tag" (Numeric [2, 0, 0] (Just 1)) v
    Left err -> do
      hPutStrLn stderr (T.unpack err)
      exitFailure

-- | Planning reads only the tree it is given. A second, newer tree (standing
-- in for the host's) never raises the Go ceilings.
testCeilingsIgnoreHostTree :: IO ()
testCeilingsIgnoreHostTree =
  withSystemTempDirectory "mndz-host-tree-" $ \tmp -> do
    let managed = tmp </> "managed-gentoo"
        host = tmp </> "host-gentoo"
        writeGo root pv kw = do
          let dir = root </> "dev-lang" </> "go"
          createDirectoryIfMissing True dir
          TIO.writeFile (dir </> ("go-" <> pv <> ".ebuild")) ("KEYWORDS=\"" <> kw <> "\"\n")
    writeGo managed "1.26.3" "amd64 arm64"
    writeGo managed "1.26.5" "~amd64 ~arm64"
    writeGo host "1.30.0" "amd64 arm64"
    budget <- newWorkBudget 2
    ceilingsCache <- newMVar Nothing
    let planOps =
          PlanOps
            { poGentooTree = managed,
              poReleases = fullyReleased,
              poListVersions = listTagged $ \_ ->
                pure $
                  Right
                    [ parseEbuildVersion "0.90.0",
                      parseEbuildVersion "0.84.0"
                    ],
              poFetchGoMod = \key ->
                pure . FileBody $
                  case gmkTag key of
                    "v0.90.0" -> "module x\ngo 1.30.0\n"
                    "v0.84.0" -> "module x\ngo 1.26.5\n"
                    _ -> "module x\n",
              poWorkBudget = budget,
              poUnreadableLocalFails = True,
              poOnSkippedEbuilds = \_ -> pure (),
              poCeilingsCache = ceilingsCache
            }
    plan <-
      assertRight "plan go package"
        =<< planGoPackage planOps (GitHub "o" "r" "v") Nothing
    assertEq "managed tree bounds the plan" [parseEbuildVersion "0.84.0"] (glpUniquePVs plan)
    cached <- readMVar ceilingsCache
    assertEq
      "ceilings from the managed tree"
      (Just (Just (parseEbuildVersion "1.26.3")))
      (acPlain . Map.findWithDefault (ArchCeilings Nothing Nothing) "amd64" . rcByArch <$> cached)

-- | Write an ebuild that is left out for the given reason.
testGentooFile :: (FilePath -> IO ()) -> T.Text -> IO ()
testGentooFile write reason =
  withSystemTempDirectory "om-gentoo-file-" $ \gentoo -> do
    let goDir = gentoo </> "dev-lang" </> "go"
        only = Just (parseEbuildVersion "1.26.3")
    createDirectoryIfMissing True goDir
    BS.writeFile (goDir </> "go-1.26.3.ebuild") (encodeUtf8 "# für alle\nKEYWORDS=\"amd64\"\n")
    write (goDir </> "go-1.27.0.ebuild")
    (skipped, ceilings) <- assertRight "ceilings" =<< discoverGoCeilingsWith gentoo
    assertEq "the other version counts" (Just (ArchCeilings only only)) (Map.lookup "amd64" (rcByArch ceilings))
    warnings <- newIORef []
    report <- newSkippedEbuildReport (\w -> modifyIORef' warnings (<> [w]))
    report skipped >> report skipped
    assertEq "one warning" ["skipped a Gentoo ebuild: dev-lang/go-1.27.0.ebuild: " <> reason] =<< readIORef warnings

testGoPlanIntegrationMocked :: IO ()
testGoPlanIntegrationMocked = do
  withSystemTempDirectory "mndz-go-tree-" $ \tmp -> do
    let gentoo = tmp </> "gentoo"
        goDir = gentoo </> "dev-lang" </> "go"
    createDirectoryIfMissing True goDir
    TIO.writeFile
      (goDir </> "go-1.26.3.ebuild")
      "KEYWORDS=\"amd64 arm64\"\n"
    TIO.writeFile
      (goDir </> "go-1.26.5.ebuild")
      "KEYWORDS=\"~amd64 ~arm64\"\n"
    TIO.writeFile
      (goDir </> "go-9999.ebuild")
      "KEYWORDS=\"~amd64\"\n"
    (_, ceilings) <-
      assertRight "discover ceilings"
        =<< discoverGoCeilingsWith gentoo
    assertEq
      "mock plain"
      (Just (parseEbuildVersion "1.26.3"))
      (acPlain (Map.findWithDefault (ArchCeilings Nothing Nothing) "amd64" (rcByArch ceilings)))
    assertEq
      "mock tilde"
      (Just (parseEbuildVersion "1.26.5"))
      (acTilde (Map.findWithDefault (ArchCeilings Nothing Nothing) "amd64" (rcByArch ceilings)))
    budget <- newWorkBudget 2
    ceilingsCache <- newMVar Nothing
    let planOps =
          PlanOps
            { poGentooTree = gentoo,
              -- Newest-first (production listGitHubVersionsWith order).
              poReleases = fullyReleased,
              poListVersions = listTagged $ \_ ->
                pure $
                  Right
                    [ parseEbuildVersion "0.84.0",
                      parseEbuildVersion "0.82.0"
                    ],
              poFetchGoMod = \key ->
                pure $
                  FileBody $
                    case gmkTag key of
                      "v0.82.0" -> "module x\ngo 1.26.3\n"
                      "v0.84.0" -> "module x\ngo 1.26.5\n"
                      _ -> "module x\n",
              poWorkBudget = budget,
              poUnreadableLocalFails = True,
              poOnSkippedEbuilds = \_ -> pure (),
              poCeilingsCache = ceilingsCache
            }
    plan <-
      assertRight "plan go package"
        =<< planGoPackage planOps (GitHub "o" "r" "v") Nothing
    assertEq "planned unique" 2 (length (glpUniquePVs plan))
    assertTrue
      "has 0.82"
      (parseEbuildVersion "0.82.0" `elem` glpUniquePVs plan)
    assertTrue
      "has 0.84"
      (parseEbuildVersion "0.84.0" `elem` glpUniquePVs plan)
    -- Any lane membership → tilde KEYWORDS only (plain still selects PV/arches)
    case [pe | pe <- glpEbuilds plan, pePV pe == parseEbuildVersion "0.82.0"] of
      [pe] -> assertEq "0.82 plain dual tilde" ["~amd64", "~arm64"] (peKeywords pe)
      other -> do
        hPutStrLn stderr $ "plan 0.82 ebuild: " <> show other
        exitFailure
    case [pe | pe <- glpEbuilds plan, pePV pe == parseEbuildVersion "0.84.0"] of
      [pe] -> assertEq "0.84 tilde dual" ["~amd64", "~arm64"] (peKeywords pe)
      other -> do
        hPutStrLn stderr $ "plan 0.84 ebuild: " <> show other
        exitFailure

------------------------------------------------------------------------
-- go.mod probe early exit
------------------------------------------------------------------------

-- | Shared ceilings: plain 1.26.3, tilde 1.26.5 (both arches).
earlyExitCeilings :: RuntimeCeilings
earlyExitCeilings = dualArchGoCeilings (Just "1.26.3") (Just "1.26.5")

-- | Mock plan ops that record go.mod fetch tags (newest-first version list).

-- | Mock plan ops that record go.mod fetch tags (newest-first version list).
mkEarlyExitPlanOps ::
  [EbuildVersion] ->
  (T.Text -> UpstreamFile) ->
  IO (PlanOps, IORef [T.Text])
mkEarlyExitPlanOps versions fetchBody = do
  budget <- newWorkBudget 2
  ceilingsCache <- newMVar (Just earlyExitCeilings)
  fetchTags <- newIORef ([] :: [T.Text])
  let planOps =
        PlanOps
          { poGentooTree = "/nonexistent/gentoo-tree",
            poListVersions = listTagged (\_ -> pure (Right versions)),
            poReleases = fullyReleased,
            poFetchGoMod = \key -> do
              atomicModifyIORef' fetchTags (\ts -> (gmkTag key : ts, ()))
              pure (fetchBody (gmkTag key)),
            poWorkBudget = budget,
            poUnreadableLocalFails = True,
            poOnSkippedEbuilds = \_ -> pure (),
            poCeilingsCache = ceilingsCache
          }
  pure (planOps, fetchTags)

lanePV :: RuntimeLanePlan -> LaneId -> Maybe EbuildVersion
lanePV plan lid =
  case [ltPackagePV t | t <- glpLanes plan, ltLane t == lid] of
    (m : _) -> m
    [] -> Nothing

-- | Tip go_req under every ceiling → one go.mod fetch; all lanes tip.

-- | Tip go_req under every ceiling → one go.mod fetch; all lanes tip.
testGoModProbeEarlyExitTipFillsAll :: IO ()
testGoModProbeEarlyExitTipFillsAll = do
  let versions =
        [ parseEbuildVersion "0.90.0",
          parseEbuildVersion "0.84.0",
          parseEbuildVersion "0.82.0"
        ]
      fetchBody = \case
        "v0.90.0" -> FileBody "module x\ngo 1.26.3\n"
        "v0.84.0" -> FileBody "module x\ngo 1.26.5\n"
        "v0.82.0" -> FileBody "module x\ngo 1.26.3\n"
        _ -> FileMissing
  (planOps, fetchTags) <- mkEarlyExitPlanOps versions fetchBody
  plan <-
    assertRight "tip fills all"
      =<< planGoPackage planOps (GitHub "o" "r" "v") Nothing
  tags <- reverse <$> readIORef fetchTags
  assertEq "only tip probed" ["v0.90.0"] tags
  assertEq "unique tip" [parseEbuildVersion "0.90.0"] (glpUniquePVs plan)
  assertEq
    "plain tip"
    (Just (parseEbuildVersion "0.90.0"))
    (lanePV plan LaneAmd64Plain)
  assertEq
    "tilde tip"
    (Just (parseEbuildVersion "0.90.0"))
    (lanePV plan LaneAmd64Tilde)

-- | Tilde takes newer PV; plain needs older; no probes older than plain target.

-- | Tilde takes newer PV; plain needs older; no probes older than plain target.
testGoModProbeEarlyExitPlainOlder :: IO ()
testGoModProbeEarlyExitPlainOlder = do
  let versions =
        [ parseEbuildVersion "0.86.0",
          parseEbuildVersion "0.84.0",
          parseEbuildVersion "0.82.0",
          parseEbuildVersion "0.80.0"
        ]
      fetchBody = \case
        "v0.86.0" -> FileBody "module x\ngo 1.26.5\n"
        "v0.84.0" -> FileBody "module x\ngo 1.26.4\n"
        "v0.82.0" -> FileBody "module x\ngo 1.26.3\n"
        "v0.80.0" -> FileBody "module x\ngo 1.26.0\n"
        _ -> FileMissing
  (planOps, fetchTags) <- mkEarlyExitPlanOps versions fetchBody
  plan <-
    assertRight "plain older"
      =<< planGoPackage planOps (GitHub "o" "r" "v") Nothing
  tags <- reverse <$> readIORef fetchTags
  assertEq
    "stop after plain filled"
    ["v0.86.0", "v0.84.0", "v0.82.0"]
    tags
  assertTrue "did not probe older than plain" ("v0.80.0" `notElem` tags)
  assertEq
    "tilde 0.86"
    (Just (parseEbuildVersion "0.86.0"))
    (lanePV plan LaneAmd64Tilde)
  assertEq
    "plain 0.82"
    (Just (parseEbuildVersion "0.82.0"))
    (lanePV plan LaneAmd64Plain)

-- | Early-exit lane targets equal full-probe + selectAllLaneTargets.

-- | Early-exit lane targets equal full-probe + selectAllLaneTargets.
testGoModProbeEarlyExitMatchesFullProbe :: IO ()
testGoModProbeEarlyExitMatchesFullProbe = do
  let versions =
        [ parseEbuildVersion "0.86.0",
          parseEbuildVersion "0.84.0",
          parseEbuildVersion "0.82.0",
          parseEbuildVersion "0.80.0"
        ]
      goReqFor = \case
        "v0.86.0" -> Just "1.26.5"
        "v0.84.0" -> Just "1.26.4"
        "v0.82.0" -> Just "1.26.3"
        "v0.80.0" -> Just "1.26.0"
        _ -> Nothing
      fetchBody tag =
        case goReqFor tag of
          Just req -> FileBody ("module x\ngo " <> req <> "\n")
          Nothing -> FileMissing
      fullCandidates =
        [ VersionCandidate
            { vcPV = pv,
              vcGoReq = goReqFor ("v" <> renderPVNoRev pv)
            }
        | pv <- versions
        ]
      expectedTargets = selectAllLaneTargets earlyExitCeilings fullCandidates
  (planOps, _) <- mkEarlyExitPlanOps versions fetchBody
  plan <-
    assertRight "early exit matches full"
      =<< planGoPackage planOps (GitHub "o" "r" "v") Nothing
  assertEq
    "lane targets match full probe"
    expectedTargets
    (glpLanes plan)

-- | Unparseable tip is skipped; older parseable version used.

-- | Unparseable tip is skipped; older parseable version used.
testGoModProbeEarlyExitSkipsUnparseableTip :: IO ()
testGoModProbeEarlyExitSkipsUnparseableTip = do
  let versions =
        [ parseEbuildVersion "0.90.0",
          parseEbuildVersion "0.84.0",
          parseEbuildVersion "0.82.0"
        ]
      fetchBody = \case
        "v0.90.0" -> FileBody "module x\n" -- no go directive
        "v0.84.0" -> FileBody "module x\ngo 1.26.3\n"
        "v0.82.0" -> FileBody "module x\ngo 1.26.3\n"
        _ -> FileMissing
  (planOps, fetchTags) <- mkEarlyExitPlanOps versions fetchBody
  plan <-
    assertRight "skip unparseable tip"
      =<< planGoPackage planOps (GitHub "o" "r" "v") Nothing
  tags <- reverse <$> readIORef fetchTags
  assertTrue "probed tip" ("v0.90.0" `elem` tags)
  assertTrue "probed next" ("v0.84.0" `elem` tags)
  assertEq
    "only tip then fill"
    ["v0.90.0", "v0.84.0"]
    tags
  assertEq "unique 0.84" [parseEbuildVersion "0.84.0"] (glpUniquePVs plan)
  assertEq
    "plain 0.84"
    (Just (parseEbuildVersion "0.84.0"))
    (lanePV plan LaneAmd64Plain)

-- | Progress reports three coarse steps; probe done once.

-- | Progress reports three coarse steps; probe done once.
testGoPlanProgressCoarseSteps :: IO ()
testGoPlanProgressCoarseSteps = do
  let versions =
        [ parseEbuildVersion "0.90.0",
          parseEbuildVersion "0.84.0",
          parseEbuildVersion "0.82.0"
        ]
      fetchBody = \case
        "v0.90.0" -> FileBody "module x\ngo 1.26.3\n"
        tag -> FileBody ("module x\ngo 1.26.5\n" <> tag)
  (planOps, _) <- mkEarlyExitPlanOps versions fetchBody
  events <- newIORef ([] :: [T.Text])
  listCount <- newIORef (0 :: Int)
  probeCount <- newIORef (0 :: Int)
  let logEv e = atomicModifyIORef' events (\es -> (e : es, ()))
      progress =
        PlanProgress
          { ppOnCeilingsStart = logEv "ceilings-start",
            ppOnCeilingsDone = logEv "ceilings-done",
            ppOnListStart = logEv "list-start",
            ppOnListDone = \n -> do
              writeIORef listCount n
              logEv "list-done",
            ppOnProbeStart = logEv "probe-start",
            ppOnProbeDone = do
              atomicModifyIORef' probeCount (\c -> (c + 1, ()))
              logEv "probe-done",
            ppOnUpstreamTags = \_ -> pure (),
            ppOnUnreadable = \_ -> pure (),
            ppOnRequirement = \_ _ -> pure ()
          }
  _ <-
    assertRight "plan with progress"
      =<< planGoPackageWithProgress planOps progress (GitHub "o" "r" "v") Nothing
  evs <- reverse <$> readIORef events
  nList <- readIORef listCount
  nProbe <- readIORef probeCount
  assertEq
    "coarse event order"
    [ "ceilings-start",
      "ceilings-done",
      "list-start",
      "list-done",
      "probe-start",
      "probe-done"
    ]
    evs
  assertEq "list reports version count" 3 nList
  assertEq "probe done once" 1 nProbe
  -- Hooks optional path still works.
  _ <-
    assertRight "noop progress"
      =<< planGoPackageWithProgress
        planOps
        noopPlanProgress
        (GitHub "o" "r" "v")
        Nothing
  pure ()

------------------------------------------------------------------------
-- Richer activity progress / work budget / go.mod cache
------------------------------------------------------------------------

testGoModCacheConcurrentDistinctKeys :: IO ()
testGoModCacheConcurrentDistinctKeys = do
  inFlight <- newIORef (0 :: Int)
  maxSeen <- newIORef (0 :: Int)
  fetchCount <- newIORef (0 :: Int)
  let base key = do
        atomicModifyIORef' fetchCount (\n -> (n + 1, ()))
        cur <-
          atomicModifyIORef' inFlight $ \n ->
            let n' = n + 1 in (n', n')
        atomicModifyIORef' maxSeen $ \m -> (max m cur, ())
        threadDelay 40_000
        atomicModifyIORef' inFlight $ \n -> (n - 1, ())
        pure (FileBody ("body-" <> gmkTag key))
  cached <- withGoModCache base
  let keys =
        [ GoModKey "o" "r" "v1" Nothing,
          GoModKey "o" "r" "v2" Nothing,
          GoModKey "o" "r" "v3" Nothing,
          GoModKey "o" "r" "v4" Nothing
        ]
  results <- mapConcurrently cached keys
  peak <- readIORef maxSeen
  fetches <- readIORef fetchCount
  assertEq "four results" 4 (length results)
  assertTrue "distinct keys overlap" (peak > 1)
  assertEq "one fetch per key" 4 fetches

testGoModCacheHitNoRefetch :: IO ()
testGoModCacheHitNoRefetch = do
  fetchCount <- newIORef (0 :: Int)
  let key = GoModKey "o" "r" "v1" Nothing
      base _ = do
        atomicModifyIORef' fetchCount (\n -> (n + 1, ()))
        pure (FileBody "mod")
  cached <- withGoModCache base
  r1 <- cached key
  r2 <- cached key
  fetches <- readIORef fetchCount
  assertEq "first hit" (FileBody "mod") r1
  assertEq "second hit" (FileBody "mod") r2
  assertEq "single fetch on hit" 1 fetches

-- | Empty-cache residual: a temp tree root supplies nodejs/rust; bun from overlay dir.
testRuntimeCeilingDiscoverResidual :: IO ()
testRuntimeCeilingDiscoverResidual =
  withSystemTempDirectory "mndz-ceil-residual-" $ \tmp -> do
    let gentoo = tmp </> "gentoo"
        overlay = tmp </> "overlay"
        nodeDir = gentoo </> "net-libs" </> "nodejs"
        rustDir = gentoo </> "dev-lang" </> "rust"
        rustBinDir = gentoo </> "dev-lang" </> "rust-bin"
        bunDir = overlay </> "dev-lang" </> "bun-bin"
    createDirectoryIfMissing True nodeDir
    createDirectoryIfMissing True rustDir
    createDirectoryIfMissing True rustBinDir
    createDirectoryIfMissing True bunDir
    TIO.writeFile
      (nodeDir </> "nodejs-20.0.0.ebuild")
      "KEYWORDS=\"amd64 arm64\"\n"
    TIO.writeFile
      (nodeDir </> "nodejs-22.0.0.ebuild")
      "KEYWORDS=\"~amd64 ~arm64\"\n"
    TIO.writeFile
      (rustDir </> "rust-1.80.0.ebuild")
      "KEYWORDS=\"amd64\"\n"
    TIO.writeFile
      (rustBinDir </> "rust-bin-1.85.0.ebuild")
      "KEYWORDS=\"~amd64\"\n"
    TIO.writeFile
      (bunDir </> "bun-bin-1.1.0.ebuild")
      "KEYWORDS=\"~amd64 ~arm64\"\n"
    let sbclDir = gentoo </> "dev-lisp" </> "sbcl"
    createDirectoryIfMissing True sbclDir
    TIO.writeFile
      (sbclDir </> "sbcl-2.6.2.ebuild")
      "KEYWORDS=\"amd64\"\n"
    TIO.writeFile
      (sbclDir </> "sbcl-2.6.6.ebuild")
      "KEYWORDS=\"~amd64 ~x86\"\n"
    -- Missing package dir → Left (empty discover residual).
    missing <-
      discoverNodejsCeilingsWith (tmp </> "no-gentoo")
    case missing of
      Left msg ->
        assertTrue "missing nodejs dir" ("not found" `T.isInfixOf` msg)
      Right _ -> do
        hPutStrLn stderr "expected Left for missing nodejs"
        exitFailure
    (_, nodeC) <-
      assertRight "nodejs ceilings" =<< discoverNodejsCeilingsWith gentoo
    assertEq
      "nodejs plain"
      (Just (parseEbuildVersion "20.0.0"))
      (acPlain (Map.findWithDefault (ArchCeilings Nothing Nothing) "amd64" (rcByArch nodeC)))
    assertEq
      "nodejs tilde"
      (Just (parseEbuildVersion "22.0.0"))
      (acTilde (Map.findWithDefault (ArchCeilings Nothing Nothing) "amd64" (rcByArch nodeC)))
    bunC <-
      assertRight "bun ceilings"
        =<< withNewTreeLock (`discoverBunBinCeilings` overlay)
    assertEq
      "bun tilde only"
      (Just (parseEbuildVersion "1.1.0"))
      (acTilde (Map.findWithDefault (ArchCeilings Nothing Nothing) "amd64" (rcByArch bunC)))
    assertTrue
      "bun no plain"
      (isNothing (acPlain (Map.findWithDefault (ArchCeilings Nothing Nothing) "amd64" (rcByArch bunC))))
    (_, rustC) <-
      assertRight "rust union" =<< discoverRustUnionCeilingsWith gentoo
    assertEq "rust union atom" "dev-lang/rust|rust-bin" (rcAtom rustC)
    assertEq
      "rust plain from rust"
      (Just (parseEbuildVersion "1.80.0"))
      (acPlain (Map.findWithDefault (ArchCeilings Nothing Nothing) "amd64" (rcByArch rustC)))
    assertEq
      "rust tilde from rust-bin"
      (Just (parseEbuildVersion "1.85.0"))
      (acTilde (Map.findWithDefault (ArchCeilings Nothing Nothing) "amd64" (rcByArch rustC)))
    -- Both rust sides missing → error
    bothMissing <-
      discoverRustUnionCeilingsWith (tmp </> "empty-gentoo")
    case bothMissing of
      Left msg ->
        assertTrue
          "both rust missing"
          ("neither" `T.isInfixOf` msg || "rust" `T.isInfixOf` msg)
      Right _ -> do
        hPutStrLn stderr "expected Left when both rust dirs missing"
        exitFailure
    (_, sbclC) <-
      assertRight "sbcl ceilings" =<< discoverSbclCeilingsWith gentoo
    assertEq "sbcl atom" "dev-lisp/sbcl" (rcAtom sbclC)
    assertEq
      "sbcl plain"
      (Just (parseEbuildVersion "2.6.2"))
      (acPlain (Map.findWithDefault (ArchCeilings Nothing Nothing) "amd64" (rcByArch sbclC)))
    assertEq
      "sbcl tilde"
      (Just (parseEbuildVersion "2.6.6"))
      (acTilde (Map.findWithDefault (ArchCeilings Nothing Nothing) "amd64" (rcByArch sbclC)))
