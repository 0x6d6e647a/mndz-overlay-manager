{-# LANGUAGE OverloadedStrings #-}

module Test.Policy (tests) where

import CLI.Progress
  ( noopMultiHandle,
  )
import Config.Types (CheckCacheTtl (..))
import Control.Monad (void, when)
import Data.ByteString.Char8 qualified as BSC
import Data.ByteString.Lazy.Char8 qualified as L8
import Data.Foldable (for_)
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Network.HTTP.Client (path, queryString, requestHeaders)
import Overlay.Types (Ebuild (..))
import Overlay.Version
  ( EbuildVersion (..),
    parseEbuildVersion,
  )
import System.Exit (exitFailure)
import System.IO (hPutStrLn, stderr)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.HttpFake (fakeResponse)
import Test.Support (everyArchitectureStays, fetching, filesOver, scratchStore, withEbuildOf)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Apply
  ( PackagePlanResult (..),
    PlanEnv (..),
    planPackage,
  )
import Update.Check
  ( PackageEntry (..),
    checkPackage,
    groupByPackage,
    groupNewest,
    statusFromCompare,
  )
import Update.CheckCache (openCheckCache)
import Update.Deps.Plan (productionDepsPlanOps)
import Update.EbuildEdit
  ( ensureNodejsBdepend,
    nodejsBdependMatches,
  )
import Update.GitHub
  ( collateVersionTags,
    fetchGitHubWithHttpLbs,
    listGitHubVersionsWithHttpLbs,
    stripAndParse,
    versionsFromTags,
  )
import Update.Go.Lanes
  ( VersionCandidate (..),
    maxVersionUnder,
  )
import Update.Go.ModFetch
  ( GoModKey (..),
    fetchGoModAtTag,
  )
import Update.Hardcoded (hardcodedPolicies, isAccountPackage, lookupArches, lookupHardcoded, lookupPolicy)
import Update.Http (HttpLbs, aptIndexVersions, fetchAptIndexWithHttp, fetchHttpJsonWithHttp, fetchHttpWithHttp, newestCommonVersion)
import Update.Npm (fetchNpmWithHttp)
import Update.Npm.Cache
  ( NpmEngines (..),
    fetchNpmEnginesNodeHttpLbs,
    listNpmVersionsHttpLbs,
    resolveNpmNodeRequirement,
  )
import Update.OverlayTree (withNewTreeLock)
import Update.Requirement (Requirement (..))
import Update.Resolve (resolveSource)
import Update.Targets (TargetError (..), resolveTargets)
import Update.Types (CargoSource (..), EcosystemSpec (..), Feed (..), Fetched (..), OutdatedLine (..), PackageKey (..), PackagePolicy (..), ReleaseChannel (..), UpdateReport (..), UpdateSource (..), UpdateStatus (..), UpdateTechnique (..), ecosystemIsBun, ecosystemIsCargo, ecosystemIsGo, ecosystemIsNpm, ecosystemIsPdm, ecosystemIsSbcl, ecosystemIsUv, fetched, mkPackageKey, packageKeyText, splitPackageKey, techniqueNeedsAssets)
import Update.UpstreamFile (UpstreamFile (..))
import Update.UpstreamTag (UpstreamVersion (..))

tests :: TestTree
tests =
  testGroup
    "Policy"
    [ testCase "Hardcoded Grok" testHardcodedGrok,
      testCase "Hardcoded Grok Bot" testHardcodedGrokBot,
      testCase "Hardcoded Warden" testHardcodedWarden,
      testCase "Hardcoded Kiro" testHardcodedKiro,
      testCase "Hardcoded Kiro IDE" testHardcodedKiroIde,
      testCase "Hardcoded Claude Code" testHardcodedClaudeCode,
      testCase "Hardcoded Claude Desktop" testHardcodedClaudeDesktop,
      testCase "Hardcoded Anthropic key" testHardcodedAnthropicKey,
      testCase "Account packages are recognised by category" testAccountPackages,
      testCase "Policy Classification" testPolicyClassification,
      testCase "Codex as MCP policy" testCodexAsMcpPolicy,
      testCase "cmake-language-server policy" testCmakeLanguageServerPolicy,
      testCase "stripAndParse v prefix" testStripAndParseVPrefix,
      testCase "Photocraft target resolution" testPhotocraftTargets,
      testCase "Craft-fonts target resolution" testCraftFontsTargets,
      testCase "Craft app target resolution" testCraftAppTargets,
      testCase "Resolve Map Only" testResolveMapOnly,
      testCase "Group Newest" testGroupNewest,
      testCase "Check Package Product Statuses" testCheckPackageProductStatuses,
      testCase "Status From Compare" testStatusFromCompare,
      testCase "Group By Package" testGroupByPackage,
      testCase "Fetch Http Wrong Source" testFetchHttpWrongSource,
      testCase "Fetch Http With Fake" testFetchHttpWithFake,
      testCase "Fetch HttpJson With Fake" testFetchHttpJsonWithFake,
      testCase "every renamed package lists its architectures" testRenamedArchitectures,
      testCase "Fetch Grok Bot Feeds Agree" testFetchGrokBotFeedsAgree,
      testCase "Kiro IDE feeds" testFetchKiroIdeFeeds,
      testCase "Apt index versions" testAptIndexVersions,
      testCase "Apt index newest common version" testAptIndexNewestCommon,
      testCase "Fetch Apt index" testFetchAptIndex,
      testCase "Fetch Npm Wrong Source" testFetchNpmWrongSource,
      testCase "Fetch Npm With Fake" testFetchNpmWithFake,
      testCase "Fetch GitHub With Fake" testFetchGitHubWithFake,
      testCase "List GitHub Versions With Fake" testListGitHubVersionsWithFake,
      testCase "List GitHub Versions Pagination" testListGitHubVersionsPagination,
      testCase "GitHub Auth Header" testGitHubAuthHeader,
      testCase "List Npm Versions With Fake" testListNpmVersionsWithFake,
      testCase "Fetch Npm Engines With Fake" testFetchNpmEnginesWithFake,
      testCase "Npm engines donor fallback" testNpmEnginesDonorFallback,
      testCase "Fetch GoMod At Tag With Fake" testFetchGoModAtTagWithFake,
      testCase "Types Helper Predicates" testTypesHelperPredicates
    ]

------------------------------------------------------------------------
-- Hardcoded policy
------------------------------------------------------------------------

testPhotocraftTargets :: IO ()
testPhotocraftTargets = do
  let photo =
        PackageEntry
          { peKey = mkPackageKey "media-gfx" "photocraft",
            pePN = "photocraft",
            peLocal = parseEbuildVersion "0.1.1",
            pePath = "/overlay/media-gfx/photocraft/photocraft-0.1.1.ebuild"
          }
      key = peKey photo
      inventory = [peKey photo]
  assertEq
    "qualified"
    (Right [key])
    (resolveTargets inventory ["media-gfx/photocraft"])
  assertEq
    "bare"
    (Right [key])
    (resolveTargets inventory ["photocraft"])
  case resolveTargets inventory ["0.2.0"] of
    Left [UnknownPackage "0.2.0"] -> pure ()
    other -> do
      hPutStrLn stderr $ "version token: " <> show other
      exitFailure
  case resolveTargets inventory ["photocraft-0.2.0"] of
    Left [UnknownPackage "photocraft-0.2.0"] -> pure ()
    other -> do
      hPutStrLn stderr $ "pv token: " <> show other
      exitFailure

testCraftAppTargets :: IO ()
testCraftAppTargets = do
  let arches =
        ["amd64", "x86", "arm", "arm64", "ppc64", "loong", "riscv", "sparc", "s390"]
      apps :: [(T.Text, T.Text, T.Text)]
      apps =
        [ ("app-office", "gridcraft", "0.4.0"),
          ("app-office", "wordcraft", "0.4.0"),
          ("app-office", "designcraft", "0.5.0"),
          ("app-office", "deckcraft", "0.4.0"),
          ("media-gfx", "cadcraft", "0.4.0"),
          ("media-gfx", "figcraft", "0.5.1"),
          ("media-gfx", "vectorcraft", "0.8.0"),
          ("media-gfx", "lightcraft", "0.5.0"),
          ("media-sound", "soundcraft", "0.4.0"),
          ("media-video", "filmcraft", "0.5.0"),
          ("app-text", "pdfcraft", "0.5.0"),
          ("media-video", "effectcraft", "0.7.0")
        ]
  mapM_ (assertCraftApp arches) apps
  where
    assertCraftApp :: [T.Text] -> (T.Text, T.Text, T.Text) -> IO ()
    assertCraftApp arches (cat, pn, pv) = do
      let key = PackageKey (cat <> "/" <> pn)
          tech = DepsAndAssets (Cargo Nothing (Just ("apps/" <> T.unpack pn)) CargoGitTag)
      case lookupPolicy key of
        Just (PackagePolicy (GitHub "storytold" name "v") gotTech gotArches [])
          | name == pn && gotTech == tech && gotArches == arches ->
              pure ()
        other -> do
          hPutStrLn stderr $ "craft app technique " <> T.unpack pn <> ": " <> show other
          exitFailure
      assertEq
        (T.unpack pn <> " source")
        (Just (GitHub "storytold" pn "v"))
        (resolveSource key)
      assertEq
        (T.unpack pn <> " arches")
        arches
        (lookupArches key)
      assertTrue (T.unpack pn <> " ppc absent") ("ppc" `notElem` arches)
      assertTrue (T.unpack pn <> " mips absent") ("mips" `notElem` arches)
      assertTrue
        (T.unpack pn <> " publishes assets")
        (techniqueNeedsAssets tech)
      let entry =
            PackageEntry
              { peKey = key,
                pePN = pn,
                peLocal = parseEbuildVersion pv,
                pePath =
                  T.unpack
                    ("/overlay/" <> cat <> "/" <> pn <> "/" <> pn <> "-" <> pv <> ".ebuild")
              }
          inventory = [peKey entry]
      assertEq
        (T.unpack pn <> " qualified")
        (Right [key])
        (resolveTargets inventory [cat <> "/" <> pn])
      assertEq
        (T.unpack pn <> " bare")
        (Right [key])
        (resolveTargets inventory [pn])
      case resolveTargets inventory ["9.9.9"] of
        Left [UnknownPackage "9.9.9"] -> pure ()
        other -> do
          hPutStrLn stderr $ "craft version token " <> T.unpack pn <> ": " <> show other
          exitFailure
      case resolveTargets inventory [pn <> "-" <> pv] of
        Left [UnknownPackage token] | token == pn <> "-" <> pv -> pure ()
        other -> do
          hPutStrLn stderr $ "craft pv token " <> T.unpack pn <> ": " <> show other
          exitFailure

testCraftFontsTargets :: IO ()
testCraftFontsTargets = do
  let fonts =
        PackageEntry
          { peKey = mkPackageKey "media-fonts" "craft-fonts",
            pePN = "craft-fonts",
            peLocal = parseEbuildVersion "0.0.0",
            pePath = "/overlay/media-fonts/craft-fonts/craft-fonts-0.0.0.ebuild"
          }
      key = peKey fonts
      inventory = [peKey fonts]
  assertEq
    "qualified"
    (Right [key])
    (resolveTargets inventory ["media-fonts/craft-fonts"])
  assertEq
    "bare"
    (Right [key])
    (resolveTargets inventory ["craft-fonts"])
  case resolveTargets inventory ["0.0.0"] of
    Left [UnknownPackage "0.0.0"] -> pure ()
    other -> do
      hPutStrLn stderr $ "version token: " <> show other
      exitFailure
  case resolveTargets inventory ["craft-fonts-0.0.0"] of
    Left [UnknownPackage "craft-fonts-0.0.0"] -> pure ()
    other -> do
      hPutStrLn stderr $ "pv token: " <> show other
      exitFailure

testHardcodedGrok :: IO ()
testHardcodedGrok = do
  let key = PackageKey "dev-util/grok-build-bin"
  case lookupHardcoded key of
    Just (Http primary (Just fb)) -> do
      assertEq "primary" "https://x.ai/cli/stable" primary
      assertTrue "fallback mentions gcs" ("storage.googleapis.com" `T.isInfixOf` fb)
    other -> do
      hPutStrLn stderr $ "expected hardcoded Http, got " <> show other
      exitFailure
  assertEq "resolve map only" (lookupHardcoded key) (resolveSource key)

testHardcodedGrokBot :: IO ()
testHardcodedGrokBot = do
  let key = PackageKey "dev-util/grok-bot-bin"
      x64 = "https://api2.cursor.sh/updates/api/download/stable/linux-x64/sand"
      arm = "https://api2.cursor.sh/updates/api/download/stable/linux-arm64/sand"
  case lookupPolicy key of
    Just (PackagePolicy (HttpJson feeds "version") GitMvAndManifest ["amd64", "arm64"] []) ->
      assertEq "feeds" [Feed (Just "amd64") x64, Feed (Just "arm64") arm] feeds
    other -> do
      hPutStrLn stderr $ "grok-bot policy: " <> show other
      exitFailure
  assertEq "resolve map only" (lookupHardcoded key) (resolveSource key)

testAccountPackages :: IO ()
testAccountPackages = do
  let account = isAccountPackage . PackageKey
  assertTrue "acct-user" (account "acct-user/x")
  assertTrue "acct-group" (account "acct-group/x")
  assertTrue "sec-keys" (not (account "sec-keys/x"))
  assertTrue "a package name is not a category" (not (account "dev-util/acct-user"))

testHardcodedWarden :: IO ()
testHardcodedWarden = do
  let key = PackageKey "net-analyzer/witen-warden-bin"
      primary = "https://www.witenlabs.com/api/releases/warden/version"
  case lookupPolicy key of
    Just (PackagePolicy (Http url Nothing) GitMvAndManifest ["amd64"] []) ->
      assertEq "primary" primary url
    other -> do
      hPutStrLn stderr $ "warden policy: " <> show other
      exitFailure
  assertEq "resolve map only" (lookupHardcoded key) (resolveSource key)

testHardcodedKiro :: IO ()
testHardcodedKiro = do
  let key = PackageKey "dev-util/kiro-cli-bin"
      url = "https://desktop-release.q.us-east-1.amazonaws.com/latest/manifest.json"
  case lookupPolicy key of
    Just (PackagePolicy (HttpJson [Feed Nothing gotUrl] "version") GitMvAndManifest ["amd64", "arm64"] []) ->
      assertEq "manifest" url gotUrl
    other -> do
      hPutStrLn stderr $ "kiro policy: " <> show other
      exitFailure
  assertEq "allowlist" ["amd64", "arm64"] (lookupArches key)
  assertEq "resolve map only" (lookupHardcoded key) (resolveSource key)
  let entry =
        PackageEntry
          { peKey = key,
            pePN = "kiro-cli-bin",
            peLocal = parseEbuildVersion "2.31.1",
            pePath = "/overlay/dev-util/kiro-cli-bin/kiro-cli-bin-2.31.1.ebuild"
          }
      inventory = [peKey entry]
  assertEq
    "qualified"
    (Right [key])
    (resolveTargets inventory ["dev-util/kiro-cli-bin"])
  assertEq
    "bare"
    (Right [key])
    (resolveTargets inventory ["kiro-cli-bin"])
  case resolveTargets inventory ["2.31.1"] of
    Left [UnknownPackage "2.31.1"] -> pure ()
    other -> do
      hPutStrLn stderr $ "version token: " <> show other
      exitFailure
  case resolveTargets inventory ["kiro-cli-bin-2.31.1"] of
    Left [UnknownPackage "kiro-cli-bin-2.31.1"] -> pure ()
    other -> do
      hPutStrLn stderr $ "pv token: " <> show other
      exitFailure

-- | Qualified and bare names select the key; a version token selects nothing.
assertSelectsWithoutVersion :: PackageKey -> T.Text -> T.Text -> IO ()
assertSelectsWithoutVersion key pn pv = do
  let entry =
        PackageEntry
          { peKey = key,
            pePN = pn,
            peLocal = parseEbuildVersion pv,
            pePath = "/overlay/" <> T.unpack (packageKeyText key) <> "/" <> T.unpack pn <> "-" <> T.unpack pv <> ".ebuild"
          }
      inventory = [peKey entry]
  assertEq "qualified" (Right [key]) (resolveTargets inventory [packageKeyText key])
  assertEq "bare" (Right [key]) (resolveTargets inventory [pn])
  assertEq "version token" (Left [UnknownPackage pv]) (resolveTargets inventory [pv])
  assertEq "pv token" (Left [UnknownPackage (pn <> "-" <> pv)]) (resolveTargets inventory [pn <> "-" <> pv])

testHardcodedClaudeCode :: IO ()
testHardcodedClaudeCode = do
  let key = PackageKey "dev-util/claude-code-bin"
      latest = Http "https://downloads.claude.ai/claude-code-releases/latest" Nothing
      stable = Http "https://downloads.claude.ai/claude-code-releases/stable" Nothing
  case lookupPolicy key of
    Just policy -> do
      assertEq "technique" GitMvAndManifest (policyTechnique policy)
      assertEq
        "channels in order"
        [ReleaseChannel "latest" latest, ReleaseChannel "stable" stable]
        (policyChannels policy)
      assertEq "default source is latest" latest (policySource policy)
      assertEq "allowlist" ["amd64", "arm64"] (policyArches policy)
    Nothing -> assertFailure "claude-code-bin has no policy"
  assertEq "allowlist lookup" ["amd64", "arm64"] (lookupArches key)
  assertEq "resolve map only" (lookupHardcoded key) (resolveSource key)
  assertSelectsWithoutVersion key "claude-code-bin" "2.1.355"

testHardcodedClaudeDesktop :: IO ()
testHardcodedClaudeDesktop = do
  let key = PackageKey "dev-util/claude-desktop-bin"
      index arch = Feed (Just arch) ("https://downloads.claude.ai/claude-desktop/apt/stable/dists/stable/main/binary-" <> arch <> "/Packages")
  case lookupPolicy key of
    Just (PackagePolicy src GitMvAndManifest ["amd64", "arm64"] []) ->
      assertEq "both indexes" (AptIndex "claude-desktop" [index "amd64", index "arm64"]) src
    other -> assertFailure ("claude-desktop-bin policy: " <> show other)
  assertEq "allowlist" ["amd64", "arm64"] (lookupArches key)
  assertEq "resolve map only" (lookupHardcoded key) (resolveSource key)
  assertSelectsWithoutVersion key "claude-desktop-bin" "20.3155.1"

testHardcodedAnthropicKey :: IO ()
testHardcodedAnthropicKey = do
  let key = PackageKey "sec-keys/openpgp-keys-anthropic-claude-code"
  case lookupPolicy key of
    Just (PackagePolicy src (Unsupported reason) [] []) -> do
      assertEq "key URL" (Http "https://downloads.claude.ai/keys/claude-code.asc" Nothing) src
      assertTrue "names the unversioned URL" ("unversioned URL" `T.isInfixOf` reason)
      assertTrue "names the manual bump" ("manual bump" `T.isInfixOf` reason)
    other -> assertFailure ("anthropic key policy: " <> show other)
  assertSelectsWithoutVersion key "openpgp-keys-anthropic-claude-code" "20260401"

testHardcodedKiroIde :: IO ()
testHardcodedKiroIde = do
  let key = PackageKey "dev-util/kiro-ide-bin"
      x64 = "https://prod.download.desktop.kiro.dev/stable/metadata-linux-x64-stable.json"
      arm = "https://prod.download.desktop.kiro.dev/stable/metadata-linux-arm64-stable.json"
  case lookupPolicy key of
    Just (PackagePolicy (HttpJson feeds "currentRelease") GitMvAndManifest ["amd64", "arm64"] []) ->
      assertEq "feeds" [Feed (Just "amd64") x64, Feed (Just "arm64") arm] feeds
    other -> do
      hPutStrLn stderr $ "kiro ide policy: " <> show other
      exitFailure
  assertEq "allowlist" ["amd64", "arm64"] (lookupArches key)
  assertEq "resolve map only" (lookupHardcoded key) (resolveSource key)
  let entry =
        PackageEntry
          { peKey = key,
            pePN = "kiro-ide-bin",
            peLocal = parseEbuildVersion "1.4.5",
            pePath = "/overlay/dev-util/kiro-ide-bin/kiro-ide-bin-1.4.5.ebuild"
          }
      inventory = [peKey entry]
  assertEq
    "qualified"
    (Right [key])
    (resolveTargets inventory ["dev-util/kiro-ide-bin"])
  assertEq
    "bare"
    (Right [key])
    (resolveTargets inventory ["kiro-ide-bin"])
  case resolveTargets inventory ["1.4.5"] of
    Left [UnknownPackage "1.4.5"] -> pure ()
    other -> do
      hPutStrLn stderr $ "version token: " <> show other
      exitFailure
  case resolveTargets inventory ["kiro-ide-bin-1.4.5"] of
    Left [UnknownPackage "kiro-ide-bin-1.4.5"] -> pure ()
    other -> do
      hPutStrLn stderr $ "pv token: " <> show other
      exitFailure

testPolicyClassification :: IO ()
testPolicyClassification = do
  case lookupPolicy (PackageKey "dev-util/opencode") of
    Just (PackagePolicy (GitHub "anomalyco" "opencode" "v") (DepsAndAssets Bun) [] []) ->
      pure ()
    other -> do
      hPutStrLn stderr $ "opencode technique: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-util/opencode-bin") of
    Nothing -> pure ()
    other -> do
      hPutStrLn stderr $ "opencode-bin should be absent: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-util/mise") of
    Just (PackagePolicy (GitHub "jdx" "mise" "v") (DepsAndAssets (Cargo Nothing Nothing CargoGitTag)) [] []) ->
      pure ()
    other -> do
      hPutStrLn stderr $ "mise technique: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-util/hk") of
    Just (PackagePolicy _ (DepsAndAssets (Cargo Nothing Nothing CargoGitTag)) [] []) -> pure ()
    other -> do
      hPutStrLn stderr $ "hk technique: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-util/usage") of
    Just (PackagePolicy _ (DepsAndAssets (Cargo Nothing (Just "cli") CargoGitTag)) [] []) -> pure ()
    other -> do
      hPutStrLn stderr $ "usage technique: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-util/biodiff") of
    Just
      ( PackagePolicy
          (GitHub "8051enthusiast" "biodiff" "v")
          (DepsAndAssets (Cargo Nothing Nothing CargoCratesIo))
          []
          []
        ) ->
        pure ()
    other -> do
      hPutStrLn stderr $ "biodiff technique: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-util/cargo-llvm-cov") of
    Just
      ( PackagePolicy
          (GitHub "taiki-e" "cargo-llvm-cov" "v")
          (DepsAndAssets (Cargo Nothing Nothing CargoGitTagGenerateLock))
          []
          []
        ) ->
        pure ()
    other -> do
      hPutStrLn stderr $ "cargo-llvm-cov technique: " <> show other
      exitFailure
  assertEq
    "cargo-llvm-cov arches"
    []
    (lookupArches (PackageKey "dev-util/cargo-llvm-cov"))
  case lookupPolicy (PackageKey "dev-util/cargo-outdated") of
    Just
      ( PackagePolicy
          (GitHub "kbknapp" "cargo-outdated" "v")
          (DepsAndAssets (Cargo Nothing Nothing CargoCratesIo))
          []
          []
        ) ->
        pure ()
    other -> do
      hPutStrLn stderr $ "cargo-outdated technique: " <> show other
      exitFailure
  assertEq
    "cargo-outdated arches"
    []
    (lookupArches (PackageKey "dev-util/cargo-outdated"))
  case lookupPolicy (PackageKey "dev-util/cargo-update") of
    Just
      ( PackagePolicy
          (GitHub "nabijaczleweli" "cargo-update" "v")
          (DepsAndAssets (Cargo Nothing Nothing CargoCratesIo))
          []
          []
        ) ->
        pure ()
    other -> do
      hPutStrLn stderr $ "cargo-update technique: " <> show other
      exitFailure
  assertEq
    "cargo-update arches"
    []
    (lookupArches (PackageKey "dev-util/cargo-update"))
  case lookupPolicy (PackageKey "dev-util/sccache") of
    Just
      ( PackagePolicy
          (GitHub "mozilla" "sccache" "v")
          (DepsAndAssets (Cargo Nothing Nothing CargoCratesIo))
          ["amd64", "arm64", "ppc64", "loong"]
          []
        ) ->
        pure ()
    other -> do
      hPutStrLn stderr $ "sccache technique: " <> show other
      exitFailure
  assertEq
    "sccache arches"
    ["amd64", "arm64", "ppc64", "loong"]
    (lookupArches (PackageKey "dev-util/sccache"))
  case lookupPolicy (PackageKey "dev-util/codex") of
    Just
      ( PackagePolicy
          (GitHub "openai" "codex" "rust-v")
          (DepsAndAssets (Cargo (Just "codex-rs") (Just "codex-rs/cli") CargoGitTag))
          ["amd64"]
          []
        ) ->
        pure ()
    other -> do
      hPutStrLn stderr $ "codex technique: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-util/autolith") of
    Just
      ( PackagePolicy
          (GitHub "luciusmagn" "autolith" "v")
          (DepsAndAssets Sbcl)
          []
          []
        ) ->
        pure ()
    other -> do
      hPutStrLn stderr $ "autolith technique: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-lisp/qlot") of
    Just
      ( PackagePolicy
          (GitHub "fukamachi" "qlot" "")
          GitMvAndManifest
          ["amd64", "ppc", "ppc64", "riscv", "sparc", "x86", "x64-macos"]
          []
        ) ->
        pure ()
    other -> do
      hPutStrLn stderr $ "qlot technique: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-build/node-gyp") of
    Just
      ( PackagePolicy
          (Npm "node-gyp")
          (DepsAndAssets NpmEco)
          []
          []
        ) ->
        pure ()
    other -> do
      hPutStrLn stderr $ "node-gyp technique: " <> show other
      exitFailure
  assertEq "unmapped" Nothing (lookupPolicy (PackageKey "dev-lang/haskell"))
  case lookupPolicy (PackageKey "dev-lang/bun-bin") of
    Just (PackagePolicy (GitHub "oven-sh" "bun" "bun-v") GitMvAndManifest ["amd64", "arm64"] []) -> pure ()
    other -> do
      hPutStrLn stderr $ "bun policy: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-db/dolt") of
    Just (PackagePolicy _ (DepsAndAssets (Go (Just "go"))) [] []) -> pure ()
    other -> do
      hPutStrLn stderr $ "dolt technique: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-util/beads") of
    Just (PackagePolicy _ (DepsAndAssets (Go Nothing)) [] []) -> pure ()
    other -> do
      hPutStrLn stderr $ "beads technique: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-util/gastown") of
    Just
      ( PackagePolicy
          (GitHub "gastownhall" "gastown" "v")
          (DepsAndAssets (Go Nothing))
          []
          []
        ) ->
        pure ()
    other -> do
      hPutStrLn stderr $ "gastown technique: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-db/badger") of
    Just
      ( PackagePolicy
          (GitHub "dgraph-io" "badger" "v")
          (DepsAndAssets (Go Nothing))
          []
          []
        ) ->
        pure ()
    other -> do
      hPutStrLn stderr $ "badger technique: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "net-analyzer/caddy-analyzer") of
    Just
      ( PackagePolicy
          (GitHub "lenny-ts" "caddy-analyzer" "v")
          (DepsAndAssets (Go Nothing))
          ["amd64", "arm", "arm64"]
          []
        ) ->
        pure ()
    other -> do
      hPutStrLn stderr $ "caddy-analyzer technique: " <> show other
      exitFailure
  assertEq
    "caddy-analyzer source"
    (Just (GitHub "lenny-ts" "caddy-analyzer" "v"))
    (resolveSource (PackageKey "net-analyzer/caddy-analyzer"))
  assertEq
    "caddy-analyzer arches"
    ["amd64", "arm", "arm64"]
    (lookupArches (PackageKey "net-analyzer/caddy-analyzer"))
  let photocraftArches =
        ["amd64", "x86", "arm", "arm64", "ppc64", "loong", "riscv", "sparc", "s390"]
  case lookupPolicy (PackageKey "media-gfx/photocraft") of
    Just
      ( PackagePolicy
          (GitHub "storytold" "photocraft" "v")
          (DepsAndAssets (Cargo Nothing (Just "apps/photocraft") CargoGitTag))
          arches
          []
        )
        | arches == photocraftArches ->
            pure ()
    other -> do
      hPutStrLn stderr $ "photocraft technique: " <> show other
      exitFailure
  assertEq
    "photocraft source"
    (Just (GitHub "storytold" "photocraft" "v"))
    (resolveSource (PackageKey "media-gfx/photocraft"))
  assertEq
    "photocraft arches"
    photocraftArches
    (lookupArches (PackageKey "media-gfx/photocraft"))
  assertTrue "photocraft allowlist is not empty" (not (null photocraftArches))
  assertTrue "ppc absent" ("ppc" `notElem` photocraftArches)
  assertTrue "mips absent" ("mips" `notElem` photocraftArches)
  let fontsKey = PackageKey "media-fonts/craft-fonts"
      fontsReason = "storytold/craft-fonts publishes no comparable numeric tag"
  case lookupPolicy fontsKey of
    Just
      ( PackagePolicy
          (GitHub "storytold" "craft-fonts" "v")
          (Unsupported reason)
          []
          []
        )
        | reason == fontsReason ->
            pure ()
    other -> do
      hPutStrLn stderr $ "craft-fonts technique: " <> show other
      exitFailure
  assertEq
    "craft-fonts source"
    (Just (GitHub "storytold" "craft-fonts" "v"))
    (resolveSource fontsKey)
  assertEq "craft-fonts arches" [] (lookupArches fontsKey)
  assertTrue
    "craft-fonts needs no assets publish"
    (not (techniqueNeedsAssets (Unsupported fontsReason)))
  cache <- fst <$> openCheckCache CacheDisabled False "/tmp"
  store <- scratchStore
  depsOps <- productionDepsPlanOps everyArchitectureStays store "/nonexistent/gentoo-tree" Nothing Nothing
  let fontsEntry =
        PackageEntry
          { peKey = fontsKey,
            pePN = "craft-fonts",
            peLocal = parseEbuildVersion "0.0.0",
            pePath = "/overlay/media-fonts/craft-fonts/craft-fonts-0.0.0.ebuild"
          }
      planEnv =
        PlanEnv
          { peFetcher = \_ -> pure (Left "craft-fonts fetch unused"),
            peDepsPlanOps = depsOps,
            peCheckCache = cache,
            peNetJobs = 1,
            peMulti = noopMultiHandle,
            peSelectedKeys = [fontsKey],
            peObserveTree = withNewTreeLock
          }
  planned <- planPackage planEnv Map.empty fontsEntry
  case planned of
    PlanSoftSkip k msg -> do
      assertEq "craft-fonts plan key" fontsKey k
      assertTrue "names the unsupported technique" ("unsupported" `T.isInfixOf` msg)
      assertTrue "skip keeps the tag reason" (fontsReason `T.isInfixOf` msg)
    other -> do
      hPutStrLn stderr $ "craft-fonts plan: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-util/openspec") of
    Just (PackagePolicy (Npm "@fission-ai/openspec") (DepsAndAssets NpmEco) [] []) -> pure ()
    other -> do
      hPutStrLn stderr $ "openspec technique: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-util/rulesync") of
    Just (PackagePolicy (Npm "rulesync") (DepsAndAssets NpmEco) [] []) -> pure ()
    other -> do
      hPutStrLn stderr $ "rulesync technique: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-util/claude-agent-acp") of
    Just
      ( PackagePolicy
          (Npm "@agentclientprotocol/claude-agent-acp")
          (DepsAndAssets NpmEco)
          ["amd64", "arm64"]
          []
        ) ->
        pure ()
    other -> do
      hPutStrLn stderr $ "claude-agent-acp technique: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-util/codex-acp") of
    Just
      ( PackagePolicy
          (Npm "@agentclientprotocol/codex-acp")
          (DepsAndAssets NpmEco)
          ["amd64"]
          []
        ) ->
        pure ()
    other -> do
      hPutStrLn stderr $ "codex-acp technique: " <> show other
      exitFailure
  case lookupPolicy (PackageKey "dev-util/ralph-tui") of
    Just (PackagePolicy _ (DepsAndAssets Bun) [] []) -> pure ()
    other -> do
      hPutStrLn stderr $ "ralph-tui technique: " <> show other
      exitFailure

