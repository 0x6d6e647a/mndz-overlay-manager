{-# LANGUAGE OverloadedStrings #-}

module Test.Engines (tests) where

import Data.Foldable (for_)
import Data.Maybe (catMaybes)
import Data.Text qualified as T
import Data.Traversable (for)
import Test.Assert (assertEq, assertTrue)
import Test.Support (fromJson, referenceRows)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase, (@?=))
import Test.Tasty.QuickCheck (Property, elements, forAll, testProperty, (===))
import Update.Engines (parseEnginesMinimum)

tests :: TestTree
tests =
  testGroup
    "Engines"
    [ testCase "accept bare" $ parseEnginesMinimum "1.2.3" @?= Just "1.2.3",
      testCase "accept v prefix" $ parseEnginesMinimum "v1.2.3" @?= Just "1.2.3",
      testCase "accept >=" $ parseEnginesMinimum ">=1.2.3" @?= Just "1.2.3",
      testCase "accept caret" $ parseEnginesMinimum "^1.2.3" @?= Just "1.2.3",
      testCase "accept or lowest" $ parseEnginesMinimum "1.0.0 || 2.0.0" @?= Just "1.0.0",
      testCase
        "accept node-gyp disjunction"
        $ parseEnginesMinimum "^22.22.2 || ^24.15.0 || >=26.0.0" @?= Just "22.22.2",
      testCase "reject star" $ parseEnginesMinimum "1.*" @?= Nothing,
      testCase "reject empty" $ parseEnginesMinimum "" @?= Nothing,
      testCase "reject four components" $ parseEnginesMinimum ">=1.2.3.4" @?= Nothing,
      testCase "npm gives the same minimum" testEnginesReference,
      testGroup
        "Properties"
        [ testProperty "complex ranges rejected" propEnginesComplexRejected
        ]
    ]

-- | A range may be refused, but a minimum that is read is the one of npm.
testEnginesReference :: IO ()
testEnginesReference = do
  rows <- referenceRows "engines.tsv"
  assertTrue "has rows" (length rows > 40)
  answers <- for rows $ \case
    [range, lowest] -> do
      let ours = parseEnginesMinimum (fromJson range)
      for_ ours $ \minimum' -> assertEq (T.unpack range) lowest (T.intercalate "." (take 3 (T.splitOn "." minimum' <> ["0", "0"])))
      pure ours
    row -> Nothing <$ assertEq "two columns" 2 (length row)
  assertEq "ranges that are read" 19 (length (catMaybes answers))

propEnginesComplexRejected :: Property
propEnginesComplexRejected =
  forAll
    ( elements
        [ "~1.2.3",
          "1.*",
          ">=1.0 <2.0",
          "1.0.0,2.0.0",
          "1.0.0 - 2.0.0",
          "*",
          "<2.0.0"
        ]
    )
    $ \s ->
      parseEnginesMinimum (T.pack s) === Nothing
