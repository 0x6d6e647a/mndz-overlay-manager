{-# LANGUAGE OverloadedStrings #-}

-- | A requirement file that could not be fetched ends the plan. The planners
-- run with the production fetchers over a fake HTTP server.
module Test.FailedFetch
  ( unitTests,
    integrationTests,
  )
where

import CLI.Progress (ProgressConfig (..))
import Colog (LogAction (..), Msg (..))
import Config.Types (CheckCacheTtl (..))
import Control.Concurrent.MVar (newMVar)
import Control.Monad (forM_, void)
import Data.ByteString.Lazy qualified as LBS
import Data.Containers.ListUtils (nubOrd)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Text.IO qualified as TIO
import Data.Time.Clock (getCurrentTime)
import Metrics.Core (noopMetrics)
import Overlay.Types (Ebuild (..))
import Overlay.Version (EbuildVersion, parseEbuildVersion)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist, listDirectory)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.HttpFake (fakeClient, fakeResponse)
import Test.Support (dualArchGoCeilings, fullyReleased, taggedVersions, writeMatchingCachesForPackage)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Test.Waves (baseSpine, cleanGit, initGitDir, preflightOk, releaseMissing)
import Update.Check (groupNewest)
import Update.CheckCache (flushCheckCache, openCheckCacheAt)
import Update.Deps.Plan
import Update.Git (GitOps (..))
import Update.GitHub (newGitHubLatch)
import Update.Go.Lanes (PlanError (..), RuntimeLanePlan (..))
import Update.Go.Plan (noopPlanProgress, planGoPackageWithLocalsProgress)
import Update.Http (HttpClient, hostWarnings, httpLbsEither, requestUrl)
import Update.Runtime.Ceilings (RuntimeCeilings (..))
import Update.Spine (UpdateSpineDeps (..), UpdateSpineResult (..), runUpdatePhases)
import Update.Types (ApplyOutcome (..), CargoSource (..), EcosystemSpec (..), PackageKey, UpdateSource (..), mkPackageKey)
import Update.UpstreamFile (UpstreamFile (..), fetchFileAtTag)

unitTests :: TestTree
unitTests =
  testGroup
    "FailedFetch"
    [ testCase "File At A Tag" testFetchFile,
      testGroup "Failure Ends The Plan" [testCase (T.unpack (pcName c)) (testFailureEndsPlan c) | c <- cases],
      testGroup
        "Missing File Moves On"
        [testCase (T.unpack (pcName c)) (testMissingMovesOn c) | c <- cases, pcName c `elem` ["go.mod", "go.mod (Go planner)", "sbcl.version"]],
      testCase "Cargo Toolchain File" testToolchainFile
    ]

integrationTests :: TestTree
integrationTests =
  testGroup
    "FailedFetch Integration"
    [ testCase "Update Leaves The Package Alone" testUpdate,
      testCase "Host Warning When The Run Stops After Planning" testUpdateStops
    ]

-- | Status and body by URL. Any other URL is a 404.
type Site = Map.Map T.Text (Int, T.Text)

testFetchFile :: IO ()
testFetchFile = do
  (client, readUrls) <- serve (Map.fromList [(raw "o/r/v1/ok", (200, "body")), (raw "o/r/v1/down", (503, "try later"))])
  let file = fetchFileAtTag (httpLbsEither client) (Just "tok") "o" "r" "v1"
  assertEq "200" (FileBody "body") =<< file "ok"
  assertEq "404" FileMissing =<< file "absent"
  assertEq "503" (FileFailed ("HTTP 503 from " <> raw "o/r/v1/down after 6 attempts")) =<< file "down"
  assertEq "transport error" (FileFailed "no reply") =<< fetchFileAtTag (\_ -> pure (Left "no reply")) Nothing "o" "r" "v1" "ok"
  assertEq "URLs" [raw "o/r/v1/ok", raw "o/r/v1/absent", raw "o/r/v1/down"] =<< readUrls

raw :: T.Text -> T.Text
raw = ("https://raw.githubusercontent.com/" <>)

-- | One planner whose newest version cannot be read.
data PlanCase = PlanCase
  { pcName :: T.Text,
    pcSource :: UpdateSource,
    pcPlan :: DepsPlanOps -> UpdateSource -> [EbuildVersion] -> IO (Either PlanError RuntimeLanePlan),
    -- | The file of 1.4.2 that fails.
    pcFailing :: T.Text,
    -- | Files that load.
    pcSite :: [(T.Text, T.Text)]
  }

