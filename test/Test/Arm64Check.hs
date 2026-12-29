{-# LANGUAGE OverloadedStrings #-}

-- | Opencode's arm64 build check. The check, and this module with it, lasts
-- until a smoke type tests arm64.
module Test.Arm64Check (tests) where

import CLI.Jobs (newPackSlot)
import Control.Monad (forM_, unless)
import Data.ByteString qualified as BS
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Word (Word8)
import Smoke.Type (allSmokeTypes, smokeTypeLabel, testsArm64OnAmd64)
import System.Directory
  ( Permissions (executable),
    createDirectoryIfMissing,
    doesPathExist,
    getPermissions,
    listDirectory,
    setPermissions,
  )
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.FakeTools (Fake (..), archiveFiles, exec, failed, gitClone, newFake, ok, realTar)
import Test.Support (plentyOfSpace)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Bun.Cache
  ( BunCacheOps (..),
    BunCacheProgress (..),
    BunPackagingMode (..),
    buildBunDepsTarball,
    mkBunCacheOps,
  )
import Update.Process (ProcessRequest (..), ProcessResult (..))

tests :: TestTree
tests =
  testGroup
    "Arm64Check"
    [ testCase "builds the arm64 program between install and pack" testBuilds,
      testCase "a failed build ends the unit with the end of its output" testBuildFails,
      testCase "a build without an arm64 program ends the unit" testNoProgram,
      testCase "a position-independent program counts" testPieCounts,
      testCase "a BunCache package has no arm64 build" testBunCacheSkips,
      testCase "no smoke type tests arm64 yet" testStillNeeded
    ]

data Run = Run
  { rnResult :: Either T.Text (Map FilePath BS.ByteString),
    -- | Commands and progress steps, without @tar@.
    rnLog :: [T.Text],
    -- | The environment that the build got.
    rnBuildEnv :: [Maybe [(String, T.Text)]],
    -- | Whether the output folder was there each time @tar@ started.
    rnOutputAtPack :: [Bool],
    -- | Whether it was there at the end.
    rnOutputLeft :: Bool
  }

-- | Run the whole builder. The build script answers with the result after it
-- wrote the files, given as path below its output folder, content and whether
-- they may be executed.
runBuilder :: BunPackagingMode FilePath -> ProcessResult -> [(FilePath, BS.ByteString, Bool)] -> IO Run
runBuilder mode answer files =
  withSystemTempDirectory "arm64-check" $ \tmp -> do
    slot <- newPackSlot
    atPack <- newIORef []
    let work = tmp </> "work"
        out = tmp </> "out"
        output = work </> "arm64-check"
        write path content = do
          createDirectoryIfMissing True (takeDirectory path)
          BS.writeFile path content
        bun req = case exec req of
          Just ("bun", ["--version"]) -> Just (pure (ok "1.5.0\n"))
          Just ("bun", "install" : _) ->
            Just $ ok "" <$ (write (work </> "src/node_modules/dep/index.js") "dep" *> write (work </> "bun-cache/dep/index.js") "dep")
          Just ("bun", "--bun" : _) -> Just $ do
            forM_ files $ \(path, content, runs) -> do
              write (output </> path) content
              old <- getPermissions (output </> path)
              setPermissions (output </> path) old {executable = runs}
            pure answer
          _ -> Nothing
        tar req = ((doesPathExist output >>= \there -> modifyIORef' atPack (<> [there])) *>) <$> realTar req
    fake <- newFake [(work, "WORK"), (out, "OUT")] Nothing [gitClone [("bun.lock", "{}")], bun, tar]
    let progress =
          BunCacheProgress
            { bcpOnCloneStart = pure (),
              bcpOnCloneDone = pure (),
              bcpOnInstallStart = fkNote fake "# install",
              bcpOnArm64Start = fkNote fake "# arm64",
              bcpOnInstallDone = fkNote fake "# installed",
              bcpOnCompressStart = fkNote fake "# pack",
              bcpOnCompressDone = fkNote fake "# packed"
            }
        ops = (mkBunCacheOps 1 slot (fkRun fake)) {bcoFreeBytes = plentyOfSpace}
    result <-
      buildBunDepsTarball ops progress (const . pure . Right <$> mode) "anomalyco" "opencode" "v" "2.6.7" "1.4.4" work out "opencode-2.6.7-deps.tar.xz"
    packed <- either (pure . Left) (fmap Right . archiveFiles) result
    case packed of
      Left _ -> assertEq "no archive is left behind" [] =<< listDirectory out
      Right _ -> pure ()
    requests <- fkRequests fake
    logged <- fkLog fake
    outputAtPack <- readIORef atPack
    outputLeft <- doesPathExist output
    pure
      Run
        { rnResult = packed,
          rnLog = filter (not . ("tar " `T.isInfixOf`)) logged,
          rnBuildEnv =
            [ map (fmap (T.replace (T.pack work) "WORK" . T.pack)) <$> prEnv req
            | req <- requests,
              Just ("bun", "--bun" : _) <- [exec req]
            ],
          rnOutputAtPack = outputAtPack,
          rnOutputLeft = outputLeft
        }

-- | The start of an ELF file: class, type and machine.
elf :: Word8 -> Word8 -> Word8 -> BS.ByteString
elf cls kind machine =
  BS.pack ([0x7f, 0x45, 0x4c, 0x46, cls, 1, 1] <> replicate 9 0 <> [kind, 0, machine, 0]) <> "the rest of the program"

arm64Program, amd64Program :: BS.ByteString
arm64Program = elf 2 2 0xb7
amd64Program = elf 2 2 0x3e

testBuilds :: IO ()
testBuilds = do
  run <- runBuilder (InstallTree "packages/cli") (ok "building cli-linux-arm64\n") [("cli-linux-arm64/bin/opencode", arm64Program, True)]
  assertEq
    "commands and steps"
    [ "bun --version",
      "git clone --depth 1 --branch v2.6.7 https://github.com/anomalyco/opencode.git WORK/src",
      "# install",
      "(WORK/src) bun install --frozen-lockfile --cache-dir WORK/bun-cache --os linux --cpu x64 --cpu arm64 --filter ./ --filter ./packages/cli",
      "# arm64",
      "(WORK/src/packages/cli) bun --bun ./script/build.ts --skip-install --skip-ripgrep --skip-web-ui --outdir=WORK/arm64-check",
      "# installed",
      "# pack",
      "# packed"
    ]
    (rnLog run)
  assertEq
    "environment"
    [ Just
        [ ("OPENCODE_TARGET", "linux-arm64"),
          ("OPENCODE_VERSION", "2.6.7"),
          ("OPENCODE_CHANNEL", "prod"),
          ("OPENCODE_DISABLE_MODELS_FETCH", "1"),
          ("NODE_OPTIONS", "--max-old-space-size=4096"),
          ("BUN_INSTALL_CACHE_DIR", "WORK/bun-cache")
        ]
    ]
    (rnBuildEnv run)
  assertEq "the output is gone before packing" [False] (rnOutputAtPack run)
  archive <- assertRight "archive" (rnResult run)
  assertEq "only the packages are packed" (Map.fromList [("node_modules/dep/index.js", "dep")]) archive

testBuildFails :: IO ()
testBuildFails = do
  let missing = "error: Cannot find module '@opencode/pty-linux-arm64-gnu/bin/opencode-pty'"
      listing = [T.pack ("contributor " <> show n) | n <- [1 .. 40 :: Int]]
      answer = (failed ("\n" <> missing <> "\n\nBun v1.5.0 (Linux x64)\n")) {prStdout = T.unpack (T.unlines listing)}
  run <- runBuilder (InstallTree "packages/cli") answer [("cli-linux-arm64/bin/opencode", arm64Program, True)]
  err <- assertLeft "failed build" (rnResult run)
  assertEq
    "error"
    (T.intercalate "\n" ("arm64 build failed: exit code 1; end of its output:" : drop 30 listing <> [T.pack missing, "Bun v1.5.0 (Linux x64)"]))
    err
  assertEq "nothing is packed" [] (rnOutputAtPack run)
  assertEq "no output is left" False (rnOutputLeft run)

testNoProgram :: IO ()
testNoProgram =
  forM_
    [ ("no files", []),
      ("a program for amd64", [("cli-linux-x64/bin/opencode", amd64Program, True)]),
      ("a file that may not run", [("cli-linux-arm64/bin/opencode", arm64Program, False)]),
      ("an object file", [("cli-linux-arm64/bin/opencode", elf 2 1 0xb7, True)]),
      ("a 32-bit header", [("cli-linux-arm64/bin/opencode", elf 1 2 0xb7, True)]),
      ("a script", [("cli-linux-arm64/bin/opencode", "#!/bin/sh\n", True)])
    ]
    $ \(label, files) -> do
      run <- runBuilder (InstallTree "packages/cli") (ok "building cli\n") files
      err <- assertLeft label (rnResult run)
      assertEq label "arm64 build failed: it wrote no arm64 program; end of its output:\nbuilding cli" err
      assertEq (label <> ": nothing is packed") [] (rnOutputAtPack run)
      assertEq (label <> ": no output is left") False (rnOutputLeft run)

testPieCounts :: IO ()
testPieCounts = do
  run <- runBuilder (InstallTree "packages/cli") (ok "") [("package.json", "{}", False), ("cli-linux-arm64/bin/opencode", elf 2 3 0xb7, True)]
  _ <- assertRight "archive" (rnResult run)
  pure ()

testBunCacheSkips :: IO ()
testBunCacheSkips = do
  run <- runBuilder BunCache (ok "") []
  _ <- assertRight "archive" (rnResult run)
  assertEq "no build" [] (rnBuildEnv run)
  assertTrue "no step" ("# arm64" `notElem` rnLog run)

testStillNeeded :: IO ()
testStillNeeded =
  unless (null testing) $
    assertFailure $
      "Smoke type "
        <> T.unpack (T.intercalate ", " testing)
        <> " tests arm64, so the arm64 build check of dev-util/opencode must be removed: \
           \checkArm64Build in src/Update/Bun/Cache.hs with its step in Update.Apply.Materialize, \
           \testsArm64OnAmd64 in src/Smoke/Type.hs, this module (Test.Arm64Check), and the requirements \
           \\"Opencode's arm64 program is built before packing\" (bun-deps-assets) and \
           \\"The arm64 build check ends with arm64 smoke tests\" (update-smoke-gate)."
  where
    testing = [smokeTypeLabel ty | ty <- allSmokeTypes, testsArm64OnAmd64 ty]