testCodexAsMcpPolicy :: IO ()
testCodexAsMcpPolicy = do
  let key = PackageKey "dev-util/codex-as-mcp"
      tech = DepsAndAssets (Uv Nothing)
  case lookupPolicy key of
    Just (PackagePolicy (GitHub "kky42" "codex-as-mcp" "v") gotTech [] [])
      | gotTech == tech ->
          pure ()
    other -> do
      hPutStrLn stderr $ "codex-as-mcp technique: " <> show other
      exitFailure
  assertEq
    "codex-as-mcp source"
    (Just (GitHub "kky42" "codex-as-mcp" "v"))
    (resolveSource key)
  assertEq "codex-as-mcp arches" [] (lookupArches key)
  assertTrue "codex-as-mcp publishes assets" (techniqueNeedsAssets tech)
  let entry =
        PackageEntry
          { peKey = key,
            pePN = "codex-as-mcp",
            peLocal = parseEbuildVersion "2026.2.2.1",
            pePath = "/overlay/dev-util/codex-as-mcp/codex-as-mcp-2026.2.2.1.ebuild"
          }
      inventory = [peKey entry]
  assertEq
    "qualified"
    (Right [key])
    (resolveTargets inventory ["dev-util/codex-as-mcp"])
  assertEq
    "bare"
    (Right [key])
    (resolveTargets inventory ["codex-as-mcp"])
  case resolveTargets inventory ["2026.2.2.1"] of
    Left [UnknownPackage "2026.2.2.1"] -> pure ()
    other -> do
      hPutStrLn stderr $ "codex-as-mcp version token: " <> show other
      exitFailure
  case resolveTargets inventory ["codex-as-mcp-2026.2.2.1"] of
    Left [UnknownPackage "codex-as-mcp-2026.2.2.1"] -> pure ()
    other -> do
      hPutStrLn stderr $ "codex-as-mcp pv token: " <> show other
      exitFailure

