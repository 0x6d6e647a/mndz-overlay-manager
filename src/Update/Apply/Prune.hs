{-# LANGUAGE OverloadedStrings #-}

-- | The shared prune unit: after a package's version units, delete the
-- non-live ebuilds outside the planned versions that the overlay keep-set
-- does not hold, gate the retained versions, and commit separately.
-- DepsAndAssets runtime-lane plans and release channels both end here.
module Update.Apply.Prune
  ( runPruneUnit,
    addPruneOutcome,
  )
where

import CLI.Progress (MultiHandle (..), mhStatus)
import Control.Monad (unless)
import Data.Containers.ListUtils (nubOrd)
import Data.IORef (atomicModifyIORef')
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Discovery (parseEbuildFileName)
import Overlay.Version (EbuildVersion, parseEbuildVersion)
import System.FilePath (takeDirectory, takeFileName, (</>))
import Update.Apply.Commit (egencacheUnitPaths, pruneCommitMessage)
import Update.Apply.Env (ApplyEnv (..))
import Update.Apply.Publish (UnitCtx (..), finishUnit, holdForStop, noPublish)
import Update.AtomClosure (committedKeepPVs, keepPVsForProvider)
import Update.Check (PackageEntry (..))
import Update.Gate (GateIdentity (..))
import Update.Git (CandidateOps (..), GitOps (..), relativeOverlayPath)
import Update.Go.Plan (isLivePackageVersion)
import Update.Held (HeldReason (..))
import Update.Leftovers (ascendingPVs, beyondKeep)
import Update.Md5Cache (listPackageMd5CacheRelPaths)
import Update.OverlayTree (listEbuildNames, removeEbuild, withOverlayTreeChecked)
import Update.Types
  ( ApplyOutcome (..),
    SuccessLine (..),
    splitPackageKey,
  )

-- | Run the prune unit for @planned@. 'Nothing' when there is nothing to
-- delete; otherwise the unit's outcome (a held or failed unit included).
-- @technique@ names the unit in its held entry. A success has one line for
-- each version removed.
runPruneUnit ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  Text ->
  [EbuildVersion] ->
  IO (Maybe ApplyOutcome)
runPruneUnit env overlayRoot entry technique planned = do
  let key = peKey entry
      mh = aeMulti env
  mhSteps mh key 0
  mhStatus mh key "checking for versions to prune"
  baseResult <- goRevParseHead (aeGitOps env) overlayRoot
  let pruneCtx removed paths = UnitCtx key GatePrune (either (const Nothing) Just baseResult) paths (pruneCommitMessage key) (map SuccessRemoval removed) (noPublish technique Nothing)
      clearPrune = atomicModifyIORef' (aeInFlight env) (\units -> (Map.delete key units, ()))
      registerPrune paths initialCache =
        atomicModifyIORef' (aeInFlight env) $ \units ->
          let hold = do
                currentCache <- case splitPackageKey key of
                  Nothing -> pure []
                  Just (cat, pn) -> listPackageMd5CacheRelPaths overlayRoot cat pn
                holdForStop env (pruneCtx [] (nubOrd (paths <> initialCache <> currentCache))) HeldInterrupted "the run was interrupted"
           in (Map.insert key hold units, ())
  pruneResult <- case baseResult of
    Left err -> pure (Left err)
    Right _ -> pruneExtras env overlayRoot entry planned registerPrune
  case pruneResult of
    Left err -> do
      clearPrune
      pure (Just (ApplyHardFail key err True False))
    Right (removed, extraPaths)
      | null removed -> pure Nothing
      | otherwise -> do
          ePaths <- egencacheUnitPaths env overlayRoot key extraPaths
          case ePaths of
            Left err -> do
              clearPrune
              pure (Just (ApplyHardFail key err True False))
            Right paths -> Just <$> finishUnit env overlayRoot (pruneCtx removed paths)

-- | Add the outcome of a package's prune unit to the other outcomes. The
-- removal lines follow the version lines of the package's last success, so
-- the package still counts once. Any prune outcome replaces the package's
-- soft skip, which calls it current.
addPruneOutcome :: ApplyOutcome -> [ApplyOutcome] -> [ApplyOutcome]
addPruneOutcome prune outcomes = case prune of
  ApplySuccess key removals paths
    | (after, ApplySuccess _ versions versionPaths : before) <- break (isSuccessOf key) (reverse outcomes) ->
        reverse before <> (ApplySuccess key (versions <> removals) (versionPaths <> paths) : reverse after)
    | otherwise -> withoutSkip key <> [prune]
  ApplyHardFail key _ _ _ -> withoutSkip key <> [prune]
  ApplySoftSkip {} -> outcomes
  where
    isSuccessOf key = \case
      ApplySuccess k _ _ -> k == key
      _ -> False
    withoutSkip key = filter (\case ApplySoftSkip k _ -> k /= key; _ -> True) outcomes

-- | Delete the package's non-live ebuilds outside @planned@ that the
-- overlay keep-set does not hold, then regenerate the Manifest. Returns the
-- deleted versions, and the overlay-relative deleted paths plus the
-- Manifest; both are empty when no ebuild was deleted.
pruneExtras ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  [EbuildVersion] ->
  ([FilePath] -> [FilePath] -> IO ()) ->
  IO (Either Text ([EbuildVersion], [FilePath]))
pruneExtras env overlayRoot entry planned registerPrune = do
  let pkgDir = takeDirectory (pePath entry)
      pn = pePN entry
      key = peKey entry
  eRemoved <-
    withOverlayTreeChecked (aeTreeLock env) $ \tree -> do
      names <- listEbuildNames tree pkgDir
      keepResult <- case goCandidate (aeGitOps env) of
        Just CandidateOps {coRunner = run} -> committedKeepPVs run overlayRoot key planned
        Nothing -> keepPVsForProvider (aeAtomClosure env) tree overlayRoot key planned
      case keepResult of
        Left err -> pure (Left err)
        Right keep -> do
          let locals =
                [ (v, pkgDir </> n)
                | n <- names,
                  Just (pkg, verStr) <- [parseEbuildFileName n],
                  T.pack pkg == pn,
                  let v = parseEbuildVersion (T.pack verStr),
                  not (isLivePackageVersion v)
                ]
              removed = beyondKeep planned keep (map fst locals)
              extras = [path | (v, path) <- locals, v `elem` removed]
          cachePaths <- case splitPackageKey key of
            Nothing -> pure []
            Just (cat, pkg) -> listPackageMd5CacheRelPaths overlayRoot cat pkg
          dirty <- case (aeGitOps env, extras) of
            (GitOps {goCandidate = Just _, goPathsDirty = check}, _ : _) -> do
              paths <- mapM (relativeOverlayPath overlayRoot) ((pkgDir </> "Manifest") : extras)
              check overlayRoot (paths <> cachePaths)
            _ -> pure (Right False)
          case dirty of
            Left err -> pure (Left err)
            Right True -> pure (Left "prune paths contain pre-existing overlay changes")
            Right False -> do
              unless (null extras) $ do
                paths <- mapM (relativeOverlayPath overlayRoot) ((pkgDir </> "Manifest") : extras)
                registerPrune paths cachePaths
              mapM_ (removeEbuild tree) extras
              let keptNames =
                    [ n
                    | n <- names,
                      ".ebuild" `T.isSuffixOf` T.pack n,
                      n `notElem` map takeFileName extras
                    ]
              pure (Right (removed, extras, keptNames))
  case eRemoved of
    Left err -> pure (Left err)
    Right (Left err) -> pure (Left err)
    Right (Right (removed, extras, keptNames)) ->
      if null extras
        then pure (Right ([], []))
        else do
          rels <- mapM (relativeOverlayPath overlayRoot) extras
          -- Manifest after deletions.
          manResult <-
            case keptNames of
              (keepName : _) -> aeEbuildRunner env key pkgDir keepName
              [] -> pure (Right ())
          case manResult of
            Left err -> pure (Left err)
            Right () -> do
              manRel <- relativeOverlayPath overlayRoot (pkgDir </> "Manifest")
              pure (Right (ascendingPVs removed, rels <> [manRel]))
