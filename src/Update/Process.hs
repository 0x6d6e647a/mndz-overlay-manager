-- | Thin process/command seam for production adapters.
--
-- Domain @*Ops@ records stay the orchestration inject point; this module
-- supplies a uniform request/result runner so production process bodies can be
-- Unit-heated with scripted fakes (no live PATH tools).
module Update.Process
  ( Measure (..),
    ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
    CommandRunner,
    productionCommandRunner,
    groupedCommandRunner,
    Teardown (..),
    plainTeardown,
    RemovalClock (..),
    productionRemovalClock,
    executableOnPathOf,
    findOnPathOf,
    observeStderr,
    observedLengths,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (concurrently, withAsync)
import Control.Concurrent.STM (atomically, flushTBQueue, isFullTBQueue, newTBQueueIO, readTBQueue, writeTBQueue)
import Control.Exception (IOException, finally, onException, try)
import Control.Monad (forever, unless, void, when)
import Data.ByteString qualified as BS
import Data.Foldable (for_)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)
import Data.Word (Word64)
import GHC.Clock (getMonotonicTimeNSec)
import System.Directory (findExecutablesInDirectories)
import System.Exit (ExitCode)
import System.FilePath (splitSearchPath)
import System.IO (hClose, hPutStr)
import System.Posix.Signals (sigKILL, signalProcessGroup)
import System.Process
  ( CreateProcess (..),
    StdStream (CreatePipe),
    getPid,
    proc,
    readCreateProcessWithExitCode,
    shell,
    waitForProcess,
    withCreateProcess,
  )

-- | How to invoke the process: argv exec or shell string.
data ProcessMode
  = -- | @proc cmd args@
    ExecCmd
      { pmCmd :: FilePath,
        pmArgs :: [String]
      }
  | -- | @shell cmd@ (ebuild-style)
    ShellCmd
      { pmShell :: String
      }
  deriving (Eq, Show)

-- | How run metrics measure a request.
data Measure
  = -- | Wrap with GNU time and record a @proc@ span (the default).
    Timed
  | TimedObserved Observer
  | -- | Like 'Timed', plus @interactive: true@ on the span (the process may
    -- wait on the operator).
    TimedInteractive
  | -- | Host side of a materialize container exec: like 'Timed', but the
    -- time file is the @.outer@ half of an inner/outer pair.
    TimedContainerExec
  | -- | Long-lived session process: never wrapped; its owner records a
    -- lifecycle span.
    Lifecycle
  | -- | Run as-is with no span.
    Untimed
  deriving (Eq, Show)

-- | Process invocation request.
data ProcessRequest = ProcessRequest
  { prMode :: ProcessMode,
    prCwd :: Maybe FilePath,
    prEnv :: Maybe [(String, String)],
    prStdin :: String,
    prMeasure :: Measure
  }
  deriving (Eq, Show)

-- | Captured process result.
data ProcessResult = ProcessResult
  { prExitCode :: ExitCode,
    prStdout :: String,
    prStderr :: String
  }
  deriving (Eq, Show)

-- | Injectable process runner.
type CommandRunner = ProcessRequest -> IO ProcessResult

-- | How containers and images are removed. @update@ passes one whose removals
-- a second stop press may skip, and which starts no further package container
-- once a removal could not be confirmed.
data Teardown = Teardown
  { -- | Run a removal, given the step's name (for the waiting-on report).
    runTeardown :: Text -> IO () -> IO (),
    -- | Log a removal that could not be confirmed.
    warnTeardown :: Text -> IO (),
    -- | Paces the confirmation of a removal.
    removalClock :: RemovalClock,
    -- | Why no package container may start now, if that is so.
    admissionError :: IO (Maybe Text),
    -- | Told the container whose removal could not be confirmed.
    blockAdmission :: Text -> IO ()
  }

-- | Configuration records holding a 'Teardown' keep their 'Eq' and 'Show':
-- every teardown compares equal.
instance Eq Teardown where
  _ == _ = True

instance Show Teardown where
  show _ = "Teardown"

-- | Run every removal unchanged, log nothing, and never stop containers from
-- starting.
plainTeardown :: Teardown
plainTeardown =
  Teardown
    { runTeardown = \_ act -> act,
      warnTeardown = \_ -> pure (),
      removalClock = productionRemovalClock,
      admissionError = pure Nothing,
      blockAdmission = \_ -> pure ()
    }

-- | Monotonic nanoseconds, and a delay in microseconds.
data RemovalClock = RemovalClock
  { rcNow :: IO Word64,
    rcDelay :: Int -> IO ()
  }

