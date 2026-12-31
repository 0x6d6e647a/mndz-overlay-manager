{-# LANGUAGE OverloadedStrings #-}

module Test.Assets (environmentTests, tests) where

import Config.Loader (spliceGitHubToken)
import Config.TokenEnvelope
  ( checkEnvelope,
    isMndz1Envelope,
    openEnvelope,
    wrapToken,
  )
import Config.Types (OverlayConfig (..), defaultCheckCacheTtl, defaultGentooTreeMaxAge, defaultMaterializeBaseCheckInterval, defaultSmokeCompileCacheMaxSize, defaultSmokeImageRefreshInterval, noCountSettings)
import Control.Exception (bracket_)
import Control.Monad (void)
import Data.Aeson (eitherDecodeStrict')
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BSC
import Data.ByteString.Lazy.Char8 qualified as L8
import Data.Foldable (for_)
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (partition)
import Data.Maybe (isJust)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Text.IO qualified as TIO
import Network.HTTP.Client (method, path, requestHeaders)
import Process.Priority (noPriorityRequest)
import System.Directory (doesFileExist)
import System.Environment (lookupEnv, setEnv, unsetEnv)
import System.Exit (exitFailure)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (accessModes, fileMode, getFileStatus, intersectFileModes, setFileMode)
import System.Posix.Types (FileMode)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.HttpFake (fakeResponse)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Assets.Hash (FileDigests (..), digestSHA512, hashBytes, sidecarLine, verifyFileHash)
import Update.Assets.Layout
  ( DistfileKind (..),
    SidecarPaths (..),
    commitMessage,
    cratesTarballName,
    depsTarballName,
    distfileKindForEcosystem,
    modelsDistfileName,
    packageAssetsDir,
    releaseName,
    releaseTag,
    rustyV8CommitMessage,
    rustyV8DirName,
    rustyV8ReleaseName,
    rustyV8ReleaseTag,
    rustyV8SidecarPaths,
    rustyV8SnapshotBasename,
    sidecarPaths,
    vendorTarballName,
  )
import Update.Assets.Release
  ( ReleaseAsset (..),
    ReleaseFailure (..),
    ReleaseInfo (..),
    ReleaseOps (..),
    downloadReleaseAssetHttpLbs,
    findAssetByName,
    getReleaseByTagHttpLbs,
    lookupNamedAsset,
    lookupNamedAssets,
    parseReleaseInfo,
  )
import Update.Auth
  ( SecretPrompt (..),
    decryptConfigEnvelope,
    envTokenWarnings,
    prepareGitHubToken,
    resolveGitHubToken,
    resolveGitHubTokenWith,
    resolveTokenSource,
  )
import Update.Check (requiredAssetBasenames)
import Update.GitHub (parseGitHubOrigin)
import Update.GitHubToken
  ( GitHubTokenOps (..),
    probeFineGrainedPat,
    requireFineGrainedPat,
    runGitHubTokenCommand,
  )
import Update.Types
  ( CargoSource (..),
    EcosystemSpec (..),
    PackageKey (..),
  )

tests :: TestTree
tests =
  testGroup
    "Assets"
    [ testCase "Token Resolver" testTokenResolver,
      testCase "mndz1 envelope round-trip" testEnvelopeRoundTrip,
      testCase "mndz1 envelope damage visible without the password" testEnvelopeVisibleDamage,
      testCase "mndz1 envelope damage that needs the password" testEnvelopeHiddenDamage,
      testCase "GitHub origin parse" testParseGitHubOrigin,
      testCase "github-token probe fakes" testGitHubTokenProbe,
      testCase "github-token splice" testGitHubTokenSplice,
      testCase "github-token existing key requires force" testGitHubTokenExistingKey,
      testCase "github-token first store" (testGitHubTokenStored False),
      testCase "github-token replaced with force" (testGitHubTokenStored True),
      testCase "github-token failures leave the file alone" testGitHubTokenFailures,
      testCase "decrypt envelope fake prompt" testDecryptFakePrompt,
      testCase "damaged envelope is reported before the prompt" testDamagedEnvelopeNoPrompt,
      testCase "damaged envelope that the run does not need" testDamagedEnvelopeNotNeeded,
      testCase "Hash Bytes" testHashBytes,
      testCase "Recorded File Hash" testVerifyFileHash,
      testCase "Sidecar Line" testSidecarLine,
      testCase "Deps Distfile Names" testDepsDistfileNames,
      testCase "Pin-keyed rusty-v8 layout" testRustyV8Layout,
      testCase "Codex crates required assets exclude rusty-v8" testCodexRequiredAssetsCratesOnly,
      testCase "Opencode required assets are deps-only" testOpencodeRequiredAssetsDepsOnly,
      testCase "Release Lookup" testReleaseLookup,
      testCase "Multi-asset Lookup" testMultiAssetLookup,
      testCase "Release HTTP Get By Tag" testReleaseHttpGetByTag,
      testCase "Release HTTP Download" testReleaseHttpDownload
    ]

-- | Tests that change the environment of the test process. test/Main.hs runs
-- them one at a time, before any other test.
environmentTests :: [TestTree]
environmentTests =
  [ testCase "Token Resolver IO" testTokenResolverIO,
    testCase "environment token leaves a damaged envelope alone" testDamagedEnvelopeEnvTokenIO
  ]

testTokenResolver :: IO ()
testTokenResolver = do
  assertEq
    "env wins"
    (Just "from-env")
    (resolveGitHubTokenWith (Just "from-env") (Just "gh") (Just "cfg"))
  assertEq
    "gh token second"
    (Just "from-gh")
    (resolveGitHubTokenWith Nothing (Just "from-gh") (Just "cfg"))
  assertEq
    "config envelope is not a live token"
    Nothing
    (resolveGitHubTokenWith Nothing Nothing (Just "mndz1.cfg"))
  assertEq
    "empty env skipped"
    Nothing
    (resolveGitHubTokenWith (Just "") Nothing (Just "mndz1.cfg"))
  assertEq
    "none"
    Nothing
    (resolveGitHubTokenWith Nothing Nothing Nothing)
  -- whitespace-only is treated as empty; surrounding whitespace is stripped
  assertEq
    "whitespace-only github_token skipped"
    (Just "from-gh")
    (resolveGitHubTokenWith (Just "   ") (Just "from-gh") (Just "mndz1.cfg"))
  assertEq
    "whitespace-only gh_token skipped"
    Nothing
    (resolveGitHubTokenWith Nothing (Just " \t ") (Just "mndz1.cfg"))
  assertEq
    "whitespace-only config skipped"
    Nothing
    (resolveGitHubTokenWith Nothing Nothing (Just "  \n"))
  assertEq
    "strip github_token"
    (Just "tok")
    (resolveGitHubTokenWith (Just "  tok  ") Nothing Nothing)
  assertEq
    "strip gh_token"
    (Just "gh")
    (resolveGitHubTokenWith Nothing (Just "\tgh\n") Nothing)
  assertEq
    "strip config token is not live"
    Nothing
    (resolveGitHubTokenWith Nothing Nothing (Just " mndz1.cfg "))
  assertEq
    "empty gh does not use config envelope as token"
    Nothing
    (resolveGitHubTokenWith Nothing (Just "") (Just "mndz1.cfg"))

-- | Thin IO wrapper over env lookup for GITHUB_TOKEN / GH_TOKEN.
testTokenResolverIO :: IO ()
testTokenResolverIO = do
  let cfg =
        OverlayConfig
          { overlayPath = "/tmp/ov",
            assetsPath = Nothing,
            githubToken = Just "mndz1.from-config",
            distfilesPath = Nothing,
            checkCacheTtl = defaultCheckCacheTtl,
            sshIdentity = Nothing,
            gentooTreeMaxAge = defaultGentooTreeMaxAge,
            materializeBaseCheckInterval = defaultMaterializeBaseCheckInterval,
            smokeCompileCacheMaxSize = defaultSmokeCompileCacheMaxSize,
            smokeImageRefreshInterval = defaultSmokeImageRefreshInterval,
            configPriority = noPriorityRequest,
            configCounts = noCountSettings
          }
  withAuthEnv Nothing Nothing $ do
    assertEq "config envelope not decrypted" Nothing =<< resolveGitHubToken cfg
  withAuthEnv (Just "  env-tok  ") (Just "gh") $ do
    assertEq "GITHUB_TOKEN wins and strips" (Just "env-tok") =<< resolveGitHubToken cfg
  withAuthEnv Nothing (Just "  gh-tok  ") $ do
    assertEq "GH_TOKEN second" (Just "gh-tok") =<< resolveGitHubToken cfg
  withAuthEnv (Just "   ") Nothing $ do
    assertEq "whitespace env skipped, no decrypt" Nothing =<< resolveGitHubToken cfg
  let cfgNoTok =
        OverlayConfig
          { overlayPath = "/tmp/ov",
            assetsPath = Nothing,
            githubToken = Nothing,
            distfilesPath = Nothing,
            checkCacheTtl = defaultCheckCacheTtl,
            sshIdentity = Nothing,
            gentooTreeMaxAge = defaultGentooTreeMaxAge,
            materializeBaseCheckInterval = defaultMaterializeBaseCheckInterval,
            smokeCompileCacheMaxSize = defaultSmokeCompileCacheMaxSize,
            smokeImageRefreshInterval = defaultSmokeImageRefreshInterval,
            configPriority = noPriorityRequest,
            configCounts = noCountSettings
          }
  withAuthEnv Nothing Nothing $ do
    assertEq "none" Nothing =<< resolveGitHubToken cfgNoTok

withAuthEnv :: Maybe String -> Maybe String -> IO a -> IO a
withAuthEnv mGithub mGh action =
  withEnvVar "GITHUB_TOKEN" mGithub $
    withEnvVar "GH_TOKEN" mGh action

-- | Temporarily set or clear an environment variable, restoring afterward.
-- Only for 'environmentTests'.
withEnvVar :: String -> Maybe String -> IO a -> IO a
withEnvVar key mVal action = do
  prev <- lookupEnv key
  let restore = case prev of
        Nothing -> unsetEnv key
        Just v -> setEnv key v
      install = case mVal of
        Nothing -> unsetEnv key
        Just v -> setEnv key v
  bracket_ install restore action

testVerifyFileHash :: IO ()
testVerifyFileHash =
  withSystemTempDirectory "file-hash" $ \tmp -> do
    let path = tmp </> "plain-1.0.tar.gz"
        hex = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        other = T.replicate 64 "0"
    BS.writeFile path "abc"
    results <- traverse (verifyFileHash path) [hex, "sha256:" <> hex, "SHA256:" <> T.toUpper hex]
    assertEq "with and without a prefix, in either case" (replicate 3 (Right ())) results
    assertEq "mismatch names the file and both hashes" (Left ("hash mismatch for plain-1.0.tar.gz: expected " <> other <> ", got " <> hex)) =<< verifyFileHash path ("sha256:" <> other)
    missing <- traverse (verifyFileHash path) ["", "sha256:"]
    assertEq "no hash" (replicate 2 (Left "no recorded hash for plain-1.0.tar.gz")) missing

testHashBytes :: IO ()
testHashBytes = do
  let d = hashBytes (encodeUtf8 "hello")
  -- SHA-256 of "hello"
  assertEq
    "sha256 hello"
    "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
    (digestSHA256 d)
  assertTrue "sha512 nonempty" (T.length (digestSHA512 d) == 128)
  assertTrue "blake3 nonempty" (T.length (digestBLAKE3 d) == 64)

testSidecarLine :: IO ()
testSidecarLine = do
  assertEq
    "basename only"
    "abc  crush-0.76.0-vendor.tar.xz"
    (sidecarLine "abc" "/tmp/build/crush-0.76.0-vendor.tar.xz")

testDepsDistfileNames :: IO ()
testDepsDistfileNames = do
  assertEq
    "vendor"
    "crush-0.84.0-vendor.tar.xz"
    (vendorTarballName "crush" "0.84.0")
  assertEq
    "deps"
    "openspec-1.4.2-deps.tar.xz"
    (depsTarballName "openspec" "1.4.2")
  assertEq
    "crates"
    "mise-2026.7.5-crates.tar.xz"
    (cratesTarballName "mise" "2026.7.5")
  assertEq
    "autolith deps"
    "autolith-0.18.0-deps.tar.xz"
    (depsTarballName "autolith" "0.18.0")
  assertEq
    "sbcl kind is deps"
    DepsDist
    (distfileKindForEcosystem Sbcl)
  assertEq
    "models"
    "opencode-1.18.4-models.json"
    (modelsDistfileName "opencode" "1.18.4")

testRustyV8Layout :: IO ()
testRustyV8Layout = do
  let sp = rustyV8SidecarPaths "/assets" "rusty-v8-150.5.0-with-submodules.tar.xz"
      hk = sidecarPaths "/assets" "dev-util" "hk" "hk-1.2.0-crates.tar.xz"
  assertEq "dir" "rusty-v8" rustyV8DirName
  assertEq
    "basename"
    "rusty-v8-150.5.0-with-submodules.tar.xz"
    (rustyV8SnapshotBasename "150.5.0")
  assertEq "tag" "rusty-v8-150.5.0" (rustyV8ReleaseTag "150.5.0")
  assertEq "name equals tag" "rusty-v8-150.5.0" (rustyV8ReleaseName "150.5.0")
  assertEq "commit" "rusty-v8: 150.5.0" (rustyV8CommitMessage "150.5.0")
  assertEq
    "sha256 sidecar"
    "/assets/rusty-v8/rusty-v8-150.5.0-with-submodules.tar.xz.sha256"
    (spSha256 sp)
  assertEq
    "sha512 sidecar"
    "/assets/rusty-v8/rusty-v8-150.5.0-with-submodules.tar.xz.sha512"
    (spSha512 sp)
  assertEq
    "b3 sidecar"
    "/assets/rusty-v8/rusty-v8-150.5.0-with-submodules.tar.xz.b3"
    (spB3 sp)
  assertEq
    "overlay package dir"
    "/assets/dev-util/hk"
    (packageAssetsDir "/assets" "dev-util" "hk")
  assertEq
    "hk sidecar still category/package"
    "/assets/dev-util/hk/hk-1.2.0-crates.tar.xz.sha256"
    (spSha256 hk)
  assertEq "overlay tag" "hk-1.2.0" (releaseTag "hk" "1.2.0")
  assertEq "overlay name" "dev-util/hk-1.2.0" (releaseName "dev-util" "hk" "1.2.0")
  assertEq "overlay commit" "dev-util/hk: 1.2.0" (commitMessage "dev-util" "hk" "1.2.0")

testCodexRequiredAssetsCratesOnly :: IO ()
testCodexRequiredAssetsCratesOnly = do
  let cargo = Cargo (Just "codex-rs") (Just "codex-rs/cli") CargoGitTag
      names =
        requiredAssetBasenames
          (PackageKey "dev-util/codex")
          cargo
          "codex"
          "0.153.4"
  assertEq "crates only" ["codex-0.153.4-crates.tar.xz"] names
  assertTrue
    "no rusty-v8 on crates tag"
    (not (any (("rusty-v8" `T.isInfixOf`) . T.pack) names))

testOpencodeRequiredAssetsDepsOnly :: IO ()
testOpencodeRequiredAssetsDepsOnly = do
  let names =
        requiredAssetBasenames
          (PackageKey "dev-util/opencode")
          Bun
          "opencode"
          "2.0.3"
  assertEq "deps only" ["opencode-2.0.3-deps.tar.xz"] names
  assertTrue
    "models.json is not required"
    (not (any (("models.json" `T.isInfixOf`) . T.pack) names))

------------------------------------------------------------------------
-- Release lookup / reuse / Manifest content-fix
------------------------------------------------------------------------

testReleaseLookup :: IO ()
testReleaseLookup = do
  let jsonFound =
        encodeUtf8
          "{\"id\":42,\"tag_name\":\"beads-1.0.5\",\"assets\":[{\"name\":\"beads-1.0.5-vendor.tar.xz\",\"browser_download_url\":\"https://example/a\",\"size\":1048576},{\"name\":\"other.bin\",\"browser_download_url\":\"https://example/b\"}]}"
      jsonWrongAsset =
        encodeUtf8
          "{\"id\":1,\"tag_name\":\"crush-0.84.0\",\"assets\":[{\"name\":\"notes.txt\",\"browser_download_url\":\"https://example/n\"}]}"
  info <- case eitherDecodeStrict' jsonFound of
    Left err -> do
      hPutStrLn stderr ("decode release json: " <> err)
      exitFailure
    Right val ->
      case parseMaybe parseReleaseInfo val of
        Nothing -> do
          hPutStrLn stderr "parseReleaseInfo failed"
          exitFailure
        Just i -> pure i
  assertEq "tag" "beads-1.0.5" (riTag info)
  assertEq
    "find asset"
    (Just "https://example/a")
    (raBrowserDownloadUrl <$> findAssetByName info "beads-1.0.5-vendor.tar.xz")
  assertEq
    "asset size"
    (Just 1048576)
    (raSize =<< findAssetByName info "beads-1.0.5-vendor.tar.xz")
  assertEq
    "missing size field is Nothing"
    Nothing
    (raSize =<< findAssetByName info "other.bin")
  assertEq
    "missing asset name"
    Nothing
    (findAssetByName info "nope.tar.xz")
  info2 <- case eitherDecodeStrict' jsonWrongAsset of
    Left err -> do
      hPutStrLn stderr ("decode release json2: " <> err)
      exitFailure
    Right val ->
      case parseMaybe parseReleaseInfo val of
        Nothing -> do
          hPutStrLn stderr "parseReleaseInfo2 failed"
          exitFailure
        Just i -> pure i
  assertEq
    "wrong asset name is nothing"
    Nothing
    (findAssetByName info2 "crush-0.84.0-vendor.tar.xz")
  -- Injectable ops: found / missing tag / missing asset name
  let opsFound =
        ReleaseOps
          { roGetReleaseByTag = \_ _ tag ->
              pure $
                if tag == "beads-1.0.5"
                  then Right (Just info)
                  else Right Nothing,
            roDownloadAsset = \_ _ -> pure (Right ()),
            roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "unused create"))
          }
  found <- lookupNamedAsset opsFound "o" "r" "beads-1.0.5" "beads-1.0.5-vendor.tar.xz"
  assertEq "lookup found" (Right (Just "https://example/a")) found
  missingTag <- lookupNamedAsset opsFound "o" "r" "beads-9.9.9" "beads-1.0.5-vendor.tar.xz"
  assertEq "lookup missing tag" (Right Nothing) missingTag
  missingAsset <- lookupNamedAsset opsFound "o" "r" "beads-1.0.5" "wrong-name.tar.xz"
  assertEq "lookup missing asset" (Right Nothing) missingAsset
  -- hard error from ops
  let opsErr =
        ReleaseOps
          { roGetReleaseByTag = \_ _ _ -> pure (Left "auth failed"),
            roDownloadAsset = \_ _ -> pure (Left "unused"),
            roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "unused"))
          }
  hard <- lookupNamedAsset opsErr "o" "r" "t" "a"
  assertEq "lookup hard error" (Left "auth failed") hard

