{-# LANGUAGE OverloadedStrings #-}

-- | Publishing a release while GitHub loses replies, fails or refuses. The
-- requests go to an in-memory GitHub that keeps tags, releases and assets.
module Test.ReleaseRecovery
  ( tests,
    Hub (..),
    Fault (..),
    newHub,
    hubClient,
    fault,
    refusedWith,
  )
where

import Control.Exception (throwIO)
import Control.Monad (forM_, void)
import Data.Aeson (ToJSON, Value, eitherDecode, encode, object, withObject, (.:), (.=))
import Data.Aeson.Types (parseMaybe)
import Data.ByteString.Lazy qualified as LBS
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8)
import Network.HTTP.Client
  ( HttpException (..),
    HttpExceptionContent (NoResponseDataReceived),
    Request,
    RequestBody (RequestBodyLBS),
    Response,
    defaultRequest,
    host,
    method,
    path,
    queryString,
    requestBody,
    responseTimeout,
    responseTimeoutDefault,
    responseTimeoutMicro,
  )
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertLeft, assertTrue)
import Test.HttpFake (fakeClient, fakeResponse)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Assets.Hash (FileDigests (..), hashBytes)
import Update.Assets.Release
import Update.Http (HttpClient, httpLbsEither)

tests :: TestTree
tests =
  testGroup
    "ReleaseRecovery"
    [ testCase "Release With Two Assets" testSuccess,
      testCase "Only Uploads Wait Five Minutes" testUploadTimeout,
      testCase "Lost Upload Reply" testLostUploadReply,
      testGroup "Unusable Asset Is Replaced" [testCase name (testUnusableAsset change) | (name, change) <- unusable],
      testCase "Second Upload Succeeds" testSecondUpload,
      testCase "Asset Check Fails" testAssetCheckFails,
      testCase "Second Upload Fails" testSecondUploadFails,
      testCase "Refused Upload Is Not Repeated" testRefusedUpload,
      testCase "Second File Fails" testSecondFileFails,
      testCase "Unreadable File" testUnreadableFile,
      testCase "Unclear Creation" testUnclearCreation,
      testCase "Refused Creation" testRefusedCreation,
      testCase "Leftover Tag" testLeftoverTag,
      testCase "Cleanup Keeps An Older Tag" testCleanupKeepsTag,
      testCase "Release Deletion Is Unconfirmed" testReleaseDeletionFails,
      testCase "Tag Deletion Is Unconfirmed" testTagDeletionFails
    ]

------------------------------------------------------------------------
-- In-memory GitHub

data Release = Release
  { relTag :: Text,
    relName :: Text,
    -- | Assets as the API lists them, by id.
    relAssets :: Map Int Asset
  }

data Asset = Asset
  { asName :: Text,
    asState :: Text,
    asSize :: Integer,
    asDigest :: Maybe Text
  }

data Hub = Hub
  { -- | Object type and SHA of each tag.
    hubTags :: IORef (Map Text (Text, Text)),
    hubReleases :: IORef (Map Int Release),
    -- | Requests that go wrong, each once, in order.
    hubFaults :: IORef [Fault],
    hubSeen :: IORef [Request],
    hubNextId :: IORef Int
  }

-- | The first request with this method whose path ends like this gets this
-- answer, after this effect.
data Fault = Fault
  { faMethod :: Text,
    faSuffix :: Text,
    faEffect :: Hub -> Request -> IO (),
    faReply :: IO (Response LBS.ByteString)
  }

newHub :: [Fault] -> IO Hub
newHub faults = Hub <$> newIORef Map.empty <*> newIORef Map.empty <*> newIORef faults <*> newIORef [] <*> newIORef 1

hubClient :: Hub -> IO HttpClient
hubClient hub = fakeClient $ \req -> do
  modifyIORef' (hubSeen hub) (<> [req])
  hit <- atomicModifyIORef' (hubFaults hub) $ \faults ->
    case break (matches req) faults of
      (before, f : after) -> (before <> after, Just f)
      _ -> (faults, Nothing)
  case hit of
    Just f -> faEffect f hub req >> faReply f
    Nothing -> serve hub req
  where
    matches req f = faMethod f == decodeUtf8 (method req) && faSuffix f `T.isSuffixOf` decodeUtf8 (path req)

