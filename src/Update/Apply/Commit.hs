{-# LANGUAGE OverloadedStrings #-}

-- | Signed overlay commit helpers under the overlay lock.
module Update.Apply.Commit
  ( signedOverlayCommit,
    CommitOutcome (..),
    commitAndPushOverlay,
    pushingOverlayStatus,
    egencacheUnitPaths,
    unitCommitMessage,
    pruneCommitMessage,
  )
where

import CLI.Progress (MultiHandle (..))
import Control.Concurrent.Async (wait, withAsync)
import Control.Exception (mask)
import Data.Containers.ListUtils (nubOrd)
import Data.IORef (atomicModifyIORef', readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Metrics.Core (captureSpanContext, trySync)
import Update.Apply.Env (ApplyEnv (..), PublishControl (..))
import Update.Git (GitOps (..), overlayRecoveryCommand)
import Update.Md5Cache (runPackageEgencache)
import Update.Types (PackageKey (..), packageKeyText)

-- | Stage unit paths and create a signed overlay commit under the overlay lock.
-- GPG readiness runs inside @goAddAndCommit@ (production GitOps).
signedOverlayCommit ::
  ApplyEnv ->
  FilePath ->
  [FilePath] ->
  Text ->
  IO (Either Text ())
signedOverlayCommit env overlayRoot paths msg =
  pcWithRepoLock (aePublish env) (aeOverlayLock env) $
    goAddAndCommit (aeGitOps env) overlayRoot paths msg

pushingOverlayStatus :: Text
pushingOverlayStatus = "pushing overlay"

-- | Result of a unit's commit and overlay push.
data CommitOutcome
  = Committed
  | -- | Publishing had halted; nothing was committed. The halting cause.
    CommitHalted Text
  | CommitFailed Text
  | -- | The commit exists; the push (or its Git Operations check) failed and
    -- publishing is now halted.
    PushFailed Text
  deriving (Eq, Show)

-- | Under the overlay lock: refuse when publishing halted, create the
-- signed commit, apply the Git Operations check, and push that commit to the
-- checked target. A failed push sets the halt flag. Commit order and push
-- order are therefore the same.
commitAndPushOverlay ::
  ApplyEnv ->
  FilePath ->
  PackageKey ->
  [FilePath] ->
  Text ->
  IO CommitOutcome
commitAndPushOverlay env overlayRoot key paths msg =
  pcWithRepoLock (aePublish env) (aeOverlayLock env) $ do
    let publish = aePublish env
    halted <- readIORef (pcHalted publish)
    case (halted, pcOverlayTarget publish) of
      (Just cause, _) -> pure (CommitHalted cause)
      (Nothing, Nothing) -> pure (CommitFailed "overlay publication target is missing")
      (Nothing, Just target) -> mask $ \restore -> do
        committed <- restore (goAddAndCommit (aeGitOps env) overlayRoot paths msg)
        case committed of
          Left err -> pure (CommitFailed err)
          Right () -> do
            atomicModifyIORef' (aeInFlight env) (\units -> (Map.delete key units, ()))
            captured <- trySync (goRevParseHead (aeGitOps env) overlayRoot)
            case either (Left . T.pack . show) id captured of
              Left err -> halt ("could not capture the signed commit: " <> err)
              Right commit -> do
                inherit <- captureSpanContext (mhMetrics (aeMulti env))
                -- The push inherits the commit's execution slot and overlay lock.
                -- The submitting thread only signals readiness and joins its worker.
                withAsync (restore (inherit (push target commit))) $ \worker -> do
                  pcCommitted publish key
                  restore (wait worker)
  where
    halt err = do
      writeIORef (pcHalted (aePublish env)) (Just ("the overlay push of \"" <> msg <> "\" failed: " <> err))
      pure (PushFailed err)

    push target commit = do
      mhStatus (aeMulti env) key pushingOverlayStatus
      result <- trySync $ do
        health <- aeGitOperationsHealth env
        either (pure . Left) (const (pcPushOverlay (aePublish env) overlayRoot target commit)) health
      case either (Left . T.pack . show) id result of
        Right () -> pure Committed
        Left err -> halt (err <> "; push it with: " <> overlayRecoveryCommand overlayRoot target commit)

-- | Package-scoped @egencache@ under the overlay lock (no commit).
-- Returns unit paths plus md5-cache pathspecs.
egencacheUnitPaths ::
  ApplyEnv ->
  FilePath ->
  PackageKey ->
  [FilePath] ->
  IO (Either Text [FilePath])
egencacheUnitPaths env overlayRoot key unitPaths =
  pcWithRepoLock (aePublish env) (aeOverlayLock env) $ do
    cacheResult <-
      runPackageEgencache
        (aeEgencacheRunner env)
        overlayRoot
        key
        (Just (aeJobs env))
    pure $ case cacheResult of
      Left err -> Left err
      Right cachePaths -> Right (nubOrd (unitPaths <> cachePaths))

-- | Commit message for a successful apply unit: @category/package: version@.
unitCommitMessage :: PackageKey -> Text -> Text
unitCommitMessage key verText = packageKeyText key <> ": " <> verText

-- | Prune unit commit message when extras were removed.
pruneCommitMessage :: PackageKey -> Text
pruneCommitMessage key = packageKeyText key <> ": prune obsolete ebuilds"
