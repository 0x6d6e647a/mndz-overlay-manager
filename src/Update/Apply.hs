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

import CLI.Jobs (ReadyPool, StepPriority (..), mapConcurrentlyN, releaseReadyStep, resumeCleanupStep, resumeReadyStep, withPackPool, withReadyStep, withReadyStepNotifying)
import CLI.Progress
  ( MultiHandle (..),
    ProgressConfig,
    mhStatus,
    mhWait,
    withMultiProgress,
  )
import Control.Concurrent.Async (concurrently_, mapConcurrently_)
import Control.Concurrent.Chan (newChan, readChan, writeChan)
import Control.Concurrent.MVar (MVar, modifyMVar_, newEmptyMVar, newMVar, putMVar, readMVar, takeMVar, tryPutMVar, tryTakeMVar)
import Control.Concurrent.STM (atomically, check, modifyTVar', newTVarIO, readTVar)
import Control.Exception (IOException, SomeAsyncException, SomeException, bracket_, catch, finally, mask, throwIO, try)
import Control.Monad (join, replicateM_, unless, void, when)
import Data.Either (partitionEithers)
import Data.Foldable (for_)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, mapMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Metrics.Core (captureSpanContext)
import Overlay.Version (renderPV, renderPVNoRev)
import System.IO (hPutStrLn, stderr)
import Update.Apply.Env (ApplyEnv (..), EbuildRunner, HoldRequest (..), ManifestRun, PublishControl (..), atUnitVersion, mkEbuildRunner, newPublishControl, productionEbuildRunner)
import Update.Apply.GitMv
  ( PendingGitMvCommit,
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
import Update.Check (PackageEntry (..))
import Update.DiskSpace (AdmissionNode (..), copyWithDiskAdmission, diskBlockedOn, diskGateWait, reserveDistFetch, seedWithDiskAdmission, settleManifestFetch, withDiskUnit)
import Update.Gate (GateHandle (..), md5CacheDependencies, md5CacheEntryPath)
import Update.Gate.Staging (copyStagingFile)
import Update.Git (GitOps (..))
import Update.Go.Lanes (RuntimeLanePlan (..))
import Update.Hardcoded (lookupPolicy)
import Update.Materialize (waitingOnMaterializeImage)
import Update.OverlayTree (InTree, ioExceptionMessage, readEbuildEither, withOverlayTree)
import Update.OverlayWaves
  ( AdmitSets (..),
    OverlayPlanKind (..),
    classifyAdmit,
    nodeGypPackageKey,
    overlayCeilingProviderForKey,
    overlayProviderCascadeMessage,
  )
import Update.Process.Docker (MaterializeDockerCfg (mdcImage))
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

-- | Ensure the shared image once its file prerequisites are ready.
type ImageEnsure = MultiHandle PackageKey -> IO (Either Text ())

-- | Mutate-phase ensure / GitMv sequencing for bun-bin-before-docker.
data MutateEnsure = MutateEnsure
  { meFullPathKeys :: [PackageKey],
    meImageEnsure :: ImageEnsure,
    meNodeGypBootstrap :: Maybe (IO (Either Text String)),
    meImagePrerequisiteFailed :: Text -> IO (),
    -- | GitMv key whose signed commit waits until ensure finishes.
    meDelayCommit :: Maybe PackageKey,
    -- | Overlay keys whose file work (GitMv or DepsAndAssets rewrite /
    -- Manifest) must finish before @docker build@.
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
applyOverlayFromPlan ::
  ReadyPool PackageKey ->
  ProgressConfig ->
  ApplyEnv ->
  FilePath ->
  [PackageEntry] ->
  [PackagePlanResult] ->
  WavePrepare ->
  MutateEnsure ->
  IO [ApplyOutcome]
applyOverlayFromPlan pool pcfg env overlayRoot entries planResults prepare mutate = do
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
          nested <-
            if panelTotal <= 0 && not (meRunEnsure mutate)
              then pure []
              else withMultiProgress pcfg "Updating packages" (max 1 panelTotal) $ \mh -> do
                for_ withheldKeep $ \(consumer, provider) ->
                  mhWait mh consumer ("waiting on " <> packageKeyText provider)
                for_ ensureWork $ \(e, _) ->
                  mhWait mh (peKey e) waitingOnMaterializeImage
                let env' = envSess {aeMulti = mh}
                if panelTotal <= 0
                  then do
                    -- Ensure-only (no admitted/withheld rows): still run t0 ensure.
                    unless (isJust (meNodeGypBootstrap mutate)) $
                      void (withReadyStep pool Nothing UnlocksWork (meImageEnsure mutate mh))
                    pure []
                  else
                    runAdmitPool
                      pool
                      env'
                      overlayRoot
                      readyWork
                      ensureWork
                      mutate
                      withheldSet
                      byEntry
                      prepare
                      `catch` \(e :: SomeAsyncException) -> do
                        holdInterrupted env'
                        throwIO e
          let outcomes = carried <> setupOutcomes <> cascadeFails <> nested
          unless (any outcomeIsHardFail outcomes) $ do
            aeReleaseSigningSession env
            cleanupRunSuccess (aeTempRun env)
          pure outcomes

-- | After an interrupt: hold every unit still in flight (its gated
-- container was removed when its worker was cancelled). A second
-- interrupt stops the sweep; the dirty preflight names what is left.
holdInterrupted :: ApplyEnv -> IO ()
holdInterrupted env = do
  inFlight <- Map.toList <$> readIORef (aeInFlight env)
  for_ inFlight $ \(key, hold) -> do
    r <- try @SomeException hold
    hPutStrLn stderr $
      T.unpack (packageKeyText key) <> ": " <> case r of
        Right (ApplyHardFail _ msg _ _) -> T.unpack msg
        Right _ -> "interrupted"
        Left err -> "interrupted; could not hold: " <> show err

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
      PlannedGitMv remote -> Right remote
      PlannedDeps _ _ plan _ _ _ _ -> Left (glpUniquePVs plan)

data AdmissionWork
  = RunPackage PackageEntry PlannedWork
  | SettleConsumers PackageKey [PackageKey] Bool
  | StopWorker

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
  IO [ApplyOutcome]
runAdmitPool pool baseEnv overlayRoot readyWork ensureWork mutate withheld0 byEntry prepare = do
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
      bootstrapMissing =
        isJust (meNodeGypBootstrap mutate) && all ((/= nodeGypPackageKey) . peKey . fst) readyWork
  if panelCount == 0
    then pure []
    else do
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
              blockOn [(NodePackage consumer, Set.empty) | consumer <- waiting]
              writeChan chan (SettleConsumers key waiting failed)
          outsideSlot action = mask $ \restore -> do
            releaseReadyStep pool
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
                      bracket_ (releaseReadyStep pool) (resumeReadyStep pool) (restore (readMVar lock))
                      acquire
             in acquire
      case aeAtomClosure env of
        Just session -> do
          wireAtomClosureSlots session (releaseReadyStep pool) (resumeReadyStep pool)
          for_ (aeDiskAdmission env) $ \admission ->
            wireAtomClosureDiskWait session (diskGateWait admission)
        Nothing -> pure ()
      ghWireSlots (aeGate env) (releaseReadyStep pool) (resumeCleanupStep pool)
      for_ (aeDiskAdmission env) $ \admission ->
        ghWireDiskWait (aeGate env) (diskGateWait admission)
      remaining <- newIORef panelCount
      outcomesRef <- newIORef ([] :: [ApplyOutcome])
      filesReady <- newEmptyMVar
      pendingVar <- newEmptyMVar
      -- Guards the pending set and the image's registered blockers together,
      -- so a late write cannot leave a finished gate key blocking the image.
      pendingGates <- newMVar (if bootstrapMissing then Set.empty else pendingGates0)
      if bootstrapMissing
        then putMVar filesReady (Left "node-gyp could not prepare the prerequisites for the final materialize image")
        else when (Set.null pendingGates0) (putMVar filesReady (Right ()))
      let blockImageOn gateKeysLeft = blockOn [(NodeImage, Set.map NodePackage gateKeysLeft)]
          releaseImageWaiters = blockOn [(NodePackage (peKey e), Set.empty) | (e, _) <- ensureWork]
      -- Disk admission must know what withholds each package before any
      -- worker asks for space.
      blockOn $
        [(NodePackage (peKey e), Set.singleton NodeImage) | (e, _) <- ensureWork]
          <> [(NodeImage, Set.map NodePackage (if bootstrapMissing then Set.empty else pendingGates0))]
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
          signalFiles result = void $ tryPutMVar filesReady result
          -- A failure settles the files result for good and the image stops
          -- waiting on every gate key; a success shrinks its blockers by one.
          signalGateDone key = \case
            Left err -> modifyMVar_ pendingGates $ \_ -> do
              blockImageOn Set.empty
              signalFiles (Left err)
              pure Set.empty
            Right () -> modifyMVar_ pendingGates $ \pending -> do
              let rest = Set.delete key pending
              blockImageOn rest
              when (Set.null rest) $ signalFiles (Right ())
              pure rest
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
                      withReadyStep pool Nothing UnlocksWork $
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
                              -- Leave the image's blockers before waiting on it, so the
                              -- two never wait on each other.
                              when (key `elem` gateKeys) (signalGateDone key (Right ()))
                              blockOn [(NodePackage key, Set.singleton NodeImage)]
                              Right <$> gatePendingGitMv env overlayRoot pending
                    case join started of
                      Left outcome -> do
                        presentApplyChrome mh key [outcome]
                        when (key `elem` gateKeys) (signalGateDone key (Left (outcomeMessage outcome)))
                        putMVar pendingVar Nothing
                        handleDone key [outcome]
                      Right gateResult -> putMVar pendingVar (Just gateResult)
                  else do
                    started <- startStep key (applyWithImage entry work)
                    outs <- case started of
                      Left stopped -> presentApplyChrome mh key [stopped] >> pure [stopped]
                      Right results -> pure results
                    when (gatedFileWork key work) $
                      signalGateDone key $ case [m | ApplyHardFail _ m _ _ <- outs] of
                        (m : _) -> Left m
                        [] -> Right ()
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
            filesBefore <-
              if gated
                then takeMVar filesReady
                else pure (Right ())
            case filesBefore of
              Left err -> do
                meImagePrerequisiteFailed mutate err
                when (meRunEnsure mutate || not (null ensureWork)) $
                  failEnsureWork err
                finishDelayedCommit
              Right () -> do
                result <-
                  if meRunEnsure mutate || not (null ensureWork)
                    then withReadyStep pool Nothing UnlocksWork (meImageEnsure mutate mh)
                    else pure (Right ())
                finishDelayedCommit
                case result of
                  Left err -> failEnsureWork err
                  Right () -> do
                    releaseImageWaiters
                    for_ ensureWork $ \(entry, work) -> writeChan chan (RunPackage entry work)
      inherit <- captureSpanContext (mhMetrics mh)
      -- An exception on either side cancels the other and reaches the caller,
      -- so a dead ensure thread cannot leave the workers waiting.
      withPackPool (aePackSlot baseEnv) pool $
        concurrently_
          (inherit runEnsure)
          (mapConcurrently_ (const (inherit worker)) [1 .. panelCount])
      readIORef outcomesRef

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
    PlannedGitMv remote ->
      case lookupPolicy key of
        Just policy ->
          applyGitMvFilesWithRemote
            env
            overlayRoot
            entry
            (policySource policy)
            remote
        Nothing ->
          pure $ Left $ ApplySoftSkip key "no hardcoded policy for package"
    _ ->
      pure $
        Left $
          ApplyHardFail key "internal: delayed commit is GitMv-only" False False

-- | The one ebuild version that planned work writes, when it writes one.
workVersion :: PlannedWork -> Maybe Text
workVersion = \case
  PlannedGitMv remote -> Just (renderPVNoRev remote)
  PlannedDeps {} -> Nothing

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

outcomeMessage :: ApplyOutcome -> Text
outcomeMessage = \case
  ApplyHardFail _ m _ _ -> m
  ApplySoftSkip _ r -> r
  ApplySuccess {} -> "ok"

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
  PlannedGitMv remote ->
    case lookupPolicy key of
      Just policy -> do
        let unitEnv = atUnitVersion (workVersion (PlannedGitMv remote)) env
        result <-
          aeWithDiskUnit unitEnv key (mhStatus (aeMulti unitEnv) key) $
            applyGitMvWithRemote unitEnv overlayRoot entry (policySource policy) remote
        pure [either (\err -> ApplyHardFail key err False False) id result]
      Nothing ->
        pure [ApplySoftSkip key "no hardcoded policy for package"]
  PlannedDeps eco src plan localPVs contentFix forceFull mHypo ->
    applyDepsAndAssetsFromPlan
      env
      overlayRoot
      entry
      src
      eco
      plan
      localPVs
      contentFix
      forceFull
      mHypo
      0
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
        GitMvAndManifest ->
          (: []) <$> applyGitMv env overlayRoot entry (policySource policy)
        DepsAndAssets eco ->
          applyDepsAndAssets env overlayRoot entry (policySource policy) eco
