{-# LANGUAGE OverloadedStrings #-}

-- | What @list@, @outdated@, @update@ and @rebuild@ print and log at the end
-- of a run.
module CLI.Results
  ( HostWarnings,
    reportOutdated,
    reportOutcomes,
    reportList,
    reportUnreadable,
  )
where

import Colog (Message, WithLog, logError, logInfo, logWarning)
import Control.Monad (when)
import Control.Monad.IO.Class (MonadIO, liftIO)
import Data.Foldable (for_)
import Data.List (partition)
import Data.Maybe (isJust, maybeToList)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Discovery (UnreadablePackage (..), unreadableName)
import Overlay.Types (Ebuild, ebuildAtom)
import Overlay.Version (prettyVersion)
import Update.Apply (failureReason)
import Update.Check (finishOutdatedReports)
import Update.GitHub (GitHubLatch)
import Update.Types

-- | The warnings about failing hosts, given each failed package's message.
type HostWarnings = [(PackageKey, Text)] -> IO [Text]

-- | Report the packages of @outdated@: update lines through @putLine@, the
-- rest to the log. Returns why the run failed: a refusal by GitHub and the
-- packages that failed for another reason, already logged.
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
  logHostWarnings hostWarnings [(reportKey r, err) | r <- reports, Just err <- [reportFailure r]]
  for_ mAbort logError
  pure (runFailureReason (maybeToList mAbort) [reportKey r | r <- keep, isJust (reportFailure r)])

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

-- | Print the atom of every ebuild for @list@. Returns the same as
-- 'reportUnreadable'.
reportList :: (WithLog env Message m, MonadIO m) => (Text -> IO ()) -> [Ebuild] -> [UnreadablePackage] -> m (Maybe Text)
reportList putLine ebuilds unreadable = do
  liftIO (mapM_ (putLine . ebuildAtom) ebuilds)
  reportUnreadable unreadable

-- | One error for each package whose directory cannot be read. Returns why the
-- run failed, if there is one.
reportUnreadable :: (WithLog env Message m) => [UnreadablePackage] -> m (Maybe Text)
reportUnreadable unreadable = do
  for_ unreadable $ \u -> logError (unreadableName u <> ": " <> upReason u)
  pure (runFailureReason [] (map (PackageKey . unreadableName) unreadable))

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
    FetchError _ -> pure ()
  liftIO $ mapM_ (putLine . formatRemoval (reportKey report)) (reportLeftovers report)
  for_ [err | FetchError err <- [reportStatus report]] (logError . named)
  for_ (reportPartialFailure report) (logError . named)
  for_ (reportWarnings report) (logWarning . named)
  where
    named message = packageKeyText (reportKey report) <> ": " <> message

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
