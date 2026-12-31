{-# LANGUAGE OverloadedStrings #-}

module Test.Md5Cache (unitTests, integrationTests) where

import Control.Concurrent.MVar (newMVar)
import Data.ByteString.Char8 qualified as BSC
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Overlay.Version
  ( parseEbuildVersion,
  )
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.Exit (exitFailure)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Support
  ( latestIs,
    mkTestApplyEnv,
    mockEgencacheWriteMatching,
    planAndApplyWith,
    unusedReleaseOps,
    unusedVendorOps,
    withMode,
    writeMatchingCacheFile,
    writeMatchingCachesForPackage,
  )
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.Apply
  ( ApplyEnv (..),
  )
import Update.Apply.Errors
  ( ApplyUnitError (..),
    applyUnitErrorMessage,
    applyUnitHardFail,
  )
import Update.Check (PackageEntry (..))
import Update.Git (GitOps (..))
import Update.Md5Cache
  ( EgencacheRequest (..),
    GencacheAction (..),
    PackageCacheIssue (..),
    VersionCacheStatus (..),
    buildRepositoriesConfiguration,
    cacheFilePath,
    checkLayoutCacheFormats,
    classifyVersionCache,
    decideGencacheAction,
    gencachePackages,
    inspectPackageCache,
    listNonLiveEbuildVersions,
    packageCacheGateError,
    readCacheMd5Field,
  )
import Update.OverlayTree (withNewTreeLock)
import Update.Types (ApplyOutcome (..), mkPackageKey)

-- | Single-module md5-cache layout/status helpers and pure decisions.
unitTests :: TestTree
unitTests =
  testGroup
    "Md5Cache"
    [ testCase "Md5Cache Layout Gate" testMd5CacheLayoutGate,
      testCase "Md5Cache Match Mismatch Missing" testMd5CacheMatchMismatchMissing,
      testCase "Md5Cache Multi Version Completeness" testMd5CacheMultiVersionCompleteness,
      testCase "Md5Cache Gencache Decisions" testMd5CacheGencacheDecisions
    ]

-- | Apply gate + gencache runner paths with ApplyEnv / temp overlays.
integrationTests :: TestTree
integrationTests =
  testGroup
    "Md5Cache"
    [ testCase "Md5Cache Gate Blocks Git Mv" testMd5CacheGateBlocksGitMv,
      testCase "Gencache Force And Mismatch" testGencacheForceAndMismatch,
      testCase "gencache stops at an ebuild that cannot be read" testGencacheUnreadable
    ]

------------------------------------------------------------------------
-- md5-cache
------------------------------------------------------------------------

testMd5CacheLayoutGate :: IO ()
testMd5CacheLayoutGate =
  withSystemTempDirectory "mndz-layout-gate-" $ \tmp -> do
    createDirectoryIfMissing True (tmp </> "metadata")
    -- Missing layout.conf
    missing <- checkLayoutCacheFormats tmp
    case missing of
      Left msg ->
        assertTrue "missing mentions layout" ("layout.conf" `T.isInfixOf` msg)
      Right () -> do
        hPutStrLn stderr "expected layout gate failure for missing file"
        exitFailure
    -- Present without md5-dict
    TIO.writeFile (tmp </> "metadata" </> "layout.conf") "masters = gentoo\n"
    noFmt <- checkLayoutCacheFormats tmp
    case noFmt of
      Left msg ->
        assertTrue "mentions md5-dict" ("md5-dict" `T.isInfixOf` msg)
      Right () -> do
        hPutStrLn stderr "expected layout gate failure without cache-formats"
        exitFailure
    -- Explicit md5-dict
    TIO.writeFile
      (tmp </> "metadata" </> "layout.conf")
      "masters = gentoo\ncache-formats = md5-dict\n"
    ok <- checkLayoutCacheFormats tmp
    assertRight "layout ok" ok
    pure ()

testMd5CacheMatchMismatchMissing :: IO ()
testMd5CacheMatchMismatchMissing =
  withSystemTempDirectory "mndz-md5-status-" $ \tmp -> do
    let cat = "dev-lang" :: T.Text
        pn = "haskell" :: T.Text
        ver = "9.4.5" :: T.Text
        pkgDir = tmp </> T.unpack cat </> T.unpack pn
        ebuildPath = pkgDir </> "haskell-9.4.5.ebuild"
    createDirectoryIfMissing True pkgDir
    TIO.writeFile ebuildPath "EAPI=8\nDESCRIPTION=test\n"
    missing <- withNewTreeLock $ \tree -> classifyVersionCache tree tmp cat pn ver ebuildPath
    assertEq "missing" VersionCacheMissing missing
    writeMatchingCacheFile tmp cat pn ver ebuildPath
    match <- withNewTreeLock $ \tree -> classifyVersionCache tree tmp cat pn ver ebuildPath
    assertEq "match" VersionCacheMatch match
    let cpath = cacheFilePath tmp cat pn ver
    TIO.writeFile cpath "_md5_=00000000000000000000000000000000\n"
    mismatch <- withNewTreeLock $ \tree -> classifyVersionCache tree tmp cat pn ver ebuildPath
    assertEq "mismatch" VersionCacheMismatch mismatch
    mField <- readCacheMd5Field cpath
    assertEq "read field" (Just "00000000000000000000000000000000") mField
    let conf =
          buildRepositoriesConfiguration
            "/var/db/repos/gentoo"
            "/tmp/work/mndz-overlay"
    assertTrue "repos conf has mndz" ("[mndz]" `T.isInfixOf` conf)
    assertTrue
      "repos conf location"
      ("location = /tmp/work/mndz-overlay" `T.isInfixOf` conf)

testMd5CacheMultiVersionCompleteness :: IO ()
testMd5CacheMultiVersionCompleteness =
  withSystemTempDirectory "mndz-md5-multi-" $ \tmp -> do
    let cat = "dev-util" :: T.Text
        pn = "crush" :: T.Text
        pkgDir = tmp </> T.unpack cat </> T.unpack pn
    createDirectoryIfMissing True pkgDir
    TIO.writeFile (pkgDir </> "crush-0.82.0.ebuild") "EAPI=8\nv1\n"
    TIO.writeFile (pkgDir </> "crush-0.84.0.ebuild") "EAPI=8\nv2\n"
    TIO.writeFile (pkgDir </> "crush-9999.ebuild") "EAPI=8\nlive\n"
    vers <- withNewTreeLock $ \tree -> listNonLiveEbuildVersions tree pkgDir pn
    assertEq "two non-live" 2 (length vers)
    -- Only one cache entry
    writeMatchingCacheFile tmp cat pn "0.82.0" (pkgDir </> "crush-0.82.0.ebuild")
    inspected <- withNewTreeLock $ \tree -> inspectPackageCache tree tmp cat pn pkgDir
    case inspected of
      Left (PackageCacheMissing ms) ->
        assertTrue "missing sibling" ("0.84.0" `elem` ms)
      other -> do
        hPutStrLn stderr ("expected PackageCacheMissing, got " <> show other)
        exitFailure
    writeMatchingCacheFile tmp cat pn "0.84.0" (pkgDir </> "crush-0.84.0.ebuild")
    ok <- withNewTreeLock $ \tree -> inspectPackageCache tree tmp cat pn pkgDir
    assertRight "complete" ok
    pure ()

testMd5CacheGencacheDecisions :: IO ()
testMd5CacheGencacheDecisions = do
  assertEq
    "force always generate"
    GencacheGenerate
    (decideGencacheAction True (Right ()))
  assertEq
    "match skips"
    GencacheSkip
    (decideGencacheAction False (Right ()))
  assertEq
    "missing generates"
    GencacheGenerate
    (decideGencacheAction False (Left (PackageCacheMissing ["1.0"])))
  case decideGencacheAction False (Left (PackageCacheMismatch ["1.0"])) of
    GencacheError msg ->
      assertTrue "mentions force" ("--force" `T.isInfixOf` msg)
    other -> do
      hPutStrLn stderr ("expected GencacheError, got " <> show other)
      exitFailure
  let key = mkPackageKey "dev-util" "crush"
  assertTrue
    "gate error missing"
    ("gencache dev-util/crush" `T.isInfixOf` packageCacheGateError key (PackageCacheMissing []))
  assertTrue
    "gate error mismatch"
    ( "gencache --force dev-util/crush"
        `T.isInfixOf` packageCacheGateError key (PackageCacheMismatch [])
    )
  -- Apply unit pretty-printers mirror md5 gate / config hard-fail wording
  assertEq
    "apply unit md5 missing via ADT"
    (packageCacheGateError key (PackageCacheMissing []))
    (applyUnitErrorMessage (ApplyMd5CacheGate key (PackageCacheMissing [])))
  assertEq
    "dirty paths message"
    "involved paths are dirty (newest ebuild and/or Manifest)"
    (applyUnitErrorMessage ApplyDirtyInvolvedPaths)
  assertTrue
    "assets-path message identifiable"
    ("assets-path" `T.isInfixOf` applyUnitErrorMessage ApplyMissingAssetsPath)
  assertTrue
    "token message identifiable"
    ("token" `T.isInfixOf` applyUnitErrorMessage ApplyMissingGitHubToken)
  assertTrue
    "missing donor/template message identifiable"
    ( "missing donor/template"
        `T.isInfixOf` applyUnitErrorMessage
          ( ApplyMissingDonorTemplate
              key
              "0.88.0"
              "/overlay/dev-util/crush/crush-0.82.0-r4.ebuild"
          )
    )
  case applyUnitHardFail key ApplyMissingAssetsPath False True of
    ApplyHardFail k msg half assets -> do
      assertEq "hard-fail key" key k
      assertTrue "half unchanged" (not half)
      assertTrue "assets flag preserved" assets
      assertTrue "assets-path in hard-fail" ("assets-path" `T.isInfixOf` msg)
    other -> do
      hPutStrLn stderr ("expected ApplyHardFail, got: " <> show other)
      exitFailure

testMd5CacheGateBlocksGitMv :: IO ()
testMd5CacheGateBlocksGitMv =
  withSystemTempDirectory "mndz-gate-gitmv-" $ \tmp -> do
    let overlayRoot = tmp </> "overlay"
        pkgDir = overlayRoot </> "dev-lang" </> "deno-bin"
        oldName = "deno-bin-1.0.ebuild"
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-lang" "deno-bin",
              pePN = "deno-bin",
              peLocal = parseEbuildVersion "1.0",
              pePath = pkgDir </> oldName
            }
    createDirectoryIfMissing True pkgDir
    TIO.writeFile (pkgDir </> oldName) "EAPI=8\n"
    TIO.writeFile (pkgDir </> "Manifest") "DIST x 1\n"
    -- Intentionally no md5-cache
    assetsLock <- newMVar ()
    overlayLock <- newMVar ()
    let gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right False),
              goAddAndCommit = \_ _ _ -> pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
    env0 <-
      mkTestApplyEnv
        gitOps
        id
        (\_ _ -> pure (Right ()))
        unusedReleaseOps
        unusedVendorOps
        Nothing
        assetsLock
        overlayLock
    let env =
          env0
            { aeEgencacheRunner = \_ -> pure (Left "egencache should not run")
            }
    outcomes <- planAndApplyWith (latestIs "1.1") env overlayRoot entry
    let key = peKey entry
    case outcomes of
      [ApplyHardFail _ msg half _] -> do
        assertTrue "mentions gencache" ("gencache" `T.isInfixOf` msg)
        assertEq
          "matches ApplyMd5CacheGate pretty"
          (applyUnitErrorMessage (ApplyMd5CacheGate key (PackageCacheMissing [])))
          msg
        assertTrue "not half-applied" (not half)
        stillThere <- doesFileExist (pkgDir </> oldName)
        assertTrue "ebuild not renamed" stillThere
      other -> do
        hPutStrLn stderr ("expected gate hard-fail, got: " <> show other)
        exitFailure