serve :: Hub -> Request -> IO (Response LBS.ByteString)
serve hub req =
  case (decodeUtf8 (method req), drop 4 (T.splitOn "/" (decodeUtf8 (path req)))) of
    ("GET", ["git", "ref", "tags", tag]) -> maybe missing (ok . tagJSON) . Map.lookup tag <$> readIORef (hubTags hub)
    ("DELETE", ["git", "refs", "tags", tag]) -> modifyIORef' (hubTags hub) (Map.delete tag) >> gone
    ("POST", ["releases"]) -> case payload of
      Just (tag, name, target) -> do
        taken <- any ((== tag) . relTag) <$> readIORef (hubReleases hub)
        if taken
          then pure (fakeResponse 422 "{\"message\":\"Validation Failed\",\"errors\":[{\"code\":\"already_exists\",\"field\":\"tag_name\"}]}")
          else do
            modifyIORef' (hubTags hub) (Map.insertWith (\_ old -> old) tag ("commit", target))
            rid <- fresh
            let release = Release tag name Map.empty
            modifyIORef' (hubReleases hub) (Map.insert rid release)
            pure (fakeResponse 201 (encode (releaseJSON (rid, release))))
      Nothing -> pure (fakeResponse 400 "{}")
    ("GET", ["releases", "tags", tag]) -> do
      releases <- readIORef (hubReleases hub)
      pure (maybe missing (ok . releaseJSON) (lookupTag tag releases))
    ("DELETE", ["releases", "assets", asset]) -> do
      modifyIORef' (hubReleases hub) (Map.map (\r -> r {relAssets = Map.delete (number asset) (relAssets r)}))
      gone
    ("DELETE", ["releases", rid]) -> modifyIORef' (hubReleases hub) (Map.delete (number rid)) >> gone
    ("GET", ["releases", rid, "assets"]) ->
      maybe missing (ok . map assetJSON . Map.toList . relAssets) . Map.lookup (number rid) <$> readIORef (hubReleases hub)
    ("POST", ["releases", rid, "assets"]) | host req == "uploads.github.com" -> do
      stored <- storeAsset hub (number rid) (uploadedAsset req)
      pure (if stored then fakeResponse 201 "{}" else fakeResponse 422 "{\"message\":\"Validation Failed\"}")
    other -> fail ("unexpected request " <> show other)
  where
    missing = fakeResponse 404 "{\"message\":\"Not Found\"}"
    ok :: (ToJSON a) => a -> Response LBS.ByteString
    ok = fakeResponse 200 . encode
    gone = pure (fakeResponse 204 "")
    number = read . T.unpack
    fresh = atomicModifyIORef' (hubNextId hub) (\n -> (n + 1, n))
    lookupTag tag releases = case [r | r@(_, release) <- Map.toList releases, relTag release == tag] of
      r : _ -> Just r
      [] -> Nothing
    payload = do
      val <- either (const Nothing) Just (eitherDecode (bodyOf req))
      parseMaybe (withObject "release" (\o -> (,,) <$> o .: "tag_name" <*> o .: "name" <*> o .: "target_commitish")) val

-- | Add an asset unless the release has one of that name.
storeAsset :: Hub -> Int -> Asset -> IO Bool
storeAsset hub rid asset = do
  new <- atomicModifyIORef' (hubNextId hub) (\n -> (n + 1, n))
  atomicModifyIORef' (hubReleases hub) $ \releases ->
    case Map.lookup rid releases of
      Just r
        | all ((/= asName asset) . asName) (relAssets r) ->
            (Map.insert rid r {relAssets = Map.insert new asset (relAssets r)} releases, True)
      _ -> (releases, False)

uploadedAsset :: Request -> Asset
uploadedAsset req =
  Asset
    { asName = T.drop (T.length "?name=") (decodeUtf8 (queryString req)),
      asState = "uploaded",
      asSize = toInteger (LBS.length body),
      asDigest = Just ("sha256:" <> digestSHA256 (hashBytes (LBS.toStrict body)))
    }
  where
    body = bodyOf req