testMultiAssetLookup :: IO ()
testMultiAssetLookup = do
  let info =
        ReleaseInfo
          { riId = 1,
            riTag = "opencode-1.18.4",
            riAssets =
              [ ReleaseAsset "opencode-1.18.4-deps.tar.xz" "https://example/deps" Nothing,
                ReleaseAsset "opencode-1.18.4-models.json" "https://example/models" Nothing
              ]
          }
      partial =
        info
          { riAssets =
              [ReleaseAsset "opencode-1.18.4-deps.tar.xz" "https://example/deps" Nothing]
          }
      opsFull =
        ReleaseOps
          { roGetReleaseByTag = \_ _ _ -> pure (Right (Just info)),
            roDownloadAsset = \_ _ -> pure (Right ()),
            roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "unused"))
          }
      opsPartial =
        opsFull {roGetReleaseByTag = \_ _ _ -> pure (Right (Just partial))}
  both <-
    lookupNamedAssets
      opsFull
      "o"
      "r"
      "opencode-1.18.4"
      ["opencode-1.18.4-deps.tar.xz", "opencode-1.18.4-models.json"]
  assertEq
    "both present"
    (Right (Just ["https://example/deps", "https://example/models"]))
    both
  missingModels <-
    lookupNamedAssets
      opsPartial
      "o"
      "r"
      "opencode-1.18.4"
      ["opencode-1.18.4-deps.tar.xz", "opencode-1.18.4-models.json"]
  assertEq "partial not reusable" (Right Nothing) missingModels
  single <-
    lookupNamedAssets
      opsFull
      "o"
      "r"
      "opencode-1.18.4"
      ["opencode-1.18.4-deps.tar.xz"]
  assertEq
    "single-asset still works"
    (Right (Just ["https://example/deps"]))
    single

