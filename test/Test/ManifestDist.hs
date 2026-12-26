{-# LANGUAGE OverloadedStrings #-}

-- | Exact lookup of @DIST@ records in a Manifest.
module Test.ManifestDist (tests) where

import Data.Text (Text)
import Data.Text qualified as T
import Test.Assert (assertEq)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Test.Tasty.QuickCheck (Property, elements, forAll, listOf, sublistOf, testProperty, (===))
import Update.Manifest.Dist (exactDistSHA512, exactDistSize, manifestHasExactDist, removeDistRecords)

tests :: TestTree
tests =
  testGroup
    "ManifestDist"
    [ testCase "one record by its exact name" testExactName,
      testCase "duplicate records" testDuplicates,
      testCase "size" testSize,
      testCase "SHA512" testSha512,
      testGroup "Properties" [testProperty "exactly the named records are removed" propRemoveRecords]
    ]

propRemoveRecords :: Property
propRemoveRecords =
  forAll (sublistOf names) $ \removed ->
    forAll (listOf line) $ \content ->
      let kept = [body | (body, distfile) <- content, maybe True (`notElem` removed) distfile]
       in removeDistRecords removed (T.unlines (map fst content)) === T.unlines kept
  where
    names = ["a-1.tar.gz", "a-1.tar.gz.sig", "a-1.0.tar.gz", "b.patch"]
    line = do
      distfile <- elements names
      gap <- elements [" ", "  ", "\t"]
      elements
        [ ("DIST" <> gap <> distfile <> gap <> "9 SHA512 ab", Just distfile),
          ("EBUILD " <> distfile <> " 9 SHA512 ab", Nothing),
          ("DIST x-" <> distfile <> " 9 SHA512 ab", Nothing),
          ("", Nothing)
        ]

name :: FilePath
name = "crush-1.0.0.tar.gz"

-- | A record with this size and SHA512 text.
record :: Text -> Text -> Text
record size sha512 = T.unwords ["DIST", T.pack name, size, "BLAKE2B", "ee", "SHA512", sha512]

-- | Presence, size and SHA512 of 'name'.
facts :: [Text] -> (Bool, Maybe Integer, Either Text (Maybe Text))
facts manifest = (manifestHasExactDist text name, exactDistSize text name, exactDistSHA512 text name)
  where
    text = T.unlines manifest

testExactName :: IO ()
testExactName = do
  let others =
        [ "DIST crush-1.0.0.tar.gz.sig 3 BLAKE2B aa SHA512 bb",
          "DIST x-crush-1.0.0.tar.gz 4 BLAKE2B aa SHA512 bb",
          "EBUILD crush-1.0.0.tar.gz 5 BLAKE2B aa SHA512 bb",
          "AUX DIST crush-1.0.0.tar.gz 6 BLAKE2B aa SHA512 bb",
          ""
        ]
  assertEq "absent" (False, Nothing, Right Nothing) (facts others)
  assertEq "present" (True, Just 9, Right (Just "ab12")) (facts (others <> [record "9" "ab12"]))
  assertEq "a path is looked up by its base name" True (manifestHasExactDist (record "9" "ab12") ("/var/cache/distfiles/" <> name))

testDuplicates :: IO ()
testDuplicates = do
  let conflict = (False, Nothing, Left "conflicting duplicate Manifest DIST records for crush-1.0.0.tar.gz")
  assertEq "agreeing" (True, Just 9, Right (Just "ab12")) (facts [record "9" "ab12", record "9" "AB12"])
  assertEq "other size" conflict (facts [record "9" "ab12", record "10" "ab12"])
  assertEq "other SHA512" conflict (facts [record "9" "ab12", record "9" "ab13"])
  assertEq "the last of three differs" conflict (facts [record "9" "ab12", record "9" "ab12", record "9" "cd"])

testSize :: IO ()
testSize = do
  let size text = exactDistSize (record text "ab12") name
  assertEq "larger than a 64-bit number" (Just 18446744073709551617) (size "18446744073709551617")
  assertEq "not a positive number" [Nothing, Nothing, Nothing, Nothing] (map size ["0", "-9", "9x", "many"])
  assertEq "no size at all" (True, Nothing, Right Nothing) (facts ["DIST crush-1.0.0.tar.gz"])

testSha512 :: IO ()
testSha512 = do
  let sha512 text = exactDistSHA512 text name
  assertEq "lower case" (Right (Just "abcdef01")) (sha512 (record "9" "ABCDEF01"))
  assertEq "not hexadecimal" (Right Nothing) (sha512 (record "9" "xyz"))
  assertEq "other hashes only" (Right Nothing) (sha512 "DIST crush-1.0.0.tar.gz 9 BLAKE2B ab")
  assertEq "the name of the hash without a value" (Right Nothing) (sha512 "DIST crush-1.0.0.tar.gz 9 BLAKE2B ab SHA512")
