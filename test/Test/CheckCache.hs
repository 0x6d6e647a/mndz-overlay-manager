{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

-- | Unit tests for check-cache path naming, JSON round-trip, TTL, fingerprint,
-- disable, and atomic replace.
module Test.CheckCache (tests) where

import Config.Types (CheckCacheTtl (..))
import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar, tryReadMVar)
import Control.Exception (IOException, bracket, try)
import Control.Monad (forM)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BSC
import Data.Char (isDigit)
import Data.Foldable (for_)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Maybe (isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (UTCTime, addUTCTime, getCurrentTime)
import Network.HTTP.Client (path)
import Overlay.Types (Ebuild (..))
import Overlay.Version (parseEbuildVersion)
import System.Directory
  ( canonicalizePath,
    createDirectoryIfMissing,
    doesDirectoryExist,
    getSymbolicLinkTarget,
    listDirectory,
    makeAbsolute,
  )
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.IO (closeFd, dup)
import System.Posix.Types (Fd)
import System.Timeout (timeout)
import Test.Assert (assertEq, assertTrue)
import Test.HttpFake (fakeResponse)
import Test.Support (everyArchitectureStays, fetching, grokBotFeed)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.Cargo.Msrv (cargoFloorPolicyKey)
import Update.Check (ChannelCheck (..), PackageEntry (..), checkChannels, checkErrorMessage, checkPackage, productionFetcherWithLatch)
import Update.CheckCache
  ( CacheFingerprint (..),
    CacheStats (..),
    CheckCacheHandle,
    cacheStats,
    cachedDepsPlanUsable,
    checkCacheFileName,
    computeChannelsFingerprint,
    computeChannelsFingerprintFromDir,
    computeFingerprintFromDir,
    defaultCheckCacheDirFromEnv,
    flushCheckCache,
    friendlyOverlayName,
    lookupChannelTargets,
    lookupDeps,
    lookupLatest,
    openCheckCacheAt,
    overlayPathHash12,
    storeChannelTargets,
    storeDeps,
    storeLatest,
    updateSourceId,
    withCheckCacheTreeCommit,
  )
import Update.FileLock
  ( LockMode (..),
    acquireFileLock,
    releaseFileLock,
    tryAcquireFileLock,
    withFileLock,
  )
import Update.GitHub (newGitHubLatch)
import Update.OverlayTree (withNewTreeLock)
import Update.Requirement (UnreadableVersion (..))
import Update.Runtime.Lanes
  ( CargoFloorCoverage (..),
    CargoPathProvenance (..),
    CargoTagFloorSnapshot (..),
    LaneTarget (..),
    RuntimeLanePlan (..),
    planFromTargets,
    pattern LaneAmd64Plain,
    pattern LaneArm64Tilde,
  )
import Update.TagGuard (tagFindings)
import Update.Types (CargoSource (..), EcosystemSpec (..), Feed (..), OutdatedLine (..), PackageKey (..), ReleaseChannel (..), UpdateReport (..), UpdateSource (..), UpdateStatus (..), fetched)
import Update.UpstreamTag (FindingLevel (..), SkippedVersion (..), TagFinding (..), UpstreamTags (..), UpstreamVersion (..))

tests :: TestTree
tests =
  testGroup
    "CheckCache"
    [ testCase "XDG cache dir from env" testXdgDir,
      testCase "Friendly name sanitize" testFriendlyName,
      testCase "Distinct paths distinct hashes" testPathHashDistinct,
      testCase "File name shape" testFileNameShape,
      testCase "Source id" testSourceId,
      testCase "JSON round-trip latest" testRoundTripLatest,
      testCase "TTL expiry" testTtlExpiry,
      testCase "Fingerprint miss" testFingerprintMiss,
      testCase "Disabled never writes" testDisabledNoWrite,
      testCase "Atomic replace" testAtomicReplace,
      testCase "Shared lock holder blocks exclusive taker" testSharedBlocksExclusive,
      testCase "Released lock is free while a copy of its descriptor is open" testReleaseWithOpenCopy,
      testCase "Corrupt is empty" testCorruptEmpty,
      testGroup
        "A document of another version is ignored and written again"
        [testCase ("version " <> show other) (testOtherVersionIgnored other) | other <- [1, 2, 4]],
      testCase "Bun-bin tree change misses ralph deps" testOverlayProviderMiss,
      testCase "GitMv latest ignores overlay provider field" testLatestNoProviderField,
      testCase "Tree commit change misses deps entry" testTreeCommitMissesDeps,
      testCase "GitMv entry ignores tree commit" testLatestIgnoresTreeCommit,
      testCase "Missing overlay-provider field is a miss" testMissingOverlayProviderMiss,
      testCase "Old Cargo plan without snapshots is unusable" testOldCargoPlanUnusable,
      testCase "Upstream tags survive the file" testUpstreamTagsRoundTrip,
      testCase "GitHub plan without upstream tags is unusable" testPlanWithoutTagsUnusable,
      testCase "A lane's requirement survives the file" testLaneRequirementRoundTrip,
      testCase "Unreadable versions survive the file" testUnreadableRoundTrip,
      testCase "Plan without unreadable versions is unusable" testPlanWithoutUnreadableUnusable,
      testCase "A cached skip becomes a warning after 24 hours" testCachedSkipAges,
      testCase "Non-Cargo plan remains usable without snapshots" testNonCargoPlanUsableWithoutSnapshots,
      testCase "Cargo v2 snapshot round-trip and usability" testCargoV2SnapshotRoundTrip,
      testCase "Cargo plans of older policy versions miss" testCargoOldPolicyMisses,
      testCase "Cargo prefix/subdir/policy-version invalidation" testCargoPolicyKeyInvalidation,
      testCase "Apt entry misses when any index URL changes" testAptUrlChangeMisses,
      testCase "Apt entry is reused within the TTL" testAptReusedWithinTtl,
      testCase "a version that waits for an architecture is not stored" testWaitingNotStored,
      testCase "Channel entry is reused within the TTL" testChannelsReusedWithinTtl,
      testCase "Changed channel URL is a miss" testChannelsUrlChangeMisses,
      testCase "Channel fetch failure stores nothing" testChannelsFetchFailureStoresNothing
    ]

-- | A shared holder keeps an exclusive taker waiting until release; other
-- shared takers proceed. Same process, separate descriptors.
testSharedBlocksExclusive :: IO ()
testSharedBlocksExclusive =
  withSystemTempDirectory "om-flock" $ \tmp -> do
    let lockPath = tmp </> "sub" </> "x.lock"
    held <- acquireFileLock SharedLock lockPath
    other <- tryAcquireFileLock SharedLock lockPath
    assertTrue "second shared taker proceeds" (isJust other)
    mapM_ releaseFileLock other
    noEx <- tryAcquireFileLock ExclusiveLock lockPath
    assertTrue "exclusive try fails while shared held" (isNothing noEx)
    done <- newEmptyMVar
    _ <- forkIO $ withFileLock ExclusiveLock lockPath (putMVar done ())
    threadDelay 100000
    early <- tryReadMVar done
    assertEq "exclusive still waiting" Nothing early
    releaseFileLock held
    got <- timeout 5000000 (takeMVar done)
    assertEq "exclusive taken after release" (Just ()) got

-- | A child forked while the lock is held has a copy of its descriptor until
-- it execs. A duplicate shares the lock the same way, without the timing.
testReleaseWithOpenCopy :: IO ()
testReleaseWithOpenCopy =
  withSystemTempDirectory "om-flock" $ \tmp -> do
    let lockPath = tmp </> "x.lock"
    held <- acquireFileLock ExclusiveLock lockPath
    fds <- descriptorsOf lockPath
    fd <- case fds of
      [fd] -> pure fd
      _ -> fail ("expected one descriptor of the lock file, got " <> show fds)
    bracket (dup fd) closeFd $ \_ -> do
      releaseFileLock held
      again <- tryAcquireFileLock ExclusiveLock lockPath
      assertTrue "lock is free once released" (isJust again)
      mapM_ releaseFileLock again

-- | This process's open descriptors of @path@.
descriptorsOf :: FilePath -> IO [Fd]
descriptorsOf path = do
  real <- canonicalizePath path
  names <- listDirectory "/proc/self/fd"
  fmap concat . forM names $ \name -> do
    -- Other tests close descriptors while this lists them.
    target <- try @IOException (getSymbolicLinkTarget ("/proc/self/fd" </> name))
    pure [read name | target == Right real]

testXdgDir :: IO ()
testXdgDir = do
  assertEq
    "xdg set"
    "/tmp/cache/mndz/overlay-manager/check-cache"
    (defaultCheckCacheDirFromEnv (Just "/tmp/cache") "/home/op")
  assertEq
    "xdg unset"
    "/home/op/.cache/mndz/overlay-manager/check-cache"
    (defaultCheckCacheDirFromEnv Nothing "/home/op")
  assertEq
    "xdg empty"
    "/home/op/.cache/mndz/overlay-manager/check-cache"
    (defaultCheckCacheDirFromEnv (Just "") "/home/op")

testFriendlyName :: IO ()
testFriendlyName = do
  assertEq "simple" "mndz" (friendlyOverlayName "/home/op/overlays/mndz")
  assertEq "spaces" "my-overlay" (friendlyOverlayName "/tmp/my overlay")
  assertEq "empty-ish" "overlay" (friendlyOverlayName "/tmp/!!!")

testPathHashDistinct :: IO ()
testPathHashDistinct = do
  let h1 = overlayPathHash12 "/home/a/mndz"
      h2 = overlayPathHash12 "/home/b/mndz"
  assertTrue "same basename different hash" (h1 /= h2)
  assertEq "hash12 length" 12 (T.length h1)

testFileNameShape :: IO ()
testFileNameShape = do
  let name = T.pack (checkCacheFileName "/home/op/overlays/mndz")
  assertTrue "starts with friendly" ("mndz-" `T.isPrefixOf` name)
  assertTrue "ends with json" (".json" `T.isSuffixOf` name)
  let mid = T.dropEnd 5 (T.drop 5 name)
  assertEq "hash segment len" 12 (T.length mid)

testSourceId :: IO ()
testSourceId = do
  assertEq
    "github"
    "github:owner/repo"
    (updateSourceId (GitHub "owner" "repo" "v"))
  assertEq "npm" "npm:pkg" (updateSourceId (Npm "pkg"))
  assertEq
    "http"
    "http:https://example.com/x"
    (updateSourceId (Http "https://example.com/x" Nothing))
  assertEq
    "apt"
    "apt:claude-desktop:https://example.com/amd64,https://example.com/arm64"
    (updateSourceId (AptIndex "claude-desktop" [Feed (Just "amd64") "https://example.com/amd64", Feed (Just "arm64") "https://example.com/arm64"]))

setupPkg :: FilePath -> IO FilePath
setupPkg overlay = do
  let pkgDir = overlay </> "dev-lang" </> "foo"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile (pkgDir </> "foo-1.0.0.ebuild") "EAPI=8\nKEYWORDS=\"~amd64\"\n"
  pure pkgDir

openAt ::
  IO UTCTime ->
  FilePath ->
  CheckCacheTtl ->
  Bool ->
  FilePath ->
  IO (CheckCacheHandle, Maybe T.Text)
openAt clock cacheDir = openCheckCacheAt clock (Just cacheDir)

testRoundTripLatest :: IO ()
testRoundTripLatest =
  withSystemTempDirectory "om-cc-rt" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        src = GitHub "o" "r" "v"
        key = PackageKey "dev-lang/foo"
        remote = parseEbuildVersion "1.2.3"
    pkgDir <- setupPkg overlay
    now <- getCurrentTime
    clock <- newIORef now
    (h, _) <- openAt (readIORef clock) cacheDir (CacheTtl (5 * 60)) False overlay
    fp <- withNewTreeLock $ \tree -> computeFingerprintFromDir tree src pkgDir "foo"
    storeLatest h key fp remote
    flushCheckCache h
    (h2, warn) <- openAt (readIORef clock) cacheDir (CacheTtl (5 * 60)) False overlay
    assertEq "no warn" Nothing warn
    m <- lookupLatest h2 key fp
    assertEq "hit" (Just remote) m

testTtlExpiry :: IO ()
testTtlExpiry =
  withSystemTempDirectory "om-cc-ttl" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        src = GitHub "o" "r" "v"
        key = PackageKey "dev-lang/foo"
        remote = parseEbuildVersion "2.0.0"
    pkgDir <- setupPkg overlay
    now <- getCurrentTime
    clock <- newIORef now
    (h, _) <- openAt (readIORef clock) cacheDir (CacheTtl 30) False overlay
    fp <- withNewTreeLock $ \tree -> computeFingerprintFromDir tree src pkgDir "foo"
    storeLatest h key fp remote
    flushCheckCache h
    writeIORef clock (addUTCTime 60 now)
    (h2, _) <- openAt (readIORef clock) cacheDir (CacheTtl 30) False overlay
    m <- lookupLatest h2 key fp
    assertEq "expired miss" Nothing m

testFingerprintMiss :: IO ()
testFingerprintMiss =
  withSystemTempDirectory "om-cc-fp" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        src = GitHub "o" "r" "v"
        key = PackageKey "dev-lang/foo"
        remote = parseEbuildVersion "2.0.0"
    pkgDir <- setupPkg overlay
    now <- getCurrentTime
    (h, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    fp0 <- withNewTreeLock $ \tree -> computeFingerprintFromDir tree src pkgDir "foo"
    storeLatest h key fp0 remote
    flushCheckCache h
    TIO.writeFile (pkgDir </> "foo-1.0.0.ebuild") "EAPI=8\n# changed\n"
    fp1 <- withNewTreeLock $ \tree -> computeFingerprintFromDir tree src pkgDir "foo"
    assertTrue "fingerprint changed" (fp0 /= fp1)
    (h2, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    m <- lookupLatest h2 key fp1
    assertEq "content change miss" Nothing m

testDisabledNoWrite :: IO ()
testDisabledNoWrite =
  withSystemTempDirectory "om-cc-off" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        src = GitHub "o" "r" "v"
        key = PackageKey "dev-lang/foo"
    pkgDir <- setupPkg overlay
    now <- getCurrentTime
    (h, _) <- openAt (pure now) cacheDir CacheDisabled False overlay
    fp <- withNewTreeLock $ \tree -> computeFingerprintFromDir tree src pkgDir "foo"
    storeLatest h key fp (parseEbuildVersion "9.9.9")
    flushCheckCache h
    exists <- doesDirectoryExist cacheDir
    -- Disabled open never creates the cache dir (cchEnabled False).
    assertTrue "disabled never creates cache dir" (not exists)

testAtomicReplace :: IO ()
testAtomicReplace =
  withSystemTempDirectory "om-cc-atom" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        src = GitHub "o" "r" "v"
        key = PackageKey "dev-lang/foo"
    pkgDir <- setupPkg overlay
    now <- getCurrentTime
    (h, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    fp <- withNewTreeLock $ \tree -> computeFingerprintFromDir tree src pkgDir "foo"
    storeLatest h key fp (parseEbuildVersion "1.0.0")
    flushCheckCache h
    storeLatest h key fp (parseEbuildVersion "1.1.0")
    flushCheckCache h
    (h2, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    m <- lookupLatest h2 key fp
    assertEq "last write wins" (Just (parseEbuildVersion "1.1.0")) m
    st <- cacheStats h2
    assertEq "fresh handle zero hits" 0 (csHits st)

testCorruptEmpty :: IO ()
testCorruptEmpty =
  withSystemTempDirectory "om-cc-bad" $ \tmp -> do
    let overlay0 = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
    createDirectoryIfMissing True overlay0
    absOverlay <- makeAbsolute overlay0
    let path = cacheDir </> checkCacheFileName absOverlay
    createDirectoryIfMissing True (takeDirectory path)
    BS.writeFile path "{not valid json"
    now <- getCurrentTime
    (h, warn) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay0
    assertTrue "warn present" (maybe False (not . T.null) warn)
    st <- cacheStats h
    assertEq "no packages loaded as hits" 0 (csHits st)

-- | A document of an earlier or a later build is not used.
testOtherVersionIgnored :: Int -> IO ()
testOtherVersionIgnored other =
  withSystemTempDirectory "om-cc-old" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        src = GitHub "o" "r" "v"
        key = PackageKey "dev-lang/foo"
        remote = parseEbuildVersion "2.0.0"
    pkgDir <- setupPkg overlay
    path <- (cacheDir </>) . checkCacheFileName <$> makeAbsolute overlay
    now <- getCurrentTime
    fp <- withNewTreeLock $ \tree -> computeFingerprintFromDir tree src pkgDir "foo"
    let open = openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
        store = do
          (h, warn) <- open
          found <- lookupLatest h key fp
          storeLatest h key fp remote
          flushCheckCache h
          pure (warn, found)
    assertEq "new cache" (Nothing, Nothing) =<< store
    written <- TIO.readFile path
    assertEq "and used" (Nothing, Just remote) =<< store
    let (before, field) = T.breakOn versionKey written
        after = T.dropWhile isDigit (T.drop (T.length versionKey) field)
        otherVersion = T.pack (show other)
    assertTrue "names its version" (not (T.null field))
    TIO.writeFile path (before <> versionKey <> otherVersion <> after)
    (warn, found) <- store
    assertTrue "names the file" (maybe False (T.pack path `T.isInfixOf`) warn)
    assertTrue "names the version" (maybe False (("unsupported check-cache version: " <> otherVersion) `T.isInfixOf`) warn)
    assertEq "not used" Nothing found
    assertEq "written again" written =<< TIO.readFile path
  where
    versionKey = "\"version\":"

emptyDepsPlan :: RuntimeLanePlan
emptyDepsPlan =
  RuntimeLanePlan
    { rlpLanes = [],
      rlpEbuilds = [],
      rlpUniquePVs = [],
      rlpRuntimeAtom = "dev-lang/bun-bin",
      rlpDirectTagFloors = [],
      rlpFloorPolicy = Nothing,
      rlpUvTags = [],
      rlpUpstreamTags = Just (UpstreamTags [] [] Nothing),
      rlpUnreadable = Just []
    }

setupBunBin :: FilePath -> IO FilePath
setupBunBin overlay = do
  let pkgDir = overlay </> "dev-lang" </> "bun-bin"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile
    (pkgDir </> "bun-bin-1.1.0.ebuild")
    "EAPI=8\nKEYWORDS=\"~amd64\"\n"
  TIO.writeFile (pkgDir </> "Manifest") "DIST bun-bin-1.1.0.tar.xz 1\n"
  pure pkgDir

testOverlayProviderMiss :: IO ()
testOverlayProviderMiss =
  withSystemTempDirectory "om-cc-prov" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        src = GitHub "subsy" "ralph-tui" "v"
        bunSrc = GitHub "oven-sh" "bun" "bun-v"
        key = PackageKey "dev-util/ralph-tui"
    ralphDir <- do
      let d = overlay </> "dev-util" </> "ralph-tui"
      createDirectoryIfMissing True d
      TIO.writeFile (d </> "ralph-tui-1.0.0.ebuild") "EAPI=8\n"
      pure d
    bunDir <- setupBunBin overlay
    now <- getCurrentTime
    (h, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    consumerFp <- withNewTreeLock $ \tree -> computeFingerprintFromDir tree src ralphDir "ralph-tui"
    bunFp0 <- withNewTreeLock $ \tree -> computeFingerprintFromDir tree bunSrc bunDir "bun-bin"
    storeDeps h key consumerFp (Just bunFp0) emptyDepsPlan
    flushCheckCache h
    hit <- lookupDeps h key consumerFp (Just bunFp0)
    assertTrue "hit with matching provider fp" (hit == Just emptyDepsPlan)
    TIO.writeFile
      (bunDir </> "bun-bin-1.1.0.ebuild")
      "EAPI=8\nKEYWORDS=\"~amd64\"\n# bumped\n"
    bunFp1 <- withNewTreeLock $ \tree -> computeFingerprintFromDir tree bunSrc bunDir "bun-bin"
    assertTrue "bun fingerprint changed" (bunFp0 /= bunFp1)
    (h2, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    miss <- lookupDeps h2 key consumerFp (Just bunFp1)
    assertEq "bun-bin tree change is a miss" Nothing miss

testTreeCommitMissesDeps :: IO ()
testTreeCommitMissesDeps =
  withSystemTempDirectory "om-cc-tree" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        src = GitHub "o" "r" "v"
        key = PackageKey "dev-lang/foo"
    pkgDir <- setupPkg overlay
    now <- getCurrentTime
    (h0, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    let hA = withCheckCacheTreeCommit "aaaa" h0
    fp <- withNewTreeLock $ \tree -> computeFingerprintFromDir tree src pkgDir "foo"
    storeDeps hA key fp Nothing emptyDepsPlan
    flushCheckCache hA
    (reopened, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    hitA <- lookupDeps (withCheckCacheTreeCommit "aaaa" reopened) key fp Nothing
    assertEq "same tree commit hits" (Just emptyDepsPlan) hitA
    missB <- lookupDeps (withCheckCacheTreeCommit "bbbb" reopened) key fp Nothing
    assertEq "tree commit change is a miss" Nothing missB
    -- An entry written without a tree identity misses once a run has one.
    (hNone, _) <- openAt (pure now) (tmp </> "cc-none") (CacheTtl (5 * 60)) False overlay
    storeDeps hNone key fp Nothing emptyDepsPlan
    missNone <- lookupDeps (withCheckCacheTreeCommit "aaaa" hNone) key fp Nothing
    assertEq "missing tree identity is a miss" Nothing missNone

testLatestIgnoresTreeCommit :: IO ()
testLatestIgnoresTreeCommit =
  withSystemTempDirectory "om-cc-gitmv-tree" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        src = GitHub "o" "r" "v"
        key = PackageKey "dev-lang/foo"
        remote = parseEbuildVersion "1.2.3"
    pkgDir <- setupPkg overlay
    now <- getCurrentTime
    (h0, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    fp <- withNewTreeLock $ \tree -> computeFingerprintFromDir tree src pkgDir "foo"
    storeLatest (withCheckCacheTreeCommit "aaaa" h0) key fp remote
    hit <- lookupLatest (withCheckCacheTreeCommit "bbbb" h0) key fp
    assertEq "latest hits across tree commits" (Just remote) hit

testLatestNoProviderField :: IO ()
testLatestNoProviderField =
  withSystemTempDirectory "om-cc-gitmv" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        src = GitHub "o" "r" "v"
        key = PackageKey "dev-lang/foo"
        remote = parseEbuildVersion "1.2.3"
    pkgDir <- setupPkg overlay
    now <- getCurrentTime
    (h, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    fp <- withNewTreeLock $ \tree -> computeFingerprintFromDir tree src pkgDir "foo"
    storeLatest h key fp remote
    hit <- lookupLatest h key fp
    assertEq "latest still hits without overlay provider" (Just remote) hit

testMissingOverlayProviderMiss :: IO ()
testMissingOverlayProviderMiss =
  withSystemTempDirectory "om-cc-missing-prov" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        src = GitHub "subsy" "ralph-tui" "v"
        key = PackageKey "dev-util/ralph-tui"
        dummyProv =
          CacheFingerprint
            { cfLocalPvs = ["1.1.0"],
              cfSourceId = "github:oven-sh/bun",
              cfContentHash = "abc"
            }
    ralphDir <- do
      let d = overlay </> "dev-util" </> "ralph-tui"
      createDirectoryIfMissing True d
      TIO.writeFile (d </> "ralph-tui-1.0.0.ebuild") "EAPI=8\n"
      pure d
    now <- getCurrentTime
    (h, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    consumerFp <- withNewTreeLock $ \tree -> computeFingerprintFromDir tree src ralphDir "ralph-tui"
    -- Old-schema deps entry: no overlay-provider field.
    storeDeps h key consumerFp Nothing emptyDepsPlan
    miss <- lookupDeps h key consumerFp (Just dummyProv)
    assertEq "missing overlay-provider field is a miss" Nothing miss

testOldCargoPlanUnusable :: IO ()
testOldCargoPlanUnusable =
  assertEq
    "old cargo without snapshots"
    False
    ( cachedDepsPlanUsable
        (Cargo Nothing Nothing CargoGitTag)
        (GitHub "o" "r" "v")
        emptyDepsPlan
    )

testNonCargoPlanUsableWithoutSnapshots :: IO ()
testNonCargoPlanUsableWithoutSnapshots =
  assertEq
    "go plan without cargo fields"
    True
    ( cachedDepsPlanUsable
        (Go Nothing)
        (GitHub "o" "r" "v")
        emptyDepsPlan
    )

cargoV2Snapshot :: CargoTagFloorSnapshot
cargoV2Snapshot =
  CargoTagFloorSnapshot
    { ctfsPV = parseEbuildVersion "0.50.0",
      ctfsFloor = Just "1.91.0",
      ctfsCoverage = Just CargoCoverageComplete,
      ctfsReasons = [],
      ctfsProvenance =
        [ CargoPathProvenance
            { cppPath = "cli/Cargo.toml",
              cppFloor = Just "1.91.0"
            }
        ]
    }

cargoV2Plan :: RuntimeLanePlan
cargoV2Plan =
  emptyDepsPlan
    { rlpUniquePVs = [parseEbuildVersion "0.50.0"],
      rlpRuntimeAtom = "dev-lang/rust|rust-bin",
      rlpDirectTagFloors = [cargoV2Snapshot],
      rlpFloorPolicy = Just (cargoFloorPolicyKey "v" (Just "cli") Nothing)
    }

testCargoV2SnapshotRoundTrip :: IO ()
testCargoV2SnapshotRoundTrip =
  withSystemTempDirectory "om-cc-cargo-v2" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        src = GitHub "jdx" "usage" "v"
        key = PackageKey "dev-util/usage"
        eco = Cargo Nothing (Just "cli") CargoGitTag
    pkgDir <- do
      let d = overlay </> "dev-util" </> "usage"
      createDirectoryIfMissing True d
      TIO.writeFile (d </> "usage-0.50.0.ebuild") "EAPI=8\n"
      pure d
    now <- getCurrentTime
    (h, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    fp <- withNewTreeLock $ \tree -> computeFingerprintFromDir tree src pkgDir "usage"
    storeDeps h key fp Nothing cargoV2Plan
    flushCheckCache h
    hit <- lookupDeps h key fp Nothing
    assertEq "v2 round-trip" (Just cargoV2Plan) hit
    assertEq
      "v2 usable"
      True
      (cachedDepsPlanUsable eco src cargoV2Plan)
    let noCov =
          cargoV2Plan
            { rlpDirectTagFloors =
                [cargoV2Snapshot {ctfsCoverage = Nothing}]
            }
    assertEq
      "missing coverage is a miss"
      False
      (cachedDepsPlanUsable eco src noCov)

testCargoOldPolicyMisses :: IO ()
testCargoOldPolicyMisses = do
  let usable version =
        cachedDepsPlanUsable
          (Cargo Nothing (Just "cli") CargoGitTag)
          (GitHub "jdx" "usage" "v")
          cargoV2Plan {rlpFloorPolicy = Just (version <> "|prefix=v|pkg=cli|lock=")}
  assertEq "policy versions 1, 3 and 4" [False, False, True] (map usable ["1", "3", "4"])

testCargoPolicyKeyInvalidation :: IO ()
testCargoPolicyKeyInvalidation = do
  let src = GitHub "jdx" "usage" "v"
      plan = cargoV2Plan
  assertEq
    "matching key hits"
    True
    (cachedDepsPlanUsable (Cargo Nothing (Just "cli") CargoGitTag) src plan)
  assertEq
    "prefix change misses"
    False
    ( cachedDepsPlanUsable
        (Cargo Nothing (Just "cli") CargoGitTag)
        (GitHub "jdx" "usage" "")
        plan
    )
  assertEq
    "subdir change misses"
    False
    (cachedDepsPlanUsable (Cargo Nothing Nothing CargoGitTag) src plan)
  assertEq
    "lock subdir change misses"
    False
    (cachedDepsPlanUsable (Cargo (Just "lock") (Just "cli") CargoGitTag) src plan)

------------------------------------------------------------------------
-- Release channels
------------------------------------------------------------------------

claudeChannels :: T.Text -> [ReleaseChannel]
claudeChannels stableUrl =
  [ ReleaseChannel "latest" (Http "https://downloads.claude.ai/claude-code-releases/latest" Nothing),
    ReleaseChannel "stable" (Http stableUrl Nothing)
  ]

stableFeed :: T.Text
stableFeed = "https://downloads.claude.ai/claude-code-releases/stable"

-- | A claude-code-bin package with one ebuild; returns its ebuild record.
setupClaude :: FilePath -> IO [Ebuild]
setupClaude overlay = do
  let pkgDir = overlay </> "dev-util" </> "claude-code-bin"
      file = pkgDir </> "claude-code-bin-2.1.354.ebuild"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile file "EAPI=8\n"
  pure [Ebuild "dev-util" "claude-code-bin" "2.1.354" file]

claudeEntry :: [Ebuild] -> PackageEntry
claudeEntry locals =
  PackageEntry
    { peKey = PackageKey "dev-util/claude-code-bin",
      pePN = "claude-code-bin",
      peLocal = parseEbuildVersion "2.1.354",
      pePath = case locals of
        e : _ -> ebuildPath e
        [] -> ""
    }

testAptUrlChangeMisses :: IO ()
testAptUrlChangeMisses =
  withSystemTempDirectory "om-cc-apt-url" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        key = PackageKey "dev-lang/foo"
        open = openAt getCurrentTime cacheDir (CacheTtl (5 * 60)) False overlay
        stored = AptIndex "foo" [Feed (Just "amd64") "https://example.com/amd64", Feed (Just "arm64") "https://example.com/arm64"]
    pkgDir <- setupPkg overlay
    let fingerprint src = withNewTreeLock $ \tree -> computeFingerprintFromDir tree src pkgDir "foo"
    (h, _) <- open
    fp <- fingerprint stored
    storeLatest h key fp (parseEbuildVersion "2.0.0")
    flushCheckCache h
    (h2, _) <- open
    assertEq "same source" (Just (parseEbuildVersion "2.0.0")) =<< lookupLatest h2 key fp
    for_
      [ ("arm64 URL", AptIndex "foo" [Feed (Just "amd64") "https://example.com/amd64", Feed (Just "amd64") "https://example.com/new"]),
        ("amd64 URL", AptIndex "foo" [Feed (Just "amd64") "https://example.com/new", Feed (Just "arm64") "https://example.com/arm64"]),
        ("package", AptIndex "bar" [Feed (Just "amd64") "https://example.com/amd64", Feed (Just "arm64") "https://example.com/arm64"])
      ]
      $ \(label, src) -> do
        changed <- fingerprint src
        assertEq (label <> " changed") Nothing =<< lookupLatest h2 key changed

-- | A check stores the version, and the next one reads neither index.
testAptReusedWithinTtl :: IO ()
testAptReusedWithinTtl =
  withSystemTempDirectory "om-cc-apt" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        pn = "claude-desktop-bin"
        pkgDir = overlay </> "dev-util" </> T.unpack pn
        ebuild = Ebuild {ebuildCategory = "dev-util", ebuildPackage = pn, ebuildVersion = "20.3155.1", ebuildPath = pkgDir </> "claude-desktop-bin-20.3155.1.ebuild"}
        entry = PackageEntry {peKey = PackageKey "dev-util/claude-desktop-bin", pePN = pn, peLocal = parseEbuildVersion "20.3155.1", pePath = ebuildPath ebuild}
    createDirectoryIfMissing True pkgDir
    TIO.writeFile (ebuildPath ebuild) "EAPI=8\nKEYWORDS=\"-* ~amd64 ~arm64\"\n"
    now <- getCurrentTime
    clock <- newIORef now
    let run fetch = do
          (h, _) <- openAt (readIORef clock) cacheDir (CacheTtl (5 * 60)) False overlay
          report <- checkPackage everyArchitectureStays fetch h entry [ebuild]
          flushCheckCache h
          pure report
    first <- run (const (pure (Right (fetched (parseEbuildVersion "20.3155.2")))))
    assertEq
      "outdated"
      (Outdated [OutdatedLine (parseEbuildVersion "20.3155.1") (parseEbuildVersion "20.3155.2") Nothing False])
      (reportStatus first)
    writeIORef clock (addUTCTime 60 now)
    second <- run (const (fail "an index was fetched within the TTL"))
    assertEq "same report" first second

-- | An architecture is behind for some minutes only, so the version that waits
-- for it is asked for again.
testWaitingNotStored :: IO ()
testWaitingNotStored =
  withSystemTempDirectory "om-cc-waiting" $ \tmp -> do
    let overlay = tmp </> "ov"
        pn = "grok-bot-bin"
        pkgDir = overlay </> "dev-util" </> T.unpack pn
        ebuild = Ebuild {ebuildCategory = "dev-util", ebuildPackage = pn, ebuildVersion = "1.16.0", ebuildPath = pkgDir </> "grok-bot-bin-1.16.0.ebuild"}
        entry = PackageEntry {peKey = PackageKey "dev-util/grok-bot-bin", pePN = pn, peLocal = parseEbuildVersion "1.16.0", pePath = ebuildPath ebuild}
    createDirectoryIfMissing True pkgDir
    TIO.writeFile (ebuildPath ebuild) "EAPI=8\nKEYWORDS=\"-* ~amd64 ~arm64\"\n"
    now <- getCurrentTime
    asked <- newIORef []
    let run arm64 = do
          writeIORef asked []
          (h, _) <- openAt (pure now) (tmp </> "check-cache") (CacheTtl (5 * 60)) False overlay
          let http req = do
                modifyIORef' asked (<> [path req])
                pure (Right (fakeResponse 200 (if "linux-arm64" `BSC.isInfixOf` path req then grokBotFeed arm64 "abc" "arm64" "arm64" else grokBotFeed "1.17.0" "def" "x64" "amd64")))
          latch <- newGitHubLatch
          report <- checkPackage everyArchitectureStays (productionFetcherWithLatch http latch Nothing) h entry [ebuild]
          flushCheckCache h
          (reportStatus report,) . length <$> readIORef asked
        latest = Ok (parseEbuildVersion "1.16.0")
        newer = Outdated [OutdatedLine (parseEbuildVersion "1.16.0") (parseEbuildVersion "1.17.0") Nothing False]
    assertEq "arm64 is behind" (latest, 2) =<< run "1.16.0"
    assertEq "both feeds are asked again" (latest, 2) =<< run "1.16.0"
    assertEq "arm64 follows" (newer, 2) =<< run "1.17.0"
    assertEq "now it is stored" (newer, 0) =<< run "1.17.0"

testChannelsReusedWithinTtl :: IO ()
testChannelsReusedWithinTtl =
  withSystemTempDirectory "om-cc-chan" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        chans = claudeChannels stableFeed
    locals <- setupClaude overlay
    now <- getCurrentTime
    clock <- newIORef now
    calls <- newIORef (0 :: Int)
    let fetch (Http url _) = do
          modifyIORef' calls (+ 1)
          pure . Right . parseEbuildVersion $
            if url == stableFeed then "2.1.352" else "2.1.355"
        fetch other = pure (Left ("unexpected " <> T.pack (show other)))
    (h, _) <- openAt (readIORef clock) cacheDir (CacheTtl (5 * 60)) False overlay
    first <- checkChannels withNewTreeLock everyArchitectureStays (fetching fetch) Nothing h (claudeEntry locals) locals chans
    assertTrue "first check fetched both feeds" . (== 2) =<< readIORef calls
    flushCheckCache h
    writeIORef clock (addUTCTime 60 now)
    (h2, _) <- openAt (readIORef clock) cacheDir (CacheTtl (5 * 60)) False overlay
    let noFetch _ = fail "a channel feed was fetched within the TTL"
    second <- checkChannels withNewTreeLock everyArchitectureStays noFetch Nothing h2 (claudeEntry locals) locals chans
    assertEq "same targets" (chkTargets <$> first) (chkTargets <$> second)
    fp <- withNewTreeLock $ \tree -> computeChannelsFingerprint tree chans locals
    stored <- lookupChannelTargets h2 (PackageKey "dev-util/claude-code-bin") fp
    assertEq
      "one PV per channel"
      (Just [("latest", parseEbuildVersion "2.1.355"), ("stable", parseEbuildVersion "2.1.352")])
      stored
    stats <- cacheStats h2
    assertEq "hit" 1 (csHits stats)

testChannelsUrlChangeMisses :: IO ()
testChannelsUrlChangeMisses =
  withSystemTempDirectory "om-cc-chan-url" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        key = PackageKey "dev-util/claude-code-bin"
        pkgDir = overlay </> "dev-util" </> "claude-code-bin"
    _ <- setupClaude overlay
    now <- getCurrentTime
    (h, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    fpOld <- withNewTreeLock $ \tree -> computeChannelsFingerprintFromDir tree (claudeChannels "https://example.invalid/stable") pkgDir "claude-code-bin"
    storeChannelTargets h key fpOld [("latest", parseEbuildVersion "2.1.355"), ("stable", parseEbuildVersion "2.1.352")]
    flushCheckCache h
    (h2, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    fpNew <- withNewTreeLock $ \tree -> computeChannelsFingerprintFromDir tree (claudeChannels stableFeed) pkgDir "claude-code-bin"
    assertTrue "source id changed" (cfSourceId fpOld /= cfSourceId fpNew)
    assertEq "miss" Nothing =<< lookupChannelTargets h2 key fpNew
    reordered <- withNewTreeLock $ \tree -> computeChannelsFingerprintFromDir tree (reverse (claudeChannels stableFeed)) pkgDir "claude-code-bin"
    assertTrue "order is part of the source id" (cfSourceId reordered /= cfSourceId fpNew)
    assertEq "a latest entry never serves a channel lookup" Nothing =<< lookupLatest h2 key fpOld

testChannelsFetchFailureStoresNothing :: IO ()
testChannelsFetchFailureStoresNothing =
  withSystemTempDirectory "om-cc-chan-fail" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        chans = claudeChannels stableFeed
    locals <- setupClaude overlay
    now <- getCurrentTime
    (h, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    let fetch (Http url _)
          | url == stableFeed = pure (Left ("HTTP 503 from " <> url))
        fetch _ = pure (Right (parseEbuildVersion "2.1.355"))
    result <- checkChannels withNewTreeLock everyArchitectureStays (fetching fetch) Nothing h (claudeEntry locals) locals chans
    case result of
      Left err -> assertTrue "names the channel" ("fetch failed: stable channel" `T.isPrefixOf` checkErrorMessage err)
      Right _ -> fail "expected a fetch failure"
    flushCheckCache h
    (h2, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    fp <- withNewTreeLock $ \tree -> computeChannelsFingerprint tree chans locals
    assertEq "nothing stored" Nothing =<< lookupChannelTargets h2 (PackageKey "dev-util/claude-code-bin") fp

reloadTags :: UTCTime -> Maybe UpstreamTags -> IO (Maybe RuntimeLanePlan)
reloadTags now tags = reloadPlan now emptyDepsPlan {rlpUpstreamTags = tags}

-- | Store a plan, then read it back through the file.
reloadPlan :: UTCTime -> RuntimeLanePlan -> IO (Maybe RuntimeLanePlan)
reloadPlan now plan = snd <$> storedPlan now plan

-- | The file that a stored plan leaves, and the plan read back from it.
storedPlan :: UTCTime -> RuntimeLanePlan -> IO (Text, Maybe RuntimeLanePlan)
storedPlan now plan =
  withSystemTempDirectory "om-cc-tags" $ \tmp -> do
    let overlay = tmp </> "ov"
        cacheDir = tmp </> "check-cache"
        key = PackageKey "dev-lang/foo"
    pkgDir <- setupPkg overlay
    (h, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    fp <- withNewTreeLock $ \tree -> computeFingerprintFromDir tree (GitHub "o" "r" "v") pkgDir "foo"
    storeDeps h key fp Nothing plan
    flushCheckCache h
    written <- TIO.readFile . (cacheDir </>) . checkCacheFileName =<< makeAbsolute overlay
    (reopened, _) <- openAt (pure now) cacheDir (CacheTtl (5 * 60)) False overlay
    (written,) <$> lookupDeps reopened key fp Nothing

skipAt :: Maybe UTCTime -> SkippedVersion
skipAt = SkippedVersion (parseEbuildVersion "2.0.0") "v2.0.0"

testUpstreamTagsRoundTrip :: IO ()
testUpstreamTagsRoundTrip = do
  now <- getCurrentTime
  let known = UpstreamVersion (parseEbuildVersion "1.0.0") (Just "v1.0.0")
      tags = UpstreamTags [skipAt (Just now), skipAt Nothing] [known (Just (T.replicate 40 "a")), known Nothing] (Just (addUTCTime (-60) now))
  got <- reloadTags now (Just tags)
  assertEq "same tags" (Just (Just tags)) (rlpUpstreamTags <$> got)

testPlanWithoutTagsUnusable :: IO ()
testPlanWithoutTagsUnusable = do
  now <- getCurrentTime
  got <- reloadTags now Nothing
  let usable src = maybe False (cachedDepsPlanUsable (Go Nothing) src) got
  assertEq "read without the field" (Just Nothing) (rlpUpstreamTags <$> got)
  assertTrue "a GitHub source is planned again" (not (usable (GitHub "o" "r" "v")))
  assertTrue "npm has no tags to miss" (usable (Npm "foo"))

-- | The reader takes the requirement as optional, so a key that the writer
-- does not use would lose it without an error.
testLaneRequirementRoundTrip :: IO ()
testLaneRequirementRoundTrip = do
  now <- getCurrentTime
  let plan =
        planFromTargets
          [ LaneTarget
              { ltLane = LaneAmd64Plain,
                ltCeiling = Just (parseEbuildVersion "1.26.5"),
                ltPackagePV = Just (parseEbuildVersion "2.0.0"),
                ltRuntimeReq = Just "1.26.0"
              },
            LaneTarget {ltLane = LaneArm64Tilde, ltCeiling = Nothing, ltPackagePV = Nothing, ltRuntimeReq = Nothing}
          ]
  (written, got) <- storedPlan now plan
  assertTrue "under its key" ("\"runtime_req\":\"1.26.0\"" `T.isInfixOf` written)
  assertEq "same plan" (Just plan) got

testUnreadableRoundTrip :: IO ()
testUnreadableRoundTrip = do
  now <- getCurrentTime
  let two =
        [ UnreadableVersion (parseEbuildVersion "2.1.0") "tag v2.1.0 has no go.mod",
          UnreadableVersion (parseEbuildVersion "2.0.0") "go.mod has no readable go version"
        ]
  for_ [[], two] $ \versions -> do
    got <- reloadPlan now emptyDepsPlan {rlpUnreadable = Just versions}
    assertEq "same versions" (Just (Just versions)) (rlpUnreadable <$> got)
    assertEq "usable" (Just True) (cachedDepsPlanUsable (Go Nothing) (GitHub "o" "r" "v") <$> got)

-- | An entry of an older build is planned again in every ecosystem.
testPlanWithoutUnreadableUnusable :: IO ()
testPlanWithoutUnreadableUnusable = do
  now <- getCurrentTime
  for_
    [ ("Go", Go Nothing, GitHub "o" "r" "v", emptyDepsPlan),
      ("Npm", NpmEco, Npm "foo", emptyDepsPlan {rlpUpstreamTags = Nothing}),
      ("Cargo", Cargo Nothing (Just "cli") CargoGitTag, GitHub "jdx" "usage" "v", cargoV2Plan)
    ]
    $ \(name, eco, src, plan) -> do
      let usable = fmap (cachedDepsPlanUsable eco src)
      new <- reloadPlan now plan
      old <- reloadPlan now plan {rlpUnreadable = Nothing}
      assertEq (name <> " with the field") (Just True) (usable new)
      assertEq (name <> " without it") (Just Nothing) (rlpUnreadable <$> old)
      assertEq (name <> " is planned again") (Just False) (usable old)

testCachedSkipAges :: IO ()
testCachedSkipAges = do
  stored <- getCurrentTime
  let committed = addUTCTime (60 - 24 * 3600) stored
  got <- reloadTags stored (Just (UpstreamTags [skipAt (Just committed)] [] Nothing))
  tags <- maybe (fail "no cached tags") pure (got >>= rlpUpstreamTags)
  let levelAt later = map tfLevel (tagFindings True (addUTCTime later stored) tags "foo" [])
  assertEq "still young" [FindingInfo] (levelAt 0)
  assertEq "two minutes later" [FindingWarning] (levelAt 120)