bodyOf :: Request -> LBS.ByteString
bodyOf req = case requestBody req of
  RequestBodyLBS body -> body
  _ -> ""

tagJSON :: (Text, Text) -> Value
tagJSON (kind, sha) = object ["object" .= object ["type" .= kind, "sha" .= sha]]

releaseJSON :: (Int, Release) -> Value
releaseJSON (rid, r) =
  object
    [ "id" .= rid,
      "tag_name" .= relTag r,
      "name" .= relName r,
      "upload_url" .= ("https://uploads.github.com/repos/o/r/releases/" <> T.pack (show rid) <> "/assets{?name,label}"),
      "assets" .= map assetJSON (Map.toList (relAssets r))
    ]

assetJSON :: (Int, Asset) -> Value
assetJSON (aid, a) =
  object
    [ "id" .= aid,
      "name" .= asName a,
      "state" .= asState a,
      "size" .= asSize a,
      "digest" .= asDigest a,
      "browser_download_url" .= ("https://github.com/o/r/releases/download/" <> asName a)
    ]

------------------------------------------------------------------------
-- Helpers

lostReply :: IO (Response LBS.ByteString)
lostReply = throwIO (HttpExceptionRequest defaultRequest NoResponseDataReceived)

refusedWith :: Int -> IO (Response LBS.ByteString)
refusedWith code = pure (fakeResponse code "{\"message\":\"Down\"}")

-- | A fault that has no effect.
fault :: Text -> Text -> IO (Response LBS.ByteString) -> Fault
fault verb suffix = Fault verb suffix (\_ _ -> pure ())

-- | A fault of a request that GitHub carried out.
appliedFault :: Text -> Text -> IO (Response LBS.ByteString) -> Fault
appliedFault verb suffix = Fault verb suffix (\hub req -> void (serve hub req))

tagAt :: Hub -> Text -> Text -> IO ()
tagAt hub tag commit = modifyIORef' (hubTags hub) (Map.insert tag ("commit", commit))

meta :: ReleaseMeta
meta =
  ReleaseMeta
    { rmOwner = "o",
      rmRepo = "r",
      rmTag = "dolt-2.9.1",
      rmName = "dev-db/dolt-2.9.1",
      rmBody = "dev-db/dolt: 2.9.1",
      rmTargetCommitish = "1d00f46"
    }

-- | Publish files with these names, and give the result, the hub and the
-- requests as @METHOD last-path-parts@.
publish :: Hub -> [FilePath] -> IO (Either ReleaseFailure (), [Text])
publish hub names = withSystemTempDirectory "om-release-" $ \tmp -> do
  forM_ (filter (/= "absent") names) $ \name -> writeFile (tmp </> name) ("content of " <> name)
  client <- hubClient hub
  result <- createReleaseWithAssetsHttpLbs (httpLbsEither client) "tok" meta (map (tmp </>) names)
  (result,) . map shown <$> readIORef (hubSeen hub)
  where
    shown req = decodeUtf8 (method req) <> " " <> T.intercalate "/" (drop 4 (T.splitOn "/" (decodeUtf8 (path req))))

file :: FilePath
file = "dolt-2.9.1-vendor.tar.xz"

-- | Requests before the first upload, without and with a lookup.
opening :: [Text]
opening = ["GET git/ref/tags/dolt-2.9.1", "POST releases"]

-- | Names of the assets of each release.
assetsOf :: Hub -> IO [[Text]]
assetsOf hub = map (map asName . Map.elems . relAssets) . Map.elems <$> readIORef (hubReleases hub)

tagsOf :: Hub -> IO [Text]
tagsOf hub = Map.keys <$> readIORef (hubTags hub)

assertNothingLeft :: Hub -> IO ()
assertNothingLeft hub = do
  assertEq "no release" [] =<< assetsOf hub
  assertEq "no tag" [] =<< tagsOf hub

------------------------------------------------------------------------
-- Uploads

testSuccess :: IO ()
testSuccess = do
  hub <- newHub []
  (result, seen) <- publish hub [file, "models.json"]
  assertEq "published" (Right ()) result
  assertEq "requests" (opening <> replicate 2 "POST releases/1/assets") seen
  assertEq "assets" [[T.pack file, "models.json"]] =<< assetsOf hub
  assertEq "tag" (Map.singleton "dolt-2.9.1" ("commit", "1d00f46")) =<< readIORef (hubTags hub)

