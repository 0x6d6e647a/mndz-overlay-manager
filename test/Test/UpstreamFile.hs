{-# LANGUAGE OverloadedStrings #-}

-- | How a run reads the files of an upstream repository, over a fake GitHub.
module Test.UpstreamFile
  ( tests,
  )
where

import Control.Concurrent (newEmptyMVar, putMVar, takeMVar, threadDelay)
import Control.Concurrent.Async (Async, asyncThreadId, cancel, mapConcurrently, poll, wait, withAsync)
import Control.Exception (throwIO)
import Control.Monad (forM_, replicateM_, unless, when)
import Data.Aeson (Value (..))
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString.Lazy qualified as LBS
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, isNothing)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import GHC.Conc (BlockReason (..), ThreadStatus (..), threadStatus)
import Metrics.Core (Metrics, noopMetrics)
import Network.HTTP.Client (Response, requestHeaders)
import Overlay.Version (parseEbuildVersion)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Timeout (timeout)
import Test.Assert (assertEq, assertRight, assertTrue)
import Test.HttpFake (fakeClient, fakeGitHub, fakeResponse, fakeResponseHeaders)
import Test.Metrics (Event, evKind, field, footerOf, withRecorded)
import Test.Support (everyArchitectureStays)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.Deps.Plan (DepsPlanOps (..), minimumBunProbe, productionDepsPlanOpsWithLatch)
import Update.GitHub (GitHubLatch, githubLatchAbortedMessage, newGitHubLatch, peekGitHubLatch)
import Update.Go.ModFetch (GoModKey (..))
import Update.Http (HttpClient, hostWarnings, httpLbsEither)
import Update.Requirement (Requirement (..))
import Update.Types (UpdateSource (..), mkPackageKey)
import Update.UpstreamFile
import Update.UpstreamStore (openUpstreamStore)
import Update.UpstreamTag (UpstreamVersion (..))

tests :: TestTree
tests =
  testGroup
    "UpstreamFile"
    [ testCase "Host By Token" testHostByToken,
      testCase "Request Headers" testHeaders,
      testGroup "Answers" [testCase name (testAnswers token) | (name, token) <- hosts],
      testCase "Unlisted Tag" testUnlistedTag,
      testCase "Tag Moves After The Listing" testTagMoves,
      testCase "Commits Of A Cached Plan" testCachedCommits,
      testGroup
        "Listing After A Read"
        [ listingAfterRead "dpoFetchGoMod" (`dpoFetchGoMod` GoModKey "o" "r" "v1.0" (Just "cmd")) (FileBody . bunManifest),
          listingAfterRead "dpoFetchBunEngines" (\ops -> dpoFetchBunEngines ops "o" "r" "v" "1.0") (Right . Readable . minimumBunProbe),
          listingAfterRead "dpoFetchCargoToml" (\ops -> dpoFetchCargoToml ops "o" "r" "v" "1.0" (Just "crates/a")) (FileBody . bunManifest),
          listingAfterRead "dpoFetchRustToolchain" (\ops -> dpoFetchRustToolchain ops "o" "r" "v" "1.0" Nothing) (FileBody . bunManifest),
          listingAfterRead "dpoFetchSbclVersion" (\ops -> dpoFetchSbclVersion ops "o" "r" "v" "1.0") (FileBody . bunManifest),
          listingAfterRead "dpoFetchFile" (\ops -> dpoFetchFile ops "o" "r" "v1.0" "uv.lock") (FileBody . bunManifest)
        ],
      testCase "Later Run" testLaterRun,
      testCase "Tag Moved Between Runs" testMovedBetweenRuns,
      testCase "Missing File Is Asked For Again" testMissingAgain,
      testCase "Read Once In A Run" testReadOnce,
      testCase "Failure Names The Tag" testFailureNamesTag,
      testCase "Rate Limit" testRateLimit,
      testCase "Unusable Store" testUnusableStore,
      testCase "Events" testEvents,
      testCase "Two Readers At Once" testTwoReaders,
      testCase "Second Reader Waits" testSecondReaderWaits,
      testCase "Slow File Does Not Hold Up Another One" testSlowFile,
      testCase "Asking Reader Is Cancelled" testAskingReaderCancelled
    ]
  where
    hosts = [("api.github.com", Just "tok"), ("raw.githubusercontent.com", Nothing)]