testCmakeLanguageServerPolicy :: IO ()
testCmakeLanguageServerPolicy = do
  let key = PackageKey "dev-util/cmake-language-server"
      tech = DepsAndAssets (Pdm Nothing)
  case lookupPolicy key of
    Just (PackagePolicy (GitHub "regen100" "cmake-language-server" "v") gotTech [] [])
      | gotTech == tech ->
          pure ()
    other -> do
      hPutStrLn stderr $ "cmake-language-server technique: " <> show other
      exitFailure
  assertEq
    "cmake-language-server source"
    (Just (GitHub "regen100" "cmake-language-server" "v"))
    (resolveSource key)
  assertEq "cmake-language-server arches" [] (lookupArches key)
  assertTrue "cmake-language-server publishes assets" (techniqueNeedsAssets tech)
  let entry =
        PackageEntry
          { peKey = key,
            pePN = "cmake-language-server",
            peLocal = parseEbuildVersion "0.1.10",
            pePath = "/overlay/dev-util/cmake-language-server/cmake-language-server-0.1.10.ebuild"
          }
      inventory = [peKey entry]
  assertEq
    "qualified"
    (Right [key])
    (resolveTargets inventory ["dev-util/cmake-language-server"])
  assertEq
    "bare"
    (Right [key])
    (resolveTargets inventory ["cmake-language-server"])
  case resolveTargets inventory ["0.1.10"] of
    Left [UnknownPackage "0.1.10"] -> pure ()
    other -> do
      hPutStrLn stderr $ "cmake-language-server version token: " <> show other
      exitFailure
  case resolveTargets inventory ["cmake-language-server-0.1.10"] of
    Left [UnknownPackage "cmake-language-server-0.1.10"] -> pure ()
    other -> do
      hPutStrLn stderr $ "cmake-language-server pv token: " <> show other
      exitFailure