testUploadTimeout :: IO ()
testUploadTimeout = do
  hub <- newHub [fault "POST" "/assets" (refusedWith 502)]
  _ <- publish hub [file]
  requests <- readIORef (hubSeen hub)
  let (uploads, others) = (filter isUpload requests, filter (not . isUpload) requests)
      isUpload req = host req == "uploads.github.com"
  assertEq "uploads" (replicate 2 (responseTimeoutMicro 300_000_000)) (map responseTimeout uploads)
  assertEq "other requests" (replicate 3 responseTimeoutDefault) (map responseTimeout others)

testLostUploadReply :: IO ()
testLostUploadReply = do
  hub <- newHub [appliedFault "POST" "/assets" lostReply]
  (result, seen) <- publish hub [file]
  assertEq "published" (Right ()) result
  assertEq "one upload and a check" (opening <> ["POST releases/1/assets", "GET releases/1/assets"]) seen
  assertEq "asset" [[T.pack file]] =<< assetsOf hub

-- | Ways in which the listed asset is not the uploaded file.
unusable :: [(String, Asset -> Asset)]
unusable =
  [ ("wrong size", \a -> a {asSize = asSize a - 1}),
    ("wrong digest", \a -> a {asDigest = Just "sha256:00"}),
    ("missing digest", \a -> a {asDigest = Nothing}),
    ("unfinished", \a -> a {asState = "starter"})
  ]

testUnusableAsset :: (Asset -> Asset) -> IO ()
testUnusableAsset change = do
  hub <- newHub [Fault "POST" "/assets" (\hub req -> void (storeAsset hub 1 (change (uploadedAsset req)))) lostReply]
  (result, seen) <- publish hub [file]
  assertEq "published" (Right ()) result
  assertEq
    "the asset is deleted before the repeat"
    (opening <> ["POST releases/1/assets", "GET releases/1/assets", "DELETE releases/assets/2", "POST releases/1/assets"])
    seen
  states <- concatMap (map asState . Map.elems . relAssets) . Map.elems <$> readIORef (hubReleases hub)
  assertEq "one finished asset" ["uploaded"] states

testSecondUpload :: IO ()
testSecondUpload = do
  hub <- newHub [fault "POST" "/assets" (refusedWith 502)]
  (result, seen) <- publish hub [file]
  assertEq "published" (Right ()) result
  assertEq "requests" (opening <> ["POST releases/1/assets", "GET releases/1/assets", "POST releases/1/assets"]) seen

-- | An asset that cannot be checked counts as missing.
testAssetCheckFails :: IO ()
testAssetCheckFails = do
  hub <- newHub (fault "POST" "/assets" (refusedWith 502) : replicate 6 (fault "GET" "/assets" (refusedWith 500)))
  (result, seen) <- publish hub [file]
  assertEq "published" (Right ()) result
  assertEq "uploads" 2 (length (filter (== "POST releases/1/assets") seen))

testSecondUploadFails :: IO ()
testSecondUploadFails = do
  hub <- newHub [fault "POST" "/assets" (refusedWith 502), fault "POST" "/assets" lostReply]
  (result, seen) <- publish hub [file]
  let url = "https://uploads.github.com/repos/o/r/releases/1/assets"
  assertEq
    "both errors"
    ( Left
        ( ReleaseUploadFailed
            (T.pack file <> ": connection closed without a reply from " <> url <> "; the first upload failed too: HTTP 502 from " <> url <> ": Down")
            (ReleaseDeleted TagDeleted)
        )
    )
    result
  assertEq
    "no third upload"
    ( opening
        <> concat (replicate 2 ["POST releases/1/assets", "GET releases/1/assets"])
        <> ["DELETE releases/1", "DELETE git/refs/tags/dolt-2.9.1"]
    )
    seen
  assertNothingLeft hub

