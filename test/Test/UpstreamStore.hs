{-# LANGUAGE OverloadedStrings #-}

-- | The files that a run keeps for later ones, on a real filesystem.
module Test.UpstreamStore
  ( tests,
  )
where

import Control.Concurrent.Async (mapConcurrently_)
import Control.Exception (finally)
import Control.Monad (forM_, unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BS8
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (isSuffixOf)
import Data.Text qualified as T
import System.Directory (createDirectoryIfMissing, doesPathExist, listDirectory, removePathForcibly)
import System.FilePath (takeDirectory, takeFileName, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (setFileMode)
import Test.Assert (assertEq, assertTrue)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Test.Tasty.QuickCheck (Gen, Property, checkCoverage, conjoin, counterexample, cover, elements, forAll, frequency, listOf1, testProperty, (===))
import Update.UpstreamStore

tests :: TestTree
tests =
  testGroup
    "UpstreamStore"
    [ testCase "Default Directory" testDefaultDirectory,
      testCase "Round Trip" testRoundTrip,
      testCase "File Names" testFileNames,
      testCase "Only A Full Commit" testOnlyFullCommit,
      testCase "Damaged Files Are Absent" testDamaged,
      testCase "Missing Directory" testMissingDirectory,
      testCase "Directory That Cannot Be Written" testUnwritable,
      testCase "Directory That Cannot Be Read" testUnreadable,
      testCase "Failed Replacement Leaves No Temporary File" testNoTemporaryFile,
      testCase "Two Writers" testTwoWriters,
      testGroup "Properties" [testProperty "a path is one file name of its own" propFileName]
    ]

commit :: T.Text
commit = T.replicate 40 "c"

stored :: FilePath -> StoredFile
stored = StoredFile "storytold" "designcraft" commit

-- | A store in its own directory, and the warnings it gave.
withStore :: (FilePath -> UpstreamStore -> IO [T.Text] -> IO a) -> IO a
withStore act = withSystemTempDirectory "om-store-" $ \tmp -> do
  let dir = tmp </> "upstream-files"
  (store, warnings) <- openAt dir
  act dir store warnings

openAt :: FilePath -> IO (UpstreamStore, IO [T.Text])
openAt dir = do
  warned <- newIORef []
  store <- openUpstreamStore (\w -> modifyIORef' warned (<> [w])) dir
  pure (store, readIORef warned)

pathOf :: FilePath -> StoredFile -> IO FilePath
pathOf dir = maybe (fail "not storable") pure . storedFilePath dir

testDefaultDirectory :: IO ()
testDefaultDirectory = do
  let under base = base </> "mndz" </> "overlay-manager" </> "upstream-files"
  assertEq "XDG_CACHE_HOME" (under "/tmp/cache") (defaultUpstreamStoreDirFromEnv (Just "/tmp/cache") "/home/op")
  assertEq "empty XDG_CACHE_HOME" (under "/home/op/.cache") (defaultUpstreamStoreDirFromEnv (Just "") "/home/op")
  assertEq "no XDG_CACHE_HOME" (under "/home/op/.cache") (defaultUpstreamStoreDirFromEnv Nothing "/home/op")
  assertTrue "this environment" . (under "" `isSuffixOf`) =<< defaultUpstreamStoreDir

testRoundTrip :: IO ()
testRoundTrip = withStore $ \dir store warnings -> do
  let file = stored "crates/engine/Cargo.toml"
  assertEq "absent" Nothing =<< readStoredFile store file
  forM_ ["[package]\n", "", "\n\n", "no newline", BS.pack [0xff, 0xfe, 0x0a, 0x00, 0x80]] $ \body -> do
    writeStoredFile store file body
    assertEq "same bytes" (Just body) =<< readStoredFile store file
  assertEq "place" (dir </> "storytold" </> "designcraft" </> T.unpack commit </> "crates%2Fengine%2FCargo.toml") =<< pathOf dir file
  (later, _) <- openAt dir
  assertEq "a later run" (Just (BS.pack [0xff, 0xfe, 0x0a, 0x00, 0x80])) =<< readStoredFile later file
  assertEq "another path" Nothing =<< readStoredFile store (stored "Cargo.toml")
  assertEq "another commit" Nothing =<< readStoredFile store file {sfCommit = T.replicate 40 "d"}
  assertEq "no warning" [] =<< warnings

testFileNames :: IO ()
testFileNames = withStore $ \dir store warnings -> do
  let paths = ["a/b/Cargo.toml", "a%2Fb/Cargo.toml", "../../../../evil", "..", ".", ".tool-versions", "/etc/passwd", "ünï/Cargo.toml", replicate 300 'x', replicate 301 'x']
      commitDir = dir </> "storytold" </> "designcraft" </> T.unpack commit
  forM_ paths $ \path -> do
    writeStoredFile store (stored path) (BS8.pack (show path))
    assertEq ("directory of " <> path) commitDir . takeDirectory =<< pathOf dir (stored path)
  forM_ paths $ \path ->
    assertEq ("content of " <> path) (Just (BS8.pack (show path))) =<< readStoredFile store (stored path)
  assertEq "one file each" (length paths) . length =<< listDirectory commitDir
  assertEq "nothing outside" ["upstream-files"] =<< listDirectory (takeDirectory dir)
  assertEq "no warning" [] =<< warnings

testOnlyFullCommit :: IO ()
testOnlyFullCommit = withStore $ \dir store warnings -> do
  forM_ ["", "main", "v0.23.0", "refs/tags/v0.23.0", T.replicate 39 "c", T.replicate 41 "c", T.replicate 40 "z", "../" <> T.replicate 37 "c"] $ \ref -> do
    let file = (stored "Cargo.toml") {sfCommit = ref}
    writeStoredFile store file "body"
    assertEq (T.unpack ref) Nothing =<< readStoredFile store file
  assertEq "nothing is stored" False =<< doesPathExist dir
  assertEq "no warning" [] =<< warnings

testDamaged :: IO ()
testDamaged = withStore $ \dir store warnings -> do
  let file = stored "Cargo.toml"
      body = "[package]\nname = \"designcraft\"\n"
  path <- writeStoredFile store file body >> pathOf dir file
  good <- BS.readFile path
  let firstLine = BS8.takeWhile (/= '\n') good
  forM_
    [ ("empty", ""),
      ("cut short", BS.dropEnd 5 good),
      ("cut after the first line", firstLine <> "\n"),
      ("cut in the first line", BS.take 20 good),
      ("changed byte", BS.dropEnd 2 good <> "X\n"),
      ("longer", good <> "\n"),
      ("no first line", body),
      ("other first line", BS8.map (\c -> if c == '6' then '7' else c) firstLine <> "\n" <> body)
    ]
    $ \(label, damaged) -> do
      BS.writeFile path damaged
      assertEq (label <> " counts as absent") Nothing =<< readStoredFile store file
      writeStoredFile store file body
      assertEq (label <> " is repaired") (Just body) =<< readStoredFile store file
      assertEq (label <> " same file") good =<< BS.readFile path
  assertEq "no warning" [] =<< warnings

testMissingDirectory :: IO ()
testMissingDirectory = withStore $ \dir store warnings -> do
  let file = stored "Cargo.toml"
  assertEq "never there" Nothing =<< readStoredFile store file
  writeStoredFile store file "body"
  removePathForcibly dir
  assertEq "deleted" Nothing =<< readStoredFile store file
  writeStoredFile store file "body"
  assertEq "created again" (Just "body") =<< readStoredFile store file
  assertEq "no warning" [] =<< warnings

-- | The one warning, which names the directory and this cause.
assertWarned :: FilePath -> T.Text -> [T.Text] -> IO ()
assertWarned dir cause = \case
  [w] -> do
    assertTrue ("names the directory: " <> T.unpack w) (T.pack dir `T.isInfixOf` w)
    assertTrue ("names the cause: " <> T.unpack w) (cause `T.isInfixOf` w)
    assertEq "one line" 1 (length (T.lines w))
  ws -> assertEq "one warning" 1 (length ws)

testUnwritable :: IO ()
testUnwritable = withStore $ \dir store warnings -> do
  let file = stored "Cargo.toml"
      other = (stored "Cargo.toml") {sfRepo = "wordcraft"}
  writeStoredFile store file "body"
  setFileMode (dir </> "storytold") 0o555
  flip finally (setFileMode (dir </> "storytold") 0o755) $ do
    writeStoredFile store other "body"
    writeStoredFile store other "body"
    assertWarned dir "ermission denied" =<< warnings
  writeStoredFile store other "body"
  assertEq "writing stopped" Nothing =<< readStoredFile store other
  assertEq "reading goes on" (Just "body") =<< readStoredFile store file
  (later, _) <- openAt dir
  writeStoredFile later other "body"
  assertEq "a later run writes" (Just "body") =<< readStoredFile later other

testUnreadable :: IO ()
testUnreadable = withStore $ \dir store warnings -> do
  let file = stored "Cargo.toml"
  writeStoredFile store file "body"
  setFileMode dir 0o000
  flip finally (setFileMode dir 0o755) $ do
    assertEq "absent" Nothing =<< readStoredFile store file
    assertEq "absent again" Nothing =<< readStoredFile store file
    writeStoredFile store file "body"
    assertWarned dir "ermission denied" =<< warnings

-- | The content is written, and then cannot take its place.
testNoTemporaryFile :: IO ()
testNoTemporaryFile = withStore $ \dir store warnings -> do
  let file = stored "Cargo.toml"
  path <- pathOf dir file
  createDirectoryIfMissing True (path </> "in the way")
  writeStoredFile store file "body"
  assertEq "only what was there" [takeFileName path] =<< listDirectory (takeDirectory path)
  assertWarned dir (T.pack (takeFileName path)) =<< warnings

testTwoWriters :: IO ()
testTwoWriters = withStore $ \dir store warnings -> do
  (second, secondWarnings) <- openAt dir
  let file = stored "Cargo.lock"
      body = BS.replicate 300_000 0x61 <> "\n" :: ByteString
  path <- pathOf dir file
  forM_ [1 .. 20 :: Int] $ \_ -> do
    mapConcurrently_ (\s -> writeStoredFile s file body) [store, second, store, second]
    whole <- readStoredFile store file
    unless (whole == Just body) $ fail "the stored file is not whole"
  assertEq "one file" [takeFileName path] =<< listDirectory (takeDirectory path)
  assertEq "no warning" ([], []) =<< ((,) <$> warnings <*> secondWarnings)

propFileName :: Property
propFileName = checkCoverage . forAll ((,) <$> genPath <*> genPath) $ \(a, b) ->
  cover 5 (length a > 255) "long" . cover 5 (take 1 a == ".") "leading dot" . cover 20 ('/' `elem` a) "slash" $
    conjoin
      [ counterexample "in the commit's directory" (fmap takeDirectory (place a) === Just commitDir),
        counterexample "a file name" (maybe False (isFileName . takeFileName) (place a)),
        counterexample "its own" ((place a == place b) === (a == b))
      ]
  where
    place = storedFilePath "/store" . stored
    commitDir = "/store" </> "storytold" </> "designcraft" </> T.unpack commit
    isFileName name = not (null name) && take 1 name /= "." && length name <= 255

genPath :: Gen FilePath
genPath =
  frequency
    [ (4, concat <$> listOf1 piece),
      (1, (\c n -> replicate (250 + n) c) <$> elements "a%" <*> elements [0 .. 20])
    ]
  where
    piece = elements ["a", ".", "..", "/", "%", "%2F", "Cargo.toml", " ", "é", "sha256-"]
