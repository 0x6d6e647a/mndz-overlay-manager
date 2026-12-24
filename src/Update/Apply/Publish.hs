{-# LANGUAGE OverloadedStrings #-}

-- | The end of every apply unit once its overlay files, Manifest, and
-- md5-cache are written: smoke gate, then (full path) assets publish and
-- verification, then the signed overlay commit and its push. A unit that
-- stops after the gate started is held: its work is saved and its overlay
-- paths are rolled back.
module Update.Apply.Publish
  ( UnitTail (..),
    AfterGateStop (..),
    UnitCtx (..),
    publicationStages,
    GatedUnit,
    finishUnit,
    gateUnitStep,
    publishAndCommitStep,
    noPublish,
    holdForStop,
    mkHold,
    smokeTestingStatus,
    smokeTestingAgainStatus,
  )
where

import CLI.Progress (MultiHandle (..), mhStatus)
import Control.Concurrent.MVar (withMVar)
import Control.Exception (IOException, try)
import Control.Monad (filterM, void, when)
import Data.Either (fromRight)
import Data.Foldable (for_)
import Data.IORef (atomicModifyIORef', readIORef)
import Data.List (find)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (getCurrentTime)
import Overlay.Discovery (parseEbuildFileName)
import Overlay.Version (parseEbuildVersion)
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory, removePathForcibly, renamePath)
import System.FilePath ((</>))
import Update.Apply.Commit (CommitOutcome (..), GatedCheck (..), SmokedCandidate (..), checkGatedCandidate, commitAndPushOverlay, prepareOverlayCandidate, refreshOverlayCandidate, rejectOverlayCandidate)
import Update.Apply.Env (ApplyEnv (..), HoldRequest (..), PublishControl (..), atUnitVersion)
import Update.Apply.Errors (ApplyUnitError (..), applyUnitErrorMessage)
import Update.Assets.Verify (assetsDownloadPrefix)
import Update.AtomClosure (ObservableSet (..))
import Update.DiskSpace (diskUnitStaged)
import Update.Gate (GateFailure (..), GateHandle (..), GateIdentity (..), GateRequest (..), GateResult (..))
import Update.Git (OverlayCandidate (..), captureOverlayCandidate, gitRevParseHead, restoreOverlayCandidate)
import Update.Go.Plan (isLivePackageVersion)
import Update.Held
  ( AssetRecord (..),
    GateRunRecord,
    HeldInput (..),
    HeldMeta (..),
    HeldReason (..),
    ReleaseRecord (..),
    captureHeld,
    heldEntryPath,
    heldPruneEntryPath,
    holdUnit,
  )
import Update.OverlayTree (TreeLock, withOverlayTree)
import Update.OverlayWaves (committingOverlayStatus)
import Update.Process (CommandRunner)
import Update.Types (ApplyOutcome (..), PackageKey, SuccessLine, splitPackageKey)

-- | What a unit does around its gate beyond committing.
data UnitTail = UnitTail
  { -- | Policy technique, as recorded in a held entry.
    utTechnique :: Text,
    -- | @full@ or @reuse@ for a DepsAndAssets unit.
    utPath :: Maybe Text,
    -- | Built distfiles staged for the gate and kept in a held entry.
    utStaged :: [FilePath],
    utPublishTags :: [Text],
    utRelease :: Maybe Text,
    utAssetNames :: [Text],
    utReleasePlans :: [(Text, [Text])],
    -- | Whether the unit's assets were already published before its gate
    -- (reuse path).
    utPublishedBefore :: Bool,
    -- | After a passed gate: publish and verify. Full path only.
    utAfterGate :: IO (Either AfterGateStop ()),
    -- | A progress step completed (@regenerating manifest@, @smoke testing@).
    utStepDone :: Text -> IO ()
  }

-- | Why the publish step after a passed gate stopped the unit.
data AfterGateStop
  = -- | Sidecars, assets commit, push, or release failed.
    StopPublishFailed Text [ReleaseRecord]
  | -- | A published asset did not verify: the URL and the mismatch.
    StopVerifyFailed Text Text
  | -- | Publishing halted before this unit published.
    StopHalted Text [ReleaseRecord]
  deriving (Eq, Show)

-- | A tail with nothing to publish after the gate.
noPublish :: Text -> Maybe Text -> UnitTail
noPublish technique path =
  UnitTail
    { utTechnique = technique,
      utPath = path,
      utStaged = [],
      utPublishTags = [],
      utRelease = Nothing,
      utAssetNames = [],
      utReleasePlans = [],
      utPublishedBefore = False,
      utAfterGate = pure (Right ()),
      utStepDone = \_ -> pure ()
    }

smokeTestingStatus :: Text
smokeTestingStatus = "smoke testing"

-- | Shown on the unit's row while its stale gate is run again.
smokeTestingAgainStatus :: Text
smokeTestingAgainStatus = "smoke testing again: candidate changed"

-- | One unit at the end of its pipeline.
data UnitCtx = UnitCtx
  { ucKey :: PackageKey,
    ucIdentity :: GateIdentity,
    ucBaseHead :: Maybe Text,
    -- | Overlay-relative paths the commit stages and a held entry captures.
    ucPaths :: [FilePath],
    ucMessage :: Text,
    ucLines :: [SuccessLine],
    ucTail :: UnitTail
  }

-- | The exact ebuild version a unit's own work belongs to; a prune unit
-- spans the package's retained versions.
unitVersion :: UnitCtx -> Maybe Text
unitVersion ctx = case ucIdentity ctx of
  GatePV pv -> Just pv
  GatePrune -> Nothing

-- | The environment of the unit's own work.
unitEnv :: ApplyEnv -> UnitCtx -> ApplyEnv
unitEnv env ctx = atUnitVersion (unitVersion ctx) env

-- | A unit whose gate passed.
data GatedUnit = GatedUnit
  { guRuns :: [GateRunRecord],
    guLogs :: [FilePath],
    guCandidate :: Maybe OverlayCandidate,
    -- | The packages that gate could observe.
    guObservable :: ObservableSet,
    -- | The first gate's runs and log directories once the unit was gated
    -- again. Its presence means the unit's one re-gate is spent.
    guFirst :: Maybe FirstGate
  }

-- | A superseded gate's outcomes and kept log directories.
type FirstGate = ([GateRunRecord], [FilePath])

-- | The first gate of a unit, or its one re-gate.
data GateMode
  = FirstGate
  | -- | Whether the unit's assets are published, and the first gate.
    Regate Bool FirstGate

-- | Gate, publish and verify, commit, push.
finishUnit :: ApplyEnv -> FilePath -> UnitCtx -> IO ApplyOutcome
finishUnit env overlayRoot ctx =
  gateUnitStep env overlayRoot ctx >>= either pure (publishAndCommitStep env overlayRoot ctx)

-- | Record the unit as in flight: an interrupt from now until it finishes
-- holds it.
registerInFlight :: ApplyEnv -> UnitCtx -> IO ()
registerInFlight env ctx =
  atomicModifyIORef' (aeInFlight env) $ \m ->
    (Map.insert (ucKey ctx) (holdForStop env ctx HeldInterrupted "the run was interrupted") m, ())

finishedInFlight :: ApplyEnv -> UnitCtx -> IO ()
finishedInFlight env ctx = atomicModifyIORef' (aeInFlight env) (\m -> (Map.delete (ucKey ctx) m, ()))

-- | The gate. A failure holds the unit ('Left' is its outcome).
gateUnitStep :: ApplyEnv -> FilePath -> UnitCtx -> IO (Either ApplyOutcome GatedUnit)
gateUnitStep env root ctx = do
  prepared <- prepareOverlayCandidate env root (ucPaths ctx)
  case prepared of
    Left err -> do
      finishedInFlight env ctx
      pure (Left (ApplyHardFail (ucKey ctx) err True (utPublishedBefore (ucTail ctx))))
    Right candidate -> runPreparedGate env root ctx candidate FirstGate

runPreparedGate :: ApplyEnv -> FilePath -> UnitCtx -> Maybe OverlayCandidate -> GateMode -> IO (Either ApplyOutcome GatedUnit)
runPreparedGate env root ctx candidate mode = do
  let key = ucKey ctx
      unitTail = ucTail ctx
      -- A unit with published assets is gated against its release.
      fromRelease = isJust first && published
      rows = aeMulti (unitEnv env ctx)
  when (isJust first || ucIdentity ctx == GatePrune) (mhSteps rows key 0)
  mhStatus rows key (maybe smokeTestingStatus (const smokeTestingAgainStatus) first)
  registerInFlight env ctx
  for_ (aeDiskAdmission env) (`diskUnitStaged` key)
  gate <-
    ghGate
      (aeGate env)
      GateRequest
        { grKey = key,
          grIdentity = ucIdentity ctx,
          grCandidateTree = ocTree <$> candidate,
          grRefreshCandidate = refreshOverlayCandidate env root candidate,
          grStaged = if fromRelease then [] else utStaged unitTail,
          grPublishTags = if fromRelease then [] else utPublishTags unitTail,
          grStageCopy = aeStageCopy env key (mhStatus rows key),
          grAssetsPrefix = assetsDownloadPrefix (aeAssetsOwner env) (aeAssetsRepo env),
          grStatus = mhStatusAt rows key,
          grRecordProgress = registerGated
        }
  case gate of
    GateFailed failure ->
      fmap Left . (<* finishedInFlight env ctx) $
        holdUnitAs
          env
          ctx
          (gfReason failure)
          (gfRuns failure)
          (gfLogDirs failure)
          first
          published
          []
          (gateFailureText failure)
    GateCandidateRejected err -> do
      (message, dirty) <- rejectOverlayCandidate env root candidate err
      finishedInFlight env ctx
      pure (Left (candidateRejection ctx published message dirty))
    GatePassedCandidate runs logs refreshed observable -> do
      registerGated runs logs
      stepDone
      pure (Right (GatedUnit runs logs (Just refreshed) observable first))
    GatePassed runs logs -> do
      registerGated runs logs
      stepDone
      -- Without a smoked candidate, every path counts as observable.
      pure (Right (GatedUnit runs logs candidate ObserveAll first))
  where
    stepDone = case mode of
      FirstGate -> utStepDone (ucTail ctx) smokeTestingStatus
      Regate {} -> pure ()
    registerGated runs logs = atomicModifyIORef' (aeInFlight env) $ \units ->
      (Map.insert (ucKey ctx) (holdUnitAs env ctx HeldInterrupted runs logs first published [] "the run was interrupted") units, ())
    first = case mode of
      FirstGate -> Nothing
      Regate _ previous -> Just previous
    published = case mode of
      FirstGate -> utPublishedBefore (ucTail ctx)
      Regate assetsPublished _ -> assetsPublished || utPublishedBefore (ucTail ctx)

-- | Gate a stale unit again against the latest candidate. The superseded
-- gate's log directories are renamed so the re-gate cannot overwrite them.
regateUnit :: ApplyEnv -> FilePath -> UnitCtx -> GatedUnit -> Bool -> IO (Either ApplyOutcome GatedUnit)
regateUnit env root ctx gated assetsPublished = do
  kept <- traverse keepLogDir (guLogs gated)
  runPreparedGate env root ctx (guCandidate gated) (Regate assetsPublished (guRuns gated, kept))
  where
    keepLogDir dir = do
      let moved = dir <> ".first-gate"
      present <- doesDirectoryExist dir
      if not present
        then pure dir
        else do
          renamed <- try @IOException (removePathForcibly moved >> renamePath dir moved)
          pure (either (const dir) (const moved) renamed)

-- | After a passed gate: stop when publishing halted, publish and verify,
-- then commit and push.
publishAndCommitStep :: ApplyEnv -> FilePath -> UnitCtx -> GatedUnit -> IO ApplyOutcome
publishAndCommitStep env overlayRoot ctx gated =
  -- Not on an exception: an interrupted unit stays registered for the sweep.
  publishAndCommit env overlayRoot ctx gated <* finishedInFlight env ctx

publishAndCommit :: ApplyEnv -> FilePath -> UnitCtx -> GatedUnit -> IO ApplyOutcome
publishAndCommit env overlayRoot ctx = attempt False
  where
    key = ucKey ctx
    unitTail = ucTail ctx
    before = utPublishedBefore unitTail
    -- @afterDone@: the unit's assets were already published by an earlier
    -- attempt that then went stale.
    attempt afterDone gated = do
      let published0 = before || (afterDone && not (null (utAssetNames unitTail)))
          smoked = SmokedCandidate <$> guCandidate gated <*> pure (guObservable gated)
          holdWithRecords reason = holdUnitAs env ctx reason (guRuns gated) (guLogs gated) (guFirst gated)
          hold reason published = holdWithRecords reason published []
          -- One re-gate per unit, shared by both checks.
          stale path published done
            | isJust (guFirst gated) =
                hold HeldStaleGate published (staleGateDetail ctx published path)
            | otherwise =
                regateUnit env overlayRoot ctx gated published >>= \case
                  Left outcome -> pure outcome
                  Right regated -> attempt done regated
      halted <- readIORef (pcHalted (aePublish env))
      case halted of
        Just cause -> hold HeldHalted published0 (applyUnitErrorMessage (ApplyPublishingHalted cause))
        Nothing -> do
          checked <-
            if before || null (utAssetNames unitTail) || afterDone
              then pure GatedCurrent
              else checkGatedCandidate env overlayRoot smoked
          case checked of
            GatedRejected err dirty -> pure (candidateRejection ctx published0 err dirty)
            GatedStale path -> stale path False afterDone
            GatedCurrent -> do
              after <- if afterDone then pure (Right ()) else utAfterGate unitTail
              let published = before || (not (null (utAssetNames unitTail)) && either (const False) (const True) after)
              case after of
                Left (StopPublishFailed err records) ->
                  holdWithRecords HeldPublish False records ("assets publish failed: " <> err)
                Left (StopVerifyFailed url why) ->
                  hold HeldVerify True (applyUnitErrorMessage (ApplyVerifyFailed url why))
                Left (StopHalted cause records) ->
                  holdWithRecords HeldHalted before records (applyUnitErrorMessage (ApplyPublishingHalted cause))
                Right () -> do
                  let envU = unitEnv env ctx
                  mhStatus (aeMulti envU) key committingOverlayStatus
                  committed <- commitAndPushOverlay envU overlayRoot key (ucPaths ctx) smoked (ucMessage ctx)
                  case committed of
                    Committed -> do
                      dropFirstGateLogs gated
                      pure (ApplySuccess key (ucLines ctx) (ucPaths ctx))
                    CommitHalted cause ->
                      hold HeldHalted published (applyUnitErrorMessage (ApplyPublishingHalted cause))
                    CommitFailed err -> pure (ApplyHardFail key err True published)
                    CommitRejected err dirty -> pure (candidateRejection ctx published err dirty)
                    -- Published assets stay published; the re-gate fetches them.
                    CommitStale path -> stale path published True
                    CommitIndexFailed err -> pure (ApplyHardFail key ("overlay commit was pushed but index reconciliation failed: " <> err) False False)
                    PushFailed err ->
                      pure (ApplyHardFail key (applyUnitErrorMessage (ApplyOverlayPushFailed err)) False False)

-- | A committed unit no longer needs the superseded gate's logs.
dropFirstGateLogs :: GatedUnit -> IO ()
dropFirstGateLogs gated =
  for_ (maybe [] snd (guFirst gated)) $ \dir ->
    void (try @IOException (removePathForcibly dir))

staleGateDetail :: UnitCtx -> Bool -> FilePath -> Text
staleGateDetail ctx published path =
  "smoke gate went stale again after its re-gate: " <> T.pack path <> " changed" <> publishedAssetsNote ctx published

-- | Names the unit's assets once they are published.
publishedAssetsNote :: UnitCtx -> Bool -> Text
publishedAssetsNote ctx published =
  let names = utAssetNames (ucTail ctx)
   in if published && not (null names) then "; already published assets: " <> T.intercalate ", " names else ""

candidateRejection :: UnitCtx -> Bool -> Text -> Bool -> ApplyOutcome
candidateRejection ctx published err dirty =
  ApplyHardFail (ucKey ctx) (err <> publishedAssetsNote ctx published) dirty published

gateFailureText :: GateFailure -> Text
gateFailureText failure = case gfReason failure of
  HeldGate -> gateFailed
  HeldContainer -> gateFailed
  _ -> gfMessage failure
  where
    gateFailed = applyUnitErrorMessage (ApplyGateFailed (gfMessage failure))

-- | Hold the unit for a reason found outside its gate (an interrupt).
holdForStop :: ApplyEnv -> UnitCtx -> HeldReason -> Text -> IO ApplyOutcome
holdForStop env ctx reason =
  holdUnitAs env ctx reason [] [] Nothing (utPublishedBefore (ucTail ctx)) []

-- | Capture and roll back; the hard-fail names the held entry, or says the
-- work was left in place when the capture failed. Held units never get the
-- half-applied warning.
holdUnitAs ::
  ApplyEnv ->
  UnitCtx ->
  HeldReason ->
  [GateRunRecord] ->
  [FilePath] ->
  Maybe FirstGate ->
  Bool ->
  [ReleaseRecord] ->
  Text ->
  IO ApplyOutcome
holdUnitAs env ctx reason runs logs first published records detail = do
  let unitTail = ucTail ctx
      key = ucKey ctx
      releases =
        [ fromMaybe (defaultRecord tag names) (find ((== tag) . rrTag) records)
        | (tag, names) <- utReleasePlans unitTail
        ]
      defaultRecord tag names
        | utPublishedBefore unitTail = ReleaseRecord tag names "existing" [] Nothing Nothing False
        | published = ReleaseRecord tag names "completed" publicationStages Nothing Nothing False
        | otherwise = ReleaseRecord tag names "unattempted" [] Nothing Nothing False
      publishedNames = concatMap rrAssets (filter ((== "completed") . rrStatus) records)
      -- The interrupt sweep runs after package workers have been joined.
      lockHold action
        | reason == HeldInterrupted = withMVar (aeOverlayLock env) (const action)
        | otherwise = pcWithRepoLock (aePublish env) (aeOverlayLock env) action
  held <-
    lockHold $
      aeHold
        env
        HoldRequest
          { hrKey = key,
            hrIdentity = ucIdentity ctx,
            hrBaseHead = ucBaseHead ctx,
            hrTechnique = utTechnique unitTail,
            hrPath = utPath unitTail,
            hrRuns = runs,
            hrFirstRuns = maybe [] fst first,
            hrReason = reason,
            hrDetail = detail,
            hrRelease = utRelease unitTail,
            hrAssets = [AssetRecord n (published || n `elem` publishedNames) | n <- utAssetNames unitTail],
            hrReleases = releases,
            hrPaths = ucPaths ctx,
            hrDistfiles = utStaged unitTail,
            hrLogDirs = logs <> maybe [] snd first
          }
  pure $ case held of
    Right entry -> ApplyHardFail key (detail <> "; held in " <> T.pack entry) False published
    Left err -> ApplyHardFail key (detail <> "; " <> err) False published

publicationStages :: [Text]
publicationStages = ["sidecars", "commit", "commit-head", "push", "create", "upload"]

-- | Production hold: under the overlay critical section and the ebuild
-- exclusion (rollback removes and restores ebuilds), record the base
-- @HEAD@, capture the entry under @heldRoot@, and roll the unit back.
mkHold ::
  CommandRunner ->
  TreeLock ->
  FilePath ->
  FilePath ->
  Text ->
  HoldRequest ->
  IO (Either Text FilePath)
mkHold run treeLock overlayRoot heldRoot runId req =
  withOverlayTree treeLock $ \tree -> do
    base <- case hrBaseHead req of
      Just parent -> pure (Right parent)
      Nothing -> gitRevParseHead run overlayRoot
    now <- getCurrentTime
    deleted <- filterM (fmap not . doesFileExist . (overlayRoot </>)) (hrPaths req)
    retained <- case (hrIdentity req, splitPackageKey (hrKey req)) of
      (GatePrune, Just (category, pn)) -> do
        names <- listDirectory (overlayRoot </> T.unpack category </> T.unpack pn)
        pure [T.pack version | name <- names, Just (pkg, version) <- [parseEbuildFileName name], T.pack pkg == pn, not (isLivePackageVersion (parseEbuildVersion (T.pack version)))]
      _ -> pure []
    let meta =
          HeldMeta
            { hmPackage = hrKey req,
              hmIdentity = hrIdentity req,
              hmDeletedPaths = deleted,
              hmRetainedPvs = retained,
              hmTechnique = hrTechnique req,
              hmPath = hrPath req,
              hmRuns = hrRuns req,
              hmFirstRuns = hrFirstRuns req,
              hmReason = hrReason req,
              hmDetail = hrDetail req,
              hmBaseHead = fromRight "unknown" base,
              hmRelease = hrRelease req,
              hmAssets = hrAssets req,
              hmReleases = hrReleases req,
              hmPaths = hrPaths req,
              hmRunId = runId,
              hmTime = now
            }
    let input =
          HeldInput
            { hiOverlay = overlayRoot,
              hiEntry = case hrIdentity req of
                GatePV pv -> heldEntryPath heldRoot runId (hrKey req) pv
                GatePrune -> heldPruneEntryPath heldRoot runId (hrKey req),
              hiMeta = meta,
              hiDistfiles = hrDistfiles req,
              hiLogDirs = hrLogDirs req
            }
    case hrIdentity req of
      GatePV _ -> holdUnit run input
      GatePrune -> case base of
        Left err -> pure (Left ("could not determine prune base; changes remain in " <> T.intercalate ", " (map T.pack (hrPaths req)) <> ": " <> err))
        Right parent ->
          captureOverlayCandidate run overlayRoot parent (hrPaths req) >>= \case
            Left err -> pure (Left ("could not capture prune state; changes remain in " <> T.intercalate ", " (map T.pack (hrPaths req)) <> ": " <> err))
            Right candidate ->
              captureHeld run input >>= \case
                Left err -> pure (Left ("could not save held entry; changes remain in " <> T.intercalate ", " (map T.pack (hrPaths req)) <> ": " <> err))
                Right () -> do
                  conflicts <- restoreOverlayCandidate tree run overlayRoot candidate
                  pure $
                    if null conflicts
                      then Right (hiEntry input)
                      else Left ("saved held entry " <> T.pack (hiEntry input) <> "; paths left in place: " <> T.intercalate ", " conflicts)
