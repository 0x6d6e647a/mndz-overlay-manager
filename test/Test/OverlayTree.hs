{-# LANGUAGE OverloadedStrings #-}

module Test.OverlayTree (tests) where

import Control.Concurrent.Async (concurrently_)
import Control.Exception (AsyncException (UserInterrupt), IOException, throwIO, try)
import Control.Monad (unless)
import Data.ByteString.Char8 qualified as BSC
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (isInfixOf, isPrefixOf)
import Data.Text qualified as T
import System.Directory (doesDirectoryExist, listDirectory)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (createSymbolicLink)
import System.Timeout (timeout)
import Test.Assert (assertEq, assertLeft, assertTrue)
import Test.Support (withMode)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.OverlayTree
  ( ReentrantTreeLock (..),
    listEbuildNames,
    newTreeLock,
    orUnreadable,
    readEbuild,
    withNewTreeLock,
    withOverlayTree,
    writeEbuild,
  )

tests :: TestTree
tests =
  testGroup
    "Overlay tree lock"
    [ testCase "reader sees a complete old or new ebuild body" testCoherentBody,
      testCase "nested withOverlayTree throws ReentrantTreeLock" testReentrant,
      testCase "apply cannot bypass overlay ebuild IO" testNoPrivateEbuildIO,
      testCase "a file that cannot be read is named once" testUnreadableOverlay,
      testCase "orUnreadable passes every other exception" testOtherExceptions
    ]

testCoherentBody :: IO ()
testCoherentBody =
  withSystemTempDirectory "om-tree-body-" $ \dir -> do
    let path = dir </> "pkg-1.0.ebuild"
        oldBody = T.replicate 4000 "old-line\n"
        newBody = T.replicate 4000 "new-line\n"
    lock <- newTreeLock
    withOverlayTree lock $ \tree -> writeEbuild tree path oldBody
    stop <- newIORef False
    let writer =
          mapM_ (publish . bodyFor) [1 .. 30 :: Int]
            >> writeIORef stop True
        bodyFor i
          | odd i = newBody
          | otherwise = oldBody
        publish body = withOverlayTree lock $ \tree -> writeEbuild tree path body
        reader = do
          body <- withOverlayTree lock $ \tree -> readEbuild tree path
          assertTrue
            "body is entirely old or entirely new"
            (body == oldBody || body == newBody)
          done <- readIORef stop
          unless done reader
    concurrently_ writer reader

testReentrant :: IO ()
testReentrant = do
  lock <- newTreeLock
  result <-
    timeout 2000000 $
      try @ReentrantTreeLock $
        withOverlayTree lock $ \_ ->
          withOverlayTree lock $ \_ -> pure ()
  case result of
    Nothing -> assertFailure "nested withOverlayTree blocked on the same thread"
    Just (Left ReentrantTreeLock) -> pure ()
    Just (Right ()) -> assertFailure "nested withOverlayTree returned"

testUnreadableOverlay :: IO ()
testUnreadableOverlay =
  withSystemTempDirectory "om-tree-unreadable-" $ \dir -> do
    let path = dir </> "pkg-1.0.ebuild"
        loop = dir </> "loop"
        failure what reason action = do
          err <- orUnreadable id (withNewTreeLock action >> assertFailure (what <> " was read"))
          assertTrue (what <> " is named first: " <> T.unpack err) (T.pack dir `T.isPrefixOf` err)
          assertEq (what <> " is named once: " <> T.unpack err) 1 (T.count (T.pack dir) err)
          assertTrue (what <> " has its reason: " <> T.unpack err) (reason `T.isInfixOf` err)
        unread what reason = failure what reason (`readEbuild` path)
    unread "a missing file" "does not exist"
    BSC.writeFile path "KEYWORDS=\"\xff\"\n"
    unread "a file that is not UTF-8" "Cannot decode byte '\\xff'"
    BSC.writeFile path "EAPI=8\n"
    withMode 0 path $ unread "a file without read permission" "ermission denied"
    createSymbolicLink loop loop
    failure "a link to itself" "oop" (\tree -> T.pack . unwords <$> listEbuildNames tree loop)

testOtherExceptions :: IO ()
testOtherExceptions = do
  let ending = orUnreadable (const "reported as unreadable")
      diskFull = userError "disk full"
  assertEq "a result passes" ("read" :: T.Text) =<< ending (pure "read")
  assertEq "an I/O error" diskFull =<< assertLeft "raised" =<< try @IOException (ending (throwIO diskFull))
  assertEq "an interrupt" UserInterrupt =<< assertLeft "raised" =<< try @AsyncException (ending (throwIO UserInterrupt))
  assertEq "a nested lock" ReentrantTreeLock =<< assertLeft "raised" =<< try (ending (throwIO ReentrantTreeLock))

-- | Apply and atom closure must not build a private lock, and overlay ebuild
-- syscalls stay in Update.OverlayTree except an explicit non-ebuild allowlist.
testNoPrivateEbuildIO :: IO ()
testNoPrivateEbuildIO = do
  files <- haskellSources "src"
  violations <- concat <$> mapM scanFile files
  assertEq "no private overlay ebuild IO" [] violations

haskellSources :: FilePath -> IO [FilePath]
haskellSources dir = do
  entries <- listDirectory dir
  concat <$> mapM one entries
  where
    one name = do
      let path = dir </> name
      isDir <- doesDirectoryExist path
      if isDir
        then haskellSources path
        else
          pure [path | ".hs" `isInfixOf` name]

scanFile :: FilePath -> IO [String]
scanFile path
  | path == "src/Update/OverlayTree.hs" = pure []
  | otherwise = do
      ls <- lines <$> readFile path
      pure $ concat $ zipWith (scanLine path) [1 :: Int ..] ls

scanLine :: FilePath -> Int -> String -> [String]
scanLine path n raw =
  let code = stripComment raw
      here = path <> ":" <> show n
      lockHit =
        strictLock path && mentionsNewTreeLock code
      ioHit =
        isIoCall code
          && not (allowedIoLine path raw)
   in [here <> " mentions newTreeLock" | lockHit]
        <> [here <> " raw ebuild IO: " <> strip code | ioHit]

-- | Whole word, so a longer name is not a hit. The task also treats the
-- substring as a bypass, so 'withNewTreeLock' counts.
mentionsNewTreeLock :: String -> Bool
mentionsNewTreeLock = isInfixOf "newTreeLock"

strictLock :: FilePath -> Bool
strictLock path =
  "src/Update/Apply/" `isInfixOf` path
    || path == "src/Update/AtomClosure.hs"

strictIo :: FilePath -> Bool
strictIo path =
  strictLock path
    || path
      `elem` [ -- Only the annotated read and atomic replacement of the advice stamp.
               "src/Smoke/CompileCache.hs",
               "src/Update/CacheEntry.hs",
               "src/Update/Check.hs",
               "src/Update/CheckCache.hs",
               "src/Update/Md5Cache.hs",
               "src/Update/Runtime/Ceilings.hs",
               "src/Update/SourceArchive.hs"
             ]

allowedIoLine :: FilePath -> String -> Bool
allowedIoLine path code
  | not (isIoCall code) = True
  | strictIo path =
      any
        (`isInfixOf` code)
        ["Manifest", "Cargo.lock", "allow-non-ebuild"]
  | otherwise = path `elem` nonEbuildAllowlist

isIoCall :: String -> Bool
isIoCall code =
  any (`followedByArg` code) ["readFile", "writeFile", "renameFile", "removeFile"]

followedByArg :: String -> String -> Bool
followedByArg verb text = go text
  where
    go [] = False
    go rest
      | verb `isPrefixOf` rest && boundary (before rest) && argAfter rest = True
      | otherwise = go (drop 1 rest)
    before rest = take (length text - length rest) text
    boundary prefix =
      case reverse prefix of
        [] -> True
        (c : _) -> not (isIdent c)
    argAfter rest =
      case drop (length verb) rest of
        (c : _) -> c == ' ' || c == '\t'
        _ -> False

isIdent :: Char -> Bool
isIdent c = c == '_' || isAsciiUpper c || isAsciiLower c || isDigit c

nonEbuildAllowlist :: [FilePath]
nonEbuildAllowlist =
  [ "src/Build/GitRev.hs",
    "src/Build/Info.hs",
    "src/Config/Loader.hs",
    "src/Metrics/Container.hs",
    "src/Metrics/Process.hs",
    "src/Metrics/Recorder.hs",
    "src/Metrics/Sampler.hs",
    "src/Metrics/Startup.hs",
    "src/Overlay/Validation.hs",
    -- Reads /proc/self/status for the SIGHUP disposition; no overlay files.
    "src/Process/Hangup.hs",
    -- Reads /proc/<pid>/stat; no overlay files.
    "src/Process/Owner.hs",
    "src/Smoke/Container.hs",
    "src/Smoke/Image.hs",
    -- Embeds data/prefix at compile time.
    "src/Smoke/Prefix/Embed.hs",
    -- Prefix image recipes, build contexts, logs, and sidecar under the cache.
    "src/Smoke/Prefix/Image.hs",
    -- Reads ebuilds from a gate's private overlay snapshot.
    "src/Smoke/Plan.hs",
    "src/Update/Assets/Hash.hs",
    "src/Update/Assets/Release.hs",
    -- Reads the unit's Manifest and md5-cache entry.
    "src/Update/Assets/Verify.hs",
    "src/Update/Bun/Cache.hs",
    "src/Update/Cargo/Crates.hs",
    -- Throwaway projects and vendor output under the unit work directory.
    "src/Update/Cargo/GitVendor.hs",
    -- The craft-i18n checkout and stage under the unit work directory.
    "src/Update/Cargo/LanguageData.hs",
    "src/Update/Cargo/Msrv.hs",
    "src/Update/DiskSpace.hs",
    "src/Update/Distfiles.hs",
    "src/Update/Gastown/Gates.hs",
    -- Reads md5-cache entries from a gate's private candidate snapshot.
    "src/Update/Gate/Session.hs",
    -- Private snapshot and staging directories.
    "src/Update/Gate/Snapshot.hs",
    "src/Update/Gate/Staging.hs",
    -- Held entries under the cache; rollback runs under the tree lock.
    "src/Update/Held.hs",
    "src/Update/GentooTree.hs",
    "src/Update/GitHubToken.hs",
    "src/Update/GpgAgent.hs",
    "src/Update/Go/Vendor.hs",
    "src/Update/Materialize/Ensure.hs",
    "src/Update/Npm/Cache.hs",
    "src/Update/Pack/XzTar.hs",
    "src/Update/Pdm/Deps.hs",
    "src/Update/Pdm/Lock.hs",
    "src/Update/Sbcl/Deps.hs",
    "src/Update/SshAgent.hs",
    -- Files of upstream repositories under the cache.
    "src/Update/UpstreamStore.hs",
    "src/Update/Uv/Deps.hs",
    "src/Update/Uv/Lock.hs",
    "src/Update/Uv/Python.hs"
  ]

stripComment :: String -> String
stripComment = go False
  where
    go _ [] = []
    go False ('-' : '-' : _) = []
    go False ('"' : rest) = '"' : go True rest
    go True ('"' : rest) = '"' : go False rest
    go inString (c : rest) = c : go inString rest

strip :: String -> String
strip = dropWhile (`elem` [' ', '\t'])