cases :: [PlanCase]
cases =
  [ goCase "go.mod" (planned (Go Nothing)),
    goCase "go.mod (Go planner)" $ \ops src ->
      planGoPackageWithLocalsProgress (toGoPlanOps ops) noopPlanProgress src Nothing . Just,
    tagCase "sbcl.version" Sbcl (raw "o/r/v1.4.2/sbcl.version") [(raw "o/r/v1.0.4/sbcl.version", "2.6.0\n")],
    tagCase "uv.lock" (Uv Nothing) (raw "o/r/v1.4.2/uv.lock") [(raw "o/r/v1.0.4/uv.lock", uvLock)],
    tagCase
      "pyproject.toml (Uv)"
      (Uv Nothing)
      (raw "o/r/v1.4.2/pyproject.toml")
      [(raw "o/r/v1.4.2/uv.lock", "version = 1\n"), (raw "o/r/v1.0.4/uv.lock", uvLock)],
    tagCase "pdm.lock" (Pdm Nothing) (raw "o/r/v1.4.2/pdm.lock") [(raw "o/r/v1.0.4/pdm.lock", pdmLock)],
    (tagCase "pyproject.toml (cmake-language-server)" (Pdm Nothing) (raw "regen100/cmake-language-server/v1.4.2/pyproject.toml") [])
      { pcSource = GitHub "regen100" "cmake-language-server" "v",
        pcSite =
          [ (raw "regen100/cmake-language-server/v1.4.2/pdm.lock", "[metadata]\nlock_version = \"4.5.0\"\n"),
            (raw "regen100/cmake-language-server/v1.0.4/pdm.lock", pdmLock)
          ]
      },
    (tagCase "npm engines" NpmEco "https://registry.npmjs.org/pkg/1.4.2" [("https://registry.npmjs.org/pkg/1.0.4", "{\"engines\":{\"node\":\">=20.0.0\"}}")])
      { pcSource = Npm "pkg"
      },
    tagCase "package.json (Bun)" Bun (raw "o/r/v1.4.2/package.json") [(raw "o/r/v1.0.4/package.json", "{\"engines\":{\"bun\":\">=1.0.0\"}}")],
    cargoCase
  ]
  where
    goCase name plan =
      PlanCase name (GitHub "o" "r" "v") plan (raw "o/r/v1.4.2/go.mod") [(raw "o/r/v1.0.4/go.mod", "module x\ngo 1.25.0\n")]
    uvLock = "version = 1\nrequires-python = \">=3.13\"\n"
    pdmLock = "[metadata]\nrequires_python = \">=3.13\"\n"

-- | A plan of @o/r@ in this ecosystem.
tagCase :: T.Text -> EcosystemSpec -> T.Text -> [(T.Text, T.Text)] -> PlanCase
tagCase name eco = PlanCase name (GitHub "o" "r" "v") (planned eco)

planned :: EcosystemSpec -> DepsPlanOps -> UpdateSource -> [EbuildVersion] -> IO (Either PlanError RuntimeLanePlan)
planned eco ops = planDepsPackageWithProgress ops noopPlanProgress eco

cargoCase :: PlanCase
cargoCase =
  tagCase "Cargo.toml" (Cargo Nothing Nothing CargoGitTag) (raw "o/r/v1.4.2/Cargo.toml") [(raw "o/r/v1.0.4/Cargo.toml", cargoToml)]

cargoToml :: T.Text
cargoToml = "[package]\nname = \"x\"\nversion = \"1.0.0\"\nrust-version = \"1.70.0\"\n"

-- | Plan with 1.4.2 and 1.0.4 upstream and 1.0.4 in the overlay. Also gives
-- the requested URLs, in order and each once.
runCase :: PlanCase -> Site -> IO (Either PlanError RuntimeLanePlan, [T.Text])
runCase c site = withSystemTempDirectory "om-failed-fetch-" $ \tree -> do
  let pyDir = tree </> "dev-lang" </> "python"
      filled atom version = newMVar (Just ((dualArchGoCeilings (Just version) (Just version)) {rcAtom = atom}))
  createDirectoryIfMissing True pyDir
  TIO.writeFile (pyDir </> "python-3.13.1.ebuild") "SLOT=\"3.13\"\nKEYWORDS=\"amd64 arm64\"\n"
  (client, readUrls) <- serve site
  latch <- newGitHubLatch
  base <- productionDepsPlanOpsWithLatch noopMetrics (httpLbsEither client) latch tree Nothing 2 (Just tree)
  go <- filled "dev-lang/go" "1.26.0"
  node <- filled "net-libs/nodejs" "24.0.0"
  bun <- filled "dev-lang/bun-bin" "1.2.0"
  rust <- filled "dev-lang/rust|rust-bin" "1.90.0"
  sbcl <- filled "dev-lisp/sbcl" "2.6.4"
  let ops =
        base
          { dpoListVersions = \src -> pure (Right (taggedVersions src (map parseEbuildVersion ["1.4.2", "1.0.4"]))),
            dpoReleases = fullyReleased,
            dpoProbeUvSync = \_ _ _ _ slots -> pure (Right (Set.fromList (take 1 slots))),
            dpoGoCeilingsCache = go,
            dpoNodeCeilingsCache = node,
            dpoBunCeilingsCache = bun,
            dpoRustCeilingsCache = rust,
            dpoSbclCeilingsCache = sbcl
          }
  result <- pcPlan c ops (pcSource c) [parseEbuildVersion "1.0.4"]
  (result,) <$> readUrls

