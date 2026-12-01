{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes #-}

-- | Orchestration of smoke runs after planning. A session owns the
-- command-scoped resources: leftover sweep, smoke image, tree snapshot (then
-- the tree lock is released), sandbox probe, and compile cache preparation.
-- The run executor performs one planned item inside an open session. The
-- @smoke@ command folds the executor over its plan and prints result lines
-- and the summary; @update@ gates call the executor per unit. Every effect is
-- a field of 'SmokeOps', so the pipeline runs over fakes in tests.
module Smoke.Run
  ( -- * Selection
    missingDefinitions,

    -- * Pipeline
    SmokeOps (..),
    SmokeSummary (..),
    SmokeProgress (..),
    noopSmokeProgress,
    withSmokeSession,
    ItemOutcome (..),
    runItem,
    runSmoke,
    resultLine,
    summaryLines,

    -- * Logs
    smokeLogsRoot,
    pruneRunLogs,
    keptRunLogs,

    -- * Worktree state
    uncommittedPackages,
  )
where

import CLI.Jobs (mapConcurrentlyN)
import CLI.Progress (StepHandle (..), instrumentStepTransitions, noopStepHandle)
import Control.Exception (SomeException, try)
import Control.Monad (filterM, forM, forM_, join)
import Data.Function (on)
import Data.List (groupBy, sortOn)
import Data.Ord (Down (..))
import Data.Text (Text)
import Data.Text qualified as T
import Metrics.Core (Metrics, Outcome (..), withSpan)
import Overlay.Types (Ebuild (..))
import Smoke.Check (SmokeDef)
import Smoke.CompileCache (CacheUse, reportLine, reportWarning)
import Smoke.Container (RunOutcome (..), RunResult (..), renderFailStage, runLogDir)
import Smoke.Plan (PlannedItem (..), SmokeRun (..), itemAtom, itemEbuild)
import System.Directory
  ( createDirectoryIfMissing,
    doesDirectoryExist,
    getModificationTime,
    listDirectory,
    removeDirectoryRecursive,
  )
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import Update.Process
  ( CommandRunner,
    Measure (..),
    ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
  )
import Update.Types (PackageKey, packageKeyText)

-- | Selected keys with no definition, in order.
missingDefinitions :: (PackageKey -> Maybe SmokeDef) -> [PackageKey] -> [PackageKey]
missingDefinitions lookupDef keys = [k | k <- keys, Nothing <- [lookupDef k]]

data SmokeOps = SmokeOps
  { -- | Remove leftover containers and snapshots of dead commands.
    soSweep :: IO (),
    soEnsureImage :: IO (Either Text ()),
    -- | Snapshot the tree, run the continuation with it, and remove it.
    soWithSnapshot :: forall a. IO a -> IO (Either Text a),
    -- | Release the shared tree lock (called once the snapshot exists).
    soReleaseTree :: IO (),
    soProbe :: IO (Either Text ()),
    -- | Clean, reset, and prepare the compile cache; decides whether the
    -- runs use it (never fails the command).
    soPrepareCache :: IO CacheUse,
    -- | One run in a fresh container, logs under the given directory.
    soRun :: (Text -> IO ()) -> CacheUse -> SmokeRun -> SmokeDef -> FilePath -> IO RunOutcome,
    -- | Write one result line to stdout.
    soEmit :: Text -> IO (),
    -- | Report a failed run with its log path.
    soLogFailure :: Text -> IO (),
    soLogWarning :: Text -> IO (),
    soLogInfo :: Text -> IO ()
  }

-- | Each callback carries the same plan index and display identity (atom and lane).
data SmokeProgress = SmokeProgress
  { smokeStarted :: (Text, Int) -> IO (),
    smokeStage :: (Text, Int) -> Text -> IO (),
    smokeFinished :: (Text, Int) -> ItemOutcome -> IO ()
  }

noopSmokeProgress :: SmokeProgress
noopSmokeProgress = SmokeProgress (\_ -> pure ()) (\_ _ -> pure ()) (\_ _ -> pure ())

data SmokeSummary = SmokeSummary
  { ssPassed :: Int,
    ssFailed :: Int,
    ssSkipped :: Int
  }
  deriving (Eq, Show)

-- | Open a session: sweep, image, snapshot, tree release, probe, and cache
-- preparation, then run the continuation with the prepared cache use. The
-- snapshot is removed when the continuation returns or throws. 'Left' is a
-- failure before the continuation ran.
withSmokeSession :: SmokeOps -> (CacheUse -> IO a) -> IO (Either Text a)
withSmokeSession ops k = do
  soSweep ops
  image <- soEnsureImage ops
  case image of
    Left err -> pure (Left err)
    Right () -> do
      result <- soWithSnapshot ops $ do
        soReleaseTree ops
        probe <- soProbe ops
        case probe of
          Left err -> pure (Left err)
          Right () -> Right <$> (soPrepareCache ops >>= k)
      pure (join result)

-- | Perform one planned item in an open session, logging its compile cache
-- report. A run's logs go under @logsDir@.
runItem :: SmokeOps -> (PackageKey -> SmokeDef) -> FilePath -> CacheUse -> PlannedItem -> IO ItemOutcome
runItem = runItemWithStage (\_ -> pure ())

runItemWithStage ::
  (Text -> IO ()) -> SmokeOps -> (PackageKey -> SmokeDef) -> FilePath -> CacheUse -> PlannedItem -> IO ItemOutcome
runItemWithStage progress ops defFor logsDir cache item = case item of
  PlannedSkip _ reason -> pure (Skipped reason)
  PlannedFail _ reason -> pure (Failed "plan" reason Nothing)
  PlannedRun run -> do
    r <- soRun ops progress cache run (defFor (srKey run)) (runLogDir logsDir run)
    forM_ (roCache r) $ \report -> do
      soLogInfo ops (itemAtom item <> ": " <> reportLine report)
      forM_ (reportWarning report) (soLogWarning ops)
    pure $ case roResult r of
      RunPass -> Passed
      RunFail stage why file -> Failed (renderFailStage stage) why (Just file)

-- | The pipeline from the sweep to the last run. 'Left' is a hard failure
-- before the first run. @logsDir@ is this command's log directory.
runSmoke ::
  Metrics ->
  Int ->
  SmokeOps ->
  SmokeProgress ->
  (PackageKey -> SmokeDef) ->
  FilePath ->
  [PlannedItem] ->
  IO (Either Text SmokeSummary)
runSmoke metrics jobs ops progress defFor logsDir items =
  withSpan metrics "steps" [] $ withSmokeSession ops $ \cache -> do
    createDirectoryIfMissing True logsDir
    let groups = groupBy ((==) `on` (key . snd)) (zip [1 ..] items)
        runGroup = mapM (execute cache)
    results <- concat <$> if jobs == 1 then mapM runGroup groups else mapConcurrentlyN metrics jobs runGroup groups
    pure
      SmokeSummary
        { ssPassed = length [() | Passed <- results],
          ssFailed = length [() | Failed {} <- results],
          ssSkipped = length [() | Skipped _ <- results]
        }
  where
    key item = let eb = itemEbuild item in (ebuildCategory eb, ebuildPackage eb)
    total = length items
    execute cache (i, item) = do
      let identity = (itemAtom item, i)
      smokeStarted progress identity
      outcome <- instrumentStepTransitions metrics noopStepHandle $ \steps -> do
        shStatus steps ("[" <> tshow i <> "/" <> tshow total <> "] " <> itemAtom item)
        let stage name = do
              shStatus steps (itemAtom item <> ": " <> name)
              smokeStage progress identity name
        result <- runItemWithStage stage ops defFor logsDir cache item
        shFinish steps $ case result of
          Passed -> OutcomeOk
          Skipped _ -> OutcomeSkip
          Failed {} -> OutcomeFail
        pure result
      smokeFinished progress identity outcome
      soEmit ops (resultLine item outcome)
      case outcome of
        Failed _ why mFile ->
          soLogFailure ops $
            itemAtom item
              <> ": "
              <> why
              <> maybe "" (\f -> " (log: " <> T.pack f <> ")") mFile
        _ -> pure ()
      pure outcome

-- | One item's outcome.
data ItemOutcome
  = Passed
  | Skipped Text
  | -- | Stage, reason, log file.
    Failed Text Text (Maybe FilePath)
  deriving (Eq, Show)

-- | @\<atom\> [(\<lane\>)]: pass@, @: skip: \<reason\>@, or @: fail: \<stage\>@.
resultLine :: PlannedItem -> ItemOutcome -> Text
resultLine item outcome =
  itemAtom item <> ": " <> case outcome of
    Passed -> "pass"
    Skipped reason -> "skip: " <> reason
    Failed stage _ _ -> "fail: " <> stage

-- | Summary log lines: counts and the log directory, then each package
-- tested with uncommitted changes.
summaryLines :: SmokeSummary -> FilePath -> [PackageKey] -> [Text]
summaryLines s logsDir dirty =
  ( "smoke: "
      <> tshow (ssPassed s)
      <> " passed, "
      <> tshow (ssFailed s)
      <> " failed, "
      <> tshow (ssSkipped s)
      <> " skipped; logs in "
      <> T.pack logsDir
  )
    : [packageKeyText k <> " was tested with uncommitted changes" | k <- dirty]

-- | @\<smoke cache\>/logs@.
smokeLogsRoot :: FilePath -> FilePath
smokeLogsRoot cacheDir = cacheDir </> "logs"

-- | Number of earlier commands' log directories kept.
keptRunLogs :: Int
keptRunLogs = 10

-- | Keep the 'keptRunLogs' most recent run directories under @root@ and
-- delete older ones. Best effort.
pruneRunLogs :: FilePath -> IO ()
pruneRunLogs root = do
  exists <- doesDirectoryExist root
  if not exists
    then pure ()
    else do
      names <- listDirectory root
      dirs <- filterM (doesDirectoryExist . (root </>)) names
      dated <- forM dirs $ \d -> (,d) <$> getModificationTime (root </> d)
      let old = drop keptRunLogs (map snd (sortOn (Down . fst) dated))
      forM_ old $ \d -> try @SomeException (removeDirectoryRecursive (root </> d))

-- | Selected packages whose package directory has modified, staged, or
-- untracked files.
uncommittedPackages :: CommandRunner -> FilePath -> [PackageKey] -> IO [PackageKey]
uncommittedPackages run overlay =
  filterM dirty
  where
    dirty key = do
      res <-
        run
          ProcessRequest
            { prMode =
                ExecCmd
                  "git"
                  ["-C", overlay, "status", "--porcelain", "--untracked-files=all", "--", T.unpack (packageKeyText key)],
              prCwd = Nothing,
              prEnv = Nothing,
              prStdin = "",
              prMeasure = Timed
            }
      pure (prExitCode res == ExitSuccess && not (all null (lines (prStdout res))))

tshow :: (Show a) => a -> Text
tshow = T.pack . show