testStripAndParseVPrefix :: IO ()
testStripAndParseVPrefix = do
  assertEq
    "bare numeric tag"
    (Right (parseEbuildVersion "2026.2.2.1"))
    (stripAndParse "v" "2026.2.2.1")
  assertEq
    "v prefix tag"
    (Right (parseEbuildVersion "2026.6.29.1"))
    (stripAndParse "v" "v2026.6.29.1")
  assertEq
    "v0.1.10"
    (Right (parseEbuildVersion "0.1.10"))
    (stripAndParse "v" "v0.1.10")
  assertEq
    "v0.1.11"
    (Right (parseEbuildVersion "0.1.11"))
    (stripAndParse "v" "v0.1.11")
  case collateVersionTags (versionsFromTags "v" [("2026.2.2.1", Nothing), ("v2026.2.2.1", Nothing)]) of
    Left msg ->
      assertEq
        "collision"
        "git tags 2026.2.2.1 and v2026.2.2.1 parse to one PV 2026.2.2.1"
        msg
    Right other -> do
      hPutStrLn stderr $ "expected tag collision, got " <> show other
      exitFailure
  case collateVersionTags (versionsFromTags "v" [("v2026.6.29.1", Nothing), ("v2026.6.29.1", Nothing), ("latest", Nothing)]) of
    Right pairs ->
      assertEq
        "one raw tag"
        [(parseEbuildVersion "2026.6.29.1", "v2026.6.29.1")]
        pairs
    Left err -> do
      hPutStrLn stderr $ "collate failed: " <> T.unpack err
      exitFailure

testResolveMapOnly :: IO ()
testResolveMapOnly = do
  assertEq
    "dolt source"
    (Just (GitHub "dolthub" "dolt" "v"))
    (resolveSource (PackageKey "dev-db/dolt"))
  assertEq
    "unknown"
    Nothing
    (resolveSource (PackageKey "no/such"))

------------------------------------------------------------------------
-- Check pipeline
------------------------------------------------------------------------

testGroupNewest :: IO ()
testGroupNewest = do
  let ebuilds =
        [ Ebuild "dev-lang" "haskell" "9.4.5" "/tmp/haskell-9.4.5.ebuild",
          Ebuild "dev-lang" "haskell" "9.6.1" "/tmp/haskell-9.6.1.ebuild",
          Ebuild "app-editors" "vim" "9.0.1234" "/tmp/vim.ebuild"
        ]
      grouped = groupNewest ebuilds
      keys = sort (map (T.unpack . packageKeyText . peKey) grouped)
  assertEq "keys" ["app-editors/vim", "dev-lang/haskell"] keys
  case [e | e <- grouped, peKey e == PackageKey "dev-lang/haskell"] of
    (haskell : _) -> do
      assertEq "newest haskell" (Numeric [9, 6, 1] Nothing) (peLocal haskell)
      assertEq "path" "/tmp/haskell-9.6.1.ebuild" (pePath haskell)
    [] -> do
      hPutStrLn stderr "missing haskell group"
      exitFailure

-- | Drive real 'checkPackage' (resolveSource + statusFromCompare) for each status.
testCheckPackageProductStatuses :: IO ()
testCheckPackageProductStatuses = do
  let mk cat pn ver =
        PackageEntry
          { peKey = mkPackageKey cat pn,
            pePN = pn,
            peLocal = parseEbuildVersion ver,
            pePath = "/tmp/" <> T.unpack pn <> ".ebuild"
          }
      fetchOutdated _ = pure (Right (parseEbuildVersion "2.1.10"))
      fetchOk _ = pure (Right (parseEbuildVersion "1.0.0"))
      fetchAhead _ = pure (Right (parseEbuildVersion "1.5.0"))
      fetchFail _ = pure (Left "network down")
      fetchUnused _ = pure (Left "should not fetch")
  (cache, _) <- openCheckCache CacheDisabled False "/tmp"
  outdated <- withEbuildOf (mk "dev-lang" "deno-bin" "2.1.6") "-* ~amd64 ~arm64" (\e -> check (fetching fetchOutdated) cache e [])
  ok <- withEbuildOf (mk "dev-lang" "deno-bin" "1.0.0") "-* ~amd64 ~arm64" (\e -> check (fetching fetchOk) cache e [])
  ahead <- check (fetching fetchAhead) cache (mk "dev-lang" "bun-bin" "2.0.0") []
  unconf <- check fetchUnused cache (mk "dev-lang" "haskell" "9.6.1") []
  err <- check fetchFail cache (mk "dev-lang" "deno-bin" "1.0.0") []
  let statuses = map reportStatus [outdated, ok, ahead, unconf, err]
  assertTrue "has outdated" (any isOutdated statuses)
  assertTrue "has ok" (any isOk statuses)
  assertTrue "has ahead" (any isAhead statuses)
  assertTrue "has unconfigured" (Unconfigured `elem` statuses)
  assertTrue "has error" (any isErr statuses)
  where
    check = checkPackage everyArchitectureStays
    isOutdated (Outdated _) = True
    isOutdated _ = False
    isOk (Ok _) = True
    isOk _ = False
    isAhead (Ahead _ _) = True
    isAhead _ = False
    isErr (FetchError _) = True
    isErr _ = False

