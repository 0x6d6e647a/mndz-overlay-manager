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
    executableOnPathOf,
    findOnPathOf,
  )
where

import Data.Maybe (fromMaybe, listToMaybe)
import System.Directory (findExecutablesInDirectories)
import System.Exit (ExitCode)
import System.FilePath (splitSearchPath)
import System.Process
  ( CreateProcess (..),
    proc,
    readCreateProcessWithExitCode,
    shell,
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

-- | Production runner mapping to @readCreateProcessWithExitCode@.
productionCommandRunner :: CommandRunner
productionCommandRunner req = do
  let base = case prMode req of
        ExecCmd cmd args -> proc cmd args
        ShellCmd cmd -> shell cmd
      cp =
        base
          { cwd = prCwd req,
            env = prEnv req
          }
  (code, out, err) <- readCreateProcessWithExitCode cp (prStdin req)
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