-- | With and without an entry for the ebuild, and with @--force@.
testGencacheUnreadable :: IO ()
testGencacheUnreadable =
  withSystemTempDirectory "mndz-gencache-unreadable" $ \overlay -> do
    let pkgDir = overlay </> "dev-build" </> "node-gyp"
        file = pkgDir </> "node-gyp-13.0.0.ebuild"
        live = pkgDir </> "node-gyp-9999.ebuild"
    createDirectoryIfMissing True pkgDir
    TIO.writeFile file "EAPI=8\n"
    events <- newIORef ([] :: [T.Text])
    let note event = atomicModifyIORef' events (\es -> (es <> [event], ()))
        gitOps =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right True),
              goAddAndCommit = \_ _ _ -> Right () <$ note "commit",
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
        stops what bad force = do
          result <- gencachePackages (\req -> note "egencache" >> mockEgencacheWriteMatching req) gitOps overlay [mkPackageKey "dev-build" "node-gyp"] force Nothing (Right () <$ note "signing")
          err <- assertLeft what result
          assertTrue (what <> ": " <> T.unpack err) (("dev-build/node-gyp: " <> T.pack bad <> ": ") `T.isPrefixOf` err)
          assertEq (what <> ": nothing ran") [] =<< readIORef events
        notUtf8 path = BSC.writeFile path "EAPI=8 # \xff\n"
    withMode 0 file $ stops "no permission, no entry" file False
    writeMatchingCachesForPackage overlay "dev-build" "node-gyp" pkgDir
    withMode 0 file $ stops "no permission" file False
    withMode 0 file $ stops "no permission with --force" file True
    notUtf8 live
    stops "a live ebuild" live False
    TIO.writeFile live "EAPI=8\n"
    notUtf8 file
    writeMatchingCachesForPackage overlay "dev-build" "node-gyp" pkgDir
    stops "not UTF-8 with a matching entry" file False

