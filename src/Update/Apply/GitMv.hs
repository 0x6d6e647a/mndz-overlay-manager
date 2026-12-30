{-# LANGUAGE OverloadedStrings #-}

-- | GitMvAndManifest apply path and md5-cache gate before mutation.
module Update.Apply.GitMv
  ( applyChannels,
    applyChannelPlan,
    applyGitMv,
    applyGitMvWithRemote,
    applyGitMvFilesWithRemote,
    commitPendingGitMv,
    gatePendingGitMv,
    PendingGitMvCommit (..),
    requirePackageMd5Cache,
  )
where

import CLI.Progress (mhStatus)
import Control.Monad (unless, when)
import Data.Bifunctor (first)
import Data.Containers.ListUtils (nubOrd)
import Data.Foldable (for_)
import Data.List (sortBy)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Discovery (parseEbuildFileName)
import Overlay.Types (Ebuild (..))
import Overlay.Version (EbuildVersion (..), comparePV, parseEbuildVersion, prettyVersion, renderPV, renderPVNoRev, samePV)
import System.Directory (doesFileExist)
import System.FilePath (takeDirectory, takeFileName, (</>))
import Update.Apply.Commit
  ( egencacheUnitPaths,
    unitCommitMessage,
  )
import Update.Apply.Env (ApplyEnv (..), atUnitVersion)
import Update.Apply.Errors
  ( ApplyUnitError (..),
    applyUnitHardFail,
  )
import Update.Apply.Prune (addPruneOutcome, runPruneUnit)
import Update.Apply.Publish
  ( GatedUnit,
    UnitCtx (..),
    gateUnitStep,
    noPublish,
    publishAndCommitStep,
  )
import Update.Architectures (setEbuildArchitectures)
import Update.AtomClosure
  ( AtomClosureObserve (..),
    GitMvRenamePlan (..),
    awaitAtomProvider,
    committedRenamePlan,
    guardGitMvRenameAway,
    observeAtomClosure,
    observeCommittedAtomClosure,
  )
import Update.Channels
  ( ChannelLine (..),
    ChannelPlan (..),
    ChannelTarget (..),
    ChannelUnit (..),
    channelLabelText,
    newestLocalFirst,
    unitFrom,
    unitRetires,
    unitTo,
  )
import Update.Check
  ( ChannelCheck (..),
    ChannelWork (..),
    CheckError (..),
    PackageEntry (..),
    RenameWork (..),
    channelWork,
    checkChannels,
    checkErrorMessage,
    checkRename,
  )
import Update.CheckCache
  ( computeChannelsFingerprintFromDir,
    computeFingerprintFromDir,
    latestUpstream,
    storeChannelTargets,
    storeLatest,
  )
import Update.Deps.Plan (DepsPlanOps (..))
import Update.EbuildEdit (ebuildFileNameWithRev)
import Update.EbuildSelection (compareInventory)
import Update.EbuildText (inEbuild, replaceVariable, setSlotField)
import Update.Gate (GateIdentity (..))
import Update.Git (CandidateOps (..), GitOps (..), relativeOverlayPath)
import Update.Go.Plan (isLivePackageVersion)
import Update.Http (resolveGrokBotCommit)
import Update.Md5Cache (inspectPackageCache)
import Update.OverlayTree
  ( InTree,
    listEbuildNames,
    readEbuildEither,
    removeEbuild,
    renameEbuild,
    withOverlayTree,
    withOverlayTreeChecked,
    writeEbuild,
  )
import Update.OverlayWaves (regeneratingManifestStatus)
import Update.Types
  ( ApplyOutcome (..),
    Fetched (..),
    PackageKey (..),
    ReleaseChannel (..),
    SuccessLine (..),
    UpdateSource,
    outcomeIsHardFail,
    packageKeyText,
    splitPackageKey,
  )

-- | GitMv file work finished; signed overlay commit not yet created.
data PendingGitMvCommit = PendingGitMvCommit
  { pgcKey :: PackageKey,
    -- | Version of the new ebuild.
    pgcPv :: Text,
    pgcLines :: [SuccessLine],
    pgcPaths :: [FilePath],
    pgcMessage :: Text
  }
  deriving (Eq, Show)

pendingCtx :: PendingGitMvCommit -> UnitCtx
pendingCtx pending =
  UnitCtx
    { ucKey = pgcKey pending,
      ucIdentity = GatePV (pgcPv pending),
      ucBaseHead = Nothing,
      ucPaths = pgcPaths pending,
      ucMessage = pgcMessage pending,
      ucLines = pgcLines pending,
      ucTail = noPublish "GitMvAndManifest" Nothing
    }

-- | Hard-fail without mutation when package md5-cache is incomplete or mismatched.
requirePackageMd5Cache ::
  InTree ->
  FilePath ->
  PackageKey ->
  FilePath ->
  IO (Either ApplyUnitError ())
requirePackageMd5Cache tree overlayRoot key pkgDir =
  case splitPackageKey key of
    Nothing ->
      pure (Left (ApplyInvalidPackageKey (Just (packageKeyText key))))
    Just (category, pn) -> do
      inspected <- inspectPackageCache tree overlayRoot category pn pkgDir
      pure $ case inspected of
        Right () -> Right ()
        Left issue -> Left (ApplyMd5CacheGate key issue)

applyGitMv ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  UpdateSource ->
  IO ApplyOutcome
applyGitMv env overlayRoot entry src = do
  let key = peKey entry
      oldPath = pePath entry
      pkgDir = takeDirectory oldPath
      pn = pePN entry
      mh = aeMulti env
      cache = aeCheckCache env
  mhStatus mh key "fetching"
  eFp <-
    withOverlayTreeChecked (aeTreeLock env) $ \tree ->
      computeFingerprintFromDir tree src pkgDir pn
  case eFp of
    Left err -> pure $ ApplyHardFail key err False False
    Right fp -> do
      latestUpstream (aeFetcher env) cache key fp src >>= \case
        Left err -> pure (ApplyHardFail key (checkErrorMessage (FetchFailed err)) False False)
        Right remote ->
          checkRename (dpoReadEbuildRule (aeDepsPlanOps env)) entry remote >>= \case
            Left err -> pure (ApplyHardFail key err False False)
            Right Nothing -> pure (notRenamed key (peLocal entry) (ftVersion remote))
            Right (Just work) -> applyGitMvWithRemote env overlayRoot entry src work

-- | Why a package at the version @local@ is not renamed to this one.
notRenamed :: PackageKey -> EbuildVersion -> EbuildVersion -> ApplyOutcome
notRenamed key local target = case comparePV local target of
  Just GT ->
    ApplySoftSkip
      key
      ( "local version is ahead of upstream ("
          <> prettyVersion local
          <> " > "
          <> prettyVersion target
          <> ")"
      )
  Just _ -> ApplySoftSkip key "already at latest upstream version"
  Nothing ->
    ApplyHardFail
      key
      ( "incomparable versions: local="
          <> T.pack (show local)
          <> " remote="
          <> T.pack (show target)
      )
      False
      False

-- | Mutate using the work of the plan phase (skip re-fetch).
applyGitMvWithRemote ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  UpdateSource ->
  RenameWork ->
  IO ApplyOutcome
applyGitMvWithRemote env overlayRoot entry src work = do
  result <- applyGitMvFilesWithRemote env overlayRoot entry src work
  case result of
    Left outcome -> pure outcome
    Right pending ->
      gatePendingGitMv env overlayRoot pending
        >>= either pure (commitPendingGitMv env overlayRoot)

-- | Rename, @ebuild … manifest@, and package @egencache@ without committing.
--
-- 'Left' is a terminal skip/fail (or incomparable). 'Right' is emergeable
-- on disk; call 'commitPendingGitMv' for the signed overlay commit.
applyGitMvFilesWithRemote ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  UpdateSource ->
  RenameWork ->
  IO (Either ApplyOutcome PendingGitMvCommit)
applyGitMvFilesWithRemote env overlayRoot entry src work
  | compareInventory local target /= Just LT = pure (Left (notRenamed key local target))
  | otherwise = do
      -- The rename, Manifest, and their waits all write the target version.
      let unitEnv = atUnitVersion (Just (renderPV target)) env
      mhStatus (aeMulti unitEnv) key "applying"
      result <- gitMvFiles unitEnv key local work oldPath pkgDir pn overlayRoot src
      case result of
        Right pending -> do
          eFp' <-
            withOverlayTreeChecked (aeTreeLock env) $ \tree ->
              computeFingerprintFromDir tree src pkgDir pn
          case eFp' of
            Left err ->
              pure (Left (ApplyHardFail key err True False))
            Right fp' -> do
              -- Upstream's version, which has no revision.
              unless (rwWaits work) $
                storeLatest (aeCheckCache env) key fp' (withoutRevision target)
              pure (Right pending)
        Left outcome -> pure (Left outcome)
  where
    key = peKey entry
    local = peLocal entry
    target = rwTarget work
    oldPath = pePath entry
    pkgDir = takeDirectory oldPath
    pn = pePN entry
    withoutRevision = \case
      Numeric comps _ -> Numeric comps Nothing
      raw -> raw

-- | Smoke-gate finished GitMv file work. A failure holds the unit.
gatePendingGitMv ::
  ApplyEnv ->
  FilePath ->
  PendingGitMvCommit ->
  IO (Either ApplyOutcome (PendingGitMvCommit, GatedUnit))
gatePendingGitMv env overlayRoot pending =
  fmap (pending,) <$> gateUnitStep env overlayRoot (pendingCtx pending)

-- | Create and push the signed overlay commit for gated GitMv file work.
commitPendingGitMv ::
  ApplyEnv ->
  FilePath ->
  (PendingGitMvCommit, GatedUnit) ->
  IO ApplyOutcome
commitPendingGitMv env overlayRoot (pending, gated) =
  publishAndCommitStep env overlayRoot (pendingCtx pending) gated

gitMvFiles ::
  ApplyEnv ->
  PackageKey ->
  EbuildVersion ->
  RenameWork ->
  FilePath ->
  FilePath ->
  Text ->
  FilePath ->
  UpdateSource ->
  IO (Either ApplyOutcome PendingGitMvCommit)
gitMvFiles env key local work oldPath pkgDir pn overlayRoot src = do
  let gitOps = aeGitOps env
  eGate <-
    withOverlayTreeChecked (aeTreeLock env) $ \tree ->
      requirePackageMd5Cache tree overlayRoot key pkgDir
  case eGate of
    Left err ->
      pure $ Left $ ApplyHardFail key err False False
    Right (Left unitErr) ->
      pure $ Left $ applyUnitHardFail key unitErr False False
    Right (Right ()) -> do
      ebuildRel <- relativeOverlayPath overlayRoot oldPath
      let manifestAbs = pkgDir </> "Manifest"
      manRel0 <- relativeOverlayPath overlayRoot manifestAbs
      dirty' <- goPathsDirty gitOps overlayRoot [ebuildRel, manRel0]
      case dirty' of
        Left err -> pure $ Left $ ApplyHardFail key err False False
        Right True ->
          pure $ Left $ applyUnitHardFail key ApplyDirtyInvolvedPaths False False
        Right False ->
          publishGitMv env key local work oldPath pkgDir pn overlayRoot ebuildRel src Set.empty

-- | Observation plus the ebuild rename or add-keep writes, then manifest outside the lock.
publishGitMv ::
  ApplyEnv ->
  PackageKey ->
  EbuildVersion ->
  RenameWork ->
  FilePath ->
  FilePath ->
  Text ->
  FilePath ->
  FilePath ->
  UpdateSource ->
  Set PackageKey ->
  IO (Either ApplyOutcome PendingGitMvCommit)
publishGitMv env key local work oldPath pkgDir pn overlayRoot ebuildRel src waited = do
  let remote = rwTarget work
  -- Re-read the feeds at apply time so a cached version cannot choose the commit.
  eCommit <- grokBotCommitForApply env key src remote
  case eCommit of
    Left err -> pure (Left (ApplyHardFail key err False False))
    Right mCommit -> do
      let mh = aeMulti env
          newName = ebuildFileNameWithRev pn (rwTarget work)
          newPath = pkgDir </> newName
      eStep <-
        withOverlayTreeChecked (aeTreeLock env) $ \tree -> do
          existsNew <- doesFileExist newPath
          if existsNew && takeFileName oldPath /= newName
            then
              pure $
                GitMvTreePlainFail ("target ebuild already exists: " <> T.pack newName)
            else do
              eBody <- readEbuildEither tree oldPath
              case eBody of
                Left err -> pure (GitMvTreePlainFail err)
                Right body ->
                  case first (inEbuild oldPath) (prepareGrokBotBody mCommit body >>= setEbuildArchitectures (rwArchitectures work)) of
                    Left err -> pure (GitMvTreePlainFail err)
                    Right body' -> do
                      ePlan <- case goCandidate (aeGitOps env) of
                        Just CandidateOps {coRunner = run} -> committedRenamePlan run overlayRoot key local remote body'
                        Nothing -> guardGitMvRenameAway tree (aeAtomClosure env) overlayRoot key local remote
                      case ePlan of
                        Left err -> pure (GitMvTreeAtomFail err)
                        Right plan -> do
                          eObs <- case goCandidate (aeGitOps env) of
                            Just CandidateOps {coRunner = run} ->
                              observeCommittedAtomClosure run (aeAtomClosure env) overlayRoot key body' waited
                            Nothing ->
                              observeAtomClosure tree (aeAtomClosure env) overlayRoot key body' waited
                          case eObs of
                            Left err -> pure (GitMvTreeAtomFail err)
                            Right (AtomClosureRefuse msg) -> pure (GitMvTreeAtomFail msg)
                            Right (AtomClosureWait provider) -> pure (GitMvTreeWait provider)
                            Right AtomClosureSatisfied ->
                              case plan of
                                GitMvRenameNewest -> do
                                  includeOld <-
                                    if takeFileName oldPath == newName
                                      then pure False
                                      else do
                                        renameEbuild tree oldPath newPath
                                        pure True
                                  when (body' /= body) (writeEbuild tree newPath body')
                                  pure $
                                    GitMvTreeWrote
                                      GitMvWrote
                                        { gwOldRels = [ebuildRel | includeOld],
                                          gwNewName = newName,
                                          gwNewPath = newPath
                                        }
                                GitMvAddKeepPin ->
                                  case first (inEbuild oldPath) ((,) <$> setSlotField "0" body' <*> setSlotField (renderPVNoRev local) body) of
                                    Left err -> pure (GitMvTreePlainFail err)
                                    Right (newBody, pinBody) -> do
                                      writeEbuild tree newPath newBody
                                      writeEbuild tree oldPath pinBody
                                      pure $
                                        GitMvTreeWrote
                                          GitMvWrote
                                            { gwOldRels = [ebuildRel],
                                              gwNewName = newName,
                                              gwNewPath = newPath
                                            }
      case eStep of
        Left err ->
          pure $ Left $ ApplyHardFail key err True False
        Right (GitMvTreePlainFail msg) ->
          pure $ Left $ ApplyHardFail key msg False False
        Right (GitMvTreeAtomFail msg) ->
          pure $ Left $ applyUnitHardFail key (ApplyAtomClosure msg) False False
        Right (GitMvTreeWait provider) -> do
          waitedRes <- awaitAtomProvider (aeAtomClosure env) mh key provider
          case waitedRes of
            Left err ->
              pure $ Left $ applyUnitHardFail key (ApplyAtomClosure err) False False
            Right () ->
              publishGitMv
                env
                key
                local
                work
                oldPath
                pkgDir
                pn
                overlayRoot
                ebuildRel
                src
                (Set.insert provider waited)
        Right (GitMvTreeWrote wrote) ->
          finishGitMvManifest env key remote (maybe (SuccessLine local remote Nothing Nothing) SuccessArchitectures (rwChange work)) pkgDir overlayRoot wrote

-- | @Just@ commit for grok-bot-bin; @Nothing@ leaves every other GitMv body unchanged.
grokBotCommitForApply ::
  ApplyEnv ->
  PackageKey ->
  UpdateSource ->
  EbuildVersion ->
  IO (Either Text (Maybe Text))
grokBotCommitForApply env key src remote =
  case splitPackageKey key of
    Just ("dev-util", "grok-bot-bin") ->
      fmap Just <$> resolveGrokBotCommit (aeHttpLbs env) src remote
    _ -> pure (Right Nothing)

prepareGrokBotBody :: Maybe Text -> Text -> Either Text Text
prepareGrokBotBody Nothing body = Right body
prepareGrokBotBody (Just commit) body =
  replaceVariable "GROK_BOT_COMMIT" commit body

data GitMvTreeStep
  = GitMvTreeWait PackageKey
  | GitMvTreeAtomFail Text
  | GitMvTreePlainFail Text
  | GitMvTreeWrote GitMvWrote

data GitMvWrote = GitMvWrote
  { -- | Overlay-relative ebuilds the unit renamed away or deleted.
    gwOldRels :: [FilePath],
    gwNewName :: FilePath,
    gwNewPath :: FilePath
  }

-- | Manifest and package cache for written GitMv work, then the pending
-- commit @category/package: version@ with this success line.
finishGitMvManifest ::
  ApplyEnv ->
  PackageKey ->
  EbuildVersion ->
  SuccessLine ->
  FilePath ->
  FilePath ->
  GitMvWrote ->
  IO (Either ApplyOutcome PendingGitMvCommit)
finishGitMvManifest env key target line pkgDir overlayRoot wrote = do
  let mh = aeMulti env
      ebuildRun = aeEbuildRunner env key
      newName = gwNewName wrote
      newPath = gwNewPath wrote
  mhStatus mh key regeneratingManifestStatus
  manResult <- ebuildRun pkgDir newName
  case manResult of
    Left err ->
      pure $ Left $ ApplyHardFail key err True False
    Right () -> do
      newRel <- relativeOverlayPath overlayRoot newPath
      manRel <- relativeOverlayPath overlayRoot (pkgDir </> "Manifest")
      let unitPaths = gwOldRels wrote <> [newRel, manRel]
          msg = unitCommitMessage key (renderPV target)
      ePaths <- egencacheUnitPaths env overlayRoot key unitPaths
      case ePaths of
        Left err ->
          pure $ Left $ ApplyHardFail key err True False
        Right paths ->
          pure $
            Right
              PendingGitMvCommit
                { pgcKey = key,
                  pgcPv = renderPV target,
                  pgcLines = [line],
                  pgcPaths = paths,
                  pgcMessage = msg
                }

------------------------------------------------------------------------
-- Release channels
------------------------------------------------------------------------

-- | Check every channel (check cache first), then apply the plan. The
-- path @update@ takes when no plan phase ran.
applyChannels ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  [ReleaseChannel] ->
  IO [ApplyOutcome]
applyChannels env overlayRoot entry chans = do
  let key = peKey entry
  mhStatus (aeMulti env) key "fetching"
  eLocals <- withOverlayTreeChecked (aeTreeLock env) $ \tree -> packageEbuilds tree entry
  case eLocals of
    Left err -> pure [ApplyHardFail key err False False]
    Right locals -> do
      checked <- checkChannels (withOverlayTree (aeTreeLock env)) (dpoReadEbuildRule (aeDepsPlanOps env)) (aeFetcher env) (Just overlayRoot) (aeCheckCache env) entry locals chans
      case checked of
        Left err -> pure [ApplyHardFail key (checkErrorMessage err) False False]
        Right chk -> case channelWork chk of
          ChannelsCurrent -> pure [ApplySoftSkip key "already at every release channel's version"]
          ChannelsKeepFailed err -> pure [ApplyHardFail key err False False]
          ChannelsNeedWork -> applyChannelPlan env overlayRoot entry chans (chkTargets chk) (chkPlan chk) (chkUnits chk)

-- | The package's non-live ebuild records.
packageEbuilds :: InTree -> PackageEntry -> IO [Ebuild]
packageEbuilds tree entry = do
  let pkgDir = takeDirectory (pePath entry)
      pn = pePN entry
      cat = maybe "" fst (splitPackageKey (peKey entry))
  names <- listEbuildNames tree pkgDir
  pure
    [ Ebuild cat pn ver (pkgDir </> n)
    | (n, v) <- nonLiveEbuilds pn names,
      let ver = renderPV v
    ]

-- | One commit per unit in order, stopping at the first one that hard-fails
-- or is held. Once every unit has committed, leftover
-- versions go to the shared prune unit, and the channel targets are stored
-- against the package's new contents.
applyChannelPlan ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  [ReleaseChannel] ->
  [ChannelTarget] ->
  ChannelPlan ->
  [ChannelUnit] ->
  IO [ApplyOutcome]
applyChannelPlan env overlayRoot entry chans targets plan units = do
  results <- unitsUntilFail units
  let failures = [o | o@ApplyHardFail {} <- results]
      successes = [o | o@ApplySuccess {} <- results]
  if not (null failures)
    then pure (successes <> failures)
    else do
      mPrune <- runPruneUnit env overlayRoot entry "GitMvAndManifest" (cpPlanned plan)
      let outcomes = case mPrune of
            Nothing | null successes -> [ApplySoftSkip key "already at every release channel's version"]
            _ -> maybe id addPruneOutcome mPrune successes
      unless (any outcomeIsHardFail outcomes) storeTargets
      pure outcomes
  where
    key = peKey entry
    unitsUntilFail [] = pure []
    unitsUntilFail (unit : rest) = do
      -- Everything from the unit's disk wait to its commit writes one version.
      let unitEnv = atUnitVersion (Just (renderPV (unitTo unit))) env
      admitted <-
        aeWithDiskUnit unitEnv key (mhStatus (aeMulti unitEnv) key) $
          channelUnit unitEnv overlayRoot entry unit
      let r = either (\err -> ApplyHardFail key err False False) id admitted
      case r of
        ApplyHardFail {} -> pure [r]
        _ -> (r :) <$> unitsUntilFail rest
    storeTargets = do
      eFp <-
        withOverlayTreeChecked (aeTreeLock env) $ \tree ->
          computeChannelsFingerprintFromDir tree chans (takeDirectory (pePath entry)) (pePN entry)
      for_ eFp $ \fp ->
        storeChannelTargets (aeCheckCache env) key fp [(ctLabel t, ctTarget t) | t <- targets]

-- | Write, gate and commit one unit.
channelUnit :: ApplyEnv -> FilePath -> PackageEntry -> ChannelUnit -> IO ApplyOutcome
channelUnit env overlayRoot entry unit = do
  files <- channelUnitFiles env overlayRoot entry unit
  case files of
    Left outcome -> pure outcome
    Right pending ->
      gatePendingGitMv env overlayRoot pending
        >>= either pure (commitPendingGitMv env overlayRoot)

-- | Non-live ebuilds of @pn@ among directory entries, with their versions.
nonLiveEbuilds :: Text -> [FilePath] -> [(FilePath, EbuildVersion)]
nonLiveEbuilds pn names =
  [ (n, v)
  | n <- names,
    Just (pkg, verStr) <- [parseEbuildFileName n],
    T.pack pkg == pn,
    let v = parseEbuildVersion (T.pack verStr),
    not (isLivePackageVersion v)
  ]

-- | The md5-cache gate, the dirty check on the unit's involved paths, then
-- the writes: the new ebuild and, when the unit retires @FROM@, the deletion
-- of every @FROM@ ebuild. A new version is made from the newest local body, a
-- new revision from the one before it.
channelUnitFiles ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  ChannelUnit ->
  IO (Either ApplyOutcome PendingGitMvCommit)
channelUnitFiles env overlayRoot entry unit = do
  let key = peKey entry
      pkgDir = takeDirectory (pePath entry)
      pn = pePN entry
      newName = ebuildFileNameWithRev pn (unitTo unit)
  mhStatus (aeMulti env) key "applying"
  eInspect <-
    withOverlayTreeChecked (aeTreeLock env) $ \tree -> do
      gate <- requirePackageMd5Cache tree overlayRoot key pkgDir
      names <- listEbuildNames tree pkgDir
      pure (gate, names)
  case eInspect of
    Left err -> pure (Left (ApplyHardFail key err False False))
    Right (Left unitErr, _) -> pure (Left (applyUnitHardFail key unitErr False False))
    Right (Right (), names) -> do
      let ebuilds = nonLiveEbuilds pn names
          fromNames = [n | unitRetires unit, (n, v) <- ebuilds, samePV v (unitFrom unit)]
          templates = case unit of
            ChannelVersion {} -> ebuilds
            ChannelRevision {} -> filter (samePV (unitFrom unit) . snd) ebuilds
      case sortBy (\a b -> newestLocalFirst (snd a) (snd b)) templates of
        [] -> pure (Left (ApplyHardFail key "no non-live ebuild to copy" False False))
        (template, _) : _ -> do
          rels <- mapM (relativeOverlayPath overlayRoot . (pkgDir </>)) (template : newName : fromNames <> ["Manifest"])
          dirty <- goPathsDirty (aeGitOps env) overlayRoot (nubOrd rels)
          case dirty of
            Left err -> pure (Left (ApplyHardFail key err False False))
            Right True -> pure (Left (applyUnitHardFail key ApplyDirtyInvolvedPaths False False))
            Right False -> writeChannelUnit env overlayRoot entry unit template fromNames Set.empty

-- | Observation plus the writes, then the Manifest outside the lock.
writeChannelUnit ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  ChannelUnit ->
  FilePath ->
  [FilePath] ->
  Set PackageKey ->
  IO (Either ApplyOutcome PendingGitMvCommit)
writeChannelUnit env overlayRoot entry unit template fromNames waited = do
  let key = peKey entry
      pkgDir = takeDirectory (pePath entry)
      from = unitFrom unit
      to = unitTo unit
      (architectures, line) = case unit of
        ChannelVersion channel wanted -> (wanted, SuccessLine from to (Just (channelLabelText (clLabel channel))) Nothing)
        ChannelRevision change wanted -> (wanted, SuccessArchitectures change)
      newName = ebuildFileNameWithRev (pePN entry) to
      newPath = pkgDir </> newName
      session = aeAtomClosure env
  eStep <-
    withOverlayTreeChecked (aeTreeLock env) $ \tree -> do
      existsNew <- doesFileExist newPath
      if existsNew
        then pure (GitMvTreePlainFail ("target ebuild already exists: " <> T.pack newName))
        else do
          eBody <- (>>= first (inEbuild (pkgDir </> template)) . setEbuildArchitectures architectures) <$> readEbuildEither tree (pkgDir </> template)
          case eBody of
            Left err -> pure (GitMvTreePlainFail err)
            Right body -> do
              -- Retiring FROM is a rename away from it; keeping it is
              -- always safe.
              eRetire <-
                if null fromNames
                  then pure (Right False)
                  else
                    fmap (== GitMvRenameNewest) <$> case goCandidate (aeGitOps env) of
                      Just CandidateOps {coRunner = run} -> committedRenamePlan run overlayRoot key from to body
                      Nothing -> guardGitMvRenameAway tree session overlayRoot key from to
              case eRetire of
                Left err -> pure (GitMvTreeAtomFail err)
                Right retire -> do
                  eObs <- case goCandidate (aeGitOps env) of
                    Just CandidateOps {coRunner = run} ->
                      observeCommittedAtomClosure run session overlayRoot key body waited
                    Nothing ->
                      observeAtomClosure tree session overlayRoot key body waited
                  case eObs of
                    Left err -> pure (GitMvTreeAtomFail err)
                    Right (AtomClosureRefuse msg) -> pure (GitMvTreeAtomFail msg)
                    Right (AtomClosureWait provider) -> pure (GitMvTreeWait provider)
                    Right AtomClosureSatisfied -> do
                      writeEbuild tree newPath body
                      let retired = if retire then fromNames else []
                      mapM_ (removeEbuild tree . (pkgDir </>)) retired
                      oldRels <- mapM (relativeOverlayPath overlayRoot . (pkgDir </>)) retired
                      pure $
                        GitMvTreeWrote
                          GitMvWrote
                            { gwOldRels = oldRels,
                              gwNewName = newName,
                              gwNewPath = newPath
                            }
  case eStep of
    Left err -> pure (Left (ApplyHardFail key err True False))
    Right (GitMvTreePlainFail msg) -> pure (Left (ApplyHardFail key msg False False))
    Right (GitMvTreeAtomFail msg) -> pure (Left (applyUnitHardFail key (ApplyAtomClosure msg) False False))
    Right (GitMvTreeWait provider) -> do
      waitedRes <- awaitAtomProvider session (aeMulti env) key provider
      case waitedRes of
        Left err -> pure (Left (applyUnitHardFail key (ApplyAtomClosure err) False False))
        Right () -> writeChannelUnit env overlayRoot entry unit template fromNames (Set.insert provider waited)
    Right (GitMvTreeWrote wrote) ->
      finishGitMvManifest env key to line pkgDir overlayRoot wrote
