{-# LANGUAGE CApiFFI #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Apply the effective priority to every thread of the manager process.
--
-- Nice and I/O priority belong to each Linux thread, and a new thread
-- inherits from the thread that creates it. 'sweepThreads' repeats passes
-- over @/proc/self/task@ until one changes nothing: every thread alive when
-- that pass started was already at the target, so any later thread
-- inherits it from an updated parent.
module Process.Priority.Apply
  ( OpError (..),
    ThreadOps (..),
    productionThreadOps,
    decodeIoprio,
    encodeIoprio,
    SweepTarget (..),
    sweepThreads,
    readInherited,
    applyCommandPriority,
  )
where

import Control.Exception (IOException, try)
import Control.Monad (void)
import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Foreign.C.Error (eOK, eSRCH, errnoToIOError, getErrno, resetErrno)
import Foreign.C.Types (CInt (..), CLong (..))
import Metrics.Core (Metrics (..))
import Process.Priority
  ( EffectivePriority (..),
    InheritedPriority (..),
    IoPriority (..),
    PriorityRequest (..),
    Resolved (..),
    floorWarnings,
    ioRank,
    mergePriority,
    priorityEventAttrs,
    renderIoPriority,
    resolvePriority,
  )
import System.Directory (listDirectory)
import System.Posix.Types (CId (..), CPid (..))
import Text.Read (readMaybe)

-- | Why a thread operation failed.
data OpError
  = -- | The thread exited (@ESRCH@); not a failure of the run.
    ThreadGone
  | OpFailed Text
  deriving (Eq, Show)

-- | Thread priority operations, injected so tests never change the real
-- priority of the test process.
data ThreadOps = ThreadOps
  { toSelf :: IO Int,
    toListTasks :: IO (Either Text [Int]),
    toGetNice :: Int -> IO (Either OpError Int),
    toSetNice :: Int -> Int -> IO (Either OpError ()),
    toGetIoprio :: Int -> IO (Either OpError IoPriority),
    toSetIoprio :: Int -> IoPriority -> IO (Either OpError ())
  }

foreign import ccall unsafe "gettid"
  c_gettid :: IO CPid

foreign import ccall unsafe "getpriority"
  c_getpriority :: CInt -> CId -> IO CInt

foreign import ccall unsafe "setpriority"
  c_setpriority :: CInt -> CId -> CInt -> IO CInt

foreign import capi unsafe "sys/resource.h value PRIO_PROCESS"
  prioProcess :: CInt

-- glibc has no functions for the two I/O priority calls.
foreign import capi unsafe "unistd.h syscall"
  c_ioprio_get :: CLong -> CInt -> CInt -> IO CLong

foreign import capi unsafe "unistd.h syscall"
  c_ioprio_set :: CLong -> CInt -> CInt -> CInt -> IO CLong

foreign import capi unsafe "sys/syscall.h value SYS_ioprio_get"
  sysIoprioGet :: CLong

foreign import capi unsafe "sys/syscall.h value SYS_ioprio_set"
  sysIoprioSet :: CLong

foreign import capi unsafe "linux/ioprio.h value IOPRIO_WHO_PROCESS"
  ioprioWhoProcess :: CInt

foreign import capi unsafe "linux/ioprio.h value IOPRIO_CLASS_SHIFT"
  ioprioClassShift :: Int

foreign import capi unsafe "linux/ioprio.h value IOPRIO_CLASS_RT"
  ioprioClassRt :: Int

foreign import capi unsafe "linux/ioprio.h value IOPRIO_CLASS_BE"
  ioprioClassBe :: Int

foreign import capi unsafe "linux/ioprio.h value IOPRIO_CLASS_IDLE"
  ioprioClassIdle :: Int

-- | Raw @ioprio@ value: class in the top bits, level in the low three.
decodeIoprio :: Int -> IoPriority
decodeIoprio raw
  | cls == ioprioClassRt = IoRealtime level
  | cls == ioprioClassBe = IoBestEffort level
  | cls == ioprioClassIdle = IoIdle
  | otherwise = IoNone
  where
    cls = raw `shiftR` ioprioClassShift
    level = raw .&. 7

encodeIoprio :: IoPriority -> Int
encodeIoprio = \case
  IoNone -> 0
  IoRealtime l -> raw ioprioClassRt l
  IoBestEffort l -> raw ioprioClassBe l
  IoIdle -> raw ioprioClassIdle 0
  where
    raw cls level = (cls `shiftL` ioprioClassShift) .|. level

-- | The real syscalls on threads of this process.
productionThreadOps :: ThreadOps
productionThreadOps =
  ThreadOps
    { toSelf = fromIntegral <$> c_gettid,
      toListTasks = do
        r <- try @IOException (listDirectory "/proc/self/task")
        pure $ case r of
          Left e -> Left ("cannot list /proc/self/task: " <> T.pack (show e))
          Right names -> Right (mapMaybe readMaybe names),
      toGetNice = \tid -> do
        resetErrno
        nice <- c_getpriority prioProcess (fromIntegral tid)
        if nice /= -1
          then pure (Right (fromIntegral nice))
          else do
            -- -1 is also a valid nice value: only errno tells a failure apart.
            errno <- getErrno
            pure (if errno == eOK then Right (-1) else Left (opError "getpriority" errno)),
      toSetNice = \tid n ->
        void <$> checked "setpriority" (c_setpriority prioProcess (fromIntegral tid) (fromIntegral n)),
      toGetIoprio = \tid ->
        fmap (decodeIoprio . fromIntegral)
          <$> checked "ioprio_get" (c_ioprio_get sysIoprioGet ioprioWhoProcess (fromIntegral tid)),
      toSetIoprio = \tid io ->
        void
          <$> checked "ioprio_set" (c_ioprio_set sysIoprioSet ioprioWhoProcess (fromIntegral tid) (fromIntegral (encodeIoprio io)))
    }
  where
    -- The result, or the reason when it is -1.
    checked :: (Eq a, Num a) => String -> IO a -> IO (Either OpError a)
    checked name call = do
      r <- call
      if r == -1
        then Left . opError name <$> getErrno
        else pure (Right r)
    opError name errno
      | errno == eSRCH = ThreadGone
      | otherwise = OpFailed (T.pack (show (errnoToIOError name errno Nothing Nothing)))

-- | Values to set on every thread. 'Nothing' leaves that setting alone.
data SweepTarget = SweepTarget
  { stNice :: Maybe Int,
    stIo :: Maybe IoPriority
  }
  deriving (Eq, Show)

-- | Outcome of one thread in a pass.
data ThreadStep = StepChanged | StepUnchanged | StepFailed Text

-- | Repeat passes until one changes no thread. Only values above the
-- target's priority are changed. Returns the number of passes.
sweepThreads :: ThreadOps -> SweepTarget -> IO (Either Text Int)
sweepThreads ops target = go 1
  where
    maxPasses = 100 :: Int
    go n
      | n > maxPasses = pure (Left ("manager threads did not settle after " <> tshow maxPasses <> " passes"))
      | otherwise =
          toListTasks ops >>= \case
            Left err -> pure (Left err)
            Right tids ->
              pass False tids >>= \case
                Left err -> pure (Left err)
                Right False -> pure (Right n)
                Right True -> go (n + 1)
    pass changed = \case
      [] -> pure (Right changed)
      tid : rest ->
        sweepThread ops target tid >>= \case
          StepFailed err -> pure (Left err)
          StepChanged -> pass True rest
          StepUnchanged -> pass changed rest

sweepThread :: ThreadOps -> SweepTarget -> Int -> IO ThreadStep
sweepThread ops target tid =
  toGetNice ops tid >>= \case
    Left ThreadGone -> pure StepUnchanged
    Left (OpFailed err) -> pure (StepFailed ("cannot read the nice value of manager thread " <> tshow tid <> ": " <> err))
    Right cur -> case stNice target of
      Just t
        | cur < t ->
            toSetNice ops tid t >>= \case
              Left ThreadGone -> pure StepUnchanged
              Left (OpFailed err) -> pure (StepFailed ("cannot set the nice value of manager thread " <> tshow tid <> " to " <> tshow t <> ": " <> err))
              Right () -> ioStep t >>= \step -> pure (changedEither step)
      _ -> ioStep cur
  where
    changedEither = \case
      StepFailed err -> StepFailed err
      _ -> StepChanged
    ioStep nice = case stIo target of
      Nothing -> pure StepUnchanged
      Just t ->
        toGetIoprio ops tid >>= \case
          Left ThreadGone -> pure StepUnchanged
          Left (OpFailed err) -> pure (StepFailed ("cannot read the I/O priority of manager thread " <> tshow tid <> ": " <> err))
          Right cur
            | cur /= t && ioRank nice cur <= ioRank nice t ->
                toSetIoprio ops tid t >>= \case
                  Left ThreadGone -> pure StepUnchanged
                  Left (OpFailed err) ->
                    pure (StepFailed ("cannot set the I/O priority of manager thread " <> tshow tid <> " to " <> renderIoPriority t <> ": " <> err))
                  Right () -> pure StepChanged
            | otherwise -> pure StepUnchanged

-- | The calling thread's nice value and I/O priority.
readInherited :: ThreadOps -> IO (Either Text InheritedPriority)
readInherited ops = do
  tid <- toSelf ops
  nice <- toGetNice ops tid
  io <- toGetIoprio ops tid
  pure $ case (nice, io) of
    (Right n, Right i) -> Right (InheritedPriority n i)
    (Left e, _) -> Left ("cannot read the inherited nice value: " <> opText e)
    (_, Left e) -> Left ("cannot read the inherited I/O priority: " <> opText e)
  where
    opText = \case
      ThreadGone -> "thread not found"
      OpFailed err -> err

-- | Resolve @cli@ over @config@ against the inherited priority, warn once
-- per floor, apply the result to every thread, and record the @priority@
-- event. Run once per command, after its config load and before any
-- workload process.
applyCommandPriority ::
  ThreadOps ->
  Metrics ->
  (Text -> IO ()) ->
  PriorityRequest ->
  PriorityRequest ->
  IO (Either Text EffectivePriority)
applyCommandPriority ops m warn cli config =
  readInherited ops >>= \case
    Left err -> pure (Left ("cannot apply process priority: " <> err))
    Right inh -> do
      let request = mergePriority cli config
          r = resolvePriority request inh
          eff = rsEffective r
      mapM_ warn (floorWarnings r)
      swept <- sweepThreads ops SweepTarget {stNice = epNice eff <$ reqNice request, stIo = rsIoTarget r}
      case swept of
        Left err -> pure (Left ("cannot apply process priority: " <> err))
        Right _ -> do
          mEvent m "priority" (priorityEventAttrs r)
          pure (Right eff)

tshow :: (Show a) => a -> Text
tshow = T.pack . show
