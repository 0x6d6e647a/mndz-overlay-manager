{-# LANGUAGE OverloadedStrings #-}

-- | Whole @update@ runs that publish an architecture change.
module Test.ArchitectureRuns (integrationTests) where

import CLI.Progress (ProgressConfig (..), noopMultiHandle)
import CLI.Results (reportOutcomes, reportOutdated)
import Colog (LogAction (..), Message, Msg (..), Severity (..), usingLoggerT)
import Control.Monad (when)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BSC
import Data.ByteString.Lazy qualified as LBS
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Text.IO qualified as TIO
import Network.HTTP.Client (Response, path)
import Overlay.Version (parseEbuildVersion)
import System.Directory (doesFileExist, removeFile)
import System.FilePath ((</>))
import Test.Assert (assertEq, assertTrue)
import Test.HttpFake (fakeResponse)
import Test.LeftoverRuns hiding (integrationTests)
import Test.Support (architecturesWithout, collectEbuilds, fakeCommit, fakeTagArchive, grokBotFeed)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Apply.TestSupport (Architectures (..), FlagRule (..))
import Update.Architectures.Plan (EbuildRule (..), ReadEbuildRule)
import Update.Assets.Hash (digestSHA512, hashBytes)
import Update.Check (checkOverlayWithDepsPlan, productionFetcherWithLatch)
import Update.Deps.Plan (DepsPlanOps (..))
import Update.GitHub (newGitHubLatch)
import Update.Runtime.Ceilings (Arch)
import Update.Spine (UpdateSpineDeps (..))
import Update.Types (packageKeyText)

integrationTests :: TestTree
integrationTests =
  testGroup
    "Architecture runs"
    [ testCase "only the architectures of a version change" testOnlyArchitectures,
      testCase "a new version carries the change" testNewVersion,
      testCase "a renamed package gets the architectures of its policy" testRenamedRevision,
      testCase "a new version of a renamed package carries the change" testRenamedVersion,
      testCase "a listed architecture without its dependencies" testRenamedDrops,
      testCase "a flag rule is a new revision" testFlagRule,
      testCase "no download for a listed architecture" testNoDownload,
      testCase "a pinned older version stays as it is" testPinnedVersion,
      testCase "a held revision is tried again" testHeldRevision,
      testCase "a recorded archive that is not cached is downloaded again" testArchiveNotCached,
      testCase "a downloaded archive has to be the published one" testArchiveDiffers,
      testCase "an update stops at the version of every architecture" testWaitingUpdate,
      testCase "waiting for an architecture is no work" testWaitingIsCurrent,
      testCase "waiting for an architecture that is behind the overlay" testWaitingAhead,
      testCase "an apt index that is behind" testWaitingApt,
      testCase "one feed fails" testWaitingFeedFails
    ]

-- | The world with this answer about architectures.
withRule :: World -> ReadEbuildRule -> World
withRule w rule = w `with` \deps -> deps {usdDepsPlanOps = (usdDepsPlanOps deps) {dpoReadEbuildRule = rule}}

-- | As 'withRule', for one package. The others keep their architectures.
withRuleFor :: T.Text -> World -> ReadEbuildRule -> World
withRuleFor package w rule = w `withRule` \key -> (if packageKeyText key == package then rule else architecturesWithout []) key

-- | What @outdated@ prints. It logs nothing.
outdated :: World -> IO [T.Text]
outdated w = do
  (printed, logged) <- outdatedWithLog w
  assertEq "nothing logged" [] logged
  pure printed

-- | What @outdated@ prints and logs. It exits with status 1 when it logs an
-- error.
outdatedWithLog :: World -> IO ([T.Text], [(Severity, T.Text)])
outdatedWithLog w = do
  ebuilds <- either (assertFailure . show) pure =<< collectEbuilds (wOverlay w)
  let deps = wDeps w
  latch <- newGitHubLatch
  printed <- newIORef []
  logged <- newIORef []
  reports <- checkOverlayWithDepsPlan 1 noopMultiHandle (usdFetcher deps) (usdDepsPlanOps deps) (usdCheckCache deps) ebuilds
  failure <- usingLoggerT (logTo logged) (reportOutdated (\line -> modifyIORef' printed (<> [line])) (\_ -> pure []) latch reports)
  log' <- readIORef logged
  assertEq "exit status" (Error `elem` map fst log') (isJust failure)
  (,log') <$> readIORef printed

logTo :: IORef [(Severity, T.Text)] -> LogAction IO Message
logTo ref = LogAction (\m -> atomicModifyIORef' ref (\seen -> (seen <> [(msgSeverity m, msgText m)], ())))

-- | One @update@ and the warnings of the whole run, those about outcomes
-- included.
updateWithWarnings :: World -> [T.Text] -> IO (Done, [T.Text])
updateWithWarnings w selection = do
  logged <- newIORef []
  done <- update (w `with` \deps -> deps {usdProgress = (usdProgress deps) {pcLogger = logTo logged}}) selection
  _ <- usingLoggerT (logTo logged) (reportOutcomes (\_ -> pure ()) (\_ -> pure []) (dnOutcomes done))
  seen <- readIORef logged
  pure (done, [text | (Warning, text) <- seen])

ebuildText :: World -> T.Text -> T.Text -> IO T.Text
ebuildText w key pv = TIO.readFile (wOverlay w </> T.unpack key </> T.unpack (T.drop 1 (T.dropWhile (/= '/') key) <> "-" <> pv <> ".ebuild"))

keywordsOf :: World -> T.Text -> T.Text -> IO [T.Text]
keywordsOf w key pv = filter ("KEYWORDS=" `T.isPrefixOf`) . T.lines <$> ebuildText w key pv

-- | One run publishes this revision, prints what @outdated@ printed, and the
-- next run finds nothing to do.
publishesRevision :: World -> T.Text -> T.Text -> T.Text -> IO ()
publishesRevision w key version line = do
  before <- length <$> subjects w
  assertEq "outdated" [line] =<< outdated w
  done <- update w [key]
  assertNoFailure done
  assertEq "update" [line] (dnPrinted done)
  assertEq "gated" ["gate " <> key <> " " <> version] (filter ("gate " `T.isPrefixOf`) (dnEvents done))
  assertEq "one commit" [key <> ": " <> version] . drop before =<< subjects w
  assertEq "outdated afterwards" [] =<< outdated w

testOnlyArchitectures :: IO ()
testOnlyArchitectures =
  withWorld [bun "1.5.0", opencodePinning "1.0.0" "1.5.0"] $ \w -> do
    assertNoFailure =<< update w []
    assertEq "up to date" [] =<< outdated w
    publishesRevision (withRuleFor opencode w (architecturesWithout ["arm64"])) opencode "2.0.0-r1" "dev-util/opencode 2.0.0 -> 2.0.0-r1 (drops arm64: no a/b)"
    assertEq "the old revision is gone" ["2.0.0-r1"] =<< versions w opencode
    assertEq "keywords" ["KEYWORDS=\"~amd64\""] =<< keywordsOf w opencode "2.0.0-r1"
    publishesRevision w opencode "2.0.0-r2" "dev-util/opencode 2.0.0-r1 -> 2.0.0-r2 (adds arm64)"
    assertEq "replaced again" ["2.0.0-r2"] =<< versions w opencode

testNewVersion :: IO ()
testNewVersion =
  withWorld [bun "1.5.0", opencodePinning "1.0.0" "1.5.0"] $ \w0 -> do
    let w = withRuleFor opencode w0 (architecturesWithout ["arm64"])
    lines_ <- outdated w
    done <- update w [opencode]
    assertNoFailure done
    assertEq "no revision of 1.0.0" ["dev-util/opencode: 2.0.0", pruneSubject opencode] =<< subjects w
    assertEq "one version" ["2.0.0"] =<< versions w opencode
    assertEq "keywords" ["KEYWORDS=\"~amd64\""] =<< keywordsOf w opencode "2.0.0"
    assertTrue ("the usual lines: " <> show (lines_, dnPrinted done)) (not (null lines_) && not (any ("arm64" `T.isInfixOf`) (lines_ <> dnPrinted done)))

denoAmd64 :: T.Text -> Fixture
denoAmd64 pv = (denoBin, pv, "EAPI=8\nSLOT=\"0\"\nKEYWORDS=\"-* ~amd64\"\nIUSE=\"extra\"\n")

testRenamedRevision :: IO ()
testRenamedRevision =
  withWorld [denoAmd64 "2.9.10"] $ \w -> do
    publishesRevision w denoBin "2.9.10-r1" "dev-lang/deno-bin 2.9.10 -> 2.9.10-r1 (adds arm64)"
    assertEq "one version" ["2.9.10-r1"] =<< versions w denoBin
    assertEq "keywords" ["KEYWORDS=\"-* ~amd64 ~arm64\""] =<< keywordsOf w denoBin "2.9.10-r1"

testRenamedVersion :: IO ()
testRenamedVersion =
  withWorld [denoAmd64 "2.9.10"] $ \w0 -> do
    let w = w0 `with` \deps -> deps {usdFetcher = upstream "1.5.0" "2.9.11"}
    publishesRevision w denoBin "2.9.11" "dev-lang/deno-bin 2.9.10 -> 2.9.11"
    assertEq "one version" ["2.9.11"] =<< versions w denoBin
    assertEq "keywords" ["KEYWORDS=\"-* ~amd64 ~arm64\""] =<< keywordsOf w denoBin "2.9.11"

testRenamedDrops :: IO ()
testRenamedDrops =
  withWorld [deno "2.9.10"] $ \w0 -> do
    let w = w0 `withRule` architecturesWithout ["arm64"]
    publishesRevision w denoBin "2.9.10-r1" "dev-lang/deno-bin 2.9.10 -> 2.9.10-r1 (drops arm64: no a/b)"
    assertEq "keywords" ["KEYWORDS=\"~amd64\""] =<< keywordsOf w denoBin "2.9.10-r1"

testFlagRule :: IO ()
testFlagRule =
  withWorld [denoAmd64 "2.9.10"] $ \w0 -> do
    let refusing arches _ _ = pure (Right EbuildRule {erArchitectures = \stay -> Architectures stay Map.empty (Set.fromList [FlagRule "extra" False arch | arch <- arches]), erWithoutDownload = const Set.empty})
        w = w0 `withRule` refusing ["arm64"]
        block = "# Flags without their dependencies on an architecture\nREQUIRED_USE+=\" arm64? ( !extra )\"\n"
    publishesRevision w denoBin "2.9.10-r1" "dev-lang/deno-bin 2.9.10 -> 2.9.10-r1 (adds arm64; refuses extra on arm64)"
    assertTrue "in the ebuild" . (block `T.isInfixOf`) =<< ebuildText w denoBin "2.9.10-r1"
    publishesRevision w0 denoBin "2.9.10-r2" "dev-lang/deno-bin 2.9.10-r1 -> 2.9.10-r2 (frees extra on arm64)"
    assertTrue "gone" . not . ("REQUIRED_USE" `T.isInfixOf`) =<< ebuildText w denoBin "2.9.10-r2"

withoutDownloadFor :: [Arch] -> ReadEbuildRule
withoutDownloadFor arches key file = fmap (\rule -> rule {erWithoutDownload = Set.intersection (Set.fromList arches)}) <$> architecturesWithout [] key file

testNoDownload :: IO ()
testNoDownload =
  withWorld [denoAmd64 "2.9.10", bun "1.4.4"] $ \w0 -> do
    let w = w0 `withRule` \key file -> withoutDownloadFor ["arm64" | "deno-bin" `T.isInfixOf` T.pack file] key file
    done <- update w []
    assertEq "deno-bin alone fails" (Just "1 package failed: dev-lang/deno-bin") (dnFailure done)
    assertEq "reason" ["SRC_URI has no download for arm64"] (failures done)
    assertEq "the other package" ["dev-lang/bun-bin: 1.5.0"] =<< subjects w
    assertEq "unchanged" ["KEYWORDS=\"-* ~amd64\""] =<< keywordsOf w denoBin "2.9.10"

-- | Bun 1.4.4 is only there for opencode's pin.
testPinnedVersion :: IO ()
testPinnedVersion =
  withWorld [bun "1.4.4", bun "1.5.0", opencodePinning "1.0.0" "1.4.4"] $ \w0 -> do
    let w = w0 `withRule` architecturesWithout ["arm64"]
    done <- update w [bunBin]
    assertNoFailure done
    assertEq "one line" ["dev-lang/bun-bin 1.5.0 -> 1.5.0-r1 (drops arm64: no a/b)"] (dnPrinted done)
    assertEq "both versions" ["1.4.4", "1.5.0-r1"] =<< versions w bunBin
    assertEq "the pinned one is unchanged" ["KEYWORDS=\"~amd64 ~arm64\""] =<< keywordsOf w bunBin "1.4.4"

testHeldRevision :: IO ()
testHeldRevision =
  withWorld [denoAmd64 "2.9.10"] $ \w -> do
    held <- update (w `with` \deps -> deps {usdWithGate = gating (wEvents w) (const (Just "deno-bin-2.9.10-r1: fail: version"))}) []
    assertEq "deno-bin fails" (Just "1 package failed: dev-lang/deno-bin") (dnFailure held)
    assertTrue ("held: " <> show (failures held)) (any ("held" `T.isInfixOf`) (failures held))
    assertEq "nothing printed" [] (dnPrinted held)
    assertEq "the old version stays" ["2.9.10"] =<< versions w denoBin
    publishesRevision w denoBin "2.9.10-r1" "dev-lang/deno-bin 2.9.10 -> 2.9.10-r1 (adds arm64)"

archiveName :: FilePath
archiveName = "opencode-2.0.0.tar.gz"

-- | opencode's source as GitHub serves it now. The files next to the source
-- differ, not the commit.
servedArchive :: BS.ByteString -> BS.ByteString
servedArchive more = fakeTagArchive (Just (fakeCommit (parseEbuildVersion "2.0.0"))) <> more

-- | The world where opencode is up to date, its archive is in the Manifest and
-- the distfiles are empty. Like Portage, the @ebuild@ command downloads only
-- what the Manifest does not record.
withArchiveGone :: BS.ByteString -> (World -> IO a) -> IO a
withArchiveGone served action =
  withWorld [bun "1.5.0", opencodePinning "1.0.0" "1.5.0"] $ \w0 -> do
    let path = usdDistDir (wDeps w0) </> archiveName
        manifest pkgDir = do
          before <- filter ((== ["DIST", T.pack archiveName]) . take 2 . T.words) . T.lines <$> TIO.readFile (pkgDir </> "Manifest")
          result <- writeManifest pkgDir
          when ("opencode" `T.isSuffixOf` T.pack pkgDir) $ do
            cached <- doesFileExist path
            when (null before && not cached) $ do
              note (wEvents w0) "download"
              BS.writeFile path served
            present <- doesFileExist path
            now <- if present then (\bytes -> ["DIST " <> T.pack archiveName <> " " <> T.pack (show (BS.length bytes)) <> " SHA512 " <> digestSHA512 (hashBytes bytes)]) <$> BS.readFile path else pure before
            TIO.appendFile (pkgDir </> "Manifest") (T.unlines now)
          pure result
        w = w0 `with` \deps -> deps {usdEbuildRunner = \_ pkgDir _ -> manifest pkgDir}
    assertNoFailure =<< update w []
    assertEq "up to date" [] =<< outdated w
    removeFile path
    action (withRuleFor opencode w (architecturesWithout ["arm64"]))

testArchiveNotCached :: IO ()
testArchiveNotCached = withArchiveGone (servedArchive "") $ \w -> do
  before <- TIO.readFile (wOverlay w </> "dev-util" </> "opencode" </> "Manifest")
  done <- update w [opencode]
  assertNoFailure done
  assertEq "published" ["2.0.0-r1"] =<< versions w opencode
  assertEq "one download" 1 (length (filter (== "download") (dnEvents done)))
  assertEq "the Manifest stays as it was" before =<< TIO.readFile (wOverlay w </> "dev-util" </> "opencode" </> "Manifest")

testArchiveDiffers :: IO ()
testArchiveDiffers = withArchiveGone (servedArchive "other bytes") $ \w -> do
  before <- subjects w
  done <- update w [opencode]
  assertEq
    "reason"
    ["source archive opencode-2.0.0.tar.gz is not the one that the Manifest records, although it was made from the same commit; run `rebuild dev-util/opencode` to accept it"]
    (map (T.takeWhile (/= '\n')) (failures done))
  assertEq "not gated" [] (filter ("gate " `T.isPrefixOf`) (dnEvents done))
  assertEq "nothing committed" before =<< subjects w

grokBot, claudeDesktop :: T.Text
grokBot = "dev-util/grok-bot-bin"
claudeDesktop = "dev-util/claude-desktop-bin"

grokBotAt :: T.Text -> Fixture
grokBotAt pv = (grokBot, pv, "EAPI=8\nSLOT=\"0\"\nKEYWORDS=\"-* ~amd64 ~arm64\"\nGROK_BOT_COMMIT=\"old\"\n")

-- | A world whose requests get these answers: for amd64 and for arm64.
withFeeds :: World -> LBS.ByteString -> Response LBS.ByteString -> IO World
withFeeds w amd64 arm64 = do
  latch <- newGitHubLatch
  let http req = pure (Right (if "arm64" `BSC.isInfixOf` path req then arm64 else fakeResponse 200 amd64))
  pure (w `with` \deps -> deps {usdHttp = http, usdFetcher = productionFetcherWithLatch http latch Nothing})

-- | amd64 has Grok Bot 1.17.0 and arm64 still 1.16.0, each with its commit.
withGrokBotFeeds :: World -> IO World
withGrokBotFeeds w = withFeeds w (grokBotFeed "1.17.0" "def456" "x64" "amd64") (fakeResponse 200 (grokBotFeed "1.16.0" "abc123" "arm64" "arm64"))

grokBotWaits :: T.Text
grokBotWaits = "dev-util/grok-bot-bin: using 1.16.0 until every architecture has a newer version (amd64 1.17.0, arm64 1.16.0)"

testWaitingUpdate :: IO ()
testWaitingUpdate =
  withWorld [grokBotAt "1.15.1"] $ \w0 -> do
    w <- withGrokBotFeeds w0
    let line = "dev-util/grok-bot-bin 1.15.1 -> 1.16.0"
    assertEq "outdated" ([line], [(Warning, grokBotWaits)]) =<< outdatedWithLog w
    (done, warnings) <- updateWithWarnings w [grokBot]
    assertNoFailure done
    assertEq "update" [line] (dnPrinted done)
    assertEq "one warning" [grokBotWaits] warnings
    assertEq "version" ["1.16.0"] =<< versions w grokBot
    assertTrue "the commit of 1.16.0" . ("GROK_BOT_COMMIT=\"abc123\"" `T.isInfixOf`) =<< ebuildText w grokBot "1.16.0"

testWaitingIsCurrent :: IO ()
testWaitingIsCurrent =
  withWorld [grokBotAt "1.16.0"] $ \w0 -> do
    w <- withGrokBotFeeds w0
    assertEq "outdated" ([], [(Warning, grokBotWaits)]) =<< outdatedWithLog w
    (done, warnings) <- updateWithWarnings w []
    assertNoFailure done
    assertEq "nothing printed" [] (dnPrinted done)
    assertEq "one warning, and none that it is at the latest version" [grokBotWaits] warnings
    assertEq "nothing committed" [] =<< subjects w

testWaitingAhead :: IO ()
testWaitingAhead =
  withWorld [grokBotAt "1.16.0"] $ \w0 -> do
    w <- withFeeds w0 (grokBotFeed "1.17.0" "def456" "x64" "amd64") (fakeResponse 200 (grokBotFeed "1.15.0" "abc123" "arm64" "arm64"))
    let waits = "dev-util/grok-bot-bin: using 1.15.0 until every architecture has a newer version (amd64 1.17.0, arm64 1.15.0)"
    (printed, logged) <- outdatedWithLog w
    assertEq "outdated prints nothing" [] printed
    assertEq "outdated" [(Warning, "dev-util/grok-bot-bin is ahead of upstream (1.16.0 > 1.15.0)"), (Warning, waits)] logged
    (done, warnings) <- updateWithWarnings w []
    assertNoFailure done
    assertEq "update prints nothing" [] (dnPrinted done)
    assertEq "update" [waits, "dev-util/grok-bot-bin: local version is ahead of upstream (1.16.0 > 1.15.0)"] warnings
    assertEq "version" ["1.16.0"] =<< versions w grokBot
    assertEq "nothing committed" [] =<< subjects w

testWaitingApt :: IO ()
testWaitingApt =
  withWorld [(claudeDesktop, "20.3155.2", "EAPI=8\nSLOT=\"0\"\nKEYWORDS=\"-* ~amd64 ~arm64\"\n")] $ \w0 -> do
    let index pvs = LBS.fromStrict (encodeUtf8 (T.intercalate "\n" ["Package: claude-desktop\nVersion: " <> pv <> "\n" | pv <- pvs]))
        waits = "dev-util/claude-desktop-bin: using 20.3155.2 until every architecture has a newer version (amd64 20.3156.0, arm64 20.3155.2)"
    w <- withFeeds w0 (index ["20.3155.2", "20.3156.0"]) (fakeResponse 200 (index ["20.3155.2"]))
    assertEq "outdated" ([], [(Warning, waits)]) =<< outdatedWithLog w
    (done, warnings) <- updateWithWarnings w []
    assertNoFailure done
    assertEq "one warning" [waits] warnings

testWaitingFeedFails :: IO ()
testWaitingFeedFails =
  withWorld [grokBotAt "1.15.1"] $ \w0 -> do
    w <- withFeeds w0 (grokBotFeed "1.17.0" "def456" "x64" "amd64") (fakeResponse 503 "down")
    (printed, logged) <- outdatedWithLog w
    assertEq "nothing printed" [] printed
    assertTrue ("one error: " <> show logged) (case logged of [(Error, text)] -> "dev-util/grok-bot-bin" `T.isInfixOf` text && "HTTP 503" `T.isInfixOf` text; _ -> False)
    done <- update w []
    assertTrue ("fails: " <> show (failures done)) (case failures done of [text] -> "fetch failed: " `T.isPrefixOf` text && "HTTP 503" `T.isInfixOf` text; _ -> False)
    assertEq "nothing committed" [] =<< subjects w