testReleaseHttpGetByTag :: IO ()
testReleaseHttpGetByTag = do
  let releaseJson =
        L8.pack
          "{\"id\":7,\"tag_name\":\"v1\",\"assets\":[{\"name\":\"a.tar.xz\",\"browser_download_url\":\"https://example/a\"}]}"
      http404 _ = pure (Right (fakeResponse 404 ""))
      http200 _ = pure (Right (fakeResponse 200 releaseJson))
      http500 _ = pure (Right (fakeResponse 500 "nope"))
      httpNet _ = pure (Left "network down")
      httpBad _ = pure (Right (fakeResponse 200 "{not-json"))
  assertEq
    "404 not found"
    (Right Nothing)
    =<< getReleaseByTagHttpLbs http404 "tok" "o" "r" "missing"
  found <- assertRight "200" =<< getReleaseByTagHttpLbs http200 "tok" "o" "r" "v1"
  case found of
    Just info -> do
      assertEq "id" 7 (riId info)
      assertEq "tag" "v1" (riTag info)
    Nothing -> do
      hPutStrLn stderr "expected Just release"
      exitFailure
  err500 <- assertLeft "500" =<< getReleaseByTagHttpLbs http500 "tok" "o" "r" "v1"
  assertTrue "http 500" ("HTTP 500" `T.isInfixOf` err500)
  errNet <- assertLeft "net" =<< getReleaseByTagHttpLbs httpNet "tok" "o" "r" "v1"
  assertEq "network" "network down" errNet
  errBad <- assertLeft "bad json" =<< getReleaseByTagHttpLbs httpBad "tok" "o" "r" "v1"
  assertTrue "decode err nonempty" (not (T.null errBad))

