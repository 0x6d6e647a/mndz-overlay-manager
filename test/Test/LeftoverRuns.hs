{-# LANGUAGE OverloadedStrings #-}

-- | Whole @update@ runs that remove leftover versions, over a real Git
-- overlay: the committed ebuilds decide what is still needed.
module Test.LeftoverRuns
  ( integrationTests,

    -- * A whole run
    World (..),
    Fixture,
    withWorld,
    with,
    bun,
    deno,
    opencodePinning,
    bunBin,
    denoBin,
    opencode,
    upstream,
    gating,
    note,
    writeManifest,
    Done (..),
    update,
    assertNoFailure,
    failures,
    subjects,
    versions,
    pruneSubject,
  )
where

import CLI.Jobs (SmokeSetup)
import CLI.Progress (ProgressConfig (..))
import Config.Types (CheckCacheTtl (..))
import Control.Concurrent.Async (cancel, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Monad (forM_)
import Data.Aeson (Value (..))
import Data.Aeson.KeyMap qualified as KM
import Data.Bifunctor (bimap)
import Data.ByteString qualified as BS
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.List (nub, sort)
import Data.List.NonEmpty qualified as NE
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time.Clock (getCurrentTime)
import Metrics.Core (Metrics (..), noopMetrics)
import Overlay.Discovery (collectOverlay, parseEbuildFileName, unreadableName)
import Overlay.Types (Ebuild (..))
import Overlay.Version (parseEbuildVersion, renderPVNoRev)
import System.Directory (createDirectoryIfMissing, createDirectoryLink, listDirectory, removeFile, renameDirectory)
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Process (readProcess)
import System.Timeout (timeout)
import Test.Assert (assertEq, assertRight, assertTrue)
import Test.Git (withSigningRepo)
import Test.Materialize (opencodeEbuildBody, releaseDepsOnlyOpencode)
import Test.Metrics (spanStarts, withRecorded)
import Test.Support (collectEbuilds, everyArchitectureStays, fakeCommit, fakeTagArchive, printedLines, withMode, writeMatchingCachesForPackage)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Test.Waves (baseSpine, cleanGit, initGitDir, mkWavePlanOps, preflightOk, releaseMissing)
import Update.Apply (OutcomeCounts (..), failureReason, outcomeCounts)
import Update.Assets.Hash (digestSHA512, hashBytes)
import Update.Assets.Release (ReleaseOps (..))
import Update.Check (PackageEntry (..), checkPackage, groupNewest)
import Update.CheckCache (openCheckCacheAt)
import Update.Deps.Plan (BunProbe (..), DepsPlanOps)
import Update.Gate
  ( GateFailure (..),
    GateHandle (..),
    GateIdentity (..),
    GateRequest (..),
    GateResult (..),
    passThroughGate,
  )
import Update.Git (GitOps)
import Update.Held (HeldReason (..))
import Update.Requirement (Requirement (..))
import Update.Spine (UpdateSpineDeps (..), UpdateSpineResult (..), runUpdatePhases)
import Update.SshAgent (SshAgentOps (..))
import Update.Types

integrationTests :: TestTree
integrationTests =
  testGroup
    "Leftover runs"
    [ testCase "a version freed in the run is removed by the same run" testFreedInSameRun,
      testCase "a version that the run itself leaves behind is removed by it" testLeftBehindInSameRun,
      testCase "leftovers are the only work" testOnlyWork,
      testCase "without work or leftovers nothing is opened" testNothingOpened,
      testCase "a failed consumer keeps its pinned version" testConsumerFails,
      testCase "a package outside the selection keeps its leftovers" testOutsideSelection,
      testCase "nothing waits for a removal and no plan changes" testNothingWaits,
      testCase "a removal that fails its gate is held alone" testRemovalHeld,
      testCase "a package whose own update fails keeps its leftovers" testOwnUpdateFails,
      testCase "a package whose own check fails keeps its leftovers" testOwnCheckFails,
      testCase "an interrupted run starts no removal; the next run does" testInterrupted,
      testCase "halted publishing starts no removal" testPublishHalted,
      testCase "the last step follows a commit that waits for the image" testDelayedCommit,
      testCase "a new version and a removal count as one package" testVersionAndRemoval,
      testCase "a renamed ebuild prints no removal" testRenamed,
      testCase "a removal runs in a row of its package" testRemovalRow,
      testCase "an unreadable ebuild fails the removal, not other packages" testUnreadableKeepSet,
      testCase "the check cache entry survives a removal" testCheckCacheKept,
      testGroup
        "Packages that cannot be read"
        [ testCase "an ebuild without read permission fails only its package" testUnreadableEbuild,
          testCase "an uncommitted ebuild that is not UTF-8 fails only its package" testNotUtf8Ebuild,
          testCase "uncommitted changes of a planned package stop the run" testDirtyPlanned,
          testCase "an unreadable bun-bin ebuild fails the packages that use Bun" testUnreadableBunBin,
          testCase "an unreadable node-gyp ebuild matters only to a run with an image" testUnreadableNodeGyp,
          testCase "a directory that cannot be read fails only its package" testUnreadableDirectory,
          testCase "a broken link in place of bun-bin fails the packages that use Bun" testBrokenBunBinLink,
          testCase "bun-bin is not renamed while a package that may pin it cannot be read" testUnreadablePin
        ]
    ]

------------------------------------------------------------------------
-- Harness
------------------------------------------------------------------------

-- | @category/package@, version and text of an ebuild.
type Fixture = (T.Text, T.Text, T.Text)

bunBin, denoBin, opencode :: T.Text
bunBin = "dev-lang/bun-bin"
denoBin = "dev-lang/deno-bin"
opencode = "dev-util/opencode"

bun :: T.Text -> Fixture
bun pv = (bunBin, pv, "EAPI=8\nSLOT=\"0\"\nKEYWORDS=\"~amd64 ~arm64\"\n")

deno :: T.Text -> Fixture
deno pv = (denoBin, pv, "EAPI=8\nSLOT=\"0\"\nKEYWORDS=\"~amd64 ~arm64\"\n")

-- | An opencode version whose compile pin names this Bun version.
opencodePinning :: T.Text -> T.Text -> Fixture
opencodePinning pv pin = (opencode, pv, opencodeEbuildBody "~amd64 ~arm64" ("~dev-lang/bun-bin-" <> pin))

data World = World
  { wOverlay :: FilePath,
    wDeps :: UpdateSpineDeps,
    -- | What the runs opened, gated and pushed, in order, without repeats.
    wEvents :: IORef [T.Text]
  }

note :: IORef [T.Text] -> T.Text -> IO ()
note ref event = atomicModifyIORef' ref (\events -> (events <> [event], ()))

-- | An overlay with these ebuilds in its first commit. Upstream has Bun
-- 1.5.0, Deno 2.9.10 and opencode 2.0.0, which pins Bun 1.5.0.
withWorld :: [Fixture] -> (World -> IO a) -> IO a
withWorld fixtures action =
  withSystemTempDirectory "om-leftover-run" $ \tmp -> do
    let overlay = tmp </> "ov"
        assets = tmp </> "assets"
        dist = tmp </> "dist"
    forM_ fixtures $ \(key, pv, body) -> do
      let pn = T.drop 1 (T.dropWhile (/= '/') key)
          pkgDir = overlay </> T.unpack key
      createDirectoryIfMissing True pkgDir
      TIO.writeFile (pkgDir </> T.unpack (pn <> "-" <> pv <> ".ebuild")) body
      TIO.writeFile (pkgDir </> "Manifest") ("DIST " <> pn <> "-" <> pv <> "-deps.tar.xz 1 SHA512 deadbeef\n")
    forM_ (nub [key | (key, _, _) <- fixtures]) $ \key -> do
      let (cat, pn) = T.drop 1 <$> T.breakOn "/" key
      writeMatchingCachesForPackage overlay cat pn (overlay </> T.unpack key)
    initGitDir assets
    createDirectoryIfMissing True dist
    BS.writeFile (dist </> "opencode-2.0.0.tar.gz") (fakeTagArchive (Just (fakeCommit (parseEbuildVersion "2.0.0"))))
    events <- newIORef []
    withSigningRepo overlay cleanGit $ \git -> do
      deps <- worldDeps events overlay assets dist git
      action (World overlay deps events)

worldDeps :: IORef [T.Text] -> FilePath -> FilePath -> FilePath -> GitOps -> IO UpdateSpineDeps
worldDeps events overlay assets dist git = do
  let releases = releaseDepsOnlyOpencode {roDownloadAsset = \_ dest -> Right () <$ BS.writeFile dest assetBytes}
  base <- baseSpine overlay assets dist git releases 2 preflightOk
  planOps <- opencodePlanOps ["2.0.0", "1.0.0"] overlay
  pure
    base
      { usdDepsPlanOps = planOps,
        usdFetcher = upstream "1.5.0" "2.9.10",
        usdResolveOverlay = \root -> note events "publish target" >> usdResolveOverlay base root,
        usdMkReleaseOps = \_ -> pure releases,
        usdEbuildRunner = \_ pkgDir _ -> writeManifest pkgDir,
        usdGatePrereqs = note events "smoke prerequisites" >> pure (Right ()),
        usdSshOps = (usdSshOps base) {saoFingerprint = \path -> note events "SSH key" >> saoFingerprint (usdSshOps base) path},
        usdPrepareSigning = \_ _ _ _ -> note events "signing" >> pure (Right ()),
        usdWithGate = gating events (const Nothing)
      }

assetBytes :: BS.ByteString
assetBytes = "assets"

-- | One asset line for each ebuild, as the @ebuild@ command would leave it.
writeManifest :: FilePath -> IO (Either T.Text ())
writeManifest pkgDir = do
  names <- listDirectory pkgDir
  let digest = digestSHA512 (hashBytes assetBytes)
  TIO.writeFile (pkgDir </> "Manifest") $
    T.unlines ["DIST " <> pn <> "-" <> renderPVNoRev (parseEbuildVersion pv) <> "-deps.tar.xz 1 SHA512 " <> digest | n <- sort names, Just (pn, pv) <- [bimap T.pack T.pack <$> parseEbuildFileName n]]
  pure (Right ())

-- | The Bun and Deno versions that upstream has.
upstream :: T.Text -> T.Text -> Fetcher
upstream bunPV denoPV src = pure . fmap fetched $ case src of
  GitHub "oven-sh" _ _ -> Right (parseEbuildVersion bunPV)
  GitHub "denoland" _ _ -> Right (parseEbuildVersion denoPV)
  other -> Left ("unexpected fetch " <> T.pack (show other))

opencodePlanOps :: [T.Text] -> FilePath -> IO DepsPlanOps
opencodePlanOps pvs =
  mkWavePlanOps
    (\_ -> pure (Right (map parseEbuildVersion pvs)))
    (\_ _ _ pv -> let pin = if pv == "2.0.0" then "1.5.0" else "1.4.4" in pure (Right (Readable (BunProbe pin (Just pin)))))

-- | A gate session that records the packages other units may wait for, and
-- each gate. The function names the units that fail.
gating :: IORef [T.Text] -> (T.Text -> Maybe T.Text) -> SmokeSetup -> [PackageKey] -> (GateHandle -> IO (Maybe T.Text) -> IO a) -> IO a
gating events failing _ keys k = do
  note events ("session for " <> T.intercalate ", " (map packageKeyText keys))
  k (recorded events (pure . maybe (GatePassed [] []) failed . failing)) (pure Nothing)
  where
    failed why = GateFailed (GateFailure HeldGate why [] [])

recorded :: IORef [T.Text] -> (T.Text -> IO GateResult) -> GateHandle
recorded events result =
  passThroughGate
    { ghGate = \req -> do
        let unit = unitName req
        note events ("gate " <> unit)
        result unit
    }

unitName :: GateRequest -> T.Text
unitName req =
  packageKeyText (grKey req) <> case grIdentity req of
    GatePV pv -> " " <> pv
    GatePrune -> " prune"

data Done = Done
  { dnOutcomes :: [ApplyOutcome],
    dnPrinted :: [T.Text],
    -- | Why the run exits with status 1.
    dnFailure :: Maybe T.Text,
    dnEvents :: [T.Text]
  }

-- | One @update@ of these packages, or of all with an empty list.
update :: World -> [T.Text] -> IO Done
update w selection = do
  writeIORef (wEvents w) []
  outcomes <- usrOutcomes <$> (assertRight "update" =<< phases w selection)
  Done outcomes <$> printedLines outcomes <*> pure (failureReason outcomes) <*> (map NE.head . NE.group <$> readIORef (wEvents w))

phases :: World -> [T.Text] -> IO (Either T.Text UpdateSpineResult)
phases w selection = do
  (ebuilds, unreadable) <- either (assertFailure . show) pure =<< collectOverlay (wOverlay w)
  let entries = groupNewest ebuilds
      isSelected name = null selection || name `elem` selection
  runUpdatePhases (wDeps w) {usdUnreadable = filter (isSelected . unreadableName) unreadable} entries ebuilds (filter (isSelected . packageKeyText . peKey) entries)

assertNoFailure :: Done -> IO ()
assertNoFailure done = do
  assertEq "no failed package" [] (failures done)
  assertEq "exit status 0" Nothing (dnFailure done)

-- | Why packages failed.
failures :: Done -> [T.Text]
failures done = [msg | ApplyHardFail _ msg _ _ <- dnOutcomes done]

-- | The world with other injected effects.
with :: World -> (UpdateSpineDeps -> UpdateSpineDeps) -> World
with w change = w {wDeps = change (wDeps w)}

git' :: World -> [String] -> IO [T.Text]
git' w args = T.lines . T.pack <$> readProcess "git" (["-C", wOverlay w] <> args) ""

-- | Commit subjects after the first commit, oldest first.
subjects :: World -> IO [T.Text]
subjects w = drop 1 <$> git' w ["log", "--reverse", "--format=%s"]

-- | The committed versions of a package. The work tree has to agree.
versions :: World -> T.Text -> IO [T.Text]
versions w key = do
  committed <- git' w ["ls-tree", "--name-only", "HEAD", T.unpack key <> "/"]
  present <- listDirectory (wOverlay w </> T.unpack key)
  let pvs names = sort [pv | n <- names, Just pv <- [T.stripPrefix (pn <> "-") n >>= T.stripSuffix ".ebuild"]]
      pn = T.drop 1 (T.dropWhile (/= '/') key)
      inHead = pvs (map (T.drop (T.length key + 1)) committed)
  assertEq "work tree matches HEAD" inHead (pvs (map T.pack present))
  pure inHead

pruneSubject :: T.Text -> T.Text
pruneSubject key = key <> ": prune obsolete ebuilds"

removed :: T.Text -> T.Text -> T.Text
removed key pv = key <> " " <> pv <> " -> removed"

------------------------------------------------------------------------
-- The last step
------------------------------------------------------------------------

testFreedInSameRun :: IO ()
testFreedInSameRun =
  withWorld [bun "1.4.4", bun "1.5.0", opencodePinning "1.0.0" "1.4.4"] $ \w -> do
    done <- update w []
    assertNoFailure done
    assertEq
      "opencode moves its pin, drops the old ebuild, then Bun follows"
      ["dev-util/opencode: 2.0.0", pruneSubject opencode, pruneSubject bunBin]
      =<< subjects w
    assertEq "Bun versions" ["1.5.0"] =<< versions w bunBin
    assertEq "the versions that stay are gated first" (bunBin <> " prune") (T.drop 5 (last (dnEvents done)))
    assertEq "removal lines" [removed opencode "1.0.0", removed bunBin "1.4.4"] (filter ("-> removed" `T.isSuffixOf`) (dnPrinted done))

-- | Bun adds 1.5.0 and keeps the pinned 1.4.4. Then opencode moves the pin.
testLeftBehindInSameRun :: IO ()
testLeftBehindInSameRun =
  withWorld [bun "1.4.4", opencodePinning "1.0.0" "1.4.4"] $ \w -> do
    done <- update w []
    assertNoFailure done
    assertEq
      "Bun, its consumer, then the removal"
      ["dev-lang/bun-bin: 1.5.0", "dev-util/opencode: 2.0.0", pruneSubject opencode, pruneSubject bunBin]
      =<< subjects w
    assertEq "Bun versions" ["1.5.0"] =<< versions w bunBin
    assertEq "Bun's lines" ["dev-lang/bun-bin 1.4.4 -> 1.5.0", removed bunBin "1.4.4"] (filter (bunBin `T.isPrefixOf`) (dnPrinted done))

testOnlyWork :: IO ()
testOnlyWork =
  withWorld [bun "1.3.14", bun "1.4.2-r1", bun "1.4.4", bun "1.5.0", opencodePinning "1.0.0" "1.4.4"] $ \w0 -> do
    counters <- newIORef []
    let metrics = noopMetrics {mSetCounter = \name value -> atomicModifyIORef' counters (\cs -> (cs <> [(name, value)], ()))}
        w = w0 `with` \deps -> deps {usdProgress = (usdProgress deps) {pcMetrics = metrics}}
    done <- update w [bunBin]
    assertNoFailure done
    assertEq "one commit" [pruneSubject bunBin] =<< subjects w
    assertEq "the pinned and the newest version stay" ["1.4.4", "1.5.0"] =<< versions w bunBin
    assertEq "one line per version and no other" [removed bunBin "1.3.14", removed bunBin "1.4.2"] (dnPrinted done)
    assertEq
      "everything a commit needs is opened, and no unit may wait for the removal"
      ["publish target", "SSH key", "smoke prerequisites", "signing", "session for ", "gate dev-lang/bun-bin prune"]
      (dnEvents done)
    assertEq "one package applied, none skipped" (OutcomeCounts 1 0 0) (outcomeCounts (dnOutcomes done))
    assertEq "one package needs work" (Just (Number 1)) . lookup "packages.needs_work" =<< readIORef counters
    changed <- git' w ["show", "--format=", "--name-only", "HEAD"]
    assertTrue ("only the package's own files: " <> show changed) (all (\p -> any (`T.isPrefixOf` p) ["dev-lang/bun-bin/", "metadata/md5-cache/dev-lang/bun-bin-"]) changed)

testNothingOpened :: IO ()
testNothingOpened =
  withWorld [bun "1.4.4", bun "1.5.0", deno "2.9.10", opencodePinning "1.0.0" "1.4.4"] $ \w -> do
    done <- update w [bunBin, denoBin]
    assertEq "nothing opened" [] (dnEvents done)
    assertEq "nothing printed" [] (dnPrinted done)
    assertNoFailure done
    assertEq "no commit" [] =<< subjects w

testConsumerFails :: IO ()
testConsumerFails =
  withWorld [bun "1.3.14", bun "1.4.4", bun "1.5.0", opencodePinning "1.0.0" "1.4.4"] $ \w0 -> do
    let w = w0 `with` \deps -> deps {usdWithGate = gating (wEvents w0) (\unit -> if unit == "dev-util/opencode 2.0.0" then Just "opencode: fail: build" else Nothing)}
    done <- update w []
    assertEq "only opencode fails" (Just "1 package failed: dev-util/opencode") (dnFailure done)
    assertEq "the pinned version stays, the other goes" ["1.4.4", "1.5.0"] =<< versions w bunBin
    assertEq "opencode is unchanged" ["1.0.0"] =<< versions w opencode

testOutsideSelection :: IO ()
testOutsideSelection =
  withWorld [bun "1.4.4", bun "1.5.0", opencodePinning "1.0.0" "1.4.4"] $ \w -> do
    first <- update w [opencode]
    assertNoFailure first
    assertEq "opencode moved" ["2.0.0"] =<< versions w opencode
    assertEq "Bun is unchanged" ["1.4.4", "1.5.0"] =<< versions w bunBin
    later <- update w [bunBin]
    assertEq "a later run removes it" [removed bunBin "1.4.4"] (dnPrinted later)
    assertEq "Bun versions" ["1.5.0"] =<< versions w bunBin

------------------------------------------------------------------------
-- Other packages
------------------------------------------------------------------------

testNothingWaits :: IO ()
testNothingWaits = do
  let run bunVersions =
        withWorld (map bun bunVersions <> [opencodePinning "1.0.0" "1.4.4"]) $ \w -> do
          done <- update w []
          assertNoFailure done
          pure done
      ofOpencode = filter (opencode `T.isPrefixOf`) . dnPrinted
  plain <- run ["1.4.4", "1.5.0"]
  withLeftover <- run ["1.3.14", "1.4.4", "1.5.0"]
  assertTrue "opencode moves" (not (null (ofOpencode plain)))
  assertEq "same result for opencode" (ofOpencode plain) (ofOpencode withLeftover)
  assertEq "both old versions go" [removed bunBin "1.3.14", removed bunBin "1.4.4"] (filter (bunBin `T.isPrefixOf`) (dnPrinted withLeftover))
  assertEq
    "units may wait only for opencode, and Bun comes last"
    ["session for dev-util/opencode", "gate dev-util/opencode 2.0.0", "gate dev-util/opencode prune", "gate dev-lang/bun-bin prune"]
    (dropWhile (not . ("session" `T.isPrefixOf`)) (dnEvents withLeftover))

testRemovalHeld :: IO ()
testRemovalHeld =
  withWorld [bun "1.4.4", bun "1.5.0", opencodePinning "1.0.0" "1.4.4"] $ \w0 -> do
    let w = w0 `with` \deps -> deps {usdWithGate = gating (wEvents w0) (\unit -> if unit == "dev-lang/bun-bin prune" then Just "bun-bin-1.5.0: fail: version" else Nothing)}
    done <- update w []
    assertEq "the run names Bun alone" (Just "1 package failed: dev-lang/bun-bin") (dnFailure done)
    assertEq "the opencode commits stay" ["dev-util/opencode: 2.0.0", pruneSubject opencode] =<< subjects w
    assertEq "the leftover stays" ["1.4.4", "1.5.0"] =<< versions w bunBin
    case [msg | ApplyHardFail (PackageKey key) msg _ _ <- dnOutcomes done, key == bunBin] of
      [msg] -> assertTrue ("held: " <> T.unpack msg) ("held" `T.isInfixOf` msg)
      other -> assertFailure ("expected one held removal, got " <> show other)
    assertTrue "no removal line for Bun" (removed bunBin "1.4.4" `notElem` dnPrinted done)
    assertEq "Bun is not also reported as current" [] [k | ApplySoftSkip k _ <- dnOutcomes done]

testUnreadableKeepSet :: IO ()
testUnreadableKeepSet =
  withWorld [bun "1.3.14", bun "1.5.0", deno "2.9.10", ("dev-util/broken", "1.0.0", "EAPI=8\nDEPEND=\"unterminated\n")] $ \w0 -> do
    let w = w0 `with` \deps -> deps {usdFetcher = upstream "1.5.0" "2.9.10"}
    done <- update w [bunBin, denoBin]
    assertEq "Bun alone fails" (Just "1 package failed: dev-lang/bun-bin") (dnFailure done)
    assertEq "nothing is removed" ["1.3.14", "1.5.0"] =<< versions w bunBin
    assertEq "nothing is gated" [] (filter ("gate " `T.isPrefixOf`) (dnEvents done))

------------------------------------------------------------------------
-- Skipped removals
------------------------------------------------------------------------

testOwnUpdateFails :: IO ()
testOwnUpdateFails =
  withWorld [bun "1.3.14", bun "1.5.0"] $ \w0 -> do
    let w = w0 `with` \deps -> deps {usdFetcher = upstream "1.5.1" "2.9.10", usdWithGate = gating (wEvents w0) (const (Just "bun-bin-1.5.1: fail: version"))}
    done <- update w []
    assertEq "only the update is reported" (OutcomeCounts 0 0 1) (outcomeCounts (dnOutcomes done))
    assertEq "only the update is gated" ["gate dev-lang/bun-bin 1.5.1"] (filter ("gate " `T.isPrefixOf`) (dnEvents done))
    assertEq "the leftover stays" ["1.3.14", "1.5.0"] =<< versions w bunBin

testOwnCheckFails :: IO ()
testOwnCheckFails =
  withWorld [bun "1.3.14", bun "1.5.0"] $ \w0 -> do
    let w = w0 `with` \deps -> deps {usdFetcher = \_ -> pure (Left "upstream is down")}
    done <- update w []
    assertEq "only the check is reported" (OutcomeCounts 0 0 1) (outcomeCounts (dnOutcomes done))
    assertEq "nothing opened" [] (dnEvents done)
    assertEq "the leftover stays" ["1.3.14", "1.5.0"] =<< versions w bunBin

testInterrupted :: IO ()
testInterrupted =
  withWorld [bun "1.3.14", bun "1.5.0", deno "2.9.10"] $ \w0 -> do
    building <- newEmptyMVar
    never <- newEmptyMVar
    let newDeno deps = deps {usdFetcher = upstream "1.5.0" "2.9.11"}
        blocking = recorded (wEvents w0) (\_ -> putMVar building () >> takeMVar never)
        w = w0 `with` \deps -> (newDeno deps) {usdWithGate = \_ _ k -> k blocking (pure Nothing)}
    withAsync (phases w []) $ \running -> do
      started <- timeout 20000000 (takeMVar building)
      assertEq "Deno is at its gate" (Just ()) started
      cancel running
    assertEq "no removal was gated" ["gate dev-lang/deno-bin 2.9.11"] . filter ("gate " `T.isPrefixOf`) =<< readIORef (wEvents w0)
    assertEq "no commit" [] =<< subjects w
    assertEq "the leftover stays" ["1.3.14", "1.5.0"] =<< versions w bunBin
    next <- update (w0 `with` newDeno) []
    assertNoFailure next
    assertEq "the next run removes it" ["1.5.0"] =<< versions w bunBin

testPublishHalted :: IO ()
testPublishHalted =
  withWorld [bun "1.3.14", bun "1.5.0", deno "2.9.10"] $ \w0 -> do
    let w = w0 `with` \deps -> deps {usdFetcher = upstream "1.5.0" "2.9.11", usdPushOverlay = \_ _ _ -> pure (Left "remote refused")}
    done <- update w []
    assertEq "only the failed push is reported" (Just "1 package failed: dev-lang/deno-bin") (dnFailure done)
    assertEq "no removal was gated" ["gate dev-lang/deno-bin 2.9.11"] (filter ("gate " `T.isPrefixOf`) (dnEvents done))
    assertEq "the leftover stays" ["1.3.14", "1.5.0"] =<< versions w bunBin
    assertEq "nothing printed" [] (dnPrinted done)

-- | opencode has no release, so its assets need the image; the signed
-- commit of the new Bun version waits for it.
testDelayedCommit :: IO ()
testDelayedCommit =
  withWorld [bun "1.3.14", bun "1.4.4", bun "1.5.0", opencodePinning "1.0.0" "1.4.4"] $ \w0 -> do
    let events = wEvents w0
        w =
          w0 `with` \deps ->
            deps
              { usdFetcher = upstream "1.5.1" "2.9.10",
                usdReleaseOps = releaseMissing,
                usdMkReleaseOps = \_ -> pure releaseMissing,
                usdEnsureImage = \_ _ _ -> note events "image" >> pure (Left "docker build failed"),
                usdPushOverlay = \_ _ _ -> note events "push" >> pure (Right ())
              }
    done <- update w []
    assertEq "opencode needs the image" (Just "1 package failed: dev-util/opencode") (dnFailure done)
    assertEq
      "gate, image, commit, then the removal"
      ["gate dev-lang/bun-bin 1.5.1", "image", "push", "gate dev-lang/bun-bin prune", "push"]
      (drop 1 (dropWhile (not . ("session" `T.isPrefixOf`)) (dnEvents done)))
    assertEq "commits" ["dev-lang/bun-bin: 1.5.1", pruneSubject bunBin] =<< subjects w
    assertEq "the pin holds 1.4.4" ["1.4.4", "1.5.1"] =<< versions w bunBin

------------------------------------------------------------------------
-- Output and check cache
------------------------------------------------------------------------

testVersionAndRemoval :: IO ()
testVersionAndRemoval =
  withWorld [bun "1.3.14", bun "1.5.0"] $ \w0 -> do
    let w = w0 `with` \deps -> deps {usdFetcher = upstream "1.5.1" "2.9.10"}
    done <- update w []
    assertEq "version line first" ["dev-lang/bun-bin 1.5.0 -> 1.5.1", removed bunBin "1.3.14"] (dnPrinted done)
    assertEq "one package" (OutcomeCounts 1 0 0) (outcomeCounts (dnOutcomes done))
    assertEq "commits" ["dev-lang/bun-bin: 1.5.1", pruneSubject bunBin] =<< subjects w

testRenamed :: IO ()
testRenamed =
  withWorld [deno "2.9.10"] $ \w0 -> do
    let w = w0 `with` \deps -> deps {usdFetcher = upstream "1.5.0" "2.9.11"}
    done <- update w []
    assertEq "only the version line" ["dev-lang/deno-bin 2.9.10 -> 2.9.11"] (dnPrinted done)
    assertEq "one commit" ["dev-lang/deno-bin: 2.9.11"] =<< subjects w

-- | Bun had its outcome before the panel started, so the row is its first.
testRemovalRow :: IO ()
testRemovalRow =
  withWorld [bun "1.3.14", bun "1.5.0", deno "2.9.10"] $ \w0 -> do
    (_, evs) <- withRecorded $ \m -> do
      let w = w0 `with` \deps -> deps {usdFetcher = upstream "1.5.0" "2.9.11", usdProgress = (usdProgress deps) {pcMetrics = m}}
      done <- update w []
      assertNoFailure done
      assertEq "one version line, one removal" ["dev-lang/deno-bin 2.9.10 -> 2.9.11", removed bunBin "1.3.14"] (dnPrinted done)
    let steps key = [name | (_, _, "step", attrs) <- spanStarts evs, KM.lookup "package" attrs == Just (String key), Just (String name) <- [KM.lookup "step" attrs]]
    assertTrue ("steps of the update: " <> show (steps denoBin)) (not (null (steps denoBin)))
    assertTrue ("steps of the removal: " <> show (steps bunBin)) (any ("prun" `T.isInfixOf`) (steps bunBin))

testCheckCacheKept :: IO ()
testCheckCacheKept =
  withWorld [bun "1.3.14", bun "1.5.0"] $ \w0 ->
    withSystemTempDirectory "om-leftover-cache" $ \cacheDir -> do
      now <- getCurrentTime
      (cache, _) <- openCheckCacheAt (pure now) (Just cacheDir) (CacheTtl 300) False (wOverlay w0)
      fetches <- newIORef (0 :: Int)
      let fetch src = atomicModifyIORef' fetches (\n -> (n + 1, ())) >> upstream "1.5.0" "2.9.10" src
          w = w0 `with` \deps -> deps {usdCheckCache = cache, usdFetcher = fetch}
      done <- update w []
      assertEq "removed" [removed bunBin "1.3.14"] (dnPrinted done)
      assertEq "one fetch" 1 =<< readIORef fetches
      ebuilds <- either (assertFailure . show) pure =<< collectEbuilds (wOverlay w)
      reports <- mapM (\entry -> checkPackage everyArchitectureStays fetch cache entry [e | e <- ebuilds, ebuildPackage e == pePN entry]) (groupNewest ebuilds)
      assertEq "current" [Ok (parseEbuildVersion "1.5.0")] (map reportStatus reports)
      assertEq "the stored entry answers" 1 =<< readIORef fetches

------------------------------------------------------------------------
-- Packages that cannot be read
------------------------------------------------------------------------

-- | An ebuild of a package in the overlay.
ebuildFile :: World -> T.Text -> T.Text -> FilePath
ebuildFile w key pv = wOverlay w </> T.unpack (key <> "/" <> T.drop 1 (T.dropWhile (/= '/') key) <> "-" <> pv <> ".ebuild")

-- | Deno has its new version, and each of these packages has one failure, which
-- names the path once.
assertOnlyDeno :: World -> FilePath -> [T.Text] -> Done -> IO ()
assertOnlyDeno w file failing done = do
  assertEq "commits" ["dev-lang/deno-bin: 2.9.10"] =<< subjects w
  assertEq "printed" ["dev-lang/deno-bin 2.9.9 -> 2.9.10"] (dnPrinted done)
  assertEq "one failure for each" failing (sort [key | ApplyHardFail (PackageKey key) _ _ _ <- dnOutcomes done])
  forM_ (failures done) $ \err ->
    assertEq ("names the path once: " <> T.unpack err) 1 (T.count (T.pack file) err)

testUnreadableEbuild :: IO ()
testUnreadableEbuild =
  withWorld [bun "1.5.0", deno "2.9.9", opencodePinning "1.0.0" "1.5.0"] $ \w -> do
    let file = ebuildFile w opencode "1.0.0"
    done <- withMode 0 file (update w [])
    assertOnlyDeno w file [opencode] done
    assertEq "opencode is unchanged" ["1.0.0"] =<< versions w opencode

-- | Append a line that is not UTF-8, without a commit.
damage :: FilePath -> IO BS.ByteString
damage file = do
  BS.appendFile file "# \xff\n"
  BS.readFile file

testNotUtf8Ebuild :: IO ()
testNotUtf8Ebuild =
  withWorld [bun "1.5.0", deno "2.9.9", opencodePinning "1.0.0" "1.5.0"] $ \w -> do
    let file = ebuildFile w opencode "1.0.0"
    damaged <- damage file
    done <- update w []
    assertOnlyDeno w file [opencode] done
    assertEq "the edit stays" damaged =<< BS.readFile file
    assertEq "and is not committed" ["dev-util/opencode/opencode-1.0.0.ebuild"] =<< git' w ["diff", "--name-only", "HEAD"]

testDirtyPlanned :: IO ()
testDirtyPlanned =
  withWorld [bun "1.5.0", deno "2.9.9"] $ \w -> do
    BS.appendFile (ebuildFile w bunBin "1.5.0") "# an edit\n"
    err <- either pure (\_ -> assertFailure "expected the run to stop") =<< phases w []
    assertTrue (T.unpack err) ("dev-lang/bun-bin" `T.isInfixOf` err && "restore or finish" `T.isInfixOf` err)
    assertEq "nothing is committed" [] =<< subjects w

testUnreadableBunBin :: IO ()
testUnreadableBunBin =
  withWorld [bun "1.5.0", deno "2.9.9", opencodePinning "1.0.0" "1.5.0"] $ \w -> do
    let file = ebuildFile w bunBin "1.5.0"
    _ <- damage file
    assertOnlyDeno w file [bunBin, opencode] =<< update w []

testUnreadableNodeGyp :: IO ()
testUnreadableNodeGyp =
  withWorld [bun "1.5.0", deno "2.9.9", opencodePinning "1.0.0" "1.5.0", (nodeGyp, "13.0.0", "EAPI=8\nSLOT=\"0\"\nKEYWORDS=\"~amd64 ~arm64\"\n")] $ \w -> do
    let file = ebuildFile w nodeGyp "13.0.0"
        withImage = w `with` \deps -> deps {usdReleaseOps = releaseMissing, usdMkReleaseOps = \_ -> pure releaseMissing}
    _ <- damage file
    err <- either pure (\_ -> assertFailure "expected the run to stop") =<< phases withImage [denoBin, opencode]
    assertEq ("names the ebuild once: " <> T.unpack err) 1 (T.count (T.pack file) err)
    assertEq "nothing is committed" [] =<< subjects w
    assertOnlyDeno w file [nodeGyp] =<< update w [denoBin, nodeGyp]
  where
    nodeGyp = "dev-build/node-gyp"

testUnreadableDirectory :: IO ()
testUnreadableDirectory =
  forM_ [0, 0o644] $ \mode -> do
    let run selection check =
          withWorld [bun "1.5.0", deno "2.9.9", opencodePinning "1.0.0" "1.5.0"] $ \w -> do
            let dir = wOverlay w </> T.unpack opencode
            withMode mode dir (update w selection) >>= check w dir
    run [] $ \w dir -> assertOnlyDeno w dir [opencode]
    run [opencode] $ \w _ done -> do
      assertEq "alone" (Just "1 package failed: dev-util/opencode") (dnFailure done)
      assertEq "nothing is committed" [] =<< subjects w
    run [denoBin] $ \w _ done -> do
      assertNoFailure done
      assertEq "an unselected one changes nothing" ["dev-lang/deno-bin: 2.9.10"] =<< subjects w

testBrokenBunBinLink :: IO ()
testBrokenBunBinLink =
  withWorld [bun "1.5.0", deno "2.9.9", opencodePinning "1.0.0" "1.5.0"] $ \w -> do
    let dir = wOverlay w </> T.unpack bunBin
    assertOnlyDeno w dir [bunBin, opencode] =<< behindBrokenLink w dir (update w [])

-- | Upstream has Bun 1.5.0, and opencode pins the 1.4.4 of the overlay.
testUnreadablePin :: IO ()
testUnreadablePin =
  forM_ [\_ -> withMode 0, behindBrokenLink] $ \unreadable ->
    withWorld [bun "1.4.4", deno "2.9.9", opencodePinning "1.0.0" "1.4.4"] $ \w -> do
      let dir = wOverlay w </> T.unpack opencode
      done <- unreadable w dir (update w [])
      assertOnlyDeno w dir [bunBin, opencode] done
      assertEq "Bun versions" ["1.4.4"] =<< versions w bunBin

-- | Run the action while a broken link takes the place of a directory.
behindBrokenLink :: World -> FilePath -> IO a -> IO a
behindBrokenLink w dir action = do
  let aside = takeDirectory (wOverlay w) </> "aside"
  renameDirectory dir aside
  createDirectoryLink "gone" dir
  result <- action
  removeFile dir
  renameDirectory aside dir
  pure result
