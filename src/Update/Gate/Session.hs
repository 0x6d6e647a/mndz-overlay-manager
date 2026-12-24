{-# LANGUAGE OverloadedStrings #-}

-- | The smoke side of @update@'s gate: the command's smoke session, opened
-- concurrently with the first units, and one unit's gated runs against its
-- overlay snapshot.
module Update.Gate.Session
  ( -- * Session
    GateSessionCfg (..),
    withGateSession,
    gateWaitSpan,

    -- * One unit
    UnitGateCfg (..),
    runUnitGate,
    candidateDependencies,
    unitObservable,
  )
where

import CLI.Jobs (SmokeSetup)
import Control.Concurrent.Async (waitCatch, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, takeMVar, tryPutMVar, tryReadMVar)
import Control.Exception (IOException, SomeException, displayException, finally, try)
import Control.Monad (void, when)
import Data.Aeson ((.=))
import Data.Map.Strict (Map)
import Data.Maybe (maybeToList)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Metrics.Core (Metrics, Outcome (..), withSpan, withSpanResult)
import Overlay.Types (Ebuild (..))
import Smoke.Check (SmokeDef)
import Smoke.CompileCache (CacheUse)
import Smoke.Container (FailStage (FailContainer), OverlayMount (..), RunOutcome, StagedFetch (..), renderFailStage, runLogDir)
import Smoke.Plan
  ( HostCeilings,
    LaneRuntime,
    PackageInput (..),
    PlannedItem (..),
    SmokeRun,
    expandTypes,
    itemEbuild,
    laneRuntimeFor,
    planPvRuns,
    planSmokeRuns,
    readPackageInput,
    runLabel,
  )
import Smoke.Run (ItemOutcome (..), SmokeOps (..), runItem, typedAtom, withSmokeSession)
import Smoke.Type (SmokeType (..), allSmokeTypes, smokeTypeLabel)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, removeDirectoryRecursive)
import System.FilePath ((</>))
import Update.AtomClosure (ObservableSet, observableSet)
import Update.Gate
  ( GateConfig (..),
    GateFailure (..),
    GateHandle,
    GateIdentity (..),
    GateRequest (..),
    GateResult (..),
    GateWait (..),
    md5CacheDependencies,
    md5CacheEntryPath,
    newGateScheduler,
  )
import Update.Gate.Snapshot (buildCandidateSnapshot, buildUnitSnapshot)
import Update.Gate.Staging (buildStagingDirWith)
import Update.Git (OverlayCandidate (..))
import Update.Held (GateRunRecord (..), HeldReason (..))
import Update.Process (CommandRunner)
import Update.Types (PackageKey, UpdateTechnique, packageKeyText)

------------------------------------------------------------------------
-- Session

data GateSessionCfg = GateSessionCfg
  { -- | Sweep, smoke image, tree snapshot, probe, and compile cache.
    gscSmokeOps :: SmokeOps,
    -- | One unit's gated runs in the open session.
    gscRunUnit :: CacheUse -> GateRequest -> IO GateResult,
    -- | The packages a passed gate against this candidate could observe.
    gscObservable :: GateRequest -> OverlayCandidate -> IO ObservableSet,
    gscDependencies :: GateRequest -> IO (Either Text [PackageKey]),
    gscAroundWait :: forall a. PackageKey -> GateWait -> IO a -> IO a
  }

-- | Open the smoke session concurrently and run @k@ with the gate and a
-- start check: once the session has failed, @k@'s check returns the
-- reason, and units already at or reaching their gate fail it. The session
-- (and its snapshot) closes when @k@ returns or throws.
withGateSession ::
  GateSessionCfg ->
  SmokeSetup ->
  [PackageKey] ->
  (GateHandle -> IO (Maybe Text) -> IO a) ->
  IO a
