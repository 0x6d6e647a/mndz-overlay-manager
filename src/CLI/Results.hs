{-# LANGUAGE OverloadedStrings #-}

-- | What @outdated@, @update@ and @rebuild@ print and log at the end of a run.
module CLI.Results
  ( HostWarnings,
    reportOutdated,
    reportOutcomes,
  )
where

import Colog (Message, WithLog, logError, logInfo, logWarning)
import Control.Monad (when)
import Control.Monad.IO.Class (MonadIO, liftIO)
import Data.Foldable (for_)
import Data.List (partition)
import Data.Maybe (isJust)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Version (prettyVersion)
import Update.Apply (failureReason)
import Update.Check (finishOutdatedReports)
import Update.GitHub (GitHubLatch)
import Update.Types

-- | The warnings about failing hosts, given each failed package's message.
type HostWarnings = [(PackageKey, Text)] -> IO [Text]

-- | Report the packages of @outdated@: update lines through @putLine@, the
-- rest to the log. Returns why the run failed, already logged.
reportOutdated ::
  (WithLog env Message m, MonadIO m) =>
  (Text -> IO ()) ->
  HostWarnings ->
  GitHubLatch ->
  [UpdateReport] ->
  m (Maybe Text)
reportOutdated putLine hostWarnings latch reports = do
  (keep, mAbort) <- liftIO (finishOutdatedReports latch reports)
  let kept = Set.fromList (map reportKey keep)
      (first, aborted) = partition ((`Set.member` kept) . reportKey) reports
  mapM_ (emitReport putLine) (first <> aborted)
  logHostWarnings hostWarnings [(reportKey r, err) | r <- reports, FetchError err <- [reportStatus r]]
  for_ mAbort logError
  pure mAbort

-- | Report the outcomes of @update@ or @rebuild@, like 'reportOutdated'.
reportOutcomes ::
  (WithLog env Message m, MonadIO m) =>
  (Text -> IO ()) ->
  HostWarnings ->
  [ApplyOutcome] ->
  m (Maybe Text)
reportOutcomes putLine hostWarnings outcomes = do
  case outcomes of
    [ApplyHardFail (PackageKey "") msg _ _] -> logError msg
    _ -> mapM_ (emitOutcome putLine) outcomes
  logHostWarnings hostWarnings [(key, msg) | ApplyHardFail key msg _ _ <- outcomes]
  pure (failureReason outcomes)

logHostWarnings :: (WithLog env Message m, MonadIO m) => HostWarnings -> [(PackageKey, Text)] -> m ()
logHostWarnings hostWarnings failed = liftIO (hostWarnings failed) >>= mapM_ logWarning

emitOutcome :: (WithLog env Message m, MonadIO m) => (Text -> IO ()) -> ApplyOutcome -> m ()
emitOutcome putLine = \case
  ApplySuccess key lines_ _paths -> do
    liftIO $
      mapM_ (putLine . formatSuccessLine key) lines_
    mapM_
      logInfo
      [ packageKeyText key
          <> ": reused release assets for "
          <> prettyVersion to
          <> " (tag/asset "
          <> release
          <> "); verify complete"
      | SuccessLine {slTo = to, slAssetsReused = Just release} <- lines_
      ]
  ApplySoftSkip key reason ->
    logWarning $ packageKeyText key <> ": " <> reason
  ApplyHardFail key msg halfApplied assetsPublished -> do
    logError
      ( if T.null (packageKeyText key)
          then msg
          else packageKeyText key <> ": " <> msg
      )
    when halfApplied $
      logWarning $
        packageKeyText key
          <> ": package directory may be left dirty or half-applied; fix or restore before retrying; \
             \if ebuild and md5-cache disagree, run gencache or gencache --force for this package"
    when assetsPublished $
      logWarning $
        packageKeyText key
          <> ": assets release may already be published but the overlay update did not complete"

emitReport :: (WithLog env Message m, MonadIO m) => (Text -> IO ()) -> UpdateReport -> m ()
emitReport putLine report = do
  case reportStatus report of
    Outdated lines_ ->
      liftIO $
        mapM_ (putLine . formatOutdatedLine (reportKey report)) lines_
    Ok _ -> pure ()
    Ahead local remote ->
      logWarning $
        packageKeyText (reportKey report)
          <> " is ahead of upstream ("
          <> prettyVersion local
          <> " > "
          <> prettyVersion remote
          <> ")"
    SkippedUnsupported _ -> pure ()
    Unconfigured ->
      logWarning $
        packageKeyText (reportKey report)
          <> ": no update source configured"
    FetchError err ->
      logWarning $
        packageKeyText (reportKey report)
          <> ": "
          <> err
  liftIO $ mapM_ (putLine . formatRemoval (reportKey report)) (reportLeftovers report)
  for_ (reportWarnings report) $ \err ->
    logWarning $
      packageKeyText (reportKey report)
        <> ": "
        <> err

formatSuccessLine :: PackageKey -> SuccessLine -> Text
formatSuccessLine key = \case
  SuccessLine {slFrom, slTo, slLabel, slAssetsReused} ->
    packageKeyText key
      <> " "
      <> prettyVersion slFrom
      <> " -> "
      <> prettyVersion slTo
      <> case slLabel of
        Nothing -> ""
        Just lab -> " " <> lab
      <> if isJust slAssetsReused then " [assets reused]" else ""
  SuccessRemoval pv -> formatRemoval key pv
  SuccessArchitectures change -> formatArchitectureChange key change
