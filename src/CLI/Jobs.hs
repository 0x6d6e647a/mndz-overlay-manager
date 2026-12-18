{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes #-}

module CLI.Jobs
  ( mapConcurrentlyN,
    mapConcurrentlyKind,
    WorkBudget,
    newWorkBudget,
    workBudgetWithMetrics,
    withWorkSlot,
    workBudgetCapacity,
    withMeasuredSlot,
    ReadyPool,
    StepPriority (..),
    newReadyPool,
    SharedWork (..),
    SmokeStage (..),
    SmokeSetup (..),
    directSmokeSetup,
    scheduledSmokeSetup,
    GrantState (..),
    ReadySnapshot (..),
    readySnapshot,
    withSharedStep,
    withImageActivity,
    ImageReporter,
    observeImage,
    withReadyStep,
    withReadyStepNotifying,
    releaseReadyStep,
    releaseFor,
    WaitReason (..),
    cratesSlot,
    resumeReadyStep,
    resumeCleanupStep,
    PackSlot,
    newPackSlot,
    packSlotWithMetrics,
    packSlotMetrics,
    withPackPool,
    withPackSlot,
  )
where

import Control.Concurrent (QSem, ThreadId, myThreadId, newQSem, signalQSem, waitQSem)
import Control.Concurrent.Async (mapConcurrently)
import Control.Concurrent.STM (STM, TVar, atomically, check, modifyTVar', newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (SomeAsyncException, SomeException, bracket, bracket_, finally, fromException, mask, throwIO, try)
import Control.Monad (unless)
import Data.Aeson ((.=))
import Data.Either (fromRight)
import Data.Foldable (traverse_)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Metrics.Core (Metrics (..), Outcome (..), captureSpanContext, noopMetrics, trySync, withSpan)
import Smoke.Type (SmokeType)

data StepPriority = UnlocksWork | OrdinaryStep
  deriving (Eq, Ord)

data QueueKind = ExecutionQueue | PruneQueue

data StepState = Waiting StepPriority Integer QueueKind | PackingWait Integer Bool | Running Bool | Suspended WaitReason

-- Display ownership is independent of the package exclusion key. In
-- particular a batch must never reserve its provider's execution key.
type ImageReporter = Int -> Int -> Text -> Maybe Text -> IO ()

data SmokeStage
  = SweepContainers
  | SweepSnapshots
  | PrepareImage SmokeType
  | CreateSnapshot
  | SandboxProbe SmokeType
  | MaintainCache
  deriving (Eq, Ord, Show)

data SharedWork key = PreparingConsumers key | MaterializeImage | SmokePrerequisite SmokeStage | ImageStage Bool Int Int Text (Maybe Text)
  deriving (Eq, Ord, Show)

data WaitReason = DiskSpace | Dependency | GatePrerequisite | PruneGate | RepositoryLock | CompileCacheLock
  deriving (Eq, Show)

data GrantState = Executing | Packing | AwaitExecution | AwaitPrune | AwaitPack | AwaitCrates | Released WaitReason
  deriving (Eq, Show)

data ReadySnapshot key = ReadySnapshot
  { jobsCapacity :: Int,
    jobsUsed :: Int,
    packsUsed :: Int,
    packageGrants :: Map key GrantState,
    sharedGrants :: [(SharedWork key, GrantState)]
  }
  deriving (Eq, Show)

data Step key = Step
  { stepKey :: Maybe key,
    stepShared :: Maybe (SharedWork key),
    stepPriority :: StepPriority,
    stepStarted :: Bool,
    stepState :: StepState
  }

-- A worker retains its package identity while suspended. Running steps and compression
-- waiters count against capacity, and at most one may hold the pack grant.
data ReadyPool key = ReadyPool
  { readyCapacity :: Int,
    readyMetrics :: Metrics,
    readySteps :: TVar (Integer, Map ThreadId (Step key))
  }

newReadyPool :: Metrics -> Int -> IO (ReadyPool key)
newReadyPool metrics capacity =
  ReadyPool (max 1 capacity) metrics <$> newTVarIO (0, Map.empty)

-- Read in the same transaction as the panel state. A queued duplicate
-- key must not conceal its started (possibly suspended) predecessor.
readySnapshot :: (Ord key) => ReadyPool key -> STM (ReadySnapshot key)
readySnapshot pool = do
  (_, steps) <- readTVar (readySteps pool)
  let entries = Map.elems steps
      owners = [() | step <- entries, Running True <- [stepState step]]
      state step = case stepState step of
        Running True -> Packing
        Running False -> Executing
        PackingWait _ crates -> if crates then AwaitCrates else AwaitPack
        Waiting _ _ ExecutionQueue -> AwaitExecution
        Waiting _ _ PruneQueue -> AwaitPrune
        Suspended reason -> Released reason
      packages started =
        Map.fromList
          [ (key, state step)
          | step <- entries,
            stepStarted step == started,
            Nothing <- [stepShared step],
            Just key <- [stepKey step]
          ]
      shared = [(owner, state step) | step <- entries, Just owner <- [stepShared step]]
  pure
    ( ReadySnapshot
        (readyCapacity pool)
        (length (filter holdsJob entries))
        (length owners)
        (Map.union (packages True) (packages False))
        shared
    )

-- Temporarily transfer presentation of an existing grant. Do not queue
-- again or release any package exclusion while the ensure runs.
withImageActivity :: ReadyPool key -> IO a -> IO a
withImageActivity pool action = do
  self <- myThreadId
  let replace owner = atomically $ do
        (ticket, steps) <- readTVar (readySteps pool)
        case Map.lookup self steps of
          Nothing -> pure Nothing
          Just step -> do
            writeTVar (readySteps pool) (ticket, Map.insert self step {stepShared = owner} steps)
            pure (stepShared step)
  bracket (replace (Just MaterializeImage)) replace (const action)

-- Capture the grant owner here so stream observers can report from a
-- different thread without registering or charging another job.
observeImage :: Bool -> ReadyPool key -> Bool -> (Maybe ImageReporter -> IO a) -> IO a
observeImage False _ _ action = action Nothing
observeImage True pool bootstrap action = withImageActivity pool $ do
  owner <- myThreadId
  let report done total name detail =
        atomically $
          modifyTVar' (readySteps pool) (fmap (Map.adjust (\step -> step {stepShared = Just (ImageStage bootstrap done total name detail)}) owner))
  report 0 6 "inspecting image" Nothing
  action (Just report)

withSharedStep :: (Ord key) => ReadyPool key -> SharedWork key -> StepPriority -> IO a -> IO a
withSharedStep pool owner priority = registerStep pool Nothing (Just owner) priority (pure ())

-- Cache maintenance becomes eligible only inside its exclusive lock.
data SmokeSetup = SmokeSetup
  { runSmokeStage :: forall a. SmokeStage -> IO a -> IO a,
    runCacheMaintenance :: forall a. (IO a -> IO a) -> IO a -> IO a
  }

directSmokeSetup :: SmokeSetup
directSmokeSetup = SmokeSetup (const id) id

scheduledSmokeSetup :: (Ord key) => ReadyPool key -> SmokeSetup
scheduledSmokeSetup pool =
  SmokeSetup
    { runSmokeStage = \stage -> withSharedStep pool (SmokePrerequisite stage) UnlocksWork,
      runCacheMaintenance = \withLock action -> do
        self <- myThreadId
        let waiting = Step Nothing (Just (SmokePrerequisite MaintainCache)) UnlocksWork False (Suspended CompileCacheLock)
            register = atomically $ modifyTVar' (readySteps pool) (fmap (Map.insert self waiting))
        bracket_ register (removeStep pool self) $
          withLock (resumeReadyStep pool >> action)
    }

removeStep :: ReadyPool key -> ThreadId -> IO ()
removeStep pool self = atomically $ modifyTVar' (readySteps pool) (fmap (Map.delete self))

withReadyStep :: (Ord key) => ReadyPool key -> Maybe key -> StepPriority -> IO a -> IO a
withReadyStep pool key priority = withReadyStepNotifying pool key priority (pure ())

-- | Signal that this step is eligible in the same transaction that queues it.
withReadyStepNotifying :: (Ord key) => ReadyPool key -> Maybe key -> StepPriority -> STM () -> IO a -> IO a
withReadyStepNotifying pool key = registerStep pool key Nothing

registerStep :: (Ord key) => ReadyPool key -> Maybe key -> Maybe (SharedWork key) -> StepPriority -> STM () -> IO a -> IO a
registerStep pool key shared priority notify action = mask $ \restore -> do
  self <- myThreadId
  atomically $ do
    modifyTVar' (readySteps pool) $ \(ticket, steps) ->
      (ticket + 1, Map.insert self (Step key shared priority False (Waiting priority ticket ExecutionQueue)) steps)
    notify
  (grant pool self >> restore action) `finally` removeStep pool self

releaseReadyStep :: ReadyPool key -> IO ()
releaseReadyStep pool = releaseFor pool Dependency

releaseFor :: ReadyPool key -> WaitReason -> IO ()
releaseFor pool reason = do
  self <- myThreadId
  atomically $ modifyTVar' (readySteps pool) (fmap (Map.adjust (\step -> step {stepState = Suspended reason}) self))

resumeReadyStep :: (Ord key) => ReadyPool key -> IO ()
resumeReadyStep pool = do
  self <- myThreadId
  queueStep pool self Nothing
  grant pool self

-- Taking a settled gate through publication enables release of its staging.
-- The gate already records the wait.
resumeCleanupStep :: (Ord key) => ReadyPool key -> IO ()
resumeCleanupStep pool = do
  self <- myThreadId
  queueStep pool self (Just UnlocksWork)
  awaitGrant pool self

queueStep :: ReadyPool key -> ThreadId -> Maybe StepPriority -> IO ()
queueStep pool self priority = atomically $
  modifyTVar' (readySteps pool) $ \(ticket, steps) ->
    (ticket + 1, Map.adjust (enqueue ticket) self steps)
  where
    enqueue ticket step =
      let queue = case stepState step of
            Suspended PruneGate -> PruneQueue
            _ -> ExecutionQueue
       in step {stepState = Waiting (fromMaybe (stepPriority step) priority) ticket queue}

holdsJob :: Step key -> Bool
holdsJob step = case stepState step of
  Running _ -> True
  PackingWait _ _ -> True
  _ -> False

grant :: (Ord key) => ReadyPool key -> ThreadId -> IO ()
grant pool self =
  withSpan (readyMetrics pool) "slot.wait" ["kind" .= ("jobs" :: Text), "capacity" .= readyCapacity pool] $
    awaitGrant pool self

awaitGrant :: (Ord key) => ReadyPool key -> ThreadId -> IO ()
awaitGrant pool self = atomically $ do
  (ticket, steps) <- readTVar (readySteps pool)
  let running = filter holdsJob (Map.elems steps)
      keysInUse = Set.fromList [key | step <- Map.elems steps, stepStarted step, Just key <- [stepKey step]]
      candidates =
        [ (priority, age, thread)
        | (thread, step) <- Map.toList steps,
          stepStarted step || maybe True (`Set.notMember` keysInUse) (stepKey step),
          Waiting priority age _ <- [stepState step]
        ]
  check (length running < readyCapacity pool && not (null candidates))
  let (_, _, first) = minimum candidates
  check (first == self)
  writeTVar (readySteps pool) (ticket, Map.adjust (\step -> step {stepStarted = True, stepState = Running False}) self steps)

-- | Like 'mapConcurrently', but at most @n@ actions run at once.
--
-- @n <= 0@ is treated as 1. Each child inherits the caller's metrics span,
-- and waiting for a job slot is a @slot.wait@ span of kind @jobs@.
mapConcurrentlyN :: Metrics -> Int -> (a -> IO b) -> [a] -> IO [b]
mapConcurrentlyN = mapConcurrentlyKind "jobs"

-- | 'mapConcurrentlyN' with a caller-chosen @slot.wait@ kind: @jobs@ for
-- package execution, @net@ for package check and plan fan-out.
mapConcurrentlyKind :: Text -> Metrics -> Int -> (a -> IO b) -> [a] -> IO [b]
mapConcurrentlyKind kind m n f xs = do
  let limit = max 1 n
  sem <- newQSem limit
  inherit <- captureSpanContext m
  mapConcurrently (inherit . withMeasuredSlot m kind limit sem . f) xs

-- | Hold one unit of @sem@ for @action@; time spent waiting for it is a
-- @slot.wait@ span with the slot kind and capacity.
withMeasuredSlot :: Metrics -> Text -> Int -> QSem -> IO a -> IO a
withMeasuredSlot m kind capacity sem =
  bracket_
    ( withSpan
        m
        "slot.wait"
        ["kind" .= kind, "capacity" .= capacity]
        (waitQSem sem)
    )
    (signalQSem sem)

-- | Separate from package job admission: nested Go planning work units
-- (ceilings discovery, list-versions, go.mod probes).
data WorkBudget = WorkBudget
  { wbSem :: QSem,
    wbCapacity :: Int,
    wbMetrics :: Metrics
  }

-- | Capacity is @2 * max(1, netJobs)@.
workBudgetCapacity :: Int -> Int
workBudgetCapacity netJobs = 2 * max 1 netJobs

-- | Create a work budget for one command run from the resolved net jobs limit.
newWorkBudget :: Int -> IO WorkBudget
newWorkBudget netJobs = do
  let cap = workBudgetCapacity netJobs
  sem <- newQSem cap
  pure WorkBudget {wbSem = sem, wbCapacity = cap, wbMetrics = noopMetrics}

-- | Record @slot.wait@ spans (kind @work@) for this budget's slots.
workBudgetWithMetrics :: Metrics -> WorkBudget -> WorkBudget
workBudgetWithMetrics m wb = wb {wbMetrics = m}

-- | Acquire one work-budget slot for the duration of @action@.
withWorkSlot :: WorkBudget -> IO a -> IO a
withWorkSlot wb = withMeasuredSlot (wbMetrics wb) "work" (wbCapacity wb) (wbSem wb)

-- | The update's shared capacity-1 compression slot. Waiting for it is a
-- @slot.wait@ span of kind @pack@.
newtype PackGrant = PackGrant (forall a. Bool -> IO a -> IO a)

data PackSlot = PackSlot
  { packSem :: QSem,
    packMetrics :: Metrics,
    packCrates :: Bool,
    packGrant :: IORef (Maybe PackGrant)
  }

newPackSlot :: IO PackSlot
newPackSlot = do
  sem <- newQSem 1
  grantRef <- newIORef Nothing
  pure PackSlot {packSem = sem, packMetrics = noopMetrics, packCrates = False, packGrant = grantRef}

-- A view on the same semaphore and ready pool for the Cargo archive.
cratesSlot :: PackSlot -> PackSlot
cratesSlot slot = slot {packCrates = True}

-- | Recorder for spans and counters of work under this slot.
packSlotMetrics :: PackSlot -> Metrics
packSlotMetrics = packMetrics

-- | Record @slot.wait@ spans (kind @pack@) for this slot.
packSlotWithMetrics :: Metrics -> PackSlot -> PackSlot
packSlotWithMetrics m slot = slot {packMetrics = m}

-- | Hold the pack slot for the duration of @action@.
withPackSlot :: PackSlot -> IO a -> IO a
withPackSlot slot action = do
  configured <- readIORef (packGrant slot)
  case configured of
    Nothing -> measuredPack slot action
    Just (PackGrant run) -> run (packCrates slot) action

measuredPack :: PackSlot -> IO a -> IO a
measuredPack slot = withMeasuredSlot (packMetrics slot) "pack" 1 (packSem slot)

-- The same predicate governs direct acquisition and handoff. A new
-- request sees every existing ticket as older, even between owners.
packAvailable :: Integer -> Map ThreadId (Step key) -> Bool
packAvailable age = all eligible
  where
    eligible step = case stepState step of
      Running True -> False
      PackingWait earlier _ -> earlier >= age
      _ -> True

-- Replace the packer's independent semaphore during update. A pack ticket
-- retains its job and competes only with older tickets and the owner.
withPackPool :: (Ord key) => PackSlot -> ReadyPool key -> IO a -> IO a
withPackPool slot pool action =
  bracket install (writeIORef (packGrant slot)) (const action)
  where
    install = do
      previous <- readIORef (packGrant slot)
      writeIORef (packGrant slot) (Just (PackGrant run))
      pure previous
    run :: Bool -> IO b -> IO b
    run crates pack =
      mask $ \restore -> do
        self <- myThreadId
        (_, steps) <- readTVarIO (readySteps pool)
        case Map.lookup self steps of
          Nothing -> restore (withReadyStep pool Nothing OrdinaryStep (run crates pack))
          Just step | not (holdsJob step) -> restore (resumeReadyStep pool >> run crates pack)
          Just _ -> do
            let set state = Map.adjust (\step -> step {stepState = state}) self
                claim = atomically $ do
                  (next, current) <- readTVar (readySteps pool)
                  let immediate = packAvailable next current
                      state = if immediate then Running True else PackingWait next crates
                  writeTVar (readySteps pool) (next + 1, set state current)
                  pure (immediate, next)
                waitTurn age = atomically $ do
                  (next, current) <- readTVar (readySteps pool)
                  check (packAvailable age current)
                  writeTVar (readySteps pool) (next, set (Running True) current)
                release = atomically $ modifyTVar' (readySteps pool) (fmap (set (Running False)))
            flip finally release $ do
              (immediate, age) <- claim
              measurePack (readyMetrics pool) immediate (restore (waitTurn age))
              restore pack

measurePack :: Metrics -> Bool -> IO () -> IO ()
measurePack m immediate wait
  | not (mEnabled m) = acquire
  | otherwise = do
      context <- if immediate then pure Nothing else fromRight Nothing <$> trySync (mPackContext m)
      let memory field = case context of
            Nothing -> pure []
            Just (_, readBytes) -> do
              value <- trySync readBytes
              pure [field .= n | Right (Just n) <- [value]]
          admission = if immediate then "immediate" else "contended" :: Text
          attrs = ["kind" .= ("pack" :: Text), "capacity" .= (1 :: Int), "admission" .= admission] <> ["container" .= name | Just (name, _) <- [context]]
      sid <- trySync (mSpanStart m "slot.wait" attrs)
      start <- memory "wait_start_memory_bytes"
      result <- try @SomeException acquire
      end <- memory "wait_end_memory_bytes"
      let (outcome, extra) = case result of
            Right () -> (OutcomeOk, [])
            Left e | Just (_ :: SomeAsyncException) <- fromException e -> (OutcomeFail, ["cancelled" .= True])
            Left _ -> (OutcomeFail, [])
      traverse_ (\i -> trySync (mSpanEnd m i outcome (start <> end <> extra))) sid
      either throwIO pure result
  where
    acquire = unless immediate wait
