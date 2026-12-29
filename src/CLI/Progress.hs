{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE StrictData #-}

module CLI.Progress
  ( ProgressConfig (..),
    MultiHandle (..),
    mhStatus,
    mhWait,
    atVersion,
    StepHandle (..),
    mkProgressConfig,
    progressEnabled,
    noopMultiHandle,
    noopStepHandle,
    withMultiProgress,
    withApplyProgress,
    withApplyProgressIO,
    renderReadyMulti,
    renderTimedMulti,
    withSmokeProgress,
    withStepProgress,
    runProgressStep,
    pauseActivePanel,
    resumeActivePanel,
    detachActivePanel,
    writeStopNotice,
    -- Test seam (production entry points wrap defaultPanelIO)
    PanelIO (..),
    defaultPanelIO,
    withMultiProgressIO,
    withStepProgressIO,
    -- Pure multi-progress state (for tests)
    ActiveJob (..),
    JobRow (..),
    MultiState (..),
    renderMulti,
    TerminalSize (..),
    multiHandle,
    -- Pure frame draw plan (for tests)
    DrawPlan (..),
    planDraw,
    frameBytes,
    clearBytes,
    -- Metrics spans derived from progress handles
    instrumentMultiHandle,
    instrumentStepTransitions,
  )
where

import CLI.Jobs (GrantState (..), ReadyPool, ReadySnapshot (..), SharedWork (..), SmokeStage (..), WaitReason (..), readySnapshot)
import CLI.Parser (ColorMode (..))
import CLI.TerminalSize (windowSize)
import Colog (LogAction, Message)
import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (Async, cancel, race, waitCatch, withAsync)
import Control.Concurrent.MVar (MVar, newEmptyMVar, newMVar, putMVar, tryPutMVar, tryTakeMVar, withMVar)
import Control.Concurrent.STM (STM, atomically, modifyTVar', newTVarIO, readTVar)
import Control.Exception (IOException, SomeException, finally, mask_, onException, try)
import Control.Monad (unless, void, when)
import Data.Aeson ((.=))
import Data.ByteString qualified as BS
import Data.Char (GeneralCategory (..), generalCategory, isControl, ord, toUpper)
import Data.Foldable (for_)
import Data.Function (on)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.List (groupBy, intercalate, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Word (Word64)
import Foreign.C.Types (CInt (..))
import GHC.Clock (getMonotonicTimeNSec)
import GHC.IO.Exception (IOErrorType (..), IOException (..))
import Layoutz
  ( Color (..),
    Element (renderElement),
    L,
    SpinnerStyle (SpinnerDots),
    spinner,
    text,
    withColor,
  )
import Logging.Bootstrap (LogHold, beginLogHold, flushLogHold, hPutLineQuiet)
import Metrics.Core
  ( Metrics (..),
    Outcome (..),
    SpanId,
    noopMetrics,
    withSpan,
  )
import Smoke.Type (smokeTypeLabel)
import System.IO (Handle, hFlush, hIsTerminalDevice, stderr)
import System.Posix.IO (stdError)
import Text.Printf (printf)
import Update.Types (PackageKey, packageKeyText)

-- | Runtime configuration for activity indicators.
data ProgressConfig = ProgressConfig
  { pcEnabled :: Bool,
    pcColor :: ColorMode,
    pcLogHold :: LogHold,
    pcLogger :: LogAction IO Message,
    -- | Emits the messages a closing panel releases. A recorded run replaces
    -- only 'pcLogger', which has already seen them, so none is recorded twice.
    pcHeldLogger :: LogAction IO Message,
    pcHandle :: Handle,
    -- | Active panel pause controller (set while a multi/step panel is running).
    pcPanelCtrl :: IORef (Maybe PanelController),
    -- | Run metrics recorder ('noopMetrics' unless this run records).
    pcMetrics :: Metrics,
    -- | Open @prompt@ span while the panel is paused for a prompt.
    pcPromptSpan :: IORef (Maybe SpanId),
    -- | Set once the terminal is gone: panels write nothing from then on.
    pcDetached :: IORef Bool
  }

-- | Pause/resume an active activity panel so interactive prompts can own the TTY.
data PanelController = PanelController
  { panelPause :: IO (),
    panelResume :: IO (),
    -- | Wait until no frame is being written.
    panelSettle :: IO (),
    -- | Write one line above the panel right away (see 'writeStopNotice').
    panelNotice :: String -> IO ()
  }

-- | Handle for multi-progress package rows.
--
-- Status and wait updates carry the exact version their work belongs to
-- (@Nothing@ for package-wide work). The version is display data: the row
-- stays keyed, sorted, and counted by @key@.
data MultiHandle key = MultiHandle
  { mhStart :: key -> IO (),
    -- | Show further work of a package that already has its outcome, or that
    -- never had work. The row runs until 'mhSuccess' or 'mhFail', and the
    -- counts in the header stay as they are.
    mhReopen :: key -> IO (),
    -- | Waiting (not in-flight, not skip, not hard-fail). Reason names the provider.
    mhWaitAt :: key -> Maybe Text -> Text -> IO (),
    -- | Set current step/phase name without advancing the step counter.
    mhStatusAt :: key -> Maybe Text -> Text -> IO (),
    -- | Set or revise the per-package step total (keeps done, clamped to total).
    mhSteps :: key -> Int -> IO (),
    -- | Complete one step. The label identifies the completed work for observers.
    mhComplete :: key -> Text -> IO (),
    mhSuccess :: key -> IO (),
    -- | Soft-skip terminal: retain row with skip/warning chrome (not hard-fail).
    mhSkip :: key -> Text -> IO (),
    mhFail :: key -> Text -> IO (),
    -- | The run is stopping: running rows show @stopping@ (no spinner) and
    -- waiting rows show that they were not started.
    mhStopRows :: IO (),
    -- | A stopped row's overlay changes are being held.
    mhHolding :: key -> IO (),
    -- | Header line while the run stops ('Nothing' clears it).
    mhStopping :: Maybe Text -> IO (),
    -- | Header line naming the shutdown step the run waits on.
    mhWaitingOn :: Maybe Text -> IO (),
    -- | Recorder for spans opened by work under this handle.
    mhMetrics :: Metrics
  }

-- | Handle for sequential step bars.
data StepHandle = StepHandle
  { shStatus :: Text -> IO (),
    shFinish :: Outcome -> IO ()
  }

-- | Set the current step/phase name of work that belongs to no one version.
mhStatus :: MultiHandle key -> key -> Text -> IO ()
mhStatus mh key = mhStatusAt mh key Nothing

-- | Wait on behalf of work that belongs to no one version.
mhWait :: MultiHandle key -> key -> Text -> IO ()
mhWait mh key = mhWaitAt mh key Nothing

-- | A view for work on one version: updates without their own version
-- report this one.
atVersion :: Maybe Text -> MultiHandle key -> MultiHandle key
atVersion Nothing mh = mh
atVersion version mh =
  mh
    { mhStatusAt = \key v -> mhStatusAt mh key (v <|> version),
      mhWaitAt = \key v -> mhWaitAt mh key (v <|> version)
    }

noopMultiHandle :: MultiHandle key
noopMultiHandle =
  MultiHandle
    { mhStart = \_ -> pure (),
      mhReopen = \_ -> pure (),
      mhWaitAt = \_ _ _ -> pure (),
      mhStatusAt = \_ _ _ -> pure (),
      mhSteps = \_ _ -> pure (),
      mhComplete = \_ _ -> pure (),
      mhSuccess = \_ -> pure (),
      mhSkip = \_ _ -> pure (),
      mhFail = \_ _ -> pure (),
      mhStopRows = pure (),
      mhHolding = \_ -> pure (),
      mhStopping = \_ -> pure (),
      mhWaitingOn = \_ -> pure (),
      mhMetrics = noopMetrics
    }

noopStepHandle :: StepHandle
noopStepHandle = StepHandle {shStatus = \_ -> pure (), shFinish = \_ -> pure ()}

-- | Run a sequential step whose recoverable errors are returned as values.
runProgressStep :: StepHandle -> Text -> IO (Either e a) -> IO (Either e a)
runProgressStep handle desc action = do
  shStatus handle desc
  result <- action
  shFinish handle (either (const OutcomeFail) (const OutcomeOk) result)
  pure result

-- | True when stderr is a TTY and @--no-progress@ is not set.
progressEnabled :: Bool -> IO Bool
progressEnabled noProgress
  | noProgress = pure False
  | otherwise = hIsTerminalDevice stderr

mkProgressConfig ::
  Bool ->
  ColorMode ->
  LogHold ->
  LogAction IO Message ->
  IO ProgressConfig
mkProgressConfig enabled color hold logger = do
  panelCtrl <- newIORef Nothing
  promptSpan <- newIORef Nothing
  detached <- newIORef False
  pure
    ProgressConfig
      { pcEnabled = enabled,
        pcColor = color,
        pcLogHold = hold,
        pcLogger = logger,
        pcHeldLogger = logger,
        pcHandle = stderr,
        pcPanelCtrl = panelCtrl,
        pcMetrics = noopMetrics,
        pcPromptSpan = promptSpan,
        pcDetached = detached
      }

-- | Clear and pause the active activity panel (if any).
--
-- Opens an interactive @prompt@ span that 'resumeActivePanel' closes.
pauseActivePanel :: ProgressConfig -> IO ()
pauseActivePanel cfg = do
  let m = pcMetrics cfg
  when (mEnabled m) $ do
    open <- readIORef (pcPromptSpan cfg)
    case open of
      Just _ -> pure ()
      Nothing -> do
        sid <- mSpanStart m "prompt" ["interactive" .= True]
        writeIORef (pcPromptSpan cfg) (Just sid)
  mCtrl <- readIORef (pcPanelCtrl cfg)
  for_ mCtrl panelPause

-- | Resume the active activity panel (if any) after 'pauseActivePanel'.
resumeActivePanel :: ProgressConfig -> IO ()
resumeActivePanel cfg = do
  mCtrl <- readIORef (pcPanelCtrl cfg)
  for_ mCtrl panelResume
  open <- atomicModifyIORef' (pcPromptSpan cfg) (Nothing,)
  for_ open $ \sid -> mSpanEnd (pcMetrics cfg) sid OutcomeOk []

-- | Stop activity panels for good after the terminal hangs up. From now on
-- no panel writes a frame or a control sequence, not even the cursor-show at
-- teardown. Returns once a frame being written has finished. Messages held
-- while a panel was live are still flushed at teardown.
detachActivePanel :: ProgressConfig -> IO ()
detachActivePanel cfg = do
  writeIORef (pcDetached cfg) True
  mCtrl <- readIORef (pcPanelCtrl cfg)
  for_ mCtrl panelSettle

-- | Write a stop notice to standard error right away, even while a panel is
-- drawing: the notice bypasses the log hold and stays in the scrollback.
-- With a live panel it is written above the panel under the draw lock;
-- without one (or once the terminal is gone) it is written directly.
writeStopNotice :: ProgressConfig -> Text -> IO ()
writeStopNotice cfg line = do
  mCtrl <- readIORef (pcPanelCtrl cfg)
  gone <- readIORef (pcDetached cfg)
  case mCtrl of
    Just ctrl | not gone -> panelNotice ctrl (T.unpack line)
    _ -> hPutLineQuiet (pcHandle cfg) (T.unpack line)

------------------------------------------------------------------------
-- Injectable panel IO (test seam)
------------------------------------------------------------------------

-- | Side effects used by the progress panel host.
--
-- Production uses 'defaultPanelIO'. Tests inject draw/clear/delay failures
-- to prove teardown cannot hang on progress-internal MVars.
data TerminalSize = TerminalSize
  { terminalRows :: Int,
    terminalColumns :: Int
  }
  deriving (Eq, Show)

data PanelIO = PanelIO
  { pioTerminalSize :: IO (Maybe TerminalSize),
    pioDrawFrame :: Handle -> Int -> String -> IO Int,
    pioClearLines :: Handle -> Int -> IO (),
    pioDelay :: Int -> IO ()
  }

-- | Production panel IO: ANSI draw/clear on the handle and 'threadDelay'.
defaultPanelIO :: PanelIO
defaultPanelIO =
  PanelIO
    { pioTerminalSize = stderrSize,
      pioDrawFrame = drawFrame,
      pioClearLines = clearLines,
      pioDelay = threadDelay
    }

foreign import ccall unsafe "wcwidth"
  c_wcwidth :: CInt -> CInt

stderrSize :: IO (Maybe TerminalSize)
stderrSize = fmap (uncurry TerminalSize) <$> windowSize stdError

-- | Panel IO that writes nothing once @detached@ is set. A write that fails
-- because the terminal is gone (EIO after a hangup, or EPIPE) sets it. Other
-- failures propagate as before, so teardown still tries to show the cursor.
detachable :: IORef Bool -> PanelIO -> PanelIO
detachable detached pio =
  pio
    { pioDrawFrame = \h previous frame -> guarded 0 (pioDrawFrame pio h previous frame),
      pioClearLines = \h n -> guarded () (pioClearLines pio h n)
    }
  where
    guarded :: a -> IO a -> IO a
    guarded skipped write = do
      gone <- readIORef detached
      if gone
        then pure skipped
        else do
          written <- try @IOException write
          case written of
            Right v -> pure v
            Left e
              | terminalGone e -> writeIORef detached True >> pure skipped
              | otherwise -> ioError e
    terminalGone e = ioe_type e `elem` [HardwareFault, ResourceVanished]

-- | Grace period for cooperative panel stop before cancel (300ms).
panelStopGraceMicros :: Int
panelStopGraceMicros = 300_000

-- | Exception-safe draw mutex: always release on throw.
withDrawLock :: MVar () -> IO a -> IO a
withDrawLock lock action = withMVar lock (const action)

-- | Cooperative stop, grace wait, then cancel + reap. Swallows panel failures.
reapPanel :: Async () -> MVar () -> IO ()
reapPanel panel stopVar = do
  void (tryPutMVar stopVar ())
  raced <- race (waitCatch panel) (threadDelay panelStopGraceMicros)
  case raced of
    Left _ -> pure ()
    Right () -> do
      cancel panel
      void (waitCatch panel)

------------------------------------------------------------------------
-- Multi-progress
------------------------------------------------------------------------

-- | In-flight package row state (inner step counters; top bar is package-level).
data ActiveJob = ActiveJob
  { -- | 0 = unset / single-step (omit row bar and fraction).
    ajStepTotal :: Int,
    ajStepDone :: Int,
    ajName :: Text
  }
  deriving (Eq, Show)

data JobRow
  = JobActive ActiveJob
  | -- | Withheld on an overlay wait-edge provider (reason names the provider).
    JobWaiting Text
  | JobSuspended ActiveJob Text
  | JobSkipped Text
  | JobFailed Text
  | -- | Work that has stopped: @stopping@, then @holding@. No spinner.
    JobStopping Text
  deriving (Eq, Show)

data MultiState key = MultiState
  { msLabel :: Text,
    msTotal :: Int,
    msSucceeded :: Int,
    msJobs :: Map key JobRow,
    -- | Exact version of each row's current work, shown after its key.
    msVersions :: Map key Text,
    -- | Rows opened again after their package's outcome, each with the row
    -- it replaced, if there was one. The header counts the replaced row.
    msReopened :: Map key (Maybe JobRow),
    -- | Header line while the run stops.
    msStopping :: Maybe Text,
    -- | Header line naming the shutdown step the run waits on.
    msWaitingOn :: Maybe Text
  }
  deriving (Eq, Show)

withMultiProgress ::
  ProgressConfig ->
  Text ->
  Int ->
  (MultiHandle PackageKey -> IO a) ->
  IO a
withMultiProgress = withMultiProgressIO defaultPanelIO

-- | Multi-progress host with injectable panel IO (for tests).
withMultiProgressIO ::
  PanelIO ->
  ProgressConfig ->
  Text ->
  Int ->
  (MultiHandle PackageKey -> IO a) ->
  IO a
withMultiProgressIO pio cfg label total action0 =
  withMultiProgressRaw pio cfg Nothing packageKeyText label total (pure ()) $ \mh ->
    instrumentMultiHandle (pcMetrics cfg) label mh action0

-- | Standalone smoke identifies rows by atom/lane and the item's plan index.
withSmokeProgress ::
  ProgressConfig ->
  Int ->
  (Text -> IO ()) ->
  (MultiHandle (Text, Int) -> (Text -> IO ()) -> IO a) ->
  IO a
withSmokeProgress cfg total emit action
  | not (pcEnabled cfg) || total <= 0 = action noopMultiHandle emit
  | otherwise = do
      pending <- newIORef []
      let enqueue line = atomicModifyIORef' pending (\ls -> (line : ls, ()))
          flush = readIORef pending >>= mapM_ emit . reverse
      withMultiProgressRaw defaultPanelIO cfg Nothing fst "Smoke items" total flush $ \mh ->
        action mh enqueue

withApplyProgress :: ReadyPool PackageKey -> ProgressConfig -> Int -> (MultiHandle PackageKey -> IO a) -> IO a
withApplyProgress = withApplyProgressIO defaultPanelIO

withApplyProgressIO :: PanelIO -> ReadyPool PackageKey -> ProgressConfig -> Int -> (MultiHandle PackageKey -> IO a) -> IO a
withApplyProgressIO pio pool cfg total action =
  withMultiProgressRaw pio cfg (Just pool) packageKeyText label total (pure ()) $ \mh ->
    instrumentMultiHandle (pcMetrics cfg) label mh action
  where
    label = "Updating packages"

withMultiProgressRaw ::
  (Ord key) =>
  PanelIO ->
  ProgressConfig ->
  Maybe (ReadyPool key) ->
  (key -> Text) ->
  Text ->
  Int ->
  IO () ->
  (MultiHandle key -> IO a) ->
  IO a
withMultiProgressRaw pio0 cfg pool displayKey label total afterClear action
  | not (pcEnabled cfg) || (total <= 0 && isNothing pool) = action noopMultiHandle
  | otherwise = do
      let pio = detachable (pcDetached cfg) pio0
      beginLogHold (pcLogHold cfg)
      stateRef <-
        newTVarIO
          MultiState
            { msLabel = label,
              msTotal = total,
              msSucceeded = 0,
              msJobs = Map.empty,
              msVersions = Map.empty,
              msReopened = Map.empty,
              msStopping = Nothing,
              msWaitingOn = Nothing
            }
      stopVar <- newEmptyMVar
      drawLock <- newMVar ()
      pausedRef <- newIORef False
      footprintRef <- newIORef emptyFootprint
      let h = pcHandle cfg
          color = pcColor cfg
          handle = multiHandleWith (\f -> atomically (modifyTVar' stateRef (fst . f)))
          snapshot = (,) <$> readTVar stateRef <*> traverse readySnapshot pool
          ctrl =
            PanelController
              { panelPause = pausePanel pio drawLock pausedRef footprintRef h,
                panelResume = resumePanel drawLock pausedRef,
                panelSettle = withDrawLock drawLock (pure ()),
                panelNotice = noticePanel pio drawLock footprintRef h
              }
      writeIORef (pcPanelCtrl cfg) (Just ctrl)
      withAsync
        (multiPanelLoop pio h color displayKey snapshot stopVar drawLock pausedRef footprintRef)
        $ \panel ->
          action handle `finally` do
            reapPanel panel stopVar
            restoreCursor pio drawLock h
            writeIORef (pcPanelCtrl cfg) Nothing
            afterClear `finally` flushLogHold (pcLogHold cfg) (pcHeldLogger cfg)

multiHandle :: (Ord key) => IORef (MultiState key) -> MultiHandle key
multiHandle stateRef = multiHandleWith (atomicModifyIORef' stateRef)

multiHandleWith :: (Ord key) => ((MultiState key -> (MultiState key, ())) -> IO ()) -> MultiHandle key
multiHandleWith update =
  MultiHandle
    { mhStart = \key ->
        update $ \s ->
          let (job, versions) = case Map.lookup key (msJobs s) of
                Just (JobSuspended saved _) -> (saved, msVersions s)
                _ -> (ActiveJob 0 0 "", Map.delete key (msVersions s))
           in (s {msJobs = Map.insert key (JobActive job) (msJobs s), msVersions = versions}, ()),
      mhReopen = \key ->
        update $ \s ->
          ( s
              { msJobs = Map.insert key (JobActive (ActiveJob 0 0 "")) (msJobs s),
                msVersions = Map.delete key (msVersions s),
                msReopened = Map.insertWith (\_ replaced -> replaced) key (Map.lookup key (msJobs s)) (msReopened s)
              },
            ()
          ),
      mhWaitAt = \key version reason ->
        update $ \s ->
          let (job, current) = case Map.lookup key (msJobs s) of
                Just (JobActive saved) -> (JobSuspended saved reason, version <|> Map.lookup key (msVersions s))
                Just (JobSuspended saved _) -> (JobSuspended saved reason, version <|> Map.lookup key (msVersions s))
                _ -> (JobWaiting reason, version)
           in (s {msJobs = Map.insert key job (msJobs s), msVersions = Map.alter (const current) key (msVersions s)}, ()),
      mhStatusAt = \key version phase ->
        update $ \s ->
          let jobs = msJobs s
              current = Map.lookup key jobs
              live = case current of
                Just (JobActive _) -> True
                Just (JobWaiting _) -> True
                Just (JobSuspended _ _) -> True
                _ -> False
           in ( s
                  { msJobs =
                      Map.adjust
                        ( \case
                            JobActive aj -> JobActive aj {ajName = phase}
                            JobSuspended saved _ -> JobActive saved {ajName = phase}
                            JobWaiting _ -> JobWaiting phase
                            other -> other
                        )
                        key
                        jobs,
                    msVersions =
                      if live
                        then Map.alter (const version) key (msVersions s)
                        else msVersions s
                  },
                ()
              ),
      mhSteps = \key total ->
        update $ \s ->
          ( s
              { msJobs =
                  Map.adjust
                    ( \case
                        JobActive aj ->
                          JobActive
                            aj
                              { ajStepTotal = total,
                                ajStepDone = min (ajStepDone aj) total
                              }
                        other -> other
                    )
                    key
                    (msJobs s)
              },
            ()
          ),
      mhComplete = \key _ ->
        update $ \s ->
          ( s
              { msJobs =
                  Map.adjust
                    ( \case
                        JobActive aj ->
                          let total = ajStepTotal aj
                              done' =
                                if total > 0
                                  then min total (ajStepDone aj + 1)
                                  else ajStepDone aj + 1
                           in JobActive
                                aj
                                  { ajStepDone = done'
                                  }
                        other -> other
                    )
                    key
                    (msJobs s)
              },
            ()
          ),
      mhSuccess = \key ->
        update $ \s ->
          let (row, succ') = case Map.lookup key (msReopened s) of
                Just replaced -> (replaced, msSucceeded s)
                Nothing -> (Nothing, msSucceeded s + 1)
           in ( s
                  { msJobs = Map.alter (const row) key (msJobs s),
                    msSucceeded = succ',
                    msVersions = Map.delete key (msVersions s),
                    msReopened = Map.delete key (msReopened s)
                  },
                ()
              ),
      mhSkip = \key reason ->
        update $ \s ->
          ( s
              { msJobs = Map.insert key (JobSkipped reason) (msJobs s),
                msVersions = Map.delete key (msVersions s)
              },
            ()
          ),
      mhFail = \key reason ->
        update $ \s ->
          ( s
              { msJobs = Map.insert key (JobFailed reason) (msJobs s),
                msVersions = Map.delete key (msVersions s)
              },
            ()
          ),
      mhStopRows =
        update $ \s ->
          ( s
              { msJobs =
                  Map.map
                    ( \case
                        JobActive _ -> JobStopping "stopping"
                        JobSuspended _ _ -> JobStopping "stopping"
                        JobWaiting _ -> JobSkipped "not started"
                        other -> other
                    )
                    (msJobs s)
              },
            ()
          ),
      mhHolding = \key ->
        update $ \s ->
          (s {msJobs = Map.insert key (JobStopping "holding") (msJobs s)}, ()),
      mhStopping = \note ->
        update $ \s -> (s {msStopping = note}, ()),
      mhWaitingOn = \note ->
        update $ \s -> (s {msWaitingOn = note}, ()),
      mhMetrics = noopMetrics
    }

multiPanelLoop ::
  (Ord key) =>
  PanelIO ->
  Handle ->
  ColorMode ->
  (key -> Text) ->
  STM (MultiState key, Maybe (ReadySnapshot key)) ->
  MVar () ->
  MVar () ->
  IORef Bool ->
  IORef Footprint ->
  IO ()
multiPanelLoop pio h color displayKey snapshot stopVar drawLock pausedRef footprintRef = do
  timers <- newIORef Map.empty
  let cleanup =
        withDrawLock drawLock $ do
          clearPanel pio h footprintRef
      tickLoop tick = do
        stopped <- tryTakeMVar stopVar
        withDrawLock drawLock $ do
          paused <- readIORef pausedRef
          unless paused $ do
            (s, grants) <- atomically snapshot
            dimensions <- pioTerminalSize pio
            now <- getMonotonicTimeNSec
            previous <- readIORef timers
            let (current, frame) = renderTimedMulti now previous color dimensions tick displayKey grants s
            writeIORef timers $! current
            drawPanel pio h footprintRef dimensions frame
        stoppedAfterDraw <- tryTakeMVar stopVar
        case stopped <|> stoppedAfterDraw of
          Just () -> pure ()
          Nothing -> do
            pioDelay pio 80_000
            tickLoop (tick + 1)
  tickLoop 0 `finally` cleanup

-- | Render one snapshot. Each job group occupies whole physical rows.
renderMulti :: (Ord key) => ColorMode -> Maybe TerminalSize -> Int -> (key -> Text) -> MultiState key -> String
renderMulti color dimensions tick displayKey = renderReadyMulti color dimensions tick displayKey Nothing

renderReadyMulti :: (Ord key) => ColorMode -> Maybe TerminalSize -> Int -> (key -> Text) -> Maybe (ReadySnapshot key) -> MultiState key -> String
renderReadyMulti color dimensions tick displayKey grants state =
  snd (renderTimedMulti 0 Map.empty color dimensions tick displayKey grants state)

-- Key by logical row and compare only state and action. Spinner ticks,
-- counter changes, wrapping, folding and Docker detail never reset a clock.
type Timers = Map String (JobState, String, Word64)

renderTimedMulti :: (Ord key) => Word64 -> Timers -> ColorMode -> Maybe TerminalSize -> Int -> (key -> Text) -> Maybe (ReadySnapshot key) -> MultiState key -> (Timers, String)
renderTimedMulti now previous color dimensions tick displayKey grants MultiState {..} =
  (current, unlines $ map renderLine $ fitRows height width phaseCount header jobs)
  where
    (height, width) = frameBounds dimensions
    (visibleJobs, shared) = case grants of
      Nothing -> (msJobs, [])
      Just snapshot ->
        let states = packageGrants snapshot
            queued = Map.mapMaybe (\g -> if g == AwaitExecution then Just awaiting else Nothing) states
            project key row = case row of
              JobStopping _ -> row
              JobFailed _ -> row
              JobSkipped _ -> row
              _ -> case Map.lookup key states of
                Just AwaitPack -> JobWaiting "waiting to compress tarball"
                Just AwaitCrates -> JobWaiting "waiting to pack crates"
                Just AwaitExecution -> awaiting
                Just AwaitPrune -> JobWaiting "waiting for an execution slot for prune"
                Just (Released RepositoryLock) -> JobWaiting "waiting for repository lock"
                Just (Released PruneGate) -> case row of
                  JobActive aj -> JobWaiting ("waiting for prune gate: " <> ajName aj)
                  _ -> JobWaiting "waiting for prune gate"
                Just (Released GatePrerequisite) -> case row of
                  JobActive aj -> JobWaiting ("gate: " <> ajName aj)
                  other -> other
                Just (Released _) -> case row of
                  JobActive aj -> JobWaiting (ajName aj)
                  other -> other
                Just Executing -> executing row
                Just Packing -> executing row
                Nothing -> case row of
                  JobActive _ -> awaiting
                  _ -> row
         in (Map.mapWithKey project msJobs `Map.union` queued, sortOn sharedOrder (sharedGrants snapshot))
    awaiting = JobWaiting "waiting for an execution slot"
    executing (JobSuspended saved _) = JobActive saved
    executing (JobWaiting _) = JobActive (ActiveJob 0 0 "starting")
    executing other = other
    sharedOrder (owner, _) = case owner of
      MaterializeImage -> (False, Nothing)
      ImageStage {} -> (False, Nothing)
      SmokePrerequisite _ -> (True, Nothing)
      PreparingConsumers provider -> (True, Just provider)
    smokeAction = \case
      SweepContainers -> "removing stale containers"
      SweepSnapshots -> "removing stale snapshots"
      PrepareImage ty -> "preparing " <> smokeTypeLabel ty <> " smoke image"
      CreateSnapshot -> "creating Gentoo tree snapshot"
      SandboxProbe ty -> "probing " <> smokeTypeLabel ty <> " sandbox"
      MaintainCache -> "maintaining compile cache"
    sharedRow (owner, grant) =
      let (name, action, doneSteps, totalSteps, detail) = case owner of
            PreparingConsumers provider -> ("consumers of " <> displayKey provider, "preparing", 0, 0, Nothing)
            MaterializeImage -> ("materialize image", "ensuring materialize image", 0, 0, Nothing)
            ImageStage bootstrap d t label info -> (if bootstrap then "node-gyp bootstrap image" else "materialize image", label, d, t, info)
            SmokePrerequisite stage -> ("smoke prerequisites", smokeAction stage, 0, 0, Nothing)
          active = JobActive (ActiveJob totalSteps doneSteps action)
          job = case grant of
            _ | Just _ <- msStopping -> JobStopping "stopping"
            Executing -> active
            Packing -> active
            Released CompileCacheLock -> JobWaiting (action <> ": waiting for compile-cache lock")
            AwaitExecution | SmokePrerequisite _ <- owner -> JobWaiting (action <> ": waiting for an execution slot")
            _ -> awaiting
       in (jobState job, (rowText tick name job) {rtDetail = if isNothing msStopping then detail else Nothing})
    ordered = sortOn (\(key, job) -> (jobState job, displayKey key)) (Map.toList visibleJobs)
    -- What each package came to, whatever a reopened row shows now.
    settled = Map.elems (Map.mapMaybe id msReopened) <> Map.elems (msJobs `Map.withoutKeys` Map.keysSet msReopened)
    skipped = length [() | JobSkipped _ <- settled]
    failed = length [() | JobFailed _ <- settled]
    done = msSucceeded + skipped + failed
    phaseCount = if msTotal == 0 then "image" else fraction done msTotal
    title = cleanText (T.unpack msLabel) <> " " <> phaseCount
    outcomes =
      unwords [show msSucceeded <> " succeeded", show skipped <> " skipped", show failed <> " failed"]
    usage = case grants of
      Nothing -> ""
      Just snapshot -> " | " <> fraction (jobsUsed snapshot) (jobsCapacity snapshot) <> " jobs | " <> fraction (packsUsed snapshot) 1 <> " pack"
    hasOutcomes = skipped + failed > 0
    phase
      | msTotal == 0 = [unnumbered <> usage | cells (unnumbered <> usage) <= width && height > 1]
      | not hasOutcomes && cells title + cells usage + 5 <= width = progressLines width 0 title usage done msTotal
      | otherwise = barLines width 0 title done msTotal
    unnumbered = if Map.null msReopened then "Image preparation" else "Removing unneeded versions"
    summary = if cells outcomes + cells usage <= width then outcomes <> usage else outcomes
    header =
      [(ColorBrightCyan, phase)]
        <> [(ColorBrightYellow, wrap width 0 (cleanText (T.unpack note))) | Just note <- [msStopping]]
        <> [(ColorBrightYellow, wrap width 0 (cleanText (T.unpack note))) | Just note <- [msWaitingOn]]
        <> [(ColorBrightCyan, wrap width 0 summary) | hasOutcomes]
    rowKey key = displayKey key <> maybe "" ("-" <>) (Map.lookup key msVersions)
    baseRows = sortOn fst (map sharedRow shared <> [(jobState job, rowText tick (rowKey key) job) | (key, job) <- ordered])
    rows = [(st, r {rtAction = rtAction r <> maybe "" (((": " <>) . cleanText) . T.unpack) (rtDetail r)}) | (st, r) <- baseRows]
    started st row = case Map.lookup (rtKey row) previous of
      Just (old, action, at) | old == st && action == rtAction row -> at
      _ -> now
    current = case grants of
      Nothing -> Map.empty
      Just _ -> Map.fromList [(rtKey r, entry st r) | (st, r) <- baseRows, st == Running || st == Waiting]
    entry st r = let at = started st r in at `seq` (st, rtAction r, at)
    -- Lay out each group at full width before appending timers or folding rows.
    jobs = concatMap renderGroup (groupBy ((==) `on` fst) rows)
    renderGroup group =
      let layout = groupLayout width (map snd group)
          timed =
            [ (st, base, rowTimer st row ls)
            | (st, row) <- group,
              let base@(_, ls) = renderRow layout width row
            ]
          eligible = [timer | (_, _, Just timer) <- timed]
          timerColumn = foldl' max 0 (map fst eligible) + length columnGap
          timerWidth = foldl' max 0 [length duration | (_, duration) <- eligible]
       in if timerColumn + timerWidth <= width
            then [(st, appendTimer timerColumn base timer) | (st, base, timer) <- timed]
            else [(st, base) | (st, base, _) <- timed]
    rowTimer st row [line]
      | Just (state, _, at) <- Map.lookup (rtKey row) current,
        state == st,
        let seconds = (now - min now at) `div` 1000000000,
        seconds >= 30 =
          Just (cells line, printf "%02d:%02d:%02d" (seconds `div` 3600) ((seconds `div` 60) `mod` 60) (seconds `mod` 60))
    rowTimer _ _ _ = Nothing
    appendTimer column (shade, [line]) (Just (prefixWidth, duration)) =
      (shade, [line <> replicate (column - prefixWidth) ' ' <> duration])
    appendTimer _ base _ = base
    renderLine (shade, line) = renderElement (maybeColor color shade (text line))

data JobState = Running | Waiting | FailedState | SkippedState
  deriving (Eq, Ord)

jobState :: JobRow -> JobState
jobState = \case
  JobActive _ -> Running
  JobStopping _ -> Running
  JobWaiting _ -> Waiting
  JobSuspended _ _ -> Waiting
  JobFailed _ -> FailedState
  JobSkipped _ -> SkippedState

-- | One panel row split into the columns that can be aligned.
data RowText = RowText
  { rtShade :: Color,
    rtMarker :: String,
    rtKey :: String,
    rtAction :: String,
    -- | Step counters when the row shows a bar.
    rtBar :: Maybe (Int, Int),
    rtDetail :: Maybe Text
  }

-- | Column layout for one state group.
data Layout
  = Unaligned
  | -- | Key cells, bar-row action cells, shared bar width.
    Aligned Int Int Int

rowText :: Int -> Text -> JobRow -> RowText
rowText tick key job =
  case job of
    JobActive ActiveJob {..} ->
      mk
        ColorBrightWhite
        (renderElement (spinner "RUNNING" tick SpinnerDots))
        (T.unpack ajName)
        (if ajStepTotal > 1 then Just (ajStepDone, ajStepTotal) else Nothing)
    JobSuspended _ reason -> mk ColorBrightCyan "WAITING" (T.unpack reason) Nothing
    JobWaiting reason -> mk ColorBrightCyan "WAITING" (T.unpack reason) Nothing
    JobFailed reason -> mk ColorBrightRed "FAILED" (T.unpack reason) Nothing
    JobSkipped reason -> mk ColorBrightYellow "SKIPPED" (T.unpack reason) Nothing
    JobStopping what -> mk ColorBrightYellow (map toUpper (T.unpack what)) (T.unpack what) Nothing
  where
    mk shade marker action steps = RowText shade (cleanText marker) (cleanText (T.unpack key)) (cleanText action) steps Nothing

unalignedLabel :: RowText -> String
unalignedLabel RowText {..} = cleanText (unwords [rtMarker, rtKey, rtAction])

-- | Pad with spaces to a width in terminal cells.
padCells :: Int -> String -> String
padCells n s = s <> replicate (n - cells s) ' '

-- | Space between aligned text columns.
columnGap :: String
columnGap = "  "

-- | Padded label of a row; only bar rows pad the action column.
alignedLabel :: Int -> Int -> RowText -> String
alignedLabel keyWidth actionWidth RowText {..} =
  case rtBar of
    Just _ -> intercalate columnGap [rtMarker, padCells keyWidth rtKey, padCells actionWidth rtAction]
    Nothing
      | null rtAction -> intercalate columnGap [rtMarker, rtKey]
      | otherwise -> intercalate columnGap [rtMarker, padCells keyWidth rtKey, rtAction]

-- | Aligned columns when no row that fits one line unaligned would newly wrap;
-- otherwise the unaligned layout.
groupLayout :: Int -> [RowText] -> Layout
groupLayout width rows
  | all ok rows = aligned
  | otherwise = Unaligned
  where
    widest = foldl' max 0
    bars = [(r, d, t) | r@RowText {rtBar = Just (d, t)} <- rows]
    keyWidth = widest (map (cells . rtKey) rows)
    actionWidth = widest [cells (rtAction r) | (r, _, _) <- bars]
    markerWidth = widest (map (cells . rtMarker) rows)
    stepWidth = widest [cells (fraction d t) | (_, d, t) <- bars]
    barWidth = min 10 (width - (markerWidth + keyWidth + actionWidth + 2 * length columnGap) - (1 + stepWidth) - 3)
    aligned = Aligned keyWidth actionWidth barWidth
    ok r =
      not (fitsUnaligned r) || fitsAligned r
    fitsUnaligned r = case rtBar r of
      Just (d, t) -> width - cells (unalignedLabel r) - (1 + cells (fraction d t)) - 3 >= 2
      Nothing -> cells (unalignedLabel r) <= width
    fitsAligned r = case rtBar r of
      Just _ -> barWidth >= 2
      Nothing -> cells (alignedLabel keyWidth actionWidth r) <= width

renderRow :: Layout -> Int -> RowText -> (Color, [String])
renderRow layout width row@RowText {..} = (rtShade, rendered)
  where
    unaligned = case rtBar of
      Just (d, t) -> actionLines width (unalignedLabel row) (fraction d t) d t
      Nothing -> wrap width 2 (unalignedLabel row)
    rendered = case (layout, rtBar) of
      (Aligned keyWidth actionWidth barWidth, Just (d, t))
        | barWidth >= 2 ->
            [alignedLabel keyWidth actionWidth row <> " " <> bar barWidth d t <> " " <> fraction d t]
      (Aligned keyWidth actionWidth _, Nothing)
        | cells (alignedLabel keyWidth actionWidth row) <= width ->
            [alignedLabel keyWidth actionWidth row]
      _ -> unaligned

fraction :: Int -> Int -> String
fraction done total = show done <> "/" <> show total

frameBounds :: Maybe TerminalSize -> (Int, Int)
frameBounds Nothing = (maxBound, 100)
frameBounds (Just (TerminalSize height width)) = (max 1 height, max 1 width)

barLines :: Int -> Int -> String -> Int -> Int -> [String]
barLines width indent label = progressLines width indent label ""

actionLines :: Int -> String -> String -> Int -> Int -> [String]
actionLines width details step = progressLines width 2 details (" " <> step)

progressLines :: Int -> Int -> String -> String -> Int -> Int -> [String]
progressLines width indent label suffix done total
  | remaining >= 2 = [label <> " " <> bar (min 10 remaining) done total <> suffix]
  | width >= indent + 4 = wrap width indent (label <> " " <> bar 2 done total <> suffix)
  | otherwise = wrap width indent (label <> suffix)
  where
    remaining = width - cells label - cells suffix - 3

bar :: Int -> Int -> Int -> String
bar width done total =
  let filled = if total <= 0 then width else width * min done total `div` total
   in "[" <> replicate filled '#' <> replicate (width - filled) '-' <> "]"

cells :: String -> Int
cells = foldl' (\n c -> n + cellWidth c) 0

cellWidth :: Char -> Int
cellWidth c
  | generalCategory c `elem` [NonSpacingMark, EnclosingMark, Format] = 0
  | otherwise = max 1 (fromIntegral (c_wcwidth (fromIntegral (ord c))))

-- | Preserve long words such as atoms, breaking them only when necessary.
wrap :: Int -> Int -> String -> [String]
wrap width indent = start "" . cleanText
  where
    prefix = replicate (min indent (max 0 (width - 2))) ' '
    start leader input =
      let (part, rest) = takeCells (width - length leader) input
       in case rest of
            [] -> [leader <> part]
            _ ->
              case span (/= ' ') rest of
                ("", _) -> (leader <> part) : start prefix (dropWhile (== ' ') rest)
                _ ->
                  case break (== ' ') (reverse part) of
                    (_, []) -> (leader <> part) : start prefix rest
                    (word, _ : before) ->
                      (leader <> reverse before) : start prefix (reverse word <> rest)

cleanText :: String -> String
cleanText = unwords . words . map printable
  where
    printable c = if isControl c && c /= '\n' && c /= '\t' then '?' else c

takeCells :: Int -> String -> (String, String)
takeCells width = go width []
  where
    go _ acc [] = (reverse acc, [])
    go remaining acc (c : cs)
      | cellWidth c <= remaining = go (remaining - cellWidth c) (c : acc) cs
      | null acc = ("?", cs)
      | otherwise = (reverse acc, c : cs)

fitRows ::
  Int -> Int -> String -> [(Color, [String])] -> [(JobState, (Color, [String]))] -> [(Color, String)]
fitRows height width phaseCount header jobs
  | length renderedHeader + length allJobs <= height = renderedHeader <> allJobs
  | height == 1 =
      let compact = phaseCount <> " " <> compactHidden jobs
       in [(ColorBrightCyan, fst (takeCells width compact))]
  | otherwise = keptHeader <> keep room [] jobs
  where
    renderedHeader = concatMap paint header
    keptHeader = take (height - 1) renderedHeader
    room = height - length keptHeader
    allJobs = concatMap (paint . snd) jobs

    keep _ visible [] = concat (reverse visible)
    keep available visible rest@((_, job) : remaining)
      | length row + footerBudget <= available = keep (available - length row) (row : visible) remaining
      | otherwise = concat (reverse visible) <> footer available rest
      where
        row = paint job
        footerBudget = length (footer available remaining)

    footer _ [] = []
    footer available hidden =
      let full = wrap width 0 (hiddenSummary hidden)
          compact = wrap width 0 (compactHidden hidden)
       in paint (ColorBrightCyan, if length full <= available then full else take available compact)

    paint (shade, ls) = [(shade, line) | line <- ls]

hiddenSummary :: [(JobState, a)] -> String
hiddenSummary jobs =
  "Hidden: " <> unwords [show n <> " " <> name | (name, n) <- hiddenCounts jobs]

compactHidden :: [(JobState, a)] -> String
compactHidden jobs =
  unwords [take 1 name <> "=" <> show n | (name, n) <- hiddenCounts jobs]

hiddenCounts :: [(JobState, a)] -> [(String, Int)]
hiddenCounts jobs =
  [(name, n) | (state, name) <- states, let n = count state, n > 0]
  where
    count state = length [() | (s, _) <- jobs, s == state]
    states = [(Running, "running"), (Waiting, "waiting"), (FailedState, "failed"), (SkippedState, "skipped")]

maybeColor :: ColorMode -> Color -> L -> L
maybeColor ColorOff _ el = el
maybeColor ColorOn c el = withColor c el

------------------------------------------------------------------------
-- Sequential step bar
------------------------------------------------------------------------

data StepState = StepState
  { ssTotal :: Int,
    ssDone :: Int,
    ssDesc :: Text
  }

withStepProgress ::
  ProgressConfig ->
  Int ->
  (StepHandle -> IO a) ->
  IO a
withStepProgress = withStepProgressIO defaultPanelIO

-- | Step-progress host with injectable panel IO (for tests).
withStepProgressIO ::
  PanelIO ->
  ProgressConfig ->
  Int ->
  (StepHandle -> IO a) ->
  IO a
withStepProgressIO pio cfg total action0 =
  withStepProgressRaw pio cfg total $ \sh ->
    withSpan (pcMetrics cfg) "steps" [] $ instrumentStepTransitions (pcMetrics cfg) sh action0

withStepProgressRaw ::
  PanelIO ->
  ProgressConfig ->
  Int ->
  (StepHandle -> IO a) ->
  IO a
withStepProgressRaw pio0 cfg total action
  | not (pcEnabled cfg) || total <= 0 = action noopStepHandle
  | otherwise = do
      let pio = detachable (pcDetached cfg) pio0
      beginLogHold (pcLogHold cfg)
      stateRef <-
        newIORef
          StepState
            { ssTotal = total,
              ssDone = 0,
              ssDesc = ""
            }
      stopVar <- newEmptyMVar
      drawLock <- newMVar ()
      pausedRef <- newIORef False
      footprintRef <- newIORef emptyFootprint
      let h = pcHandle cfg
          color = pcColor cfg
          handle =
            StepHandle
              { shStatus = \desc ->
                  atomicModifyIORef' stateRef $ \s -> (s {ssDesc = desc}, ()),
                shFinish = \case
                  OutcomeOk ->
                    atomicModifyIORef' stateRef $ \s ->
                      (s {ssDone = min (ssTotal s) (ssDone s + 1)}, ())
                  _ -> pure ()
              }
          ctrl =
            PanelController
              { panelPause = pausePanel pio drawLock pausedRef footprintRef h,
                panelResume = resumePanel drawLock pausedRef,
                panelSettle = withDrawLock drawLock (pure ()),
                panelNotice = noticePanel pio drawLock footprintRef h
              }
      writeIORef (pcPanelCtrl cfg) (Just ctrl)
      withAsync
        (stepPanelLoop pio h color stateRef stopVar drawLock pausedRef footprintRef)
        $ \panel ->
          action handle `finally` do
            reapPanel panel stopVar
            restoreCursor pio drawLock h
            writeIORef (pcPanelCtrl cfg) Nothing
            flushLogHold (pcLogHold cfg) (pcHeldLogger cfg)

stepPanelLoop ::
  PanelIO ->
  Handle ->
  ColorMode ->
  IORef StepState ->
  MVar () ->
  MVar () ->
  IORef Bool ->
  IORef Footprint ->
  IO ()
stepPanelLoop pio h color stateRef stopVar drawLock pausedRef footprintRef = do
  let cleanup =
        withDrawLock drawLock $ do
          clearPanel pio h footprintRef
      tickLoop = do
        stopped <- tryTakeMVar stopVar
        withDrawLock drawLock $ do
          paused <- readIORef pausedRef
          unless paused $ do
            s <- readIORef stateRef
            dimensions <- pioTerminalSize pio
            let frame = renderStep color dimensions s
            drawPanel pio h footprintRef dimensions frame
        stoppedAfterDraw <- tryTakeMVar stopVar
        case stopped <|> stoppedAfterDraw of
          Just () -> pure ()
          Nothing -> do
            pioDelay pio 80_000
            tickLoop
  tickLoop `finally` cleanup

renderStep :: ColorMode -> Maybe TerminalSize -> StepState -> String
renderStep color dimensions StepState {..} =
  unlines $
    map (renderElement . maybeColor color ColorBrightCyan . text) $
      take height (barLines width 2 label ssDone ssTotal)
  where
    (height, width) = frameBounds dimensions
    label = cleanText (fraction ssDone ssTotal <> " " <> T.unpack ssDesc)

------------------------------------------------------------------------
-- Panel pause + stderr frame drawing
------------------------------------------------------------------------

-- Keep hard line boundaries, including the prefix temporarily above a
-- short viewport. Reflow may add physical lines, but assuming it did can
-- erase preceding output on clipping terminals. Repaint from scratch on
-- every tick, even at identical dimensions (including resize bursts).
newtype Footprint = Footprint [Int]

emptyFootprint :: Footprint
emptyFootprint = Footprint []

ownedBand :: Maybe TerminalSize -> Footprint -> ([Int], Int)
ownedBand dimensions (Footprint widths) = (take hidden widths, count - hidden)
  where
    count = length widths
    hidden = maybe 0 (max 0 . (count -) . terminalRows) dimensions

-- All styling introduced by the renderer is SGR. Diagnostics are sanitized
-- before color is applied, so their text cannot introduce escape sequences.
withoutColor :: String -> String
withoutColor ('\ESC' : '[' : rest) = withoutColor (drop 1 (dropWhile (/= 'm') rest))
withoutColor (c : rest) = c : withoutColor rest
withoutColor [] = []

drawPanel :: PanelIO -> Handle -> IORef Footprint -> Maybe TerminalSize -> String -> IO ()
drawPanel pio h footprintRef dimensions frame = do
  (hidden, previous) <- ownedBand dimensions <$> readIORef footprintRef
  -- A partial write has no reliable anchor. Never retry from the old one.
  writeIORef footprintRef emptyFootprint
  stored <- pioDrawFrame pio h previous frame
  after <- pioTerminalSize pio
  let widths = take stored (map (cells . withoutColor) (lines frame))
      -- A resize during output can leave the old prefix disconnected.
      prefix = if after == dimensions then hidden else []
  writeIORef footprintRef (Footprint (prefix <> widths))

clearPanel :: PanelIO -> Handle -> IORef Footprint -> IO ()
clearPanel pio h footprintRef = do
  dimensions <- pioTerminalSize pio
  (_, previous) <- ownedBand dimensions <$> readIORef footprintRef
  writeIORef footprintRef emptyFootprint
  pioClearLines pio h previous

-- | How long a notice waits for the draw lock before writing directly.
noticeLockWaitMicros :: Int
noticeLockWaitMicros = 200_000

-- | Take the draw lock (waiting at most 'noticeLockWaitMicros'), clear the
-- panel's band, write the line, and release the lock; the next frame draws
-- below the line. A wedged panel cannot block the notice: without the lock
-- the line is written directly.
noticePanel :: PanelIO -> MVar () -> IORef Footprint -> Handle -> String -> IO ()
noticePanel pio drawLock footprintRef h line = mask_ $ do
  locked <- acquire (noticeLockWaitMicros `div` step)
  if locked
    then
      (void (try @IOException (clearPanel pio h footprintRef)) >> hPutLineQuiet h line)
        `finally` putMVar drawLock ()
    else hPutLineQuiet h line
  where
    step = 10_000
    acquire :: Int -> IO Bool
    acquire n =
      tryTakeMVar drawLock >>= \case
        Just () -> pure True
        Nothing
          | n <= 0 -> pure False
          | otherwise -> threadDelay step >> acquire (n - 1)

pausePanel :: PanelIO -> MVar () -> IORef Bool -> IORef Footprint -> Handle -> IO ()
pausePanel pio drawLock pausedRef footprintRef h =
  withDrawLock drawLock $ do
    clearPanel pio h footprintRef
    writeIORef pausedRef True

resumePanel :: MVar () -> IORef Bool -> IO ()
resumePanel drawLock pausedRef =
  withDrawLock drawLock $
    writeIORef pausedRef False

-- | Pure plan for one multi-line panel redraw.
--
-- Invariant after emit: cursor sits on the last physical row of the current content band, and
-- 'dpStore' equals the logical content line count (tight dynamic height).
data DrawPlan = DrawPlan
  { -- | Cursor-up distance to the panel origin before rewriting.
    dpMoveUp :: Int,
    -- | Logical content lines for this frame.
    dpContentLines :: [String],
    -- | Blank clear-to-EOL lines needed when the previous band was taller.
    dpClearExtra :: Int,
    -- | Cursor-up after clear-extra so the cursor ends on the last content line.
    dpMoveBack :: Int,
    -- | Owned height to store for the next redraw or 'clearLines'.
    dpStore :: Int
  }
  deriving (Eq, Show)

-- | Plan a redraw from the previous owned height and the new frame string.
planDraw :: Int -> String -> DrawPlan
planDraw prevLineCount frame =
  let contentLines = lines frame
      n = length contentLines
      clearExtra = max 0 (prevLineCount - n)
   in DrawPlan
        { dpMoveUp = prevLineCount,
          dpContentLines = contentLines,
          dpClearExtra = clearExtra,
          dpMoveBack = clearExtra,
          dpStore = n
        }

-- | Synchronized-update begin (DEC private mode 2026). Terminals without
-- support ignore it.
syncBegin :: String
syncBegin = "\ESC[?2026h"

-- | Synchronized-update end.
syncEnd :: String
syncEnd = "\ESC[?2026l"

hideCursor :: String
hideCursor = "\ESC[?25l"

showCursor :: String
showCursor = "\ESC[?25h"

-- | Full bytes (as characters) for one redraw: a synchronized block that hides
-- the cursor, rewrites the band, and leaves the cursor on the last content row.
frameBytes :: DrawPlan -> String
frameBytes DrawPlan {..} =
  syncBegin
    <> hideCursor
    <> "\r"
    -- Clear surplus rows bottom up before anchoring at content end.
    <> concat (replicate dpClearExtra "\ESC[2K\ESC[1A")
    <> cursorUp (dpMoveUp - dpMoveBack - 1)
    <> intercalate "\r\n" (map ("\ESC[2K" <>) dpContentLines)
    <> syncEnd

-- | Full bytes for clearing an owned band of @n@ rows. The cursor is shown
-- last and unconditionally, even when @n@ is 0, because an earlier frame may
-- have hidden it.
clearBytes :: Int -> String
clearBytes n = band <> showCursor
  where
    back = "\r" <> cursorUp (n - 1)
    band
      | n > 0 = syncBegin <> back <> intercalate "\r\n" (replicate n "\ESC[2K") <> back <> syncEnd
      | otherwise = ""

-- | Emit one string as one write. Encoding to UTF-8 bytes and using 'BS.hPut'
-- avoids the per-character writes 'System.IO.hPutStr' makes on an unbuffered
-- handle such as stderr.
putOneWrite :: Handle -> String -> IO ()
putOneWrite h s = BS.hPut h (encodeUtf8 (T.pack s)) >> hFlush h

-- | Leave the cursor on the last physical line. This lets a one-row terminal
-- show the panel without scrolling it out of view.
drawFrame :: Handle -> Int -> String -> IO Int
drawFrame h previous frame = case planDraw previous frame of
  DrawPlan {dpContentLines = []} -> clearLines h previous >> pure 0
  plan -> do
    putOneWrite h (frameBytes plan)
    pure (dpStore plan)

cursorUp :: Int -> String
cursorUp n
  | n > 0 = "\ESC[" <> show n <> "A"
  | otherwise = ""

-- | Clear the owned band and show the cursor, in one write.
clearLines :: Handle -> Int -> IO ()
clearLines h = putOneWrite h . clearBytes

-- | Show the cursor under the draw lock after the panel worker is reaped.
-- Covers a worker cancelled before its own cleanup ran. Chrome is best-effort,
-- so a write failure is ignored.
restoreCursor :: PanelIO -> MVar () -> Handle -> IO ()
restoreCursor pio drawLock h =
  void . try @SomeException . withDrawLock drawLock $ pioClearLines pio h 0

------------------------------------------------------------------------
-- Metrics spans derived from progress (design D3)
------------------------------------------------------------------------

-- | Open package span and its current step span.
data PackageSpans = PackageSpans
  { psPackage :: SpanId,
    psStep :: Maybe SpanId
  }

-- | Wrap a multi handle so every visible package transition is a span.
--
-- @start@ opens a @package@ span; @status@ and @wait@ close the
-- previous @step@ span and open the next, and @complete@ closes the current
-- step. @success@, @skip@, and @fail@
-- close the open step and the package span with that outcome. A package that
-- fails or is skipped before it ever started gets a span of its own, so its
-- reason is recorded. Spans still open when @action@ ends are closed (@fail@ when it threw).
instrumentMultiHandle ::
  Metrics ->
  Text ->
  MultiHandle PackageKey ->
  (MultiHandle PackageKey -> IO a) ->
  IO a
instrumentMultiHandle m label inner action
  | not (mEnabled m) = action inner {mhMetrics = m}
  | otherwise = do
      spansRef <- newIORef (Map.empty :: Map PackageKey PackageSpans)
      -- Packages that have had a span.
      seenRef <- newIORef (Set.empty :: Set PackageKey)
      let pkgAttrs key = ["package" .= packageKeyText key]
          closeStep outcome ps =
            for_ (psStep ps) $ \sid -> mSpanEnd m sid outcome []
          finish key outcome attrs = do
            mPs <- atomicModifyIORef' spansRef $ \mp ->
              (Map.delete key mp, Map.lookup key mp)
            for_ mPs $ \ps -> do
              closeStep outcome ps
              mSpanEnd m (psPackage ps) outcome attrs
          open key = do
            sid <- mSpanStart m "package" (pkgAttrs key <> ["panel" .= label])
            atomicModifyIORef' spansRef $ \mp ->
              (Map.insert key (PackageSpans sid Nothing) mp, ())
          -- True the first time a package is seen.
          firstSeen key =
            atomicModifyIORef' seenRef $ \seen ->
              (Set.insert key seen, key `Set.notMember` seen)
          finishUnstarted key outcome attrs = do
            unstarted <- firstSeen key
            when unstarted (open key)
            finish key outcome attrs
          nextStep key name extra = do
            mPs <- Map.lookup key <$> readIORef spansRef
            for_ mPs $ \ps -> do
              closeStep OutcomeOk ps
              sid <- mSpanStart m "step" (pkgAttrs key <> ["step" .= name] <> extra)
              atomicModifyIORef' spansRef $ \mp ->
                (Map.adjust (\p -> p {psStep = Just sid}) key mp, ())
          closeAll outcome = do
            unfinished <- atomicModifyIORef' spansRef (Map.empty,)
            for_ unfinished $ \ps -> do
              closeStep outcome ps
              mSpanEnd m (psPackage ps) outcome []
          handle =
            inner
              { mhStart = \key -> do
                  mhStart inner key
                  finish key OutcomeOk []
                  void (firstSeen key)
                  open key,
                mhReopen = \key -> do
                  mhReopen inner key
                  finish key OutcomeOk []
                  void (firstSeen key)
                  open key,
                mhWaitAt = \key version reason -> do
                  mhWaitAt inner key version reason
                  nextStep key reason ["wait" .= True],
                mhStatusAt = \key version name -> do
                  mhStatusAt inner key version name
                  nextStep key name [],
                mhComplete = \key name -> do
                  mhComplete inner key name
                  mStep <- atomicModifyIORef' spansRef $ \mp ->
                    (Map.adjust (\p -> p {psStep = Nothing}) key mp, Map.lookup key mp)
                  for_ mStep (closeStep OutcomeOk),
                mhSuccess = \key -> do
                  mhSuccess inner key
                  finish key OutcomeOk [],
                mhSkip = \key reason -> do
                  mhSkip inner key reason
                  finishUnstarted key OutcomeSkip ["reason" .= reason],
                mhFail = \key reason -> do
                  mhFail inner key reason
                  finishUnstarted key OutcomeFail ["reason" .= reason],
                mhStopRows = do
                  mhStopRows inner
                  running <- Map.keys <$> readIORef spansRef
                  for_ running $ \key -> nextStep key "stopping" [],
                mhHolding = \key -> do
                  mhHolding inner key
                  nextStep key "holding" [],
                mhMetrics = m
              }
      r <- action handle `onException` closeAll OutcomeFail
      closeAll OutcomeOk
      pure r

-- | Record one @step@ span per description, within the calling phase.
instrumentStepTransitions :: Metrics -> StepHandle -> (StepHandle -> IO a) -> IO a
instrumentStepTransitions m inner action
  | not (mEnabled m) = action inner
  | otherwise = do
      current <- newIORef Nothing
      let closeCurrent outcome = do
            open <- atomicModifyIORef' current (Nothing,)
            for_ open $ \sid -> mSpanEnd m sid outcome []
          handle =
            StepHandle
              { shStatus = \desc -> do
                  shStatus inner desc
                  closeCurrent OutcomeOk
                  sid <- mSpanStart m "step" ["step" .= desc]
                  writeIORef current (Just sid),
                shFinish = \outcome -> do
                  shFinish inner outcome
                  closeCurrent outcome
              }
      r <- action handle `onException` closeCurrent OutcomeFail
      closeCurrent OutcomeOk
      pure r