src :: UpdateSource
src = GitHub "o" "r" "v"

commitA, commitB :: T.Text
commitA = T.replicate 40 "a"
commitB = T.replicate 40 "b"

-- | A version of @o/r@ whose tag points to this commit.
tagged :: T.Text -> T.Text -> UpstreamVersion
tagged version commit = UpstreamVersion (parseEbuildVersion version) (Just ("v" <> version)) (Just commit)

apiUrl, rawUrl :: T.Text -> T.Text -> T.Text
apiUrl path ref = "https://api.github.com/repos/o/r/contents/" <> path <> "?ref=" <> ref
rawUrl path ref = "https://raw.githubusercontent.com/o/r/" <> ref <> "/" <> path

type Answer = IO (Response LBS.ByteString)

ok :: LBS.ByteString -> Answer
ok = pure . fakeResponse 200

-- | A GitHub without tags that has these files, by @owner/repo/ref/path@.
withFiles :: [(T.Text, Answer)] -> IO (HttpClient, IO [T.Text])
withFiles files = fakeGitHub (\_ -> pure []) (\file -> Map.findWithDefault (pure (fakeResponse 404 "404: Not Found")) file (Map.fromList files))

-- | A new run over the store in this directory.
newRun :: HttpClient -> Metrics -> Maybe T.Text -> FilePath -> IO UpstreamFiles
newRun client m token dir = do
  latch <- newGitHubLatch
  runWithLatch latch client m token dir

runWithLatch :: GitHubLatch -> HttpClient -> Metrics -> Maybe T.Text -> FilePath -> IO UpstreamFiles
runWithLatch latch client m token dir = newUpstreamFiles m (httpLbsEither client) latch token =<< openUpstreamStore (\_ -> pure ()) dir

-- | The planner's operations in a new run.
newPlanOps :: HttpClient -> Maybe T.Text -> FilePath -> IO DepsPlanOps
newPlanOps client token dir = do
  latch <- newGitHubLatch
  store <- openUpstreamStore (\_ -> pure ()) dir
  productionDepsPlanOpsWithLatch noopMetrics (httpLbsEither client) latch everyArchitectureStays store "/nonexistent/gentoo-tree" token 1 Nothing

fetch :: UpstreamFiles -> T.Text -> FilePath -> IO UpstreamFile
fetch files = fetchFileAtTag files "o" "r"

withStoreDir :: (FilePath -> IO a) -> IO a
withStoreDir act = withSystemTempDirectory "om-upstream-file-" (act . (</> "store"))

testHostByToken :: IO ()
testHostByToken =
  forM_ [(Just "tok", apiUrl), (Nothing, rawUrl), (Just "", rawUrl)] $ \(token, url) -> withStoreDir $ \dir -> do
    (client, urls) <- withFiles [("o/r/" <> commitA <> "/crates/engine/Cargo.toml", ok "engine")]
    files <- newRun client noopMetrics token dir
    noteListedTags files src [tagged "1.0" commitA]
    assertEq "found" (FileBody "engine") =<< fetch files "v1.0" "crates/engine/Cargo.toml"
    assertEq "missing" FileMissing =<< fetch files "v1.0" "Cargo.toml"
    assertEq "URLs" [url "crates/engine/Cargo.toml" commitA, url "Cargo.toml" commitA] =<< urls

-- | Only the API gets the token.
testHeaders :: IO ()
testHeaders = forM_ [(Just "tok", Just "Bearer tok", "application/vnd.github.raw+json"), (Nothing, Nothing, "text/plain")] $
  \(token, authorization, accept) -> withStoreDir $ \dir -> do
    seen <- newIORef []
    client <- fakeClient $ \req -> modifyIORef' seen (requestHeaders req :) >> ok "body"
    files <- newRun client noopMetrics token dir
    assertEq "body" (FileBody "body") =<< fetch files "v1.0" "go.mod"
    headers <- readIORef seen
    assertEq "authorization" [authorization] (map (lookup "Authorization") headers)
    assertEq "accept" [Just accept] (map (lookup "Accept") headers)