testReleaseHttpDownload :: IO ()
testReleaseHttpDownload =
  withSystemTempDirectory "rel-dl" $ \tmp -> do
    let dest = tmp </> "out" </> "asset.bin"
        httpOk _ = pure (Right (fakeResponse 200 "asset-bytes"))
        httpFail _ = pure (Right (fakeResponse 403 "denied"))
        httpNet _ = pure (Left "dl net")
    void $ assertRight "download ok" =<< downloadReleaseAssetHttpLbs httpOk "tok" "https://example/a" dest
    exists <- doesFileExist dest
    assertTrue "wrote dest" exists
    body <- BS.readFile dest
    assertEq "body" (encodeUtf8 "asset-bytes") body
    err403 <-
      assertLeft "403" =<< downloadReleaseAssetHttpLbs httpFail "tok" "https://example/a" (tmp </> "x")
    assertTrue "download http" ("HTTP 403" `T.isInfixOf` err403)
    errNet <-
      assertLeft "net" =<< downloadReleaseAssetHttpLbs httpNet "tok" "https://example/a" (tmp </> "y")
    assertEq "net err" "dl net" errNet

testEnvelopeRoundTrip :: IO ()
testEnvelopeRoundTrip = do
  assertTrue "prefix" (isMndz1Envelope "mndz1.abc")
  assertEq "plaintext not envelope" False (isMndz1Envelope "github_pat_abc")
  assertEq "ghp not envelope" False (isMndz1Envelope "ghp_abc")
  envelope <- wrappedPatToken
  assertTrue "starts with the settings" ("mndz1.AAAAAwABAAAB" `T.isPrefixOf` envelope)
  assertEq "round-trip" (Right patToken) (openStored wrapPassword envelope)
  assertEq "spaces around it" (Right patToken) (openStored wrapPassword ("  " <> envelope <> "\n"))

