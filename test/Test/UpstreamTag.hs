{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TupleSections #-}

-- | Upstream tag commits, the full-release gate, tag findings, and versions
-- whose requirement cannot be read.
module Test.UpstreamTag (unitTests, integrationTests) where

import CLI.Parser (ColorMode (..))
import CLI.Progress (ProgressConfig (..), mkProgressConfig, noopMultiHandle)
import CLI.Results (reportOutdated)
import Colog (LogAction (..), Msg (..), Severity (..), usingLoggerT)
import Config.Types (CheckCacheTtl (..))
import Control.Concurrent.MVar (newMVar)
import Control.Monad (void)
import Data.Aeson (Value (..))
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BSC
import Data.ByteString.Lazy.Char8 qualified as L8
import Data.Containers.ListUtils (nubOrd)
import Data.Foldable (for_)
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing, listToMaybe)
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
import System.Directory (createDirectoryIfMissing, listDirectory)
import System.FilePath (takeExtension, (</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.HttpFake (fakeResponse, fakeResponseHeaders)
import Test.Metrics (Event, evKind, field, footerOf, withRecorded)
import Test.Support (dualArchGoCeilings, everyArchitectureStays, fakeCommit, fakeTagArchive, fullyReleased, scratchStore, taggedVersions)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Test.Tasty.QuickCheck (Property, checkCoverage, choose, cover, elements, forAllShrink, ioProperty, shrinkList, testProperty, vectorOf, (===))
import Update.Apply (PlanEnv (..), planPackage)
import Update.Check (PackageEntry (..), checkOverlayWithDepsPlan, groupByPackage, groupNewest)
import Update.CheckCache (CheckCacheHandle, flushCheckCache, openCheckCacheAt)
import Update.Deps.Plan
  ( DepsPlanOps (..),
    listUpstreamVersions,
    planDepsPackageWithProgressDonor,
    productionDepsPlanOps,
  )
import Update.GitHub
  ( githubLatchAbortedMessage,
    githubReleaseLookup,
    listGitHubVersionsWithHttpLbs,
    newGitHubLatch,
    peekGitHubLatch,
  )
import Update.Go.Lanes
  ( LaneId (..),
    LaneTarget (..),
    PlanError (..),
    RuntimeLanePlan (..),
    filterCandidateVersions,
  )
import Update.Go.ModFetch (GoModKey (..))
import Update.Go.Plan
  ( PlanProgress (..),
    noopPlanProgress,
  )
import Update.OverlayTree (withNewTreeLock)
import Update.PlanReport (newPlanNotes, noteFindings, noteUnreadable, noteUpstreamTags, observePlans, reportPlans)
import Update.Requirement (UnreadableVersion (..))
import Update.Runtime.Ceilings (KeywordTier (..))
import Update.SourceArchive (parseArchiveCommit, readArchiveCommit)
import Update.TagGuard (collectUpstreamTags, tagFindingMessage, tagFindings)
import Update.Types (EcosystemSpec (..), PackageKey (..), UpdateReport (..), UpdateSource (..), UpdateStatus (..))
import Update.UpstreamFile (UpstreamFile (..))
import Update.UpstreamStore (openUpstreamStore)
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
      testCase "two tags for one release" testTwoTagsOneRelease,
      testCase "one finding per version, a listing over the cache" testNoteFindings,
      testCase "findings are logged and recorded once" testFindingsRecorded,
      testCase "nothing found counts zero" testNothingFound,
      testCase "one unreadable version" testOneUnreadable,
      testCase "27 unreadable versions give one warning" testManyUnreadable,
      testCase "each unreadable version once, a live plan over a cached one" testUnreadableMerged,
      testGroup
        "Properties"
        [ testProperty (T.unpack name <> ": stopping early gives the plan of reading every version") (propStopEarly walk)
        | (name, _, walk) <- walks
        ]
    ]

integrationTests :: TestTree
integrationTests =
  testGroup
    "UpstreamTag"
    $ [ testCase "outdated reports live and cached findings alike" testOutdatedFindings,
        testCase "outdated and update report cached unreadable versions" testUnreadableCached,
        testCase "a plan that fails after a skip" testSkipThenFail,
        testCase "a skip does not change output or exit status" testSkipOutput
      ]
      <> [ testGroup
             (T.unpack name)
             [ testCase "unreleased newest is skipped for the next" (testSkipUnreleased walk),
               testCase "local version is never looked up" (testLocalNotLookedUp walk),
               testCase "nothing newer needs no lookup" (testNothingNewer walk),
               testCase "skips read the newest local date once" (testLocalDateOnce walk),
               testCase "newest fills every lane with one lookup" (testOneLookup walk),
               testCase "lookup error fails the package" (testLookupError walk),
               testCase "deleted local tag is still reported" (testDeletedLocalTag walk),
               testCase "unreadable versions are passed over" (testPassedOver reason walk),
               testCase "every newer version is unreadable" (testNoneReadable reason walk),
               testCase "an unreadable local version fails the package" (testUnreadableLocal reason walk),
               testCase "a local version that is not needed is not read" (testUnneededLocal walk)
             ]
         | (name, reason, walk) <- walks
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

goModOf :: Need -> UpstreamFile
goModOf = \case
  Any -> FileBody "module x\ngo 1.26.0\n"
  Testing -> FileBody "module x\ngo 1.26.5\n"
  Future -> FileBody "module x\ngo 1.99.0\n"
  Unread -> FileMissing

-- | How a planner is run: fake release answers, listed tags, local versions.
type Walk =
  DepsPlanOps ->
  PlanProgress ->
  [EbuildVersion] ->
  IO (Either PlanError RuntimeLanePlan)

source :: UpdateSource
source = GitHub "o" "r" "v"

-- | Each walk, with the reason it gives for an 'Unread' version.
walks :: [(T.Text, T.Text -> T.Text, Walk)]
walks =
  [ ("shared walk", noGoMod, \ops progress locals -> planDepsPackageWithProgressDonor ops progress (Go Nothing) source locals [] Nothing),
    ("Uv walk", const "no requires-python in uv.lock or pyproject.toml", \ops progress locals -> planDepsPackageWithProgressDonor ops progress (Uv Nothing) source locals [] Nothing),
    ("Pdm walk", const "no requires-python in pdm.lock or pyproject.toml", \ops progress locals -> planDepsPackageWithProgressDonor ops progress (Pdm Nothing) source locals [] Nothing)
  ]

noGoMod :: T.Text -> T.Text
noGoMod pv = "tag v" <> pv <> " has no go.mod"

-- | What the sources of a tag say about the runtime.
data Need
  = -- | It fits every lane.
    Any
  | -- | It fits the testing lanes only.
    Testing
  | -- | It fits no lane.
    Future
  | -- | They do not say.
    Unread
  deriving (Eq, Show)

data WalkRun = WalkRun
  { wrResult :: Either PlanError RuntimeLanePlan,
    -- | Tags whose release was looked up, in order.
    wrLookups :: [T.Text],
    -- | Commits whose date was read, in order.
    wrDates :: [T.Text],
    -- | Tags whose requirement was read, in order.
    wrRead :: [T.Text],
    -- | What the progress hooks reported.
    wrTags :: Maybe UpstreamTags,
    wrUnreadable :: [[UnreadableVersion]]
  }

-- | Date of every commit except that of the local version 2.5.1.
commitDate, localDate :: UTCTime
commitDate = utc "2026-12-20T08:00:00Z"
localDate = utc "2026-12-10T08:00:00Z"

-- | Plan against @listed@ tags. Every tag's sources fit every lane, and only
-- a listed tag has sources.
runWalk :: Walk -> [T.Text] -> [T.Text] -> (T.Text -> Either T.Text Bool) -> IO WalkRun
runWalk walk listed = runWalkNeeds walk [(pv, Any) | pv <- listed]

-- | 'runWalk' with released versions that need these runtimes.
runNeeds :: Walk -> [(T.Text, Need)] -> [T.Text] -> IO WalkRun
runNeeds walk listed locals = runWalkNeeds walk listed locals (const (Right True))

runWalkNeeds :: Walk -> [(T.Text, Need)] -> [T.Text] -> (T.Text -> Either T.Text Bool) -> IO WalkRun
runWalkNeeds walk listed locals released =
  withSystemTempDirectory "tag-walk" $ \tmp -> do
    let tree = tmp </> "gentoo"
        pyDir = tree </> "dev-lang" </> "python"
        upstream = taggedVersions source (map (ver . fst) listed)
        needOf tag = lookup tag [("v" <> pv, need) | (pv, need) <- listed]
    createDirectoryIfMissing True pyDir
    TIO.writeFile (pyDir </> "python-3.13.1.ebuild") "SLOT=\"3.13\"\nKEYWORDS=\"amd64 ~arm64\"\n"
    TIO.writeFile (pyDir </> "python-3.14.0.ebuild") "SLOT=\"3.14\"\nKEYWORDS=\"~amd64 ~arm64\"\n"
    store <- openUpstreamStore (\_ -> pure ()) (tmp </> "store")
    base <- productionDepsPlanOps everyArchitectureStays store tree Nothing Nothing
    goCache <- newMVar (Just (dualArchGoCeilings (Just "1.26.3") (Just "1.26.5")))
    lookups <- newIORef []
    dates <- newIORef []
    readTags <- newIORef []
    reported <- newIORef Nothing
    unreadable <- newIORef []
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
              dpoFetchGoMod = \key -> do
                modifyIORef' readTags (<> [gmkTag key])
                pure (goModOf (fromMaybe Any (needOf (gmkTag key)))),
              dpoFetchFile = \_ _ tag file -> do
                modifyIORef' readTags (<> [tag])
                pure $ case (file, needOf tag) of
                  ("uv.lock", Just need) -> FileBody ("version = 1\n" <> foldMap (T.append "requires-python = ") (python need))
                  ("pdm.lock", Just need) -> FileBody ("[metadata]\n" <> foldMap (T.append "requires_python = ") (python need))
                  _ -> FileMissing,
              dpoProbeUvSync = \_ _ _ _ slots -> pure (Right (Set.fromList slots)),
              dpoGoCeilingsCache = goCache
            }
        progress =
          noopPlanProgress
            { ppOnUpstreamTags = writeIORef reported . Just,
              ppOnUnreadable = \versions -> modifyIORef' unreadable (<> [versions])
            }
    result <- walk ops progress (map ver locals)
    WalkRun result . reverse
      <$> readIORef lookups
      <*> (reverse <$> readIORef dates)
      <*> (nubOrd <$> readIORef readTags)
      <*> readIORef reported
      <*> readIORef unreadable
  where
    python = \case
      Any -> Just "\">=3.13\"\n"
      Testing -> Just "\">=3.14\"\n"
      Future -> Just "\">=3.99\"\n"
      Unread -> Nothing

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

-- | These versions, as a walk reports them.
unreadVersions :: (T.Text -> T.Text) -> [T.Text] -> [UnreadableVersion]
unreadVersions reason pvs = [UnreadableVersion (ver pv) (reason pv) | pv <- pvs]

testPassedOver :: (T.Text -> T.Text) -> Walk -> IO ()
testPassedOver reason walk = for_ examples $ \(label, listed, planned, skipped) -> do
  run <- runNeeds walk listed ["2.5.1"]
  plan <- assertRight label (wrResult run)
  assertEq (label <> ": planned") (map ver planned) (glpUniquePVs plan)
  assertEq (label <> ": in the plan") (Just (unreadVersions reason skipped)) (glpUnreadable plan)
  assertEq (label <> ": hook, once") [unreadVersions reason skipped] (wrUnreadable run)
  where
    examples =
      [ ("the newest", [("2.7.0", Unread), ("2.6.6", Any), ("2.5.1", Any)], ["2.6.6"], ["2.7.0"]),
        ("several", [("2.8.0", Unread), ("2.7.0", Unread), ("2.6.6", Any), ("2.5.1", Any)], ["2.6.6"], ["2.8.0", "2.7.0"]),
        ("between two lanes", [("2.8.0", Testing), ("2.7.0", Unread), ("2.6.6", Any), ("2.5.1", Any)], ["2.6.6", "2.8.0"], ["2.7.0"]),
        ("none", [("2.6.6", Any), ("2.5.1", Any)], ["2.6.6"], [])
      ]

-- | Planning fails after the walk, and still reports what it passed over.
testNoneReadable :: (T.Text -> T.Text) -> Walk -> IO ()
testNoneReadable reason walk = do
  run <- runNeeds walk [("2.8.0", Unread), ("2.7.0", Unread), ("2.5.1", Future)] ["2.5.1"]
  assertEq "nothing to plan" (Left PlanZeroPlannedPVs) (void (wrResult run))
  assertEq "hook" [unreadVersions reason ["2.8.0", "2.7.0"]] (wrUnreadable run)

testUnreadableLocal :: (T.Text -> T.Text) -> Walk -> IO ()
testUnreadableLocal reason walk = do
  run <- runNeeds walk [("2.8.0", Unread), ("2.7.0", Unread), ("2.5.1", Any)] ["2.7.0-r1", "2.5.1"]
  assertEq
    "names the version and the reason"
    (Left (PlanProbeFailed ("cannot read what 2.7.0 in the overlay needs: " <> reason "2.7.0")))
    (void (wrResult run))
  assertEq "no older version is read" ["v2.8.0", "v2.7.0"] (wrRead run)
  assertEq "only the newer one was passed over" [unreadVersions reason ["2.8.0"]] (wrUnreadable run)

testUnneededLocal :: Walk -> IO ()
testUnneededLocal walk = do
  run <- runNeeds walk [("2.8.0", Any), ("2.7.0", Unread)] ["2.7.0"]
  plan <- assertRight "plan" (wrResult run)
  assertEq "newest" [ver "2.8.0"] (glpUniquePVs plan)
  assertEq "only the newest is read" ["v2.8.0"] (wrRead run)
  assertEq "nothing passed over" [[]] (wrUnreadable run)

-- | A walk reads the versions from the newest on and stops when every lane has
-- one. Its plan is still the plan of reading them all: the newest version that
-- fits, for each lane. The oldest version is in the overlay, so it can be read.
propStopEarly :: Walk -> Property
propStopEarly walk = checkCoverage . forAllShrink generate reduce $ \(newer, oldest) ->
  let needs = newer <> [oldest]
      listed = [("1." <> T.pack (show n) <> ".0", need) | (n, need) <- zip [length needs, length needs - 1 ..] needs]
      newest fitting = listToMaybe [ver pv | (pv, need) <- listed, need `elem` fitting]
      stable = newest [Any]
      testing = newest [Any, Testing]
      -- A version for the stable lanes also fits the testing lanes, so the
      -- first of those fills the last lane.
      (before, fromLast) = break ((== Any) . snd) listed
      wanted = map (("v" <>) . fst) (before <> take 1 fromLast)
   in cover 25 (length wanted < length listed) "stops before the last version"
        . cover 10 (isJust stable && stable /= testing) "the lanes get different versions"
        . cover 3 (isNothing testing) "nothing to plan"
        . ioProperty
        $ do
          run <- runNeeds walk listed ["1.1.0"]
          let lanes plan = nubOrd [(liTier (ltLane lane), ltPackagePV lane) | lane <- glpLanes plan]
          pure $
            (lanes <$> wrResult run, wrRead run)
              === (if isNothing testing then Left PlanZeroPlannedPVs else Right [(Plain, stable), (Tilde, testing)], wanted)
  where
    generate = do
      count <- choose (0, 7)
      (,) <$> vectorOf count (elements [Any, Testing, Future, Unread]) <*> elements [Any, Testing, Future]
    reduce (newer, oldest) = map (,oldest) (shrinkList (const []) newer)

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

-- | dolt tagged one release both ways.
testTwoTagsOneRelease :: IO ()
testTwoTagsOneRelease = do
  let tag name = "{\"name\":\"" <> name <> "\",\"commit\":{\"sha\":\"" <> T.unpack recorded <> "\",\"url\":\"u\"}}"
      http _ = pure . Right . fakeResponse 200 . L8.pack $ "[" <> tag "v1" <> "," <> tag "v1.0.0" <> "," <> tag "v0.9.0" <> "]"
      planned locals = filterCandidateVersions (map ver locals) . map upVersion
  listed <- assertRight "listing" =<< listGitHubVersionsWithHttpLbs http Nothing (GitHub "dolthub" "dolt" "v")
  assertEq "neither is newer than the ebuild" (Right [ver "1.0.0"]) (planned ["1.0.0"] listed)
  assertEq "nor than an ebuild of the short form" (Right [ver "1"]) (planned ["1"] listed)
  let known = collectUpstreamTags [ver "1.0.0"] listed [] Nothing
  assertEq "both name the version" (Just "v1", Just "v1.0.0") (case utKnown known of [a, b] -> (upTag a, upTag b); _ -> (Nothing, Nothing))
  assertEq "the tag of the ebuild has not changed" [] (tagFindings False (utc "2026-12-23T12:00:00Z") known "dolt" [(ver "1.0.0-r1", taggedBody (Just recorded))])

testNoteFindings :: IO ()
testNoteFindings = do
  now <- getCurrentTime
  notes <- newPlanNotes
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
    notes <- newPlanNotes
    noteUpstreamTags notes key False tags
    noteUpstreamTags notes key False tags
    reportPlans pcfg tagFindingMessage notes local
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
    notes <- newPlanNotes
    noteUpstreamTags notes (PackageKey "dev-util/crush") False (UpstreamTags [] [] Nothing)
    reportPlans pcfg tagFindingMessage notes Map.empty
    readLog
  assertEq "no log line" [] logged
  assertEq "no event" [] (filter (== "upstream_tag") (map evKind evs))
  assertEq "both zero" (Just (Number 0), Just (Number 0)) =<< tagCounters evs

-- | Report these notes: the log lines, the @unreadable_version@ events and
-- their counter.
reportUnread :: [(Bool, [UnreadableVersion])] -> IO ([(Severity, T.Text)], [Event], Maybe Value)
reportUnread seen = do
  (logged, evs) <- withRecorded $ \m -> do
    (pcfg, readLog) <- loggingProgress m
    notes <- newPlanNotes
    for_ seen (uncurry (noteUnreadable notes (PackageKey "dev-util/beads")))
    reportPlans pcfg tagFindingMessage notes Map.empty
    readLog
  (logged,unreadEvents evs,) <$> unreadCounter evs

unreadEvents :: [Event] -> [Event]
unreadEvents = filter ((== "unreadable_version") . evKind)

unreadCounter :: [Event] -> IO (Maybe Value)
unreadCounter evs = do
  footer <- footerOf evs
  case field "counters" footer of
    Just (Object cs) -> pure (KM.lookup "unreadable_versions" cs)
    other -> fail ("counters: " <> show other)

testOneUnreadable :: IO ()
testOneUnreadable = do
  (logged, evs, count) <- reportUnread [(False, unreadVersions noGoMod ["2.4.0"])]
  assertEq "one warning" [(Warning, "dev-util/beads: skipped 2.4.0: tag v2.4.0 has no go.mod")] logged
  assertEq
    "the event"
    [[Just (String "dev-util/beads"), Just (String "2.4.0"), Just (String "tag v2.4.0 has no go.mod"), Just (Bool False)]]
    [map (`field` e) ["package", "version", "reason", "from_cache"] | e <- evs]
  assertEq "counter" (Just (Number 1)) count
  (noLines, noEvents, zero) <- reportUnread [(False, [])]
  assertEq "nothing skipped" ([], 0, Just (Number 0)) (noLines, length noEvents, zero)

testManyUnreadable :: IO ()
testManyUnreadable = do
  let pvs = ["0." <> T.pack (show n) <> ".0" | n <- [180, 179 .. 154 :: Int]]
  (logged, evs, count) <- reportUnread [(False, unreadVersions noGoMod pvs)]
  assertEq "a warning for the newest" [(Warning, "dev-util/beads: skipped 0.180.0 and 26 more: tag v0.180.0 has no go.mod")] (take 1 logged)
  assertEq "the others at info level" [(Info, "dev-util/beads: skipped " <> pv <> ": " <> noGoMod pv) | pv <- drop 1 pvs] (drop 1 logged)
  assertEq "an event for each" [(Just (String pv), Just (String (noGoMod pv))) | pv <- pvs] [(field "version" e, field "reason" e) | e <- evs]
  assertEq "counter" (Just (Number 27)) count

testUnreadableMerged :: IO ()
testUnreadableMerged = do
  (logged, evs, count) <-
    reportUnread
      [ (True, unreadVersions (const "old reason") ["2.4.0", "2.2.0"]),
        (False, unreadVersions noGoMod ["2.4.0", "2.3.0"]),
        (False, unreadVersions noGoMod ["2.4.0"])
      ]
  assertEq
    "log lines, newest first"
    [ (Warning, "dev-util/beads: skipped 2.4.0 and 2 more: tag v2.4.0 has no go.mod"),
      (Info, "dev-util/beads: skipped 2.3.0: tag v2.3.0 has no go.mod"),
      (Info, "dev-util/beads: skipped 2.2.0: old reason")
    ]
    logged
  assertEq "from the cache" (map (Just . Bool) [False, False, True]) (map (field "from_cache") evs)
  assertEq "counter" (Just (Number 3)) count

-- | What a command that plans crush did.
data CrushRun a = CrushRun
  { crResult :: a,
    -- | Tags whose @go.mod@ was requested.
    crRead :: [T.Text],
    crLog :: [(Severity, T.Text)],
    crFromCache :: [Maybe Value],
    crCounter :: Maybe Value
  }

-- | Plan crush, which is in the overlay at 1.0.0, and report as the commands
-- do. The check cache in @tmp@ is kept.
runCrush :: FilePath -> [(T.Text, Need)] -> (ProgressConfig -> DepsPlanOps -> CheckCacheHandle -> [Ebuild] -> IO a) -> IO (CrushRun a)
runCrush tmp listed act = do
  let overlay = tmp </> "ov"
      pkgDir = overlay </> "dev-util" </> "crush"
      ebuilds = [Ebuild "dev-util" "crush" "1.0.0" (pkgDir </> "crush-1.0.0.ebuild")]
  createDirectoryIfMissing True pkgDir
  for_ ebuilds $ \e -> TIO.writeFile (ebuildPath e) (taggedBody Nothing)
  store <- scratchStore
  base <- productionDepsPlanOps everyArchitectureStays store (tmp </> "tree") Nothing (Just overlay)
  goCache <- newMVar (Just (dualArchGoCeilings (Just "1.26.3") (Just "1.26.5")))
  (cache, _) <- openCheckCacheAt getCurrentTime (Just (tmp </> "cache")) (CacheTtl 300) False overlay
  readTags <- newIORef []
  let ops =
        base
          { dpoListVersions = \src -> pure (Right (taggedVersions src (map (ver . fst) listed))),
            dpoReleases = fullyReleased,
            dpoFetchGoMod = \key -> do
              modifyIORef' readTags (<> [gmkTag key])
              pure (maybe FileMissing goModOf (lookup (T.drop 1 (gmkTag key)) listed)),
            dpoGoCeilingsCache = goCache
          }
  ((result, logged), evs) <- withRecorded $ \m -> do
    (pcfg, readLog) <- loggingProgress m
    notes <- newPlanNotes
    result <- act pcfg (observePlans notes ops) cache ebuilds
    flushCheckCache cache
    reportPlans pcfg tagFindingMessage notes (groupByPackage ebuilds)
    (result,) <$> readLog
  CrushRun result
    <$> readIORef readTags
    <*> pure logged
    <*> pure (map (field "from_cache") (unreadEvents evs))
    <*> unreadCounter evs

-- | The check of @outdated@: what it prints, and why it fails.
outdatedCrush :: ProgressConfig -> DepsPlanOps -> CheckCacheHandle -> [Ebuild] -> IO ([UpdateReport], [T.Text], Maybe T.Text)
outdatedCrush pcfg ops cache ebuilds = do
  reports <- checkOverlayWithDepsPlan 1 noopMultiHandle (\_ -> pure (Left "not a GitMv package")) ops cache ebuilds
  printed <- newIORef []
  latch <- newGitHubLatch
  failure <- usingLoggerT (pcLogger pcfg) (reportOutdated (\line -> modifyIORef' printed (<> [line])) (\_ -> pure []) latch reports)
  (reports,,failure) <$> readIORef printed

-- | The planning of @update@.
updateCrush :: ProgressConfig -> DepsPlanOps -> CheckCacheHandle -> [Ebuild] -> IO ()
updateCrush _ ops cache ebuilds =
  for_ (groupNewest ebuilds) $
    planPackage
      PlanEnv
        { peFetcher = \_ -> pure (Left "not a GitMv package"),
          peDepsPlanOps = ops,
          peCheckCache = cache,
          peNetJobs = 1,
          peMulti = noopMultiHandle,
          peSelectedKeys = map peKey (groupNewest ebuilds),
          peObserveTree = withNewTreeLock
        }
      (groupByPackage ebuilds)

-- | A cached plan reports its unreadable versions again without reading them.
-- An entry of an older build does not have them, and is planned once more.
testUnreadableCached :: IO ()
testUnreadableCached = do
  check "outdated" (\pcfg ops cache -> void . outdatedCrush pcfg ops cache)
  check "update" updateCrush
  where
    check name plan = withSystemTempDirectory "om-unreadable-" $ \tmp -> do
      let run = runCrush tmp [("2.0.0", Unread), ("1.0.0", Any)] plan
          expect label requested cached = do
            got <- run
            let about what = name <> ", " <> label <> ": " <> what
            assertEq (about "requests") requested (crRead got)
            assertEq (about "log") [(Warning, "dev-util/crush: skipped 2.0.0: tag v2.0.0 has no go.mod")] (crLog got)
            assertEq (about "from the cache") [Just (Bool cached)] (crFromCache got)
            assertEq (about "counter") (Just (Number 1)) (crCounter got)
          both = ["v2.0.0", "v1.0.0"]
      expect "live" both False
      expect "cached" [] True
      files <- map ((tmp </> "cache") </>) . filter ((== ".json") . takeExtension) <$> listDirectory (tmp </> "cache")
      assertEq (name <> ": one cache file") 1 (length files)
      for_ files $ \file -> do
        entry <- TIO.readFile file
        assertTrue (name <> ": the field is stored") ("\"unreadable_versions\"" `T.isInfixOf` entry)
        TIO.writeFile file (T.replace "\"unreadable_versions\"" "\"not_a_field\"" entry)
      expect "older entry" both False
      expect "rewritten entry" [] True

testSkipThenFail :: IO ()
testSkipThenFail = withSystemTempDirectory "om-skip-fail-" $ \tmp -> do
  run <- runCrush tmp [("2.0.0", Unread), ("1.0.0", Future)] outdatedCrush
  let (reports, printed, _) = crResult run
  assertEq "the package fails" [True] [case reportStatus r of FetchError _ -> True; _ -> False | r <- reports]
  assertEq "nothing is offered" [] printed
  assertEq "the skip is logged" [(Warning, "dev-util/crush: skipped 2.0.0: tag v2.0.0 has no go.mod")] (filter (("skipped" `T.isInfixOf`) . snd) (crLog run))

testSkipOutput :: IO ()
testSkipOutput = do
  let outdated listed = withSystemTempDirectory "om-skip-output-" $ \tmp -> runCrush tmp listed outdatedCrush
      output run = let (_, printed, failure) = crResult run in (printed, failure)
      readable = [("2.0.0", Any), ("1.0.0", Any)]
  with <- outdated (("3.0.0", Unread) : readable)
  without <- outdated readable
  assertEq "a warning" [Warning] (map fst (crLog with))
  assertEq "no warning" [] (crLog without)
  assertEq "same standard output and exit status" (output without) (output with)
  assertTrue "2.0.0 is offered" (any ("2.0.0" `T.isInfixOf`) (fst (output with)))
  assertEq "exit status 0" Nothing (snd (output with))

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
        store <- scratchStore
        base <- productionDepsPlanOps everyArchitectureStays store (tmp </> "tree") Nothing (Just overlay)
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
          notes <- newPlanNotes
          reports <- checkOverlayWithDepsPlan 1 noopMultiHandle (\_ -> pure (Left "not a GitMv package")) (observePlans notes ops) cache ebuilds
          flushCheckCache cache
          reportPlans pcfg tagFindingMessage notes (Map.singleton (PackageKey "dev-util/crush") ebuilds)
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
