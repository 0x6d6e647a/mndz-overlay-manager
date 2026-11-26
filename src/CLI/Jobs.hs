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
    withReadyStep,
    withReadyStepNotifying,
    releaseReadyStep,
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
import Control.Exception (bracket, bracket_, finally, mask)
import Data.Aeson ((.=))
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Metrics.Core (Metrics, captureSpanContext, noopMetrics, withSpan)

data StepPriority = UnlocksWork | OrdinaryStep
  deriving (Eq, Ord)

data StepState = Waiting StepPriority Integer Bool | Running Bool | Suspended

data Step key = Step
  { stepKey :: Maybe key,
    stepPriority :: StepPriority,
    stepStarted :: Bool,
    stepState :: StepState
  }

-- A worker retains its package identity while suspended. Only running
-- steps count against capacity, and at most one may hold the pack grant.
data ReadyPool key = ReadyPool
  { readyCapacity :: Int,
    readyMetrics :: Metrics,
    readySteps :: TVar (Integer, Map ThreadId (Step key))
  }

newReadyPool :: Metrics -> Int -> IO (ReadyPool key)
newReadyPool metrics capacity =
  ReadyPool (max 1 capacity) metrics <$> newTVarIO (0, Map.empty)

withReadyStep :: (Ord key) => ReadyPool key -> Maybe key -> StepPriority -> IO a -> IO a
withReadyStep pool key priority = withReadyStepNotifying pool key priority (pure ())

-- | Signal that this step is eligible in the same transaction that queues it.
withReadyStepNotifying :: (Ord key) => ReadyPool key -> Maybe key -> StepPriority -> STM () -> IO a -> IO a
withReadyStepNotifying pool key priority notify action = mask $ \restore -> do
  self <- myThreadId
  let remove = atomically $ modifyTVar' (readySteps pool) (fmap (Map.delete self))
  atomically $ do
    modifyTVar' (readySteps pool) $ \(ticket, steps) ->
      (ticket + 1, Map.insert self (Step key priority False (Waiting priority ticket False)) steps)
    notify
  (grant pool self False >> restore action) `finally` remove

releaseReadyStep :: ReadyPool key -> IO ()
releaseReadyStep pool = do
  self <- myThreadId
  atomically $ modifyTVar' (readySteps pool) (fmap (Map.adjust (\step -> step {stepState = Suspended}) self))

resumeReadyStep :: (Ord key) => ReadyPool key -> IO ()
resumeReadyStep pool = do
  self <- myThreadId
  queueStep pool self Nothing False
  grant pool self False

-- Taking a settled gate through publication enables release of its staging.
-- The gate already records the wait.
resumeCleanupStep :: (Ord key) => ReadyPool key -> IO ()
resumeCleanupStep pool = do
  self <- myThreadId
  queueStep pool self (Just UnlocksWork) False
  awaitGrant pool self False

queueStep :: ReadyPool key -> ThreadId -> Maybe StepPriority -> Bool -> IO ()
queueStep pool self priority needsPack = atomically $
  modifyTVar' (readySteps pool) $ \(ticket, steps) ->
    (ticket + 1, Map.adjust (\step -> step {stepState = Waiting (fromMaybe (stepPriority step) priority) ticket needsPack}) self steps)

grant :: (Ord key) => ReadyPool key -> ThreadId -> Bool -> IO ()
grant pool self needsPack =
  withSpan (readyMetrics pool) "slot.wait" ["kind" .= kind, "capacity" .= capacity] $
    awaitGrant pool self needsPack
  where
    kind = if needsPack then "pack" else "jobs" :: Text
    capacity = if needsPack then 1 else readyCapacity pool

awaitGrant :: (Ord key) => ReadyPool key -> ThreadId -> Bool -> IO ()
awaitGrant pool self needsPack = atomically $ do
  (ticket, steps) <- readTVar (readySteps pool)
  let running = [pack | Step _ _ _ (Running pack) <- Map.elems steps]
      keysInUse = Set.fromList [key | step <- Map.elems steps, stepStarted step, Just key <- [stepKey step]]
      candidates =
        [ (priority, age, thread)
        | (thread, step) <- Map.toList steps,
          Waiting priority age pack <- [stepState step],
          not pack || not (or running),
          stepStarted step || maybe True (`Set.notMember` keysInUse) (stepKey step)
        ]
  check (length running < readyCapacity pool && not (null candidates))
  let (_, _, first) = minimum candidates
  check (first == self)
  writeTVar (readySteps pool) (ticket, Map.adjust (\step -> step {stepStarted = True, stepState = Running needsPack}) self steps)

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
newtype PackGrant = PackGrant (forall a. IO a -> IO a)

data PackSlot = PackSlot
  { packSem :: QSem,
    packMetrics :: Metrics,
    packGrant :: IORef (Maybe PackGrant)
  }

newPackSlot :: IO PackSlot
newPackSlot = do
  sem <- newQSem 1
  grantRef <- newIORef Nothing
  pure PackSlot {packSem = sem, packMetrics = noopMetrics, packGrant = grantRef}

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
    Just (PackGrant run) -> run action

measuredPack :: PackSlot -> IO a -> IO a
measuredPack slot = withMeasuredSlot (packMetrics slot) "pack" 1 (packSem slot)

-- Replace the packer's independent semaphore during update. Requesting a
-- pack gives up the current ordinary grant and waits for both resources.
withPackPool :: (Ord key) => PackSlot -> ReadyPool key -> IO a -> IO a
withPackPool slot pool action =
  bracket install (writeIORef (packGrant slot)) (const action)
  where
    install = do
      previous <- readIORef (packGrant slot)
      writeIORef (packGrant slot) (Just (PackGrant run))
      pure previous
    run :: IO b -> IO b
    run pack =
      mask $ \restore -> do
        self <- myThreadId
        (_, steps) <- readTVarIO (readySteps pool)
        case Map.lookup self steps of
          Nothing -> restore (withReadyStep pool Nothing OrdinaryStep (run pack))
          Just _ -> do
            queueStep pool self Nothing True
            grant pool self True
            restore pack
              `finally` atomically
                (modifyTVar' (readySteps pool) (fmap (Map.adjust (\step -> step {stepState = Running False}) self)))
