-- | @getrusage@ binding via hsc2hs (Metrics.Recorder).
--
-- Bindings only: hlint and ormolu do not read @.hsc@ files.
module Metrics.Rusage
  ( RusageWho (..),
    Rusage (..),
    getRusage,
  )
where

import Data.Int
import Foreign (Ptr, allocaBytes, peekByteOff)
import Foreign.C.Types (CInt (..))

#include <sys/resource.h>
#include <sys/types.h>

-- | This process, or its children that have ended and been waited for.
data RusageWho = RusageSelf | RusageChildren
  deriving (Eq, Show)

data Rusage = Rusage
  { ruUserMicros :: Int64,
    ruSystemMicros :: Int64,
    -- | Peak resident set size. For 'RusageChildren', of the largest child.
    ruMaxRssKiB :: Int64
  }
  deriving (Eq, Show)

foreign import ccall unsafe "getrusage"
  c_getrusage :: CInt -> Ptr () -> IO CInt

-- | 'Nothing' when the call fails.
getRusage :: RusageWho -> IO (Maybe Rusage)
getRusage who =
  allocaBytes #{size struct rusage} $ \p -> do
    rc <- c_getrusage target p
    if rc /= 0
      then pure Nothing
      else do
        userSec <- #{peek struct rusage, ru_utime.tv_sec} p :: IO #{type time_t}
        userMicros <- #{peek struct rusage, ru_utime.tv_usec} p :: IO #{type suseconds_t}
        sysSec <- #{peek struct rusage, ru_stime.tv_sec} p :: IO #{type time_t}
        sysMicros <- #{peek struct rusage, ru_stime.tv_usec} p :: IO #{type suseconds_t}
        maxRss <- #{peek struct rusage, ru_maxrss} p :: IO #{type long}
        pure . Just $
          Rusage
            { ruUserMicros = fromIntegral userSec * 1000000 + fromIntegral userMicros,
              ruSystemMicros = fromIntegral sysSec * 1000000 + fromIntegral sysMicros,
              ruMaxRssKiB = fromIntegral maxRss
            }
  where
    target = case who of
      RusageSelf -> #{const RUSAGE_SELF}
      RusageChildren -> #{const RUSAGE_CHILDREN}
