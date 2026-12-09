{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

-- | Unit tests for vendoring Storytold craft git crates (cargo-git-vendor).
module Test.GitVendor (tests) where

import CLI.Jobs (newPackSlot)
import Control.Monad (forM_, void, when)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.List (isPrefixOf, sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import System.Directory
  ( createDirectoryIfMissing,
    doesDirectoryExist,
    doesFileExist,
    listDirectory,
  )
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Toml (Table, Value, forgetTableAnns, parse)
import Toml.Semantics.Types (Table' (MkTable), pattern Bool, pattern Table, pattern Text)
import Update.Cargo.Crates
  ( GitPackage (..),
    GitRefKind (..),
    GitSource (..),
    SourceGroup (..),
    checkVendoredOffline,
    duplicateReport,
    outsideLiterals,
    packCratesTarballVendoring,
    packCratesTarballWith,
    parseGitSourceGroups,
    renderSourcesToml,
    sourceDirName,
    throwawayManifest,
    vendorGitSources,
  )
import Update.Process
  ( CommandRunner,
    Measure (..),
    ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
    productionCommandRunner,
  )

tests :: TestTree
tests =
  testGroup
    "GitVendor"
    [ testCase "pdfcraft 0.22.0 lock groups 18 sources" testPdfcraftGroups,
      testCase "deckcraft two revisions of one crate name" testDeckcraftRevisions,
      testCase "branch reference" testBranchReference,
      testCase "lock with no git packages" testNoGitPackages,
      testCase "fragment is deterministic" testFragmentDeterministic,
      testCase "throwaway manifest" testThrowawayManifest,
      testCase "vendor prunes into revision directories" testVendorPrunes,
      testCase "unused targets fall back to an online run" testUnusedFallback,
      testCase "revision cannot be fetched" testFetchFailure,
      testCase "duplicate inside one revision's closure" testDuplicate,
      testCase "missing unused patch target is caught at pack" testOfflineCheckFailure,
      testCase "complete set passes the offline check" testOfflineCheckPasses,
      testCase "HarfBuzz keeps its repository layout" testHarfbuzzLayout,
      testCase "missing package path names the source" (testHarfbuzzMissing "rust/harfbuzz-subset-sys"),
      testCase "missing src names the source" (testHarfbuzzMissing "src"),
      testCase "missing COPYING names the source" (testHarfbuzzMissing "COPYING"),
      testCase "unlisted build script path fails" testUnlistedBuildPath,
      testCase "build script comment is ignored" testBuildComment,
      testCase "custom build script name is read" testCustomBuildScript,
      testCase "a path out of the tarball is missing" testBuildPathClimbsOut,
      testCase "Rust literals that begin with ../" testOutsideLiterals,
      testCase "craft tarball carries git sources" testCraftTarball,
      testCase "non-craft tarball has no git sources" testNonCraftTarball
    ]

fixtures :: FilePath
fixtures = "test/fixtures/storytold-git-pins"

commitA, commitB :: Text
commitA = "92d392cff132eaf53e13afff77f38b5c11b73aa0"
commitB = "6d518fc799681571963842f95b55a6b68431b15a"

------------------------------------------------------------------------
-- Lock grouping and fragment

testPdfcraftGroups :: IO ()
testPdfcraftGroups = do
  lock <- TIO.readFile (fixtures </> "pdfcraft-0.22.0.full.lock")
  groups <- assertRight "parse" (parseGitSourceGroups lock)
  assertEq "18 sources" 18 (length groups)
  assertEq "sorted" (sort (map sgSource groups)) (map sgSource groups)
  let egui = [g | g <- groups, "egui" `T.isInfixOf` gsUrl (sgSource g)]
  case egui of
    [g] -> do
      assertEq "egui keeps .git in its URL" "https://github.com/storytold/egui.git" (gsUrl (sgSource g))
      assertEq "egui directory" "egui-725a39fc" (sourceDirName (sgSource g))
      assertEq
        "unused egui targets"
        ["egui_demo_lib", "egui_inspection", "egui_system_font_provider"]
        (map gpName (sgUnused g))
      assertTrue "unused targets are not also locked" (all (`notElem` sgLocked g) (sgUnused g))
    other -> fail ("expected one egui source, got " <> show (length other))
  let short = [sgSource g | g <- groups, gsRef (sgSource g) == "e2dc681a3"]
  case short of
    [src] -> do
      assertEq "short rev keeps its text" RefRev (gsKind src)
      assertEq "commit is full" 40 (T.length (gsCommit src))
    _ -> fail "expected the short-rev craft-libs source"
  let fragment = renderSourcesToml groups
  assertEq "18 replaced git sources" 18 (length (filter ("replace-with = " `T.isPrefixOf`) (T.lines fragment)))
  assertEq "18 directories" 18 (length (filter ("directory = \"@ECARGO_HOME@/git/" `T.isPrefixOf`) (T.lines fragment)))
  assertTrue "short rev in fragment" ("rev = \"e2dc681a3\"" `T.isInfixOf` fragment)
  assertTrue "fragment is valid TOML" (either (const False) (const True) (parse fragment))

testDeckcraftRevisions :: IO ()
testDeckcraftRevisions = do
  lock <- TIO.readFile (fixtures </> "deckcraft-0.19.1.lock")
  groups <- assertRight "parse" (parseGitSourceGroups lock)
  let dirsWithCodepage =
        [ sourceDirName (sgSource g)
        | g <- groups,
          GitPackage "craft-codepage" "0.1.0" `elem` sgLocked g
        ]
  assertEq
    "craft-codepage once per revision"
    ["craft-libs-254e9a40", "craft-libs-d0193d7e"]
    (sort dirsWithCodepage)

testBranchReference :: IO ()
testBranchReference = do
  let lock =
        T.unlines
          [ "version = 4",
            "[[package]]",
            "name = \"x\"",
            "version = \"0.1.0\"",
            "source = \"git+https://example.org/x?branch=main#" <> commitA <> "\""
          ]
  groups <- assertRight "parse" (parseGitSourceGroups lock)
  case map sgSource groups of
    [src] -> do
      assertEq "branch kind" RefBranch (gsKind src)
      assertEq "branch text" "main" (gsRef src)
      let fragment = renderSourcesToml [bare src]
      assertTrue "declares branch" ("branch = \"main\"" `T.isInfixOf` fragment)
      assertTrue "no rev" (not ("rev = " `T.isInfixOf` fragment))
    other -> fail ("expected one source, got " <> show other)

testNoGitPackages :: IO ()
testNoGitPackages = do
  let lock =
        T.unlines
          [ "version = 4",
            "[[package]]",
            "name = \"serde\"",
            "version = \"1.0.200\"",
            "source = \"registry+https://github.com/rust-lang/crates.io-index\"",
            "checksum = \"abc\"",
            "[[package]]",
            "name = \"app\"",
            "version = \"0.1.0\""
          ]
  assertEq "no groups" (Right []) (parseGitSourceGroups lock)

testFragmentDeterministic :: IO ()
testFragmentDeterministic = do
  let a = GitSource "https://github.com/storytold/craft-libs" RefRev commitA commitA
      b = GitSource "https://github.com/storytold/egui.git" RefTag "v1" commitB
  assertEq "order-independent" (renderSourcesToml [bare a, bare b]) (renderSourcesToml [bare b, bare a])
  assertEq
    "exact fragment"
    ( T.unlines
        [ "[source.mndz-git-0]",
          "git = \"https://github.com/storytold/craft-libs\"",
          "rev = \"" <> commitA <> "\"",
          "replace-with = \"mndz-git-0-dir\"",
          "",
          "[source.mndz-git-0-dir]",
          "directory = \"@ECARGO_HOME@/git/craft-libs-92d392cf\"",
          "",
          "[source.mndz-git-1]",
          "git = \"https://github.com/storytold/egui.git\"",
          "tag = \"v1\"",
          "replace-with = \"mndz-git-1-dir\"",
          "",
          "[source.mndz-git-1-dir]",
          "directory = \"@ECARGO_HOME@/git/egui-6d518fc7\""
        ]
    )
    (renderSourcesToml [bare a, bare b])

-- | A source with no packages, for fragment tests.
bare :: GitSource -> SourceGroup
bare src = SourceGroup src [] []

------------------------------------------------------------------------
-- Throwaway projects

testThrowawayManifest :: IO ()
testThrowawayManifest = do
  let rootToml =
        T.unlines
          [ "[patch.crates-io]",
            "lopdf = { path = \"vendor/lopdf\" }",
            "abs = { path = \"/already/absolute\" }",
            "hayro = { git = \"https://github.com/storytold/craft-libs\", rev = \"" <> commitA <> "\" }"
          ]
  root <- assertRight "root" (forgetTableAnns <$> parse rootToml)
  let src = GitSource "https://github.com/storytold/craft-libs" RefRev commitA commitA
      body = throwawayManifest "/work/src" (lookupTable "patch" root) src [GitPackage "craft-ui" "0.3.0", GitPackage "krilla" "0.6.0"]
  manifest <- assertRight "manifest parses" (forgetTableAnns <$> parse body)
  deps <- maybe (fail "no dependencies") pure (lookupTable "dependencies" manifest)
  d0 <- maybe (fail "no d0") pure (lookupTable "d0" deps)
  assertEq "package" (Just "craft-ui") (lookupText "package" d0)
  assertEq "exact version" (Just "=0.3.0") (lookupText "version" d0)
  assertEq "git" (Just "https://github.com/storytold/craft-libs") (lookupText "git" d0)
  assertEq "rev" (Just commitA) (lookupText "rev" d0)
  assertEq "no default features" (Just False) (lookupBool "default-features" d0)
  assertTrue "second dependency" (isJust (lookupTable "d1" deps))
  assertTrue "empty workspace table" (isJust (lookupTable "workspace" manifest))
  crates <- maybe (fail "no patch.crates-io") pure (lookupTable "patch" manifest >>= lookupTable "crates-io")
  assertEq "relative path made absolute" (Just "/work/src/vendor/lopdf") (lookupTable "lopdf" crates >>= lookupText "path")
  assertEq "absolute path kept" (Just "/already/absolute") (lookupTable "abs" crates >>= lookupText "path")
  assertEq "git patch kept" (Just commitA) (lookupTable "hayro" crates >>= lookupText "rev")

-- | A unit layout: @unit/work/src@ (lock root) and @unit/work/stage@.
data Unit = Unit
  { uDir :: FilePath,
    uLockRoot :: FilePath,
    uStage :: FilePath
  }

newUnit :: FilePath -> Text -> IO Unit
newUnit tmp lock = do
  let unit = Unit (tmp </> "unit") (tmp </> "unit" </> "work" </> "src") (tmp </> "unit" </> "work" </> "stage")
  createDirectoryIfMissing True (uLockRoot unit)
  createDirectoryIfMissing True (uStage unit </> "cargo_home" </> "gentoo")
  TIO.writeFile (uLockRoot unit </> "Cargo.lock") lock
  TIO.writeFile
    (uLockRoot unit </> "Cargo.toml")
    "[workspace]\nmembers = [\"app\"]\n\n[patch.crates-io]\nlopdf = { path = \"vendor/lopdf\" }\n"
  pure unit

-- | Two sources: craft-libs at A (craft-ui, krilla) and egui at B (egui
-- locked, egui_demo_lib unused).
twoSourceLock :: Text
twoSourceLock =
  T.unlines
    [ "version = 4",
      "",
      "[[package]]",
      "name = \"craft-ui\"",
      "version = \"0.3.0\"",
      "source = \"git+https://github.com/storytold/craft-libs?rev=" <> commitA <> "#" <> commitA <> "\"",
      "",
      "[[package]]",
      "name = \"krilla\"",
      "version = \"0.6.0\"",
      "source = \"git+https://github.com/storytold/craft-libs?rev=" <> commitA <> "#" <> commitA <> "\"",
      "",
      "[[package]]",
      "name = \"egui\"",
      "version = \"0.33.0\"",
      "source = \"git+https://github.com/storytold/egui.git?rev=" <> commitB <> "#" <> commitB <> "\"",
      "",
      "[[package]]",
      "name = \"serde\"",
      "version = \"1.0.200\"",
      "source = \"registry+https://github.com/rust-lang/crates.io-index\"",
      "checksum = \"abc\"",
      "",
      "[[patch.unused]]",
      "name = \"egui_demo_lib\"",
      "version = \"0.33.0\"",
      "source = \"git+https://github.com/storytold/egui.git?rev=" <> commitB <> "#" <> commitB <> "\""
    ]

-- | One recorded @cargo vendor@ call.
data VendorCall = VendorCall
  { vcCwd :: FilePath,
    vcArgs :: [String],
    vcHome :: Maybe String,
    vcBootstrap :: Maybe String,
    vcPackages :: [Text],
    vcHadLock :: Bool
  }
  deriving (Show)

-- | Fake @cargo vendor@: writes each dependency of the throwaway manifest as
-- a vendored package, plus a registry crate that pruning must drop.
-- @decide@ may fail a call instead. Other commands run for real.
-- The checkout of each git source is left in the Cargo home, as Cargo does.
fakeVendorRunner :: IORef [VendorCall] -> (VendorCall -> Maybe String) -> CommandRunner
fakeVendorRunner = fakeVendorRunnerWith harfbuzzRepo (const [])

-- | 'fakeVendorRunner' with the files of every checkout, and extra files for
-- each vendored package.
fakeVendorRunnerWith ::
  [(FilePath, Text)] ->
  (Text -> [(FilePath, Text)]) ->
  IORef [VendorCall] ->
  (VendorCall -> Maybe String) ->
  CommandRunner
fakeVendorRunnerWith repoFiles packageFiles calls decide req = case prMode req of
  ExecCmd "cargo" args@("vendor" : _) -> do
    let cwd = fromMaybe "." (prCwd req)
        env = fromMaybe [] (prEnv req)
    body <- TIO.readFile (cwd </> "Cargo.toml")
    hadLock <- doesFileExist (cwd </> "Cargo.lock")
    let pkgs = either (const []) (manifestPackages . forgetTableAnns) (parse body)
        call = VendorCall cwd args (lookup "CARGO_HOME" env) (lookup "RUSTC_BOOTSTRAP" env) (map fst pkgs) hadLock
    atomicModifyIORef' calls (\cs -> (cs <> [call], ()))
    case decide call of
      Just err -> pure (ProcessResult (ExitFailure 101) "" err)
      Nothing -> do
        forM_ (("serde", "1.0.200") : pkgs) $ \(name, version) -> do
          let dir = cwd </> "vendor" </> T.unpack name
          createDirectoryIfMissing True dir
          TIO.writeFile (dir </> "Cargo.toml") ("[package]\nname = \"" <> name <> "\"\nversion = \"" <> version <> "\"\n")
          TIO.writeFile (dir </> ".cargo-checksum.json") "{\"files\":{},\"package\":null}"
          writeFiles dir (packageFiles name)
        forM_ (manifestRevs body) $ \rev ->
          writeFiles
            (fromMaybe cwd (vcHome call) </> "git" </> "checkouts" </> "repo-0123456789abcdef" </> T.unpack (T.take 7 rev))
            repoFiles
        pure (ProcessResult ExitSuccess "" "")
  _ -> productionCommandRunner req
  where
    manifestPackages root =
      [ (name, fromMaybe version (T.stripPrefix "=" version))
      | Just (MkTable deps) <- [lookupTable "dependencies" root],
        (_, (_, Table dep)) <- Map.toAscList deps,
        Just name <- [lookupText "package" dep],
        Just version <- [lookupText "version" dep]
      ]

-- | Distinct @rev@ values in a throwaway manifest.
manifestRevs :: Text -> [Text]
manifestRevs body =
  Set.toAscList . Set.fromList $
    [ rev
    | Right root <- [forgetTableAnns <$> parse body],
      Just (MkTable deps) <- [lookupTable "dependencies" root],
      (_, (_, Table dep)) <- Map.toAscList deps,
      Just rev <- [lookupText "rev" dep]
    ]

writeFiles :: FilePath -> [(FilePath, Text)] -> IO ()
writeFiles root files =
  forM_ files $ \(path, body) -> do
    createDirectoryIfMissing True (takeDirectory (root </> path))
    TIO.writeFile (root </> path) body

harfbuzzRepo :: [(FilePath, Text)]
harfbuzzRepo =
  [ ("rust/harfbuzz-subset-sys/Cargo.toml", ""),
    ("src/harfbuzz-subset.cc", "#include \"OT/a.hh\"\n"),
    ("src/OT/a.hh", "// a\n"),
    ("COPYING", "Old MIT\n"),
    ("test/large.ttf", "unused\n")
  ]

harfbuzzBuildScript :: Text -> [(FilePath, Text)]
harfbuzzBuildScript "harfbuzz-subset-sys" =
  [("build.rs", "fn main() { cc::Build::new().file(\"../../src/harfbuzz-subset.cc\"); }\n")]
harfbuzzBuildScript _ = []

-- | craft-libs at A with craft-ui, and harfbuzz at B.
harfbuzzLock :: Text
harfbuzzLock =
  T.unlines
    [ "version = 4",
      "",
      "[[package]]",
      "name = \"craft-ui\"",
      "version = \"0.3.0\"",
      "source = \"git+https://github.com/storytold/craft-libs?rev=" <> commitA <> "#" <> commitA <> "\"",
      "",
      "[[package]]",
      "name = \"harfbuzz-subset-sys\"",
      "version = \"0.1.0+harfbuzz-15.0.0\"",
      "source = \"git+https://github.com/storytold/harfbuzz.git?rev=" <> commitB <> "#" <> commitB <> "\""
    ]

testHarfbuzzLayout :: IO ()
testHarfbuzzLayout =
  withSystemTempDirectory "mndz-gitvendor-" $ \tmp -> do
    unit <- newUnit tmp harfbuzzLock
    calls <- newIORef []
    assertRight "vendor"
      =<< vendorGitSources (fakeVendorRunnerWith harfbuzzRepo harfbuzzBuildScript calls (const Nothing)) (uLockRoot unit) (uStage unit)
    let gitDir = uStage unit </> "cargo_home" </> "git"
    top <- sort <$> listDirectory (gitDir </> "harfbuzz-6d518fc7")
    assertEq "repository layout" ["COPYING", "rust", "src"] top
    forM_ ["rust/harfbuzz-subset-sys/Cargo.toml", "src/harfbuzz-subset.cc", "src/OT/a.hh"] $ \path -> do
      exists <- doesFileExist (gitDir </> "harfbuzz-6d518fc7" </> path)
      assertTrue path exists
    craft <- listDirectory (gitDir </> "craft-libs-92d392cf")
    assertEq "other sources stay flat" ["craft-ui"] craft
    fragment <- TIO.readFile (gitDir </> "sources.toml")
    assertTrue "harfbuzz directory" ("directory = \"@ECARGO_HOME@/git/harfbuzz-6d518fc7/rust\"" `T.isInfixOf` fragment)
    assertTrue "craft-libs directory" ("directory = \"@ECARGO_HOME@/git/craft-libs-92d392cf\"" `T.isInfixOf` fragment)

testHarfbuzzMissing :: FilePath -> IO ()
testHarfbuzzMissing path =
  withSystemTempDirectory "mndz-gitvendor-" $ \tmp -> do
    unit <- newUnit tmp harfbuzzLock
    calls <- newIORef []
    let repo = [f | f <- harfbuzzRepo, not (path `isPrefixOf` fst f)]
    msg <-
      assertLeft "vendor"
        =<< vendorGitSources (fakeVendorRunnerWith repo harfbuzzBuildScript calls (const Nothing)) (uLockRoot unit) (uStage unit)
    assertTrue "prefix" ("cargo git vendor failed: " `T.isPrefixOf` msg)
    assertTrue "names the source" ("https://github.com/storytold/harfbuzz.git" `T.isInfixOf` msg)
    assertTrue "names the path" (("has no " <> T.pack path) `T.isInfixOf` msg)
    hasFragment <- doesFileExist (uStage unit </> "cargo_home" </> "git" </> "sources.toml")
    assertTrue "no fragment" (not hasFragment)

-- | Vendor 'twoSourceLock' with extra files in craft-ui.
vendorCraftUi :: [(FilePath, Text)] -> IO (Either Text ())
vendorCraftUi files =
  withSystemTempDirectory "mndz-gitvendor-" $ \tmp -> do
    unit <- newUnit tmp twoSourceLock
    calls <- newIORef []
    let packageFiles name = if name == "craft-ui" then files else []
    vendorGitSources (fakeVendorRunnerWith harfbuzzRepo packageFiles calls (const Nothing)) (uLockRoot unit) (uStage unit)

assertNamesBuildPath :: Text -> Text -> IO ()
assertNamesBuildPath path msg =
  forM_ ["cargo git vendor failed: ", "craft-ui 0.3.0", "https://github.com/storytold/craft-libs", path] $ \needle ->
    assertTrue ("names " <> T.unpack needle) (needle `T.isInfixOf` msg)

testUnlistedBuildPath :: IO ()
testUnlistedBuildPath = do
  msg <- assertLeft "vendor" =<< vendorCraftUi [("build.rs", "fn main() { b.file(\"../../include/api.c\"); }\n")]
  assertNamesBuildPath "../../include/api.c" msg

testBuildComment :: IO ()
testBuildComment =
  assertRight "vendor"
    =<< vendorCraftUi [("build.rs", "// \"../../src\"\n/* \"../../src\" */\nfn main() {}\n")]

testCustomBuildScript :: IO ()
testCustomBuildScript = do
  let manifest = "[package]\nname = \"craft-ui\"\nversion = \"0.3.0\"\nbuild = \"tools/gen.rs\"\n"
  msg <-
    assertLeft "vendor"
      =<< vendorCraftUi [("Cargo.toml", manifest), ("tools/gen.rs", "const P: &str = \"../data.bin\";\n")]
  assertNamesBuildPath "../data.bin" msg

-- | @work/src@ exists, but it is not in the tarball.
testBuildPathClimbsOut :: IO ()
testBuildPathClimbsOut = do
  msg <- assertLeft "vendor" =<< vendorCraftUi [("build.rs", "const P: &str = \"../../../../../src\";\n")]
  assertNamesBuildPath "../../../../../src" msg

testOutsideLiterals :: IO ()
testOutsideLiterals = do
  let source =
        T.unlines
          [ "/* outer /* \"../nested\" */ \"../outer\" */",
            "fn f<'a>(x: &'a str) { let q = '\"'; let e = '\\''; g(\"../one\", r#\"../two\"#); }",
            "let url = \"https://x\"; h(br\"../three\"); // \"../line\"",
            "let escaped = \"say \\\"../no\\\"\"; let inside = \"a/../b\";",
            "let last = \"../four\";"
          ]
  assertEq "literals" ["../one", "../two", "../three", "../four"] (outsideLiterals source)

testVendorPrunes :: IO ()
testVendorPrunes =
  withSystemTempDirectory "mndz-gitvendor-" $ \tmp -> do
    unit <- newUnit tmp twoSourceLock
    TIO.writeFile (uDir unit </> "git-vendor.log") "stale"
    calls <- newIORef []
    assertRight "vendor" =<< vendorGitSources (fakeVendorRunner calls (const Nothing)) (uLockRoot unit) (uStage unit)
    let gitDir = uStage unit </> "cargo_home" </> "git"
    craft <- sort <$> listDirectory (gitDir </> "craft-libs-92d392cf")
    egui <- sort <$> listDirectory (gitDir </> "egui-6d518fc7")
    assertEq "craft-libs packages" ["craft-ui", "krilla"] craft
    assertEq "egui locked and unused packages" ["egui", "egui_demo_lib"] egui
    fragment <- TIO.readFile (gitDir </> "sources.toml")
    groups <- assertRight "parse" (parseGitSourceGroups twoSourceLock)
    assertEq "fragment" (renderSourcesToml groups) fragment
    hasLog <- doesFileExist (uDir unit </> "git-vendor.log")
    assertTrue "no log after success" (not hasLog)
    leftover <- doesDirectoryExist (uDir unit </> "work" </> "git-vendor")
    assertTrue "throwaways removed" (not leftover)
    recorded <- readIORef calls
    assertEq "one run per source" 2 (length recorded)
    forM_ recorded $ \c -> do
      assertEq "RUSTC_BOOTSTRAP" (Just "1") (vcBootstrap c)
      assertTrue "shallow deps flag" ("-Zgit=shallow-deps" `elem` vcArgs c)
      assertTrue "respects source config" ("--respect-source-config" `elem` vcArgs c)
      assertTrue "staged home" (maybe False (("home-staged" `T.isSuffixOf`) . T.pack) (vcHome c))
      assertTrue "lock copied" (vcHadLock c)

testUnusedFallback :: IO ()
testUnusedFallback =
  withSystemTempDirectory "mndz-gitvendor-" $ \tmp -> do
    unit <- newUnit tmp twoSourceLock
    calls <- newIORef []
    -- The staged registry cannot resolve egui_demo_lib's dependencies.
    let decide c
          | "egui_demo_lib" `elem` vcPackages c && maybe False ("home-staged" `isSuffixOfS`) (vcHome c) =
              Just "error: no matching package named `syntect` found"
          | otherwise = Nothing
    assertRight "vendor" =<< vendorGitSources (fakeVendorRunner calls decide) (uLockRoot unit) (uStage unit)
    egui <- sort <$> listDirectory (uStage unit </> "cargo_home" </> "git" </> "egui-6d518fc7")
    assertEq "both egui packages" ["egui", "egui_demo_lib"] egui
    gentoo <- listDirectory (uStage unit </> "cargo_home" </> "gentoo")
    assertEq "no registry crate added" [] gentoo
    recorded <- readIORef calls
    let eguiCalls = [c | c <- recorded, any (`elem` vcPackages c) ["egui", "egui_demo_lib"]]
    assertEq
      "egui runs: all, locked only, unused online"
      [["egui", "egui_demo_lib"], ["egui"], ["egui_demo_lib"]]
      (map vcPackages eguiCalls)
    case reverse eguiCalls of
      online : _ -> do
        assertTrue "online home" (maybe False ("home-online" `isSuffixOfS`) (vcHome online))
        assertTrue "online run has no lock" (not (vcHadLock online))
      [] -> fail "no egui calls"
  where
    isSuffixOfS a b = T.pack a `T.isSuffixOf` T.pack b

------------------------------------------------------------------------
-- Failure reporting

testFetchFailure :: IO ()
testFetchFailure =
  withSystemTempDirectory "mndz-gitvendor-" $ \tmp -> do
    unit <- newUnit tmp twoSourceLock
    calls <- newIORef []
    let stderr =
          unlines
            [ "    Updating git repository `https://github.com/storytold/craft-libs`",
              "error: failed to load source for dependency `craft-ui`",
              "Caused by:",
              "  failed to fetch into: /home/builder/.cargo/git/db/craft-libs"
            ]
        decide c
          | "craft-ui" `elem` vcPackages c = Just stderr
          | otherwise = Nothing
    msg <- assertLeft "vendor" =<< vendorGitSources (fakeVendorRunner calls decide) (uLockRoot unit) (uStage unit)
    assertTrue "prefix" ("cargo git vendor failed: " `T.isPrefixOf` msg)
    assertTrue "names URL and reference" (("https://github.com/storytold/craft-libs rev " <> commitA) `T.isInfixOf` msg)
    assertTrue "first error line" ("error: failed to load source for dependency `craft-ui`" `T.isInfixOf` msg)
    assertTrue "names the log" ("git-vendor.log" `T.isInfixOf` msg)
    logBody <- TIO.readFile (uDir unit </> "git-vendor.log")
    assertTrue "log holds the full output" ("failed to fetch into" `T.isInfixOf` logBody)
    hasFragment <- doesFileExist (uStage unit </> "cargo_home" </> "git" </> "sources.toml")
    assertTrue "no fragment" (not hasFragment)

testDuplicate :: IO ()
testDuplicate =
  withSystemTempDirectory "mndz-gitvendor-" $ \tmp -> do
    unit <- newUnit tmp twoSourceLock
    calls <- newIORef []
    let s1 = "git+https://github.com/storytold/craft-libs?rev=254e9a40#254e9a409b410dc93c0e06ff66cd1e767893ac32"
        s2 = "git+https://github.com/storytold/craft-libs?rev=d0193d7e#d0193d7e94b5ec180ecc2a152ea72047d39ac632"
        stderr =
          unlines
            [ "error: failed to sync",
              "",
              "Caused by:",
              "  found duplicate version of package `craft-zip v0.1.0` vendored from two sources:",
              "",
              "        source 1: " <> s1,
              "        source 2: " <> s2
            ]
        decide c
          | "craft-ui" `elem` vcPackages c = Just stderr
          | otherwise = Nothing
    assertEq
      "parsed report"
      (Just ("craft-zip", "0.1.0", T.pack s1, T.pack s2))
      (duplicateReport (T.pack stderr))
    msg <- assertLeft "vendor" =<< vendorGitSources (fakeVendorRunner calls decide) (uLockRoot unit) (uStage unit)
    assertTrue "prefix" ("cargo git vendor failed: " `T.isPrefixOf` msg)
    forM_ ["craft-zip", "0.1.0", "254e9a409b410dc93c0e06ff66cd1e767893ac32", "d0193d7e94b5ec180ecc2a152ea72047d39ac632"] $ \needle ->
      assertTrue ("names " <> T.unpack needle) (needle `T.isInfixOf` msg)
    recorded <- readIORef calls
    assertEq "stops at the failing source" 1 (length recorded)

------------------------------------------------------------------------
-- Offline check

-- | Stage with a vendored fragment, and a fake @cargo metadata@ that sees
-- the Cargo home it is given.
withVendoredStage :: (Unit -> IO a) -> IO a
withVendoredStage k =
  withSystemTempDirectory "mndz-gitvendor-" $ \tmp -> do
    unit <- newUnit tmp twoSourceLock
    calls <- newIORef []
    assertRight "vendor" =<< vendorGitSources (fakeVendorRunner calls (const Nothing)) (uLockRoot unit) (uStage unit)
    k unit

metadataRunner :: IORef (Maybe Text) -> Maybe String -> CommandRunner
metadataRunner seen failure req = case prMode req of
  ExecCmd "cargo" ("metadata" : args) -> do
    when ("--offline" `notElem` args || "--locked" `notElem` args) $ fail "metadata must run offline and locked"
    let home = fromMaybe "" (lookup "CARGO_HOME" (fromMaybe [] (prEnv req)))
    config <- TIO.readFile (home </> "config.toml")
    atomicModifyIORef' seen (const (Just config, ()))
    pure $ case failure of
      Just err -> ProcessResult (ExitFailure 101) "" err
      Nothing -> ProcessResult ExitSuccess "{}" ""
  _ -> productionCommandRunner req

testOfflineCheckFailure :: IO ()
testOfflineCheckFailure =
  withVendoredStage $ \unit -> do
    seen <- newIORef Nothing
    let err = "error: patch location `git+https://github.com/storytold/egui.git` does not contain packages matching `egui_demo_lib`"
    msg <- assertLeft "check" =<< checkVendoredOffline (metadataRunner seen (Just err)) (uLockRoot unit) (uStage unit)
    assertTrue "carries Cargo's message" ("egui_demo_lib" `T.isInfixOf` msg)
    config <- maybe (fail "metadata did not run") pure =<< readIORef seen
    assertTrue "placeholder replaced" (not ("@ECARGO_HOME@" `T.isInfixOf` config))
    assertTrue "directory under the stage" (T.pack (uStage unit </> "cargo_home" </> "git" </> "egui-6d518fc7") `T.isInfixOf` config)
    assertTrue "offline" ("offline = true" `T.isInfixOf` config)

testOfflineCheckPasses :: IO ()
testOfflineCheckPasses = do
  withVendoredStage $ \unit -> do
    seen <- newIORef Nothing
    before <- TIO.readFile (uLockRoot unit </> "Cargo.lock")
    assertRight "check" =<< checkVendoredOffline (metadataRunner seen Nothing) (uLockRoot unit) (uStage unit)
    after <- TIO.readFile (uLockRoot unit </> "Cargo.lock")
    assertEq "lock unchanged" before after
  -- No fragment: nothing to check, Cargo does not run.
  withSystemTempDirectory "mndz-gitvendor-" $ \tmp -> do
    unit <- newUnit tmp twoSourceLock
    seen <- newIORef Nothing
    assertRight "no fragment" =<< checkVendoredOffline (metadataRunner seen Nothing) (uLockRoot unit) (uStage unit)
    ran <- readIORef seen
    assertEq "cargo metadata not run" Nothing ran

------------------------------------------------------------------------
-- Pack

-- | Stage one registry crate in a distdir beside the lock root.
withPackUnit :: (Unit -> FilePath -> FilePath -> IO a) -> IO a
withPackUnit k =
  withSystemTempDirectory "mndz-gitvendor-pack-" $ \tmp -> do
    unit <- newUnit tmp twoSourceLock
    let distDir = uDir unit </> "work" </> "distdir"
        crateSrc = tmp </> "serde-1.0.200"
        outPath = uDir unit </> "out" </> "pkg-0.1.0-crates.tar.xz"
    createDirectoryIfMissing True distDir
    createDirectoryIfMissing True crateSrc
    createDirectoryIfMissing True (uDir unit </> "out")
    TIO.writeFile (crateSrc </> "Cargo.toml") "[package]\nname = \"serde\"\n"
    void $ productionCommandRunner (request "tar" ["-czf", distDir </> "serde-1.0.200.crate", "-C", tmp, "serde-1.0.200"])
    k unit distDir outPath

tarMembers :: FilePath -> IO [String]
tarMembers path = lines . prStdout <$> productionCommandRunner (request "tar" ["-tJf", path])

testCraftTarball :: IO ()
testCraftTarball =
  withPackUnit $ \unit distDir outPath -> do
    slot <- newPackSlot
    calls <- newIORef []
    let vendor = vendorGitSources (fakeVendorRunner calls (const Nothing)) (uLockRoot unit) (uStage unit)
    assertRight "pack"
      =<< packCratesTarballVendoring 1 1 slot productionCommandRunner vendor (\_ -> pure ()) (pure ()) (uLockRoot unit) distDir (uStage unit) outPath
    members <- tarMembers outPath
    assertTrue "registry crate" (any ("cargo_home/gentoo/serde-1.0.200/" `isPrefixOf`) members)
    assertTrue "vendored git package" (any ("cargo_home/git/craft-libs-92d392cf/craft-ui/" `isPrefixOf`) members)
    assertTrue "fragment" ("cargo_home/git/sources.toml" `elem` members)
    assertTrue "no throwaway in tarball" (not (any (("git-vendor" `T.isInfixOf`) . T.pack) members))

testNonCraftTarball :: IO ()
testNonCraftTarball =
  withPackUnit $ \unit distDir outPath -> do
    slot <- newPackSlot
    assertRight "pack"
      =<< packCratesTarballWith 1 1 slot productionCommandRunner (\_ -> pure ()) (pure ()) (uLockRoot unit) distDir (uStage unit) outPath
    members <- tarMembers outPath
    assertTrue "registry crate" (any ("cargo_home/gentoo/serde-1.0.200/" `isPrefixOf`) members)
    assertTrue "no git member" (not (any ("cargo_home/git" `isPrefixOf`) members))

------------------------------------------------------------------------
-- Helpers

request :: FilePath -> [String] -> ProcessRequest
request cmd args =
  ProcessRequest
    { prMode = ExecCmd cmd args,
      prCwd = Nothing,
      prEnv = Nothing,
      prStdin = "",
      prMeasure = Untimed
    }

lookupValue :: Text -> Table -> Maybe Value
lookupValue key (MkTable fields) = snd <$> Map.lookup key fields

lookupTable :: Text -> Table -> Maybe Table
lookupTable key t = case lookupValue key t of
  Just (Table inner) -> Just inner
  _ -> Nothing

lookupText :: Text -> Table -> Maybe Text
lookupText key t = case lookupValue key t of
  Just (Text v) -> Just v
  _ -> Nothing

lookupBool :: Text -> Table -> Maybe Bool
lookupBool key t = case lookupValue key t of
  Just (Bool v) -> Just v
  _ -> Nothing
