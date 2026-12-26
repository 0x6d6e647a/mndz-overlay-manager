{-# LANGUAGE OverloadedStrings #-}

-- | The pdm deps builder, driven through fake tools.
module Test.PdmBuilder (tests, wheelTools) where

import CLI.Jobs (newPackSlot)
import Control.Monad (void)
import Data.Aeson (Value (..), eitherDecodeStrict, encode, object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (for_, toList)
import Data.List (find)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8, encodeUtf8)
import System.Directory (listDirectory)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.FakeTools
import Test.Support (nearlyFull, plentyOfSpace, pythonSlots)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Pdm.Deps
import Update.Process (ProcessRequest (..))
import Update.Uv.Python (PythonSlotInventory)

tests :: TestTree
tests =
  testGroup
    "PdmBuilder"
    [ testCase "packs the dev set and the build backends" testSuccess,
      testCase "a failed command ends packing" testEveryStepFails,
      testCase "too little free space after the clone" testNoSpace,
      testCase "lock in a subdirectory" testLockSubdirectory,
      testCase "missing lock" testMissingLock,
      testCase "a direct dependency with Windows-only edges is packed" testWindowsOnlyEdges,
      testCase "a yanked file that the lock names is packed" testYankedLockedFile,
      testCase "choice of an unlocked backend" testBackendChoice,
      testCase "the slot's version decides on an unlocked backend" testBackendPython,
      testCase "a dotted backend name finds the lock entry" testDottedBackend,
      testCase "locked sdist backends are followed, up to a limit" testRoundLimit,
      testCase "an sdist without a build-system table" testSetuptoolsFallback,
      testCase "an sdist with an inline build-system table" testInlineTable,
      testCase "an sdist whose pyproject.toml is broken" testBrokenPyproject,
      testCase "the second sdist is not unpacked after the first fails" testFirstUnpackFails,
      testCase "file with a wrong hash" testHashMismatch,
      testCase "file missing from the package index" testFileNotOnPypi,
      testCase "unreadable package index response" testUnreadableResponse,
      testCase "unusable project file" testProjectFile,
      testCase "dry run that lists nothing" testNothingToDo,
      testCase "dry run that the lock does not match" testSelectionNotLocked,
      testCase "pack step without a file" testPackWithoutFile,
      testCase "pdm never locks or exports" testPdmGuard
    ]

------------------------------------------------------------------------
-- The world the builder runs in
------------------------------------------------------------------------

data World = World
  { wdLock :: T.Text,
    wdSub :: Maybe FilePath,
    wdProject :: T.Text,
    wdSummary :: T.Text,
    -- | Package index responses by the path between @pypi/@ and @/json@.
    wdPypi :: [(T.Text, T.Text)],
    -- | Every file that can be downloaded.
    wdFiles :: [(T.Text, BS.ByteString)],
    wdFailAt :: Maybe Int
  }

data Outcome = Outcome
  { ocResult :: Either T.Text (Map.Map FilePath BS.ByteString),
    ocLog :: [T.Text],
    ocRequests :: [ProcessRequest]
  }

build :: World -> IO Outcome
build = buildWith id

buildWith :: (PdmDepsOps -> PdmDepsOps) -> World -> IO Outcome
buildWith = buildOn (pythonSlots [("3.13", "3.13.18_p1", ["amd64"]), ("3.13", "3.13.19", ["~amd64"])])

buildOn :: PythonSlotInventory -> (PdmDepsOps -> PdmDepsOps) -> World -> IO Outcome
buildOn slots change world =
  withSystemTempDirectory "pdm-builder" $ \tmp -> do
    slot <- newPackSlot
    let work = tmp </> "work"
        out = tmp </> "out"
    fake <-
      newFake
        [(work, "WORK"), (out, "OUT")]
        (wdFailAt world)
        (tools world)
    let progress =
          PdmDepsProgress
            { pdpOnCloneStart = fkNote fake "# clone",
              pdpOnCloneDone = fkNote fake "# cloned",
              pdpOnPackStart = fkNote fake "# pack",
              pdpOnPackDone = fkNote fake "# packed"
            }
        ops = change ((mkPdmDepsOps 1 slot (fkRun fake)) {pdoFreeBytes = plentyOfSpace})
    result <-
      buildPdmDepsTarball ops slots progress "regen100" "cmake-language-server" "v0.1.11" (wdSub world) "3.13" work out "cmake-language-server-0.1.11-deps.tar.xz"
    files <- case result of
      Left err -> do
        assertEq "no archive is left behind" [] =<< listDirectory out
        pure (Left err)
      Right path -> do
        assertEq "archive path" (out </> "cmake-language-server-0.1.11-deps.tar.xz") path
        Right <$> archiveFiles path
    Outcome files <$> fkLog fake <*> fkRequests fake

-- | Every program the builder may run.
tools :: World -> [Tool]
tools world =
  [gitClone [(inProject "pdm.lock", wdLock world), (inProject "pyproject.toml", wdProject world)], pdm world, wget world, realTar]
  where
    inProject name = maybe name (</> name) (wdSub world)

-- | The tools for a small project that packs one wheel of @six@.
wheelTools :: IO [Tool]
wheelTools = tools <$> selecting [] [("six", "1.16.0", "six-1.16.0-py2.py3-none-any.whl", "six")]

pdm :: World -> Tool
pdm world req = case exec req of
  Just ("pdm", ["use", "-f", interpreter]) -> Just (pure (ok ("Using Python interpreter: " <> T.pack interpreter <> "\n")))
  Just ("pdm", ["sync", "-G", "dev", "--dry-run"]) -> Just (pure (ok (wdSummary world)))
  _ -> Nothing

wget :: World -> Tool
wget world req = case exec req of
  Just ("wget", ["-O", dest, url]) -> Just $
    case served (T.pack url) of
      Just body -> ok "" <$ BS.writeFile dest body
      Nothing -> assertFailure ("nothing to download at " <> url)
  _ -> Nothing
  where
    served url
      | Just path <- T.stripSuffix "/json" =<< T.stripPrefix "https://pypi.org/pypi/" url = encodeUtf8 <$> lookup path (wdPypi world)
      | otherwise = lookup (T.takeWhileEnd (/= '/') url) (wdFiles world)

project :: [T.Text] -> T.Text
project requires =
  T.unlines
    [ "[project]",
      "name = \"cmake-language-server\"",
      "[build-system]",
      "requires = " <> T.pack (show requires)
    ]

-- | A dry-run summary in the captured form.
summary :: [(T.Text, T.Text)] -> T.Text
summary picks = T.unlines ("Packages to add:" : ["  - " <> name <> " " <> version | (name, version) <- picks])

-- | The real package: twelve pure wheels, the @coverage@ sdist with its
-- @setuptools@ backend, and the project's own backend.
cmakeWorld :: IO World
cmakeWorld = do
  lock <- fixture "pdm/cmake-language-server.pdm.lock"
  dryRun <- fixture "pdm/cmake-language-server.dry-run"
  coverage <- fixture "pypi/coverage-7.4.4.json"
  backend <- fixture "pypi/pdm-backend.json"
  let files = ("coverage-7.4.4.tar.gz", sdist "coverage-7.4.4" (Just ["setuptools"]) []) : [(file, wheel file) | (_, _, file) <- cmakeWheels]
      backends = [(file, wheel file) | file <- ["pdm_backend-2.5.0-py3-none-any.whl", "setuptools-84.2.0-py3-none-any.whl"]]
  releases <- traverse (\(name, version, file) -> (name <> "/" <> version,) <$> releaseJson [file]) cmakeWheels
  setuptools <- projectJson [("84.2.0", recorded backends "setuptools-84.2.0-py3-none-any.whl")]
  pure
    World
      { wdLock = foldr recordHash lock files,
        wdSub = Nothing,
        wdProject = project ["pdm-backend"],
        wdSummary = dryRun,
        wdPypi = ("coverage/7.4.4", coverage) : ("pdm-backend", foldr recordHash backend backends) : ("setuptools", setuptools) : releases,
        wdFiles = files <> backends,
        wdFailAt = Nothing
      }
  where
    recorded backends file = [(file, maybe "" sha256 (lookup file backends))]

wheel :: T.Text -> BS.ByteString
wheel file = "wheel " <> encodeUtf8 file

cmakeWheels :: [(T.Text, T.Text, T.Text)]
cmakeWheels =
  [ ("attrs", "23.2.0", "attrs-23.2.0-py3-none-any.whl"),
    ("cattrs", "23.2.3", "cattrs-23.2.3-py3-none-any.whl"),
    ("cmakelang", "0.6.13", "cmakelang-0.6.13-py3-none-any.whl"),
    ("iniconfig", "2.0.0", "iniconfig-2.0.0-py3-none-any.whl"),
    ("lsprotocol", "2023.0.1", "lsprotocol-2023.0.1-py3-none-any.whl"),
    ("packaging", "24.0", "packaging-24.0-py3-none-any.whl"),
    ("pluggy", "1.4.0", "pluggy-1.4.0-py3-none-any.whl"),
    ("pygls", "1.3.1", "pygls-1.3.1-py3-none-any.whl"),
    ("pytest", "8.1.1", "pytest-8.1.1-py3-none-any.whl"),
    ("pytest-cov", "5.0.0", "pytest_cov-5.0.0-py3-none-any.whl"),
    ("pytest-datadir", "1.5.0", "pytest_datadir-1.5.0-py3-none-any.whl"),
    ("six", "1.16.0", "six-1.16.0-py2.py3-none-any.whl")
  ]

-- | The same project, with these locked files selected and nothing else.
-- Each file is @(name, version, file, body)@.
selecting :: [T.Text] -> [(T.Text, T.Text, T.Text, BS.ByteString)] -> IO World
selecting projectRequires picks = do
  world <- cmakeWorld
  releases <- traverse (\(name, version, file, _) -> (name <> "/" <> version,) <$> releaseJson [file]) picks
  let files = [(file, body) | (_, _, file, body) <- picks]
  pure
    world
      { wdLock = foldr recordHash (wdLock world) files,
        wdProject = project projectRequires,
        wdSummary = summary [(name, version) | (name, version, _, _) <- picks],
        wdPypi = releases <> wdPypi world,
        wdFiles = files <> wdFiles world
      }

-- | A release response with these files, each a copy of a captured entry with
-- another name and URL.
releaseJson :: [T.Text] -> IO T.Text
releaseJson files = do
  entry <- capturedFile
  pure (toText (object ["urls" .= [entry file (T.replicate 64 "0") | file <- files]]))

-- | A project response with these releases, each with files and their hashes.
projectJson :: [(T.Text, [(T.Text, T.Text)])] -> IO T.Text
projectJson releases = do
  entry <- capturedFile
  pure (toText (object ["releases" .= object [Key.fromText version .= [entry file hash | (file, hash) <- files] | (version, files) <- releases]]))

capturedFile :: IO (T.Text -> T.Text -> Value)
capturedFile = do
  response <- decoded =<< fixture "pypi/coverage-7.4.4.json"
  case response of
    Object top
      | Just (Array urls) <- KM.lookup "urls" top,
        Object first : _ <- toList urls -> pure $ \file hash ->
          Object $
            KM.insert "filename" (String file) $
              KM.insert "url" (String (filesUrl <> file)) $
                KM.insert "digests" (object ["sha256" .= hash]) first
    _ -> assertFailure "the captured response has no files"

-- | The captured backend response with only these releases.
backendReleases :: [T.Text] -> World -> IO World
backendReleases versions world = do
  response <- decoded . (\text -> foldr recordHash text files) =<< fixture "pypi/pdm-backend.json"
  case response of
    Object top | Just (Object releases) <- KM.lookup "releases" top -> do
      let kept = KM.filterWithKey (\version _ -> Key.toText version `elem` versions) releases
      pure
        world
          { wdPypi = ("pdm-backend", toText (object ["releases" .= kept])) : wdPypi world,
            wdFiles = files <> wdFiles world
          }
    _ -> assertFailure "the captured response has no releases"
  where
    files = [(file, wheel file) | version <- versions, let file = "pdm_backend-" <> version <> "-py3-none-any.whl"]

filesUrl :: T.Text
filesUrl = "https://files.pythonhosted.org/packages/"

decoded :: T.Text -> IO Value
decoded = assertRight "captured JSON" . eitherDecodeStrict . encodeUtf8

toText :: Value -> T.Text
toText = decodeUtf8 . BL.toStrict . encode

lastCommand :: Outcome -> T.Text
lastCommand outcome =
  fromMaybe "" (find (not . ("# " `T.isPrefixOf`)) (reverse (ocLog outcome)))

------------------------------------------------------------------------
-- Packing
------------------------------------------------------------------------

testSuccess :: IO ()
testSuccess = do
  world <- cmakeWorld
  outcome <- build world
  files <- assertRight "build" (ocResult outcome)
  assertEq "commands and progress" successLog (ocLog outcome)
  assertEq
    "archive members, without colorama"
    (Map.fromList [(T.unpack ("dists/" <> file), body) | (file, body) <- wdFiles world])
    files

successLog :: [T.Text]
successLog =
  [ "# clone",
    "git clone --depth 1 --branch v0.1.11 https://github.com/regen100/cmake-language-server.git WORK/src",
    "# cloned",
    "(WORK/src) pdm use -f /usr/bin/python3.13",
    "(WORK/src) pdm sync -G dev --dry-run",
    "# pack",
    asked "pdm-backend"
  ]
    <> concatMap locked (take 3 cmakeWheels)
    <> [ asked "coverage/7.4.4",
         "wget -O WORK/stage/dists/coverage-7.4.4.tar.gz https://files.pythonhosted.org/packages/bf/d5/f809d8b630cf4c11fe490e20037a343d12a74ec2783c6cdb5aee725e7137/coverage-7.4.4.tar.gz"
       ]
    <> concatMap locked (drop 3 cmakeWheels)
    <> [ "wget -O WORK/stage/dists/pdm_backend-2.5.0-py3-none-any.whl https://files.pythonhosted.org/packages/5e/a6/c743c589188f9e45e1a7c8f3e2e725f9b5df5decd72779fbfc1695b45866/pdm_backend-2.5.0-py3-none-any.whl",
         "tar -xzf WORK/stage/dists/coverage-7.4.4.tar.gz -C WORK/unpack/coverage_7_4_4_tar_gz",
         asked "setuptools",
         "wget -O WORK/stage/dists/setuptools-84.2.0-py3-none-any.whl " <> filesUrl <> "setuptools-84.2.0-py3-none-any.whl",
         "tar HERMETIC -C WORK/stage -cJf OUT/cmake-language-server-0.1.11-deps.tar.xz dists",
         "# packed"
       ]
  where
    asked path = "wget -O WORK/pypi-last.json https://pypi.org/pypi/" <> path <> "/json"
    locked (name, version, file) =
      [asked (name <> "/" <> version), "wget -O WORK/stage/dists/" <> file <> " " <> filesUrl <> file]

-- | Every command of a successful run fails once. The error reaches the
-- caller, nothing runs after it, and no archive is left.
testEveryStepFails :: IO ()
testEveryStepFails = do
  world <- cmakeWorld
  commands <- length . ocRequests <$> build world
  assertTrue "the successful run has commands" (commands > 30)
  for_ [1 .. commands] $ \step -> do
    outcome <- build world {wdFailAt = Just step}
    err <- assertLeft ("step " <> show step) (ocResult outcome)
    assertTrue ("the error of step " <> show step <> " is reported: " <> show err) (("broken at step " <> T.pack (show step)) `T.isSuffixOf` err)
    assertEq "commands that ran" step (length (ocRequests outcome))
    assertEq "nothing happens after the failure" (ocLog outcome) (take (length (ocLog outcome)) successLog)

testNoSpace :: IO ()
testNoSpace = do
  outcome <- buildWith (\ops -> ops {pdoFreeBytes = nearlyFull}) =<< cmakeWorld
  err <- assertLeft "too little space" (ocResult outcome)
  assertTrue (show err) ("work tree after clone exceeds free temp space: " `T.isPrefixOf` err)
  assertEq "nothing after the clone" (take 3 successLog) (ocLog outcome)

testLockSubdirectory :: IO ()
testLockSubdirectory = do
  world <- selecting [] [("six", "1.16.0", "six-1.16.0-py2.py3-none-any.whl", "six")]
  outcome <- build world {wdSub = Just "server"}
  files <- assertRight "build" (ocResult outcome)
  assertEq "packed" (Map.fromList [("dists/six-1.16.0-py2.py3-none-any.whl", "six")]) files
  assertEq
    "pdm runs in the subdirectory"
    ["(WORK/src/server) pdm use -f /usr/bin/python3.13", "(WORK/src/server) pdm sync -G dev --dry-run"]
    (filter ("(WORK/src" `T.isPrefixOf`) (ocLog outcome))

testMissingLock :: IO ()
testMissingLock = do
  world <- cmakeWorld
  outcome <- buildWith (\ops -> ops {pdoReadFile = \_ -> pdoReadFile ops "/nonexistent/pdm.lock"}) world
  err <- assertLeft "missing" (ocResult outcome)
  assertEq "names the path" "file is missing: /nonexistent/pdm.lock" err
  assertTrue "pdm does not run" ("git clone " `T.isPrefixOf` lastCommand outcome)

testWindowsOnlyEdges :: IO ()
testWindowsOnlyEdges = do
  world <- cmakeWorld
  lock <- fixture "pdm/windows-marker.pdm.lock"
  dryRun <- fixture "pdm/windows-marker.dry-run"
  let picks =
        [ ("clicky/8.1.7", "clicky-8.1.7-py3-none-any.whl"),
          ("colorish/0.4.6", "colorish-0.4.6-py3-none-any.whl"),
          ("dotty-name/1.1.0", "dotty.name-1.1.0-py3-none-any.whl"),
          ("ns-pkg-x/1.0", "ns.pkg_x-1.0-py3-none-any.whl")
        ]
      files = [(file, wheel file) | (_, file) <- picks]
  releases <- traverse (\(path, file) -> (path,) <$> releaseJson [file]) picks
  packed <-
    assertRight "build" . ocResult
      =<< build world {wdLock = foldr recordHash lock files, wdProject = project [], wdSummary = dryRun, wdPypi = releases, wdFiles = files}
  assertEq "everything pdm selected" (Set.fromList [T.unpack ("dists/" <> file) | (_, file) <- picks]) (Map.keysSet packed)

testYankedLockedFile :: IO ()
testYankedLockedFile = do
  world <- cmakeWorld
  response <- fixture "pypi/pytest-8.1.0.json"
  let file = "pytest-8.1.0-py3-none-any.whl"
      lock = T.replace "pytest-8.1.1" "pytest-8.1.0" (T.replace "version = \"8.1.1\"" "version = \"8.1.0\"" (wdLock world))
      yanked body =
        world
          { wdLock = recordHash (file, wheel file) lock,
            wdProject = project [],
            wdSummary = summary [("pytest", "8.1.0")],
            wdPypi = [("pytest/8.1.0", response)],
            wdFiles = [(file, body)]
          }
  outcome <- build (yanked (wheel file))
  files <- assertRight "build" (ocResult outcome)
  assertEq "packed" (Map.fromList [("dists/pytest-8.1.0-py3-none-any.whl", wheel file)]) files
  err <- assertLeft "its hash still counts" . ocResult =<< build (yanked "other bytes")
  assertTrue (show err) ("hash mismatch for pytest-8.1.0-py3-none-any.whl: " `T.isPrefixOf` err)

------------------------------------------------------------------------
-- Build backends
------------------------------------------------------------------------

testBackendChoice :: IO ()
testBackendChoice = do
  chosen "the newest final release" ["2.4.9", "2.4.10", "2.5.0", "2.0.0a4"] "2.5.0"
  chosen "numbers are compared as numbers" ["2.4.9", "2.4.10"] "2.4.10"
  chosen "a pre-release is not a candidate" ["0.0.0", "2.0.0a4"] "0.0.0"
  chosen "a yanked release is not a candidate" ["0.0.0", "2.0.3", "2.4.0"] "0.0.0"
  world <- backendReleases ["2.0.0a4"] =<< base
  outcome <- build world
  err <- assertLeft "only a pre-release" (ocResult outcome)
  assertEq "names the backend" "build backend pdm-backend has no final release with a pure wheel for python 3.13.18" err
  assertEq "nothing is packed" "wget -O WORK/pypi-last.json https://pypi.org/pypi/pdm-backend/json" (lastCommand outcome)
  where
    base = selecting ["pdm-backend"] [("six", "1.16.0", "six-1.16.0-py2.py3-none-any.whl", "six")]
    chosen label versions expected = do
      files <- assertRight label . ocResult =<< build =<< backendReleases versions =<< base
      assertEq
        label
        ["dists/pdm_backend-" <> expected <> "-py3-none-any.whl", "dists/six-1.16.0-py2.py3-none-any.whl"]
        (Map.keys files)

testBackendPython :: IO ()
testBackendPython = do
  packs "a patch release is excluded" ">=3.8" [("2.4.10", ">=3.8"), ("2.5.0", ">=3.9,!=3.13.4")] "2.5.0"
  packs "the previous minor version is the limit" ">=3.8" [("2.4.10", ">=3.8"), ("2.5.0", "<=3.13")] "2.4.10"
  packs "the project needs the testing version" ">=3.13.19" [("2.4.10", ">=3.8"), ("2.5.0", ">=3.13.19")] "2.5.0"
  world <- selecting ["pdm-backend"] []
  outcome <- buildOn (pythonSlots [("3.12", "3.12.12_p3", ["amd64"])]) id world
  assertEq "no such slot" (Left "no dev-lang/python ebuild of slot 3.13 in the Gentoo tree") (void (ocResult outcome))
  where
    packs label project' releases expected = do
      world <- selecting ["pdm-backend"] [("six", "1.16.0", "six-1.16.0-py2.py3-none-any.whl", "six")]
      entry <- capturedFile
      let file version = "pdm_backend-" <> version <> "-py3-none-any.whl"
          files = [(file version, wheel (file version)) | (version, _) <- releases]
          requiring spec = \case
            Object fields -> Object (KM.insert "requires_python" (String spec) fields)
            other -> other
          response = toText (object ["releases" .= object [Key.fromText version .= [requiring spec (entry (file version) (sha256 (wheel (file version))))] | (version, spec) <- releases]])
      outcome <-
        build
          world
            { wdLock = T.replace "[metadata]\n" ("[metadata]\nrequires_python = \"" <> project' <> "\"\n") (wdLock world),
              wdPypi = ("pdm-backend", response) : wdPypi world,
              wdFiles = files <> wdFiles world
            }
      packed <- assertRight label (ocResult outcome)
      assertEq label ["dists/" <> T.unpack (file expected), "dists/six-1.16.0-py2.py3-none-any.whl"] (Map.keys packed)

testDottedBackend :: IO ()
testDottedBackend = do
  world <- selecting [] [("coverage", "7.4.4", "coverage-7.4.4.tar.gz", sdist "coverage-7.4.4" (Just ["Pytest.Cov>=4"]) [])]
  outcome <- build world
  files <- assertRight "build" (ocResult outcome)
  assertEq "the locked pytest-cov" ["dists/coverage-7.4.4.tar.gz", "dists/pytest_cov-5.0.0-py3-none-any.whl"] (Map.keys files)
  assertTrue "no release list is fetched" (not (any ("pypi/pytest-cov/json" `T.isInfixOf`) (ocLog outcome)))

-- | Each locked sdist needs the next one, so each takes another round.
testRoundLimit :: IO ()
testRoundLimit = do
  world <- cmakeWorld
  let block = "[[package]]\n" <> fst (T.breakOn "\n[[package]]" (snd (T.breakOn "name = \"iniconfig\"" (wdLock world))))
      name i = "link" <> T.pack (show (i :: Int))
      entry i = T.unlines (filter (not . (".whl" `T.isInfixOf`)) (T.lines (T.replace "iniconfig" (name i) block)))
      chain n = do
        let file i = name i <> "-2.0.0.tar.gz"
            files = [(file i, sdist (name i <> "-2.0.0") (Just [name (i + 1) | i < n]) []) | i <- [1 .. n]]
        releases <- traverse (\i -> (name i <> "/2.0.0",) <$> releaseJson [file i]) [1 .. n]
        ocResult
          <$> build
            world
              { wdLock = foldr recordHash (T.unlines (map entry [1 .. n])) files,
                wdProject = project [],
                wdSummary = summary [(name 1, "2.0.0")],
                wdPypi = releases,
                wdFiles = files
              }
  files <- assertRight "eight rounds" =<< chain 8
  assertEq "all links are packed" 8 (Map.size files)
  err <- assertLeft "a ninth round" =<< chain 9
  assertEq "error" "pdm pack walk did not finish" err

testSetuptoolsFallback :: IO ()
testSetuptoolsFallback = do
  let body = sdist "coverage-7.4.4" Nothing []
  world <- selecting [] [("coverage", "7.4.4", "coverage-7.4.4.tar.gz", body)]
  response <- projectJson [("0.48.0", [("wheel-0.48.0-py3-none-any.whl", sha256 (wheel "wheel-0.48.0-py3-none-any.whl"))])]
  files <-
    assertRight "build" . ocResult
      =<< build
        world
          { wdPypi = ("wheel", response) : wdPypi world,
            wdFiles = ("wheel-0.48.0-py3-none-any.whl", wheel "wheel-0.48.0-py3-none-any.whl") : wdFiles world
          }
  assertEq
    "setuptools and wheel are packed"
    ["dists/coverage-7.4.4.tar.gz", "dists/setuptools-84.2.0-py3-none-any.whl", "dists/wheel-0.48.0-py3-none-any.whl"]
    (Map.keys files)

testInlineTable :: IO ()
testInlineTable = do
  let body = sdist "coverage-7.4.4" Nothing [("pyproject.toml", "build-system = { requires = [\"flit_core\"] }\n")]
      backendFile = "flit_core-4.1.0-py3-none-any.whl"
  world <- selecting [] [("coverage", "7.4.4", "coverage-7.4.4.tar.gz", body)]
  response <- projectJson [("4.1.0", [(backendFile, sha256 (wheel backendFile))])]
  files <- assertRight "build" . ocResult =<< build world {wdPypi = ("flit-core", response) : wdPypi world, wdFiles = (backendFile, wheel backendFile) : wdFiles world}
  assertEq "flit_core is packed" ["dists/coverage-7.4.4.tar.gz", "dists/flit_core-4.1.0-py3-none-any.whl"] (Map.keys files)

testBrokenPyproject :: IO ()
testBrokenPyproject = do
  let body = sdist "coverage-7.4.4" Nothing [("pyproject.toml", "[build-system]\nrequires = [\n")]
  outcome <- build =<< selecting [] [("coverage", "7.4.4", "coverage-7.4.4.tar.gz", body)]
  err <- assertLeft "broken" (ocResult outcome)
  assertEq "names the distribution" "coverage-7.4.4.tar.gz: unreadable pyproject.toml" err
  assertEq "nothing runs afterwards" "tar -xzf WORK/stage/dists/coverage-7.4.4.tar.gz -C WORK/unpack/coverage_7_4_4_tar_gz" (lastCommand outcome)

testFirstUnpackFails :: IO ()
testFirstUnpackFails = do
  world <-
    selecting
      []
      [ ("coverage", "7.4.4", "coverage-7.4.4.tar.gz", "not a gzip file"),
        ("iniconfig", "2.0.0", "iniconfig-2.0.0.tar.gz", sdist "iniconfig-2.0.0" (Just []) [])
      ]
  let sdistOnly = T.unlines (filter (not . ("iniconfig-2.0.0-py3" `T.isInfixOf`)) (T.lines (wdLock world)))
  outcome <- build world {wdLock = sdistOnly}
  err <- assertLeft "unreadable sdist" (ocResult outcome)
  assertTrue (show err) ("sdist unpack failed: " `T.isPrefixOf` err)
  assertEq "both were downloaded" 2 (length (filter ("wget -O WORK/stage/" `T.isPrefixOf`) (ocLog outcome)))
  assertEq "the last command" "tar -xzf WORK/stage/dists/coverage-7.4.4.tar.gz -C WORK/unpack/coverage_7_4_4_tar_gz" (lastCommand outcome)

------------------------------------------------------------------------
-- Bad data
------------------------------------------------------------------------

testHashMismatch :: IO ()
testHashMismatch = do
  world <- cmakeWorld
  let tampered broken = world {wdFiles = [(file, if file == broken then body <> "x" else body) | (file, body) <- wdFiles world]}
  for_ ["coverage-7.4.4.tar.gz", "pdm_backend-2.5.0-py3-none-any.whl"] $ \broken -> do
    outcome <- build (tampered broken)
    err <- assertLeft "wrong hash" (ocResult outcome)
    assertTrue ("names the file: " <> show err) (("hash mismatch for " <> broken <> ": expected ") `T.isPrefixOf` err)
    assertTrue "nothing runs afterwards" (("wget -O WORK/stage/dists/" <> broken) `T.isPrefixOf` lastCommand outcome)

testFileNotOnPypi :: IO ()
testFileNotOnPypi = do
  world <- cmakeWorld
  response <- releaseJson ["cattrs-23.2.3.tar.gz"]
  outcome <- build world {wdPypi = ("cattrs/23.2.3", response) : wdPypi world}
  err <- assertLeft "not listed" (ocResult outcome)
  assertEq "names the file" "pypi has no file cattrs-23.2.3-py3-none-any.whl" err
  assertEq "no later download" "wget -O WORK/pypi-last.json https://pypi.org/pypi/cattrs/23.2.3/json" (lastCommand outcome)

testUnreadableResponse :: IO ()
testUnreadableResponse =
  for_ [("attrs/23.2.0", "<html>", "unreadable pypi json: "), ("attrs/23.2.0", "{}", "Error in $"), ("pdm-backend", "<html>", "unreadable pypi json: "), ("pdm-backend", "{}", "Error in $")] $ \(path, body, expected) -> do
    world <- cmakeWorld
    outcome <- build world {wdPypi = (path, body) : wdPypi world}
    err <- assertLeft "unreadable" (ocResult outcome)
    assertTrue (show err) (expected `T.isPrefixOf` err)
    assertEq "nothing runs afterwards" ("wget -O WORK/pypi-last.json https://pypi.org/pypi/" <> path <> "/json") (lastCommand outcome)

testProjectFile :: IO ()
testProjectFile = do
  world <- cmakeWorld
  for_
    [ ("[build-system]\nrequires = []\n", "pyproject.toml has no project name"),
      ("[project]\nversion = \"1\"\n", "pyproject.toml has no project name"),
      ("[project", "unreadable pyproject.toml"),
      ("[project]\nname = \"x\"\n[build-system]\nrequires = 1\n", "build-system requires is not an array")
    ]
    $ \(body, expected) -> do
      outcome <- build world {wdProject = body}
      err <- assertLeft "unusable" (ocResult outcome)
      assertEq "error" ("cmake-language-server: " <> expected) err
      assertTrue "pdm does not run" ("git clone " `T.isPrefixOf` lastCommand outcome)

testNothingToDo :: IO ()
testNothingToDo = do
  world <- cmakeWorld
  synced <- fixture "pdm/nothing-to-do.dry-run"
  outcome <- build world {wdSummary = synced}
  err <- assertLeft "nothing listed" (ocResult outcome)
  assertEq "error" "pdm sync -G dev did not list the dev set" err
  assertEq "nothing runs afterwards" "(WORK/src) pdm sync -G dev --dry-run" (lastCommand outcome)

testSelectionNotLocked :: IO ()
testSelectionNotLocked = do
  world <- cmakeWorld
  err <- assertLeft "not locked" . ocResult =<< build world {wdSummary = summary [("six", "1.17.0")]}
  assertEq "names both" "pdm.lock has no distribution six 1.17.0" err

testPackWithoutFile :: IO ()
testPackWithoutFile = do
  world <- cmakeWorld
  err <- assertLeft "no file" . ocResult =<< buildWith (\ops -> ops {pdoPack = \_ _ -> pure (Right ())}) world
  assertTrue (show err) ("Pdm deps pack did not produce tarball at " `T.isPrefixOf` err)

testPdmGuard :: IO ()
testPdmGuard = do
  slot <- newPackSlot
  fake <- newFake [] Nothing []
  results <- traverse (pdoPdm (mkPdmDepsOps 1 slot (fkRun fake)) ".") [["lock"], ["export"], ["sync", "-d"], ["use", "--auto-install-max"]]
  assertEq "refused" (replicate 4 (Left "pdm arguments would fetch or refresh a lock")) results
  assertEq "nothing runs" [] =<< fkLog fake
