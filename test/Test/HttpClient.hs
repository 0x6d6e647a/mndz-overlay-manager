{-# LANGUAGE OverloadedStrings #-}

-- | The run's HTTP client: which requests are sent again and when, how
-- failures are worded, and the warning for a host that kept failing.
module Test.HttpClient
  ( tests,
  )
where

import CLI.Results (reportList, reportOutcomes, reportOutdated)
import Colog (LogAction (..), LoggerT, Message, Msg (..), Severity (..), usingLoggerT)
import Control.Concurrent.Async (AsyncCancelled (..), cancel, waitCatch, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (SomeException, fromException, throwIO, toException)
import Control.Monad (forM_, forever, join)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, isNothing, listToMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Network.HTTP.Client
  ( HttpException (..),
    HttpExceptionContent (..),
    ManagerSettings (..),
    Request (method, requestHeaders, responseTimeout),
    Response (responseBody),
    defaultManagerSettings,
    parseRequest_,
    responseTimeoutMicro,
  )
import Network.HTTP.Client.Internal (makeConnection)
import Overlay.Discovery (UnreadablePackage (..))
import Overlay.Types (Ebuild (..))
import Overlay.Version (parseEbuildVersion)
import System.Timeout (timeout)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.HttpFake (fakeResponse, fakeResponseHeaders)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.GitHub (githubGetJson, githubLatchAbortedMessage, latchedHttp, newGitHubLatch, peekGitHubLatch)
import Update.Http
import Update.Types

tests :: TestTree
tests =
  testGroup
    "HttpClient"
    [ testCase "Cancelling Ends A Request" testCancelRequest,
      testCase "Cancelling Ends A Wait" testCancelWait,
      testCase "Ordinary Exception Becomes Text" testOrdinaryException,
      testCase "Retry Waits" testRetryWaits,
      testCase "Short Outage Is Bridged" testShortOutage,
      testCase "Attempts Run Out" testAttemptsRunOut,
      testCase "Silent Host Gets Two Attempts" testSilentHost,
      testCase "Transient Exceptions Are Repeated" testTransientExceptions,
      testCase "Final Answers And Failures" testFinal,
      testCase "Writes Are Sent Once" testWritesOnce,
      testCase "Head Is Repeated" testHead,
      testCase "Broken Body Is Requested Again" testBrokenBody,
      testCase "Write Never Reuses A Connection" testWriteConnection,
      testCase "Rate Limit Trips The Latch At Once" testLatch,
      testCase "Error Text" testErrorText,
      testCase "Error Text Has No Secrets" testErrorSecrets,
      testCase "Failing Host Warnings" testHostWarnings,
      testCase "Recovered Host Has No Warning" testRecoveredHost,
      testCase "Outdated Result Ignores Host Warnings" testOutdatedReport,
      testCase "Update Result Ignores Host Warnings" testOutcomeReport,
      testCase "which results fail outdated" testOutdatedExit,
      testCase "list prints every atom and names what it cannot read" testListReport
    ]

type Reply = IO (Response LBS.ByteString)

-- | What a scripted client did.
data Seen = Seen {seenRequests :: IORef Int, seenWaits :: IORef [Double]}

-- | A client that answers with these replies in order and then keeps giving
-- the last one. Its clock moves by @perAttempt@ seconds for each attempt and
-- by each wait.
scripted :: Double -> [Reply] -> IO (HttpClient, Seen)
scripted perAttempt replies = do
  clock <- newIORef 0
  left <- newIORef replies
  requests <- newIORef 0
  waits <- newIORef []
  failures <- newIORef Map.empty
  let advance s = atomicModifyIORef' clock (\t -> (t + s, ()))
      next = \case
        [final] -> ([final], final)
        reply : rest -> (rest, reply)
        [] -> error "scripted: no reply"
      client =
        HttpClient
          { hcSend = \_ -> do
              modifyIORef' requests (+ 1)
              advance perAttempt
              join (atomicModifyIORef' left next),
            hcWait = \s -> modifyIORef' waits (<> [s]) >> advance s,
            hcNow = readIORef clock,
            hcFailures = failures
          }
  pure (client, Seen requests waits)

status :: Int -> Reply
status code = pure (fakeResponse code "body")

fails :: HttpExceptionContent -> Reply
fails = throwIO . HttpExceptionRequest fileRequest

fileUrl :: Text
fileUrl = "https://raw.githubusercontent.com/o/r/v1/Cargo.toml"

fileRequest :: Request
fileRequest = parseRequest_ (T.unpack fileUrl)

upload :: Request
upload =
  (parseRequest_ "https://uploads.github.com/repos/o/r/releases/7/assets?name=a.tar.xz")
    { method = "POST",
      requestHeaders = [("Authorization", "Bearer github_pat_SECRET")]
    }

ioError' :: Text -> SomeException
ioError' = toException . userError . T.unpack

testCancelRequest :: IO ()
testCancelRequest = do
  started <- newEmptyMVar
  (client0, _) <- scripted 0 [status 200]
  sends <- newIORef (0 :: Int)
  let client = client0 {hcSend = \_ -> modifyIORef' sends (+ 1) >> putMVar started () >> forever (timeout 1_000_000 (pure ()))}
  result <- withAsync (httpLbsEither client fileRequest) $ \running -> do
    takeMVar started
    cancel running
    waitCatch running
  case result of
    Left e -> assertEq "cancelled" (Just AsyncCancelled) (fromException e)
    Right _ -> assertTrue "the request must not return" False
  assertEq "one attempt" 1 =<< readIORef sends
  assertEq "not a failure of the host" Map.empty =<< readIORef (hcFailures client)

testCancelWait :: IO ()
testCancelWait = do
  waiting <- newEmptyMVar
  blocked <- newEmptyMVar
  (client0, seen) <- scripted 0 [status 503]
  let client = client0 {hcWait = \_ -> putMVar waiting () >> takeMVar blocked}
  result <- withAsync (httpLbsEither client fileRequest) $ \running -> do
    takeMVar waiting
    cancel running
    waitCatch running
  assertTrue "ended by the cancellation" (either (isJust . fromException @AsyncCancelled) (const False) result)
  assertEq "no further attempt" 1 =<< readIORef (seenRequests seen)
  -- The production wait is interruptible too.
  real <- newHttpClientWith defaultManagerSettings
  assertEq "a wait ends early" Nothing =<< timeout 10_000 (hcWait real 8)

testOrdinaryException :: IO ()
testOrdinaryException = do
  assertEq "value" (Right 42) . either (Left . show) Right =<< tryHttp (pure (42 :: Int))
  (client, _) <- scripted 100 [throwIO (userError "boom")]
  err <- assertLeft "exception" =<< httpLbsEither client fileRequest
  assertEq "one line with the cause" ("connection failed to " <> fileUrl <> ": user error (boom)") err

testRetryWaits :: IO ()
testRetryWaits = do
  assertEq
    "fast failures"
    [Just 0.5, Just 1, Just 2, Just 4, Just 8, Nothing]
    [nextRetryWait n 0 | n <- [1 .. 6]]
  -- Attempts of 30 seconds each.
  assertEq "second attempt" (Just 0.5) (nextRetryWait 1 30)
  assertEq "no third attempt" Nothing (nextRetryWait 2 60.5)
  assertEq "a long first attempt is the only one" Nothing (nextRetryWait 1 61)
  assertEq "the last start that is allowed" (Just 0.5) (nextRetryWait 1 59.5)
  assertEq "a wait must not cross the limit" Nothing (nextRetryWait 5 53)

testShortOutage :: IO ()
testShortOutage = do
  (client, seen) <- scripted 0.1 [status 503, status 503, status 200]
  resp <- assertRight "recovers" =<< httpLbsEither client fileRequest
  assertEq "the file" "body" (responseBody resp)
  assertEq "attempts" 3 =<< readIORef (seenRequests seen)
  assertEq "waits" [0.5, 1] =<< readIORef (seenWaits seen)

testAttemptsRunOut :: IO ()
testAttemptsRunOut = do
  (client, seen) <- scripted 0.1 [status 503]
  err <- assertLeft "fails" =<< httpLbsEither client fileRequest
  assertEq "message" ("HTTP 503 from " <> fileUrl <> " after 6 attempts") err
  assertEq "attempts" 6 =<< readIORef (seenRequests seen)
  assertEq "waits" [0.5, 1, 2, 4, 8] =<< readIORef (seenWaits seen)

testSilentHost :: IO ()
testSilentHost = do
  (client, seen) <- scripted 30 [fails ResponseTimeout]
  err <- assertLeft "fails" =<< httpLbsEither client fileRequest
  assertEq "message" ("no reply within 30 s from " <> fileUrl <> " after 2 attempts") err
  assertEq "attempts" 2 =<< readIORef (seenRequests seen)

testTransientExceptions :: IO ()
testTransientExceptions =
  forM_
    [ ("response timeout", fails ResponseTimeout),
      ("connection timeout", fails ConnectionTimeout),
      ("connection failure", fails (ConnectionFailure (ioError' "refused"))),
      ("wrapped socket or TLS error", fails (InternalException (ioError' "reset"))),
      ("no response", fails NoResponseDataReceived),
      ("incomplete headers", fails IncompleteHeaders),
      ("short body", fails (ResponseBodyTooShort 10 3)),
      ("bad chunk", fails InvalidChunkHeaders),
      ("closed connection", fails ConnectionClosed),
      ("socket error while reading the body", throwIO (userError "reset"))
    ]
    $ \(name, reply) -> do
      (client, seen) <- scripted 0 [reply, status 200]
      _ <- assertRight name =<< httpLbsEither client fileRequest
      assertEq name 2 =<< readIORef (seenRequests seen)

testFinal :: IO ()
testFinal = do
  forM_ [401, 403, 404, 429] $ \code -> do
    (client, seen) <- scripted 0 [status code, status 200]
    _ <- assertRight "an answer" =<< httpLbsEither client fileRequest
    assertEq ("HTTP " <> show code) 1 =<< readIORef (seenRequests seen)
  forM_
    [ ("invalid URL", throwIO (InvalidUrlException "http:x?key=1" "bad host"), "invalid URL http:x: bad host"),
      ("redirects", fails (TooManyRedirects []), "too many redirects from " <> fileUrl)
    ]
    $ \(name, reply, expected) -> do
      (client, seen) <- scripted 0 [reply, status 200]
      err <- assertLeft name =<< httpLbsEither client fileRequest
      assertEq name expected err
      assertEq name 1 =<< readIORef (seenRequests seen)
      assertEq "not counted for the host" Map.empty =<< readIORef (hcFailures client)

testWritesOnce :: IO ()
testWritesOnce =
  forM_ [(verb, reply) | verb <- ["POST", "DELETE"], reply <- [status 502, fails ResponseTimeout]] $ \(verb, reply) -> do
    (client, seen) <- scripted 0 [reply, status 200]
    err <- assertLeft "fails" =<< httpLbsEither client upload {method = verb}
    assertTrue "no attempts to count" (not ("attempts" `T.isInfixOf` err))
    assertEq "one request" 1 =<< readIORef (seenRequests seen)
    assertEq "no warning for writes" Map.empty =<< readIORef (hcFailures client)

testHead :: IO ()
testHead = do
  (client, seen) <- scripted 0 [status 500, status 200]
  _ <- assertRight "recovers" =<< httpLbsEither client fileRequest {method = "HEAD"}
  assertEq "attempts" 2 =<< readIORef (seenRequests seen)

-- | Settings whose connections each serve one of these byte strings and then
-- close. Counts the connections made.
connections :: [BS.ByteString] -> IO (ManagerSettings, IORef Int)
connections served = do
  opened <- newIORef 0
  left <- newIORef served
  pure
    ( defaultManagerSettings
        { managerRawConnection = pure $ \_ _ _ -> do
            modifyIORef' opened (+ 1)
            bytes <- atomicModifyIORef' left (\case b : bs -> (bs, b); [] -> ([], ""))
            chunks <- newIORef [bytes]
            makeConnection
              (atomicModifyIORef' chunks (\case c : cs -> (cs, c); [] -> ([], "")))
              (\_ -> pure ())
              (pure ())
        },
      opened
    )

testBrokenBody :: IO ()
testBrokenBody = do
  (settings, opened) <-
    connections
      [ "HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\nhello",
        "HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\nhello world"
      ]
  client <- newHttpClientWith settings
  resp <- assertRight "recovers" =<< httpLbsEither client {hcWait = \_ -> pure ()} (parseRequest_ "http://example.invalid/file")
  assertEq "the whole file" "hello world" (responseBody resp)
  assertEq "requested twice" 2 =<< readIORef opened

testWriteConnection :: IO ()
testWriteConnection = do
  let ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
      opens verb = do
        (settings, opened) <- connections [ok <> ok, ok]
        client <- newHttpClientWith settings
        let req = (parseRequest_ "http://example.invalid/releases") {method = verb}
        _ <- assertRight "first" =<< httpLbsEither client req
        _ <- assertRight "second" =<< httpLbsEither client req
        readIORef opened
  assertEq "reads reuse a connection" 1 =<< opens "GET"
  assertEq "writes do not" 2 =<< opens "POST"

testLatch :: IO ()
testLatch = do
  let api = "https://api.github.com/repos/o/r/tags?per_page=100"
      limited = pure (fakeResponseHeaders 403 [("x-ratelimit-remaining", "0")] "{\"message\":\"API rate limit exceeded\"}")
  latch <- newGitHubLatch
  (client, seen) <- scripted 0 [limited]
  _ <- assertLeft "limited" =<< githubGetJson latch (latchedHttp latch (httpLbsEither client)) Nothing api
  assertTrue "tripped" . isJust =<< peekGitHubLatch latch
  assertEq "one request" 1 =<< readIORef (seenRequests seen)
  -- A server error is retried and leaves the latch alone.
  untripped <- newGitHubLatch
  (failing, failingSeen) <- scripted 0 [pure (fakeResponseHeaders 502 [("x-ratelimit-remaining", "0")] "{\"message\":\"Server Error\"}")]
  err <- assertLeft "server error" =<< githubGetJson untripped (latchedHttp untripped (httpLbsEither failing)) Nothing api
  assertEq
    "GitHub's message and quota fields, no query"
    "HTTP 502 from https://api.github.com/repos/o/r/tags after 6 attempts: Server Error (remaining=0, reset=?)"
    err
  assertTrue "not tripped" . isNothing =<< peekGitHubLatch untripped
  assertEq "six requests" 6 =<< readIORef (seenRequests failingSeen)

testErrorText :: IO ()
testErrorText = do
  let after req reply = do
        (client, _) <- scripted 0 [reply]
        assertLeft "fails" =<< httpLbsEither client req
      signed = parseRequest_ "https://example.org:8443/a/b?token=SECRET"
  assertEq "connection failure" ("could not connect to " <> fileUrl <> " after 6 attempts: user error (no route to host)")
    =<< after fileRequest (fails (ConnectionFailure (ioError' "no route\n  to host")))
  assertEq "no query" "HTTP 500 from https://example.org:8443/a/b after 6 attempts" =<< after signed (status 500)
  assertEq "upload without a reply" "no reply within 300 s from https://uploads.github.com/repos/o/r/releases/7/assets"
    =<< after upload {responseTimeout = responseTimeoutMicro 300_000_000} (fails ResponseTimeout)
  assertEq "upload with a server error" "HTTP 502 from https://uploads.github.com/repos/o/r/releases/7/assets: Bad Gateway"
    =<< after upload (pure (fakeResponse 502 "{\"message\":\"Bad\\nGateway\"}"))
  assertEq
    "validation errors"
    "HTTP 422 from https://uploads.github.com/repos/o/r/releases/7/assets: Validation Failed (tag_name already_exists)"
    (httpErrorText upload (fakeResponse 422 "{\"message\":\"Validation Failed\",\"errors\":[{\"resource\":\"Release\",\"code\":\"already_exists\",\"field\":\"tag_name\"}]}"))

testErrorSecrets :: IO ()
testErrorSecrets =
  forM_ [status 500, fails ResponseTimeout, fails (InvalidRequestHeader "Authorization: Bearer github_pat_SECRET"), throwIO (HttpExceptionRequest upload NoResponseDataReceived)] $ \reply -> do
    (client, _) <- scripted 0 [reply]
    err <- assertLeft "fails" =<< httpLbsEither client upload
    assertTrue "no token" (not ("SECRET" `T.isInfixOf` err))
    assertTrue "no header" (not ("Authorization" `T.isInfixOf` err))
    assertTrue "no query" (not ("?" `T.isInfixOf` err))
    assertEq "one line" 1 (length (T.lines err))

testHostWarnings :: IO ()
testHostWarnings = do
  let raw name = "https://raw.githubusercontent.com/o/" <> name <> "/v1/Cargo.toml"
      npm = "https://registry.npmjs.org/left-pad"
      failedAt url = "HTTP 503 from " <> url <> " after 6 attempts"
      rawHost = HostFailures 41 "HTTP 503" (Set.fromList [raw "a", raw "b"])
      npmHost = HostFailures 2 "no reply within 30 s" (Set.singleton npm)
      advice = " failed because of it. This is a problem at that host or the connection to it; try again later."
  assertEq "no failures" [] (failingHostWarnings Map.empty [(PackageKey "x/y", "smoke gate failed")])
  assertEq
    "several packages, and an unrelated one"
    ["raw.githubusercontent.com failed 41 times (last: HTTP 503); 2 packages" <> advice]
    ( failingHostWarnings
        (Map.singleton "raw.githubusercontent.com" rawHost)
        [(PackageKey "c/a", failedAt (raw "a")), (PackageKey "c/a", failedAt (raw "a")), (PackageKey "c/b", failedAt (raw "b")), (PackageKey "c/z", "smoke gate failed")]
    )
  assertEq
    "two hosts"
    [ "raw.githubusercontent.com failed 41 times (last: HTTP 503); no package" <> advice,
      "registry.npmjs.org failed 2 times (last: no reply within 30 s); 1 package" <> advice
    ]
    ( failingHostWarnings
        (Map.fromList [("raw.githubusercontent.com", rawHost), ("registry.npmjs.org", npmHost)])
        [(PackageKey "dev-util/openspec", "npm: " <> failedAt npm)]
    )

testRecoveredHost :: IO ()
testRecoveredHost = do
  (client, _) <- scripted 0 [status 503, status 503, status 200]
  _ <- assertRight "recovers" =<< httpLbsEither client fileRequest
  assertEq "no line" [] =<< hostWarnings client [(PackageKey "c/a", "HTTP 503 from " <> fileUrl)]
  assertEq
    "counted all the same"
    (Map.singleton "raw.githubusercontent.com" (HostFailures 2 "HTTP 503" Set.empty))
    =<< readIORef (hcFailures client)

-- | The printed lines, the log and the reason for a failed run.
type Reported = ([Text], [(Severity, Text)], Maybe Text)

reported :: ((Text -> IO ()) -> LoggerT Message IO (Maybe Text)) -> IO Reported
reported run = do
  printed <- newIORef []
  logged <- newIORef []
  let logger = LogAction (\m -> modifyIORef' logged (<> [(msgSeverity m, msgText m)]))
  reason <- usingLoggerT logger (run (\line -> modifyIORef' printed (<> [line])))
  (,,reason) <$> readIORef printed <*> readIORef logged

-- | A host warning is the last log line but for the run's own error, and
-- changes nothing else.
assertOnlyWarns :: ([(PackageKey, Text)] -> IO [Text] -> IO Reported) -> [(PackageKey, Text)] -> IO ()
assertOnlyWarns run expectedFailed = do
  asked <- newIORef []
  (printed, logged, reason) <- run expectedFailed (pure [])
  (printedW, loggedW, reasonW) <- run expectedFailed (modifyIORef' asked (<> [()]) >> pure ["a.example failed", "b.example failed"])
  assertEq "standard output" printed printedW
  assertEq "exit reason" reason reasonW
  let warnings = [(Warning, "a.example failed"), (Warning, "b.example failed")]
      -- The packages of the reason have their own log lines.
      isRunError t = any (\r -> Just t == listToMaybe (T.lines r)) reason
      (results, runError) = splitAt (length logged - length [() | (Error, t) <- logged, isRunError t]) logged
  assertEq "log" (results <> warnings <> runError) loggedW
  assertEq "asked once" 1 . length =<< readIORef asked

testOutdatedReport :: IO ()
testOutdatedReport = do
  let ver = parseEbuildVersion
      key = PackageKey
      reports =
        [ UpdateReport (key "c/new") (Outdated [OutdatedLine (ver "1.0") (ver "2.0") Nothing False]) [] Nothing [],
          UpdateReport (key "c/down") (FetchError ("HTTP 503 from " <> fileUrl)) [] Nothing []
        ]
      run latch expectedFailed warnings = reported $ \putLine ->
        reportOutdated putLine (\failed -> assertEq "failed packages" expectedFailed failed >> warnings) latch reports
      failures = [(key "c/down", "HTTP 503 from " <> fileUrl)]
  latch <- newGitHubLatch
  assertOnlyWarns (run latch) failures
  (printed, _, reason) <- run latch failures (pure ["a.example failed"])
  assertEq "one update line" ["c/new 1.0 -> 2.0"] printed
  assertEq "a failed package fails the run" (Just "1 package failed: c/down") reason
  -- The run's own error comes last.
  tripped <- newGitHubLatch
  (client, _) <- scripted 0 [pure (fakeResponse 401 "{}")]
  _ <- latchedHttp tripped (httpLbsEither client) (parseRequest_ "https://api.github.com/user")
  assertOnlyWarns (run tripped) failures
  (_, logged, abort) <- run tripped failures (pure ["a.example failed"])
  (severity, refusal) <- pure (last logged)
  assertEq "the refusal is an error" Error severity
  assertEq "the refusal comes first" (Just (refusal <> "\n1 package failed: c/down")) abort

-- | Which results fail @outdated@, how they are logged and what is printed.
testOutdatedExit :: IO ()
testOutdatedExit = do
  let ver = parseEbuildVersion
      key = PackageKey
      new = UpdateReport (key "c/new") (Outdated [OutdatedLine (ver "1.0") (ver "2.0") Nothing False]) [] Nothing []
      check what reports expected = do
        latch <- newGitHubLatch
        got <- reported (\putLine -> reportOutdated putLine (\_ -> pure []) latch reports)
        assertEq what expected got
  check "no failure" [new, UpdateReport (key "c/ok") (Ok (ver "1.0")) [] Nothing []] (["c/new 1.0 -> 2.0"], [], Nothing)
  check
    "one failed download"
    [new, UpdateReport (key "c/down") (FetchError "HTTP 503") [] Nothing []]
    (["c/new 1.0 -> 2.0"], [(Error, "c/down: HTTP 503")], Just "1 package failed: c/down")
  check
    "a partial failure"
    [new {reportPartialFailure = Just "cannot tell which old versions are needed"}]
    (["c/new 1.0 -> 2.0"], [(Error, "c/new: cannot tell which old versions are needed")], Just "1 package failed: c/new")
  check
    "warnings only"
    [ UpdateReport (key "c/ahead") (Ahead (ver "2.0") (ver "1.0")) [] Nothing [],
      UpdateReport (key "c/none") Unconfigured [] Nothing [],
      UpdateReport (key "c/channel") (Ok (ver "2.0")) ["latest channel is ahead of upstream (2.0 > 1.0)"] Nothing []
    ]
    ( [],
      [ (Warning, "c/ahead is ahead of upstream (2.0 > 1.0)"),
        (Warning, "c/none: no update source configured"),
        (Warning, "c/channel: latest channel is ahead of upstream (2.0 > 1.0)")
      ],
      Nothing
    )
  check "a refuse line only" [UpdateReport (key "c/tui") (Outdated [OutdatedNote "update dev-lang/bun-bin too"]) [] Nothing []] (["c/tui: update dev-lang/bun-bin too"], [], Nothing)
  check
    "two failed packages"
    [UpdateReport (key "c/a") (FetchError "down") [] Nothing [], UpdateReport (key "c/b") (FetchError "down") [] Nothing []]
    ([], [(Error, "c/a: down"), (Error, "c/b: down")], Just "2 packages failed: c/a, c/b")
  -- What failed only because GitHub refused the run is not counted.
  tripped <- newGitHubLatch
  (client, _) <- scripted 0 [pure (fakeResponse 401 "{}")]
  _ <- latchedHttp tripped (httpLbsEither client) (parseRequest_ "https://api.github.com/user")
  (_, _, reason) <-
    reported $ \putLine ->
      reportOutdated putLine (\_ -> pure []) tripped [UpdateReport (key "c/refused") (FetchError githubLatchAbortedMessage) [] Nothing [], UpdateReport (key "c/down") (FetchError "HTTP 503") [] Nothing []]
  assertEq "the refusal, then the other failure" (Just ["1 package failed: c/down"]) (drop 1 . T.lines <$> reason)

testListReport :: IO ()
testListReport = do
  let ebuilds = [Ebuild "c" pn "1.0" ("/ov/c/" <> T.unpack pn <> "/" <> T.unpack pn <> "-1.0.ebuild") | pn <- ["a", "b"]]
      gone pn = UnreadablePackage "c" pn ("/ov/c/" <> pn <> ": permission denied")
      list unreadable = reported (\putLine -> reportList putLine ebuilds unreadable)
  assertEq "every directory can be read" (["c/a-1.0", "c/b-1.0"], [], Nothing) =<< list []
  assertEq
    "two that cannot"
    (["c/a-1.0", "c/b-1.0"], [(Error, "c/x: /ov/c/x: permission denied"), (Error, "c/y: /ov/c/y: permission denied")], Just "2 packages failed: c/x, c/y")
    =<< list [gone "x", gone "y"]

testOutcomeReport :: IO ()
testOutcomeReport = do
  let key = PackageKey
      ver = parseEbuildVersion
      down = "HTTP 503 from " <> fileUrl
      run outcomes expectedFailed warnings = reported $ \putLine ->
        reportOutcomes putLine (\given -> assertEq "failed packages" expectedFailed given >> warnings) outcomes
      applied = ApplySuccess (key "c/new") [SuccessLine (ver "1.0") (ver "2.0") Nothing Nothing] []
      failed = ApplyHardFail (key "c/down") down False False
  assertOnlyWarns (run [applied, failed]) [(key "c/down", down)]
  (printed, _, reason) <- run [applied, failed] [(key "c/down", down)] (pure [])
  assertEq "one update line" ["c/new 1.0 -> 2.0"] printed
  assertEq "a failed package fails the run" (Just "1 package failed: c/down") reason
  assertOnlyWarns (run [applied]) []
  (_, _, success) <- run [applied] [] (pure ["a.example failed"])
  assertEq "success stays success" Nothing success
  -- A failure of the whole run names no package.
  (_, logged, whole) <- run [ApplyHardFail (key "") "no disk space" False False] [(key "", "no disk space")] (pure ["a.example failed"])
  assertEq "whole run" (Just "no disk space") whole
  assertEq "whole run log" [(Error, "no disk space"), (Warning, "a.example failed")] logged
