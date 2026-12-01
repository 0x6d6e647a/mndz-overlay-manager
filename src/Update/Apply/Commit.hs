{-# LANGUAGE OverloadedStrings #-}

-- | Signed overlay commit helpers under the overlay lock.
module Update.Apply.Commit
  ( signedOverlayCommit,
    prepareOverlayCandidate,
    refreshOverlayCandidate,
    rejectOverlayCandidate,
    checkGatedCandidate,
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
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, throwE)
import Data.Containers.ListUtils (nubOrd)
import Data.IORef (atomicModifyIORef', readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Metrics.Core (captureSpanContext, trySync)
import Update.Apply.Env (ApplyEnv (..), PublishControl (..))
import Update.AtomClosure (validateCandidateClosure)
import Update.Git
  ( GitOps (..),
    OverlayCandidate (..),
    SignedCandidate (..),
    captureOverlayCandidate,
    overlayRecoveryCommand,
    rebaseOverlayCandidate,
    restoreOverlayCandidate,
  )
import Update.Md5Cache (listPackageMd5CacheRelPaths, runPackageEgencache)
import Update.OverlayTree (withOverlayTree)
import Update.Process (CommandRunner)
import Update.Types (PackageKey (..), packageKeyText, splitPackageKey)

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

prepareOverlayCandidate :: ApplyEnv -> FilePath -> [FilePath] -> IO (Either Text (Maybe OverlayCandidate))
prepareOverlayCandidate env root paths =
  pcWithRepoLock (aePublish env) (aeOverlayLock env) $
    case aeGitOps env of
      CandidateGitOps {goCandidateRunner = run, goRevParseHead = headAt} ->
        runExceptT $ do
          parent <- ExceptT (headAt root)
          Just <$> ExceptT (captureOverlayCandidate run root parent paths)
      GitOps {} -> pure (Right Nothing)

refreshOverlayCandidate :: ApplyEnv -> FilePath -> Maybe OverlayCandidate -> IO (Either Text (Maybe OverlayCandidate))
refreshOverlayCandidate env root original =
  case (aeGitOps env, original) of
    (CandidateGitOps {goCandidateRunner = run, goRevParseHead = headAt}, Just candidate) ->
      pcWithRepoLock (aePublish env) (aeOverlayLock env) $
        runExceptT $ do
          parent <- ExceptT (headAt root)
          refreshed <- ExceptT (rebaseOverlayCandidate run root parent candidate)
          ExceptT (validateCandidateClosure run root refreshed)
          pure (Just refreshed)
    _ -> pure (Right original)

rejectOverlayCandidate :: ApplyEnv -> FilePath -> Maybe OverlayCandidate -> Text -> IO (Text, Bool)
rejectOverlayCandidate env root original err =
  case (aeGitOps env, original) of
    (CandidateGitOps {goCandidateRunner = run}, Just candidate) ->
      pcWithRepoLock (aePublish env) (aeOverlayLock env) $
        restoreRejected env run root candidate err
    _ -> pure (err, True)

validateLatestCandidate :: CommandRunner -> FilePath -> Text -> Maybe OverlayCandidate -> OverlayCandidate -> IO (Either Text OverlayCandidate)
validateLatestCandidate run root parent gated original = runExceptT $ do
  candidate <- ExceptT (rebaseOverlayCandidate run root parent original)
  ExceptT (validateCandidateClosure run root candidate)
  case gated of
    Just smoked
      | ocTree smoked /= ocTree candidate ->
          throwE "overlay candidate changed after smoke passed; retry the update"
    _ -> pure candidate

restoreRejected :: ApplyEnv -> CommandRunner -> FilePath -> OverlayCandidate -> Text -> IO (Text, Bool)
restoreRejected env run root original reason = do
  conflicts <- withOverlayTree (aeTreeLock env) $ \tree -> restoreOverlayCandidate tree run root original
  pure $
    if null conflicts
      then (reason, False)
      else (reason <> "; prepared paths left in place: " <> T.intercalate ", " conflicts, True)

-- | Check before a gated unit publishes assets, then check again before signing.
checkGatedCandidate :: ApplyEnv -> FilePath -> Maybe OverlayCandidate -> IO (Maybe (Text, Bool))
checkGatedCandidate env root gated =
  case (aeGitOps env, gated) of
    (CandidateGitOps {goCandidateRunner = run, goRevParseHead = headAt}, Just original) ->
      pcWithRepoLock (aePublish env) (aeOverlayLock env) $ do
        result <- runExceptT $ do
          parent <- ExceptT (headAt root)
          ExceptT (validateLatestCandidate run root parent gated original)
        case result of
          Left err -> Just <$> restoreRejected env run root original err
          Right _ -> pure Nothing
    _ -> pure Nothing

-- | Result of a unit's commit and overlay push.
data CommitOutcome
  = Committed
  | -- | Publishing had halted; nothing was committed. The halting cause.
    CommitHalted Text
  | CommitFailed Text
  | CommitRejected Text Bool
  | CommitIndexFailed Text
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
  Maybe OverlayCandidate ->
  Text ->
  IO CommitOutcome
commitAndPushOverlay env overlayRoot key paths gated msg =
  pcWithRepoLock (aePublish env) (aeOverlayLock env) $ do
    let publish = aePublish env
    halted <- readIORef (pcHalted publish)
    case (halted, pcOverlayTarget publish) of
      (Just cause, _) -> pure (CommitHalted cause)
      (Nothing, Nothing) -> pure (CommitFailed "overlay publication target is missing")
      (Nothing, Just target) -> mask $ \restore -> do
        committed <- restore $ case aeGitOps env of
          CandidateGitOps {goCandidateRunner = run, goSignCandidate = sign, goRevParseHead = headAt} ->
            headAt overlayRoot >>= \case
              Left err -> pure (Left (CommitFailed err))
              Right parent -> do
                captured <- maybe (captureOverlayCandidate run overlayRoot parent paths) (pure . Right) gated
                case captured of
                  Left err -> pure (Left (CommitFailed err))
                  Right original ->
                    validateLatestCandidate run overlayRoot parent gated original >>= \case
                      Left err -> do
                        (detail, dirty) <- restoreRejected env run overlayRoot original err
                        pure (Left (CommitRejected detail dirty))
                      Right candidate ->
                        either (Left . CommitFailed) (Right . Just) <$> sign overlayRoot target candidate msg
          GitOps {goAddAndCommit = addCommit} ->
            either (Left . CommitFailed) (Right . const Nothing) <$> addCommit overlayRoot paths msg
        case committed of
          Left outcome -> pure outcome
          Right signed -> do
            atomicModifyIORef' (aeInFlight env) (\units -> (Map.delete key units, ()))
            captured <- case signed of
              Just result -> pure (Right (Right (scCommit result)))
              Nothing -> trySync (goRevParseHead (aeGitOps env) overlayRoot)
            case either (Left . T.pack . show) id captured of
              Left err -> halt ("could not capture the signed commit: " <> err)
              Right commit -> do
                inherit <- captureSpanContext (mhMetrics (aeMulti env))
                -- The push inherits the commit's execution slot and overlay lock.
                -- The submitting thread only signals readiness and joins its worker.
                withAsync (restore (inherit (push target commit))) $ \worker -> do
                  pcCommitted publish key
                  pushed <- restore (wait worker)
                  case (pushed, signed >>= scIndexError) of
                    (Committed, Just err) -> pure (CommitIndexFailed err)
                    _ -> pure pushed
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
    clean <- case (aeGitOps env, splitPackageKey key) of
      (CandidateGitOps {goPathsDirty = dirty}, Just (category, pn)) -> do
        cachePaths <- listPackageMd5CacheRelPaths overlayRoot category pn
        if null cachePaths then pure (Right False) else dirty overlayRoot cachePaths
      _ -> pure (Right False)
    case clean of
      Left err -> pure (Left err)
      Right True -> pure (Left "md5-cache contains pre-existing changes for this unit")
      Right False -> do
        cacheResult <- runPackageEgencache (aeEgencacheRunner env) overlayRoot key (Just (aeJobs env))
        pure (fmap (nubOrd . (unitPaths <>)) cacheResult)

-- | Commit message for a successful apply unit: @category/package: version@.
unitCommitMessage :: PackageKey -> Text -> Text
unitCommitMessage key verText = packageKeyText key <> ": " <> verText

-- | Prune unit commit message when extras were removed.
pruneCommitMessage :: PackageKey -> Text
pruneCommitMessage key = packageKeyText key <> ": prune obsolete ebuilds"
