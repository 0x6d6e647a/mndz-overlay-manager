{-# LANGUAGE OverloadedStrings #-}

-- | The uv deps builder and the slot probe, driven through fake tools.
module Test.UvBuilder (tests, plainTools) where

import CLI.Jobs (newPackSlot)
import Control.Exception (try)
import Data.ByteString qualified as BS
import Data.Foldable (for_)
import Data.List (find)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import System.Directory (createDirectoryIfMissing, getTemporaryDirectory, listDirectory)
import System.FilePath (takeFileName, (</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.FakeTools
import Test.Support (nearlyFull, plentyOfSpace)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (HUnitFailure (..), assertFailure, testCase)
import Update.Process (Measure (..), ProcessMode (..), ProcessRequest (..), ProcessResult (..))
import Update.Uv.Deps

tests :: TestTree
tests =
  testGroup
    "UvBuilder"
    [ testCase "packs the locked sdists and two rounds of backends" testSuccess,
      testCase "a failed command ends packing" testEveryStepFails,
      testCase "an unknown command fails the test" testUnknownCommand,
      testCase "too little free space after the clone" testNoSpace,
      testCase "lock in a subdirectory" testLockSubdirectory,
      testCase "packs the installed version of a forked name" testForkedName,
      testCase "installed version missing from the lock" testVersionNotLocked,
      testCase "dependencies from outside an index are refused together" testRefusedSources,
      testCase "a local index and a direct URL are refused" testRefusedLocal,
      testCase "an unselected git dependency does not matter" testUnselectedGit,
      testCase "unreadable freeze output" testUnreadableFreeze,
      testCase "locked sdist with a wrong hash" testLockedHashMismatch,
      testCase "backend sdist with a wrong hash" testBackendHashMismatch,
      testCase "lock entry without a hash or an sdist" testIncompleteLockEntry,
      testCase "backend lookup without a hash" testLookupWithoutHash,
      testCase "Rust sdist that ships vendor/" testRustWithVendor,
      testCase "no build-system table falls back to setuptools" testSetuptoolsFallback,
      testCase "build requirements are read as TOML" testBuildForms,
      testCase "an sdist whose pyproject.toml is broken" testBrokenPyproject,
      testCase "a backend that is already staged is not fetched again" testBackendAlreadyStaged,
      testCase "several top-level pyproject.toml files" testSeveralPyprojects,
      testCase "backend rounds are limited" testRoundLimit,
      testCase "pack step without a file" testPackWithoutFile,
      testCase "uv never downloads an interpreter" testNoInterpreterDownload,
      testGroup
        "probe"
        [ testCase "stops at the first slot that syncs" testProbeOrder,
          testCase "no slot syncs" testProbeNoSlot,
          testCase "missing interpreter" testProbeMissingInterpreter,
          testCase "failed clone" testProbeCloneFailure,
          testCase "missing project directory" testProbeMissingProject,
          testCase "no slots runs nothing" testProbeNoSlots
        ]
    ]

------------------------------------------------------------------------
-- The world the builder runs in
------------------------------------------------------------------------

data World = World
  { wdLock :: T.Text,
    wdSub :: Maybe FilePath,
    wdFreeze :: T.Text,
    -- | Every file that can be downloaded.
    wdFiles :: [(T.Text, BS.ByteString)],
    -- | Dry-run output for each requirement list.
    wdPlans :: [([T.Text], T.Text)],
    -- | What the backend lookup prints, given the URL and the hash.
    wdLookup :: T.Text -> T.Text -> T.Text,
    wdFailAt :: Maybe Int
  }

data Outcome = Outcome
  { ocResult :: Either T.Text (Map.Map FilePath BS.ByteString),
    ocLog :: [T.Text],
    ocRequests :: [ProcessRequest]
  }

build :: World -> IO Outcome
build = buildWith id

buildWith :: (UvDepsOps -> UvDepsOps) -> World -> IO Outcome
buildWith change world =
  withSystemTempDirectory "uv-builder" $ \tmp -> do
    slot <- newPackSlot
    let work = tmp </> "work"
        out = tmp </> "out"
    fake <-
      newFake
        [(work, "WORK"), (out, "OUT")]
        (wdFailAt world)
        (tools world)
    let progress =
          UvDepsProgress
            { udpOnCloneStart = fkNote fake "# clone",
              udpOnCloneDone = fkNote fake "# cloned",
              udpOnPackStart = fkNote fake "# pack",
              udpOnPackDone = fkNote fake "# packed"
            }
        ops = change ((mkUvDepsOps 1 slot (fkRun fake)) {udoFreeBytes = plentyOfSpace})
    result <-
      buildUvDepsTarball ops progress "kky42" "codex-as-mcp" "v2026.6.29.1" (wdSub world) "3.13" work out "codex-as-mcp-2026.6.29.1-deps.tar.xz"
    files <- case result of
      Left err -> do
        assertEq "no archive is left behind" [] =<< listDirectory out
        pure (Left err)
      Right path -> do
        assertEq "archive path" (out </> "codex-as-mcp-2026.6.29.1-deps.tar.xz") path
        Right <$> archiveFiles path
    Outcome files <$> fkLog fake <*> fkRequests fake

-- | Every program the builder may run.
tools :: World -> [Tool]
tools world =
  [ gitClone [(maybe "uv.lock" (</> "uv.lock") (wdSub world), wdLock world)],
    uv world,
    python world,
    wget world,
    cargo,
    realTar
  ]

-- | The tools for a small project that packs @plain-3.2.1.tar.gz@.
plainTools :: IO [Tool]
plainTools = tools <$> indexWorld "plain==3.2.1\n"

uv :: World -> Tool
uv world req = case exec req of
  Just ("uv", "sync" : _) -> Just (pure (ok ""))
  Just ("uv", ["pip", "freeze"]) -> Just (pure (ok (wdFreeze world)))
  Just ("uv", "venv" : _) -> Just (pure (ok ""))
  Just ("uv", "pip" : "install" : args) -> Just $ do
    wanted <- T.lines <$> TIO.readFile (last args)
    case lookup wanted (wdPlans world) of
      Just logged -> pure (ok "") {prStderr = T.unpack logged}
      Nothing -> assertFailure ("no dry run for " <> show wanted)
  _ -> Nothing

-- | The backend lookup prints a URL and the hash of the file behind it.
python :: World -> Tool
python world req = case exec req of
  Just ("/usr/bin/python3.13", [_script, name, version]) -> Just $ do
    let file = T.replace "-" "_" (T.pack name) <> "-" <> T.pack version <> ".tar.gz"
    case lookup file (wdFiles world) of
      Just body -> pure (ok (wdLookup world (backendUrl file) (sha256 body)))
      Nothing -> assertFailure ("no backend file " <> T.unpack file)
  _ -> Nothing

backendUrl :: T.Text -> T.Text
backendUrl file = "https://files.pythonhosted.org/packages/backend/" <> file

wget :: World -> Tool
wget world req = case exec req of
  Just ("wget", ["-O", dest, url]) -> Just $
    case lookup (T.pack (takeFileName url)) (wdFiles world) of
      Just body -> ok "" <$ BS.writeFile dest body
      Nothing -> assertFailure ("nothing to download at " <> url)
  _ -> Nothing

cargo :: Tool
cargo req = case (exec req, prCwd req) of
  (Just ("cargo", ["vendor"]), Just dir) -> Just $ do
    createDirectoryIfMissing True (dir </> "vendor" </> "libc")
    TIO.writeFile (dir </> "vendor" </> "libc" </> "lib.rs") ""
    ok <$> fixture "uv/cargo-vendor.stdout"
  _ -> Nothing

-- | A world whose lock records the hashes of the files it serves.
worldOf :: FilePath -> T.Text -> [(T.Text, BS.ByteString)] -> [([T.Text], T.Text)] -> IO World
worldOf lockFixture freeze files plans = do
  lock <- fixture lockFixture
  pure
    World
      { wdLock = foldr recordHash lock files,
        wdSub = Nothing,
        wdFreeze = freeze,
        wdFiles = files,
        wdPlans = plans,
        wdLookup = \url hash -> url <> "\n" <> hash <> "\n",
        wdFailAt = Nothing
      }

-- | The real package: two plain sdists, one Rust sdist, and backends that
-- need two rounds.
codexWorld :: IO World
codexWorld = do
  hatchling <- fixture "uv/backend-dry-run.log"
  flitCore <- fixture "uv/backend-dry-run-flit-core.log"
  worldOf
    "uv/codex-as-mcp.uv.lock"
    "attrs==25.3.0\nclick==8.2.1\nrpds-py==0.27.0\n"
    (codexLocked <> codexBackends)
    [(["hatchling"], hatchling), (["flit_core>=3.3"], flitCore)]

codexLocked :: [(T.Text, BS.ByteString)]
codexLocked =
  [ ("attrs-25.3.0.tar.gz", sdist "attrs-25.3.0" (Just ["hatchling"]) []),
    ("click-8.2.1.tar.gz", sdist "click-8.2.1" (Just ["hatchling"]) []),
    ("rpds_py-0.27.0.tar.gz", sdist "rpds_py-0.27.0" (Just ["hatchling"]) [("Cargo.toml", "[package]\n")])
  ]

codexBackends :: [(T.Text, BS.ByteString)]
codexBackends =
  ("hatchling-1.32.4.tar.gz", sdist "hatchling-1.32.4" (Just []) [])
    : ("flit_core-4.1.0.tar.gz", sdist "flit_core-4.1.0" (Just []) [])
    : [ (top <> ".tar.gz", sdist top (Just ["flit_core>=3.3"]) [])
      | top <- ["packaging-26.3", "pathspec-1.1.1", "pluggy-1.7.0", "tomlkit-0.15.2", "trove_classifiers-2026.9.21.13"]
      ]

-- | The small captured project. Its sdists need no backend.
indexWorld :: T.Text -> IO World
indexWorld freeze =
  worldOf "uv/index.uv.lock" freeze [(top <> ".tar.gz", sdist top (Just []) []) | top <- ["dotty_name-1.1.0", "forked-1.0.0", "forked-2.0.0", "plain-3.2.1"]] []

-- | The same project with only @plain@ installed, from an sdist of its own.
plainWorld :: BS.ByteString -> [(T.Text, BS.ByteString)] -> [([T.Text], T.Text)] -> IO World
plainWorld body files =
  worldOf "uv/index.uv.lock" "plain==3.2.1\n" (("plain-3.2.1.tar.gz", body) : files)

------------------------------------------------------------------------
-- Packing
------------------------------------------------------------------------

testSuccess :: IO ()
testSuccess = do
  world <- codexWorld
  outcome <- build world
  files <- assertRight "build" (ocResult outcome)
  assertEq "commands and progress" successLog (ocLog outcome)
  assertEq
    "archive members"
    (Set.fromList [T.unpack ("sdists/" <> file) | (file, _) <- wdFiles world])
    (Map.keysSet files)
  for_ (wdFiles world) $ \(file, body) ->
    if file == "rpds_py-0.27.0.tar.gz"
      then pure ()
      else assertEq (T.unpack file <> " is packed as downloaded") (Just body) (Map.lookup (T.unpack ("sdists/" <> file)) files)
  rust <- maybe (assertFailure "no rpds_py") tarGzMembers (Map.lookup "sdists/rpds_py-0.27.0.tar.gz" files)
  assertEq
    "vendored Rust sdist"
    (Set.fromList ["rpds_py-0.27.0/" <> path | path <- [".cargo/config.toml", "Cargo.toml", "PKG-INFO", "pyproject.toml", "vendor/libc/lib.rs"]])
    (Set.fromList rust)

successLog :: [T.Text]
successLog =
  [ "# clone",
    "git clone --depth 1 --branch v2026.6.29.1 https://github.com/kky42/codex-as-mcp.git WORK/src",
    "# cloned",
    "(WORK/src) uv sync --frozen --all-groups --no-install-project --python 3.13",
    "(WORK/src) uv pip freeze",
    "# pack"
  ]
    <> fetched "https://files.pythonhosted.org/packages/5a/b0/1367933a8532ee6ff8d63537de4f1177af4bff9f3e829baf7331f595bb24/" "attrs-25.3.0"
    <> fetched "https://files.pythonhosted.org/packages/60/6c/8ca2efa64cf75a977a0d7fac081354553ebe483345c734fb6b6515d96bbc/" "click-8.2.1"
    <> fetched "https://files.pythonhosted.org/packages/1e/d9/991a0dee12d9fc53ed027e26a26a64b151d77252ac477e22666b9688bc16/" "rpds_py-0.27.0"
    <> [ "(WORK/unpack-rpds_py-0.27.0.tar.gz/rpds_py-0.27.0) cargo vendor",
         "tar -czf WORK/stage/sdists/rpds_py-0.27.0.tar.gz -C WORK/unpack-rpds_py-0.27.0.tar.gz rpds_py-0.27.0"
       ]
    <> concatMap scanned ["attrs-25.3.0", "click-8.2.1", "rpds_py-0.27.0"]
    <> dryRun
    <> backend "hatchling" "1.32.4"
    <> backend "packaging" "26.3"
    <> backend "pathspec" "1.1.1"
    <> backend "pluggy" "1.7.0"
    <> backend "tomlkit" "0.15.2"
    <> backend "trove-classifiers" "2026.9.21.13"
    <> concatMap scanned ["hatchling-1.32.4", "packaging-26.3", "pathspec-1.1.1", "pluggy-1.7.0", "tomlkit-0.15.2", "trove_classifiers-2026.9.21.13"]
    <> dryRun
    <> backend "flit-core" "4.1.0"
    <> scanned "flit_core-4.1.0"
    <> [ "tar HERMETIC -C WORK/stage -cJf OUT/codex-as-mcp-2026.6.29.1-deps.tar.xz sdists",
         "# packed"
       ]
  where
    fetched base top =
      [ "wget -O WORK/stage/sdists/" <> top <> ".tar.gz " <> base <> top <> ".tar.gz",
        "tar -xzf WORK/stage/sdists/" <> top <> ".tar.gz -C WORK/unpack-" <> top <> ".tar.gz"
      ]
    scanned top =
      [ "tar -tzf WORK/stage/sdists/" <> top <> ".tar.gz",
        "tar -xOf WORK/stage/sdists/" <> top <> ".tar.gz " <> top <> "/pyproject.toml"
      ]
    dryRun =
      [ "uv venv --python /usr/bin/python3.13 WORK/uv-backend-plan-*/venv",
        "uv pip install --python WORK/uv-backend-plan-*/venv/bin/python --dry-run --no-binary :all: --no-progress -v -r WORK/uv-backend-plan-*/requirements.txt"
      ]
    backend name version =
      ("/usr/bin/python3.13 WORK/uv-sdist-url-*/sdist_url.py " <> name <> " " <> version)
        : fetched "https://files.pythonhosted.org/packages/backend/" (T.replace "-" "_" name <> "-" <> version)

-- | Every command of a successful run fails once. The error reaches the
-- caller, nothing runs after it, and no archive is left.
testEveryStepFails :: IO ()
testEveryStepFails = do
  world <- codexWorld
  commands <- length . ocRequests <$> build world
  assertTrue "the successful run has commands" (commands > 40)
  for_ [1 .. commands] $ \step -> do
    outcome <- build world {wdFailAt = Just step}
    err <- assertLeft ("step " <> show step) (ocResult outcome)
    assertTrue ("the error of step " <> show step <> " is reported: " <> show err) (("broken at step " <> T.pack (show step)) `T.isSuffixOf` err)
    assertEq "commands that ran" step (length (ocRequests outcome))
    assertEq "nothing happens after the failure" (ocLog outcome) (take (length (ocLog outcome)) successLog)

testNoSpace :: IO ()
testNoSpace = do
  outcome <- buildWith (\ops -> ops {udoFreeBytes = nearlyFull}) =<< codexWorld
  err <- assertLeft "too little space" (ocResult outcome)
  assertTrue (show err) ("work tree after clone exceeds free temp space: " `T.isPrefixOf` err)
  assertEq "nothing after the clone" (take 3 successLog) (ocLog outcome)

testUnknownCommand :: IO ()
testUnknownCommand = do
  fake <- newFake [] Nothing [realTar]
  let request = ProcessRequest {prMode = ExecCmd "uv" ["lock"], prCwd = Nothing, prEnv = Nothing, prStdin = "", prMeasure = Untimed}
  answered <- try (fkRun fake request)
  case answered of
    Left (HUnitFailure _ reason) -> assertTrue "names the command" ("uv lock" `T.isInfixOf` T.pack (show reason))
    Right _ -> assertFailure "an unknown command was answered"

testLockSubdirectory :: IO ()
testLockSubdirectory = do
  world <- indexWorld "plain==3.2.1\n"
  outcome <- build world {wdSub = Just "python/server"}
  files <- assertRight "build" (ocResult outcome)
  assertEq "packed" ["sdists/plain-3.2.1.tar.gz"] (Map.keys files)
  assertEq
    "uv runs in the subdirectory"
    ["(WORK/src/python/server) uv sync --frozen --all-groups --no-install-project --python 3.13", "(WORK/src/python/server) uv pip freeze"]
    (filter ("(WORK/src" `T.isPrefixOf`) (ocLog outcome))

testForkedName :: IO ()
testForkedName = do
  world <- indexWorld =<< fixture "uv/index.freeze"
  outcome <- build world
  files <- assertRight "build" (ocResult outcome)
  assertEq
    "installed versions"
    ["sdists/dotty_name-1.1.0.tar.gz", "sdists/forked-2.0.0.tar.gz", "sdists/plain-3.2.1.tar.gz"]
    (Map.keys files)

testVersionNotLocked :: IO ()
testVersionNotLocked = do
  world <- indexWorld "forked==3.0.0\n"
  refusedBeforeDownload world $ \err ->
    assertEq "names the distribution and both versions" "uv.lock has no forked 3.0.0 (it locks 1.0.0, 2.0.0)" err

testRefusedSources :: IO ()
testRefusedSources = do
  freeze <- fixture "uv/sources.freeze"
  world <- worldOf "uv/sources.uv.lock" freeze [] []
  refusedBeforeDownload world $
    assertEq
      "every dependency is named"
      ( "uv dependencies from outside a package index cannot be packed: "
          <> "archdep comes from an archive (../arch/archdep-0.3.0.tar.gz), "
          <> "localdep comes from a directory (../local), "
          <> "file:///work/sources/libs/member is an editable install, "
          <> "tool comes from git (file:///work/gitsrc?branch=main#4b8652e25cd9aa6dd6f4810b7d0d4b83f068c674)"
      )

testRefusedLocal :: IO ()
testRefusedLocal = do
  freeze <- fixture "uv/local.freeze"
  world <- worldOf "uv/local.uv.lock" freeze [] []
  refusedBeforeDownload world $
    assertEq
      "both are named"
      ( "uv dependencies from outside a package index cannot be packed: "
          <> "flatdep comes from a local package index (../flat), "
          <> "urldep comes from a direct URL (http://127.0.0.1:8765/urldep-2.0.1-py3-none-any.whl)"
      )

testUnselectedGit :: IO ()
testUnselectedGit = do
  world <- worldOf "uv/sources.uv.lock" "plain==3.2.1\n" [("plain-3.2.1.tar.gz", sdist "plain-3.2.1" (Just []) [])] []
  files <- assertRight "build" . ocResult =<< build world
  assertEq "packed" ["sdists/plain-3.2.1.tar.gz"] (Map.keys files)

testUnreadableFreeze :: IO ()
testUnreadableFreeze = do
  world <- indexWorld "plain==3.2.1\nplain 3.2.1\n"
  refusedBeforeDownload world $
    assertEq "names the line" "could not read uv pip freeze line: plain 3.2.1"

-- | Packing fails after @uv pip freeze@, with nothing downloaded.
refusedBeforeDownload :: World -> (T.Text -> IO ()) -> IO ()
refusedBeforeDownload world check = do
  outcome <- build world
  check =<< assertLeft "refused" (ocResult outcome)
  assertEq "the last command" "(WORK/src) uv pip freeze" (lastCommand outcome)

lastCommand :: Outcome -> T.Text
lastCommand outcome =
  fromMaybe "" (find (not . ("# " `T.isPrefixOf`)) (reverse (ocLog outcome)))

------------------------------------------------------------------------
-- Hashes
------------------------------------------------------------------------

testLockedHashMismatch :: IO ()
testLockedHashMismatch = do
  world <- codexWorld
  let tampered = [(file, if file == "rpds_py-0.27.0.tar.gz" then body <> "x" else body) | (file, body) <- wdFiles world]
  outcome <- build world {wdFiles = tampered}
  err <- assertLeft "wrong hash" (ocResult outcome)
  assertTrue ("names the file: " <> show err) ("hash mismatch for rpds_py-0.27.0.tar.gz: expected " `T.isPrefixOf` err)
  assertTrue "not unpacked, not vendored" ("wget -O WORK/stage/sdists/rpds_py-0.27.0.tar.gz " `T.isPrefixOf` lastCommand outcome)

testBackendHashMismatch :: IO ()
testBackendHashMismatch = do
  world <- codexWorld
  outcome <- build world {wdLookup = \url _ -> url <> "\n" <> T.replicate 64 "0" <> "\n"}
  err <- assertLeft "wrong hash" (ocResult outcome)
  assertTrue ("names the file: " <> show err) ("hash mismatch for hatchling-1.32.4.tar.gz: expected " `T.isPrefixOf` err)
  assertTrue "not unpacked" ("wget -O WORK/stage/sdists/hatchling-1.32.4.tar.gz " `T.isPrefixOf` lastCommand outcome)

testIncompleteLockEntry :: IO ()
testIncompleteLockEntry = do
  world <- indexWorld "plain==3.2.1\n"
  let (upToHash, _) = T.breakOn "\", hash" (snd (T.breakOn "plain-3.2.1.tar.gz" (wdLock world)))
      hashPart = T.takeWhile (/= '}') (T.drop (T.length upToHash + 1) (snd (T.breakOn "plain-3.2.1.tar.gz" (wdLock world))))
  refusedBeforeDownload world {wdLock = T.replace hashPart " " (wdLock world)} $
    assertEq "no hash" "uv.lock has no hash for plain-3.2.1.tar.gz"
  let withoutSdist = T.unlines (filter (not . ("plain-3.2.1.tar.gz" `T.isInfixOf`)) (T.lines (wdLock world)))
  refusedBeforeDownload world {wdLock = withoutSdist} $
    assertEq "no sdist" "selected distribution plain 3.2.1 has no sdist"

testLookupWithoutHash :: IO ()
testLookupWithoutHash = do
  world <- codexWorld
  for_ [\_ _ -> "", const, \url _ -> url <> "\nNone", \_ hash -> "None\n" <> hash] $ \printed -> do
    outcome <- build world {wdLookup = printed}
    err <- assertLeft "incomplete lookup" (ocResult outcome)
    assertEq "names the file" "hatchling-1.32.4.tar.gz: pypi sdist lookup did not print a URL and a SHA-256" err
    assertTrue "no download" ("/usr/bin/python3.13 " `T.isPrefixOf` lastCommand outcome)

------------------------------------------------------------------------
-- Rust sdists and backends
------------------------------------------------------------------------

testRustWithVendor :: IO ()
testRustWithVendor = do
  let body = sdist "plain-3.2.1" (Just []) [("Cargo.toml", "[package]\n"), ("vendor/libc/lib.rs", "")]
  world <- plainWorld body [] []
  outcome <- build world
  files <- assertRight "build" (ocResult outcome)
  assertEq "packed as downloaded" (Just body) (Map.lookup "sdists/plain-3.2.1.tar.gz" files)
  assertTrue "no cargo vendor" (not (any ("cargo vendor" `T.isInfixOf`) (ocLog outcome)))

testSetuptoolsFallback :: IO ()
testSetuptoolsFallback = do
  setuptools <- fixture "uv/backend-dry-run-setuptools.log"
  let backends = [(top <> ".tar.gz", sdist top (Just []) []) | top <- ["packaging-26.3", "setuptools-84.0.0", "wheel-0.48.0"]]
  for_ [Nothing, Just "[project]\nname = \"plain\"\n"] $ \pyproject -> do
    let body = sdist "plain-3.2.1" Nothing [("pyproject.toml", text) | Just text <- [pyproject]]
    world <- plainWorld body backends [(["setuptools", "wheel"], setuptools)]
    files <- assertRight "build" . ocResult =<< build world
    assertEq
      "setuptools and wheel are packed"
      ["sdists/packaging-26.3.tar.gz", "sdists/plain-3.2.1.tar.gz", "sdists/setuptools-84.0.0.tar.gz", "sdists/wheel-0.48.0.tar.gz"]
      (Map.keys files)

testBuildForms :: IO ()
testBuildForms = do
  flitCore <- fixture "uv/backend-dry-run-flit-core.log"
  for_
    [ ("header with spaces", "[ build-system ]\nrequires = [\"flit_core>=3.3\"]\n"),
      ( "table name inside a text",
        "[project]\ndescription = \"\"\"\n[build-system]\nrequires = [\"wrong\"]\n\"\"\"\n[build-system]\nrequires = [\"flit_core>=3.3\"]\n"
      )
    ]
    $ \(label, pyproject) -> do
      world <-
        plainWorld
          (sdist "plain-3.2.1" Nothing [("pyproject.toml", pyproject)])
          [("flit_core-4.1.0.tar.gz", sdist "flit_core-4.1.0" (Just []) [])]
          [(["flit_core>=3.3"], flitCore)]
      files <- assertRight label . ocResult =<< build world
      assertEq label ["sdists/flit_core-4.1.0.tar.gz", "sdists/plain-3.2.1.tar.gz"] (Map.keys files)

testBrokenPyproject :: IO ()
testBrokenPyproject = do
  outcome <- build =<< plainWorld (sdist "plain-3.2.1" Nothing [("pyproject.toml", "[build-system]\nrequires = [\n")]) [] []
  err <- assertLeft "broken" (ocResult outcome)
  assertEq "names the distribution" "plain-3.2.1.tar.gz: unreadable pyproject.toml" err
  assertEq "nothing runs afterwards" "tar -xOf WORK/stage/sdists/plain-3.2.1.tar.gz plain-3.2.1/pyproject.toml" (last (ocLog outcome))

testBackendAlreadyStaged :: IO ()
testBackendAlreadyStaged = do
  flitCore <- fixture "uv/backend-dry-run-flit-core.log"
  world0 <- indexWorld "dotty-name==1.1.0\nplain==3.2.1\n"
  let files =
        [ ("dotty_name-1.1.0.tar.gz", sdist "dotty_name-1.1.0" (Just ["flit_core>=3.3"]) []),
          ("plain-3.2.1.tar.gz", sdist "plain-3.2.1" (Just ["flit_core>=3.2"]) []),
          ("flit_core-4.1.0.tar.gz", sdist "flit_core-4.1.0" (Just []) [])
        ]
  outcome <-
    build
      world0
        { wdLock = foldr recordHash (wdLock world0) files,
          wdFiles = files,
          wdPlans = [(["flit_core>=3.3"], flitCore), (["flit_core>=3.2"], flitCore)]
        }
  _ <- assertRight "build" (ocResult outcome)
  let count needle = length (filter (needle `T.isInfixOf`) (ocLog outcome))
  assertEq "both lists are resolved" 2 (count "--dry-run")
  assertEq "one lookup" 1 (count "sdist_url.py flit-core 4.1.0")
  assertEq "one download" 1 (count "wget -O WORK/stage/sdists/flit_core-4.1.0.tar.gz")

testSeveralPyprojects :: IO ()
testSeveralPyprojects = do
  let body = tarGz [("plain-3.2.1/pyproject.toml", ""), ("other/pyproject.toml", "")]
  err <- assertLeft "ambiguous" . ocResult =<< build =<< plainWorld body [] []
  assertEq "error" "sdist has multiple top-level pyproject.toml files" err

-- | Each backend needs the next one. The first round reads the locked sdist,
-- and the last one finds nothing new.
testRoundLimit :: IO ()
testRoundLimit = do
  flitCore <- fixture "uv/backend-dry-run-flit-core.log"
  let chain n = do
        let name i = "link" <> T.pack (show (i :: Int))
            next i = [name (i + 1) | i < n]
            planFor i = T.replace "flit_core" (name i) (T.replace "flit-core" (name i) flitCore)
        world <-
          plainWorld
            (sdist "plain-3.2.1" (Just (next 0)) [])
            [(name i <> "-4.1.0.tar.gz", sdist (name i <> "-4.1.0") (Just (next i)) []) | i <- [1 .. n]]
            [([name i], planFor i) | i <- [1 .. n]]
        ocResult <$> build world
  files <- assertRight "eight rounds" =<< chain 6
  assertEq "all links are packed" 7 (Map.size files)
  err <- assertLeft "a ninth round" =<< chain 7
  assertEq "error" "build-backend closure did not settle" err

testPackWithoutFile :: IO ()
testPackWithoutFile = do
  world <- indexWorld "plain==3.2.1\n"
  outcome <- buildWith (\ops -> ops {udoPack = \_ _ -> pure (Right ())}) world
  err <- assertLeft "no file" (ocResult outcome)
  assertTrue (show err) ("Uv deps pack did not produce tarball at " `T.isPrefixOf` err)

testNoInterpreterDownload :: IO ()
testNoInterpreterDownload = do
  outcome <- build =<< codexWorld
  let settings = [[value | ("UV_PYTHON_DOWNLOADS", value) <- env] | req <- ocRequests outcome, Just ("uv", sub : _) <- [exec req], sub /= "pip" || "--dry-run" `elem` maybe [] snd (exec req), Just env <- [prEnv req]]
  assertEq "sync, two venvs and two dry runs" (replicate 5 ["never"]) settings

------------------------------------------------------------------------
-- Slot probe
------------------------------------------------------------------------

data Probe = Probe
  { pbSub :: Maybe FilePath,
    pbSlots :: [T.Text],
    -- | Slots with an interpreter.
    pbInstalled :: [String],
    -- | Slots whose sync succeeds.
    pbSyncs :: [String],
    pbFailAt :: Maybe Int
  }

probe :: Probe -> IO (Either T.Text (Set.Set T.Text), [T.Text])
probe setup = do
  tmp <- getTemporaryDirectory
  fake <- newFake [(tmp, "TMP")] (pbFailAt setup) [gitClone [("python/uv.lock", "")], uvProbe]
  result <- productionProbeUvSync (fkRun fake) "kky42" "codex-as-mcp" "v1" (pbSub setup) (pbSlots setup)
  (result,) <$> fkLog fake
  where
    uvProbe req = case exec req of
      Just ("uv", ["python", "find", slot]) ->
        Just . pure $
          if slot `elem` pbInstalled setup
            then ok ("/usr/bin/python" <> T.pack slot <> "\n")
            else failed ("error: No interpreter found for Python " <> slot)
      Just ("uv", "sync" : args) ->
        Just . pure $ if last args `elem` pbSyncs setup then ok "" else failed "no solution"
      _ -> Nothing

threeSlots :: Probe
threeSlots =
  Probe
    { pbSub = Just "python",
      pbSlots = ["3.14", "3.13", "3.12"],
      pbInstalled = ["3.12", "3.13", "3.14"],
      pbSyncs = ["3.12", "3.13"],
      pbFailAt = Nothing
    }

probeClone :: T.Text
probeClone = "git clone --depth 1 --branch v1 https://github.com/kky42/codex-as-mcp.git TMP/uv-probe-*/src"

probed :: T.Text -> [T.Text]
probed slot =
  [ "uv python find " <> slot,
    "(TMP/uv-probe-*/src/python) uv sync --frozen --all-groups --no-install-project --python " <> slot
  ]

testProbeOrder :: IO ()
testProbeOrder = do
  (result, ran) <- probe threeSlots
  assertEq "first slot that syncs" (Right (Set.singleton "3.13")) result
  assertEq "one clone, and no slot after the first success" (probeClone : concatMap probed ["3.14", "3.13"]) ran

testProbeNoSlot :: IO ()
testProbeNoSlot = do
  (result, ran) <- probe threeSlots {pbSyncs = []}
  assertEq "nothing syncs" (Right Set.empty) result
  assertEq "every slot is tried" (probeClone : concatMap probed ["3.14", "3.13", "3.12"]) ran

testProbeMissingInterpreter :: IO ()
testProbeMissingInterpreter = do
  (result, ran) <- probe threeSlots {pbInstalled = ["3.13"]}
  assertEq "names the slot" (Left "python slot 3.14 is not installed") result
  assertEq "stops there" [probeClone, "uv python find 3.14"] ran

testProbeCloneFailure :: IO ()
testProbeCloneFailure = do
  (result, ran) <- probe threeSlots {pbFailAt = Just 1}
  assertEq "git's error" (Left "git clone failed: broken at step 1") result
  assertEq "stops there" [probeClone] ran

testProbeMissingProject :: IO ()
testProbeMissingProject = do
  (result, ran) <- probe threeSlots {pbSub = Just "elsewhere"}
  err <- assertLeft "missing directory" result
  assertTrue (show err) ("uv project directory is missing: " `T.isPrefixOf` err && "/src/elsewhere" `T.isSuffixOf` err)
  assertEq "no uv command" [probeClone] ran

testProbeNoSlots :: IO ()
testProbeNoSlots = do
  (result, ran) <- probe threeSlots {pbSlots = []}
  assertEq "no slot" (Right Set.empty) result
  assertEq "nothing runs" [] ran
