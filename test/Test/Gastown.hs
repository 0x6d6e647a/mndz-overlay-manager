{-# LANGUAGE OverloadedStrings #-}

module Test.Gastown (tests) where

import CLI.Jobs (newWorkBudget)
import Control.Concurrent.MVar (newMVar)
import Data.Foldable (for_)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Text.IO qualified as TIO
import Overlay.Version (parseEbuildVersion, renderPV)
import System.Directory
  ( createDirectoryIfMissing,
    doesFileExist,
  )
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Process (callProcess)
import Test.Assert (assertEq, assertTrue)
import Test.Support (fullyReleased, mkTestApplyEnv, unusedReleaseOps, unusedVendorOps)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Apply.TestSupport (WriteSource (..), overlayAfterAssets, reusedTail)
import Update.Assets.Hash (hashBytes)
import Update.Assets.Layout (localAssets)
import Update.Check (PackageEntry (..))
import Update.Gastown.Gates (prepareGastownEbuild)
import Update.Git (GitOps (..))
import Update.Go.Plan (PlanOps (..))
import Update.Types
  ( ApplyOutcome (..),
    EcosystemSpec (..),
    mkPackageKey,
  )
import Update.UpstreamFile (UpstreamFile (..))

tests :: TestTree
tests =
  testGroup
    "Gastown"
    [ testCase "v1.1.0 gate is a 0.57.0 floor and Dolt 1.82.4" testV110,
      testCase "v1.2.1 raises the Dolt floor and keeps the pin quietly" testV121,
      testCase "v1.2.0 ceiling keeps the pin and notices the window" testV120Notice,
      testCase "renamed Beads constant is an unrecognized gate" testRenamed,
      testCase "missing MinDoltVersion hard-fails" testMissingDolt,
      testCase "floor newer than the pin hard-fails" testFloorTooNew,
      testCase "ceiling other than 1.0.4 hard-fails" testCeilingOther,
      testCase "only the atom of dev-db/dolt itself moves" testDoltName,
      testCase "a comment and a message that name Dolt stay" testDoltMentions,
      testCase "a blocker on Dolt is refused" testDoltBlocker,
      testCase "Dolt only in a comment is no dependency" testDoltOnlyComment,
      testGroup
        "a new window record is above the real RDEPEND"
        [ testCase "with one in a comment" (testNewWindow "# RDEPEND=\"dev-vcs/git\" was too little"),
          testCase "with one in a quoted value" (testNewWindow "DESCRIPTION=\"Sets\nRDEPEND= and more\"")
        ],
      testGroup
        "nothing is written"
        [ testCase "unrecognized gate" (testNoWrite "renamed" seedBody ["unrecognized", "plain update is not sufficient"]),
          testCase "blocker on Dolt" (testNoWrite "v1.2.1" blockedBody ["dev-util/gastown-1.1.0.ebuild:13: cannot align !<dev-db/dolt-1.0 in RDEPEND"]),
          testCase "no Dolt atom" (testNoWrite "v1.2.1" commentOnlyBody ["dev-util/gastown-1.1.0.ebuild: ebuild has no dev-db/dolt dependency atom"])
        ]
    ]

fixture :: FilePath -> FilePath
fixture name = "test/fixtures/gastown-gates" </> name

ebuildPath :: FilePath
ebuildPath = "/overlay/dev-util/gastown/gastown-1.1.0.ebuild"

seedBody :: T.Text
seedBody =
  T.unlines
    [ "EAPI=8",
      "inherit go-module shell-completion",
      "BDEPEND=\">=dev-lang/go-1.25.8:=\"",
      "DESCRIPTION=\"Gas Town\"",
      "SRC_URI=\"https://github.com/gastownhall/gastown/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz\"",
      "SRC_URI+=\" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/gastown-${PV}/gastown-${PV}-vendor.tar.xz\"",
      "LICENSE=\"MIT\"",
      "SLOT=\"0\"",
      "KEYWORDS=\"~amd64\"",
      "IUSE=\"bash-completion fish-completion +tmux test zsh-completion\"",
      "RESTRICT=\"!test? ( test )\"",
      "# gastown-beads-window: min=0.57.0 max=none",
      "RDEPEND=\"",
      "\t~dev-util/beads-1.0.4",
      "\t>=dev-db/dolt-1.82.4",
      "\tdev-vcs/git",
      "\ttmux? ( app-misc/tmux )",
      "\""
    ]

testV110 :: IO ()
testV110 = do
  (body, notice) <- assertPrepared (fixture "v1.1.0") seedBody
  assertTrue "keeps 1.82.4" (">=dev-db/dolt-1.82.4" `T.isInfixOf` body)
  assertTrue "keeps pin" ("~dev-util/beads-1.0.4" `T.isInfixOf` body)
  assertEq "quiet" Nothing notice

testV121 :: IO ()
testV121 = do
  (body, notice) <- assertPrepared (fixture "v1.2.1") seedBody
  assertTrue "dolt floor 2.0.7" (">=dev-db/dolt-2.0.7" `T.isInfixOf` body)
  assertTrue "old floor gone" (not (">=dev-db/dolt-1.82.4" `T.isInfixOf` body))
  assertTrue "pin kept" ("~dev-util/beads-1.0.4" `T.isInfixOf` body)
  assertTrue
    "pin not replaced by the declared floor"
    (not (">=dev-util/beads-0.57.0" `T.isInfixOf` body))
  assertTrue
    "window unchanged"
    ("# gastown-beads-window: min=0.57.0 max=none" `T.isInfixOf` body)
  assertEq "no window notice" Nothing notice

testV120Notice :: IO ()
testV120Notice = do
  (body, notice) <- assertPrepared (fixture "v1.2.0") seedBody
  assertTrue "pin kept" ("~dev-util/beads-1.0.4" `T.isInfixOf` body)
  assertTrue
    "window records the ceiling"
    ("# gastown-beads-window: min=1.0.4 max=1.0.4" `T.isInfixOf` body)
  case notice of
    Nothing -> assertFailure "expected a Beads window notice"
    Just line -> do
      assertTrue "names gastown" ("dev-util/gastown" `T.isInfixOf` line)
      assertTrue "names previous" ("min=0.57.0 max=none" `T.isInfixOf` line)
      assertTrue "names new" ("min=1.0.4 max=1.0.4" `T.isInfixOf` line)
      assertTrue "names kept pin" ("~dev-util/beads-1.0.4 was kept" `T.isInfixOf` line)
  (again, second) <- assertPrepared (fixture "v1.2.0") body
  assertTrue "second write keeps the ceiling window" ("max=1.0.4" `T.isInfixOf` again)
  assertEq "second apply is silent" Nothing second

testDoltName :: IO ()
testDoltName = do
  let body floor' = T.replace "\t>=dev-db/dolt-1.82.4" ("\tdev-db/doltgres\n\t>=dev-db/dolt-" <> floor') seedBody
  (written, _) <- assertPrepared (fixture "v1.2.1") (body "1.82.4")
  assertEq "raised" (body "2.0.7") written

