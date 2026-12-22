{-# LANGUAGE OverloadedStrings #-}

-- | Why a run failed: the exception that carries a refusal's text to the
-- footer, the @log@ events of a run, and the one cleaner for recorded text.
module Metrics.Failure
  ( RunFailure (..),
    recordLogEvents,
    cleanRecordedText,
    stripAnsi,
  )
where

import Colog (LogAction (..), Message, Msg (..), Severity (..))
import Control.Exception (Exception)
import Control.Monad (void)
import Data.Aeson ((.=))
import Data.Foldable (for_)
import Data.Text (Text)
import Data.Text qualified as T
import Metrics.Core (Metrics (..), trySync)

-- | A failing exit (status 1) and its reason. The message has already been
-- shown to the operator; the program's top level turns this into the exit.
newtype RunFailure = RunFailure Text
  deriving (Eq, Show)

instance Exception RunFailure

-- | Write each error and warning as a @log@ event. Put it before the
-- operator's logger, so neither the verbosity filter nor the panel's hold
-- affects it. A failure to record never reaches the thread that logged.
recordLogEvents :: Metrics -> LogAction IO Message
recordLogEvents m = LogAction $ \msg ->
  for_ (recordedLevel (msgSeverity msg)) $ \level ->
    void . trySync $ mEvent m "log" ["level" .= level, "message" .= msgText msg]

recordedLevel :: Severity -> Maybe Text
recordedLevel = \case
  Error -> Just "error"
  Warning -> Just "warning"
  Info -> Nothing
  Debug -> Nothing

-- | Most characters of a reason or log message that are recorded.
recordedTextLimit :: Int
recordedTextLimit = 4096

-- | Text as it is recorded: without colour codes, redacted, and cut at
-- 'recordedTextLimit'. Colour codes go first so that one inside a secret
-- cannot hide it from @redact@; the cut comes last so that no secret is
-- left half recorded.
cleanRecordedText :: (Text -> Text) -> Text -> Text
cleanRecordedText redact raw
  | left > 0 = T.take recordedTextLimit clean <> "... [" <> T.pack (show left) <> " more characters]"
  | otherwise = clean
  where
    clean = redact (stripAnsi raw)
    left = T.length clean - recordedTextLimit

-- | Drop @ESC [ … letter@ sequences.
stripAnsi :: Text -> Text
stripAnsi t = case T.breakOn "\ESC[" t of
  (before, rest)
    | T.null rest -> before
    | otherwise ->
        let afterCsi = T.drop 2 rest
         in before <> stripAnsi (T.drop 1 (T.dropWhile (not . isCsiFinal) afterCsi))
  where
    isCsiFinal c = c >= '@' && c <= '~' && c /= '[' && not (c >= '0' && c <= '?')
