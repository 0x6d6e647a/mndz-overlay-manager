{-# LANGUAGE OverloadedStrings #-}

-- | Stand-ins for the programs that the deps builders run.
--
-- A 'Fake' answers commands from a table and records every one. A command that
-- no entry answers fails the test. The answers come from captured output under
-- @test/fixtures/@, and @tar@ can run for real, so that a test can read the
-- finished archive.
module Test.FakeTools
  ( Fake (..),
    Tool,
    newFake,
    exec,
    ok,
    failed,
    realTar,
    gitClone,
    fixture,
    sdist,
    tarGz,
    recordHash,
    sha256,
    archiveFiles,
    tarGzMembers,
  )
where

import Codec.Compression.GZip qualified as GZip
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BSC
import Data.ByteString.Lazy qualified as BL
import Data.Char (isHexDigit)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (isSuffixOf)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (listToMaybe, mapMaybe)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Text.IO qualified as TIO
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, listDirectory)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Process (callProcess, readProcess)
import Test.Tasty.HUnit (assertFailure)
import Text.Printf (printf)
import Update.Assets.Hash (FileDigests (..), hashBytes)
import Update.Pack.XzTar (hermeticTarArgs)
import Update.Process
  ( CommandRunner,
    ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
    productionCommandRunner,
  )

data Fake = Fake
  { fkRun :: CommandRunner,
    -- | Add a line to the log that is not a command, such as a progress step.
    fkNote :: T.Text -> IO (),
    -- | Everything that happened so far, oldest first.
    fkLog :: IO [T.Text],
    -- | The commands alone, oldest first.
    fkRequests :: IO [ProcessRequest]
  }

-- | One entry of the table: the answer, or 'Nothing' for another command.
type Tool = ProcessRequest -> Maybe (IO ProcessResult)

-- | @names@ gives directories a short name in the log. @failAt@ makes the
-- command with that number, counted from 1, fail with @broken at step N@.
newFake :: [(FilePath, T.Text)] -> Maybe Int -> [Tool] -> IO Fake
newFake names failAt tools = do
  logRef <- newIORef []
  requestsRef <- newIORef []
  let note line = modifyIORef' logRef (line :)
      run req = do
        modifyIORef' requestsRef (req :)
        note (render names req)
        step <- length <$> readIORef requestsRef
        case listToMaybe (mapMaybe ($ req) tools) of
          _ | Just step == failAt -> pure (failed ("broken at step " <> show step))
          Just answer -> answer
          Nothing -> assertFailure ("no fake answers: " <> T.unpack (render names req))
  pure
    Fake
      { fkRun = run,
        fkNote = note,
        fkLog = reverse <$> readIORef logRef,
        fkRequests = reverse <$> readIORef requestsRef
      }

-- | The command line, after its working directory in parentheses. Random parts
-- of scratch directory names become @*@, and the fixed flags of a hermetic
-- @tar@ become @HERMETIC@.
render :: [(FilePath, T.Text)] -> ProcessRequest -> T.Text
render names req =
  foldl' scratch named ["uv-backend-plan-", "uv-sdist-url-", "uv-probe-"]
  where
    raw = maybe "" (\dir -> "(" <> T.pack dir <> ") ") (prCwd req) <> command
    command = case prMode req of
      ExecCmd cmd args -> T.pack (unwords (cmd : args))
      ShellCmd line -> "sh: " <> T.pack line
    named =
      foldl'
        (\text (path, name) -> T.replace path name text)
        raw
        ((T.pack (unwords hermeticTarArgs), "HERMETIC") : [(T.pack path, name) | (path, name) <- names])
    scratch text prefix =
      case T.breakOn prefix text of
        (_, "") -> text
        (before, after) -> before <> prefix <> "*" <> scratch (T.dropWhile (`notElem` ("/ " :: String)) after) prefix

exec :: ProcessRequest -> Maybe (FilePath, [String])
exec req = case prMode req of
  ExecCmd cmd args -> Just (cmd, args)
  ShellCmd _ -> Nothing

ok :: T.Text -> ProcessResult
ok out = ProcessResult {prExitCode = ExitSuccess, prStdout = T.unpack out, prStderr = ""}

failed :: String -> ProcessResult
failed err = ProcessResult {prExitCode = ExitFailure 1, prStdout = "", prStderr = err}

realTar :: Tool
realTar req = case exec req of
  Just ("tar", _) -> Just (productionCommandRunner req)
  _ -> Nothing