wrappedPatToken :: IO T.Text
wrappedPatToken = assertRight "wrap" =<< wrapToken wrapPassword patToken

-- | Check and open an envelope, as a run with a prompt does.
openStored :: T.Text -> T.Text -> Either T.Text T.Text
openStored password envelope = openEnvelope password =<< checkEnvelope envelope

damagedMessage :: T.Text -> T.Text
damagedMessage reason = "github-token in the config file is damaged (" <> reason <> "); run github-token --force to store a fine-grained PAT again"

hiddenDamageMessage :: T.Text
hiddenDamageMessage = "incorrect wrap password, or github-token in the config file is damaged; try again, or run github-token --force to store a fine-grained PAT again"

settingsReason :: T.Text
settingsReason = "its encryption settings are not the ones that this program writes"

-- | The program's own characters after @mndz1.@.
envelopeAlphabet :: String
envelopeAlphabet = ['A' .. 'Z'] <> ['a' .. 'z'] <> ['0' .. '9'] <> "-_"

-- | Replace the character at an index after @mndz1.@.
replaceAt :: Int -> Char -> T.Text -> T.Text
replaceAt index new envelope = before <> T.singleton new <> T.drop 1 after
  where
    (before, after) = T.splitAt (T.length "mndz1." + index) envelope

-- | The error holds nothing of the envelopes after @mndz1.@, no password and
-- no token.
assertShowsNoSecret :: [T.Text] -> T.Text -> IO ()
assertShowsNoSecret envelopes message =
  for_ (patToken : wrapPassword : concatMap parts envelopes) $ \secret ->
    assertTrue ("shows no secret: " <> T.unpack message) (not (secret `T.isInfixOf` message))
  where
    parts = filter ((== 8) . T.length) . map (T.take 8) . T.tails . T.drop (T.length "mndz1.")

testEnvelopeVisibleDamage :: IO ()
testEnvelopeVisibleDamage = do
  envelope <- wrappedPatToken
  let refused label reason damaged = do
        message <- either pure (const (assertFailure (label <> ": not refused"))) (checkEnvelope damaged)
        assertEq label (damagedMessage reason) message
        assertShowsNoSecret [envelope, damaged] message
      body = T.drop (T.length "mndz1.") envelope
      wrongSettings =
        [ (index, new)
        | (index, right) <- zip [0 ..] (T.unpack (T.take 12 body)),
          new <- envelopeAlphabet,
          new /= right
        ]
  assertEq "every wrong character" 756 (length wrongSettings)
  for_ wrongSettings $ \(index, new) ->
    refused ("settings: " <> show (index, new)) settingsReason (replaceAt index new envelope)
  for_ [0 .. 64] $ \bytes ->
    refused ("cut to bytes: " <> show bytes) "it is cut off" ("mndz1." <> T.take ((bytes * 4 + 2) `div` 3) body)
  -- One more than a multiple of four, and longer than the fixed parts.
  refused "impossible length" "it is cut off" ("mndz1." <> T.take 109 body)
  for_ ['+', '=', ' ', 'é'] $ \new ->
    refused ("invalid character: " <> show new) "it contains invalid characters" (replaceAt 40 new envelope)
  refused "no prefix" "it does not start with mndz1." body

testEnvelopeHiddenDamage :: IO ()
testEnvelopeHiddenDamage = do
  envelope <- wrappedPatToken
  let refused label password damaged = do
        checked <- assertRight label (checkEnvelope damaged)
        message <- assertLeft label (openEnvelope password checked)
        assertEq label hiddenDamageMessage message
        assertShowsNoSecret [envelope, damaged] message
      -- Bytes at a multiple of three start with a whole character.
      changed byte =
        let index = byte * 4 `div` 3
            old = T.index envelope (T.length "mndz1." + index)
         in replaceAt index (if old == 'A' then 'B' else 'A') envelope
  refused "wrong password" "wrap horse" envelope
  for_ [("salt", 12), ("nonce", 30), ("encrypted token", 54), ("tag", 75)] $ \(label, byte) ->
    refused label wrapPassword (changed byte)
  refused "last byte missing" wrapPassword (T.dropEnd 1 envelope)

