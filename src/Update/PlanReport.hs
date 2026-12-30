{-# LANGUAGE OverloadedStrings #-}

-- | Collect what the plans of a command run found out about upstream tags,
-- unreadable versions and versions that wait for an architecture, and report it
-- once.
module Update.PlanReport
  ( PlanNotes,
    newPlanNotes,
    noteUpstreamTags,
    noteUnreadable,
    observePlans,
    noteFindings,
    reportPlans,
    newSkippedEbuildReport,
  )
where

import CLI.Progress (ProgressConfig (..))
import Colog (logInfo, logWarning, usingLoggerT)
import Control.Monad (when)
import Data.Aeson ((.=))
import Data.Aeson.Types (Pair)
import Data.Foldable (for_)
import Data.Function (on)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.List (nubBy, partition, sortBy, sortOn)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock (UTCTime, getCurrentTime)
import Data.Time.Format.ISO8601 (iso8601Show)
import Metrics.Core (Metrics (..), setCount)
import Overlay.Types (Ebuild (..))
import Overlay.Version (parseEbuildVersion, renderPV, samePV)
import Update.Deps.Plan (DepsPlanOps (..))
import Update.Go.Plan (isLivePackageVersion, newestFirst)
import Update.OverlayTree (newTreeLock, readEbuild, withOverlayTreeChecked)
import Update.Requirement (UnreadableVersion (..))
import Update.TagGuard (tagFindings)
import Update.Types (PackageKey, packageKeyText)
import Update.UpstreamTag (FindingLevel (..), TagFinding (..), TagReason (..), UpstreamTags)

-- | What one plan of a package said.
data Note a = Note
  { -- | From a check-cache entry instead of a live plan.
    noCached :: Bool,
    noSeen :: a
  }

type Notes a = IORef (Map.Map PackageKey [Note a])

-- | Every plan of one command run. A package can have more than one: a Bun
-- package is also planned against the next bun-bin.
data PlanNotes = PlanNotes
  { pnTags :: Notes UpstreamTags,
    pnUnreadable :: Notes [UnreadableVersion],
    pnWaiting :: IORef (Map.Map PackageKey Text)
  }

newPlanNotes :: IO PlanNotes
newPlanNotes = PlanNotes <$> newIORef Map.empty <*> newIORef Map.empty <*> newIORef Map.empty

noteUpstreamTags :: PlanNotes -> PackageKey -> Bool -> UpstreamTags -> IO ()
noteUpstreamTags = addNote . pnTags

noteUnreadable :: PlanNotes -> PackageKey -> Bool -> [UnreadableVersion] -> IO ()
noteUnreadable = addNote . pnUnreadable

addNote :: Notes a -> PackageKey -> Bool -> a -> IO ()
addNote ref key cached seen =
  atomicModifyIORef' ref (\m -> (Map.insertWith (<>) key [Note cached seen] m, ()))

-- | Each package's notes, those of live plans first.
readNotes :: Notes a -> IO [(PackageKey, [Note a])]
readNotes ref = map (fmap (sortOn noCached)) . Map.toAscList <$> readIORef ref

-- | Plan with these ops and collect what planning sees.
observePlans :: PlanNotes -> DepsPlanOps -> DepsPlanOps
observePlans notes ops =
  ops
    { dpoOnUpstreamTags = noteUpstreamTags notes,
      dpoOnUnreadable = noteUnreadable notes,
      dpoOnWaiting = \key note -> atomicModifyIORef' (pnWaiting notes) (\m -> (Map.insert key note m, ()))
    }

-- | Findings at time @now@, one per package, version and tag. A listing wins
-- over a cache entry.
noteFindings ::
  UTCTime ->
  PlanNotes ->
  -- | Local ebuilds.
  Map.Map PackageKey [Ebuild] ->
  IO [(PackageKey, TagFinding)]
noteFindings now notes byPkg = do
  noted <- readNotes (pnTags notes)
  concat <$> mapM (uncurry packageFindings) noted
  where
    packageFindings key tagNotes = do
      let ebuilds = Map.findWithDefault [] key byPkg
          pn = case ebuilds of
            e : _ -> ebuildPackage e
            [] -> ""
      locals <- concat <$> mapM localBody ebuilds
      pure
        [ (key, finding)
        | finding <-
            nubBy
              (\a b -> tfVersion a == tfVersion b && tfTag a == tfTag b)
              (concat [tagFindings (noCached n) now (noSeen n) pn locals | n <- tagNotes])
        ]
    localBody e
      | isLivePackageVersion ver = pure []
      | otherwise = do
          lock <- newTreeLock
          body <- withOverlayTreeChecked lock (\tree -> readEbuild tree (ebuildPath e))
          -- Planning reports an unreadable ebuild.
          pure (either (const []) (\txt -> [(ver, txt)]) body)
      where
        ver = parseEbuildVersion (ebuildVersion e)

-- | Log and record what the plans of the run found, each thing once.
reportPlans ::
  ProgressConfig ->
  -- | How the command words a tag finding.
  (PackageKey -> TagFinding -> Text) ->
  PlanNotes ->
  Map.Map PackageKey [Ebuild] ->
  IO ()
reportPlans pcfg message notes byPkg = do
  reportTagFindings pcfg message notes byPkg
  reportUnreadable pcfg notes
  waiting <- readIORef (pnWaiting notes)
  usingLoggerT (pcLogger pcfg) $
    for_ (Map.toAscList waiting) $ \(key, note) ->
      logWarning (packageKeyText key <> ": " <> note)

-- | A reporter for ebuilds of the managed Gentoo tree that were left out
-- because they cannot be read. It warns about each file once, however often a
-- run reads it.
newSkippedEbuildReport :: (Text -> IO ()) -> IO ([Text] -> IO ())
newSkippedEbuildReport warn = do
  seen <- newIORef Set.empty
  pure $ mapM_ $ \reason -> do
    new <- atomicModifyIORef' seen (\s -> (Set.insert reason s, Set.notMember reason s))
    when new (warn ("skipped a Gentoo ebuild: " <> reason))

-- | One warning for each package with versions that were skipped because their
-- requirement cannot be read. The older ones are logged at info level.
reportUnreadable :: ProgressConfig -> PlanNotes -> IO ()
reportUnreadable pcfg notes = do
  noted <- readNotes (pnUnreadable notes)
  let metrics = pcMetrics pcfg
      say = usingLoggerT (pcLogger pcfg)
      skipped = [(key, versions) | (key, planNotes) <- noted, let versions = merged planNotes]
  for_ skipped $ \(key, versions) -> do
    let line version more = packageKeyText key <> ": skipped " <> renderPV (urVersion version) <> more <> ": " <> urReason version
    case map noSeen versions of
      [] -> pure ()
      newest : older -> do
        say (logWarning (line newest (if null older then "" else " and " <> T.pack (show (length older)) <> " more")))
        for_ older $ \version -> say (logInfo (line version ""))
    for_ versions $ \(Note cached version) ->
      mEvent
        metrics
        "unreadable_version"
        [ "package" .= packageKeyText key,
          "version" .= renderPV (urVersion version),
          "reason" .= urReason version,
          "from_cache" .= cached
        ]
  setCount metrics "unreadable_versions" (sum (map (length . snd) skipped))
  where
    -- Each version once, newest first.
    merged planNotes =
      sortBy
        (newestFirst `on` (urVersion . noSeen))
        (nubBy (samePV `on` (urVersion . noSeen)) [Note cached version | Note cached versions <- planNotes, version <- versions])

reportTagFindings ::
  ProgressConfig ->
  (PackageKey -> TagFinding -> Text) ->
  PlanNotes ->
  Map.Map PackageKey [Ebuild] ->
  IO ()
reportTagFindings pcfg message notes byPkg = do
  now <- getCurrentTime
  found <- noteFindings now notes byPkg
  let metrics = pcMetrics pcfg
  for_ found $ \(key, finding) -> do
    let say = case tfLevel finding of
          FindingInfo -> logInfo
          FindingWarning -> logWarning
    usingLoggerT (pcLogger pcfg) (say (message key finding))
    mEvent metrics "upstream_tag" (findingAttrs key finding)
  let (unreleased, changed) = partition (isNoRelease . tfReason . snd) found
  setCount metrics "upstream_tags.no_release" (length unreleased)
  setCount metrics "upstream_tags.changed" (length changed)
  where
    isNoRelease = \case
      NoFullRelease _ -> True
      TagMoved _ _ -> False
      TagMissing _ -> False

findingAttrs :: PackageKey -> TagFinding -> [Pair]
findingAttrs key finding =
  [ "package" .= packageKeyText key,
    "version" .= renderPV (tfVersion finding),
    "tag" .= tfTag finding,
    "reason" .= reason,
    "level" .= level,
    "from_cache" .= tfCached finding
  ]
    <> details
  where
    level :: Text
    level = case tfLevel finding of
      FindingInfo -> "info"
      FindingWarning -> "warning"
    (reason, details) = case tfReason finding of
      NoFullRelease date -> ("no-release" :: Text, ["commit_date" .= iso8601Show d | Just d <- [date]])
      TagMoved recorded current -> ("moved", ["recorded_commit" .= recorded, "current_commit" .= current])
      TagMissing recorded -> ("missing", ["recorded_commit" .= recorded])