productionRemovalClock :: RemovalClock
productionRemovalClock = RemovalClock getMonotonicTimeNSec threadDelay

-- | Production runner mapping to @readCreateProcessWithExitCode@.
productionCommandRunner :: CommandRunner
productionCommandRunner = runWith id

-- | 'productionCommandRunner' with each child in its own process group, so
-- a Ctrl-C at the terminal does not reach it (the @git@ commands a hold
-- runs: only the program's third stop press may cut a hold short).
groupedCommandRunner :: CommandRunner
groupedCommandRunner = runWith (\cp -> cp {create_group = True})

runWith :: (CreateProcess -> CreateProcess) -> CommandRunner
runWith adjust req = do
  let base = case prMode req of
        ExecCmd cmd args -> proc cmd args
        ShellCmd cmd -> shell cmd
      cp =
        adjust
          base
            { cwd = prCwd req,
              env = prEnv req
            }
  (code, out, err) <- case prMeasure req of
    TimedObserved observer -> runObserved observer cp (prStdin req)
    _ -> readCreateProcessWithExitCode cp (prStdin req)
  pure
    ProcessResult
      { prExitCode = code,
        prStdout = out,
        prStderr = err
      }

-- | @name@ found on the @PATH@ of an explicit child environment.
--
-- 'createProcess' searches the parent's @PATH@ even when the child gets its
-- own environment. The bare name is returned when that @PATH@ does not have it.
executableOnPathOf :: [(String, String)] -> String -> IO FilePath
executableOnPathOf env0 name = fromMaybe name <$> findOnPathOf env0 name

-- | @name@ on the @PATH@ of an explicit child environment, if it is there.
findOnPathOf :: [(String, String)] -> String -> IO (Maybe FilePath)
findOnPathOf env0 name =
  case lookup "PATH" env0 of
    Nothing -> pure Nothing
    Just path -> listToMaybe <$> findExecutablesInDirectories (splitSearchPath path) name

-- The hook is local to this request. Its identity can be compared without
-- evaluating the callback or including captured data in logs.
data Observer = Observer (IORef (Maybe (Int, Int))) (BS.ByteString -> IO ())

instance Eq Observer where
  Observer a _ == Observer b _ = a == b

instance Show Observer where
  show _ = "<stderr observer>"

-- | Observe stderr chunks on an ordinary timed invocation. An empty
-- chunk signals dropped data and invalidates any partial record.
observeStderr :: (BS.ByteString -> IO ()) -> CommandRunner -> CommandRunner
observeStderr notify run req = do
  token <- newIORef Nothing
  run req {prMeasure = TimedObserved (Observer token notify)}

-- Drain both pipes independently of the bounded observer queue. Keep the
-- original stream for status, diagnostics and measured byte counts.
runObserved :: Observer -> CreateProcess -> String -> IO (ExitCode, String, String)
runObserved (Observer sizes notify) cp input = do
  queue <- newTBQueueIO 16
  let enqueue bytes = atomically $ do
        full <- isFullTBQueue queue
        when full $ do
          void (flushTBQueue queue)
          writeTBQueue queue BS.empty
        writeTBQueue queue bytes
      drain h chunks = do
        bytes <- BS.hGetSome h 16384
        if BS.null bytes
          then pure (BS.concat (reverse chunks))
          else enqueue bytes >> drain h (bytes : chunks)
      observer = forever (atomically (readTBQueue queue) >>= notify)
      decode = T.unpack . TE.decodeUtf8With lenientDecode
      pipes = cp {std_in = CreatePipe, std_out = CreatePipe, std_err = CreatePipe, create_group = True}
  withAsync observer $ \_ ->
    withCreateProcess pipes $ \stdinH stdoutH stderrH child ->
      case (stdinH, stdoutH, stderrH) of
        (Just hin, Just hout, Just herr) -> do
          pid <- getPid child
          let stop = for_ pid $ \group -> void (try @IOException (signalProcessGroup sigKILL group))
              writeInput = unless (null input) (hPutStr hin input) `finally` hClose hin
              collect = do
                (_, (out, err)) <- concurrently writeInput (concurrently (BS.hGetContents hout) (drain herr []))
                code <- waitForProcess child
                writeIORef sizes (Just (BS.length out, BS.length err))
                pure (code, decode out, decode err)
          collect `onException` stop
        _ -> ioError (userError "missing observed process pipes")

observedLengths :: Measure -> IO (Maybe (Int, Int))
observedLengths (TimedObserved (Observer sizes _)) = readIORef sizes
observedLengths _ = pure Nothing