testStatusFromCompare :: IO ()
testStatusFromCompare = do
  let local = parseEbuildVersion "1.0.0"
      newer = parseEbuildVersion "1.1.0"
      older = parseEbuildVersion "0.9.0"
      raw = parseEbuildVersion "not-a-version"
  case statusFromCompare local newer of
    Outdated [OutdatedLine {olFrom = from, olTo = to}] -> do
      assertEq "outdated from" local from
      assertEq "outdated to" newer to
    other -> do
      hPutStrLn stderr $ "expected Outdated, got " <> show other
      exitFailure
  case statusFromCompare local local of
    Ok v -> assertEq "ok local" local v
    other -> do
      hPutStrLn stderr $ "expected Ok, got " <> show other
      exitFailure
  case statusFromCompare local older of
    Ahead a b -> do
      assertEq "ahead local" local a
      assertEq "ahead remote" older b
    other -> do
      hPutStrLn stderr $ "expected Ahead, got " <> show other
      exitFailure
  case statusFromCompare local raw of
    FetchError msg ->
      assertTrue "incomparable message" ("incomparable" `T.isInfixOf` msg)
    other -> do
      hPutStrLn stderr $ "expected FetchError, got " <> show other
      exitFailure

testGroupByPackage :: IO ()
testGroupByPackage = do
  let ebuilds =
        [ Ebuild "dev-lang" "haskell" "9.4.5" "/tmp/haskell-9.4.5.ebuild",
          Ebuild "dev-lang" "haskell" "9.6.1" "/tmp/haskell-9.6.1.ebuild",
          Ebuild "app-editors" "vim" "9.0.1234" "/tmp/vim.ebuild"
        ]
      byPkg = groupByPackage ebuilds
      haskellKey = PackageKey "dev-lang/haskell"
      vimKey = PackageKey "app-editors/vim"
  assertEq "two packages" 2 (Map.size byPkg)
  case Map.lookup haskellKey byPkg of
    Just hs -> assertEq "haskell count" 2 (length hs)
    Nothing -> do
      hPutStrLn stderr "missing haskell group"
      exitFailure
  case Map.lookup vimKey byPkg of
    Just vs -> assertEq "vim count" 1 (length vs)
    Nothing -> do
      hPutStrLn stderr "missing vim group"
      exitFailure
  -- groupNewest keeps newest PV per package (covers pure edges with revisions).
  let withRev =
        [ Ebuild "dev-util" "pkg" "1.0" "/tmp/pkg-1.0.ebuild",
          Ebuild "dev-util" "pkg" "1.0-r1" "/tmp/pkg-1.0-r1.ebuild",
          Ebuild "dev-util" "pkg" "1.0-r2" "/tmp/pkg-1.0-r2.ebuild"
        ]
  case groupNewest withRev of
    [entry] -> do
      assertEq "newest rev key" (PackageKey "dev-util/pkg") (peKey entry)
      assertEq "newest rev" (Numeric [1, 0] (Just 2)) (peLocal entry)
      assertEq "newest path" "/tmp/pkg-1.0-r2.ebuild" (pePath entry)
    other -> do
      hPutStrLn stderr $ "expected one groupNewest entry, got " <> show other
      exitFailure

noRequest :: HttpLbs
noRequest _ = pure (Left "unexpected request")

testFetchHttpWrongSource :: IO ()
testFetchHttpWrongSource = do
  err <- fetchHttpWithHttp noRequest (Npm "left-pad")
  case err of
    Left msg -> assertTrue "not Http source" ("not an Http source" `T.isInfixOf` msg)
    Right v -> do
      hPutStrLn stderr $ "expected Left, got Right " <> show v
      exitFailure
  errGh <- fetchHttpWithHttp noRequest (GitHub "o" "r" "v")
  case errGh of
    Left msg -> assertTrue "github not http" ("not an Http source" `T.isInfixOf` msg)
    Right v -> do
      hPutStrLn stderr $ "expected Left, got Right " <> show v
      exitFailure

testFetchHttpWithFake :: IO ()
testFetchHttpWithFake = do
  let httpOk _ = pure (Right (fakeResponse 200 "1.2.3\n"))
      httpEmpty _ = pure (Right (fakeResponse 200 "  \n"))
      http404 _ = pure (Right (fakeResponse 404 "missing"))
      httpNet _ = pure (Left "timeout")
  ver <- assertRight "http ok" =<< fetchHttpWithHttp httpOk (Http "https://example.com/v" Nothing)
  assertEq "parsed version" (parseEbuildVersion "1.2.3") ver
  errEmpty <-
    assertLeft "empty body"
      =<< fetchHttpWithHttp httpEmpty (Http "https://example.com/v" Nothing)
  assertTrue "empty msg" ("empty version body" `T.isInfixOf` errEmpty)
  err404 <-
    assertLeft "404"
      =<< fetchHttpWithHttp http404 (Http "https://example.com/v" Nothing)
  assertTrue "http 404" ("HTTP 404" `T.isInfixOf` err404)
  errNet <-
    assertLeft "net"
      =<< fetchHttpWithHttp httpNet (Http "https://example.com/v" Nothing)
  assertEq "timeout" "timeout" errNet
  -- primary fails (500), fallback succeeds
  nRef <- newIORef (0 :: Int)
  let httpSeq _ = do
        n <- atomicModifyIORef' nRef (\i -> (i + 1, i))
        pure $
          Right $
            if n == 0
              then fakeResponse 500 "primary fail"
              else fakeResponse 200 "3.1.0"
  verFb <-
    assertRight "fallback"
      =<< fetchHttpWithHttp
        httpSeq
        (Http "https://example.com/primary" (Just "https://example.com/fallback"))
  assertEq "fallback ver" (parseEbuildVersion "3.1.0") verFb
  -- primary fails and no fallback
  let httpOnce _ = pure (Right (fakeResponse 500 "only"))
  errOnly <-
    assertLeft "no fallback"
      =<< fetchHttpWithHttp httpOnce (Http "https://example.com/v" Nothing)
  assertTrue "500" ("HTTP 500" `T.isInfixOf` errOnly)

testFetchHttpJsonWithFake :: IO ()
testFetchHttpJsonWithFake = do
  let body =
        "{\"version\":\"0.61.0\",\"commitSha\":\"47a9d1df3a7d37aaa53d206ab2d1f9159a336223\"}"
      http _ = pure (Right (fakeResponse 200 body))
      src = HttpJson [Feed Nothing "https://example.com/feed"] "version"
  ver <- assertRight "httpjson" =<< fetchHttpJsonWithHttp http src
  assertEq "pv" (fetched (parseEbuildVersion "0.61.0")) ver
  plain <-
    assertRight "plain http"
      =<< fetchHttpWithHttp http (Http "https://example.com/feed" Nothing)
  assertTrue "plain body is not PV 0.61.0" (plain /= parseEbuildVersion "0.61.0")
  let httpMissing _ = pure (Right (fakeResponse 200 "{\"commitSha\":\"abc\"}"))
      httpArray _ = pure (Right (fakeResponse 200 "[]"))
      httpNum _ = pure (Right (fakeResponse 200 "{\"version\":1}"))
      httpText _ = pure (Right (fakeResponse 200 "{\"version\":\"nope\"}"))
  errMiss <- assertLeft "missing" =<< fetchHttpJsonWithHttp httpMissing src
  assertTrue "missing field" ("missing field" `T.isInfixOf` errMiss)
  errArr <- assertLeft "array" =<< fetchHttpJsonWithHttp httpArray src
  assertTrue "not object" ("not a JSON object" `T.isInfixOf` errArr)
  errNum <- assertLeft "number" =<< fetchHttpJsonWithHttp httpNum src
  assertTrue "number is not a version" ("not a version string" `T.isInfixOf` errNum)
  errText <- assertLeft "text" =<< fetchHttpJsonWithHttp httpText src
  assertTrue "text is not a version" ("not a version string" `T.isInfixOf` errText)

testFetchGrokBotFeedsAgree :: IO ()
testFetchGrokBotFeedsAgree = do
  let key = PackageKey "dev-util/grok-bot-bin"
  src <- case lookupHardcoded key of
    Just s@HttpJson {} -> pure s
    other -> do
      hPutStrLn stderr $ "expected grok-bot HttpJson, got " <> show other
      exitFailure
  let http bodies req =
        let p = path req
            body
              | "linux-arm64" `BSC.isInfixOf` p = snd bodies
              | "linux-x64" `BSC.isInfixOf` p = fst bodies
              | otherwise = "{}"
         in pure (Right (fakeResponse 200 body))
      json v = "{\"version\":\"" <> v <> "\",\"commitSha\":\"abc\"}"
  ver <-
    assertRight "agree"
      =<< fetchHttpJsonWithHttp (http (json "0.62.0", json "0.62.0")) src
  assertEq "shared pv" (fetched (parseEbuildVersion "0.62.0")) ver
  let fetches label bodies expected =
        assertEq label expected =<< assertRight label =<< fetchHttpJsonWithHttp (http bodies) src
  fetches "arm64 is behind" (json "0.62.0", json "0.61.0") (heldAt "0.61.0" "0.62.0" "0.61.0")
  fetches "amd64 is behind" (json "0.61.0", json "0.62.0") (heldAt "0.61.0" "0.61.0" "0.62.0")
  fetches "numbers are not compared as text" (json "0.9.0", json "0.10.0") (heldAt "0.9.0" "0.9.0" "0.10.0")
  let oneDown req
        | "linux-arm64" `BSC.isInfixOf` path req = pure (Right (fakeResponse 503 "down"))
        | otherwise = pure (Right (fakeResponse 200 (json "0.62.0")))
  down <- assertLeft "one feed fails" =<< fetchHttpJsonWithHttp oneDown src
  assertTrue ("names the status: " <> T.unpack down) ("HTTP 503" `T.isInfixOf` down)

