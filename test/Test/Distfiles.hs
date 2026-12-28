{-# LANGUAGE OverloadedStrings #-}

-- | Unit tests for manager private distfiles path resolution, probe, env, and
-- sticky/EPERM messaging.
module Test.Distfiles (tests) where

import Data.Bits ((.&.))
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (isInfixOf)
import Data.Text qualified as T
import Metrics.Core (Metrics (..), noopMetrics)
import System.Directory
  ( createDirectoryIfMissing,
    doesDirectoryExist,
    doesFileExist,
    listDirectory,
  )
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (fileMode, getFileStatus)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.Distfiles
  ( cleanManagerDistfiles,
    cleanManagerDistfilesKeeping,
    cleanManagerDistfilesWith,
    defaultDistfilesPathFromEnv,
    ebuildManifestEnv,
    enrichEbuildManifestError,
    ensureDistfilesDir,
    isSystemDistfilesPathWith,
    looksLikeStickyDistfilesError,
    probeDistfilesDir,
    resolveDistfilesPath,
    systemDistfilesFallback,
  )
import Update.UpstreamStore (StoredFile (..), defaultUpstreamStoreDirFromEnv, openUpstreamStore, readStoredFile, writeStoredFile)

tests :: TestTree
tests =
  testGroup
    "Distfiles"
    [ testCase "Default path with XDG_CACHE_HOME" testDefaultPathXdg,
      testCase "Default path without XDG_CACHE_HOME" testDefaultPathHome,
      testCase "Default path empty XDG_CACHE_HOME uses home" testDefaultPathEmptyXdg,
      testCase "Resolve path CLI over config over default" testResolveOrder,
      testCase "Ensure creates 0700 directory" testEnsure0700,
      testCase "System path detection" testSystemPath,
      testCase "Probe success and fail" testProbe,
      testCase "Ebuild env DISTDIR and empty GENTOO_MIRRORS" testEbuildEnv,
      testCase "Sticky error detection and guidance" testStickyMessages,
      testCase "Eclean refuse system and clean manager" testEclean,
      testCase "Eclean keeps the stored upstream files" testEcleanKeepsUpstreamFiles,
      testCase "Eclean runs no docker and keeps the compile cache volume" testEcleanNoDocker,
      testCase "Eclean work begins at the first removal, not at a refusal" testEcleanWorkStarted
    ]

testDefaultPathXdg :: IO ()
testDefaultPathXdg =
  assertEq
    "xdg set"
    "/tmp/cache/mndz/overlay-manager/distfiles"
    (defaultDistfilesPathFromEnv (Just "/tmp/cache") "/home/op")

testDefaultPathHome :: IO ()
testDefaultPathHome =
  assertEq
    "xdg unset"
    "/home/op/.cache/mndz/overlay-manager/distfiles"
    (defaultDistfilesPathFromEnv Nothing "/home/op")

testDefaultPathEmptyXdg :: IO ()
testDefaultPathEmptyXdg =
  assertEq
    "xdg empty"
    "/home/op/.cache/mndz/overlay-manager/distfiles"
    (defaultDistfilesPathFromEnv (Just "") "/home/op")

testResolveOrder :: IO ()
testResolveOrder = do
  cli <- resolveDistfilesPath (Just "/cli/dist") (Just "/cfg/dist")
  assertEq "cli wins" "/cli/dist" cli
  cfg <- resolveDistfilesPath Nothing (Just "/cfg/dist")
  assertEq "config wins" "/cfg/dist" cfg

testEnsure0700 :: IO ()
testEnsure0700 =
  withSystemTempDirectory "om-dist-ensure" $ \tmp -> do
    let path = tmp </> "mndz" </> "overlay-manager" </> "distfiles"
    assertRight "ensure" =<< ensureDistfilesDir path
    assertTrue "exists" =<< doesDirectoryExist path
    mode <- fileMode <$> getFileStatus path
    -- owner rwx only (0700); mask off file type bits
    assertEq "mode 0700" 0o700 (mode .&. 0o777)
    -- second call is no-op success
    assertRight "ensure again" =<< ensureDistfilesDir path

testSystemPath :: IO ()
testSystemPath =
  withSystemTempDirectory "om-dist-sys" $ \tmp -> do
    let manager = tmp </> "manager-dist"
    createDirectoryIfMissing True manager
    isSys <- isSystemDistfilesPathWith [systemDistfilesFallback] systemDistfilesFallback
    assertTrue "system path" isSys
    isMgr <- isSystemDistfilesPathWith [systemDistfilesFallback] manager
    assertTrue "manager not system" (not isMgr)

testProbe :: IO ()
testProbe =
  withSystemTempDirectory "om-dist-probe" $ \tmp -> do
    let good = tmp </> "good"
    assertRight "probe ok" =<< probeDistfilesDir good
    assertTrue "dir exists after probe" =<< doesDirectoryExist good
    leftovers <- listDirectory good
    assertEq "probe cleaned up" [] leftovers
    -- Fail: point at a regular file path (cannot create directory there).
    let badFile = tmp </> "not-a-dir"
    writeFile badFile "x"
    err <- assertLeft "probe bad" =<< probeDistfilesDir badFile
    assertTrue
      "error mentions path or create failure"
      ( T.pack badFile `T.isInfixOf` err
          || "failed to create" `T.isInfixOf` err
          || "not usable" `T.isInfixOf` err
      )

-- | Only the two overrides: the tools container keeps its own @PATH@ and
-- @HOME@, and host agent sockets never reach it.
testEbuildEnv :: IO ()
testEbuildEnv = do
  let env' = ebuildManifestEnv "/tmp/private-dist"
  assertEq "DISTDIR" (Just "/tmp/private-dist") (lookup "DISTDIR" env')
  assertEq "GENTOO_MIRRORS empty" (Just "") (lookup "GENTOO_MIRRORS" env')
  assertEq "only the overrides" ["DISTDIR", "GENTOO_MIRRORS"] (map fst env')

testStickyMessages :: IO ()
testStickyMessages = do
  let epermDl =
        "!!! Couldn't rename /var/cache/distfiles/.__download__/foo to foo: Operation not permitted"
      epermLayout =
        "Failed to move .layout.conf.mirror: Operation not permitted under distfiles"
      plain = "some other ebuild error"
  assertTrue "eperm download" (looksLikeStickyDistfilesError epermDl)
  assertTrue "eperm layout" (looksLikeStickyDistfilesError epermLayout)
  assertTrue "plain not sticky" (not (looksLikeStickyDistfilesError plain))
  let msg = enrichEbuildManifestError "/tmp/my-dist" epermDl
  assertTrue "base prefix" ("ebuild manifest failed" `T.isInfixOf` msg)
  assertTrue "sticky wording" ("sticky" `T.isInfixOf` T.toLower msg || "ownership" `T.isInfixOf` T.toLower msg)
  assertTrue "names path" ("/tmp/my-dist" `T.isInfixOf` msg)
  assertTrue "private path guidance" ("distfiles-path" `T.isInfixOf` msg)
  let plainMsg = enrichEbuildManifestError "/tmp/my-dist" plain
  assertTrue "plain no sticky" (not ("sticky" `T.isInfixOf` T.toLower plainMsg))

testEclean :: IO ()
testEclean =
  withSystemTempDirectory "om-dist-eclean" $ \tmp -> do
    let manager = tmp </> "cache"
    createDirectoryIfMissing True manager
    writeFile (manager </> "blob") "data"
    assertRight "clean" =<< cleanManagerDistfiles noopMetrics manager
    assertTrue "dir remains" =<< doesDirectoryExist manager
    left <- listDirectory manager
    assertEq "emptied" [] left
    -- missing is success
    assertRight "missing" =<< cleanManagerDistfiles noopMetrics (tmp </> "no-such-cache")
    -- refuse system path
    refuse <- assertLeft "refuse system" =<< cleanManagerDistfiles noopMetrics systemDistfilesFallback
    assertTrue "refuse message" ("refuses" `T.isInfixOf` refuse || "system" `T.isInfixOf` T.toLower refuse)
    -- system path must not have been deleted by us (if it exists on host, still there)
    -- We only assert the refuse outcome.
    pure ()

-- | Both directories at their default places under one cache directory, then
-- @distfiles-path@ at the manager's cache root and inside the store.
testEcleanKeepsUpstreamFiles :: IO ()
testEcleanKeepsUpstreamFiles =
  withSystemTempDirectory "om-dist-eclean-files" $ \tmp -> do
    let distfiles = defaultDistfilesPathFromEnv (Just tmp) "/home/op"
        files = defaultUpstreamStoreDirFromEnv (Just tmp) "/home/op"
        root = takeDirectory files
        file = StoredFile "o" "r" (T.replicate 40 "a") "go.mod"
        portage _ _ _ = pure (ExitSuccess, "/var/cache/distfiles", "")
    createDirectoryIfMissing True distfiles
    writeFile (distfiles </> "blob") "data"
    store <- openUpstreamStore (fail . T.unpack) files
    writeStoredFile store file "go 1.25\n"
    assertRight "clean" =<< cleanManagerDistfilesWith noopMetrics portage distfiles
    assertEq "emptied" [] =<< listDirectory distfiles
    assertEq "still stored" (Just "go 1.25\n") =<< readStoredFile store file
    assertRight "clean the root" =<< cleanManagerDistfilesKeeping noopMetrics portage [files] root
    assertEq "everything else is removed" ["upstream-files"] =<< listDirectory root
    refused <- assertLeft "inside" =<< cleanManagerDistfilesKeeping noopMetrics portage [files] (files </> "o")
    assertEq "refusal" ("eclean refuses to clean " <> T.pack (files </> "o") <> ": it is inside " <> T.pack files <> ", which eclean never cleans") refused
    assertEq "stored after all" (Just "go 1.25\n") =<< readStoredFile store file

testEcleanWorkStarted :: IO ()
testEcleanWorkStarted =
  withSystemTempDirectory "om-dist-eclean-work" $ \tmp -> do
    marks <- newIORef []
    let manager = tmp </> "cache"
        blob = manager </> "blob"
        m = noopMetrics {mWorkStarted = doesFileExist blob >>= \there -> modifyIORef' marks (++ [there])}
        portage dir _ _ _ = pure (ExitSuccess, dir <> "\n", "")
    createDirectoryIfMissing True manager
    writeFile blob "data"
    _ <- assertLeft "system" =<< cleanManagerDistfilesKeeping m (portage manager) [] manager
    _ <- assertLeft "inside held" =<< cleanManagerDistfilesKeeping m (portage "/var/cache/distfiles") [tmp] manager
    assertEq "a refusal is not work" [] =<< readIORef marks
    assertRight "clean" =<< cleanManagerDistfilesKeeping m (portage "/var/cache/distfiles") [] manager
    assertEq "marked once, before the removal" [True] =<< readIORef marks

testEcleanNoDocker :: IO ()
testEcleanNoDocker =
  withSystemTempDirectory "om-dist-eclean-docker" $ \tmp -> do
    calls <- newIORef []
    let readProc cmd args _ = do
          modifyIORef' calls (++ [cmd : args])
          pure (ExitSuccess, "/var/cache/distfiles\n", "")
        manager = tmp </> "cache"
    createDirectoryIfMissing True manager
    assertRight "clean" =<< cleanManagerDistfilesWith noopMetrics readProc manager
    seen <- readIORef calls
    assertEq "only portageq" [["portageq", "envvar", "DISTDIR"]] seen
    assertTrue "never names the compile cache volume" (not (any (any ("mndz-smoke-compile-cache" `isInfixOf`)) seen))