withGateSession cfg setup selected k = do
  ready <- newEmptyMVar
  done <- newEmptyMVar
  let session = do
        r <-
          try @SomeException $
            withSmokeSession setup allSmokeTypes (gscSmokeOps cfg) $ \cache -> do
              putMVar ready (Right cache)
              takeMVar done
        case r of
          Left e -> void (tryPutMVar ready (Left (T.pack (displayException e))))
          Right (Left err) -> void (tryPutMVar ready (Left err))
          Right (Right ()) -> pure ()
  withAsync session $ \running -> do
    gate <-
      newGateScheduler
        GateConfig
          { gcSelected = Set.fromList selected,
            gcDependencies = gscDependencies cfg,
            gcReady = void <$> readMVar ready,
            gcRun = \req ->
              readMVar ready >>= \case
                Left err -> pure (GateFailed (GateFailure HeldGate err [] []))
                Right cache -> gscRunUnit cfg cache req,
            gcObservable = gscObservable cfg,
            gcAroundWait = gscAroundWait cfg
          }
    let stop =
          tryReadMVar ready >>= \case
            Just (Left err) -> pure (Just ("smoke gate prerequisites failed: " <> err))
            _ -> pure Nothing
    -- The session closes once @k@ ends, however it ends: a session still in
    -- setup when @k@ throws otherwise waits on @done@ forever, and so does
    -- the uninterruptible cancel of 'withAsync'.
    result <- k gate stop `finally` tryPutMVar done ()
    _ <- waitCatch running
    soFinishCache (gscSmokeOps cfg)
    pure result

-- | Attribute gate waits to execution capacity or the provider dependency.
gateWaitSpan :: Metrics -> Int -> PackageKey -> GateWait -> IO a -> IO a
gateWaitSpan m jobs _ = \case
  WaitExecution -> withSpan m "slot.wait" ["kind" .= ("jobs" :: Text), "capacity" .= jobs]
  WaitDependency dep ->
    withSpan m "slot.wait" ["kind" .= ("gate-dependency" :: Text), "capacity" .= (1 :: Int), "dependency" .= packageKeyText dep]

------------------------------------------------------------------------
-- One unit

data UnitGateCfg = UnitGateCfg
  { ugRunner :: CommandRunner,
    ugOverlay :: FilePath,
    -- | Per-command scratch directory for snapshots and staging.
    ugWorkDir :: FilePath,
    -- | Host @KEYWORDS@ token.
    ugArch :: Text,
    -- | Host ceilings of these runtimes, with lane ebuilds read from the
    -- given overlay root.
    ugCeilings :: FilePath -> [LaneRuntime] -> IO (Either Text (Map LaneRuntime HostCeilings)),
    ugTechnique :: PackageKey -> Maybe UpdateTechnique,
    ugDefinition :: PackageKey -> Maybe SmokeDef,
    -- | This command's smoke log directory.
    ugLogsDir :: FilePath,
    ugMetrics :: Metrics,
    -- | One run in a fresh container with the given overlay mount; the
    -- callback gets the run's atom and each stage.
    ugRun :: OverlayMount -> (Text -> Text -> IO ()) -> CacheUse -> SmokeType -> SmokeRun -> SmokeDef -> FilePath -> IO RunOutcome
  }

-- | The packages a passed gate against the candidate could observe, read from
-- the candidate's tree.
unitObservable :: UnitGateCfg -> GateRequest -> OverlayCandidate -> IO ObservableSet
unitObservable cfg req candidate = observableSet (ugRunner cfg) (ugOverlay cfg) (ocTree candidate) (grKey req)