testDoltMentions :: IO ()
testDoltMentions = do
  let body floor' =
        T.replace ">=dev-db/dolt-1.82.4" (">=dev-db/dolt-" <> floor') seedBody
          <> "# >=dev-db/dolt-1.82.4 has the merge fix.\nsrc_test() {\n\tdie \"needs >=dev-db/dolt-1.82.4\"\n}\n"
  (written, _) <- assertPrepared (fixture "v1.2.1") (body "1.82.4")
  assertEq "raised" (body "2.0.7") written

blockedBody, commentOnlyBody :: T.Text
blockedBody = T.replace "\t>=dev-db/dolt-1.82.4" "\t!<dev-db/dolt-1.0\n\t>=dev-db/dolt-1.82.4" seedBody
commentOnlyBody = "# >=dev-db/dolt-1.82.4 is optional\n" <> T.replace "\t>=dev-db/dolt-1.82.4\n" "" seedBody

testDoltBlocker :: IO ()
testDoltBlocker =
  assertEq "names ebuild, line and atom" "dev-util/gastown-1.1.0.ebuild:13: cannot align !<dev-db/dolt-1.0 in RDEPEND: it blocks the package"
    =<< assertRejected (fixture "v1.2.1") blockedBody

testDoltOnlyComment :: IO ()
testDoltOnlyComment =
  assertEq "error" "dev-util/gastown-1.1.0.ebuild: ebuild has no dev-db/dolt dependency atom"
    =<< assertRejected (fixture "v1.2.1") commentOnlyBody

-- | The given lines are above @RDEPEND@, and the ebuild has no record yet.
testNewWindow :: T.Text -> IO ()
testNewWindow above = do
  let record = "# gastown-beads-window: min=0.57.0 max=none\n"
      body between = T.replace (record <> "RDEPEND=") (above <> "\n" <> between <> "RDEPEND=") seedBody
  (written, notice) <- assertPrepared (fixture "v1.1.0") (body "")
  assertEq "written" (body record) written
  assertTrue "notice" (maybe False ("min=0.57.0 max=none" `T.isInfixOf`) notice)

testRenamed :: IO ()
testRenamed = do
  err <- assertRejected (fixture "renamed") seedBody
  assertTrue "unrecognized" ("unrecognized" `T.isInfixOf` err)
  assertTrue "plain update" ("plain update is not sufficient" `T.isInfixOf` err)
  assertTrue "names the package" ("dev-util/gastown" `T.isInfixOf` err)

testMissingDolt :: IO ()
testMissingDolt =
  withCopied "v1.1.0" "missing-dolt" $ \dir -> do
    TIO.writeFile (dir </> "internal/deps/dolt.go") "package deps\n"
    err <- assertRejected dir seedBody
    assertTrue "names MinDoltVersion" ("MinDoltVersion" `T.isInfixOf` err)
    assertTrue "missing" ("missing" `T.isInfixOf` err)

testFloorTooNew :: IO ()
testFloorTooNew =
  withCopied "v1.1.0" "floor-too-new" $ \dir -> do
    rewriteFile (dir </> "internal/deps/beads.go") (T.replace "\"0.57.0\"" "\"1.2.0\"")
    err <- assertRejected dir seedBody
    assertTrue "names the pin" ("~dev-util/beads-1.0.4" `T.isInfixOf` err)
    assertTrue "names the floor" ("1.2.0" `T.isInfixOf` err)
    assertTrue "no success line" (not ("1.1.0 -> 1.2.1" `T.isInfixOf` err))

testCeilingOther :: IO ()
testCeilingOther =
  withCopied "v1.2.0" "ceiling-other" $ \dir -> do
    rewriteFile (dir </> "internal/deps/beads.go") (T.replace "\"1.0.4\"" "\"1.2.2\"")
    err <- assertRejected dir seedBody
    assertTrue "names the pin" ("~dev-util/beads-1.0.4" `T.isInfixOf` err)
    assertTrue "names the ceiling" ("1.2.2" `T.isInfixOf` err)
    assertTrue "no success line" (not ("1.1.0 -> 1.2.1" `T.isInfixOf` err))

-- | The checkout and donor body, and what the error says.
testNoWrite :: FilePath -> T.Text -> [T.Text] -> IO ()
testNoWrite checkout donorBody expected = withSystemTempDirectory "gastown-nowrite" $ \root -> do
  let pkgDir = root </> "dev-util" </> "gastown"
      donor = pkgDir </> "gastown-1.1.0.ebuild"
      written = pkgDir </> "gastown-1.2.1.ebuild"
      key = mkPackageKey "dev-util" "gastown"
  createDirectoryIfMissing True pkgDir
  TIO.writeFile donor donorBody
  before <- TIO.readFile donor
  budget <- newWorkBudget 1
  ceilings <- newMVar Nothing
  assetsLock <- newMVar ()
  overlayLock <- newMVar ()
  let planOps =
        PlanOps
          { poGentooTree = "/nonexistent/gentoo-tree",
            poListVersions = \_ -> pure (Left "unused"),
            poReleases = fullyReleased,
            poFetchGoMod = \_ -> pure (FileFailed "unused"),
            poWorkBudget = budget,
            poUnreadableLocalFails = True,
            poOnSkippedEbuilds = \_ -> pure (),
            poCeilingsCache = ceilings
          }
  env <-
    mkTestApplyEnv
      cleanGit
      planOps
      (\_ _ -> assertFailure "ebuild manifest ran")
      unusedReleaseOps
      unusedVendorOps
      Nothing
      assetsLock
      overlayLock
  let entry =
        PackageEntry
          { peKey = key,
            pePN = "gastown",
            peLocal = parseEbuildVersion "1.1.0",
            pePath = donor
          }
  outcome <-
    overlayAfterAssets
      env
      root
      entry
      (Go Nothing)
      ["~amd64"]
      []
      (parseEbuildVersion "1.2.1")
      [("gastown-1.2.1-vendor.tar.xz", hashBytes (encodeUtf8 "unused"))]
      (Just "1.25.8")
      (WriteSource Nothing Nothing (localAssets []))
      Nothing
      []
      Nothing
      (Just (fixture checkout))
      reusedTail
  case outcome of
    ApplyHardFail k msg half _ -> do
      assertEq "key" key k
      assertEq "not half-applied" False half
      for_ expected $ \part -> assertTrue (T.unpack msg) (part `T.isInfixOf` msg)
      assertTrue
        "not a success line"
        ( not
            ( (renderPV (parseEbuildVersion "1.1.0") <> " -> ")
                `T.isInfixOf` msg
            )
        )
    other -> assertFailure ("expected hard-fail, got " <> show other)
  after <- TIO.readFile donor
  assertEq "donor unchanged" before after
  exists <- doesFileExist written
  assertEq "target ebuild absent" False exists

assertPrepared :: FilePath -> T.Text -> IO (T.Text, Maybe T.Text)
assertPrepared dir body = do
  result <- prepareGastownEbuild dir ebuildPath body
  case result of
    Right pair -> pure pair
    Left err -> assertFailure (T.unpack err)

assertRejected :: FilePath -> T.Text -> IO T.Text
assertRejected dir body = do
  result <- prepareGastownEbuild dir ebuildPath body
  case result of
    Left err -> pure err
    Right _ -> assertFailure "expected the gate to hard-fail"

withCopied :: String -> FilePath -> (FilePath -> IO ()) -> IO ()
withCopied src name act =
  withSystemTempDirectory ("gastown-gate-" <> name) $ \tmp -> do
    let dest = tmp </> "copy"
    callProcess "cp" ["-a", fixture src, dest]
    act dest

rewriteFile :: FilePath -> (T.Text -> T.Text) -> IO ()
rewriteFile path f = do
  body <- TIO.readFile path
  TIO.writeFile path (f body)

cleanGit :: GitOps
cleanGit =
  GitOps
    { goIsWorkTree = \_ -> pure True,
      goPathsDirty = \_ _ -> pure (Right False),
      goAddAndCommit = \_ _ _ -> pure (Right ()),
      goPush = \_ -> pure (Right ()),
      goRevParseHead = \_ -> pure (Right "test-head"),
      goLastCommit = \_ _ -> pure (Right "test-head"),
      goCandidate = Nothing
    }
