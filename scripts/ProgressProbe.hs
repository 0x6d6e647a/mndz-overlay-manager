{-# LANGUAGE OverloadedStrings #-}

import CLI.Jobs (StepPriority (..), newReadyPool, observeImage, withReadyStep)
import CLI.Parser (ColorMode (..))
import CLI.Progress
import Colog (LogAction (..))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Concurrent.MVar (newEmptyMVar, takeMVar)
import Control.Monad (void)
import Data.Foldable (for_)
import qualified Data.Text as T
import Logging.Bootstrap (mkLogHold)
import Metrics.Core (noopMetrics)
import System.Environment (getArgs)
import System.IO (hPutStrLn, stderr)
import Update.Types (mkPackageKey)

main :: IO ()
main = do
  enabled <- getArgs >>= progressEnabled . elem "--no-progress"
  hold <- mkLogHold
  cfg <- mkProgressConfig enabled ColorOff hold (LogAction (const (pure ())))
  let io = defaultPanelIO {pioDrawFrame = \h n frame -> threadDelay 120000 >> pioDrawFrame defaultPanelIO h n frame}
      key = mkPackageKey "dev-util" "probe"
      diagnostic = "long diagnostic with wide 界 and combining é characters that wraps across multiple lines on a narrow display"
  hPutStrLn stderr "SENTINEL"
  pool <- newReadyPool noopMetrics 2
  stop <- newEmptyMVar
  let image = withReadyStep pool Nothing UnlocksWork $ observeImage enabled pool False $ \report -> do
        for_ report $ \send -> send 4 6 "building image" (Just "installing packages")
        takeMVar stop
  withApplyProgressIO io pool cfg 3 $ \mh -> withAsync image $ \_ -> withReadyStep pool (Just key) OrdinaryStep $ do
    mhStart mh key
    mhSteps mh key 9
    mhComplete mh key "first"
    mhComplete mh key "second"
    mhStatus mh key "building"
    mhWait mh (mkPackageKey "dev-util" "consumer") "waiting on dev-util/probe"
    mhFail mh (mkPackageKey "dev-util" "failure") diagnostic
    void getLine
    pauseActivePanel cfg
    hPutStrLn stderr "PROMPT"
    void getLine
    resumeActivePanel cfg
    void getLine
  hPutStrLn stderr ("FINAL " <> T.unpack diagnostic)
  void getLine
