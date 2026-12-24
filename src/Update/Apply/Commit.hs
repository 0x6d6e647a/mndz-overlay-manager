{-# LANGUAGE OverloadedStrings #-}

-- | Signed overlay commit helpers under the overlay lock.
module Update.Apply.Commit
  ( signedOverlayCommit,
    prepareOverlayCandidate,
    refreshOverlayCandidate,
    rejectOverlayCandidate,
    checkGatedCandidate,
    SmokedCandidate (..),
    GatedCheck (..),
    CommitOutcome (..),
    commitAndPushOverlay,
    pushingOverlayStatus,
    egencacheUnitPaths,
    unitCommitMessage,
    pruneCommitMessage,
  )
where

import CLI.Progress (MultiHandle (..), mhStatus)
import Control.Concurrent.Async (wait, withAsync)
import Control.Exception (mask)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT)
import Data.Containers.ListUtils (nubOrd)
import Data.IORef (atomicModifyIORef', readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Metrics.Core (captureSpanContext, trySync)
import Update.Apply.Env (ApplyEnv (..), PublishControl (..))
import Update.AtomClosure (ObservableSet, firstObservableChange, validateCandidateClosure)
import Update.Git
  ( CandidateOps (..),
    GitOps (..),
    OverlayCandidate (..),
    SignedCandidate (..),
    captureOverlayCandidate,
    changedTreePaths,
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
      GitOps {goCandidate = Just CandidateOps {coRunner = run}, goRevParseHead = headAt} ->
        runExceptT $ do
          parent <- ExceptT (headAt root)
          Just <$> ExceptT (captureOverlayCandidate run root parent paths)
      GitOps {goCandidate = Nothing} -> pure (Right Nothing)

refreshOverlayCandidate :: ApplyEnv -> FilePath -> Maybe OverlayCandidate -> IO (Either Text (Maybe OverlayCandidate))
refreshOverlayCandidate env root original =
  case (aeGitOps env, original) of
    (GitOps {goCandidate = Just CandidateOps {coRunner = run}, goRevParseHead = headAt}, Just candidate) ->
      pcWithRepoLock (aePublish env) (aeOverlayLock env) $
        runExceptT $ do
          parent <- ExceptT (headAt root)
          refreshed <- ExceptT (rebaseOverlayCandidate run root parent candidate)
          ExceptT (validateCandidateClosure run root refreshed)
          pure (Just refreshed)
    _ -> pure (Right original)

rejectOverlayCandidate :: ApplyEnv -> FilePath -> Maybe OverlayCandidate -> Text -> IO (Text, Bool)
rejectOverlayCandidate env root original err =
  case (goCandidate (aeGitOps env), original) of
    (Just CandidateOps {coRunner = run}, Just candidate) ->
      pcWithRepoLock (aePublish env) (aeOverlayLock env) $
        restoreRejected env run root candidate err
    _ -> pure (err, True)

-- | A candidate that passed its gate and the packages that gate could observe.
data SmokedCandidate = SmokedCandidate
  { smCandidate :: OverlayCandidate,
    smObservable :: ObservableSet
  }
  deriving (Eq, Show)

-- | The latest candidate measured against a passed gate.
data CandidateCheck
  = CandidateCurrent OverlayCandidate
  | -- | Rebase, closure, or comparison failed.
    CandidateInvalid Text
  | -- | Closure holds but another commit changed this path, which the gate
    -- could observe.
    CandidateStale FilePath

-- | Rebase the unit onto the current parent and recheck closure. The passed
-- gate stays valid unless the latest candidate differs from the smoked one on
-- a path the gate could observe.
validateLatestCandidate :: CommandRunner -> FilePath -> Text -> Maybe SmokedCandidate -> OverlayCandidate -> IO CandidateCheck
validateLatestCandidate run root parent gated original =
  rebaseOverlayCandidate run root parent original >>= \case
    Left err -> pure (CandidateInvalid err)
    Right candidate ->
      validateCandidateClosure run root candidate >>= \case
        Left err -> pure (CandidateInvalid err)
        Right ()
          | Just smoked <- gated,
            ocTree (smCandidate smoked) /= ocTree candidate ->
              changedTreePaths run root (ocTree (smCandidate smoked)) (ocTree candidate) >>= \case
                Left err -> pure (CandidateInvalid ("could not compare the smoked candidate with the latest candidate: " <> err))
                Right changed -> pure $ maybe (CandidateCurrent candidate) CandidateStale (firstObservableChange (smObservable smoked) changed)
          | otherwise -> pure (CandidateCurrent candidate)

restoreRejected :: ApplyEnv -> CommandRunner -> FilePath -> OverlayCandidate -> Text -> IO (Text, Bool)
restoreRejected env run root original reason = do
  conflicts <- withOverlayTree (aeTreeLock env) $ \tree -> restoreOverlayCandidate tree run root original
  pure $
    if null conflicts
      then (reason, False)
      else (reason <> "; prepared paths left in place: " <> T.intercalate ", " conflicts, True)

-- | What the check before a gated unit publishes assets found.
data GatedCheck
  = -- | The passed gate still holds, or the unit has no gated candidate.
    GatedCurrent
  | -- | The first changed path the passed gate could observe. Nothing is
    -- restored.
    GatedStale FilePath
  | -- | The unit was rejected: the reason and whether its paths stayed dirty.
    GatedRejected Text Bool

-- | Check before a gated unit publishes assets, then check again before signing.
checkGatedCandidate :: ApplyEnv -> FilePath -> Maybe SmokedCandidate -> IO GatedCheck
checkGatedCandidate env root gated =
  case (aeGitOps env, gated) of
    (GitOps {goCandidate = Just CandidateOps {coRunner = run}, goRevParseHead = headAt}, Just smoked) ->
      pcWithRepoLock (aePublish env) (aeOverlayLock env) $
        headAt root >>= \case
          Left err -> reject run (smCandidate smoked) err
          Right parent ->
            validateLatestCandidate run root parent gated (smCandidate smoked) >>= \case
              CandidateInvalid err -> reject run (smCandidate smoked) err
              CandidateStale path -> pure (GatedStale path)
              CandidateCurrent _ -> pure GatedCurrent
    _ -> pure GatedCurrent
  where
    reject run original err = uncurry GatedRejected <$> restoreRejected env run root original err

-- | Result of a unit's commit and overlay push.
data CommitOutcome
  = Committed
  | -- | Publishing had halted; nothing was committed. The halting cause.
    CommitHalted Text
  | CommitFailed Text
  | CommitRejected Text Bool
  | -- | The passed gate went stale: the first changed path it could observe.
    -- The unit's changes stay in place.
    CommitStale FilePath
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
  Maybe SmokedCandidate ->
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
          GitOps {goCandidate = Just CandidateOps {coRunner = run, coSign = sign}, goRevParseHead = headAt} ->
            headAt overlayRoot >>= \case
              Left err -> pure (Left (CommitFailed err))
              Right parent -> do
                captured <- maybe (captureOverlayCandidate run overlayRoot parent paths) (pure . Right . smCandidate) gated
                case captured of
                  Left err -> pure (Left (CommitFailed err))
                  Right original ->
                    validateLatestCandidate run overlayRoot parent gated original >>= \case
                      CandidateInvalid err -> do
                        (detail, dirty) <- restoreRejected env run overlayRoot original err
                        pure (Left (CommitRejected detail dirty))
                      CandidateStale path -> pure (Left (CommitStale path))
                      CandidateCurrent candidate ->
                        either (Left . CommitFailed) (Right . Just) <$> sign overlayRoot target candidate msg
          GitOps {goCandidate = Nothing, goAddAndCommit = addCommit} ->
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
      (GitOps {goCandidate = Just _, goPathsDirty = dirty}, Just (category, pn)) -> do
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