-- | Derive prune dependencies from the same candidate and host plan used by smoke.
candidateDependencies :: UnitGateCfg -> GateRequest -> IO (Either Text [PackageKey])
candidateDependencies cfg req = case (grCandidateTree req, ugTechnique cfg (grKey req)) of
  (Nothing, _) -> pure (Left "prune gate requires a candidate tree")
  (_, Nothing) -> pure (Left ("no update policy for " <> packageKeyText (grKey req)))
  (Just tree, Just technique) -> do
    let dir = ugWorkDir cfg </> T.unpack (T.replace "/" "_" (packageKeyText (grKey req)) <> "-dependencies")
        overlay = dir </> "overlay"
    stale <- doesDirectoryExist dir
    when stale (removeDirectoryRecursive dir)
    createDirectoryIfMissing True dir
    ( do
        snap <- buildCandidateSnapshot (ugRunner cfg) (ugOverlay cfg) tree overlay
        case snap of
          Left err -> pure (Left err)
          Right () -> do
            input <- readPackageInput overlay (grKey req) technique
            case input of
              Left err -> pure (Left err)
              Right pkg -> do
                ceilings <- ugCeilings cfg overlay (maybeToList (laneRuntimeFor technique))
                case ceilings of
                  Left err -> pure (Left err)
                  Right cs -> do
                    let pvs = Set.toList . Set.fromList $ [ebuildVersion (itemEbuild item) | item@PlannedRun {} <- planSmokeRuns (ugArch cfg) cs [pkg]]
                    rows <- traverse (readDependencies overlay) pvs
                    pure (concat <$> sequence rows)
      )
      `finally` void (try @IOException (removeDirectoryRecursive dir))
  where
    readDependencies overlay pv = case md5CacheEntryPath overlay (grKey req) pv of
      Nothing -> pure (Left "invalid package key for prune dependencies")
      Just path -> do
        body <- try @IOException (TIO.readFile path)
        pure $ case body of
          Left err -> Left ("cannot read prune dependency cache " <> T.pack path <> ": " <> T.pack (show err))
          Right content -> Right (md5CacheDependencies content)

-- | A gated run's action on its package row: @\<type\> smoke testing@, the
-- stage once known, and the run's lane label when it has one.
gateAction :: SmokeType -> Maybe Text -> Maybe Text -> Text
gateAction ty lane stage =
  smokeTypeLabel ty
    <> " smoke testing"
    <> maybe "" (": " <>) stage
    <> maybe "" (" " <>) lane

