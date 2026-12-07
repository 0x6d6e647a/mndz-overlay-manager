{-# LANGUAGE OverloadedStrings #-}

-- | Per-package smoke checks: types, combinators, and the interpreter.
--
-- A check is named, runs one or more commands in order, and stops at the
-- first command whose expectation fails. Expectations are host functions over
-- the captured outcome. The interpreter takes the exec and network functions
-- as arguments, so it runs against fakes in tests.
module Smoke.Check
  ( -- * Types
    Command (..),
    Outcome (..),
    CheckCtx (..),
    Expect,
    Step (..),
    Check (..),
    SmokeDef (..),
    PrefixSupport (..),
    prefixUnsupported,
    definitionError,
    defaultCheckTimeout,

    -- * Commands
    argv,
    shell,

    -- * Expectations
    exitsWith,
    outputContains,
    outputContainsPv,
    outputLacks,
    firstLineIs,
    allOf,

    -- * Checks
    check,
    step,
    versionCheck,
    helpCheck,
    filesExist,
    networked,
    timeoutAfter,
    smokeDef,

    -- * Interpreter
    CheckIO (..),
    CheckResult (..),
    runChecks,
    failedCheckNames,
    renderCommand,
    resolveCommand,
    resolvePath,
  )
where

import Control.Applicative ((<|>))
import Data.List (find)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Version (EbuildVersion)
import Update.Types (PackageKey)

-- | One command run as the check user. @cmdArgv@ is passed to @timeout@ as
-- is; 'shell' wraps a script in @sh -c@.
data Command = Command
  { cmdArgv :: [Text],
    cmdStdin :: Text,
    cmdEnv :: [(Text, Text)]
  }
  deriving (Eq, Show)

-- | Captured result of one command.
data Outcome = Outcome
  { oExit :: Int,
    oStdout :: Text,
    oStderr :: Text
  }
  deriving (Eq, Show)

-- | The ebuild under test. @ccPv@ is its PV without revision. @ccEprefix@
-- is the prefix's @EPREFIX@ in a prefix run and empty in a native run.
data CheckCtx = CheckCtx
  { ccKey :: PackageKey,
    ccVersion :: EbuildVersion,
    ccPv :: Text,
    ccEprefix :: Text
  }
  deriving (Eq, Show)

type Expect = CheckCtx -> Outcome -> Either Text ()

data Step = Step
  { stCommand :: CheckCtx -> Command,
    stExpect :: Expect
  }

data Check = Check
  { ckName :: Text,
    ckNetwork :: Bool,
    -- | Limit per command, in seconds.
    ckTimeout :: Int,
    ckSteps :: NonEmpty Step
  }

data SmokeDef = SmokeDef
  { sdChecks :: NonEmpty Check,
    -- | Gentoo atoms installed after the package for use by checks.
    sdExtraAtoms :: [Text],
    -- | Gentoo atoms whose testing keywords are accepted for these runs.
    sdAcceptKeywords :: [Text],
    -- | @package.use@ lines (atom and flags) for these runs.
    sdPackageUse :: [Text],
    -- | Groups the check user joins after the installs, for this
    -- package's runs only.
    sdCheckGroups :: [Text],
    -- | Whether the package runs in the prefix smoke type.
    sdPrefix :: PrefixSupport
  }

-- | A package the prefix smoke type cannot test, with the reason shown in
-- its @skip: prefix unsupported: \<reason\>@ result.
data PrefixSupport
  = PrefixSupported
  | PrefixUnsupported Text
  deriving (Eq, Show)

-- | Declare a definition unsupported in prefix.
prefixUnsupported :: Text -> SmokeDef -> SmokeDef
prefixUnsupported reason d = d {sdPrefix = PrefixUnsupported reason}

-- | Why a definition is invalid: a prefix-unsupported declaration needs a
-- non-empty reason.
definitionError :: SmokeDef -> Maybe Text
definitionError d = case sdPrefix d of
  PrefixUnsupported reason | T.null (T.strip reason) -> Just "a prefix-unsupported declaration has no reason"
  _ -> Nothing

defaultCheckTimeout :: Int
defaultCheckTimeout = 60

argv :: [Text] -> Command
argv as = Command {cmdArgv = as, cmdStdin = "", cmdEnv = []}

shell :: Text -> Command
shell script = argv ["sh", "-c", script]

output :: Outcome -> Text
output o = oStdout o <> oStderr o

exitsWith :: Int -> Expect
exitsWith code _ o
  | oExit o == code = Right ()
  | otherwise =
      Left ("exited " <> tshow (oExit o) <> ", expected " <> tshow code)

outputContains :: Text -> Expect
outputContains needle _ o
  | needle `T.isInfixOf` output o = Right ()
  | otherwise = Left ("output does not contain " <> quote needle)

-- | Output contains the PV of the ebuild under test.
outputContainsPv :: Expect
outputContainsPv ctx = outputContains (ccPv ctx) ctx

outputLacks :: Text -> Expect
outputLacks needle _ o
  | needle `T.isInfixOf` output o = Left ("output contains " <> quote needle)
  | otherwise = Right ()

-- | First line of standard output, stripped, equals @expected@ with @{PV}@
-- replaced by the PV under test.
firstLineIs :: Text -> Expect
firstLineIs expected ctx o =
  let want = T.replace "{PV}" (ccPv ctx) expected
      got = case T.lines (oStdout o) of
        l : _ -> T.strip l
        [] -> ""
   in if got == want
        then Right ()
        else Left ("first line is " <> quote got <> ", expected " <> quote want)

-- | Every expectation, reporting the first that fails.
allOf :: [Expect] -> Expect
allOf es ctx o = mapM_ (\e -> e ctx o) es

step :: (CheckCtx -> Command) -> Expect -> Step
step = Step

check :: Text -> Step -> [Step] -> Check
check name s ss =
  Check {ckName = name, ckNetwork = False, ckTimeout = defaultCheckTimeout, ckSteps = s :| ss}

-- | @version@: @prog args@ exits 0 and its output contains the PV.
versionCheck :: Text -> [Text] -> Check
versionCheck prog args =
  check "version" (step (const (argv (prog : args))) (allOf [exitsWith 0, outputContainsPv])) []

-- | @help@: @prog --help@ exits 0.
helpCheck :: Text -> Check
helpCheck prog = check "help" (step (const (argv [prog, "--help"])) (exitsWith 0)) []

-- | @files@: every path exists (floor for packages that install no program).
-- Absolute paths resolve under @EPREFIX@ in a prefix run.
filesExist :: [Text] -> Check
filesExist paths =
  check
    "files"
    ( step
        ( \ctx ->
            argv
              ( [ "sh",
                  "-c",
                  "for f; do test -e \"$f\" || { echo \"missing $f\"; exit 1; }; done",
                  "sh"
                ]
                  <> map (resolvePath ctx) paths
              )
        )
        (exitsWith 0)
    )
    []

-- | An absolute path under the run's @EPREFIX@ (unchanged natively).
resolvePath :: CheckCtx -> Text -> Text
resolvePath ctx path
  | "/" `T.isPrefixOf` path = ccEprefix ctx <> path
  | otherwise = path

-- | A command as a prefix run executes it: an absolute program resolves
-- under @EPREFIX@, and @EPREFIX@ is exported so shell snippets can use it.
-- Natively the command is unchanged.
resolveCommand :: CheckCtx -> Command -> Command
resolveCommand ctx cmd
  | T.null (ccEprefix ctx) = cmd
  | otherwise =
      cmd
        { cmdArgv = case cmdArgv cmd of
            prog : rest -> resolvePath ctx prog : rest
            [] -> [],
          cmdEnv = ("EPREFIX", ccEprefix ctx) : filter ((/= "EPREFIX") . fst) (cmdEnv cmd)
        }

networked :: Check -> Check
networked c = c {ckNetwork = True}

timeoutAfter :: Int -> Check -> Check
timeoutAfter secs c = c {ckTimeout = secs}

smokeDef :: Check -> [Check] -> SmokeDef
smokeDef c cs =
  SmokeDef
    { sdChecks = c :| cs,
      sdExtraAtoms = [],
      sdAcceptKeywords = [],
      sdPackageUse = [],
      sdCheckGroups = [],
      sdPrefix = PrefixSupported
    }

------------------------------------------------------------------------
-- Interpreter

-- | Container effects the interpreter needs.
data CheckIO = CheckIO
  { -- | Run a command as the check user, stopped after the limit (seconds).
    cioExec :: Int -> Command -> IO Outcome,
    -- | Attach ('True') or detach the container's network.
    cioNetwork :: Bool -> IO (Either Text ())
  }

data CheckResult = CheckResult
  { crName :: Text,
    -- | 'Nothing' when the check passed.
    crFailure :: Maybe Text,
    -- | Every command run and its output.
    crLog :: Text
  }
  deriving (Eq, Show)

-- | Run every check in order. A failing command stops its check; later
-- checks still run. A network check is attached for its duration only.
-- Commands are resolved for the run's type ('resolveCommand').
runChecks :: CheckIO -> CheckCtx -> NonEmpty Check -> IO [CheckResult]
runChecks cio ctx = traverse one . NE.toList
  where
    one c
      | ckNetwork c = do
          up <- cioNetwork cio True
          case up of
            Left err -> pure (CheckResult (ckName c) (Just ("could not attach the network: " <> err)) "")
            Right () -> do
              r <- steps c
              down <- cioNetwork cio False
              pure $ case down of
                Left err | Nothing <- crFailure r -> r {crFailure = Just ("could not detach the network: " <> err)}
                _ -> r
      | otherwise = steps c
    steps c = go (NE.toList (ckSteps c)) []
      where
        go [] logs = pure (CheckResult (ckName c) Nothing (T.concat (reverse logs)))
        go (s : rest) logs = do
          let cmd = resolveCommand ctx (stCommand s ctx)
          o <- cioExec cio (ckTimeout c) cmd
          let entry = logEntry cmd o
              verdict
                | oExit o `elem` [124, 137] =
                    Left ("stopped after " <> tshow (ckTimeout c) <> " seconds")
                | otherwise = stExpect s ctx o
          case verdict of
            Right () -> go rest (entry : logs)
            Left why ->
              pure
                CheckResult
                  { crName = ckName c,
                    crFailure = Just (excerpt 220 why <> checkNote o),
                    crLog = T.concat (reverse (entry : logs))
                  }

failedCheckNames :: [CheckResult] -> [Text]
failedCheckNames rs = [crName r | r <- rs, Just _ <- [crFailure r]]

renderCommand :: Command -> Text
renderCommand = T.unwords . cmdArgv

logEntry :: Command -> Outcome -> Text
logEntry cmd o =
  T.unlines
    [ "$ " <> renderCommand cmd,
      "[exit " <> tshow (oExit o) <> "]",
      "--- stdout",
      oStdout o,
      "--- stderr",
      oStderr o
    ]

-- | Bound the output excerpt while keeping the expectation or timeout.
-- Lisp conditions can be followed by a long backtrace and debugger output.
checkNote :: Outcome -> Text
checkNote o =
  case missingFile <|> undefinedFunction <|> condition <|> fallback of
    Nothing -> ""
    Just line -> " (" <> excerpt 200 line <> ")"
  where
    ls = filter (not . T.null) (map T.strip (T.lines (oStdout o <> "\n" <> oStderr o)))
    missingFile = do
      line <- find ("does not exist:" `T.isInfixOf`) ls
      let (_, reason) = T.breakOn "The file " line
      pure (if T.null reason then line else reason)
    undefinedFunction =
      find (\line -> "The function " `T.isPrefixOf` line && " is undefined." `T.isSuffixOf` line) ls
    condition = find ("Unhandled " `T.isPrefixOf`) ls
    fallback = case reverse ls of
      line : _ -> Just line
      [] -> Nothing

excerpt :: Int -> Text -> Text
excerpt limit value
  | T.compareLength compact limit /= GT = compact
  | otherwise = T.take (limit - 1) compact <> "…"
  where
    compact = T.unwords (T.words value)

quote :: Text -> Text
quote t = "\"" <> t <> "\""

tshow :: (Show a) => a -> Text
tshow = T.pack . show