testRenamedArchitectures :: IO ()
testRenamedArchitectures = do
  let listed = Map.fromList [(key, policyArches policy) | (key, policy) <- Map.toList hardcodedPolicies, policyTechnique policy == GitMvAndManifest]
      own = Map.fromList [(PackageKey "net-analyzer/witen-warden-bin", ["amd64"]), (PackageKey "dev-lisp/qlot", ["amd64", "ppc", "ppc64", "riscv", "sparc", "x86", "x64-macos"])]
  assertTrue "there are such packages" (Map.size listed > Map.size own)
  assertEq "lists" (Map.union own (["amd64", "arm64"] <$ listed)) listed

-- | A version that waits, with the newest one of amd64 and of arm64.
heldAt :: T.Text -> T.Text -> T.Text -> Fetched
heldAt common amd64 arm64 =
  Fetched (parseEbuildVersion common) [("amd64", parseEbuildVersion amd64), ("arm64", parseEbuildVersion arm64)]

-- | Kiro IDE names its version in another field than the other JSON feeds.
testFetchKiroIdeFeeds :: IO ()
testFetchKiroIdeFeeds = do
  src <- maybe (fail "kiro-ide-bin has no source") pure (lookupHardcoded (PackageKey "dev-util/kiro-ide-bin"))
  let doc v = "{\"currentRelease\":" <> v <> "}"
      serve x64 arm req = pure (Right (if "linux-arm64" `BSC.isInfixOf` path req then arm else x64))
      ok = fakeResponse 200 . doc
      good = ok "\"1.4.10\""
      failing label arm expected = do
        err <- assertLeft label =<< fetchHttpJsonWithHttp (serve good arm) src
        assertTrue (label <> ": " <> T.unpack err) (expected `T.isInfixOf` err)
  same <- assertRight "same" =<< fetchHttpJsonWithHttp (serve good good) src
  assertEq "both have it" (fetched (parseEbuildVersion "1.4.10")) same
  behind <- assertRight "behind" =<< fetchHttpJsonWithHttp (serve good (ok "\"1.4.5\"")) src
  assertEq "arm64 is behind" (heldAt "1.4.5" "1.4.10" "1.4.5") behind
  failing "no document" (fakeResponse 404 "") "HTTP 404"
  failing "not an object" (fakeResponse 200 "[]") "not a JSON object"
  failing "no field" (fakeResponse 200 "{\"version\":\"1.4.10\"}") "missing field"
  failing "not a string" (ok "1") "not a version string"
  failing "not a version" (ok "\"latest\"") "not a version string"

-- | An apt index with one entry per (package, version).
aptIndex :: [(T.Text, T.Text)] -> T.Text
aptIndex entries =
  T.intercalate
    "\n"
    [ T.unlines
        [ "Package: " <> package,
          "Version: " <> version,
          "Architecture: amd64",
          "Filename: pool/main/c/" <> package <> "/" <> package <> "_" <> version <> "_amd64.deb"
        ]
    | (package, version) <- entries
    ]

claudeIndex :: [T.Text] -> T.Text
claudeIndex = aptIndex . map ("claude-desktop",)

testAptIndexVersions :: IO ()
testAptIndexVersions = do
  let listed = aptIndexVersions "claude-desktop"
      pvs = map parseEbuildVersion
  assertEq "every entry, in the index's order" (pvs ["19.56994.1", "19.39161.8"]) (listed (claudeIndex ["19.56994.1", "19.39161.8"]))
  assertEq
    "another package has a higher version"
    (pvs ["20.3155.2"])
    (listed (aptIndex [("claude-desktop-beta", "21.0.0"), ("claude-desktop", "20.3155.2"), ("other", "99.1")]))
  assertEq
    "a version that is not a numeric PV is skipped"
    (pvs ["20.3155.1"])
    (listed (claudeIndex ["20.3156.0~rc1", "1:20.3156.0", "20.3156.0-1", "20.3156.0-r1", "20.3155.1"]))
  assertEq
    "continuation lines are not fields"
    (pvs ["20.3155.1"])
    ( listed
        ( T.unlines
            [ "Package: claude-desktop",
              "Description: the app",
              " Version: 99.0.0",
              "\tPackage: other",
              " .",
              " Package: other",
              "Version: 20.3155.1"
            ]
        )
    )
  assertEq
    "blank lines around entries and carriage returns"
    (pvs ["1.2", "1.3"])
    (listed "\n\nPackage: claude-desktop\r\nVersion: 1.2\r\n\r\n \n\nVersion: 1.3\nPackage: claude-desktop\n\n")
  assertEq "an entry without a version" [] (listed "Package: claude-desktop\n\nVersion: 1.2\n")
  assertEq "a page" [] (listed "<!DOCTYPE html>\n<html><body>Package: claude-desktop</body></html>\n")

testAptIndexNewestCommon :: IO ()
testAptIndexNewestCommon = do
  let newest = newestCommonVersion . map (aptIndexVersions "claude-desktop" . claudeIndex)
      is label expected = assertEq label (parseEbuildVersion <$> expected) . newest
  is "both list the newest" (Just "20.3155.2") [["20.3155.1", "20.3155.2"], ["20.3155.1", "20.3155.2"]]
  is "one architecture is behind" (Just "20.3155.2") [["20.3155.2", "20.3156.0"], ["20.3155.1", "20.3155.2"]]
  is "the other architecture is behind" (Just "20.3155.2") [["20.3155.1", "20.3155.2"], ["20.3155.2", "20.3156.0"]]
  is "a backport is the last entry" (Just "19.56994.1") [["19.56994.1", "19.39161.8"], ["19.56994.1", "19.39161.8"]]
  is "numbers are not compared as text" (Just "20.10.0") [["20.9.0", "20.10.0"], ["20.10.0", "20.9.0"]]
  is "one index" (Just "2.0") [["1.0", "2.0"]]
  is "nothing in common" Nothing [["20.3155.1"], ["20.3155.2"]]
  is "no index" Nothing []

testFetchAptIndex :: IO ()
testFetchAptIndex = do
  let amd64 = "https://example.com/dists/stable/main/binary-amd64/Packages"
      arm64 = "https://example.com/dists/stable/main/binary-arm64/Packages"
      src = AptIndex "claude-desktop" [Feed (Just "amd64") amd64, Feed (Just "arm64") arm64]
      index = fakeResponse 200 . L8.fromStrict . encodeUtf8 . claudeIndex
      serve amd arm req = pure (Right (if "binary-arm64" `BSC.isInfixOf` path req then arm else amd))
      good = index ["20.3155.1", "20.3155.2"]
      failsWith label expected http = do
        err <- assertLeft label =<< fetchAptIndexWithHttp http src
        for_ expected $ \part -> assertTrue (label <> " says " <> T.unpack part <> ": " <> T.unpack err) (part `T.isInfixOf` err)
  version <- assertRight "two good indexes" =<< fetchAptIndexWithHttp (serve good good) src
  assertEq "newest" (fetched (parseEbuildVersion "20.3155.2")) version
  late <- assertRight "arm64 is late" =<< fetchAptIndexWithHttp (serve (index ["20.3155.2", "20.3156.0"]) good) src
  assertEq "newest common" (heldAt "20.3155.2" "20.3156.0" "20.3155.2") late
  ahead <- assertRight "amd64 is late" =<< fetchAptIndexWithHttp (serve good (index ["20.3155.2", "20.3156.0"])) src
  assertEq "the other way round" (heldAt "20.3155.2" "20.3155.2" "20.3156.0") ahead
  failsWith "arm64 is down" ["HTTP 503", arm64] (serve good (fakeResponse 503 "down"))
  failsWith "arm64 is a page" [arm64] (serve good (fakeResponse 200 "<!DOCTYPE html><html></html>"))
  failsWith "amd64 is a page" [amd64] (serve (fakeResponse 200 "<!DOCTYPE html><html></html>") good)
  failsWith "no version in common" ["claude-desktop", "common to all"] (serve good (index ["20.3155.3"]))
  noUrl <- assertLeft "no URL" =<< fetchAptIndexWithHttp noRequest (AptIndex "claude-desktop" [])
  assertTrue "no URL" ("no index URL" `T.isInfixOf` noUrl)
  other <- assertLeft "wrong source" =<< fetchAptIndexWithHttp noRequest (Npm "x")
  assertTrue "wrong source" ("not an AptIndex source" `T.isInfixOf` other)

testFetchNpmWrongSource :: IO ()
testFetchNpmWrongSource = do
  err <- fetchNpmWithHttp noRequest (Http "https://example.com/version" Nothing)
  case err of
    Left msg -> assertTrue "not Npm source" ("not an Npm source" `T.isInfixOf` msg)
    Right v -> do
      hPutStrLn stderr $ "expected Left, got Right " <> show v
      exitFailure
  errGh <- fetchNpmWithHttp noRequest (GitHub "o" "r" "v")
  case errGh of
    Left msg -> assertTrue "github not npm" ("not an Npm source" `T.isInfixOf` msg)
    Right v -> do
      hPutStrLn stderr $ "expected Left, got Right " <> show v
      exitFailure

testFetchNpmWithFake :: IO ()
testFetchNpmWithFake = do
  let httpOk _ = pure (Right (fakeResponse 200 "{\"version\":\"4.5.6\"}"))
      httpBadJson _ = pure (Right (fakeResponse 200 "{nope"))
      httpNoVer _ = pure (Right (fakeResponse 200 "{\"name\":\"x\"}"))
      http404 _ = pure (Right (fakeResponse 404 "{}"))
      httpNet _ = pure (Left "npm net")
  ver <- assertRight "npm ok" =<< fetchNpmWithHttp httpOk (Npm "left-pad")
  assertEq "npm ver" (parseEbuildVersion "4.5.6") ver
  errJson <- assertLeft "bad json" =<< fetchNpmWithHttp httpBadJson (Npm "pkg")
  assertTrue "json err" (not (T.null errJson))
  errField <- assertLeft "no version" =<< fetchNpmWithHttp httpNoVer (Npm "pkg")
  assertTrue "version field" ("version field" `T.isInfixOf` errField)
  err404 <- assertLeft "404" =<< fetchNpmWithHttp http404 (Npm "pkg")
  assertTrue "http" ("HTTP 404" `T.isInfixOf` err404)
  errNet <- assertLeft "net" =<< fetchNpmWithHttp httpNet (Npm "pkg")
  assertEq "net" "npm net" errNet

------------------------------------------------------------------------
-- Update.GitHub Fake-HTTP (registry-http-fakes)
------------------------------------------------------------------------