-- | Each kind of answer, always from the same host.
testAnswers :: Maybe T.Text -> IO ()
testAnswers token = withStoreDir $ \dir -> do
  let file name = "o/r/" <> commitA <> "/" <> name
      url = if isJust token then apiUrl else rawUrl
      shown = T.takeWhile (/= '?') . (`url` commitA)
  (client, urls) <-
    withFiles
      [ (file "ok", ok "body\xff"),
        (file "gateway", pure (fakeResponse 502 "")),
        (file "refused", pure (fakeResponse 403 "")),
        (file "broken", throwIO (userError "reset"))
      ]
  files <- newRun client noopMetrics token dir
  noteListedTags files src [tagged "1.0" commitA]
  assertEq "200" (FileBody "body\xfffd") =<< fetch files "v1.0" "ok"
  assertEq "404" FileMissing =<< fetch files "v1.0" "absent"
  assertEq "502" (FileFailed ("HTTP 502 from " <> shown "gateway" <> " after 6 attempts (tag v1.0)")) =<< fetch files "v1.0" "gateway"
  assertEq "403" (FileFailed ("HTTP 403 from " <> shown "refused" <> " (tag v1.0)")) =<< fetch files "v1.0" "refused"
  assertEq "transport error" (FileFailed ("connection failed to " <> shown "broken" <> " after 6 attempts: user error (reset) (tag v1.0)")) =<< fetch files "v1.0" "broken"
  assertEq
    "no other host"
    ([url "ok" commitA, url "absent" commitA] <> replicate 6 (url "gateway" commitA) <> [url "refused" commitA] <> replicate 6 (url "broken" commitA))
    =<< urls

testUnlistedTag :: IO ()
testUnlistedTag = forM_ [(Just "tok", apiUrl "go.mod" "refs%2Ftags%2Fv1.0"), (Nothing, rawUrl "go.mod" "v1.0")] $ \(token, url) -> withStoreDir $ \dir -> do
  (client, urls) <- withFiles [("o/r/v1.0/go.mod", ok "module x\n")]
  files <- newRun client noopMetrics token dir
  noteListedTags files src [tagged "2.0" commitA]
  noteListedTags files (Npm "pkg") [tagged "1.0" commitA]
  noteCachedTags files src [tagged "1.0" "not-a-commit"]
  assertEq "read by tag" (FileBody "module x\n") =<< fetch files "v1.0" "go.mod"
  assertEq "URL" [url] =<< urls
  assertEq "nothing is stored" False =<< doesDirectoryExist dir
  assertEq "deleted tag" FileMissing =<< fetch files "v0.9" "go.mod"
  asked <- urls
  assertEq "read again" [FileBody "module x\n", FileMissing] =<< mapM (\tag -> fetch files tag "go.mod") ["v1.0", "v0.9"]
  assertEq "no further request" asked =<< urls

-- | The planner's listing gives the commit, whatever happens to the tag later.
testTagMoves :: IO ()
testTagMoves = forM_ [(Just "tok", apiUrl), (Nothing, rawUrl)] $ \(token, url) -> withStoreDir $ \dir -> do
  tags <- newIORef [("v1.0", commitA)]
  (client, urls) <-
    fakeGitHub (\_ -> readIORef tags) $ \file ->
      ok (if commitA `T.isInfixOf` file then "listed" else "moved")
  ops <- newPlanOps client token dir
  listed <- assertRight "listing" =<< dpoListVersions ops src
  assertEq "commit" [Just commitA] (map upCommit listed)
  writeIORef tags [("v1.0", commitB)]
  assertEq "uv.lock" (FileBody "listed") =<< dpoFetchFile ops "o" "r" "v1.0" "uv.lock"
  assertEq "Cargo.toml" (FileBody "listed") =<< dpoFetchCargoToml ops "o" "r" "v" "1.0" (Just "crates/a")
  assertEq "file URLs" [url "uv.lock" commitA, url "crates/a/Cargo.toml" commitA] . filter (not . ("/tags" `T.isInfixOf`)) =<< urls