serve :: Site -> IO (HttpClient, IO [T.Text])
serve site = do
  urls <- newIORef []
  client <- fakeClient $ \req -> do
    let url = requestUrl req
        (code, body) = Map.findWithDefault (404, "404: Not Found") url site
    modifyIORef' urls (url :)
    pure (fakeResponse code (LBS.fromStrict (encodeUtf8 body)))
  pure (client, nubOrd . reverse <$> readIORef urls)

siteOf :: PlanCase -> Site
siteOf c = Map.fromList [(url, (200, body)) | (url, body) <- pcSite c]

testFailureEndsPlan :: PlanCase -> IO ()
testFailureEndsPlan c = do
  (result, urls) <- runCase c (Map.insert (pcFailing c) (503, "") (siteOf c))
  assertEq "the error names the URL" (Left (PlanProbeFailed ("HTTP 503 from " <> pcFailing c <> " after 6 attempts"))) (void result)
  assertEq "no older version is read" [] (filter ("1.0.4" `T.isInfixOf`) urls)

testMissingMovesOn :: PlanCase -> IO ()
testMissingMovesOn c = do
  (result, urls) <- runCase c (siteOf c)
  plan <- assertRight "plan" result
  assertEq "the older version" [parseEbuildVersion "1.0.4"] (glpUniquePVs plan)
  assertTrue "the newest version was tried" (pcFailing c `elem` urls)

testToolchainFile :: IO ()
testToolchainFile = do
  let toolchain = raw "o/r/v1.4.2/rust-toolchain.toml"
      site = Map.insert (raw "o/r/v1.4.2/Cargo.toml") (200, "[package]\nname = \"x\"\nversion = \"1.4.2\"\n") (siteOf cargoCase)
  (failed, _) <- runCase cargoCase (Map.insert toolchain (503, "") site)
  assertEq "failed" (Left (PlanProbeFailed ("HTTP 503 from " <> toolchain <> " after 6 attempts"))) (void failed)
  (absent, _) <- runCase cargoCase site
  assertEq "absent" [parseEbuildVersion "1.4.2"] . glpUniquePVs =<< assertRight "plan" absent

------------------------------------------------------------------------
-- update

-- | An @update@ of @beads@, whose 1.4.2 @go.mod@ gets a 503, and @deno-bin@.
data UpdateRun = UpdateRun
  { urResult :: Either T.Text UpdateSpineResult,
    urLog :: [T.Text],
    -- | The host warnings for these failed packages.
    urWarnings :: [(PackageKey, T.Text)] -> IO [T.Text],
    urUrls :: [T.Text],
    -- | The check cache files.
    urCached :: T.Text,
    urBefore :: [(FilePath, T.Text)],
    urAfter :: [(FilePath, T.Text)],
    -- | Whether the new @deno-bin@ ebuild exists.
    urDeno :: Bool
  }

beads, deno :: PackageKey
beads = mkPackageKey "dev-util" "beads"
deno = mkPackageKey "dev-lang" "deno-bin"

beadsDown :: T.Text
beadsDown = raw "gastownhall/beads/v1.4.2/go.mod"