testParseGitHubOrigin :: IO ()
testParseGitHubOrigin = do
  assertEq
    "ssh scp"
    (Right ("alice", "overlay-assets"))
    (parseGitHubOrigin "git@github.com:alice/overlay-assets.git")
  assertEq
    "ssh url"
    (Right ("alice", "overlay-assets"))
    (parseGitHubOrigin "ssh://git@github.com/alice/overlay-assets.git")
  assertEq
    "https no git"
    (Right ("alice", "overlay-assets"))
    (parseGitHubOrigin "https://github.com/alice/overlay-assets")
  assertEq
    "https git"
    (Right ("bob", "assets"))
    (parseGitHubOrigin "https://github.com/bob/assets.git")
  case parseGitHubOrigin "git@gitlab.com:alice/overlay-assets.git" of
    Left _ -> pure ()
    Right pair -> do
      hPutStrLn stderr $ "expected reject gitlab, got " <> show pair
      exitFailure
  case parseGitHubOrigin "https://example.com/alice/overlay-assets" of
    Left _ -> pure ()
    Right pair -> do
      hPutStrLn stderr $ "expected reject host, got " <> show pair
      exitFailure
  case parseGitHubOrigin "not-a-url" of
    Left _ -> pure ()
    Right pair -> do
      hPutStrLn stderr $ "expected reject unparsable, got " <> show pair
      exitFailure
  case parseGitHubOrigin "" of
    Left _ -> pure ()
    Right pair -> do
      hPutStrLn stderr $ "expected reject empty, got " <> show pair
      exitFailure

testGitHubTokenProbe :: IO ()
testGitHubTokenProbe = do
  case requireFineGrainedPat "ghp_classic" of
    Left err ->
      assertTrue "classic refused" ("github_pat_" `T.isInfixOf` err)
    Right _ -> do
      hPutStrLn stderr "expected classic PAT refusal"
      exitFailure
  tok <- assertRight "fg prefix" (requireFineGrainedPat "github_pat_ok")
  assertEq "stripped" "github_pat_ok" tok
  let owner = "alice"
      repo = "overlay-assets"
      originPath = "/repos/alice/overlay-assets" :: BSC.ByteString
      extraPath = "/repos/alice/other" :: BSC.ByteString
      getOrigin req =
        method req == "GET" && originPath `BSC.isSuffixOf` path req
      getOwned req =
        method req == "GET" && "/user/repos" `BSC.isInfixOf` path req
      postOrigin req =
        method req == "POST"
          && (originPath <> "/releases") `BSC.isSuffixOf` path req
      postExtra req =
        method req == "POST"
          && (extraPath <> "/releases") `BSC.isSuffixOf` path req
      -- Extra listing/write endpoints would 500 or 422; origin-only probe must
      -- still succeed when GET origin is 200 and empty POST origin is 422.
      originOnlyHttp extraReposCode extraReleaseCode originPost req
        | getOrigin req = pure (Right (fakeResponse 200 "{}"))
        | getOwned req =
            pure (Right (fakeResponse extraReposCode "should not list extras"))
        | postExtra req = pure (Right (fakeResponse extraReleaseCode "{}"))
        | postOrigin req =
            pure
              ( Right
                  ( fakeResponse
                      originPost
                      "{\"message\":\"Validation Failed\"}"
                  )
              )
        | otherwise = pure (Right (fakeResponse 500 "unexpected"))
  _ <-
    assertRight "origin only ignores extra listing 500 and extra 422"
      =<< probeFineGrainedPat
        (originOnlyHttp 500 422 422)
        owner
        repo
        "github_pat_ok"
  forb <-
    assertLeft "origin 403"
      =<< probeFineGrainedPat
        (originOnlyHttp 500 422 403)
        owner
        repo
        "github_pat_ok"
  assertTrue "contents write" ("403" `T.isInfixOf` forb)
  let missing req =
        if getOrigin req
          then pure (Right (fakeResponse 404 "{}"))
          else originOnlyHttp 500 422 422 req
  miss <-
    assertLeft "404"
      =<< probeFineGrainedPat missing owner repo "github_pat_ok"
  assertTrue "get failed" ("GET /repos/" `T.isInfixOf` miss)

testGitHubTokenSplice :: IO ()
testGitHubTokenSplice = do
  let original =
        T.unlines
          [ "# keep me",
            "overlay-path = \"/tmp/ov\"",
            "assets-path = \"/tmp/assets\"",
            "github-token = \"ghp_old\"",
            "distfiles-path = \"/tmp/df\""
          ]
  spliced <-
    assertRight "splice replace" (spliceGitHubToken original "mndz1.abc")
  assertTrue "keeps comment" ("# keep me" `T.isInfixOf` spliced)
  assertTrue "keeps sibling" ("distfiles-path = \"/tmp/df\"" `T.isInfixOf` spliced)
  assertTrue "envelope" ("github-token = \"mndz1.abc\"" `T.isInfixOf` spliced)
  assertEq "old gone" False ("ghp_old" `T.isInfixOf` spliced)
  let omitted =
        T.unlines
          [ "overlay-path = \"/tmp/ov\"",
            "assets-path = \"/tmp/assets\""
          ]
  appended <-
    assertRight "splice append" (spliceGitHubToken omitted "mndz1.xyz")
  assertTrue
    "appended key"
    ("github-token = \"mndz1.xyz\"" `T.isInfixOf` appended)

tokenConfig :: Maybe T.Text -> OverlayConfig
tokenConfig existing =
  OverlayConfig
    { overlayPath = "/tmp/ov",
      assetsPath = Just "/tmp/assets",
      githubToken = existing,
      distfilesPath = Nothing,
      checkCacheTtl = defaultCheckCacheTtl,
      sshIdentity = Nothing,
      gentooTreeMaxAge = defaultGentooTreeMaxAge,
      materializeBaseCheckInterval = defaultMaterializeBaseCheckInterval,
      smokeCompileCacheMaxSize = defaultSmokeCompileCacheMaxSize,
      smokeImageRefreshInterval = defaultSmokeImageRefreshInterval,
      configPriority = noPriorityRequest,
      configCounts = noCountSettings
    }

patToken, wrapPassword :: T.Text
patToken = "github_pat_11SECRET"
wrapPassword = "wrap horse battery"

-- | One run of the setter on a real config file.
data TokenRun = TokenRun
  { trResult :: Either T.Text FilePath,
    trConfigPath :: FilePath,
    trBefore :: T.Text,
    trAfter :: T.Text,
    trMode :: FileMode,
    trPrompts :: [T.Text],
    -- | Method, path and authorization of each request.
    trRequests :: [(BSC.ByteString, BSC.ByteString, Maybe BSC.ByteString)]
  }