testFetchGitHubWithFake :: IO ()
testFetchGitHubWithFake = do
  -- Latest release success
  let httpRelease _ =
        pure (Right (fakeResponse 200 "{\"tag_name\":\"v2.1.0\"}"))
  verRel <-
    assertRight "release ok"
      =<< fetchGitHubWithHttpLbs httpRelease Nothing (GitHub "o" "r" "v")
  assertEq "release ver" (parseEbuildVersion "2.1.0") verRel

  -- Release fails → max tag fallback
  let httpFallback req =
        pure $
          Right $
            if "releases" `BSC.isInfixOf` path req
              then fakeResponse 404 "missing"
              else
                fakeResponse
                  200
                  "[{\"name\":\"v1.0.0\"},{\"name\":\"v1.2.0\"},{\"name\":\"other\"}]"
  verFb <-
    assertRight "tag fallback"
      =<< fetchGitHubWithHttpLbs httpFallback Nothing (GitHub "o" "r" "v")
  assertEq "max tag" (parseEbuildVersion "1.2.0") verFb

  -- Non-GitHub source
  errSrc <-
    assertLeft "not github"
      =<< fetchGitHubWithHttpLbs (\_ -> pure (Right (fakeResponse 200 "{}"))) Nothing (Npm "pkg")
  assertTrue "not github msg" ("not a GitHub source" `T.isInfixOf` errSrc)

  -- HTTP error on release and tags
  let http500 _ = pure (Right (fakeResponse 500 "boom"))
  err500 <-
    assertLeft "http 500"
      =<< fetchGitHubWithHttpLbs http500 Nothing (GitHub "o" "r" "v")
  assertTrue "500 msg" ("HTTP 500" `T.isInfixOf` err500)

  -- Network error on release; tags also fail
  let httpNet _ = pure (Left "gh net")
  errNet <-
    assertLeft "net"
      =<< fetchGitHubWithHttpLbs httpNet Nothing (GitHub "o" "r" "v")
  assertEq "net" "gh net" errNet

  -- Bad JSON on release → tags path with bad JSON
  let httpBad _ = pure (Right (fakeResponse 200 "{nope"))
  errBad <-
    assertLeft "bad json"
      =<< fetchGitHubWithHttpLbs httpBad Nothing (GitHub "o" "r" "v")
  assertTrue "decode err" (not (T.null errBad))

  -- Release 404, tags empty comparable set
  let httpNoTags req =
        pure $
          Right $
            if "releases" `BSC.isInfixOf` path req
              then fakeResponse 404 ""
              else fakeResponse 200 "[{\"name\":\"unrelated\"}]"
  errNo <-
    assertLeft "no tags"
      =<< fetchGitHubWithHttpLbs httpNoTags Nothing (GitHub "o" "r" "v")
  assertTrue "no comparable" ("no comparable tags" `T.isInfixOf` errNo)

testListGitHubVersionsWithFake :: IO ()
testListGitHubVersionsWithFake = do
  let httpOk _ =
        pure
          ( Right
              ( fakeResponse
                  200
                  "[{\"name\":\"v1.0.0\"},{\"name\":\"v2.0.0\"},{\"name\":\"skip-me\"}]"
              )
          )
  vers <-
    assertRight "list ok"
      =<< listGitHubVersionsWithHttpLbs httpOk Nothing (GitHub "o" "r" "v")
  assertEq
    "newest first"
    [parseEbuildVersion "2.0.0", parseEbuildVersion "1.0.0"]
    (map upVersion vers)

  -- Non-GitHub
  errSrc <-
    assertLeft "not github"
      =<< listGitHubVersionsWithHttpLbs
        (\_ -> pure (Right (fakeResponse 200 "[]")))
        Nothing
        (Http "https://example.com/v" Nothing)
  assertTrue "not github msg" ("not a GitHub source" `T.isInfixOf` errSrc)

  -- HTTP error
  let http404 _ = pure (Right (fakeResponse 404 "no"))
  err404 <-
    assertLeft "404"
      =<< listGitHubVersionsWithHttpLbs http404 Nothing (GitHub "o" "r" "v")
  assertTrue "http 404" ("HTTP 404" `T.isInfixOf` err404)

  -- Network
  let httpNet _ = pure (Left "list net")
  errNet <-
    assertLeft "net"
      =<< listGitHubVersionsWithHttpLbs httpNet Nothing (GitHub "o" "r" "v")
  assertEq "net" "list net" errNet

  -- Bad JSON / parse failure
  let httpBad _ = pure (Right (fakeResponse 200 "{\"not\":\"array\"}"))
  errBad <-
    assertLeft "bad"
      =<< listGitHubVersionsWithHttpLbs httpBad Nothing (GitHub "o" "r" "v")
  assertTrue "parse tags" ("could not parse tags list" `T.isInfixOf` errBad)

testListGitHubVersionsPagination :: IO ()
testListGitHubVersionsPagination = do
  pagesRef <- newIORef ([] :: [BSC.ByteString])
  let -- Full page (100 tags) then short page (1 tag)
      page1Tags =
        "["
          <> T.intercalate
            ","
            [ "{\"name\":\"v0.0." <> T.pack (show n) <> "\"}"
            | n <- [1 :: Int .. 100]
            ]
          <> "]"
      page2Tags = "[{\"name\":\"v9.9.9\"}]"
      httpPages req = do
        let qs = queryString req
        atomicModifyIORef' pagesRef (\xs -> (xs <> [qs], ()))
        pure $
          Right $
            if "page=2" `BSC.isInfixOf` qs
              then fakeResponse 200 (L8.pack (T.unpack page2Tags))
              else fakeResponse 200 (L8.pack (T.unpack page1Tags))
  vers <-
    assertRight "paginate"
      =<< listGitHubVersionsWithHttpLbs httpPages Nothing (GitHub "o" "r" "v")
  pages <- readIORef pagesRef
  assertEq "two pages requested" 2 (length pages)
  assertTrue "page1 query" (any ("page=1" `BSC.isInfixOf`) pages)
  assertTrue "page2 query" (any ("page=2" `BSC.isInfixOf`) pages)
  -- Newest-first: v9.9.9 first
  case vers of
    (newest : _) -> assertEq "newest is 9.9.9" (parseEbuildVersion "9.9.9") (upVersion newest)
    [] -> assertTrue "expected versions" False
  assertEq "101 versions" 101 (length vers)

testGitHubAuthHeader :: IO ()
testGitHubAuthHeader = do
  -- With token
  hasBearerRef <- newIORef False
  let httpTok req = do
        let hasBearer =
              any
                ( \(k, v) ->
                    k == "Authorization" && "Bearer secret-token" `BSC.isInfixOf` v
                )
                (requestHeaders req)
        when hasBearer $ writeIORef hasBearerRef True
        pure (Right (fakeResponse 200 "{\"tag_name\":\"v1.0.0\"}"))
  void $
    assertRight "with token"
      =<< fetchGitHubWithHttpLbs httpTok (Just "secret-token") (GitHub "o" "r" "v")
  hasBearer <- readIORef hasBearerRef
  assertTrue "has bearer" hasBearer

  -- Without token / empty token: no Authorization
  noAuthRef <- newIORef True
  let httpNo req = do
        let hasAuth = any (\(k, _) -> k == "Authorization") (requestHeaders req)
        when hasAuth $ writeIORef noAuthRef False
        pure (Right (fakeResponse 200 "{\"tag_name\":\"v1.0.0\"}"))
  void $
    assertRight "no token"
      =<< fetchGitHubWithHttpLbs httpNo Nothing (GitHub "o" "r" "v")
  void $
    assertRight "empty token"
      =<< fetchGitHubWithHttpLbs httpNo (Just "") (GitHub "o" "r" "v")
  noAuth <- readIORef noAuthRef
  assertTrue "no Authorization header" noAuth

------------------------------------------------------------------------
-- Update.Npm.Cache registry Fake-HTTP
------------------------------------------------------------------------

testListNpmVersionsWithFake :: IO ()
testListNpmVersionsWithFake = do
  let packument =
        "{\"versions\":{\"1.0.0\":{},\"2.0.0\":{},\"1.5.0\":{}}}"
      httpOk _ = pure (Right (fakeResponse 200 packument))
  vers <- assertRight "list ok" =<< listNpmVersionsHttpLbs httpOk "left-pad"
  assertEq
    "newest first"
    [ parseEbuildVersion "2.0.0",
      parseEbuildVersion "1.5.0",
      parseEbuildVersion "1.0.0"
    ]
    vers

  let http404 _ = pure (Right (fakeResponse 404 "{}"))
  err404 <- assertLeft "404" =<< listNpmVersionsHttpLbs http404 "missing"
  assertTrue "http 404" ("HTTP 404" `T.isInfixOf` err404)

  let httpBad _ = pure (Right (fakeResponse 200 "{nope"))
  errBad <- assertLeft "bad json" =<< listNpmVersionsHttpLbs httpBad "pkg"
  assertTrue "decode" (not (T.null errBad))

  let httpNoVers _ = pure (Right (fakeResponse 200 "{\"name\":\"x\"}"))
  errField <- assertLeft "no versions" =<< listNpmVersionsHttpLbs httpNoVers "pkg"
  assertTrue "parse versions" ("could not parse npm versions" `T.isInfixOf` errField)

  let httpNet _ = pure (Left "npm list net")
  errNet <- assertLeft "net" =<< listNpmVersionsHttpLbs httpNet "pkg"
  assertEq "net" "npm list net" errNet