testCachedCommits :: IO ()
testCachedCommits = withStoreDir $ \dir -> do
  (client, urls) <- withFiles []
  files <- newRun client noopMetrics (Just "tok") dir
  noteCachedTags files src [tagged "1.0" commitA, tagged "2.0" commitA]
  _ <- fetch files "v1.0" "go.mod"
  noteListedTags files src [tagged "1.0" commitB]
  noteCachedTags files src [tagged "1.0" commitA]
  _ <- fetch files "v1.0" "go.mod"
  _ <- fetch files "v2.0" "go.sum"
  assertEq "the listing wins, before and after" [apiUrl "go.mod" commitA, apiUrl "go.mod" commitB, apiUrl "go.sum" commitA] =<< urls

-- | An operation that read a file at the commit of a cached plan reads it
-- again when a later listing gives the tag another commit. The last argument
-- is the answer for a file that asks for this Bun version.
listingAfterRead :: (Eq a, Show a) => String -> (DepsPlanOps -> IO a) -> (T.Text -> a) -> TestTree
listingAfterRead name readFrom answer = testCase name $ withStoreDir $ \dir -> do
  (client, _) <- fakeGitHub (\_ -> pure [("v1.0", commitB)]) $ \file ->
    case [version | (commit, version) <- [(commitA, "1.1.0"), (commitB, "1.2.0")], commit `T.isInfixOf` file] of
      [version] -> ok (LBS.fromStrict (encodeUtf8 (bunManifest version)))
      _ -> pure (fakeResponse 404 "")
  ops <- newPlanOps client (Just "tok") dir
  dpoOnCachedTags ops src [tagged "1.0" commitA]
  assertEq "file of the cached plan" (answer "1.1.0") =<< readFrom ops
  listed <- assertRight "listing" =<< dpoListVersions ops src
  assertEq "listed commit" [Just commitB] (map upCommit listed)
  assertEq "file of the listing" (answer "1.2.0") =<< readFrom ops

-- | A @package.json@ that asks for this Bun version.
bunManifest :: T.Text -> T.Text
bunManifest version = "{\"engines\":{\"bun\":\">=" <> version <> "\"}}"

-- | A file is kept as soon as it was read, from either host.
testLaterRun :: IO ()
testLaterRun = forM_ [(Just "tok", Nothing), (Nothing, Just "tok")] $ \(first, second) -> withStoreDir $ \dir -> do
  down <- newIORef True
  (client, urls) <-
    withFiles
      [ ("o/r/" <> commitA <> "/one", ok "1"),
        ("o/r/" <> commitA <> "/two", readIORef down >>= \d -> if d then pure (fakeResponse 503 "") else ok "2")
      ]
  let run token = do
        files <- newRun client noopMetrics token dir
        noteListedTags files src [tagged "1.0" commitA]
        mapM (fetch files "v1.0") ["one", "two"]
  failed <- run first
  assertEq "the first file" [FileBody "1"] (take 1 failed)
  before <- length <$> urls
  writeIORef down False
  assertEq "both files" [FileBody "1", FileBody "2"] =<< run second
  assertEq "only the rest is requested" 1 . subtract before . length =<< urls
  assertEq "nothing is left to request" [FileBody "1", FileBody "2"] =<< run second
  assertEq "no request" 1 . subtract before . length =<< urls

testMovedBetweenRuns :: IO ()
testMovedBetweenRuns = withStoreDir $ \dir -> do
  (client, urls) <- withFiles [("o/r/" <> commitA <> "/go.mod", ok "old"), ("o/r/" <> commitB <> "/go.mod", ok "new")]
  let run commit = do
        files <- newRun client noopMetrics (Just "tok") dir
        noteListedTags files src [tagged "1.0" commit]
        fetch files "v1.0" "go.mod"
  assertEq "first run" (FileBody "old") =<< run commitA
  assertEq "moved" (FileBody "new") =<< run commitB
  assertEq "requests" [apiUrl "go.mod" commitA, apiUrl "go.mod" commitB] =<< urls

testMissingAgain :: IO ()
testMissingAgain = withStoreDir $ \dir -> do
  back <- newIORef False
  (client, urls) <- withFiles [("o/r/" <> commitA <> "/go.mod", readIORef back >>= \b -> if b then ok "module x\n" else pure (fakeResponse 404 ""))]
  let run = do
        files <- newRun client noopMetrics (Just "tok") dir
        noteListedTags files src [tagged "1.0" commitA]
        fetch files "v1.0" "go.mod"
  assertEq "unavailable" FileMissing =<< run
  assertEq "still unavailable" FileMissing =<< run
  assertEq "each run asks" 2 . length =<< urls
  writeIORef back True
  assertEq "back" (FileBody "module x\n") =<< run