-- | Run with the given answers to the prompts, against an assets repository
-- that accepts the token.
runTokenSetter :: Maybe T.Text -> [Either T.Text T.Text] -> (GitHubTokenOps -> GitHubTokenOps) -> IO TokenRun
runTokenSetter existing answers change =
  withSystemTempDirectory "github-token" $ \tmp -> do
    let configPath = tmp </> "config.toml"
        before =
          T.unlines $
            ["# keep me", "overlay-path = \"/tmp/ov\"", "assets-path = \"/tmp/assets\" # and me"]
              <> ["github-token = \"" <> old <> "\"" | Just old <- [existing]]
              <> ["distfiles-path = \"/tmp/df\""]
    TIO.writeFile configPath before
    setFileMode configPath 0o644
    remaining <- newIORef answers
    prompts <- newIORef []
    requests <- newIORef []
    let answer _ prompt = do
          modifyIORef' prompts (<> [prompt])
          readIORef remaining >>= \case
            next : rest -> next <$ writeIORef remaining rest
            [] -> assertFailure ("no answer to " <> show prompt)
        http request = do
          modifyIORef' requests (<> [(method request, path request, lookup "Authorization" (requestHeaders request))])
          pure (Right (fakeResponse (if method request == "POST" then 422 else 200) "{}"))
        ops =
          GitHubTokenOps
            { gtoHttp = http,
              gtoPrompt =
                SecretPrompt
                  { spControllingTty = pure (Just "/dev/tty"),
                    spReadSecret = answer,
                    spPauseUi = pure (),
                    spResumeUi = pure ()
                  },
              gtoWrap = wrapToken,
              gtoOriginUrl = \_ -> pure (Right "git@github.com:alice/overlay-assets.git")
            }
    result <- runGitHubTokenCommand (change ops) configPath (tokenConfig existing) (isJust existing)
    TokenRun result configPath before
      <$> TIO.readFile configPath
      <*> (intersectFileModes accessModes . fileMode <$> getFileStatus configPath)
      <*> readIORef prompts
      <*> readIORef requests

-- | Nothing that a caller can print or read back holds a secret.
assertNoSecret :: TokenRun -> IO ()
assertNoSecret run =
  for_ [T.pack (show (trResult run)), trAfter run] $ \text ->
    for_ [patToken, wrapPassword] $ \secret ->
      assertTrue "no token and no password" (not (secret `T.isInfixOf` text))

testGitHubTokenStored :: Bool -> IO ()
testGitHubTokenStored replaces = do
  assertEq "the old value is damaged" (Left (damagedMessage "it is cut off")) (void (checkEnvelope "mndz1.old"))
  run <- runTokenSetter (if replaces then Just "mndz1.old" else Nothing) [Right (" " <> patToken <> "\n"), Right wrapPassword, Right wrapPassword] id
  assertEq "config path" (Right (trConfigPath run)) (trResult run)
  assertNoSecret run
  assertEq "only its owner can read it" 0o600 (trMode run)
  let (stored, others) = partition ("github-token = " `T.isPrefixOf`) (T.lines (trAfter run))
  assertEq "every other line stays" (filter (not . ("github-token" `T.isPrefixOf`)) (T.lines (trBefore run))) others
  envelope <- case stored of
    [line] -> pure (T.dropAround (== '"') (T.drop (T.length "github-token = ") line))
    other -> assertFailure ("token lines: " <> show (length other))
  assertEq "the password opens the token" (Right patToken) (openStored wrapPassword envelope)
  assertEq "prompts" ["GitHub fine-grained PAT (github_pat_): ", "Wrap password: ", "Confirm wrap password: "] (trPrompts run)
  assertEq
    "the assets repository is asked with the token"
    [("GET", "/repos/alice/overlay-assets", bearer), ("POST", "/repos/alice/overlay-assets/releases", bearer)]
    (trRequests run)
  where
    bearer = Just "Bearer github_pat_11SECRET"

testGitHubTokenFailures :: IO ()
testGitHubTokenFailures =
  for_ cases $ \(label, answers, change, expected, asked) -> do
    run <- runTokenSetter Nothing answers change
    assertEq label (Left expected) (trResult run)
    assertNoSecret run
    assertEq (label <> ": file") (trBefore run) (trAfter run)
    assertEq (label <> ": mode") 0o644 (trMode run)
    assertEq (label <> ": prompts") asked (length (trPrompts run))
  where
    pat = Right patToken
    password = Right wrapPassword
    responding onGet onPost ops = ops {gtoHttp = \request -> pure (if method request == "POST" then onPost else onGet)}
    status code = Right (fakeResponse code "{}")
    cases =
      [ ("classic token", [Right "ghp_classic"], id, "a fine-grained PAT (github_pat_) is required; classic tokens (ghp_ and others) are refused", 1),
        ("no answer for the token", [Left "interrupted"], id, "interrupted", 1),
        ("no such repository", [pat], responding (status 404) (status 422), "GET /repos/alice/overlay-assets failed with HTTP 404", 1),
        ("no connection", [pat], responding (Left "connection refused") (status 422), "connection refused", 1),
        ("no write access", [pat], responding (status 200) (status 403), "POST /releases returned HTTP 403; Contents: write is required on the assets repository", 1),
        ("unexpected status", [pat], responding (status 200) (status 201), "empty POST /releases expected HTTP 422, got HTTP 201", 1),
        ("connection lost", [pat], responding (status 200) (Left "timeout"), "timeout", 1),
        ("no password", [pat, Left "interrupted"], id, "interrupted", 2),
        ("no confirmation", [pat, password, Left "interrupted"], id, "interrupted", 3),
        ("passwords differ", [pat, password, Right "wrap horse"], id, "wrap passwords do not match", 3),
        ("wrap fails", [pat, password, password], \ops -> ops {gtoWrap = \_ _ -> pure (Left "no entropy")}, "no entropy", 3),
        ("no origin", [], \ops -> ops {gtoOriginUrl = \_ -> pure (Left "no such remote")}, "no such remote", 0)
      ]

