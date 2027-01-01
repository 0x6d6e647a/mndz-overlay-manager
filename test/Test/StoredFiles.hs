{-# LANGUAGE OverloadedStrings #-}

-- | Plans, checks and updates that find upstream files from an earlier run.
-- The planners run with the production fetchers over a fake GitHub.
module Test.StoredFiles
  ( integrationTests,
  )
where

import CLI.Progress (noopMultiHandle)
import CLI.Results (reportOutdated)
import Colog (LogAction (..), Message, Msg (..), usingLoggerT)
import Config.Types (CheckCacheTtl (..))
import Control.Concurrent.MVar (newMVar)
import Control.Monad (forM_, void)
import Data.Aeson (Value (..))
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sortOn, (\\))
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Ord (Down (..))
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Text.IO qualified as TIO
import Data.Time.Clock (getCurrentTime)
import Metrics.Core (Metrics, noopMetrics)
import Network.HTTP.Client (Response)
import Overlay.Types (Ebuild (..))
import Overlay.Version (parseEbuildVersion)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath (takeBaseName, (</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.FailedFetch (PlanCase (..), cases, planTree, raw)
import Test.HttpFake (fakeGitHub, fakeResponse, fakeResponseHeaders)
import Test.Metrics (evKind, field, footerOf, withRecorded)
import Test.Support (dualArchGoCeilings, everyArchitectureStays, fakeCommit, fakeTagArchive, fullyReleased, writeMatchingCachesForPackage)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Test.Waves (baseSpine, cleanGit, initGitDir, preflightOk)
import Update.Assets.Hash (digestSHA512, hashBytes)
import Update.Assets.Release (ReleaseAsset (..), ReleaseFailure (..), ReleaseInfo (..), ReleaseOps (..))
import Update.Check (checkOverlayWithDepsPlan, finishOutdatedReports, groupNewest)
import Update.CheckCache (CheckCacheHandle, flushCheckCache, openCheckCacheAt)
import Update.Deps.Plan
import Update.GitHub (GitHubLatch, newGitHubLatch)
import Update.Http (HttpClient, httpLbsEither)
import Update.Runtime.Lanes (PlanError, RuntimeLanePlan (..))
import Update.Spine (UpdateSpineDeps (..), UpdateSpineResult (..), runUpdatePhases)
import Update.Types (ApplyOutcome (..), UpdateReport (..), UpdateSource (..), UpdateStatus (..), mkPackageKey)
import Update.UpstreamStore (openUpstreamStore)
import Update.UpstreamTag (UpstreamVersion (..))

integrationTests :: TestTree
integrationTests =
  testGroup
    "StoredFiles"
    [ testGroup
        "Second Plan"
        [ testCase (T.unpack (pcName c) <> ", " <> host <> ", " <> label) (testSecondPlan c token body)
        | c <- gitHubCases,
          (host, token) <- [("API", Just "tok"), ("CDN", Nothing)],
          (label, body) <- [("readable", Just (goodBody c)), ("missing", Nothing)],
          -- uv and PDM need the lock itself.
          isJust body || pcName c `notElem` ["uv.lock", "pdm.lock"]
        ],
      testGroup "Failed Halfway" [testCase (T.unpack (pcName c)) (testFailedHalfway c) | c <- gitHubCases],
      testCase "Refresh And A Disabled Check Cache" testRefresh,
      testCase "Rate Limit Ends The Check" testRateLimit,
      testCase "File CDN Is Down" testCdnDown,
      testCase "Cached Plans Count No Files" testCachedPlanCounts,
      testCase "Outdated Passes On The Cached Commits" testCachedCommitsPassedOn,
      testCase "Update After Outdated" testUpdateAfterOutdated
    ]
  where
    -- npm packages read no file of a repository.
    gitHubCases = [c | c <- cases, GitHub {} <- [pcSource c]]

------------------------------------------------------------------------
-- Plans

versions :: [T.Text]
versions = ["1.4.2", "1.0.4"]

commitOf :: T.Text -> T.Text
commitOf = fakeCommit . parseEbuildVersion

-- | What the file that a case is about holds when 1.4.2 can be read.
goodBody :: PlanCase -> T.Text
goodBody c =
  fromMaybe "[project]\nrequires-python = \">=3.13\"\n" $
    lookup (T.replace "1.4.2" "1.0.4" (pcFailing c)) (pcSite c)

-- | Files by their URL at the CDN, with the tag.
type Site = Map.Map T.Text (Response LBS.ByteString)

siteOf :: PlanCase -> Maybe T.Text -> Site
siteOf c body = Map.fromList [(url, found text) | (url, text) <- pcSite c <> [(pcFailing c, text) | Just text <- [body]]]

found :: T.Text -> Response LBS.ByteString
found = fakeResponse 200 . LBS.fromStrict . encodeUtf8

-- | A GitHub that has these files at the commits of its tags. Also gives the
-- files that were requested so far, by their URL in the 'Site'.
gitHubWith :: IORef Site -> [T.Text] -> IO (HttpClient, IO [T.Text], IO [T.Text])
gitHubWith site listed = do
  requested <- newIORef []
  (client, urls) <- fakeGitHub (\_ -> pure [("v" <> v, commitOf v) | v <- listed]) $ \file -> do
    let url = raw (foldr (\v -> T.replace (commitOf v) ("v" <> v)) file listed)
    modifyIORef' requested (<> [url])
    Map.findWithDefault (fakeResponse 404 "404: Not Found") url <$> readIORef site
  pure (client, readIORef requested, urls)

-- | Plan the case in a new run over the store in this directory. Also gives
-- the files this run requested.
planCase :: FilePath -> HttpClient -> IO [T.Text] -> Maybe T.Text -> PlanCase -> IO (Either PlanError RuntimeLanePlan, [T.Text])
planCase dir client requested token c = do
  before <- length <$> requested
  latch <- newGitHubLatch
  store <- openUpstreamStore (fail . T.unpack) (dir </> "store")
  let tree = dir </> "tree"
  ops <- planTree tree =<< productionDepsPlanOpsWithLatch noopMetrics (httpLbsEither client) latch everyArchitectureStays store tree token (Just tree)
  result <- pcPlan c ops (pcSource c) [parseEbuildVersion "1.0.4"]
  (result,) . drop before <$> requested

testSecondPlan :: PlanCase -> Maybe T.Text -> Maybe T.Text -> IO ()
testSecondPlan c token body = withSystemTempDirectory "om-second-plan-" $ \tmp -> do
  site <- newIORef (siteOf c body)
  (client, requested, urls) <- gitHubWith site versions
  let plan = planCase tmp client requested token c
  (first, firstFiles) <- plan
  _ <- assertRight "first plan" first
  (second, secondFiles) <- plan
  assertEq "same plan" first second
  assertTrue "the first run requested files" (not (null firstFiles))
  assertEq "only missing files are requested again" (filter (`Map.notMember` siteOf c body) firstFiles) secondFiles
  let host = if isJust token then "https://api.github.com/" else "https://raw.githubusercontent.com/"
  assertTrue "one host" . all (host `T.isPrefixOf`) . filter (not . ("/tags" `T.isInfixOf`)) =<< urls

testFailedHalfway :: PlanCase -> IO ()
testFailedHalfway c = withSystemTempDirectory "om-halfway-" $ \tmp -> do
  let whole = siteOf c (Just (goodBody c))
  site <- newIORef (Map.insert (pcFailing c) (fakeResponse 503 "") whole)
  (client, requested, _) <- gitHubWith site versions
  let plan = planCase tmp client requested (Just "tok") c
  (failed, failedFiles) <- plan
  _ <- assertLeft "a file failed" (void failed)
  writeIORef site whole
  (resumed, files) <- plan
  _ <- assertRight "plan" resumed
  let kept = [file | file <- failedFiles, file /= pcFailing c, file `Map.member` whole]
  assertTrue "the failed file is requested" (pcFailing c `elem` files)
  assertEq "no file is requested twice" [] (filter (`elem` files) kept)
  (again, _) <- planCase (tmp </> "other") client requested (Just "tok") c
  assertEq "same plan as from an empty store" again resumed

------------------------------------------------------------------------
-- Commands

-- | crush at 1.0.0 in an overlay under this directory.
crushEbuilds :: FilePath -> IO [Ebuild]
crushEbuilds tmp = do
  let overlay = tmp </> "ov"
      pkgDir = overlay </> "dev-util" </> "crush"
      ebuild = Ebuild "dev-util" "crush" "1.0.0" (pkgDir </> "crush-1.0.0.ebuild")
  createDirectoryIfMissing True pkgDir
  exists <- doesFileExist (ebuildPath ebuild)
  if exists
    then pure ()
    else do
      TIO.writeFile (ebuildPath ebuild) $
        T.unlines
          [ "EAPI=8",
            "BDEPEND=\">=dev-lang/go-1.25.0:=\"",
            "KEYWORDS=\"~amd64 ~arm64\"",
            "SRC_URI=\"https://github.com/charmbracelet/crush/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
            "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/crush-${PV}/crush-${PV}-vendor.tar.xz\""
          ]
      TIO.writeFile (pkgDir </> "Manifest") "DIST crush-1.0.0.tar.gz 1 SHA512 aa\nDIST crush-1.0.0-vendor.tar.xz 1 SHA512 bb\n"
      writeMatchingCachesForPackage overlay "dev-util" "crush" pkgDir
  pure [ebuild]

crushFiles :: Site
crushFiles =
  Map.fromList
    [ (raw "charmbracelet/crush/v1.0.0/go.mod", found "module x\ngo 1.25.0\n"),
      (raw "charmbracelet/crush/v1.4.2/go.mod", found "module x\ngo 1.25.3\n")
    ]

crushVersions :: [T.Text]
crushVersions = ["1.4.2", "1.0.0"]

-- | A new run's planners and check cache, as a command opens them.
openRun :: FilePath -> Metrics -> HttpClient -> GitHubLatch -> Maybe T.Text -> CheckCacheTtl -> Bool -> IO (DepsPlanOps, CheckCacheHandle)
openRun tmp m client latch token ttl refresh = do
  store <- openUpstreamStore (fail . T.unpack) (tmp </> "store")
  base <- productionDepsPlanOpsWithLatch m (httpLbsEither client) latch everyArchitectureStays store (tmp </> "tree") token (Just (tmp </> "ov"))
  go <- newMVar (Just (dualArchGoCeilings (Just "1.26.0") (Just "1.26.0")))
  (cache, _) <- openCheckCacheAt getCurrentTime (Just (tmp </> "cache")) ttl refresh (tmp </> "ov")
  pure (base {dpoReleases = fullyReleased, dpoGoCeilingsCache = go}, cache)

data Check = Check
  { ckReports :: [UpdateReport],
    ckPrinted :: [T.Text],
    ckLog :: [T.Text],
    -- | Why the command exits with status 1.
    ckFailure :: Maybe T.Text,
    ckLatch :: GitHubLatch
  }

-- | What @outdated@ does for crush.
outdated :: FilePath -> Metrics -> HttpClient -> Maybe T.Text -> CheckCacheTtl -> Bool -> IO Check
outdated tmp m client token ttl refresh = do
  ebuilds <- crushEbuilds tmp
  latch <- newGitHubLatch
  (ops, cache) <- openRun tmp m client latch token ttl refresh
  reports <- checkOverlayWithDepsPlan 1 noopMultiHandle (\_ -> pure (Left "not a GitMv package")) ops cache ebuilds
  flushCheckCache cache
  printed <- newIORef []
  logged <- newIORef []
  failure <-
    usingLoggerT (LogAction (\(msg :: Message) -> modifyIORef' logged (<> [msgText msg]))) $
      reportOutdated (\line -> modifyIORef' printed (<> [line])) (\_ -> pure []) latch reports
  Check reports <$> readIORef printed <*> readIORef logged <*> pure failure <*> pure latch

testRefresh :: IO ()
testRefresh = forM_ [("refresh", CacheTtl 300, True), ("disabled check cache", CacheDisabled, False)] $ \(name, ttl, refresh) ->
  withSystemTempDirectory "om-stored-refresh-" $ \tmp -> do
    site <- newIORef crushFiles
    (client, requested, urls) <- gitHubWith site crushVersions
    let run = outdated tmp noopMetrics client (Just "tok") ttl refresh
        lists = length . filter ("/tags" `T.isInfixOf`) <$> urls
    first <- run
    assertEq (name <> ": first run") [raw "charmbracelet/crush/v1.4.2/go.mod"] =<< requested
    second <- run
    assertEq (name <> ": the tags are listed again") 2 =<< lists
    assertEq (name <> ": the file is not requested again") 1 . length =<< requested
    assertTrue (name <> ": 1.4.2 is offered") (any ("1.4.2" `T.isInfixOf`) (ckPrinted first))
    assertEq (name <> ": same output") (ckPrinted first, ckFailure first) (ckPrinted second, ckFailure second)

-- | The first file is read, the second one hits the limit.
testRateLimit :: IO ()
testRateLimit = withSystemTempDirectory "om-stored-limit-" $ \tmp -> do
  let newest = raw "charmbracelet/crush/v1.4.2/go.mod"
      local = raw "charmbracelet/crush/v1.0.0/go.mod"
      -- Only 1.0.0 fits, so both files are needed.
      files = Map.insert newest (found "module x\ngo 1.27.0\n") crushFiles
      limited = fakeResponseHeaders 403 [("x-ratelimit-remaining", "0"), ("x-ratelimit-reset", "1700000000")] "{\"message\":\"API rate limit exceeded\"}"
  site <- newIORef (Map.insert local limited files)
  (client, requested, _) <- gitHubWith site crushVersions
  let run = outdated tmp noopMetrics client (Just "tok") (CacheTtl 300) True
  stopped <- run
  case ckFailure stopped of
    Just err -> forM_ ["HTTP 403", "API rate limit exceeded", "reset=1700000000"] $ \part -> assertTrue (T.unpack part) (part `T.isInfixOf` err)
    Nothing -> fail "the command has to end with exit status 1"
  -- The package's warning comes first and names the tag.
  let warning = maybe "" (\err -> "dev-util/crush: " <> err <> " (tag v1.0.0)") (ckFailure stopped)
  assertEq "log" (warning : maybe [] pure (ckFailure stopped)) (ckLog stopped)
  assertEq "nothing is printed" [] (ckPrinted stopped)
  (completed, _) <- finishOutdatedReports (ckLatch stopped) (ckReports stopped)
  assertEq "the stopped package is not a completed one" [] (map reportStatus completed)
  assertEq "both files were requested" [newest, local] =<< requested
  writeIORef site files
  rerun <- run
  assertEq "the rerun succeeds" Nothing (ckFailure rerun)
  assertEq "no failed package" [] [err | FetchError err <- map reportStatus (ckReports rerun)]
  assertEq "it requests only the rest" [newest, local, local] =<< requested

-- | With a token nothing depends on the CDN.
testCdnDown :: IO ()
testCdnDown = withSystemTempDirectory "om-stored-cdn-" $ \tmp -> do
  site <- newIORef crushFiles
  (client, _, urls) <- gitHubWith site crushVersions
  result <- outdated tmp noopMetrics client (Just "tok") (CacheTtl 300) False
  assertTrue "planned" (any ("1.4.2" `T.isInfixOf`) (ckPrinted result))
  assertEq "no request to the CDN" [] . filter ("raw.githubusercontent.com" `T.isInfixOf`) =<< urls

testCachedPlanCounts :: IO ()
testCachedPlanCounts = withSystemTempDirectory "om-stored-counts-" $ \tmp -> do
  site <- newIORef crushFiles
  (client, _, urls) <- gitHubWith site crushVersions
  let run refresh = do
        (_, evs) <- withRecorded $ \m -> outdated tmp m client (Just "tok") (CacheTtl 300) refresh
        footer <- footerOf evs
        counters <- case field "counters" footer of
          Just (Object cs) -> pure (KM.lookup "upstream_files.fetched" cs, KM.lookup "upstream_files.reused" cs)
          other -> fail ("counters: " <> show other)
        pure (counters, length (filter ((== "upstream_file") . evKind) evs))
      counted fetched reused = (Just (Number fetched), Just (Number reused))
  assertEq "first run" (counted 1 0, 1) =<< run False
  before <- length <$> urls
  assertEq "cached plan" (counted 0 0, 0) =<< run False
  assertEq "no request" before . length =<< urls
  assertEq "refresh" (counted 0 1, 0) =<< run True

-- | The files of a cached plan's versions are looked up at the commits that
-- the plan has seen.
testCachedCommitsPassedOn :: IO ()
testCachedCommitsPassedOn = withSystemTempDirectory "om-stored-commits-" $ \tmp -> do
  site <- newIORef crushFiles
  (client, _, _) <- gitHubWith site crushVersions
  ebuilds <- crushEbuilds tmp
  passed <- newIORef []
  latch <- newGitHubLatch
  let check = do
        (ops, cache) <- openRun tmp noopMetrics client latch (Just "tok") (CacheTtl 300) False
        let recording = ops {dpoOnCachedTags = \source known -> modifyIORef' passed (<> [(source, [(upTag v, upCommit v) | v <- known])])}
        _ <- checkOverlayWithDepsPlan 1 noopMultiHandle (\_ -> pure (Left "not a GitMv package")) recording cache ebuilds
        flushCheckCache cache
  check
  assertEq "a live plan has listed them itself" [] =<< readIORef passed
  check
  assertEq "cached plan" [(GitHub "charmbracelet" "crush" "v", [(Just ("v" <> v), Just (commitOf v)) | v <- crushVersions])]
    . map (fmap (sortOn Down))
    =<< readIORef passed

-- | @update@ writes 1.4.2 from the plan of @outdated@. It reads the go.mod
-- again, and has no token because the plan needs no API call.
testUpdateAfterOutdated :: IO ()
testUpdateAfterOutdated = withSystemTempDirectory "om-stored-update-" $ \tmp -> do
  site <- newIORef crushFiles
  (client, _, urls) <- gitHubWith site crushVersions
  ebuilds <- crushEbuilds tmp
  let overlay = tmp </> "ov"
      dist = tmp </> "dist"
      assets = tmp </> "assets"
      pkgDir = overlay </> "dev-util" </> "crush"
  initGitDir assets
  createDirectoryIfMissing True dist
  checked <- outdated tmp noopMetrics client (Just "tok") (CacheTtl 300) False
  assertEq "outdated" Nothing (ckFailure checked)
  before <- urls
  latch <- newGitHubLatch
  (ops, cache) <- openRun tmp noopMetrics client latch Nothing (CacheTtl 300) False
  deps <- baseSpine overlay assets dist cleanGit vendorRelease 2 preflightOk
  let manifest dir name = do
        BS.writeFile (dist </> takeBaseName name <> ".tar.gz") (fakeTagArchive (Just (commitOf "1.4.2")))
        TIO.writeFile (dir </> "Manifest") ("DIST crush-1.4.2.tar.gz 1 SHA512 aa\nDIST crush-1.4.2-vendor.tar.xz 1 SHA512 " <> digestSHA512 (hashBytes vendorBytes) <> "\n")
        pure (Right ())
  result <-
    runUpdatePhases
      deps {usdDepsPlanOps = ops, usdCheckCache = cache, usdGitHubLatch = latch, usdEbuildRunner = const manifest}
      (groupNewest ebuilds)
      ebuilds
      (groupNewest ebuilds)
  outcomes <- usrOutcomes <$> assertRight "spine" result
  assertEq "crush is updated" [mkPackageKey "dev-util" "crush"] [key | ApplySuccess key _ _ <- outcomes]
  assertEq "no failure" [] [err | ApplyHardFail _ err _ _ <- outcomes]
  body <- TIO.readFile (pkgDir </> "crush-1.4.2.ebuild")
  assertTrue "the go.mod was read again" (">=dev-lang/go-1.25.3:=" `T.isInfixOf` body)
  after <- urls
  assertEq "no tag listing and no file request" [] (after \\ before)
  assertEq "same number of requests" (length before) (length after)

vendorBytes :: BS.ByteString
vendorBytes = "crush-vendor-bytes"

-- | The assets release of crush exists.
vendorRelease :: ReleaseOps
vendorRelease =
  ReleaseOps
    { roGetReleaseByTag = \_ _ tag ->
        pure . Right $ Just (ReleaseInfo 1 tag [ReleaseAsset (tag <> "-vendor.tar.xz") ("https://example/" <> tag) (Just 32)]),
      roDownloadAsset = \_ dest -> Right <$> BS.writeFile dest vendorBytes,
      roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "should not create"))
    }
