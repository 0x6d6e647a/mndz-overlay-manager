{-# LANGUAGE CApiFFI #-}

-- | Terminal size binding via hsc2hs (CLI.Progress).
--
-- Bindings only: hlint and ormolu do not read @.hsc@ files.
module CLI.TerminalSize
  ( windowSize,
  )
where

import Data.Word
import Foreign (Ptr, allocaBytes, peekByteOff)
import Foreign.C.Types (CInt (..), CULong (..))
import System.Posix.Types (Fd (..))

#include <sys/ioctl.h>

foreign import capi unsafe "sys/ioctl.h ioctl"
  c_ioctl :: CInt -> CULong -> Ptr () -> IO CInt

-- | Rows and columns of the terminal on @fd@. 'Nothing' when it is not a
-- terminal or reports zero rows or columns.
windowSize :: Fd -> IO (Maybe (Int, Int))
windowSize (Fd fd) =
  allocaBytes #{size struct winsize} $ \p -> do
    rc <- c_ioctl fd #{const TIOCGWINSZ} p
    if rc == -1
      then pure Nothing
      else do
        rows <- #{peek struct winsize, ws_row} p :: IO #{type unsigned short}
        cols <- #{peek struct winsize, ws_col} p :: IO #{type unsigned short}
        pure $
          if rows == 0 || cols == 0
            then Nothing
            else Just (fromIntegral rows, fromIntegral cols)
