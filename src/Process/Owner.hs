{-# LANGUAGE OverloadedStrings #-}

-- | Which command owns a Docker item, and whether that command still runs.
--
-- An owner is its process id and the start time the kernel recorded for it.
-- The pair names one process for as long as the machine is up, whatever path
-- the program was started from, so a sweep can tell a dead command's
-- leftovers from the items of a live one.
module Process.Owner
  ( -- * Identity
    Owner (..),
    currentOwner,

    -- * Labels
    materializeProductLabelKey,
    materializeProductLabel,
    materializeRunLabelKey,
    materializePidLabelKey,
    materializeStartLabelKey,
    ownerLabels,
    labelFlags,
    ownerFromLabels,

    -- * Liveness
    ProcessState (..),
    parseProcessStat,
    readProcessState,
    OwnerVerdict (..),
    judgeOwner,
    ownerVerdict,
    ownerAlive,
    verdictText,
  )
where

import Control.Exception (IOException, try)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word64)
import System.FilePath ((</>))
import System.IO.Error (isDoesNotExistError)
import System.Posix.Process (getProcessID)
import Text.Read (readMaybe)

-- | A process that owns Docker items.
data Owner = Owner
  { ownerPid :: Int,
    -- | Start time in clock ticks since boot; 'Nothing' when it is not known.
    ownerStart :: Maybe Word64
  }
  deriving (Eq, Show)

-- | The identity of the running process.
currentOwner :: IO Owner
currentOwner = do
  pid <- fromIntegral <$> getProcessID
  state <- readProcessState pid
  pure . Owner pid $ case state of
    ProcessFound _ start -> Just start
    _ -> Nothing

------------------------------------------------------------------------
-- Labels

-- | Product label key used to find the program's Docker items.
materializeProductLabelKey :: String
materializeProductLabelKey = "mndz.overlay-manager"

-- | @mndz.overlay-manager=1@ filter value for @docker ps@.
materializeProductLabel :: String
materializeProductLabel = materializeProductLabelKey <> "=1"

-- | Label key recording the run id that owns an item.
materializeRunLabelKey :: String
materializeRunLabelKey = "mndz.overlay-manager.run"

-- | Label key recording the process id of the owner.
materializePidLabelKey :: String
materializePidLabelKey = "mndz.overlay-manager.pid"

-- | Label key recording the process start time of the owner.
materializeStartLabelKey :: String
materializeStartLabelKey = "mndz.overlay-manager.start"

-- | The @key=value@ labels every Docker item of run @runId@ carries. The
-- start label is left out when the owner's start time is not known.
ownerLabels :: String -> Owner -> [String]
ownerLabels runId owner =
  [ materializeProductLabel,
    materializeRunLabelKey <> "=" <> runId,
    materializePidLabelKey <> "=" <> show (ownerPid owner)
  ]
    <> [materializeStartLabelKey <> "=" <> show start | Just start <- [ownerStart owner]]

-- | 'ownerLabels' as @docker create@ or @docker run@ arguments.
labelFlags :: String -> Owner -> [String]
labelFlags runId owner = concat [["--label", l] | l <- ownerLabels runId owner]

-- | The owner recorded by a pid and a start label value, either of which may
-- be empty. 'Nothing' when the pid is not usable.
ownerFromLabels :: Text -> Text -> Maybe Owner
ownerFromLabels pidLabel startLabel = case number pidLabel of
  Just pid | pid > 0, pid <= toInteger (maxBound :: Int) -> Just (Owner (fromInteger pid) start)
  _ -> Nothing
  where
    start = case number startLabel of
      Just n | n >= 0, n <= toInteger (maxBound :: Word64) -> Just (fromInteger n)
      _ -> Nothing
    number = readMaybe . T.unpack :: Text -> Maybe Integer

------------------------------------------------------------------------
-- Liveness

-- | What @\/proc@ says about a process id.
data ProcessState
  = ProcessMissing
  | -- | The process exists, or may exist, but its state cannot be read.
    ProcessUnreadable
  | -- | State letter and start time.
    ProcessFound Char Word64
  deriving (Eq, Show)

-- | State letter and start time (fields 3 and 22) of @\/proc\/\<pid\>\/stat@.
-- The fields are counted from the last @)@, because the command name before it
-- can contain spaces and parentheses.
parseProcessStat :: ByteString -> Maybe (Char, Word64)
parseProcessStat body = case BC.breakEnd (== ')') body of
  (name, rest)
    | not (BS.null name),
      state : fields <- BC.words rest,
      [letter] <- BC.unpack state,
      start : _ <- drop 18 fields,
      Just ticks <- readMaybe (BC.unpack start) ->
        Just (letter, ticks)
  _ -> Nothing

readProcessState :: Int -> IO ProcessState
readProcessState pid = do
  body <- try @IOException (BS.readFile ("/proc" </> show pid </> "stat"))
  pure $ case body of
    Left e
      | isDoesNotExistError e -> ProcessMissing
      | otherwise -> ProcessUnreadable
    Right stat -> maybe ProcessUnreadable (uncurry ProcessFound) (parseProcessStat stat)

-- | Whether an item's owner still runs, and why the sweep thinks so.
data OwnerVerdict
  = -- | The recorded process runs, or its state cannot be read.
    OwnerAlive
  | -- | No start time is recorded and some process has the id.
    OwnerUnverified
  | -- | No process has the id, or it has exited and is not reaped.
    OwnerGone
  | -- | Another process has the id now.
    OwnerPidReused
  | -- | The item records no usable process id.
    OwnerUnrecorded
  deriving (Eq, Show)

judgeOwner :: Maybe Owner -> ProcessState -> OwnerVerdict
judgeOwner Nothing _ = OwnerUnrecorded
judgeOwner (Just owner) state = case state of
  ProcessMissing -> OwnerGone
  ProcessUnreadable -> OwnerAlive
  ProcessFound letter start
    | maybe False (/= start) (ownerStart owner) -> OwnerPidReused
    | letter `elem` ("ZXx" :: String) -> OwnerGone
    | otherwise -> maybe OwnerUnverified (const OwnerAlive) (ownerStart owner)

ownerVerdict :: Maybe Owner -> IO OwnerVerdict
ownerVerdict owner = judgeOwner owner <$> maybe (pure ProcessMissing) (readProcessState . ownerPid) owner

-- | Whether a sweep keeps the owner's items.
ownerAlive :: OwnerVerdict -> Bool
ownerAlive = (`elem` [OwnerAlive, OwnerUnverified])

-- | The @cause@ of a @sweep@ event.
verdictText :: OwnerVerdict -> Text
verdictText = \case
  OwnerAlive -> "alive"
  OwnerUnverified -> "unverified"
  OwnerGone -> "owner-gone"
  OwnerPidReused -> "pid-reused"
  OwnerUnrecorded -> "no-owner"
