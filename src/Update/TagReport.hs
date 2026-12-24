{-# LANGUAGE OverloadedStrings #-}

-- | Collect the upstream tags a command run saw, and report the findings.
module Update.TagReport
  ( TagNotes,
    newTagNotes,
    noteUpstreamTags,
    observeTags,
    noteFindings,
    reportTagFindings,
  )
where

import CLI.Progress (ProgressConfig (..))
import Colog (logInfo, logWarning, usingLoggerT)
import Data.Aeson ((.=))
import Data.Aeson.Types (Pair)
import Data.Foldable (for_)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.List (nubBy, partition)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Time.Clock (UTCTime, getCurrentTime)
import Data.Time.Format.ISO8601 (iso8601Show)
import Metrics.Core (Metrics (..), setCount)
import Overlay.Types (Ebuild (..))
import Overlay.Version (parseEbuildVersion, renderPV)
import Update.Deps.Plan (DepsPlanOps (..))
import Update.Go.Plan (isLivePackageVersion)
import Update.OverlayTree (newTreeLock, readEbuild, withOverlayTreeChecked)
import Update.TagGuard (tagFindings)
import Update.Types (PackageKey, packageKeyText)
import Update.UpstreamTag (FindingLevel (..), TagFinding (..), TagReason (..), UpstreamTags)

-- | One observation of a package's tags.
data TagNote = TagNote
  { -- | From a check-cache entry instead of a listing.
    tnCached :: Bool,
    tnTags :: UpstreamTags
  }

-- | Every observation of one command run. A package can have more than one:
-- a Bun package is also planned against the next bun-bin.
newtype TagNotes = TagNotes (IORef (Map.Map PackageKey [TagNote]))

newTagNotes :: IO TagNotes
newTagNotes = TagNotes <$> newIORef Map.empty

noteUpstreamTags :: TagNotes -> PackageKey -> Bool -> UpstreamTags -> IO ()
noteUpstreamTags (TagNotes ref) key cached tags =
  atomicModifyIORef' ref (\m -> (Map.insertWith (<>) key [TagNote cached tags] m, ()))

-- | Plan with these ops and collect what planning sees.
observeTags :: TagNotes -> DepsPlanOps -> DepsPlanOps
observeTags notes ops = ops {dpoOnUpstreamTags = noteUpstreamTags notes}

-- | Findings at time @now@, one per package, version and tag. A listing wins
-- over a cache entry.
noteFindings ::
  UTCTime ->
  TagNotes ->
  -- | Local ebuilds.
  Map.Map PackageKey [Ebuild] ->
  IO [(PackageKey, TagFinding)]
noteFindings now (TagNotes ref) byPkg = do
  noted <- readIORef ref
  concat <$> mapM (uncurry packageFindings) (Map.toAscList noted)
  where
    packageFindings key tagNotes = do
      let ebuilds = Map.findWithDefault [] key byPkg
          pn = case ebuilds of
            e : _ -> ebuildPackage e
            [] -> ""
          (cached, live) = partition tnCached tagNotes
      locals <- concat <$> mapM localBody ebuilds
      pure
        [ (key, finding)
        | finding <-
            nubBy
              (\a b -> tfVersion a == tfVersion b && tfTag a == tfTag b)
              (concat [tagFindings (tnCached n) now (tnTags n) pn locals | n <- live <> cached])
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

-- | Log and record each finding of the run once.
reportTagFindings ::
  ProgressConfig ->
  -- | How the command words a finding.
  (PackageKey -> TagFinding -> Text) ->
  TagNotes ->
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