-- | The unit's PV, run once per lane ceiling as @smoke@ would plan it,
-- against @HEAD@ plus the unit's own changes, in every smoke type: each
-- ceiling's native run, an added languages-off run, then its prefix run. The
-- first failed or skipped run fails the gate, so a prefix run starts only
-- after its native runs passed; a prefix-unsupported skip passes. Nothing is
-- retried.
runUnitGate :: UnitGateCfg -> SmokeOps -> CacheUse -> GateRequest -> IO GateResult
runUnitGate cfg ops cache req = do
  let key = grKey req
      identity = case grIdentity req of
        GatePV pv -> pv
        GatePrune -> "prune"
      dir = ugWorkDir cfg </> T.unpack (T.replace "/" "_" (packageKeyText key) <> "-" <> identity)
      overlayDir = dir </> "overlay"
      stagingDir = dir </> "staged"
      failWith msg = pure (GateFailed (GateFailure HeldGate msg [] []))
  stale <- doesDirectoryExist dir
  when stale (removeDirectoryRecursive dir)
  createDirectoryIfMissing True dir
  ( case (ugTechnique cfg key, ugDefinition cfg key) of
      (Nothing, _) -> failWith ("no update policy for " <> packageKeyText key)
      (_, Nothing) -> failWith ("no smoke definition for " <> packageKeyText key)
      (Just technique, Just def) -> do
        snap <- case grCandidateTree req of
          Just tree -> buildCandidateSnapshot (ugRunner cfg) (ugOverlay cfg) tree overlayDir
          Nothing -> buildUnitSnapshot (ugRunner cfg) (ugOverlay cfg) key overlayDir
        staged <- case if grIdentity req == GatePrune then [] else grPublishTags req of
          [] -> pure (Right Nothing)
          tags -> fmap (const (Just (StagedFetch stagingDir (grAssetsPrefix req) tags))) <$> buildStagingDirWith (grStageCopy req) stagingDir (grStaged req)
        case (snap, staged) of
          (Left err, _) -> failWith err
          (_, Left err) -> failWith err
          (Right (), Right mStaged) -> do
            input <- readPackageInput overlayDir key technique
            case input of
              Left err -> failWith err
              Right pkg -> do
                ceilings <- ugCeilings cfg overlayDir (maybeToList (laneRuntimeFor (piTechnique pkg)))
                case ceilings of
                  Left err -> failWith err
                  Right cs -> case grIdentity req of
                    GatePV pv -> case planPvRuns (ugArch cfg) cs pkg pv of
                      [] -> failWith ("no ebuild for " <> packageKeyText key <> "-" <> pv <> " in the gate snapshot")
                      items -> runItems (SnapshotMount overlayDir mStaged) def (expandTypes allSmokeTypes items) []
                    GatePrune -> runItems (SnapshotMount overlayDir mStaged) def (expandTypes allSmokeTypes (planSmokeRuns (ugArch cfg) cs [pkg])) []
    )
    `finally` void (try @IOException (removeDirectoryRecursive dir))
  where
    runItems _ _ [] done
      | grIdentity req == GatePrune && not (any ((== "pass") . grOutcome . fst) done) =
          failed HeldGate done ("no runnable retained PV for host keyword " <> ugArch cfg)
      | otherwise = pure (GatePassed (map fst done) [d | (_, Just d) <- done])
    runItems mount def ((ty, item) : rest) done = do
      -- The row names the run's ebuild version; a prune gate moves through
      -- its retained versions.
      let status = grStatus req (Just (ebuildVersion (itemEbuild item))) . gateAction ty runLane
          progress _ stage = status (Just stage)
          ops' = ops {soRun = const (ugRun cfg mount progress)}
          runLane = case item of
            PlannedRun run -> runLabel run
            _ -> Nothing
          -- Prefix runs are recorded with the type before the lane.
          lane = case ty of
            Native -> runLane
            Prefix -> Just ("[" <> smokeTypeLabel Prefix <> "]" <> maybe "" (" " <>) runLane)
          record outcome = case grIdentity req of
            GatePV _ -> GateRunRecord lane outcome
            GatePrune -> PruneGateRunRecord (ebuildVersion (itemEbuild item)) lane outcome
          logDir = case item of
            PlannedRun run -> Just (runLogDir (ugLogsDir cfg) ty run)
            _ -> Nothing
      status Nothing
      grRecordProgress req (map fst done) ([d | (_, Just d) <- done] <> maybeToList logDir)
      outcome <-
        withSpanResult
          (ugMetrics cfg)
          "gate.run"
          ( ["package" .= packageKeyText (grKey req)]
              <> (case grIdentity req of GatePV pv -> ["pv" .= pv]; GatePrune -> ["unit" .= ("prune" :: Text)])
              <> ["lane" .= l | Just l <- [runLane]]
              <> ["type" .= smokeTypeLabel ty]
          )
          ( \case
              Passed -> (OutcomeOk, ["stage" .= ("checks" :: Text), "gate_outcome" .= ("pass" :: Text)])
              Skipped reason -> (OutcomeFail, ["stage" .= ("plan" :: Text), "gate_outcome" .= ("skip: " <> reason)])
              Failed stage _ _ -> (OutcomeFail, ["stage" .= stage, "gate_outcome" .= ("fail: " <> stage)])
          )
          (runItem ops' (const def) (ugLogsDir cfg) cache ty item)
      case outcome of
        Passed -> runItems mount def rest (done <> [(record "pass", logDir)])
        Skipped reason
          | grIdentity req == GatePrune || prefixUnsupported ->
              runItems mount def rest (done <> [(record ("skip: " <> reason), logDir)])
          where
            prefixUnsupported = ty == Prefix && "prefix unsupported: " `T.isPrefixOf` reason
        Skipped reason ->
          failed HeldGate (done <> [(record ("skip: " <> reason), logDir)]) (typedAtom ty item <> ": skip: " <> reason)
        Failed stage why mFile ->
          failed
            (if stage == renderFailStage FailContainer then HeldContainer else HeldGate)
            (done <> [(record ("fail: " <> stage), logDir)])
            ( typedAtom ty item
                <> ": fail: "
                <> stage
                <> " ("
                <> why
                <> ")"
                <> maybe "" (\f -> "; log: " <> T.pack f) mFile
            )
    failed reason runs msg =
      pure
        ( GateFailed
            GateFailure
              { gfReason = reason,
                gfMessage = msg,
                gfRuns = map fst runs,
                gfLogDirs = [d | (_, Just d) <- runs]
              }
        )
