{-# LANGUAGE OverloadedStrings #-}

-- | Release channels for GitMv packages: the pure planner.
module Test.Channels (unitTests) where

import Data.Text (Text)
import Overlay.Version (EbuildVersion, parseEbuildVersion)
import Test.Assert (assertEq)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.Channels
  ( ChannelAhead (..),
    ChannelLine (..),
    ChannelPlan (..),
    ChannelTarget (..),
    channelNeedsWork,
    channelOutdatedLines,
    channelRemovals,
    planChannels,
  )

unitTests :: TestTree
unitTests =
  testGroup
    "Release channels plan"
    [ testCase "two versions serve two channels by rank" testTwoVersions,
      testCase "one version serves both channels" testOneVersion,
      testCase "channels coincide" testCoincide,
      testCase "latest rolls back: ahead keeps its version" testLatestRollback,
      testCase "both channels behind" testBothBehind,
      testCase "up to date" testUpToDate,
      testCase "stable catches up: removal only" testStableCatchesUp,
      testCase "old latest becomes stable is kept" testOldLatestKept,
      testCase "both channels leave one version" testBothLeaveOne,
      testCase "a revision serves as its PV" testRevision,
      testCase "both channels move to one new version" testSameNewTarget,
      testCase "keep-set holds a removal back" testKeepHoldsRemoval,
      testCase "no local versions is an error" testNoLocals
    ]

v :: Text -> EbuildVersion
v = parseEbuildVersion

targets :: Text -> Text -> [ChannelTarget]
targets latest stable = [ChannelTarget "latest" (v latest), ChannelTarget "stable" (v stable)]

plan :: Text -> Text -> [Text] -> IO ChannelPlan
plan latest stable locals =
  case planChannels (targets latest stable) (map v locals) of
    Right p -> pure p
    Left err -> fail ("plan failed: " <> show err)

line :: Text -> Text -> Text -> Bool -> ChannelLine
line lab from to = ChannelLine lab (v from) (v to)

testTwoVersions :: IO ()
testTwoVersions = do
  p <- plan "2.1.354" "2.1.345" ["2.1.345", "2.1.354"]
  assertEq "serving" [("latest", v "2.1.354"), ("stable", v "2.1.345")] (cpServing p)
  assertEq "no lines" [] (cpLines p)
  assertEq "planned" [v "2.1.354", v "2.1.345"] (cpPlanned p)
  assertEq "no extras" [] (cpExtras p)

testOneVersion :: IO ()
testOneVersion = do
  p <- plan "2.1.355" "2.1.355" ["2.1.355"]
  assertEq "serving" [("latest", v "2.1.355"), ("stable", v "2.1.355")] (cpServing p)
  assertEq "no lines" [] (cpLines p)

testCoincide :: IO ()
testCoincide = do
  p <- plan "2.1.355" "2.1.355" ["2.1.355", "2.1.352"]
  assertEq "planned" [v "2.1.355"] (cpPlanned p)

testLatestRollback :: IO ()
testLatestRollback = do
  p <- plan "2.1.355" "2.1.352" ["2.1.356", "2.1.352"]
  assertEq "ahead" [ChannelAhead "latest" (v "2.1.356") (v "2.1.355")] (cpAhead p)
  assertEq "planned" [v "2.1.356", v "2.1.352"] (cpPlanned p)
  assertEq "no lines" [] (cpLines p)
  assertEq "nothing to remove" [] (cpExtras p)
  assertEq "no work" False (channelNeedsWork p [])

testBothBehind :: IO ()
testBothBehind = do
  p <- plan "2.1.355" "2.1.352" ["2.1.354", "2.1.345"]
  assertEq
    "lines"
    [line "latest" "2.1.354" "2.1.355" True, line "stable" "2.1.345" "2.1.352" True]
    (cpLines p)
  assertEq
    "outdated lines in policy order"
    [ ("(latest)", v "2.1.354", v "2.1.355"),
      ("(stable)", v "2.1.345", v "2.1.352")
    ]
    (channelOutdatedLines p)
  assertEq "no removals" [] (channelRemovals p [])

testUpToDate :: IO ()
testUpToDate = do
  p <- plan "2.1.355" "2.1.352" ["2.1.355", "2.1.352"]
  assertEq "no lines" [] (cpLines p)
  assertEq "no removals" [] (channelRemovals p [])
  assertEq "no work" False (channelNeedsWork p [])

testStableCatchesUp :: IO ()
testStableCatchesUp = do
  p <- plan "2.1.356" "2.1.356" ["2.1.356", "2.1.352"]
  assertEq "no lines" [] (cpLines p)
  assertEq "removal" [v "2.1.352"] (channelRemovals p [v "2.1.356"])
  assertEq "needs work" True (channelNeedsWork p [v "2.1.356"])

testOldLatestKept :: IO ()
testOldLatestKept = do
  p <- plan "2.1.360" "2.1.355" ["2.1.355"]
  assertEq "latest line keeps its FROM" [line "latest" "2.1.355" "2.1.360" False] (cpLines p)
  assertEq "planned" [v "2.1.360", v "2.1.355"] (cpPlanned p)

testBothLeaveOne :: IO ()
testBothLeaveOne = do
  p <- plan "2.1.362" "2.1.360" ["2.1.355"]
  assertEq
    "latest keeps, stable retires"
    [line "latest" "2.1.355" "2.1.362" False, line "stable" "2.1.355" "2.1.360" True]
    (cpLines p)
  assertEq "no extras" [] (cpExtras p)

testRevision :: IO ()
testRevision = do
  p <- plan "2.1.357" "2.1.356" ["2.1.352", "2.1.355", "2.1.355-r1"]
  assertEq
    "lines start from the newest revision"
    [line "latest" "2.1.355-r1" "2.1.357" True, line "stable" "2.1.352" "2.1.356" True]
    (cpLines p)
  assertEq "a present target at another revision has no line" [] . cpLines =<< plan "2.1.355" "2.1.352" ["2.1.355-r1", "2.1.352"]

testSameNewTarget :: IO ()
testSameNewTarget = do
  p <- plan "2.1.356" "2.1.356" ["2.1.355", "2.1.352"]
  assertEq "one line for the shared target" [line "latest" "2.1.355" "2.1.356" True] (cpLines p)
  assertEq "the old stable is a removal" [v "2.1.352"] (channelRemovals p [])

testKeepHoldsRemoval :: IO ()
testKeepHoldsRemoval = do
  p <- plan "2.1.356" "2.1.356" ["2.1.356", "2.1.352"]
  assertEq "kept by an overlay atom" [] (channelRemovals p [v "2.1.356", v "2.1.352"])
  assertEq "no work" False (channelNeedsWork p [v "2.1.356", v "2.1.352"])

testNoLocals :: IO ()
testNoLocals =
  case planChannels (targets "2.1.355" "2.1.352") [] of
    Left _ -> pure ()
    Right p -> fail ("expected an error, got " <> show p)