-- | A clone that writes these files, by path below the clone.
gitClone :: [(FilePath, T.Text)] -> Tool
gitClone files req = case exec req of
  Just ("git", ["clone", "--depth", "1", "--branch", _, _, dest]) -> Just $ do
    createDirectoryIfMissing True dest
    writeTree dest files
    pure (ok "")
  _ -> Nothing

writeTree :: FilePath -> [(FilePath, T.Text)] -> IO ()
writeTree root =
  mapM_
    ( \(path, body) -> do
        createDirectoryIfMissing True (root </> dirOf path)
        TIO.writeFile (root </> path) body
    )
  where
    dirOf = reverse . dropWhile (/= '/') . reverse

fixture :: FilePath -> IO T.Text
fixture path = TIO.readFile ("test/fixtures" </> path)

-- | A source distribution with the given top directory, build requirements
-- and further files. 'Nothing' leaves out @pyproject.toml@.
sdist :: T.Text -> Maybe [T.Text] -> [(FilePath, T.Text)] -> BS.ByteString
sdist top requires files =
  tarGz
    [ (T.unpack top </> path, body)
    | (path, body) <- ("PKG-INFO", "Metadata-Version: 2.2\n") : pyproject <> files
    ]
  where
    pyproject =
      [ ("pyproject.toml", "[build-system]\nrequires = [" <> T.intercalate ", " (map quoted reqs) <> "]\n")
      | Just reqs <- [requires]
      ]
    quoted req = "\"" <> req <> "\""

-- | A gzipped tar of these files. The bytes depend only on the arguments, so
-- a test knows the hash before a download happens.
tarGz :: [(FilePath, T.Text)] -> BS.ByteString
tarGz files =
  BL.toStrict (GZip.compress (BL.fromStrict (foldMap entry files <> BS.replicate 1024 0)))
  where
    entry (path, text) =
      let body = encodeUtf8 text
          size = BS.length body
       in header path size <> body <> BS.replicate ((512 - size `mod` 512) `mod` 512) 0
    header path size =
      let withSum field = BS.concat [field100 path, "0000644\0", "0000000\0", "0000000\0", octal 11 size, octal 11 0, field, "0", BS.replicate 100 0, "ustar\0", "00", BS.replicate 247 0]
          checksum = BS.foldl' (\acc byte -> acc + fromIntegral byte) 0 (withSum "        ") :: Int
       in withSum (BSC.pack (printf "%06o" checksum) <> "\0 ")
    field100 path = BSC.pack path <> BS.replicate (100 - length path) 0
    octal :: Int -> Int -> BS.ByteString
    octal width n = BSC.pack (printf "%0*o" width n) <> "\0"

-- | Put the hash of a generated file into a captured document, after each
-- place that names the file. Nothing else changes.
recordHash :: (T.Text, BS.ByteString) -> T.Text -> T.Text
recordHash (file, body) text =
  case T.breakOn file text of
    (_, "") -> text
    (before, found) ->
      let (toHash, hashAndRest) = T.breakOn "sha256" found
          (toHex, hexAndRest) = T.break isHexDigit (T.drop 6 hashAndRest)
          (old, rest) = T.span isHexDigit hexAndRest
       in if T.length old == 64
            then before <> toHash <> "sha256" <> toHex <> sha256 body <> recordHash (file, body) rest
            else text

sha256 :: BS.ByteString -> T.Text
sha256 = digestSHA256 . hashBytes

-- | Every file of a finished @.tar.xz@, by path.
archiveFiles :: FilePath -> IO (Map FilePath BS.ByteString)
archiveFiles archive =
  withSystemTempDirectory "unpacked" $ \dir -> do
    callProcess "tar" ["-xJf", archive, "-C", dir]
    Map.fromList <$> filesBelow dir ""

filesBelow :: FilePath -> FilePath -> IO [(FilePath, BS.ByteString)]
filesBelow root rel = do
  names <- listDirectory (root </> rel)
  concat <$> mapM (visit . (rel </>)) names
  where
    visit path = do
      isDir <- doesDirectoryExist (root </> path)
      if isDir
        then filesBelow root path
        else do
          body <- BS.readFile (root </> path)
          pure [(path, body)]

-- | File members of a @.tar.gz@ held in memory.
tarGzMembers :: BS.ByteString -> IO [FilePath]
tarGzMembers body =
  withSystemTempDirectory "members" $ \dir -> do
    let path = dir </> "a.tar.gz"
    BS.writeFile path body
    filter (not . ("/" `isSuffixOf`)) . lines <$> readProcess "tar" ["-tzf", path] ""