testFetchNpmEnginesWithFake :: IO ()
testFetchNpmEnginesWithFake = do
  let httpOk _ =
        pure
          ( Right
              ( fakeResponse
                  200
                  "{\"engines\":{\"node\":\">=20.19.0\"}}"
              )
          )
  eng <-
    assertRight "engines ok"
      =<< fetchNpmEnginesNodeHttpLbs httpOk "pkg" "1.0.0"
  assertEq "min node" (EnginesMinimum "20.19.0") eng

  let probe body = fetchNpmEnginesNodeHttpLbs (\_ -> pure (Right (fakeResponse 200 body))) "pkg" "1.0.0"
  for_ ["{\"name\":\"pkg\"}", "{\"engines\":{\"npm\":\"10\"}}", "{\"engines\":[]}", "{\"engines\":null}"] $ \body ->
    assertEq ("omitted: " <> show body) (Right EnginesOmitted) =<< probe body
  assertEq "a value without a minimum" (Right (EnginesUnreadable "cannot read engines.node \"*\"")) =<< probe "{\"engines\":{\"node\":\"*\"}}"
  assertEq "a value that is no text" (Right (EnginesUnreadable "cannot read engines.node \"[18]\"")) =<< probe "{\"engines\":{\"node\":[18]}}"

  let http503 _ = pure (Right (fakeResponse 503 ""))
  err503 <- assertLeft "503" =<< fetchNpmEnginesNodeHttpLbs http503 "pkg" "9.9.9"
  assertTrue "http 503" ("HTTP 503" `T.isInfixOf` err503)

  let http404 _ = pure (Right (fakeResponse 404 "{}"))
  err404 <-
    assertLeft "404"
      =<< fetchNpmEnginesNodeHttpLbs http404 "pkg" "9.9.9"
  assertTrue "http 404" ("HTTP 404" `T.isInfixOf` err404)

  let httpNet _ = pure (Left "engines net")
  errNet <-
    assertLeft "net"
      =<< fetchNpmEnginesNodeHttpLbs httpNet "pkg" "1.0.0"
  assertEq "net" "engines net" errNet

  let httpBadJson _ = pure (Right (fakeResponse 200 "{"))
  errJson <-
    assertLeft "bad json"
      =<< fetchNpmEnginesNodeHttpLbs httpBadJson "pkg" "1.0.0"
  assertTrue "decode" (not (T.null errJson))

donorNode22 :: T.Text
donorNode22 =
  T.unlines
    [ "EAPI=8",
      "inherit npm",
      "",
      "BDEPEND=\">=net-libs/nodejs-22[npm]\"",
      "KEYWORDS=\"-* ~amd64\""
    ]

testNpmEnginesDonorFallback :: IO ()
testNpmEnginesDonorFallback = do
  let ver = "22"
  assertEq
    "omitted uses donor"
    (Right (Readable ver))
    (resolveNpmNodeRequirement EnginesOmitted (Just donorNode22))
  let cand =
        VersionCandidate
          { vcPV = parseEbuildVersion "1.13.1",
            vcGoReq = Just ver
          }
  assertEq
    "eligible under ceiling 22"
    (Just (parseEbuildVersion "1.13.1", "22"))
    (maxVersionUnder (parseEbuildVersion "22.22.2") [cand])
  errNoDonor <-
    assertLeft
      "no donor ebuild"
      (resolveNpmNodeRequirement EnginesOmitted Nothing)
  assertTrue "names nodejs atom" ("net-libs/nodejs" `T.isInfixOf` errNoDonor)
  errNoAtom <-
    assertLeft
      "donor without atom"
      (resolveNpmNodeRequirement EnginesOmitted (Just "DESCRIPTION=\"x\"\n"))
  assertTrue "names missing atom" ("net-libs/nodejs" `T.isInfixOf` errNoAtom)
  assertEq
    "unreadable ignores donor"
    (Right (Unreadable "cannot read it"))
    (resolveNpmNodeRequirement (EnginesUnreadable "cannot read it") (Just donorNode22))
  assertEq
    "present engines win"
    (Right (Readable "20.19.0"))
    (resolveNpmNodeRequirement (EnginesMinimum "20.19.0") (Just donorNode22))
  fixed <-
    assertRight
      "bdepend rewrite"
      (ensureNodejsBdepend ver donorNode22)
  assertEq "donor atom kept" (Right True) (nodejsBdependMatches "22" fixed)
  let depLines = [ln | ln <- T.lines fixed, "nodejs" `T.isInfixOf` ln]
  assertEq "single [npm]" 1 (sum (map (T.count "[npm]") depLines))
  assertTrue "no mangled use" (not ("[npm]npm]" `T.isInfixOf` fixed))

------------------------------------------------------------------------
-- Update.Go.ModFetch Fake-HTTP
------------------------------------------------------------------------

testFetchGoModAtTagWithFake :: IO ()
testFetchGoModAtTagWithFake = do
  let overHttp http token key' = filesOver http token >>= \files -> fetchGoModAtTag files key'
  let key =
        GoModKey
          { gmkOwner = "o",
            gmkRepo = "r",
            gmkTag = "v1.2.3",
            gmkSubdir = Nothing
          }
      keySub =
        key {gmkSubdir = Just "cmd/tool"}
      body = "module example.com/r\n\ngo 1.22.0\n"
      httpOk _ = pure (Right (fakeResponse 200 (L8.pack body)))
  got <- overHttp httpOk Nothing key
  assertEq "body" (FileBody (T.pack body)) got

  -- Subdir path is requested
  pathRef <- newIORef ("" :: BSC.ByteString)
  let httpSub req = do
        writeIORef pathRef (path req)
        pure (Right (fakeResponse 200 "module x\ngo 1.21\n"))
  void $ overHttp httpSub Nothing keySub
  p <- readIORef pathRef
  assertTrue "subdir in path" ("cmd/tool/go.mod" `BSC.isInfixOf` p)

  -- A missing file and a failed request are different results
  let http404 _ = pure (Right (fakeResponse 404 "missing"))
  missing <- overHttp http404 Nothing key
  assertEq "404" FileMissing missing
  let http503 _ = pure (Right (fakeResponse 503 "busy"))
      url = "https://raw.githubusercontent.com/o/r/v1.2.3/go.mod"
  busy <- overHttp http503 Nothing key
  assertEq "503" (FileFailed ("HTTP 503 from " <> url <> " (tag v1.2.3)")) busy
  let httpNet _ = pure (Left "gomod net")
  errNet <- overHttp httpNet Nothing key
  assertEq "net" (FileFailed "gomod net (tag v1.2.3)") errNet

  -- Token present / absent
  tokHdrs <- newIORef False
  noTokHdrs <- newIORef True
  let httpTok req = do
        let hasAuth =
              any
                ( \(k, v) ->
                    k == "Authorization" && "Bearer t0k" `BSC.isInfixOf` v
                )
                (requestHeaders req)
        writeIORef tokHdrs hasAuth
        pure (Right (fakeResponse 200 "go 1.20\n"))
      httpNoTok req = do
        let hasAuth = any (\(k, _) -> k == "Authorization") (requestHeaders req)
        when hasAuth $ writeIORef noTokHdrs False
        pure (Right (fakeResponse 200 "go 1.20\n"))
  void $ overHttp httpTok (Just "t0k") key
  void $ overHttp httpNoTok Nothing key
  void $ overHttp httpNoTok (Just "") key
  hasTok <- readIORef tokHdrs
  noTok <- readIORef noTokHdrs
  assertTrue "bearer set" hasTok
  assertTrue "no auth when absent" noTok

------------------------------------------------------------------------
-- Update.Types pure helpers
------------------------------------------------------------------------

testTypesHelperPredicates :: IO ()
testTypesHelperPredicates = do
  -- techniqueNeedsAssets
  assertTrue "deps go needs assets" (techniqueNeedsAssets (DepsAndAssets (Go Nothing)))
  assertTrue "deps npm needs assets" (techniqueNeedsAssets (DepsAndAssets NpmEco))
  assertTrue
    "deps cargo needs assets"
    (techniqueNeedsAssets (DepsAndAssets (Cargo Nothing Nothing CargoGitTag)))
  assertTrue "deps sbcl needs assets" (techniqueNeedsAssets (DepsAndAssets Sbcl))
  assertTrue "deps uv needs assets" (techniqueNeedsAssets (DepsAndAssets (Uv Nothing)))
  assertTrue "git-mv no assets" (not (techniqueNeedsAssets GitMvAndManifest))
  assertTrue "unsupported no assets" (not (techniqueNeedsAssets (Unsupported "why")))
  -- ecosystem predicates (positive + negative arms)
  assertTrue "is go" (ecosystemIsGo (Go (Just "subdir")))
  assertTrue "go not npm" (not (ecosystemIsNpm (Go Nothing)))
  assertTrue "is npm" (ecosystemIsNpm NpmEco)
  assertTrue "npm not go" (not (ecosystemIsGo NpmEco))
  assertTrue "is bun" (ecosystemIsBun Bun)
  assertTrue "bun not cargo" (not (ecosystemIsCargo Bun))
  assertTrue "is cargo" (ecosystemIsCargo (Cargo (Just "lock") (Just "pkg") CargoGitTag))
  assertTrue "cargo not bun" (not (ecosystemIsBun (Cargo Nothing Nothing CargoGitTag)))
  assertTrue "npm not bun" (not (ecosystemIsBun NpmEco))
  assertTrue "go not cargo" (not (ecosystemIsCargo (Go Nothing)))
  assertTrue "is sbcl" (ecosystemIsSbcl Sbcl)
  assertTrue "sbcl not cargo" (not (ecosystemIsCargo Sbcl))
  assertTrue "cargo not sbcl" (not (ecosystemIsSbcl (Cargo Nothing Nothing CargoGitTag)))
  assertTrue "is uv" (ecosystemIsUv (Uv (Just "apps/pkg")))
  assertTrue "uv not sbcl" (not (ecosystemIsSbcl (Uv Nothing)))
  assertTrue "sbcl not uv" (not (ecosystemIsUv Sbcl))
  assertTrue "deps pdm needs assets" (techniqueNeedsAssets (DepsAndAssets (Pdm Nothing)))
  assertTrue "is pdm" (ecosystemIsPdm (Pdm (Just "apps/pkg")))
  assertTrue "pdm not uv" (not (ecosystemIsUv (Pdm Nothing)))
  assertTrue "uv not pdm" (not (ecosystemIsPdm (Uv Nothing)))
  -- splitPackageKey success + Nothing arms
  assertEq
    "split ok"
    (Just ("dev-util", "hk"))
    (splitPackageKey (PackageKey "dev-util/hk"))
  assertEq
    "split via mk"
    (Just ("app-misc", "foo"))
    (splitPackageKey (mkPackageKey "app-misc" "foo"))
  assertEq "empty" Nothing (splitPackageKey (PackageKey ""))
  assertEq "no slash" Nothing (splitPackageKey (PackageKey "noslash"))
  assertEq "empty category" Nothing (splitPackageKey (PackageKey "/pkg"))
  assertEq "empty package" Nothing (splitPackageKey (PackageKey "cat/"))
  assertEq "slash only" Nothing (splitPackageKey (PackageKey "/"))