runUpdate :: GitOps -> (UpdateRun -> IO ()) -> IO ()
runUpdate git k = withSystemTempDirectory "om-failed-fetch-update-" $ \tmp -> do
  let overlay = tmp </> "ov"
      assets = tmp </> "assets"
      dist = tmp </> "dist"
      beadsDir = overlay </> "dev-util" </> "beads"
      denoDir = overlay </> "dev-lang" </> "deno-bin"
      ebuilds =
        [ Ebuild "dev-util" "beads" "1.0.4" (beadsDir </> "beads-1.0.4.ebuild"),
          Ebuild "dev-util" "beads" "1.4.2" (beadsDir </> "beads-1.4.2.ebuild"),
          Ebuild "dev-lang" "deno-bin" "0.1.0" (denoDir </> "deno-bin-0.1.0.ebuild")
        ]
      entries = groupNewest ebuilds
      beadsFiles = do
        names <- sort <$> listDirectory beadsDir
        zip names <$> mapM (TIO.readFile . (beadsDir </>)) names
  forM_ [beadsDir, denoDir, dist] (createDirectoryIfMissing True)
  forM_ ebuilds $ \e -> TIO.writeFile (ebuildPath e) (body (ebuildVersion e))
  TIO.writeFile (beadsDir </> "Manifest") "DIST beads-1.0.4-vendor.tar.xz 1 SHA512 aa\nDIST beads-1.4.2-vendor.tar.xz 1 SHA512 bb\n"
  TIO.writeFile (denoDir </> "Manifest") "DIST deno-0.1.0.zip 1 SHA512 cc\n"
  writeMatchingCachesForPackage overlay "dev-util" "beads" beadsDir
  writeMatchingCachesForPackage overlay "dev-lang" "deno-bin" denoDir
  initGitDir assets
  before <- beadsFiles
  logged <- newIORef []
  deps <- baseSpine overlay assets dist git releaseMissing 2 preflightOk
  (cache, _) <- openCheckCacheAt getCurrentTime (Just (tmp </> "cache")) (CacheTtl 300) False overlay
  (client, readUrls) <- serve (Map.fromList [(beadsDown, (503, "")), (raw "gastownhall/beads/v1.0.4/go.mod", (200, "module x\ngo 1.25.0\n"))])
  latch <- newGitHubLatch
  base <- productionDepsPlanOpsWithLatch noopMetrics (httpLbsEither client) latch (tmp </> "tree") Nothing 2 (Just overlay)
  go <- newMVar (Just (dualArchGoCeilings (Just "1.26.0") (Just "1.26.0")))
  let settings =
        deps
          { usdCheckCache = cache,
            usdFetcher = \_ -> pure (Right (parseEbuildVersion "0.2.0")),
            usdHostWarnings = hostWarnings client,
            usdProgress = (usdProgress deps) {pcLogger = LogAction (\m -> modifyIORef' logged (<> [msgText m]))},
            usdDepsPlanOps =
              base
                { dpoListVersions = \src -> pure (Right (taggedVersions src (map parseEbuildVersion ["1.4.2", "1.0.4"]))),
                  dpoReleases = fullyReleased,
                  dpoGoCeilingsCache = go
                }
          }
  result <- runUpdatePhases settings entries ebuilds entries
  flushCheckCache cache
  cached <- doesDirectoryExist (tmp </> "cache") >>= \exists -> if exists then listDirectory (tmp </> "cache") else pure []
  run <-
    UpdateRun result
      <$> readIORef logged
      <*> pure (hostWarnings client)
      <*> readUrls
      <*> (T.concat <$> mapM (TIO.readFile . ((tmp </> "cache") </>)) cached)
      <*> pure before
      <*> beadsFiles
      <*> doesFileExist (denoDir </> "deno-bin-0.2.0.ebuild")
  k run
  where
    body version =
      T.unlines
        [ "EAPI=8",
          "KEYWORDS=\"~amd64 ~arm64\"",
          "# " <> version,
          "BDEPEND=\">=dev-lang/go-1.25.0:=\""
        ]

hostWarning :: T.Text
hostWarning = "raw.githubusercontent.com failed 6 times (last: HTTP 503); 1 package failed because of it. This is a problem at that host or the connection to it; try again later."

testUpdate :: IO ()
testUpdate = runUpdate cleanGit $ \run -> do
  outcomes <- usrOutcomes <$> assertRight "spine" (urResult run)
  let failures = [(key, m) | ApplyHardFail key m _ _ <- outcomes]
  assertEq "beads fails" [beads] (map fst failures)
  assertTrue "names the URL" (all ((("HTTP 503 from " <> beadsDown) `T.isInfixOf`) . snd) failures)
  assertEq "deno-bin is updated" 1 (length [() | ApplySuccess key _ _ <- outcomes, key == deno])
  assertTrue "the new deno-bin ebuild" (urDeno run)
  assertEq "beads files" (urBefore run) (urAfter run)
  assertEq "the older go.mod is not read" [beadsDown] (urUrls run)
  assertTrue "deno-bin is cached" ("dev-lang/deno-bin" `T.isInfixOf` urCached run)
  assertTrue "beads is not cached" (not ("dev-util/beads" `T.isInfixOf` urCached run))
  assertEq "host warning" [hostWarning] =<< urWarnings run failures

-- | The run stops after planning, so its plan results are only logged.
testUpdateStops :: IO ()
testUpdateStops = runUpdate cleanGit {goPathsDirty = \_ _ -> pure (Right True)} $ \run -> do
  _ <- assertLeft "dirty overlay" (urResult run)
  assertEq "host warning after the package results" [hostWarning] (take 1 (reverse (urLog run)))
  assertTrue "beads failure" (any ("dev-util/beads: " `T.isPrefixOf`) (urLog run))