testRefusedUpload :: IO ()
testRefusedUpload = do
  hub <- newHub [fault "POST" "/assets" (refusedWith 422)]
  (result, seen) <- publish hub [file]
  assertEq
    "refused"
    (Left (ReleaseUploadFailed (T.pack file <> ": HTTP 422 from https://uploads.github.com/repos/o/r/releases/1/assets: Down") (ReleaseDeleted TagDeleted)))
    result
  assertEq
    "one upload"
    (opening <> ["POST releases/1/assets", "GET releases/1/assets", "DELETE releases/1", "DELETE git/refs/tags/dolt-2.9.1"])
    seen

testSecondFileFails :: IO ()
testSecondFileFails = do
  let failing = fault "POST" "/assets" (refusedWith 500)
  -- The first upload passes: its fault only counts it.
  hub <- newHub [Fault "POST" "/assets" (\hub req -> void (serve hub req)) (pure (fakeResponse 201 "{}")), failing, failing]
  (result, seen) <- publish hub [file, "models.json"]
  case result of
    Left (ReleaseUploadFailed err (ReleaseDeleted TagDeleted)) -> assertTrue "names the second file" ("models.json: " `T.isPrefixOf` err)
    other -> assertFailure ("expected a failed upload, got " <> show other)
  assertEq "three uploads" 3 (length (filter (== "POST releases/1/assets") seen))
  assertNothingLeft hub

testUnreadableFile :: IO ()
testUnreadableFile = do
  hub <- newHub []
  (result, seen) <- publish hub ["absent"]
  case result of
    Left (ReleaseUploadFailed err (ReleaseDeleted TagDeleted)) -> assertTrue "names the file" ("absent: " `T.isPrefixOf` err)
    other -> assertFailure ("expected a failed upload, got " <> show other)
  assertEq "no upload" (opening <> ["DELETE releases/1", "DELETE git/refs/tags/dolt-2.9.1"]) seen

------------------------------------------------------------------------
-- Creation

creations :: [Text] -> Int
creations = length . filter (== "POST releases")

testUnclearCreation :: IO ()
testUnclearCreation = do
  let lookups = filter (== "GET releases/tags/dolt-2.9.1")
      createFault = appliedFault "POST" "/releases"
      -- Another release takes the tag while the request fails.
      other name assets = Fault "POST" "/releases" $ \hub _ ->
        modifyIORef' (hubReleases hub) (Map.insert 9 (Release "dolt-2.9.1" name assets))
      failedWith reason seen = \case
        Left (ReleaseCreateFailed err) -> do
          assertTrue ("error: " <> T.unpack err) (reason `T.isInfixOf` err)
          assertEq "no upload, no deletion" [] (filter (\r -> "assets" `T.isInfixOf` r || "DELETE" `T.isPrefixOf` r) seen)
        result -> assertFailure ("expected a failed creation, got " <> show result)
  forM_ [refusedWith 502, lostReply] $ \reply -> do
    found <- newHub [createFault reply]
    (result, seen) <- publish found [file]
    assertEq "the release exists" (Right ()) result
    assertEq "one creation, one lookup" (1, 1) (creations seen, length (lookups seen))
    assertEq "asset" [[T.pack file]] =<< assetsOf found

    none <- newHub [fault "POST" "/releases" reply]
    (missing, seenMissing) <- publish none [file]
    failedWith "https://api.github.com/repos/o/r/releases" seenMissing missing
    assertEq "one creation" 1 (creations seenMissing)

    named <- newHub [other "someone else's" Map.empty reply]
    (wrongName, seenName) <- publish named [file]
    failedWith "not the requested empty one" seenName wrongName
    assertEq "one creation" 1 (creations seenName)

    full <- newHub [other (rmName meta) (Map.singleton 10 (Asset "x" "uploaded" 1 Nothing)) reply]
    (withAsset, seenAsset) <- publish full [file]
    failedWith "not the requested empty one" seenAsset withAsset
    assertEq "one creation" 1 (creations seenAsset)

    blind <- newHub (createFault reply : replicate 6 (fault "GET" "/releases/tags/dolt-2.9.1" (refusedWith 503)))
    (unknown, seenUnknown) <- publish blind [file]
    failedWith "looking the release up failed too: HTTP 503" seenUnknown unknown
    assertEq "one creation" 1 (creations seenUnknown)

