{-# LANGUAGE OverloadedStrings #-}

-- | Product Apply surface used by the executable.
--
-- Per-package helpers and materialize budgets for unit tests live in
-- 'Update.Apply.TestSupport' (not advertised as product API).
module Update.Apply
  ( applyOverlay,
    applyOverlayFromPlan,
    WavePrepare,
    ImageEnsure,
    MutateEnsure (..),
    foldExitHardFail,
    failureReason,
    OutcomeCounts (..),
    outcomeCounts,
    EbuildRunner,
    ManifestRun,
    productionEbuildRunner,
    mkEbuildRunner,
    ApplyEnv (..),
    HoldRequest (..),
    PublishControl (..),
    newPublishControl,
    -- | Exported for 'Update.Apply.TestSupport' and direct unit tests.
    applyPackagePhase1,
    -- | Exported for multi-progress terminal-handle unit tests.
    applyPackagePhase1Tracked,
    -- | Plan phase + pure builders (tests / spine).
    module Update.Apply.Plan,
  )
where

import CLI.Jobs (ReadyPool, SharedWork (..), StepPriority (..), WaitReason (..), mapConcurrentlyN, releaseFor, releaseReadyStep, resumeCleanupStep, resumeReadyStep, withPackPool, withReadyStep, withReadyStepNotifying, withSharedStep)
import CLI.Progress
  ( MultiHandle (..),
    ProgressConfig (..),
    mhStatus,
    mhWait,
    withApplyProgress,
    withMultiProgress,
  )
import Colog (logError, usingLoggerT)
import Control.Concurrent.Async (concurrently_, forConcurrently_, mapConcurrently_)
import Control.Concurrent.Chan (newChan, readChan, writeChan)
import Control.Concurrent.MVar (MVar, modifyMVar_, newEmptyMVar, newMVar, putMVar, readMVar, takeMVar, tryPutMVar, tryTakeMVar, withMVar)
import Control.Concurrent.STM (atomically, check, modifyTVar', newTVarIO, readTVar)
import Control.Exception (IOException, SomeAsyncException, SomeException, bracket_, catch, finally, mask, throwIO, try)
import Control.Monad (filterM, join, replicateM_, unless, void, when)
import Data.Containers.ListUtils (nubOrd)
import Data.Either (fromRight, partitionEithers)
import Data.Foldable (for_, traverse_)
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Traversable (for)
import Metrics.Core (Metrics (..), captureSpanContext)
import Overlay.Version (renderPV)
import System.FilePath (takeDirectory)
import Update.Apply.Env (ApplyEnv (..), EbuildRunner, HoldRequest (..), ManifestRun, PublishControl (..), atUnitVersion, mkEbuildRunner, newPublishControl, productionEbuildRunner)
import Update.Apply.GitMv
  ( PendingGitMvCommit,
    applyChannelPlan,
    applyChannels,
    applyGitMv,
    applyGitMvFilesWithRemote,
    applyGitMvWithRemote,
    commitPendingGitMv,
    gatePendingGitMv,
  )
import Update.Apply.Materialize
  ( applyDepsAndAssets,
    applyDepsAndAssetsFromPlan,
  )
import Update.Apply.Plan
import Update.Apply.Prune (addPruneOutcome, runPruneUnit)
import Update.Assets.Layout (AssetsPlan (..))
import Update.AtomClosure
  ( AtomClosureSession,
    AtomClosureTerminal (..),
    listNonLiveProviderPVs,
    mkAtomClosureSession,
    plannedRemainingFromWork,
    recordAtomClosureTerminal,
    wireAtomClosureDiskWait,
    wireAtomClosureSlots,
  )
import Update.Channels (channelRemaining)
import Update.Check (PackageEntry (..), RenameWork (..))
import Update.CheckCache (computeFingerprintFromDir, lookupLatest, storeLatest)
import Update.DiskSpace (AdmissionNode (..), copyWithDiskAdmission, diskBlockedOn, diskGateWait, reserveDistFetch, seedWithDiskAdmission, settleManifestFetch, withDiskUnit)
import Update.Gate (GateHandle (..), GateIdentity (..), md5CacheDependencies, md5CacheEntryPath)
import Update.Gate.Staging (copyStagingFile)
import Update.Git (GitOps (..))
import Update.Go.Lanes (RuntimeLanePlan (..))
import Update.Hardcoded (lookupPolicy)
import Update.Leftovers (LeftoverPlan, leftoverWork, newestOfSeveral)
import Update.Materialize (waitingOnMaterializeImage)
import Update.OverlayTree (InTree, ioExceptionMessage, readEbuildEither, withOverlayTree, withOverlayTreeChecked)
import Update.OverlayWaves
  ( AdmitSets (..),
    OverlayPlanKind (..),
    classifyAdmit,
    imageProviderDirtyMessage,
    imageProviderPaths,
    nodeGypPackageKey,
    overlayCeilingProviderForKey,
    overlayProviderCascadeMessage,
  )
import Update.Process.Docker (MaterializeDockerCfg (mdcImage))
import Update.Shutdown (beginStep, endStep, stoppingHeader, waitingText, withPressListener, withShutdownStep, withWaitReporter)
import Update.TempWorkspace (cleanupRunSuccess)
import Update.Types
  ( ApplyOutcome (..),
    PackageKey (..),
    PackagePolicy (..),
    UpdateTechnique (..),
    outcomeIsHardFail,
    packageKeyText,
  )

foldExitHardFail :: [ApplyOutcome] -> Bool
foldExitHardFail = any outcomeIsHardFail

-- | Why the run failed: each failure of the whole run (one that names no
-- package) by its message, then how many packages failed and their names,
-- each once in outcome order. 'Nothing' without a failure.
failureReason :: [ApplyOutcome] -> Maybe Text
failureReason outcomes
  | foldExitHardFail outcomes = Just (T.intercalate "\n" parts)
  | otherwise = Nothing
  where
    parts = [msg | ApplyHardFail key msg _ _ <- outcomes, isRunLevel key] <> packages
    packages = case nubOrd [packageKeyText key | ApplyHardFail key _ _ _ <- outcomes, not (isRunLevel key)] of
      [] -> []
      names -> [T.pack (show (length names)) <> (if length names == 1 then " package" else " packages") <> " failed: " <> T.intercalate ", " names]

-- | A failure of the whole run carries an empty package name.
isRunLevel :: PackageKey -> Bool
isRunLevel = T.null . packageKeyText

data OutcomeCounts = OutcomeCounts
  { ocApplied :: Int,
    ocSkipped :: Int,
    ocFailed :: Int
  }
  deriving (Eq, Show)

-- | Package outcomes by kind. A failure of the whole run is not a package.
outcomeCounts :: [ApplyOutcome] -> OutcomeCounts
outcomeCounts outcomes =
  OutcomeCounts
    { ocApplied = length [() | ApplySuccess {} <- outcomes],
      ocSkipped = length [() | ApplySoftSkip {} <- outcomes],
      ocFailed = length [() | ApplyHardFail key _ _ _ <- outcomes, not (isRunLevel key)]
    }

-- | A package reached its outcome: atom-closure waiters and gate
-- dependency waiters may proceed.
markTerminal :: ApplyEnv -> PackageKey -> AtomClosureTerminal -> IO ()
markTerminal env key term = do
  recordAtomClosureTerminal (aeAtomClosure env) key term
  ghTerminal (aeGate env) key

terminalFromApplyOutcomes :: [ApplyOutcome] -> AtomClosureTerminal
terminalFromApplyOutcomes os
  | any outcomeIsHardFail os = TerminalOverlayFail
  | otherwise = TerminalOverlayOk

-- | Legacy entry: plan+mutate per package (used by older tests).
applyOverlay ::
  ProgressConfig ->
  ApplyEnv ->
  FilePath ->
  [PackageEntry] ->
  Maybe [PackageKey] ->
  IO [ApplyOutcome]
applyOverlay pcfg env overlayRoot entries mFilter = do
  isGit <- goIsWorkTree (aeGitOps env) overlayRoot
  if not isGit
    then
      pure
        [ ApplyHardFail
            (PackageKey "")
            "overlay path is not a git work tree"
            False
            False
        ]
    else do
      let selected = case mFilter of
            Nothing -> entries
            Just keys -> [e | e <- entries, peKey e `elem` keys]
      nested <-
        withMultiProgress pcfg "Updating packages" (length selected) $ \mh ->
          let env' = env {aeMulti = mh}
           in mapConcurrentlyN
                (mhMetrics mh)
                (aeJobs env')
                (applyPackagePhase1Tracked env' overlayRoot)
                selected
      let outcomes = concat nested
      unless (any outcomeIsHardFail outcomes) $ do
        aeReleaseSigningSession env
        cleanupRunSuccess (aeTempRun env)
      pure outcomes

-- | After a provider signed commit (or apply skip), re-plan withheld consumers.
type WavePrepare =
  PackageKey ->
  [PackageKey] ->
  MultiHandle PackageKey ->
  IO [PackagePlanResult]

-- | Ensure the shared image once every image provider has settled. The set
-- names the providers that failed and left the overlay clean; ensure uses
-- their versions at @HEAD@.
type ImageEnsure = Set PackageKey -> MultiHandle PackageKey -> IO (Either Text ())

-- | Mutate-phase ensure / GitMv sequencing for bun-bin-before-docker.
data MutateEnsure = MutateEnsure
  { meFullPathKeys :: [PackageKey],
    meImageEnsure :: ImageEnsure,
    meNodeGypBootstrap :: Maybe (IO (Either Text String)),
    meImagePrerequisiteFailed :: Text -> IO (),
    -- | GitMv key whose signed commit waits until ensure finishes.
    meDelayCommit :: Maybe PackageKey,
    -- | Image providers that must settle before @docker build@: bun-bin
    -- when its gate passes, the others at their outcome. A failed provider
    -- settles once its package directory and cache match @HEAD@.
    meGateEnsureOnFiles :: [PackageKey],
    -- | Run t0 ensure even when no admitted full-path package exists.
    meRunEnsure :: Bool
  }

planKindOf :: PackagePlanResult -> OverlayPlanKind
planKindOf = \case
  PlanSoftSkip {} -> OverlayPlanSkip
  PlanHardFail {} -> OverlayPlanFail
  PlanNeedsWork {} -> OverlayPlanWork

-- | Mutate phase consuming plan results. Overlay wait-edge consumers are
-- withheld until their in-run provider reaches a non-hard-fail terminal
-- overlay outcome; they are not mutated on the start-of-run plan.
--
-- The packages of the leftover plan have their unneeded versions removed
-- once every package has its outcome. That is all a run does when leftovers
-- are its only work.
applyOverlayFromPlan ::
  ReadyPool PackageKey ->
  ProgressConfig ->
  ApplyEnv ->
  FilePath ->
  [PackageEntry] ->
  [PackagePlanResult] ->
  LeftoverPlan ->
  WavePrepare ->
  MutateEnsure ->
  IO [ApplyOutcome]
applyOverlayFromPlan pool pcfg env overlayRoot entries planResults leftovers prepare mutate = do
  isGit <- goIsWorkTree (aeGitOps env) overlayRoot
  if not isGit
    then
      pure
        [ ApplyHardFail
            (PackageKey "")
            "overlay path is not a git work tree"
            False
            False
        ]
    else do
      let kinds = [(planResultKey r, planKindOf r) | r <- planResults]
          admit = classifyAdmit overlayCeilingProviderForKey kinds
          terminalKeys = asTerminal admit
          carried =
            mapMaybe
              ( \r ->
                  if planResultKey r `elem` terminalKeys
                    then planResultToOutcome r
                    else Nothing
              )
              planResults
          byEntry = Map.fromList [(peKey e, e) | e <- entries]
          planByKey = Map.fromList [(planResultKey r, r) | r <- planResults]
          admittedWork =
            [ (e, work)
            | k <- asReady admit,
              Just (PlanNeedsWork _ work) <- [Map.lookup k planByKey],
              Just e <- [Map.lookup k byEntry]
            ]
          withheldPairs = asWithheld admit
      eSession <-
        try @IOException $
          withOverlayTree (aeTreeLock env) $ \tree ->
            mkApplyAtomClosureSession
              tree
              overlayRoot
              byEntry
              planByKey
              (map planResultKey planResults)
      case eSession of
        Left err ->
          pure
            ( carried
                <> [ ApplyHardFail
                       (PackageKey "")
                       (ioExceptionMessage err)
                       False
                       False
                   ]
            )
        Right (setupFails, session) -> do
          mWorkStarted (pcMetrics pcfg)
          let failedKeys = map fst setupFails
              setupOutcomes =
                [ ApplyHardFail k msg False False
                | (k, msg) <- setupFails
                ]
              cascadeFails =
                [ ApplyHardFail c (overlayProviderCascadeMessage p) False False
                | (c, p) <- withheldPairs,
                  p `elem` failedKeys,
                  c `notElem` failedKeys
                ]
              withheldKeep =
                [ pair
                | pair@(c, p) <- withheldPairs,
                  p `notElem` failedKeys,
                  c `notElem` failedKeys
                ]
              admittedWork' =
                [ item
                | item@(e, _) <- admittedWork,
                  peKey e `notElem` failedKeys
                ]
              (readyWork, ensureWork) =
                partitionEnsure (meFullPathKeys mutate) admittedWork'
              panelTotal = length admittedWork' + length withheldKeep
              withheldSet = Map.fromList withheldKeep
              envSess = env {aeAtomClosure = Just session}
              settled = carried <> setupOutcomes <> cascadeFails
              removals =
                [ e
                | k <- Map.keys leftovers,
                  not (packageFailed settled k),
                  Just e <- [Map.lookup k byEntry]
                ]
          (nested, pruned) <-
            if panelTotal <= 0 && not (meRunEnsure mutate) && Set.null (leftoverWork leftovers)
              then pure ([], [])
              else withApplyProgress pool pcfg panelTotal $ \mh -> do
                for_ readyWork $ \(e, _) ->
                  mhWait mh (peKey e) "waiting for an execution slot"
                for_ withheldKeep $ \(consumer, provider) ->
                  mhWait mh consumer ("waiting on " <> packageKeyText provider)
                for_ ensureWork $ \(e, _) ->
                  mhWait mh (peKey e) waitingOnMaterializeImage
                let env' = envSess {aeMulti = mh}
                    ensureOnly = panelTotal <= 0
                -- No admitted or withheld rows: still run t0 ensure.
                when (ensureOnly && meRunEnsure mutate && isNothing (meNodeGypBootstrap mutate)) $
                  void (withReadyStep pool Nothing UnlocksWork (meImageEnsure mutate Set.empty mh))
                if ensureOnly && null removals
                  then pure ([], [])
                  else do
                    let sd = aeShutdown env'
                    stopping <- newIORef Nothing
                    -- Rows show the stop before the pool is cancelled: the
                    -- first press reaches this listener before it
                    -- interrupts the run.
                    let onPress n = do
                          when (n == 1) $ do
                            mhStopRows mh
                            sid <- beginStep sd "stopping package work"
                            writeIORef stopping (Just sid)
                          mhStopping mh (Just (stoppingHeader n))
                    -- While the panel draws, the waiting-on report is in
                    -- its header.
                    withWaitReporter sd (mhWaitingOn mh . fmap waitingText) . withPressListener sd onPress $
                      runAdmitPool
                        pool
                        env'
                        overlayRoot
                        readyWork
                        ensureWork
                        (if ensureOnly then mutate {meGateEnsureOnFiles = [], meRunEnsure = False} else mutate)
                        withheldSet
                        byEntry
                        prepare
                        removals
                        `catch` \(e :: SomeAsyncException) -> do
                          -- The pool's workers have stopped.
                          readIORef stopping >>= traverse_ (endStep sd)
                          mhStopRows mh
                          holdInterrupted (logHeld pcfg) env'
                          throwIO e
          let outcomes = foldl' (flip addPruneOutcome) (settled <> nested) pruned
          unless (any outcomeIsHardFail outcomes) $ do
            aeReleaseSigningSession env
            cleanupRunSuccess (aeTempRun env)
          pure outcomes

-- | After an interrupt: hold every unit still in flight (its gated
-- container was removed when its worker was cancelled, unless a second
-- press skipped that). Each row shows @holding@, then a retained @held@
-- row. A second press does not interrupt the holds; only the third press,
-- which quits at once, leaves units unheld for the dirty preflight. Each
-- unit's message goes to @report@, which defers it until the panel clears.
holdInterrupted :: (Text -> IO ()) -> ApplyEnv -> IO ()
holdInterrupted report env = do
  inFlight <- Map.toList <$> readIORef (aeInFlight env)
  for_ inFlight $ \(key, hold) -> do
    mhHolding (aeMulti env) key
    r <- withShutdownStep (aeShutdown env) ("holding " <> packageKeyText key) (try @SomeException hold)
    let (row, message) = case r of
          Right (ApplyHardFail _ msg _ _) -> ("held: interrupted", msg)
          Right _ -> ("held: interrupted", "interrupted")
          Left err -> ("interrupted; could not hold", "interrupted; could not hold: " <> T.pack (show err))
    mhFail (aeMulti env) key row
    report (packageKeyText key <> ": " <> message)

-- | An interrupted unit's message, through the logger: held until the
-- activity panel clears, or written at once without a panel.
logHeld :: ProgressConfig -> Text -> IO ()
logHeld pcfg = usingLoggerT (pcLogger pcfg) . logError

partitionEnsure ::
  [PackageKey] ->
  [(PackageEntry, PlannedWork)] ->
  ( [(PackageEntry, PlannedWork)],
    [(PackageEntry, PlannedWork)]
  )
partitionEnsure fullKeys items =
  let isFull e = peKey e `elem` fullKeys
   in ( [it | it@(e, _) <- items, not (isFull e)],
        [it | it@(e, _) <- items, isFull e]
      )

mkApplyAtomClosureSession ::
  InTree ->
  FilePath ->
  Map PackageKey PackageEntry ->
  Map PackageKey PackagePlanResult ->
  [PackageKey] ->
  IO ([(PackageKey, Text)], AtomClosureSession)
mkApplyAtomClosureSession tree overlayRoot byEntry planByKey selectedKeys = do
  remainingPairs <- mapM remainingOne selectedKeys
  let (fails, oks) = partitionEithers remainingPairs
      remaining = Map.fromList oks
      selected = Set.fromList selectedKeys
      prefilled =
        Map.fromList $
          mapMaybe prefill (Map.elems planByKey)
            <> map (\(k, _) -> (k, TerminalOverlayFail)) fails
  session <- mkAtomClosureSession remaining selected prefilled
  pure (fails, session)
  where
    prefill = \case
      PlanSoftSkip k _ -> Just (k, TerminalOverlayOk)
      PlanHardFail k _ -> Just (k, TerminalOverlayFail)
      PlanNeedsWork {} -> Nothing
    remainingOne k = do
      ePvs <-
        case Map.lookup k planByKey of
          Just (PlanNeedsWork _ work)
            | Just e <- Map.lookup k byEntry ->
                plannedRemainingFromWork
                  tree
                  overlayRoot
                  k
                  (peLocal e)
                  (workShape work)
          _ -> listNonLiveProviderPVs tree overlayRoot k
      pure $ case ePvs of
        Left err -> Left (k, err)
        Right pvs -> Right (k, pvs)
    workShape = \case
      PlannedGitMv work -> Right (rwTarget work)
      -- A rebuild adds and removes no version.
      PlannedDeps DepsWork {pdAssets = AssetsPlan {aplRebuild = True}, pdLocalPVs = locals} -> Left locals
      PlannedDeps DepsWork {pdPlan = plan} -> Left (glpUniquePVs plan)
      PlannedChannels ChannelsWork {pchPlan = plan, pchUnits = units, pchLocalPVs = locals} -> Left (channelRemaining plan units locals)

data AdmissionWork
  = RunPackage PackageEntry PlannedWork
  | SettleConsumers PackageKey [PackageKey] Bool
  | StopWorker

-- | How an image provider's unit ended, as far as the final image is
-- concerned.
data ProviderSettled
  = -- | bun-bin's gate passed, or the provider reached a non-failing outcome.
    ProviderOk
  | -- | Failed, and its package directory and cache match @HEAD@.
    ProviderFailedClean
  | -- | Failed, and these pathspecs differ from @HEAD@.
    ProviderFailedDirty [FilePath]
  deriving (Eq, Show)

-- | What the final image's providers came to once they all settled, or once
-- the first one left changes behind.
data ImagePrerequisites
  = -- | Every provider settled; these failed cleanly.
    PrerequisitesReady (Set PackageKey)
  | -- | This provider failed and left these pathspecs changed.
    PrerequisiteDirty PackageKey [FilePath]

runAdmitPool ::
  ReadyPool PackageKey ->
  ApplyEnv ->
  FilePath ->
  [(PackageEntry, PlannedWork)] ->
  [(PackageEntry, PlannedWork)] ->
  MutateEnsure ->
  Map PackageKey PackageKey ->
  Map PackageKey PackageEntry ->
  WavePrepare ->
  -- | Packages whose leftovers to remove once every package has its outcome.
  [PackageEntry] ->
  IO ([ApplyOutcome], [ApplyOutcome])
runAdmitPool pool baseEnv overlayRoot readyWork ensureWork mutate withheld0 byEntry prepare removals = do
  let mh = aeMulti baseEnv
      panelCount = length readyWork + length ensureWork + Map.size withheld0
      delayKey = meDelayCommit mutate
      gateKeys = meGateEnsureOnFiles mutate
      isGitMvWork = \case
        PlannedGitMv {} -> True
        _ -> False
      delayInReady =
        maybe
          False
          (\k -> any (\(e, w) -> peKey e == k && isGitMvWork w) readyWork)
          delayKey
      isFileGateWork key work =
        key `elem` gateKeys && not (delayKey == Just key && isGitMvWork work)
      -- Gate keys whose file work the final ensure still waits on.
      pendingGates0 =
        Set.fromList
          [ k
          | k <- gateKeys,
            any (\(e, _) -> peKey e == k) readyWork
          ]
      -- Gate keys that were not admitted to run failed during setup, before
      -- they changed anything (node-gyp's atom closure, for one).
      missingGates =
        [ k
        | k <- gateKeys,
          all ((/= k) . peKey . fst) readyWork
        ]
  chan <- newChan
  withheldRef <- newIORef withheld0
  knownProviders <-
    withOverlayTree (aeTreeLock baseEnv) $ \tree ->
      Set.fromList . concat
        <$> traverse
          ( \(entry, _) -> case md5CacheEntryPath overlayRoot (peKey entry) (renderPV (peLocal entry)) of
              Nothing -> pure []
              Just path -> either (const []) md5CacheDependencies <$> readEbuildEither tree path
          )
          (readyWork <> ensureWork)
  let committedKeys = Set.fromList [peKey entry | (entry, PlannedGitMv {}) <- readyWork]
      priority key
        | key `elem` gateKeys || key `elem` Map.elems withheld0 || Set.member key knownProviders = UnlocksWork
        | otherwise = OrdinaryStep
      publish = aePublish baseEnv
      blockOn edges = for_ (aeDiskAdmission baseEnv) (`diskBlockedOn` edges)
      env =
        baseEnv
          { aeStageCopy = \key status ->
              case aeDiskAdmission baseEnv of
                Nothing -> copyStagingFile
                Just admission -> copyWithDiskAdmission admission key status outsideSlot copyStagingFile,
            aeSeedDistfiles = \key status paths ->
              case aeDiskAdmission baseEnv of
                Nothing -> aeSeedDistfiles baseEnv key status paths
                Just admission ->
                  seedWithDiskAdmission admission key status outsideSlot (aeSeedDistfiles baseEnv key status) paths,
            aeReserveDistFetch = \key status paths ->
              case aeDiskAdmission baseEnv of
                Nothing -> pure (Right ())
                Just admission -> reserveDistFetch admission key status outsideSlot paths,
            aeWithDiskUnit = \key status action ->
              case aeDiskAdmission baseEnv of
                Nothing -> Right <$> action
                Just admission -> withDiskUnit admission key status outsideSlot action,
            -- Every manifest run ends the unit's fetch reservation, however
            -- the run ends; its bytes are then in live free space.
            aeEbuildRunner = \key pkgDir name ->
              case aeDiskAdmission baseEnv of
                Nothing -> aeEbuildRunner baseEnv key pkgDir name
                Just admission -> settleManifestFetch admission key (aeEbuildRunner baseEnv key pkgDir name),
            aePublish =
              publish
                { pcWithRepoLock = withRepoLock,
                  pcCommitted = \key -> when (Set.member key committedKeys) $ do
                    markTerminal baseEnv key TerminalOverlayOk
                    queueConsumers key False
                }
          }
      queueConsumers key failed = do
        waiting <- atomicModifyIORef' withheldRef $ \pending ->
          let (ready, rest) = Map.partition (== key) pending
           in (rest, Map.keys ready)
        unless (null waiting) $ do
          unless failed $ for_ waiting $ \consumer ->
            mhWait mh consumer ("waiting for preparation after " <> packageKeyText key)
          blockOn [(NodePackage consumer, Set.empty) | consumer <- waiting]
          writeChan chan (SettleConsumers key waiting failed)
      outsideSlot action = mask $ \restore -> do
        releaseFor pool DiskSpace
        restore action
        resumeReadyStep pool
      -- Only take a lock while owning an execution slot. A contended
      -- writer sleeps outside the slot and retries after the lock opens.
      withRepoLock :: MVar () -> IO a -> IO a
      withRepoLock lock action = mask $ \restore ->
        let acquire =
              tryTakeMVar lock >>= \case
                Just () -> restore action `finally` putMVar lock ()
                Nothing -> do
                  bracket_ (releaseFor pool RepositoryLock) (resumeReadyStep pool) (restore (readMVar lock))
                  acquire
         in acquire
  case aeAtomClosure env of
    Just session -> do
      wireAtomClosureSlots session (releaseReadyStep pool) (resumeReadyStep pool)
      for_ (aeDiskAdmission env) $ \admission ->
        wireAtomClosureDiskWait session (diskGateWait admission)
    Nothing -> pure ()
  ghWireSlots (aeGate env) (\identity -> releaseFor pool (if identity == GatePrune then PruneGate else GatePrerequisite)) (resumeCleanupStep pool)
  for_ (aeDiskAdmission env) $ \admission ->
    ghWireDiskWait (aeGate env) (diskGateWait admission)
  remaining <- newIORef panelCount
  outcomesRef <- newIORef ([] :: [ApplyOutcome])
  imageReady <- newEmptyMVar
  pendingVar <- newEmptyMVar
  -- A failed provider counts as settled only when its own paths match
  -- HEAD. Checked under the overlay lock once its unit has returned, so
  -- no hold or commit is part way through. A failed check counts as dirty.
  let checkProviderClean key =
        withMVar (aeOverlayLock baseEnv) $ \() -> do
          dirty <-
            filterM
              (\path -> fromRight True <$> goPathsDirty (aeGitOps baseEnv) overlayRoot [path])
              (imageProviderPaths key)
          pure (if null dirty then ProviderFailedClean else ProviderFailedDirty dirty)
  missingSettled <- traverse (\k -> (k,) <$> checkProviderClean k) missingGates
  let missingDirty = [(k, paths) | (k, ProviderFailedDirty paths) <- missingSettled]
      missingClean = Set.fromList [k | (k, ProviderFailedClean) <- missingSettled]
      pendingStart = if null missingDirty then pendingGates0 else Set.empty
  -- Guards the pending set, the cleanly failed providers and the image's
  -- registered blockers together, so a late write cannot leave a settled
  -- provider blocking the image.
  pendingGates <- newMVar (pendingStart, missingClean)
  case missingDirty of
    (k, paths) : _ -> putMVar imageReady (PrerequisiteDirty k paths)
    [] -> when (Set.null pendingGates0) (putMVar imageReady (PrerequisitesReady missingClean))
  let blockImageOn gateKeysLeft = blockOn [(NodeImage, Set.map NodePackage gateKeysLeft)]
      releaseImageWaiters = blockOn [(NodePackage (peKey e), Set.empty) | (e, _) <- ensureWork]
  -- Disk admission must know what withholds each package before any
  -- worker asks for space.
  blockOn $
    [(NodePackage (peKey e), Set.singleton NodeImage) | (e, _) <- ensureWork]
      <> [(NodeImage, Set.map NodePackage pendingStart)]
      <> [(NodePackage consumer, Set.singleton (NodePackage provider)) | (consumer, provider) <- Map.toList withheld0]
  let initialReady = sortOn (priority . peKey . fst) readyWork
  initialProviders <-
    newTVarIO (Set.fromList [peKey entry | (entry, _) <- initialReady, priority (peKey entry) == UnlocksWork])
  for_ initialReady $ \(entry, work) -> writeChan chan (RunPackage entry work)
  let finishOne = do
        n <- atomicModifyIORef' remaining (\x -> let x' = x - 1 in (x', x'))
        when (n == 0) $
          replicateM_ panelCount (writeChan chan StopWorker)
      recordOutcomes os =
        atomicModifyIORef' outcomesRef (\acc -> (acc <> os, ()))
      cascade provider consumers = do
        let msg = overlayProviderCascadeMessage provider
        for_ consumers $ \c -> do
          mhFail mh c msg
          recordOutcomes [ApplyHardFail c msg False False]
          markTerminal env c TerminalOverlayFail
          finishOne
      admitResults provider consumers results = do
        let byPlan = Map.fromList [(planResultKey r, r) | r <- results]
        for_ consumers $ \c ->
          case Map.lookup c byPlan of
            Just (PlanNeedsWork _ work)
              | Just e <- Map.lookup c byEntry ->
                  writeChan chan (RunPackage e work)
            Just (PlanSoftSkip _ reason) -> do
              mhSkip mh c reason
              recordOutcomes [ApplySoftSkip c reason]
              markTerminal env c TerminalOverlayOk
              finishOne
            Just (PlanHardFail _ msg) -> do
              mhFail mh c msg
              recordOutcomes [ApplyHardFail c msg False False]
              markTerminal env c TerminalOverlayFail
              finishOne
            _ -> cascade provider [c]
      handleDone key outs = do
        recordOutcomes outs
        markTerminal env key (terminalFromApplyOutcomes outs)
        queueConsumers key (any outcomeIsHardFail outs)
        finishOne
      failEnsureWork err = do
        releaseImageWaiters
        for_ ensureWork $ \(e, _) -> do
          let k = peKey e
          mhFail mh k err
          recordOutcomes [ApplyHardFail k err False False]
          markTerminal env k TerminalOverlayFail
          finishOne
      delayedGitMv key work =
        delayKey == Just key && isGitMvWork work
      gatedFileWork = isFileGateWork
      -- A provider that left changes settles the image as failed for good,
      -- and the image stops waiting on every provider. Any other
      -- settlement shrinks the image's blockers by one; the image is
      -- released when none are left. A provider settles once.
      settleProvider key settled = modifyMVar_ pendingGates $ \(pending, failed) ->
        if not (Set.member key pending)
          then pure (pending, failed)
          else case settled of
            ProviderFailedDirty paths -> do
              blockImageOn Set.empty
              void (tryPutMVar imageReady (PrerequisiteDirty key paths))
              pure (Set.empty, failed)
            _ -> do
              let rest = Set.delete key pending
                  failed' = if settled == ProviderFailedClean then Set.insert key failed else failed
              blockImageOn rest
              when (Set.null rest) $ void (tryPutMVar imageReady (PrerequisitesReady failed'))
              pure (rest, failed')
      settleFailedProvider key = checkProviderClean key >>= settleProvider key
      -- No unit starts once publishing halted or the gate's
      -- prerequisites failed.
      startStep :: PackageKey -> IO a -> IO (Either ApplyOutcome a)
      startStep key action = do
        -- Dequeuing comes before the STM grant. Let initial providers
        -- register before an ordinary worker can race ahead of them.
        when (priority key == OrdinaryStep) $
          atomically (readTVar initialProviders >>= check . Set.null)
        withReadyStepNotifying pool (Just key) (priority key) (modifyTVar' initialProviders (Set.delete key)) $
          pcStopStarting (aePublish env) >>= \case
            Just reason -> pure (Left (ApplyHardFail key reason False False))
            Nothing -> Right <$> action
      applyWithImage entry work
        | peKey entry == nodeGypPackageKey,
          Just ensureBootstrap <- meNodeGypBootstrap mutate = do
            mhWait mh nodeGypPackageKey "ensuring node-gyp bootstrap image"
            ensureBootstrap >>= \case
              Left err -> do
                let failure = ApplyHardFail nodeGypPackageKey err False False
                presentApplyChrome mh nodeGypPackageKey [failure]
                pure [failure]
              Right tag ->
                let docker = fmap (\(cfg, runner) -> (cfg {mdcImage = tag}, runner)) (aeMaterializeDocker env)
                 in applyNeedsWorkTracked env {aeMaterializeDocker = docker} overlayRoot entry work
        | otherwise = applyNeedsWorkTracked env overlayRoot entry work
      worker =
        readChan chan >>= \case
          StopWorker -> pure ()
          SettleConsumers provider consumers failed -> do
            if failed
              then cascade provider consumers
              else do
                results <-
                  withSharedStep pool (PreparingConsumers provider) UnlocksWork $
                    pcStopStarting (aePublish env) >>= \case
                      Just cause -> pure [PlanHardFail consumer cause | consumer <- consumers]
                      Nothing -> prepare provider consumers mh
                admitResults provider consumers results
            worker
          RunPackage entry work -> do
            let key = peKey entry
            if delayedGitMv key work
              then do
                started <-
                  startStep key $
                    do
                      let unitEnv = atUnitVersion (workVersion work) env
                      files <- aeWithDiskUnit unitEnv key (mhStatus (aeMulti unitEnv) key) (runDelayedGitMvFiles unitEnv overlayRoot entry work)
                      case either (Left . (\err -> ApplyHardFail key err False False)) id files of
                        Left outcome -> pure (Left outcome)
                        Right pending -> do
                          gateOutcome <- gatePendingGitMv env overlayRoot pending
                          for_ gateOutcome $ \_ -> do
                            -- The image may now build from this version. Leave the
                            -- image's blockers before the commit waits on it, so the
                            -- two never wait on each other.
                            when (key `elem` gateKeys) (settleProvider key ProviderOk)
                            blockOn [(NodePackage key, Set.singleton NodeImage)]
                          pure (Right gateOutcome)
                case join started of
                  Left outcome -> do
                    presentApplyChrome mh key [outcome]
                    when (key `elem` gateKeys) (settleFailedProvider key)
                    putMVar pendingVar Nothing
                    handleDone key [outcome]
                  Right gateResult -> do
                    -- A failed gate is held now and presented after ensure.
                    case gateResult of
                      Left _ -> do
                        when (key `elem` gateKeys) (settleFailedProvider key)
                        blockOn [(NodePackage key, Set.singleton NodeImage)]
                      Right _ -> pure ()
                    mhWait mh key waitingOnMaterializeImage
                    putMVar pendingVar (Just gateResult)
              else do
                started <- startStep key (applyWithImage entry work)
                outs <- case started of
                  Left stopped -> presentApplyChrome mh key [stopped] >> pure [stopped]
                  Right results -> pure results
                when (gatedFileWork key work) $
                  if any outcomeIsHardFail outs
                    then settleFailedProvider key
                    else settleProvider key ProviderOk
                handleDone key outs
            worker
      gated = not (null gateKeys)
      finishDelayedCommit =
        for_ (meDelayCommit mutate) $ \bunKey ->
          when delayInReady $ do
            pending <- takeMVar pendingVar
            for_ pending $ \gateResult -> do
              blockOn [(NodePackage bunKey, Set.empty)]
              out <- either pure (withReadyStep pool (Just bunKey) UnlocksWork . commitPendingGitMv env overlayRoot) gateResult
              presentApplyChrome mh bunKey [out]
              handleDone bunKey [out]
      runEnsure = do
        prerequisites <-
          if gated
            then takeMVar imageReady
            else pure (PrerequisitesReady Set.empty)
        case prerequisites of
          PrerequisiteDirty provider paths -> do
            let err = imageProviderDirtyMessage provider paths
            meImagePrerequisiteFailed mutate err
            when (meRunEnsure mutate || not (null ensureWork)) $
              failEnsureWork err
            finishDelayedCommit
          PrerequisitesReady failedProviders -> do
            result <-
              if meRunEnsure mutate || not (null ensureWork)
                then withReadyStep pool Nothing UnlocksWork (meImageEnsure mutate failedProviders mh)
                else pure (Right ())
            finishDelayedCommit
            case result of
              Left err -> failEnsureWork err
              Right () -> do
                releaseImageWaiters
                for_ ensureWork $ \(entry, _) -> mhWait mh (peKey entry) "waiting for an execution slot"
                for_ ensureWork $ \(entry, work) -> writeChan chan (RunPackage entry work)
  inherit <- captureSpanContext (mhMetrics mh)
  -- An exception on either side cancels the other and reaches the caller,
  -- so a dead ensure thread cannot leave the workers waiting.
  withPackPool (aePackSlot baseEnv) pool $ do
    concurrently_
      (inherit runEnsure)
      (mapConcurrently_ (const (inherit worker)) [1 .. panelCount])
    outcomes <- readIORef outcomesRef
    -- The last step: every package has its outcome, so what the overlay
    -- needs is settled, and the slots and locks are still connected.
    prunedRef <- newIORef []
    forConcurrently_ [e | e <- removals, not (packageFailed outcomes (peKey e))] $ \entry ->
      inherit . withReadyStep pool (Just (peKey entry)) OrdinaryStep $
        pcStopStarting (aePublish env) >>= \case
          Just _ -> pure ()
          Nothing -> do
            pruned <- removeLeftovers env overlayRoot entry
            for_ pruned $ \outcome -> atomicModifyIORef' prunedRef (\acc -> (acc <> [outcome], ()))
    (outcomes,) <$> readIORef prunedRef

packageFailed :: [ApplyOutcome] -> PackageKey -> Bool
packageFailed outcomes key = key `elem` [k | ApplyHardFail k _ _ _ <- outcomes]

-- | Remove the versions of a package that nothing needs any more, judged by
-- the overlay as it is now, in one prune unit. 'Nothing' when there is none.
removeLeftovers :: ApplyEnv -> FilePath -> PackageEntry -> IO (Maybe ApplyOutcome)
removeLeftovers env overlayRoot entry = do
  present <- withOverlayTreeChecked (aeTreeLock env) $ \tree -> listNonLiveProviderPVs tree overlayRoot key
  case join present >>= newestOfSeveral of
    Left err -> failed err
    Right Nothing -> pure Nothing
    Right (Just newest) -> do
      mhReopen mh key
      latest <- fingerprint >>= traverse (lookupLatest cache key)
      outcome <- runPruneUnit env overlayRoot entry "GitMvAndManifest" [newest]
      case outcome of
        Just (ApplyHardFail _ msg _ _) -> mhFail mh key msg
        _ -> mhSuccess mh key
      case (outcome, join latest) of
        (Just ApplySuccess {}, Just remote) -> fingerprint >>= traverse_ (\fp -> storeLatest cache key fp remote)
        _ -> pure ()
      pure outcome
  where
    key = peKey entry
    mh = aeMulti env
    cache = aeCheckCache env
    failed err = do
      mhReopen mh key
      mhFail mh key err
      pure (Just (ApplyHardFail key err False False))
    -- The check cache knows upstream's latest version by the contents of the
    -- package directory.
    fingerprint =
      fmap join . for (lookupPolicy key) $ \policy ->
        either (const Nothing) Just
          <$> withOverlayTreeChecked
            (aeTreeLock env)
            (\tree -> computeFingerprintFromDir tree (policySource policy) (takeDirectory (pePath entry)) (pePN entry))

runDelayedGitMvFiles ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  PlannedWork ->
  IO (Either ApplyOutcome PendingGitMvCommit)
runDelayedGitMvFiles env overlayRoot entry work = do
  let key = peKey entry
      mh = aeMulti env
  mhStart mh key
  case work of
    PlannedGitMv rename ->
      case lookupPolicy key of
        Just policy ->
          applyGitMvFilesWithRemote
            env
            overlayRoot
            entry
            (policySource policy)
            rename
        Nothing ->
          pure $ Left $ ApplySoftSkip key "no hardcoded policy for package"
    _ ->
      pure $
        Left $
          ApplyHardFail key "internal: delayed commit is GitMv-only" False False

-- | The one ebuild version that planned work writes, when it writes one.
workVersion :: PlannedWork -> Maybe Text
workVersion = \case
  PlannedGitMv work -> Just (renderPV (rwTarget work))
  PlannedDeps {} -> Nothing
  -- One version per channel unit, set by the unit itself.
  PlannedChannels {} -> Nothing

presentApplyChrome :: MultiHandle PackageKey -> PackageKey -> [ApplyOutcome] -> IO ()
presentApplyChrome mh key outcomes =
  case outcomes of
    [] -> mhSuccess mh key
    _ ->
      if any outcomeIsHardFail outcomes
        then
          let msg = case [m | ApplyHardFail _ m _ _ <- outcomes] of
                (m : _) -> m
                [] -> "hard fail"
           in mhFail mh key msg
        else
          if all isSoft outcomes
            then
              let reason = case [r | ApplySoftSkip _ r <- outcomes] of
                    (r : _) -> r
                    [] -> "skipped"
               in mhSkip mh key reason
            else mhSuccess mh key
  where
    isSoft ApplySoftSkip {} = True
    isSoft _ = False

applyNeedsWorkTracked ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  PlannedWork ->
  IO [ApplyOutcome]
applyNeedsWorkTracked env overlayRoot entry work = do
  let key = peKey entry
      mh = aeMulti env
  mhStart mh key
  outcomes <- applyNeedsWork env overlayRoot entry work
  case outcomes of
    [] -> mhSuccess mh key
    _ ->
      if any outcomeIsHardFail outcomes
        then
          let msg = case [m | ApplyHardFail _ m _ _ <- outcomes] of
                (m : _) -> m
                [] -> "hard fail"
           in mhFail mh key msg
        else
          if all isSoft outcomes
            then
              let reason = case [r | ApplySoftSkip _ r <- outcomes] of
                    (r : _) -> r
                    [] -> "skipped"
               in mhSkip mh key reason
            else mhSuccess mh key
  pure outcomes
  where
    isSoft ApplySoftSkip {} = True
    isSoft _ = False

applyNeedsWork ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  PlannedWork ->
  IO [ApplyOutcome]
applyNeedsWork env overlayRoot entry = \case
  PlannedGitMv work ->
    case lookupPolicy key of
      Just policy -> do
        let unitEnv = atUnitVersion (workVersion (PlannedGitMv work)) env
        result <-
          aeWithDiskUnit unitEnv key (mhStatus (aeMulti unitEnv) key) $
            applyGitMvWithRemote unitEnv overlayRoot entry (policySource policy) work
        pure [either (\err -> ApplyHardFail key err False False) id result]
      Nothing ->
        pure [ApplySoftSkip key "no hardcoded policy for package"]
  PlannedChannels ChannelsWork {pchTargets = targets, pchPlan = plan, pchUnits = units} ->
    case lookupPolicy key of
      Just policy -> applyChannelPlan env overlayRoot entry (policyChannels policy) targets plan units
      Nothing -> pure [ApplySoftSkip key "no hardcoded policy for package"]
  PlannedDeps work -> do
    outcomes <- applyDepsAndAssetsFromPlan env overlayRoot entry work 0
    pure (outcomes <> [ApplyHardFail key why False False | (_, why) <- pdRefused work])
  where
    key = peKey entry

applyPackagePhase1Tracked ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  IO [ApplyOutcome]
applyPackagePhase1Tracked env overlayRoot entry = do
  let key = peKey entry
      mh = aeMulti env
  mhStart mh key
  outcomes <- applyPackagePhase1 env overlayRoot entry
  markTerminal env key (terminalFromApplyOutcomes outcomes)
  case outcomes of
    [] -> mhSuccess mh key
    _ ->
      if any outcomeIsHardFail outcomes
        then
          let msg = case [m | ApplyHardFail _ m _ _ <- outcomes] of
                (m : _) -> m
                [] -> "hard fail"
           in mhFail mh key msg
        else
          if all isSoft outcomes
            then
              let reason = case [r | ApplySoftSkip _ r <- outcomes] of
                    (r : _) -> r
                    [] -> "skipped"
               in mhSkip mh key reason
            else mhSuccess mh key
  pure outcomes
  where
    isSoft ApplySoftSkip {} = True
    isSoft _ = False

applyPackagePhase1 ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  IO [ApplyOutcome]
applyPackagePhase1 env overlayRoot entry =
  case lookupPolicy (peKey entry) of
    Nothing ->
      pure [ApplySoftSkip (peKey entry) "no hardcoded policy for package"]
    Just policy ->
      case policyTechnique policy of
        Unsupported reason ->
          pure
            [ ApplySoftSkip
                (peKey entry)
                ("unsupported update technique: " <> reason)
            ]
        GitMvAndManifest
          | chans@(_ : _) <- policyChannels policy ->
              applyChannels env overlayRoot entry chans
          | otherwise ->
              (: []) <$> applyGitMv env overlayRoot entry (policySource policy)
        DepsAndAssets eco ->
          applyDepsAndAssets env overlayRoot entry (policySource policy) eco