testGitHubTokenExistingKey :: IO ()
testGitHubTokenExistingKey = do
  let cfg = tokenConfig (Just "mndz1.existing")
      boom = error "github-token should not prompt or probe without --force"
      ops =
        GitHubTokenOps
          { gtoHttp = const boom,
            gtoPrompt =
              SecretPrompt
                { spControllingTty = boom,
                  spReadSecret = \_ _ -> boom,
                  spPauseUi = boom,
                  spResumeUi = boom
                },
            gtoWrap = \_ _ -> boom,
            gtoOriginUrl = const boom
          }
  err <-
    assertLeft "existing key"
      =<< runGitHubTokenCommand ops "/tmp/c.toml" cfg False
  assertTrue "mentions force" ("--force" `T.isInfixOf` err)
  let noAssets = cfg {githubToken = Nothing, assetsPath = Nothing}
  miss <-
    assertLeft "missing assets-path"
      =<< runGitHubTokenCommand ops "/tmp/c.toml" noAssets False
  assertTrue "names assets-path" ("assets-path" `T.isInfixOf` miss)
  let ttyOps =
        ops
          { gtoPrompt =
              SecretPrompt
                { spControllingTty = pure Nothing,
                  spReadSecret = \_ _ -> boom,
                  spPauseUi = pure (),
                  spResumeUi = pure ()
                }
          }
      withAssets = cfg {githubToken = Nothing}
  noTty <-
    assertLeft "no tty"
      =<< runGitHubTokenCommand ttyOps "/tmp/c.toml" withAssets False
  assertTrue "names terminal" ("terminal" `T.isInfixOf` noTty || "TTY" `T.isInfixOf` noTty)

testDecryptFakePrompt :: IO ()
testDecryptFakePrompt = do
  envelope <- wrappedPatToken
  cache <- newIORef Nothing
  pauseN <- newIORef (0 :: Int)
  resumeN <- newIORef (0 :: Int)
  let prompt =
        SecretPrompt
          { spControllingTty = pure (Just "/dev/null"),
            spReadSecret = \_ _ -> pure (Right wrapPassword),
            spPauseUi = atomicModifyIORef' pauseN (\n -> (n + 1, ())),
            spResumeUi = atomicModifyIORef' resumeN (\n -> (n + 1, ()))
          }
  tok <- assertRight "decrypt" =<< decryptConfigEnvelope prompt cache envelope
  assertEq "plaintext" patToken tok
  tok2 <- assertRight "cached" =<< decryptConfigEnvelope prompt cache envelope
  assertEq "same" tok tok2
  pauses <- readIORef pauseN
  resumes <- readIORef resumeN
  assertEq "paused once" 1 pauses
  assertEq "resumed once" 1 resumes
  let srcEnv =
        resolveTokenSource (Just "github_pat_env") Nothing (Just envelope)
  assertTrue
    "env warning"
    (any ("GITHUB_TOKEN" `T.isInfixOf`) (envTokenWarnings srcEnv))
  let srcClassic =
        resolveTokenSource (Just "ghp_classic") Nothing (Just envelope)
  assertEq "two warnings" 2 (length (envTokenWarnings srcClassic))
  assertEq
    "outdated skips decrypt"
    Nothing
    (resolveGitHubTokenWith Nothing Nothing (Just envelope))

-- | An envelope with 2 lanes in its encryption settings.
damagedEnvelope :: T.Text
damagedEnvelope = "mndz1.AAAAAwABAAAC" <> T.replicate 100 "A"

-- | Fails the test when any part of it is used.
failingPrompt :: SecretPrompt
failingPrompt =
  SecretPrompt
    { spControllingTty = used "terminal",
      spReadSecret = \_ _ -> used "password",
      spPauseUi = used "pause",
      spResumeUi = used "resume"
    }
  where
    used part = assertFailure ("the prompt was used: " <> part)

testDamagedEnvelopeNoPrompt :: IO ()
testDamagedEnvelopeNoPrompt = do
  let noTerminal = failingPrompt {spControllingTty = pure Nothing}
      damages = [(damagedEnvelope, settingsReason), (T.take 40 damagedEnvelope, "it is cut off"), (damagedEnvelope <> "=", "it contains invalid characters")]
  for_ [failingPrompt, noTerminal] $ \prompt ->
    for_ damages $ \(envelope, reason) -> do
      cache <- newIORef Nothing
      assertEq "decrypt" (Left (damagedMessage reason)) =<< decryptConfigEnvelope prompt cache envelope
      assertEq "prepare" (Left (damagedMessage reason)) =<< prepareGitHubToken (tokenConfig (Just envelope)) prompt cache True

testDamagedEnvelopeNotNeeded :: IO ()
testDamagedEnvelopeNotNeeded = do
  cached <- newIORef (Just patToken)
  assertEq "cached token" (Right patToken) =<< decryptConfigEnvelope failingPrompt cached damagedEnvelope
  cache <- newIORef Nothing
  assertEq "no api.github.com call" (Right (Nothing, [])) =<< prepareGitHubToken (tokenConfig (Just damagedEnvelope)) failingPrompt cache False

testDamagedEnvelopeEnvTokenIO :: IO ()
testDamagedEnvelopeEnvTokenIO =
  withAuthEnv (Just (T.unpack patToken)) Nothing $ do
    cache <- newIORef Nothing
    (token, warnings) <- assertRight "prepare" =<< prepareGitHubToken (tokenConfig (Just damagedEnvelope)) failingPrompt cache True
    assertEq "environment token" (Just patToken) token
    assertEq "only the warning about the environment" (envTokenWarnings (resolveTokenSource (Just (T.unpack patToken)) Nothing Nothing)) warnings