testRefusedCreation :: IO ()
testRefusedCreation = do
  hub <- newHub []
  modifyIORef' (hubReleases hub) (Map.insert 9 (Release "dolt-2.9.1" (rmName meta) Map.empty))
  (result, seen) <- publish hub [file]
  assertEq
    "refused"
    (Left (ReleaseCreateFailed "HTTP 422 from https://api.github.com/repos/o/r/releases: Validation Failed (tag_name already_exists)"))
    result
  assertEq "no lookup" opening seen

------------------------------------------------------------------------
-- Tags

testLeftoverTag :: IO ()
testLeftoverTag = do
  right <- newHub []
  tagAt right "dolt-2.9.1" "1d00f46"
  (reused, _) <- publish right [file]
  assertEq "a tag on the checksum commit is used" (Right ()) reused

  let rejected hub = do
        (result, seen) <- publish hub [file]
        assertEq "nothing is created" ["GET git/ref/tags/dolt-2.9.1"] (take 1 seen)
        assertTrue "only the tag is read" (all (== "GET git/ref/tags/dolt-2.9.1") seen)
        assertEq "no release" [] =<< assetsOf hub
        assertLeft "rejected" result >>= \case
          ReleaseTagRejected err -> pure err
          other -> assertFailure ("expected a rejected tag, got " <> show other)
  wrong <- newHub []
  tagAt wrong "dolt-2.9.1" "93b35e4"
  assertEq
    "wrong commit"
    "o/r already has the tag dolt-2.9.1 on commit 93b35e4, not on the checksum commit 1d00f46; delete the tag from the assets repository before retrying"
    =<< rejected wrong
  assertEq "the tag is unchanged" (Map.singleton "dolt-2.9.1" ("commit", "93b35e4")) =<< readIORef (hubTags wrong)

  annotated <- newHub []
  modifyIORef' (hubTags annotated) (Map.insert "dolt-2.9.1" ("tag", "1d00f46"))
  err <- rejected annotated
  assertTrue "annotated" ("annotated tag object 1d00f46" `T.isInfixOf` err)

  unknown <- newHub (replicate 6 (fault "GET" "/git/ref/tags/dolt-2.9.1" (refusedWith 503)))
  failed <- rejected unknown
  assertTrue "failed check" ("could not check whether the tag exists: HTTP 503" `T.isInfixOf` failed)

testCleanupKeepsTag :: IO ()
testCleanupKeepsTag = do
  hub <- newHub [fault "POST" "/assets" (refusedWith 422)]
  tagAt hub "dolt-2.9.1" "1d00f46"
  (result, seen) <- publish hub [file]
  assertCleanup (ReleaseDeleted TagKept) result
  assertEq "the tag is not deleted" [] (filter ("DELETE git" `T.isPrefixOf`) seen)
  assertEq "no release" [] =<< assetsOf hub
  assertEq "tag" ["dolt-2.9.1"] =<< tagsOf hub

testReleaseDeletionFails :: IO ()
testReleaseDeletionFails = do
  hub <- newHub [fault "POST" "/assets" (refusedWith 422), fault "DELETE" "/releases/1" (refusedWith 502)]
  (result, seen) <- publish hub [file]
  assertCleanup (ReleaseCleanupUnconfirmed "HTTP 502 from https://api.github.com/repos/o/r/releases/1: Down") result
  assertEq "one deletion, of the release" ["DELETE releases/1"] (filter ("DELETE" `T.isPrefixOf`) seen)

testTagDeletionFails :: IO ()
testTagDeletionFails = do
  hub <- newHub [fault "POST" "/assets" (refusedWith 422), fault "DELETE" "/git/refs/tags/dolt-2.9.1" lostReply]
  (result, _) <- publish hub [file]
  assertCleanup (ReleaseDeleted (TagUnconfirmed "connection closed without a reply from https://api.github.com/repos/o/r/git/refs/tags/dolt-2.9.1")) result

assertCleanup :: ReleaseCleanup -> Either ReleaseFailure () -> IO ()
assertCleanup expected = \case
  Left (ReleaseUploadFailed _ cleanup) -> assertEq "cleanup" expected cleanup
  other -> assertFailure ("expected a failed upload, got " <> show other)