-- | Every result counts for the whole run, a failure too.
testReadOnce :: IO ()
testReadOnce = withStoreDir $ \dir -> do
  (client, urls) <- withFiles [("o/r/" <> commitA <> "/ok", ok "body"), ("o/r/" <> commitA <> "/refused", pure (fakeResponse 403 ""))]
  files <- newRun client noopMetrics (Just "tok") dir
  noteListedTags files src [tagged "1.0" commitA, tagged "1.0.1" commitA]
  results <- mapM (fetch files "v1.0") ["ok", "absent", "refused"]
  assertEq "same results" results =<< mapM (fetch files "v1.0") ["ok", "absent", "refused"]
  assertEq "three requests" 3 . length =<< urls
  assertEq "another tag of the commit" (FileBody "body") =<< fetch files "v1.0.1" "ok"
  assertEq "it is named in its own failure" (FileFailed "HTTP 403 from https://api.github.com/repos/o/r/contents/refused (tag v1.0.1)") =<< fetch files "v1.0.1" "refused"
  assertEq "no more requests" 3 . length =<< urls

testFailureNamesTag :: IO ()
testFailureNamesTag = forM_ [(Just "tok", "api.github.com"), (Nothing, "raw.githubusercontent.com")] $ \(token, name) -> withStoreDir $ \dir -> do
  (client, _) <- withFiles [("o/r/" <> commitA <> "/crates/engine/Cargo.toml", pure (fakeResponse 503 ""))]
  files <- newRun client noopMetrics token dir
  noteListedTags files src [tagged "0.23.0" commitA]
  result <- fetch files "v0.23.0" "crates/engine/Cargo.toml"
  case result of
    FileFailed err -> do
      forM_ ["HTTP 503", "https://" <> name, "crates/engine/Cargo.toml after 6 attempts", "(tag v0.23.0)"] $ \part ->
        assertTrue (T.unpack (part <> " in " <> err)) (part `T.isInfixOf` err)
      warnings <- hostWarnings client [(mkPackageKey "app-office" "designcraft", err), (mkPackageKey "dev-util" "other", "smoke failed")]
      assertEq
        "the package still counts for the host"
        [name <> " failed 6 times (last: HTTP 503); 1 package failed because of it. This is a problem at that host or the connection to it; try again later."]
        warnings
    other -> fail ("expected a failure: " <> show other)

testRateLimit :: IO ()
testRateLimit = withStoreDir $ \dir -> do
  (client, urls) <-
    withFiles
      [ ("o/r/" <> commitA <> "/one", ok "1"),
        ("o/r/" <> commitA <> "/two", pure (fakeResponseHeaders 403 [("x-ratelimit-remaining", "0"), ("x-ratelimit-reset", "1700000000")] "{\"message\":\"API rate limit exceeded\"}"))
      ]
  latch <- newGitHubLatch
  (results, evs) <- withRecorded $ \m -> do
    files <- runWithLatch latch client m (Just "tok") dir
    noteListedTags files src [tagged "1.0" commitA]
    mapM (fetch files "v1.0") ["one", "two", "three", "three"]
  let limited = "HTTP 403 from https://api.github.com/repos/o/r/contents/two: API rate limit exceeded (remaining=0, reset=1700000000) (tag v1.0)"
  assertEq "results" [FileBody "1", FileFailed limited, FileFailed githubLatchAbortedMessage, FileFailed githubLatchAbortedMessage] results
  assertTrue "the latch tripped" . isJust =<< peekGitHubLatch latch
  assertEq "nothing after the limit is requested" 2 . length =<< urls
  assertEq "nor recorded" [Just "one", Just "two"] (map (textField "path") (fileEvents evs))
  later <- newRun client noopMetrics (Just "tok") dir
  noteListedTags later src [tagged "1.0" commitA]
  assertEq "the file from before is kept" (FileBody "1") =<< fetch later "v1.0" "one"
  assertEq "without a request" 2 . length =<< urls

