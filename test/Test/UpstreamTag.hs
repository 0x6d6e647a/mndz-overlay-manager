{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TupleSections #-}

-- | Upstream tag commits, the full-release gate and tag findings.
module Test.UpstreamTag (unitTests, integrationTests) where

import CLI.Jobs (newWorkBudget)
import CLI.Parser (ColorMode (..))
import CLI.Progress (ProgressConfig (..), mkProgressConfig, noopMultiHandle)
import Colog (LogAction (..), Msg (..), Severity (..))
import Config.Types (CheckCacheTtl (..))
import Control.Concurrent.MVar (newMVar)
import Data.Aeson (Value (..))
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BSC
import Data.ByteString.Lazy.Char8 qualified as L8
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (UTCTime, addUTCTime, getCurrentTime)
import Data.Time.Format.ISO8601 (iso8601ParseM)
import Logging.Bootstrap (mkLogHold)
import Metrics.Core (Metrics)
import Network.HTTP.Client (path, queryString)
import Overlay.Types (Ebuild (..))
import Overlay.Version (EbuildVersion, parseEbuildVersion)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.HttpFake (fakeResponse, fakeResponseHeaders)
import Test.Metrics (Event, evKind, field, footerOf, withRecorded)
import Test.Support (dualArchGoCeilings, fakeCommit, fakeTagArchive, taggedVersions)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.Check (checkOverlayWithDepsPlan)
import Update.CheckCache (flushCheckCache, openCheckCacheAt)
import Update.Deps.Plan
  ( DepsPlanOps (..),
    listUpstreamVersions,
    planDepsPackageWithProgressDonor,
    productionDepsPlanOps,
    toGoPlanOps,
  )
import Update.GitHub
  ( githubLatchAbortedMessage,
    githubReleaseLookup,
    listGitHubVersionsWithHttpLbs,
    newGitHubLatch,
    peekGitHubLatch,
  )
import Update.Go.Lanes
  ( PlanError (..),
    RuntimeLanePlan (..),
  )
import Update.Go.Plan
  ( PlanProgress (..),
    noopPlanProgress,
    planGoPackageWithLocalsProgress,
  )
import Update.SourceArchive (parseArchiveCommit, readArchiveCommit)
import Update.TagGuard (tagFindingMessage, tagFindings)
import Update.TagReport (newTagNotes, noteFindings, noteUpstreamTags, observeTags, reportTagFindings)
import Update.Types (EcosystemSpec (..), PackageKey (..), UpdateReport (..), UpdateSource (..))
import Update.UpstreamFile (UpstreamFile (..))
import Update.UpstreamTag
  ( FindingLevel (..),
    ReleaseLookup (..),
    SkippedVersion (..),
    TagFinding (..),
    TagReason (..),
    UpstreamTags (..),
    UpstreamVersion (..),
    lookupTagCommit,
  )

unitTests :: TestTree
unitTests =
  testGroup
    "UpstreamTag"
    [ testCase "listing keeps commits across pages and prefixes" testListingCommits,
      testCase "npm versions have no tag or commit" testNpmNoCommit,
      testCase "release lookup answers" testReleaseLookup,
      testCase "release lookup 403 trips the latch" testReleaseLookupLatch,
      testCase "commit date" testCommitDate,
      testCase "commit of a tag archive" testArchiveCommit,
      testCase "findings by age, tag and commit line" testFindings,
      testCase "one finding per version, a listing over the cache" testNoteFindings,
      testCase "findings are logged and recorded once" testFindingsRecorded,
      testCase "nothing found counts zero" testNothingFound
    ]

integrationTests :: TestTree
integrationTests =
  testGroup
    "UpstreamTag"
    $ testCase "outdated reports live and cached findings alike" testOutdatedFindings
      : [ testGroup
            (T.unpack name)
            [ testCase "unreleased newest is skipped for the next" (testSkipUnreleased walk),
              testCase "local version is never looked up" (testLocalNotLookedUp walk),
              testCase "nothing newer needs no lookup" (testNothingNewer walk),
              testCase "skips read the newest local date once" (testLocalDateOnce walk),
              testCase "newest fills every lane with one lookup" (testOneLookup walk),
              testCase "lookup error fails the package" (testLookupError walk),
              testCase "deleted local tag is still reported" (testDeletedLocalTag walk)
            ]
        | (name, walk) <- walks
        ]

ver :: T.Text -> EbuildVersion
ver = parseEbuildVersion

utc :: String -> UTCTime
utc txt = fromMaybe (error ("bad test time " <> txt)) (iso8601ParseM txt)

------------------------------------------------------------------------
-- Listing
------------------------------------------------------------------------

testListingCommits :: IO ()
testListingCommits = do
  let commitOf :: Int -> T.Text
      commitOf n = T.justifyLeft 40 '0' ("a" <> T.pack (show n))
      tag name commit =
        "{\"name\":\"" <> name <> "\",\"commit\":{\"sha\":\"" <> commit <> "\",\"url\":\"u\"}}"
      full = [tag ("rust-v0.0." <> T.pack (show n)) (commitOf n) | n <- [1 .. 100]]
      short = [tag "rust-v9.9.9" (commitOf 999), "{\"name\":\"rust-v9.9.8\"}", tag "nightly" (commitOf 1000)]
      http req =
        pure . Right . fakeResponse 200 . L8.pack . T.unpack $
          "[" <> T.intercalate "," (if "page=2" `BSC.isInfixOf` queryString req then short else full) <> "]"
  listed <-
    assertRight "listing"
      =<< listGitHubVersionsWithHttpLbs http Nothing (GitHub "openai" "codex" "rust-v")
  assertEq "every numeric tag" 102 (length listed)
  assertEq
    "newest first, raw spelling and commit kept"
    [ UpstreamVersion (ver "9.9.9") (Just "rust-v9.9.9") (Just (commitOf 999)),
      UpstreamVersion (ver "9.9.8") (Just "rust-v9.9.8") Nothing,
      UpstreamVersion (ver "0.0.100") (Just "rust-v0.0.100") (Just (commitOf 100))
    ]
    (take 3 listed)

testNpmNoCommit :: IO ()
testNpmNoCommit = do
  latch <- newGitHubLatch
  let http _ = pure (Right (fakeResponse 200 "{\"versions\":{\"1.2.3\":{},\"1.3.0\":{}}}"))
  listed <- assertRight "npm" =<< listUpstreamVersions latch http Nothing (Npm "@scope/pkg")
  assertEq
    "neither tag nor commit"
    [UpstreamVersion (ver "1.3.0") Nothing Nothing, UpstreamVersion (ver "1.2.3") Nothing Nothing]
    listed

------------------------------------------------------------------------
-- Lookups
------------------------------------------------------------------------

testReleaseLookup :: IO ()
testReleaseLookup = do
  seen <- newIORef []
  latch <- newGitHubLatch
  let ask code body = do
        let http req = do
              atomicModifyIORef' seen (\ps -> (path req : ps, ()))
              pure (Right (fakeResponse code body))
        rlFullRelease (githubReleaseLookup latch http Nothing) "o" "r" "pkg/v1.0"
  assertEq "full" (Right True) =<< ask 200 "{\"draft\":false,\"prerelease\":false}"
  assertEq "prerelease" (Right False) =<< ask 200 "{\"draft\":false,\"prerelease\":true}"
  assertEq "draft" (Right False) =<< ask 200 "{\"draft\":true,\"prerelease\":false}"
  assertEq "no release" (Right False) =<< ask 404 "{\"message\":\"Not Found\"}"
  err <- assertLeft "server error" =<< ask 500 "oops"
  assertTrue "names the status" ("HTTP 500" `T.isInfixOf` err)
  bad <- assertLeft "unexpected body" =<< ask 200 "{\"id\":1}"
  assertTrue "names the tag" ("pkg/v1.0" `T.isInfixOf` bad)
  paths <- readIORef seen
  assertEq "raw tag, encoded" (replicate 6 "/repos/o/r/releases/tags/pkg%2Fv1.0") paths
  assertEq "404 and 500 leave the latch open" Nothing =<< peekGitHubLatch latch

testReleaseLookupLatch :: IO ()
testReleaseLookupLatch = do
  latch <- newGitHubLatch
  calls <- newIORef (0 :: Int)
  let http _ = do
        atomicModifyIORef' calls (\n -> (n + 1, ()))
        pure . Right $
          fakeResponseHeaders
            403
            [("x-ratelimit-remaining", "0"), ("x-ratelimit-reset", "1700000000")]
            "{\"message\":\"API rate limit exceeded\"}"
      lookups = githubReleaseLookup latch http Nothing
  err <- assertLeft "403" =<< rlFullRelease lookups "o" "r" "v1"
  assertTrue "not taken for a missing release" ("HTTP 403" `T.isInfixOf` err)
  assertTrue "tripped" . isJust =<< peekGitHubLatch latch
  assertEq "refused" (Left githubLatchAbortedMessage) =<< rlFullRelease lookups "o" "r" "v2"
  assertEq "date refused" Nothing =<< rlCommitDate lookups "o" "r" "abc"
  assertEq "one request" 1 =<< readIORef calls

testCommitDate :: IO ()
testCommitDate = do
  latch <- newGitHubLatch
  let date code body =
        rlCommitDate (githubReleaseLookup latch (\_ -> pure (Right (fakeResponse code body))) Nothing) "o" "r" "abc"
  assertEq "committer date" (Just (utc "2026-12-22T10:00:00Z"))
    =<< date 200 "{\"commit\":{\"author\":{\"date\":\"2020-01-01T00:00:00Z\"},\"committer\":{\"date\":\"2026-12-22T10:00:00Z\"}}}"
  assertEq "missing commit" Nothing =<< date 404 "{}"
  assertEq "unreadable" Nothing =<< date 200 "{\"commit\":{}}"

------------------------------------------------------------------------
-- Planning walks
------------------------------------------------------------------------

-- | How a planner is run: fake release answers, listed tags, local versions.
type Walk =
  DepsPlanOps ->
  PlanProgress ->
  [EbuildVersion] ->
  IO (Either PlanError RuntimeLanePlan)

source :: UpdateSource
source = GitHub "o" "r" "v"

walks :: [(T.Text, Walk)]
walks =
  [ ("shared walk", \ops progress locals -> planDepsPackageWithProgressDonor ops progress (Go Nothing) source locals [] Nothing),
    ("Go walk", \ops progress -> planGoPackageWithLocalsProgress (toGoPlanOps ops) progress source Nothing . Just),
    ("Uv walk", \ops progress locals -> planDepsPackageWithProgressDonor ops progress (Uv Nothing) source locals [] Nothing),
    ("Pdm walk", \ops progress locals -> planDepsPackageWithProgressDonor ops progress (Pdm Nothing) source locals [] Nothing)
  ]

data WalkRun = WalkRun
  { wrResult :: Either PlanError RuntimeLanePlan,
    -- | Tags whose release was looked up, in order.
    wrLookups :: [T.Text],
    -- | Commits whose date was read, in order.
    wrDates :: [T.Text],
    -- | What the progress hook reported.
    wrTags :: Maybe UpstreamTags
  }

-- | Date of every commit except that of the local version 2.5.1.
commitDate, localDate :: UTCTime
commitDate = utc "2026-12-20T08:00:00Z"
localDate = utc "2026-12-10T08:00:00Z"

-- | Plan against @listed@ tags. Every tag's sources fit every lane, and only
-- a listed tag has sources.
runWalk :: Walk -> [T.Text] -> [T.Text] -> (T.Text -> Either T.Text Bool) -> IO WalkRun
runWalk walk listed locals released =
  withSystemTempDirectory "tag-walk" $ \tree -> do
    let pyDir = tree </> "dev-lang" </> "python"
        upstream = taggedVersions source (map ver listed)
        tagged tag = tag `elem` map ("v" <>) listed
    createDirectoryIfMissing True pyDir
    TIO.writeFile (pyDir </> "python-3.13.1.ebuild") "SLOT=\"3.13\"\nKEYWORDS=\"amd64 ~arm64\"\n"
    base <- productionDepsPlanOps tree Nothing 2 Nothing
    budget <- newWorkBudget 2
    goCache <- newMVar (Just (dualArchGoCeilings (Just "1.26.3") (Just "1.26.5")))
    lookups <- newIORef []
    dates <- newIORef []
    reported <- newIORef Nothing
    let ops =
          base
            { dpoListVersions = \_ -> pure (Right upstream),
              dpoReleases =
                ReleaseLookup
                  { rlFullRelease = \_ _ tag -> do
                      atomicModifyIORef' lookups (\ts -> (tag : ts, ()))
                      pure (released tag),
                    rlCommitDate = \_ _ commit -> do
                      atomicModifyIORef' dates (\cs -> (commit : cs, ()))
                      pure (Just (if commit == fakeCommit (ver "2.5.1") then localDate else commitDate))
                  },
              dpoFetchGoMod = \_ -> pure (FileBody "module x\ngo 1.26.0\n"),
              dpoFetchUvFile = \_ _ tag file ->
                pure $
                  if tagged tag
                    then case file of
                      "uv.lock" -> FileBody "version = 1\nrequires-python = \">=3.13\"\n"
                      "pdm.lock" -> FileBody "[metadata]\nrequires_python = \">=3.13\"\n"
                      _ -> FileMissing
                    else FileMissing,
              dpoProbeUvSync = \_ _ _ _ slots -> pure (Right (Set.fromList (take 1 slots))),
              dpoWorkBudget = budget,
              dpoGoCeilingsCache = goCache
            }
        progress = noopPlanProgress {ppOnUpstreamTags = writeIORef reported . Just}
    result <- walk ops progress (map ver locals)
    WalkRun result . reverse <$> readIORef lookups <*> (reverse <$> readIORef dates) <*> readIORef reported

testSkipUnreleased :: Walk -> IO ()
testSkipUnreleased walk = do
  run <- runWalk walk ["2.6.7", "2.6.6", "2.5.1"] ["2.5.1"] (Right . (/= "v2.6.7"))
  plan <- assertRight "plan" (wrResult run)
  assertEq "next released version" [ver "2.6.6"] (glpUniquePVs plan)
  assertEq "newest first" ["v2.6.7", "v2.6.6"] (wrLookups run)
  tags <- maybe (fail "the plan has no upstream tags") pure (glpUpstreamTags plan)
  assertEq "skipped" [SkippedVersion (ver "2.6.7") "v2.6.7" (Just commitDate)] (utSkipped tags)
  assertEq "date of the local version" (Just localDate) (utLocalDate tags)
  assertEq "commit of the planned tag" (Just (fakeCommit (ver "2.6.6"))) (lookupTagCommit tags "v2.6.6")
  assertEq "commit of the local tag" (Just (fakeCommit (ver "2.5.1"))) (lookupTagCommit tags "v2.5.1")
  assertEq "other tags are not kept" Nothing (lookupTagCommit tags "v2.6.7")
  assertEq "hook agrees with the plan" (Just tags) (wrTags run)

testLocalNotLookedUp :: Walk -> IO ()
testLocalNotLookedUp walk = do
  run <- runWalk walk ["2.6.8", "2.6.7", "2.5.1"] ["2.6.7", "2.5.1"] (const (Right False))
  plan <- assertRight "plan" (wrResult run)
  assertEq "local version without a release stays" [ver "2.6.7"] (glpUniquePVs plan)
  assertEq "only the newer version" ["v2.6.8"] (wrLookups run)

testNothingNewer :: Walk -> IO ()
testNothingNewer walk = do
  run <- runWalk walk ["2.6.7", "2.5.1"] ["2.6.7"] (const (Left "must not be asked"))
  plan <- assertRight "plan" (wrResult run)
  assertEq "local version" [ver "2.6.7"] (glpUniquePVs plan)
  assertEq "no lookup" [] (wrLookups run)
  assertEq "no date" [] (wrDates run)

testLocalDateOnce :: Walk -> IO ()
testLocalDateOnce walk = do
  run <- runWalk walk ["2.6.8", "2.6.7", "2.5.1", "2.4.0"] ["2.4.0", "2.5.1"] (const (Right False))
  _ <- assertRight "plan" (wrResult run)
  assertEq "each skipped commit, then the newest local one" (map (fakeCommit . ver) ["2.6.8", "2.6.7", "2.5.1"]) (wrDates run)

testOneLookup :: Walk -> IO ()
testOneLookup walk = do
  run <- runWalk walk ["2.6.8", "2.6.7", "2.6.6", "2.5.1"] ["2.5.1"] (const (Right True))
  plan <- assertRight "plan" (wrResult run)
  assertEq "newest" [ver "2.6.8"] (glpUniquePVs plan)
  assertEq "one lookup" ["v2.6.8"] (wrLookups run)
  assertEq "nothing skipped" (Just []) (utSkipped <$> glpUpstreamTags plan)

testLookupError :: Walk -> IO ()
testLookupError walk = do
  run <- runWalk walk ["2.6.7", "2.6.6", "2.5.1"] ["2.5.1"] $ \tag ->
    if tag == "v2.6.7" then Right False else Left "HTTP 500 from GitHub"
  assertEq "that error" (Left (PlanProbeFailed "HTTP 500 from GitHub")) (wrResult run)
  assertEq "the failed version is not skipped" (Just [ver "2.6.7"]) (map svVersion . utSkipped <$> wrTags run)

-- | Planning can fail because a local version's tag is gone. The hook still
-- says which tags exist.
testDeletedLocalTag :: Walk -> IO ()
testDeletedLocalTag walk = do
  run <- runWalk walk ["2.5.1"] ["2.6.7"] (const (Right True))
  tags <- maybe (fail "nothing reported") pure (wrTags run)
  assertTrue "no such tag" (isNothing (lookupTagCommit tags "v2.6.7"))

------------------------------------------------------------------------
-- Tag archives
------------------------------------------------------------------------

testArchiveCommit :: IO ()
testArchiveCommit = do
  let commit = T.replicate 39 "c" <> "0"
      valid = fakeTagArchive (Just commit)
  assertEq "commit comment" (Right commit) =<< parseArchiveCommit valid
  assertEq "no comment" (Left "it has no commit comment") =<< parseArchiveCommit (fakeTagArchive Nothing)
  assertEq "comment that is no commit" (Left "it has no commit comment")
    =<< parseArchiveCommit (fakeTagArchive (Just (T.replicate 40 "z")))
  assertEq "truncated" (Left "it is not a complete gzip file") =<< parseArchiveCommit (BS.take 40 valid)
  assertEq "not gzip" (Left "it is not a complete gzip file") =<< parseArchiveCommit "<html>rate limited</html>"
  assertEq "empty" True . either (const True) (const False) =<< parseArchiveCommit ""
  withSystemTempDirectory "om-archive-" $ \tmp -> do
    -- Only the start is read, so what follows it does not matter.
    BS.writeFile (tmp </> "a.tar.gz") (valid <> BS.replicate 200000 7)
    assertEq "from a file" (Right commit) =<< readArchiveCommit (tmp </> "a.tar.gz")
    assertEq "absent file" True . either (const True) (const False) =<< readArchiveCommit (tmp </> "none")

------------------------------------------------------------------------
-- Findings
------------------------------------------------------------------------

recorded, moved :: T.Text
recorded = T.replicate 40 "a"
moved = T.replicate 40 "b"

-- | An ebuild with a tag archive and the given commit line.
taggedBody :: Maybe T.Text -> T.Text
taggedBody mCommit =
  T.unlines $
    ["EAPI=8", "KEYWORDS=\"~amd64 ~arm64\""]
      <> maybe [] (\c -> ["# Upstream commit: " <> c]) mCommit
      <> ["SRC_URI=\"https://github.com/o/crush/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\""]

testFindings :: IO ()
testFindings = do
  let now = utc "2026-12-23T12:00:00Z"
      ago = fmap (\s -> addUTCTime (negate s) now)
      skipped age = SkippedVersion (ver "2.0.0") "v2.0.0" (ago age)
      levelWith localAge age = map tfLevel (tagFindings False now (UpstreamTags [skipped age] [] (ago localAge)) "crush" [])
      level = levelWith Nothing
      day = 24 * 3600
      tagAt c = UpstreamTags [] [UpstreamVersion (ver "1.0.0") (Just "v1.0.0") c] Nothing
      locals mCommit = [(ver "1.0.0-r2", taggedBody mCommit)]
      changes tags mCommit = [(tfVersion f, tfTag f, tfReason f, tfLevel f) | f <- tagFindings False now tags "crush" (locals mCommit)]
      one reason = [(ver "1.0.0-r2", "v1.0.0", reason, FindingWarning)]
  assertEq "23 h 59 min" [FindingInfo] (level (Just (24 * 3600 - 60)))
  assertEq "24 h 1 min" [FindingWarning] (level (Just (24 * 3600 + 60)))
  assertEq "unknown date" [FindingWarning] (level Nothing)
  assertEq "older than the local version" [FindingInfo] (levelWith (Just day) (Just (900 * day)))
  assertEq "newer than the local version" [FindingWarning] (levelWith (Just (900 * day)) (Just (3 * day)))
  assertEq "as old as the local version" [FindingWarning] (levelWith (Just (3 * day)) (Just (3 * day)))
  assertEq "unknown date with a dated local version" [FindingWarning] (levelWith (Just day) Nothing)
  assertEq "moved" (one (TagMoved recorded moved)) (changes (tagAt (Just moved)) (Just recorded))
  assertEq "missing" (one (TagMissing recorded)) (changes (UpstreamTags [] [] Nothing) (Just recorded))
  assertEq "matching" [] (changes (tagAt (Just recorded)) (Just recorded))
  assertEq "no commit in the listing" [] (changes (tagAt Nothing) (Just recorded))
  assertEq "no commit line" [] (changes (tagAt (Just moved)) Nothing)
  assertEq "no line, no tag" [] (changes (UpstreamTags [] [] Nothing) Nothing)
  assertEq
    "a version that no listing can name"
    []
    (tagFindings False now (UpstreamTags [] [] Nothing) "crush" [(ver "nightly", taggedBody (Just recorded))])

testNoteFindings :: IO ()
testNoteFindings = do
  now <- getCurrentTime
  notes <- newTagNotes
  let key = PackageKey "dev-util/crush"
      skip pv = SkippedVersion (ver pv) ("v" <> pv) (Just now)
  noteUpstreamTags notes key True (UpstreamTags [skip "2.0.0", skip "1.9.0"] [] Nothing)
  noteUpstreamTags notes key False (UpstreamTags [skip "2.0.0"] [] Nothing)
  found <- noteFindings now notes Map.empty
  assertEq
    "each version once"
    [(ver "2.0.0", False), (ver "1.9.0", True)]
    [(tfVersion f, tfCached f) | (_, f) <- found]

-- | A progress config that keeps log lines, recording to @m@.
loggingProgress :: Metrics -> IO (ProgressConfig, IO [(Severity, T.Text)])
loggingProgress m = do
  hold <- mkLogHold
  logged <- newIORef []
  pcfg <- mkProgressConfig False ColorOff hold (LogAction (\msg -> modifyIORef' logged (<> [(msgSeverity msg, msgText msg)])))
  pure (pcfg {pcMetrics = m}, readIORef logged)

tagCounters :: [Event] -> IO (Maybe Value, Maybe Value)
tagCounters evs = do
  footer <- footerOf evs
  case field "counters" footer of
    Just (Object cs) -> pure (KM.lookup "upstream_tags.no_release" cs, KM.lookup "upstream_tags.changed" cs)
    other -> fail ("counters: " <> show other)

testFindingsRecorded :: IO ()
testFindingsRecorded = withSystemTempDirectory "om-findings-" $ \tmp -> do
  now <- getCurrentTime
  let key = PackageKey "dev-util/crush"
      file = tmp </> "crush-1.0.0.ebuild"
      young = addUTCTime (-7200) now
      tags =
        UpstreamTags
          [SkippedVersion (ver "2.0.0") "v2.0.0" (Just young), SkippedVersion (ver "1.9.0") "v1.9.0" Nothing]
          [UpstreamVersion (ver "1.0.0") (Just "v1.0.0") (Just moved)]
          Nothing
      local = Map.singleton key [Ebuild "dev-util" "crush" "1.0.0" file, Ebuild "dev-util" "crush" "9999" (tmp </> "crush-9999.ebuild")]
  TIO.writeFile file (taggedBody (Just recorded))
  (logged, evs) <- withRecorded $ \m -> do
    (pcfg, readLog) <- loggingProgress m
    notes <- newTagNotes
    noteUpstreamTags notes key False tags
    noteUpstreamTags notes key False tags
    reportTagFindings pcfg tagFindingMessage notes local
    readLog
  assertEq
    "log lines"
    [ (Info, "dev-util/crush: skipped 2.0.0: tag v2.0.0 has no full GitHub release"),
      (Warning, "dev-util/crush: skipped 1.9.0: tag v1.9.0 has no full GitHub release"),
      ( Warning,
        "dev-util/crush: upstream tag v1.0.0 of 1.0.0 moved from commit "
          <> recorded
          <> " to "
          <> moved
          <> "; run `rebuild dev-util/crush` to accept the new source"
      )
    ]
    logged
  let events = filter ((== "upstream_tag") . evKind) evs
      values name = map (field name) events
      text = Just . String
  assertEq "versions" [text "2.0.0", text "1.9.0", text "1.0.0"] (values "version")
  assertEq "tags" [text "v2.0.0", text "v1.9.0", text "v1.0.0"] (values "tag")
  assertEq "packages" (replicate 3 (text "dev-util/crush")) (values "package")
  assertEq "reasons" [text "no-release", text "no-release", text "moved"] (values "reason")
  assertEq "levels" [text "info", text "warning", text "warning"] (values "level")
  assertEq "from a listing" (replicate 3 (Just (Bool False))) (values "from_cache")
  assertEq "commit date only when known" [True, False, False] (map isJust (values "commit_date"))
  assertEq "recorded commit" [Nothing, Nothing, text recorded] (values "recorded_commit")
  assertEq "current commit" [Nothing, Nothing, text moved] (values "current_commit")
  assertEq "counters" (Just (Number 2), Just (Number 1)) =<< tagCounters evs

testNothingFound :: IO ()
testNothingFound = do
  (logged, evs) <- withRecorded $ \m -> do
    (pcfg, readLog) <- loggingProgress m
    notes <- newTagNotes
    noteUpstreamTags notes (PackageKey "dev-util/crush") False (UpstreamTags [] [] Nothing)
    reportTagFindings pcfg tagFindingMessage notes Map.empty
    readLog
  assertEq "no log line" [] logged
  assertEq "no event" [] (filter (== "upstream_tag") (map evKind evs))
  assertEq "both zero" (Just (Number 0), Just (Number 0)) =<< tagCounters evs

-- | The check that @outdated@ runs, twice over one check cache.
testOutdatedFindings :: IO ()
testOutdatedFindings = withSystemTempDirectory "om-outdated-tags-" $ \tmp -> do
  let overlay = tmp </> "ov"
      pkgDir = overlay </> "dev-util" </> "crush"
      file = pkgDir </> "crush-1.0.0.ebuild"
      ebuilds = [Ebuild "dev-util" "crush" "1.0.0" file]
      check mCommit = do
        createDirectoryIfMissing True pkgDir
        TIO.writeFile file (taggedBody mCommit)
        base <- productionDepsPlanOps (tmp </> "tree") Nothing 2 (Just overlay)
        goCache <- newMVar (Just (dualArchGoCeilings (Just "1.26.3") (Just "1.26.5")))
        (cache, _) <- openCheckCacheAt getCurrentTime (Just (tmp </> "cache")) (CacheTtl 300) False overlay
        lists <- newIORef (0 :: Int)
        let ops =
              base
                { dpoListVersions = \src -> do
                    modifyIORef' lists (+ 1)
                    pure (Right (taggedVersions src (map ver ["2.0.0", "1.0.0"]))),
                  dpoReleases = ReleaseLookup (\_ _ _ -> pure (Right False)) (\_ _ _ -> pure (Just (utc "2026-01-01T00:00:00Z"))),
                  dpoFetchGoMod = \_ -> pure (FileBody "module x\ngo 1.26.0\n"),
                  dpoGoCeilingsCache = goCache
                }
        ((reports, logged), evs) <- withRecorded $ \m -> do
          (pcfg, readLog) <- loggingProgress m
          notes <- newTagNotes
          reports <- checkOverlayWithDepsPlan 1 noopMultiHandle (\_ -> pure (Left "not a GitMv package")) (observeTags notes ops) cache ebuilds
          flushCheckCache cache
          reportTagFindings pcfg tagFindingMessage notes (Map.singleton (PackageKey "dev-util/crush") ebuilds)
          (reports,) <$> readLog
        n <- readIORef lists
        pure (n, map reportStatus reports, logged, [field "from_cache" e | e <- evs, evKind e == "upstream_tag"])
  (liveLists, liveStatus, liveLog, liveCached) <- check (Just recorded)
  (againLists, againStatus, againLog, againCached) <- check (Just recorded)
  (_, plainStatus, plainLog, _) <- check Nothing
  assertEq "listed, then cached" (1, 0) (liveLists, againLists)
  assertEq "one skip and one moved tag" [Warning, Warning] (map fst liveLog)
  assertTrue "names the new commit" (any ((fakeCommit (ver "1.0.0") `T.isInfixOf`) . snd) liveLog)
  assertEq "the cached run says the same" liveLog againLog
  assertEq "from a listing" (replicate 2 (Just (Bool False))) liveCached
  assertEq "from the cache" (replicate 2 (Just (Bool True))) againCached
  assertEq "a moved tag does not change the reports" (plainStatus, plainStatus) (liveStatus, againStatus)
  assertEq "no commit line, no moved tag" (take 1 liveLog) plainLog
