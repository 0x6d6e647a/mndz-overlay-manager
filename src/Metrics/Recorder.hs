{-# LANGUAGE OverloadedStrings #-}

-- | Recording 'Metrics' instance: spans, counters, header, and footer
-- (design D1, D2, D4, D11, D12, D13).
module Metrics.Recorder
  ( Recorder,
    recMetrics,
    recCgroups,
    openRecorder,
    closeRecorderPhase,

    -- * Header
    HeaderInputs (..),
    HostFacts (..),
    Invocation (..),
    runHeaderPairs,
    writeRunHeader,
    readHostFacts,

    -- * Footer
    RunEnd (..),
    classifyRunEnd,
    finishRecorder,

    -- * Redaction
    redactSecrets,
  )
where

import Build.Info (BuildInfo (..))
import Control.Concurrent (ThreadId, myThreadId)
import Control.Exception (AsyncException (..), ErrorCall (..), IOException, SomeException, bracket_, evaluate, finally, fromException, try)
import Control.Monad (join, unless, void)
import Data.Aeson (Value (..), object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.Types (Pair)
import Data.Foldable (for_)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word64)
import Foreign.C.Types (CInt (..))
import Foreign.Marshal.Array (allocaArray, peekArray)
import Foreign.Ptr (Ptr)
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Conc (getNumProcessors)
import GHC.Stats (RTSStats (..), getRTSStats, getRTSStatsEnabled)
import Metrics.Core (Metrics (..), Outcome (..), SpanId (..), outcomeText, trySync)
import Metrics.Failure (RunFailure (..), cleanRecordedText)
import Metrics.Writer (Writer, closeWriter, writeLine, writerDegraded)
import System.Exit (ExitCode (..))
import System.Posix.Unistd (SystemID (..), getSystemID)
import System.Timeout (timeout)
import Text.Read (readMaybe)

-- | Event file format version written in @run_start.schema@.
schemaVersion :: Int
schemaVersion = 3

data Recorder = Recorder
  { recMetrics :: Metrics,
    recWriter :: Writer,
    recStartNs :: Word64,
    recCounters :: IORef (Map Text Value),
    recPhase :: IORef (Maybe SpanId),
    recLastPhase :: IORef (Maybe Text),
    recWorkStarted :: IORef Bool,
    -- | Registered materialize container cgroup paths (sampler "ours" test).
    recCgroups :: IO [Text],
    -- | Set once @run_end@ is written: there is one footer per run.
    recEnded :: IORef Bool,
    -- | @run_end.shutdown@ of an interrupted run.
    recShutdown :: IORef (IO Text)
  }

-- | Build the recording 'Metrics' over an open writer.
--
-- @timeDir@ is the run's @time/@ directory for per-process GNU time files.
openRecorder :: Text -> Writer -> FilePath -> IO Recorder
openRecorder command writer timeDir = do
  start <- getMonotonicTimeNSec
  nextId <- newIORef (1 :: Int)
  stacks <- newIORef (Map.empty :: Map ThreadId [SpanId])
  -- Open spans: parent and @package@ attribute, for package lookup.
  openSpans <- newIORef (Map.empty :: Map SpanId (Maybe SpanId, Maybe Text))
  counters <- newIORef Map.empty
  phase <- newIORef Nothing
  lastPhase <- newIORef Nothing
  workStarted <- newIORef False
  secrets <- newIORef ([] :: [Text])
  cgroups <- newIORef ([] :: [Text])
  occupancy <- newIORef (0, 0 :: Int)
  sessions <- newIORef Map.empty
  ended <- newIORef False
  shutdownSrc <- newIORef (pure "complete")
  let tNs = do
        now <- getMonotonicTimeNSec
        pure (fromIntegral (now - start) :: Integer)
      emit kind kvs = do
        t <- tNs
        counts <-
          if command `elem` ["update", "rebuild"] && kind == "sample"
            then do
              (live, peak) <- readIORef occupancy
              pure ["package_containers_live" .= live, "package_containers_peak" .= peak]
            else pure []
        writeLine writer (("ev" .= kind) : ("t_ns" .= t) : kvs <> counts)
      redactor = redactSecrets <$> readIORef secrets
      emitEvent kind kvs = do
        redact <- redactor
        emit kind (cleanFields ("reason" : ["message" | kind == "log"]) redact kvs)
      spanStartWith push name attrs = do
        sid <- atomicModifyIORef' nextId (\n -> (n + 1, n))
        tid <- myThreadId
        parent <-
          atomicModifyIORef' stacks $ \m ->
            let st = Map.findWithDefault [] tid m
             in (if push then Map.insert tid (SpanId sid : st) m else m, listToMaybe st)
        let pkg = case lookup "package" attrs of
              Just (String p) -> Just p
              _ -> Nothing
        atomicModifyIORef' openSpans (\mp -> (Map.insert (SpanId sid) (parent, pkg) mp, ()))
        emit
          ("span_start" :: Text)
          [ "id" .= sid,
            "parent" .= fmap (\(SpanId p) -> p) parent,
            "name" .= name,
            "attrs" .= object attrs
          ]
        pure (SpanId sid)
      spanEnd sid@(SpanId n) outcome attrs = do
        tid <- myThreadId
        atomicModifyIORef' stacks $ \m -> (removeSpan tid sid m, ())
        atomicModifyIORef' openSpans (\mp -> (Map.delete sid mp, ()))
        redact <- redactor
        emit
          ("span_end" :: Text)
          [ "id" .= n,
            "outcome" .= outcomeText outcome,
            "attrs" .= object (cleanFields ["reason"] redact attrs)
          ]
      currentSpan = do
        tid <- myThreadId
        m <- readIORef stacks
        pure (listToMaybe (Map.findWithDefault [] tid m))
      currentPackage = do
        cur <- currentSpan
        mp <- readIORef openSpans
        let walk (0 :: Int) _ = Nothing
            walk n s = case s >>= (`Map.lookup` mp) of
              Nothing -> Nothing
              Just (_, Just p) -> Just p
              Just (parent, Nothing) -> walk (n - 1) parent
        pure (walk 64 cur)
      withParent :: Maybe SpanId -> IO a -> IO a
      withParent parent act = do
        tid <- myThreadId
        prev <-
          atomicModifyIORef' stacks $ \m ->
            (Map.alter (const (fmap pure parent)) tid m, Map.lookup tid m)
        act `finally` atomicModifyIORef' stacks (\m -> (Map.alter (const prev) tid m, ()))
      spanStart = spanStartWith True
      closePhase outcome = do
        open <- atomicModifyIORef' phase (Nothing,)
        for_ open $ \sid -> spanEnd sid outcome []
      enterPhase name = do
        closePhase OutcomeOk
        sid <- spanStart ("phase." <> name) []
        writeIORef phase (Just sid)
        writeIORef lastPhase (Just name)
      bump key n =
        atomicModifyIORef' counters $ \m ->
          (Map.alter (Just . addNumber n) key m, ())
      setCounter key v = atomicModifyIORef' counters (\m -> (Map.insert key v m, ()))
      addSecret s
        | T.null s = pure ()
        | otherwise = atomicModifyIORef' secrets (\xs -> (if s `elem` xs then xs else s : xs, ()))
      registerCgroup cg = atomicModifyIORef' cgroups (\xs -> (cg : xs, ()))
      metrics =
        Metrics
          { mEnabled = True,
            mSpanStart = spanStart,
            mSpanStartDetached = spanStartWith False,
            mSpanEnd = spanEnd,
            mCurrentSpan = currentSpan,
            mCurrentPackage = currentPackage,
            mEnterPhase = enterPhase,
            mWithParent = withParent,
            mBump = bump,
            mSetCounter = setCounter,
            mEvent = emitEvent,
            mTimeDir = Just timeDir,
            mAddSecret = addSecret,
            mRedactor = redactor,
            mPackageDelta = \delta -> atomicModifyIORef' occupancy $ \(live, peak) ->
              let n = live + delta in ((n, max n peak), ()),
            mWithPackContext = \name readBytes act -> do
              tid <- myThreadId
              let change f = atomicModifyIORef' sessions (\mp -> (f mp, ()))
              bracket_ (change (Map.insert tid (name, readBytes))) (change (Map.delete tid)) act,
            mPackContext = do
              tid <- myThreadId
              Map.lookup tid <$> readIORef sessions,
            mRegisterCgroup = registerCgroup,
            mWorkStarted = writeIORef workStarted True,
            mShutdownSource = writeIORef shutdownSrc,
            mAbandonRunEnd = abandonRunEnd recorder
          }
      recorder =
        Recorder
          { recMetrics = metrics,
            recWriter = writer,
            recStartNs = start,
            recCounters = counters,
            recPhase = phase,
            recLastPhase = lastPhase,
            recWorkStarted = workStarted,
            recCgroups = readIORef cgroups,
            recEnded = ended,
            recShutdown = shutdownSrc
          }
  pure recorder

-- | Close the open command phase with @outcome@.
closeRecorderPhase :: Recorder -> Outcome -> IO ()
closeRecorderPhase rec outcome = do
  open <- atomicModifyIORef' (recPhase rec) (Nothing,)
  for_ open $ \sid -> mSpanEnd (recMetrics rec) sid outcome []

-- | Remove a span from the calling thread's stack, or from whichever thread
-- holds it (progress spans may close on another thread). Empty stacks are
-- dropped so finished threads do not accumulate.
removeSpan :: ThreadId -> SpanId -> Map ThreadId [SpanId] -> Map ThreadId [SpanId]
removeSpan tid sid m
  | maybe False (sid `elem`) (Map.lookup tid m) = Map.update dropIt tid m
  | otherwise = Map.mapMaybe dropIt m
  where
    dropIt st = case filter (/= sid) st of
      [] -> Nothing
      st' -> Just st'

addNumber :: Integer -> Maybe Value -> Value
addNumber n = \case
  Just (Number x) -> Number (x + fromIntegral n)
  _ -> Number (fromIntegral n)

-- | Replace every occurrence of each secret with @\<redacted\>@.
redactSecrets :: [Text] -> Text -> Text
redactSecrets secrets t =
  foldl' (\acc s -> T.replace s "<redacted>" acc) t (filter (not . T.null) secrets)

-- | Clean the text of the named fields before it is recorded.
cleanFields :: [Key.Key] -> (Text -> Text) -> [Pair] -> [Pair]
cleanFields names redact = map $ \case
  (k, String t) | k `elem` names -> (k, String (cleanRecordedText redact t))
  kv -> kv

------------------------------------------------------------------------
-- Header
------------------------------------------------------------------------

data HostFacts = HostFacts
  { hfCpus :: Int,
    hfKernel :: Text,
    hfMachine :: Text,
    hfMemTotalKb :: Maybe Integer
  }
  deriving (Eq, Show)

data Invocation = Invocation
  { -- | @--refresh@ for commands that take it.
    invRefresh :: Maybe Bool,
    invTargets :: [Text],
    invExcludes :: [Text]
  }
  deriving (Eq, Show)

data HeaderInputs = HeaderInputs
  { hiRunId :: Text,
    hiCommand :: Text,
    -- | Local start time, ISO 8601 extended with offset.
    hiStartedAt :: Text,
    hiBuild :: BuildInfo,
    hiExeSha256 :: Text,
    hiHost :: HostFacts,
    hiInvocation :: Invocation,
    hiTimePath :: Text,
    hiTimeVersion :: Text,
    hiCapabilities :: Int
  }
  deriving (Eq, Show)

-- | @run_start@ fields, in emit order.
runHeaderPairs :: HeaderInputs -> [Pair]
runHeaderPairs hi =
  [ "ev" .= ("run_start" :: Text),
    "schema" .= schemaVersion,
    "run_id" .= hiRunId hi,
    "command" .= hiCommand hi,
    "started_at" .= hiStartedAt hi,
    "build"
      .= object
        [ "version" .= biVersion b,
          "git_rev" .= biGitRev b,
          "git_dirty" .= biGitDirty b,
          "flavor" .= biFlavor b,
          "ghc" .= biGhcVersion b,
          "exe_sha256" .= hiExeSha256 hi
        ],
    "host"
      .= object
        [ "cpus" .= hfCpus h,
          "kernel" .= hfKernel h,
          "machine" .= hfMachine h,
          "mem_total_kb" .= hfMemTotalKb h
        ],
    "invocation"
      .= object
        ( [ "targets" .= invTargets inv,
            "excludes" .= invExcludes inv
          ]
            <> maybe [] (\r -> ["refresh" .= r]) (invRefresh inv)
        ),
    "time" .= object ["path" .= hiTimePath hi, "version" .= hiTimeVersion hi],
    "capabilities" .= hiCapabilities hi
  ]
  where
    b = hiBuild hi
    h = hiHost hi
    inv = hiInvocation hi

writeRunHeader :: Recorder -> HeaderInputs -> IO ()
writeRunHeader rec hi = writeLine (recWriter rec) (runHeaderPairs hi)

-- | Host CPU count, kernel release, architecture, and @MemTotal@.
readHostFacts :: FilePath -> IO HostFacts
readHostFacts procRoot = do
  cpus <- getNumProcessors
  sysId <- getSystemID
  memTxt <- readFileMaybe (procRoot <> "/meminfo")
  pure
    HostFacts
      { hfCpus = cpus,
        hfKernel = T.pack (release sysId),
        hfMachine = T.pack (machine sysId),
        hfMemTotalKb = memTxt >>= memTotal
      }
  where
    memTotal txt =
      listToMaybe
        [ n
        | l <- T.lines txt,
          Just rest <- [T.stripPrefix "MemTotal:" l],
          (w : _) <- [T.words rest],
          Just n <- [readMaybe (T.unpack w)]
        ]

readFileMaybe :: FilePath -> IO (Maybe Text)
readFileMaybe path = do
  r <- try @IOException (readFile path >>= \s -> length s `seq` pure s)
  pure (either (const Nothing) (Just . T.pack) r)

------------------------------------------------------------------------
-- Footer
------------------------------------------------------------------------

-- | How the command ended, for @run_end@.
data RunEnd = RunEnd
  { reExitStatus :: Int,
    -- | @completed@, @early-exit@, @failed@, @crashed@, or @interrupted@.
    reOutcome :: Text,
    -- | Why the run failed (a failed run that was not interrupted).
    reReason :: Maybe Text
  }
  deriving (Eq, Show)

-- | Map the dispatch result to exit status, outcome, and reason.
--
-- @workStarted@ is whether the command's own work began; a failing exit
-- before then is an @early-exit@. The reason of an exception is its text
-- without a call stack, which 'show' would include for an 'ErrorCall'.
classifyRunEnd :: Bool -> Either SomeException () -> RunEnd
classifyRunEnd workStarted = \case
  Right () -> completed
  Left e
    | Just UserInterrupt <- fromException e -> interruptedEnd
    | Just ExitSuccess <- fromException e -> completed
    | Just (RunFailure why) <- fromException e -> failed 1 why
    | Just (ExitFailure n) <- fromException e -> failed n ("exited with status " <> T.pack (show n))
    | Just (ErrorCall msg) <- fromException e -> crashed msg
    | otherwise -> crashed (show e)
  where
    completed = RunEnd 0 "completed" Nothing
    failed status = RunEnd status (if workStarted then "failed" else "early-exit") . Just
    crashed = RunEnd 1 "crashed" . Just . T.pack

interruptedEnd :: RunEnd
interruptedEnd = RunEnd 130 "interrupted" Nothing

-- | Write @run_end@ from the dispatch result, then drain and close the file.
-- Nothing is written when the run already has its footer (an abandoned run).
finishRecorder :: Recorder -> Either SomeException () -> IO ()
finishRecorder rec result = do
  workStarted <- readIORef (recWorkStarted rec)
  let ended = classifyRunEnd workStarted result
  reason <- traverse (cleanReason rec) (reReason ended)
  let end = ended {reReason = reason}
  shutdown <-
    if reOutcome end == "interrupted"
      then Just <$> join (readIORef (recShutdown rec))
      else pure Nothing
  writeRunEnd rec end shutdown (Just <$> rusageAndGhc)

-- | A reason as it is recorded. An exception whose text is empty or cannot be
-- rendered gets a fixed text, so recording never replaces the exception.
cleanReason :: Recorder -> Text -> IO Text
cleanReason rec why = do
  redact <- mRedactor (recMetrics rec)
  rendered <- trySync (evaluate (cleanRecordedText redact why))
  pure $ case rendered of
    Right t | not (T.null (T.strip t)) -> t
    _ -> "unknown failure (it has no readable text)"

-- | The footer of a run that quits at once: exit status 130, outcome
-- @interrupted@, @shutdown@ @abandoned@. Bounded at 500 ms; the resource and
-- runtime totals are left out when they are not ready within 100 ms.
abandonRunEnd :: Recorder -> IO ()
abandonRunEnd rec =
  void . timeout 500_000 $
    writeRunEnd rec interruptedEnd (Just "abandoned") (timeout 100_000 rusageAndGhc)

-- | @rusage@ and @ghc@ footer values.
rusageAndGhc :: IO (Value, Value)
rusageAndGhc = do
  self <- rusagePairs False
  children <- rusagePairs True
  ghc <- ghcStatsValue
  _ <- evaluate ghc
  pure (object ["self" .= self, "children" .= children], ghc)

-- | Write the one @run_end@ line and close the writer, unless a footer was
-- already written.
writeRunEnd :: Recorder -> RunEnd -> Maybe Text -> IO (Maybe (Value, Value)) -> IO ()
writeRunEnd rec end shutdown totals = do
  already <- atomicModifyIORef' (recEnded rec) (True,)
  unless already $ do
    now <- getMonotonicTimeNSec
    lastPhase <- readIORef (recLastPhase rec)
    counters <- readIORef (recCounters rec)
    resources <- totals
    degraded <- writerDegraded (recWriter rec)
    let wallNs = fromIntegral (now - recStartNs rec) :: Integer
    writeLine (recWriter rec) $
      [ "ev" .= ("run_end" :: Text),
        "t_ns" .= wallNs,
        "exit_status" .= reExitStatus end,
        "outcome" .= reOutcome end
      ]
        <> ["reason" .= why | Just why <- [reReason end]]
        <> ["shutdown" .= v | Just v <- [shutdown]]
        <> [ "last_phase" .= lastPhase,
             "wall_ns" .= wallNs
           ]
        <> concat [["rusage" .= r, "ghc" .= g] | Just (r, g) <- [resources]]
        <> [ "counters" .= object [(Key.fromText k, v) | (k, v) <- Map.toList counters],
             "metrics_degraded" .= degraded
           ]
    closeWriter (recWriter rec)

foreign import ccall unsafe "mndz_getrusage"
  c_getrusage :: CInt -> Ptr Int64 -> IO CInt

rusagePairs :: Bool -> IO Value
rusagePairs children =
  allocaArray 3 $ \buf -> do
    rc <- c_getrusage (if children then 1 else 0) buf
    if rc /= 0
      then pure Null
      else do
        vals <- peekArray 3 buf
        case vals of
          [utime, stime, maxrss] ->
            pure $
              object
                [ "user_s" .= micros utime,
                  "sys_s" .= micros stime,
                  "max_rss_kb" .= maxrss
                ]
          _ -> pure Null
  where
    micros :: Int64 -> Double
    micros us = fromIntegral us / 1e6

ghcStatsValue :: IO Value
ghcStatsValue = do
  enabled <- getRTSStatsEnabled
  if not enabled
    then pure Null
    else do
      s <- getRTSStats
      pure $
        object
          [ "allocated_bytes" .= allocated_bytes s,
            "max_live_bytes" .= max_live_bytes s,
            "max_mem_in_use_bytes" .= max_mem_in_use_bytes s,
            "gcs" .= gcs s,
            "major_gcs" .= major_gcs s,
            "mutator_cpu_ns" .= mutator_cpu_ns s,
            "gc_cpu_ns" .= gc_cpu_ns s,
            "cpu_ns" .= cpu_ns s,
            "elapsed_ns" .= elapsed_ns s,
            "copied_bytes" .= copied_bytes s,
            "par_copied_bytes" .= par_copied_bytes s,
            "cumulative_par_balanced_copied_bytes" .= cumulative_par_balanced_copied_bytes s
          ]