testUnusableStore :: IO ()
testUnusableStore = withStoreDir $ \dir -> do
  createDirectoryIfMissing True (dir </> "o" </> "r" </> T.unpack commitA </> "go.mod" </> "in the way")
  warned <- newIORef []
  (client, urls) <- withFiles [("o/r/" <> commitA <> "/" <> name, ok "body") | name <- ["go.mod", "go.sum"]]
  latch <- newGitHubLatch
  files <- newUpstreamFiles noopMetrics (httpLbsEither client) latch (Just "tok") =<< openUpstreamStore (\w -> modifyIORef' warned (w :)) dir
  noteListedTags files src [tagged "1.0" commitA]
  forM_ ["both files", "read again"] $ \label -> do
    assertEq label [FileBody "body", FileBody "body"] =<< mapM (fetch files "v1.0") ["go.mod", "go.sum"]
    assertEq "requested once" 2 . length =<< urls
  assertEq "one warning" 1 . length =<< readIORef warned

------------------------------------------------------------------------
-- Metrics

fileEvents :: [Event] -> [Event]
fileEvents = filter ((== "upstream_file") . evKind)

textField :: T.Text -> Event -> Maybe T.Text
textField name e = case field name e of
  Just (String t) -> Just t
  _ -> Nothing

-- | The fetched and reused totals.
totals :: [Event] -> IO (Maybe Value, Maybe Value)
totals evs = do
  footer <- footerOf evs
  case field "counters" footer of
    Just (Object cs) -> pure (KM.lookup "upstream_files.fetched" cs, KM.lookup "upstream_files.reused" cs)
    other -> fail ("counters: " <> show other)

testEvents :: IO ()
testEvents = withStoreDir $ \dir -> do
  attempts <- newIORef (0 :: Int)
  (client, _) <-
    withFiles
      [ ("o/r/" <> commitA <> "/ok", modifyIORef' attempts (+ 1) >> readIORef attempts >>= \n -> if n < 3 then pure (fakeResponse 503 "") else ok "body"),
        ("o/r/" <> commitA <> "/down", pure (fakeResponse 503 "")),
        ("o/r/v2.0/ok", ok "body")
      ]
  let run token act = snd <$> withRecorded (\m -> newRun client m token dir >>= \files -> noteListedTags files src [tagged "1.0" commitA] >> act files)
      -- Without the clock.
      facts e = (map (`textField` e) ["repository", "tag", "path", "host", "result", "commit"], textField "reason" e)
      expected path result commit = map Just ["o/r", if isNothing commit then "v2.0" else "v1.0", path, "api.github.com", result] <> [commit]
      down = "HTTP 503 from https://api.github.com/repos/o/r/contents/down after 6 attempts"
  first <- run (Just "tok") $ \files -> do
    replicateM_ 2 (mapM_ (fetch files "v1.0") ["ok", "absent", "down"])
    fetch files "v2.0" "ok"
  assertEq
    "one event for each file"
    [ (expected "ok" "fetched" (Just commitA), Nothing),
      (expected "absent" "missing" (Just commitA), Nothing),
      (expected "down" "failed" (Just commitA), Just down),
      (expected "ok" "fetched" Nothing, Nothing)
    ]
    (map facts (fileEvents first))
  assertEq "totals" (Just (Number 2), Just (Number 0)) =<< totals first
  second <- run (Just "tok") $ \files -> fetch files "v1.0" "ok" >> fetch files "v1.0" "ok"
  assertEq "no event for a stored file" [] (map facts (fileEvents second))
  assertEq "it counts once" (Just (Number 0), Just (Number 1)) =<< totals second
  third <- run Nothing $ \files -> fetch files "v1.0" "absent"
  assertEq "the other host" [Just "raw.githubusercontent.com"] (map (textField "host") (fileEvents third))
  assertEq "a missing file is not counted" (Just (Number 0), Just (Number 0)) =<< totals third

-- | Many readers at once. Each file is requested, recorded and counted once.
testTwoReaders :: IO ()
testTwoReaders = withStoreDir $ \dir -> do
  (client, urls) <- withFiles [("o/r/" <> commitA <> "/" <> T.pack (show n), ok "body") | n <- [1 .. 20 :: Int]]
  (results, evs) <- withRecorded $ \m -> do
    files <- newRun client m (Just "tok") dir
    noteListedTags files src [tagged "1.0" commitA]
    mapConcurrently (fetch files "v1.0" . show) (concat (replicate 4 [1 .. 20 :: Int]))
  assertEq "results" (replicate 80 (FileBody "body")) results
  assertEq "one request for each file" 20 . length =<< urls
  assertEq "one event for each file" (sort [Just (T.pack (show n)) | n <- [1 .. 20 :: Int]]) (sort (map (textField "path") (fileEvents evs)))
  (fetched, reused) <- totals evs
  assertEq "counted once" (Just (Number 20), Just (Number 0)) (fetched, reused)

testSecondReaderWaits :: IO ()
testSecondReaderWaits = do
  ((results, urls), evs) <- withRecorded $ \m -> withHeldRequest m $ \held -> do
    hrRelease held
    results <- mapM wait [hrFirst held, hrSecond held]
    (results,) <$> hrUrls held
  assertEq "the same result" [FileBody "body", FileBody "body"] results
  assertEq "one request" [apiUrl "go.mod" commitA] urls
  assertEq "one event" [Just "go.mod"] (map (textField "path") (fileEvents evs))
  assertEq "counted once" (Just (Number 1), Just (Number 0)) =<< totals evs

-- | A file is read while the request for another one is still held.
testSlowFile :: IO ()
testSlowFile = withStoreDir $ \dir -> do
  arrived <- newEmptyMVar
  release <- newEmptyMVar
  (client, _) <-
    withFiles
      [ ("o/r/" <> commitA <> "/go.mod", putMVar arrived () >> takeMVar release >> ok "slow"),
        ("o/r/" <> commitA <> "/package.json", ok "body")
      ]
  files <- newRun client noopMetrics (Just "tok") dir
  noteListedTags files src [tagged "1.0" commitA]
  withAsync (fetch files "v1.0" "go.mod") $ \slow -> do
    takeMVar arrived
    assertEq "the other file" (Just (FileBody "body")) =<< timeout 5000000 (fetch files "v1.0" "package.json")
    assertTrue "the first request is still held" . isNothing =<< poll slow
    putMVar release ()
    assertEq "the slow file" (FileBody "slow") =<< wait slow

-- | Whoever waited for a cancelled reader reads the file itself.
testAskingReaderCancelled :: IO ()
testAskingReaderCancelled = withHeldRequest noopMetrics $ \held -> do
  cancel (hrFirst held)
  assertEq "the other reader goes on" (Just (FileBody "body")) =<< timeout 5000000 (wait (hrSecond held))
  asked <- hrUrls held
  assertEq "a later reader" (Just (FileBody "body")) =<< timeout 5000000 (hrRead held)
  assertEq "sends no request" asked =<< hrUrls held

-- | Two readers of one file, while the request of the first one is held.
data HeldRequest = HeldRequest
  { hrFirst :: Async UpstreamFile,
    hrSecond :: Async UpstreamFile,
    -- | Read the same file once more.
    hrRead :: IO UpstreamFile,
    -- | Answer the held request.
    hrRelease :: IO (),
    hrUrls :: IO [T.Text]
  }

-- | The action starts when the second reader waits for the first one or has
-- sent its own request, which is answered at once.
withHeldRequest :: Metrics -> (HeldRequest -> IO a) -> IO a
withHeldRequest m act = withStoreDir $ \dir -> do
  requests <- newIORef (0 :: Int)
  arrived <- newEmptyMVar
  release <- newEmptyMVar
  let answer = do
        earlier <- atomicModifyIORef' requests (\n -> (n + 1, n))
        when (earlier == 0) $ putMVar arrived () >> takeMVar release
        ok "body"
  (client, urls) <- withFiles [("o/r/" <> commitA <> "/go.mod", answer)]
  files <- newRun client m (Just "tok") dir
  noteListedTags files src [tagged "1.0" commitA]
  let reader = fetch files "v1.0" "go.mod"
      settled second = do
        status <- threadStatus (asyncThreadId second)
        sent <- readIORef requests
        unless (status == ThreadBlocked BlockedOnMVar || sent > 1) $ threadDelay 100 >> settled second
  withAsync reader $ \first -> do
    takeMVar arrived
    withAsync reader $ \second -> do
      settled second
      act (HeldRequest first second reader (putMVar release ()) urls)