testGencacheForceAndMismatch :: IO ()
testGencacheForceAndMismatch =
  withSystemTempDirectory "mndz-gencache-" $ \tmp -> do
    let overlayRoot = tmp
        cat = "dev-lang" :: T.Text
        pn = "haskell" :: T.Text
        pkgDir = overlayRoot </> T.unpack cat </> T.unpack pn
        ebuildPath = pkgDir </> "haskell-9.4.5.ebuild"
        key = mkPackageKey cat pn
    createDirectoryIfMissing True pkgDir
    TIO.writeFile ebuildPath "EAPI=8\n"
    -- Bootstrap missing without force → generates
    egCalls <- newIORef (0 :: Int)
    commitCalls <- newIORef (0 :: Int)
    let runner req = do
          atomicModifyIORef' egCalls (\n -> (n + 1, ()))
          mockEgencacheWriteMatching req
        gitOps dirty =
          GitOps
            { goIsWorkTree = \_ -> pure True,
              goPathsDirty = \_ _ -> pure (Right dirty),
              goAddAndCommit = \_ _ _ -> do
                atomicModifyIORef' commitCalls (\n -> (n + 1, ()))
                pure (Right ()),
              goPush = \_ -> pure (Right ()),
              goRevParseHead = \_ -> pure (Right "test-head"),
              goLastCommit = \_ _ -> pure (Right "test-head"),
              goCandidate = Nothing
            }
    r1 <-
      gencachePackages
        runner
        (gitOps True)
        overlayRoot
        [key]
        False
        (Just 1)
        (pure (Right ()))
    case r1 of
      Right (Just _) -> pure ()
      other -> do
        hPutStrLn stderr ("expected commit after generate, got " <> show other)
        exitFailure
    nEg1 <- readIORef egCalls
    assertEq "egencache once for missing" 1 nEg1
    -- Now matching without force → skip, no dirty commit
    writeIORef egCalls 0
    writeIORef commitCalls 0
    r2 <-
      gencachePackages
        runner
        (gitOps False)
        overlayRoot
        [key]
        False
        Nothing
        (pure (Right ()))
    assertEq "no commit when match" (Right Nothing) r2
    nEg2 <- readIORef egCalls
    assertEq "skipped egencache when match" 0 nEg2
    -- Mismatch without force → error
    let cpath = cacheFilePath overlayRoot cat pn "9.4.5"
    TIO.writeFile cpath "_md5_=ffffffffffffffffffffffffffffffff\n"
    r3 <-
      gencachePackages
        runner
        (gitOps False)
        overlayRoot
        [key]
        False
        Nothing
        (pure (Right ()))
    case r3 of
      Left msg -> assertTrue "mismatch force" ("--force" `T.isInfixOf` msg)
      Right _ -> do
        hPutStrLn stderr "expected mismatch hard-fail without force"
        exitFailure
    -- Force regenerates mismatch
    writeIORef egCalls 0
    r4 <-
      gencachePackages
        runner
        (gitOps True)
        overlayRoot
        [key]
        True
        Nothing
        (pure (Right ()))
    case r4 of
      Right (Just _) -> pure ()
      other -> do
        hPutStrLn stderr ("expected force commit, got " <> show other)
        exitFailure
    nEg4 <- readIORef egCalls
    assertEq "force ran egencache" 1 nEg4
    -- Injected runner args include overlay location in request
    reqRef <- newIORef ([] :: [EgencacheRequest])
    let captureRunner req = do
          atomicModifyIORef' reqRef (\rs -> (req : rs, ()))
          pure (Right ())
    _ <-
      gencachePackages
        captureRunner
        (gitOps False)
        "/tmp/work/mndz-overlay"
        [key]
        True
        (Just 2)
        (pure (Right ()))
    reqs <- readIORef reqRef
    case reqs of
      (r : _) -> do
        assertEq "atom" ["dev-lang/haskell"] (erAtoms r)
        assertEq "overlay" "/tmp/work/mndz-overlay" (erOverlayRoot r)
        assertEq "jobs" (Just 2) (erJobs r)
      [] -> do
        hPutStrLn stderr "expected captured egencache request"
        exitFailure
