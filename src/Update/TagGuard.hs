{-# LANGUAGE OverloadedStrings #-}

-- | Which upstream tags planning trusts for new versions, and what changed
-- behind the tags of published ones.
module Update.TagGuard
  ( VersionGate (..),
    gateVersion,
    newestLocalDate,
    collectUpstreamTags,
    TagChange (..),
    ebuildTagChange,
    tagFindings,
    tagFindingMessage,
    tagChangeRefusal,
  )
where

import Data.List (find)
import Data.Maybe (listToMaybe)
import Data.Text (Text)
import Data.Time.Clock (UTCTime, diffUTCTime, nominalDay)
import Overlay.Version (EbuildVersion (..), comparePV, renderPV, renderPVNoRev, samePV)
import Update.EbuildEdit (TagArchive (..), ebuildTagArchive, ebuildUpstreamCommit)
import Update.Types (PackageKey, UpdateSource (..), packageKeyText)
import Update.UpstreamTag
  ( FindingLevel (..),
    ReleaseLookup (..),
    SkippedVersion (..),
    TagFinding (..),
    TagReason (..),
    UpstreamTags (..),
    UpstreamVersion (..),
  )

data VersionGate
  = TryVersion
  | SkipVersion SkippedVersion
  deriving (Eq, Show)

-- | Whether planning may probe @pv@. Only a version newer than every local
-- one is looked up, and only for a GitHub source. 'Left' is a failed lookup,
-- which says nothing about the release.
gateVersion ::
  ReleaseLookup ->
  UpdateSource ->
  -- | Local non-live versions.
  [EbuildVersion] ->
  -- | Listed upstream versions.
  [UpstreamVersion] ->
  EbuildVersion ->
  IO (Either Text VersionGate)
gateVersion releases src locals listed pv =
  case src of
    GitHub owner repo prefix
      | all (\local -> comparePV local pv == Just LT) locals,
        Just upstream <- upstreamFor prefix listed pv,
        Just tag <- upTag upstream -> do
          found <- rlFullRelease releases owner repo tag
          case found of
            Left err -> pure (Left err)
            Right True -> pure (Right TryVersion)
            Right False -> do
              date <- maybe (pure Nothing) (rlCommitDate releases owner repo) (upCommit upstream)
              pure . Right . SkipVersion $
                SkippedVersion {svVersion = pv, svTag = tag, svCommitDate = date}
    _ -> pure (Right TryVersion)

-- | The listed entry for a version. When two tags parse to it, the one that
-- is the policy prefix plus the PV wins, since ebuilds download that one.
upstreamFor :: Text -> [UpstreamVersion] -> EbuildVersion -> Maybe UpstreamVersion
upstreamFor prefix listed pv =
  case find ((== Just canonical) . upTag) same of
    Just entry -> Just entry
    Nothing -> listToMaybe same
  where
    same = filter (samePV pv . upVersion) listed
    canonical = prefix <> renderPVNoRev pv

-- | When the commit of the newest local version was made, by its live tag.
newestLocalDate :: ReleaseLookup -> UpdateSource -> [EbuildVersion] -> [UpstreamVersion] -> IO (Maybe UTCTime)
newestLocalDate releases src locals listed =
  case (src, newest) of
    (GitHub owner repo prefix, local : _)
      | Just commit <- upCommit =<< upstreamFor prefix listed local -> rlCommitDate releases owner repo commit
    _ -> pure Nothing
  where
    newest = [local | local <- locals, not (any (\other -> comparePV local other == Just LT) locals)]

-- | Keep the tags of @wanted@ versions (local and planned).
collectUpstreamTags :: [EbuildVersion] -> [UpstreamVersion] -> [SkippedVersion] -> Maybe UTCTime -> UpstreamTags
collectUpstreamTags wanted listed skipped localDate =
  UpstreamTags
    { utSkipped = skipped,
      utKnown = [entry | entry <- listed, any (samePV (upVersion entry)) wanted],
      utLocalDate = localDate
    }

-- | A tag that no longer leads to the commit an ebuild records.
data TagChange = TagChange
  { tcTag :: Text,
    tcRecorded :: Text,
    -- | 'Nothing' when the tag no longer exists.
    tcCurrent :: Maybe Text
  }
  deriving (Eq, Show)

-- | Compare the commit an ebuild records with its upstream tag. An ebuild
-- without a commit line or a tag archive is not checked, and neither is a
-- version that no listing can contain.
ebuildTagChange :: UpstreamTags -> Text -> EbuildVersion -> Text -> Maybe TagChange
ebuildTagChange _ _ (Raw _) _ = Nothing
ebuildTagChange tags pn ver body = do
  recorded <- ebuildUpstreamCommit body
  tag <- taTag <$> ebuildTagArchive pn (renderPVNoRev ver) body
  let change = TagChange tag recorded
  case find ((== Just tag) . upTag) (utKnown tags) of
    Nothing -> Just (change Nothing)
    Just entry -> case upCommit entry of
      Just current | current /= recorded -> Just (change (Just current))
      _ -> Nothing

-- | What the operator should hear about a package's tags at time @now@:
-- skipped versions, then local versions whose tag moved or is gone.
tagFindings ::
  -- | The tags come from a check-cache entry.
  Bool ->
  UTCTime ->
  UpstreamTags ->
  -- | Package name.
  Text ->
  -- | Local non-live versions with their ebuild texts.
  [(EbuildVersion, Text)] ->
  [TagFinding]
tagFindings cached now tags pn locals =
  map skippedFinding (utSkipped tags)
    <> [ TagFinding
           { tfVersion = ver,
             tfTag = tcTag change,
             tfReason = maybe (TagMissing recorded) (TagMoved recorded) (tcCurrent change),
             tfLevel = FindingWarning,
             tfCached = cached
           }
       | (ver, body) <- locals,
         Just change <- [ebuildTagChange tags pn ver body],
         let recorded = tcRecorded change
       ]
  where
    skippedFinding skip =
      TagFinding
        { tfVersion = svVersion skip,
          tfTag = svTag skip,
          tfReason = NoFullRelease (svCommitDate skip),
          tfLevel = maybe FindingWarning ageLevel (svCommitDate skip),
          tfCached = cached
        }
    -- Upstream may still be building the release of a new tag.
    ageLevel date
      | diffUTCTime now date <= nominalDay = FindingInfo
      -- An old tag whose name only looks newer than the local version.
      | Just localDate <- utLocalDate tags, date < localDate = FindingInfo
      | otherwise = FindingWarning

tagFindingMessage :: PackageKey -> TagFinding -> Text
tagFindingMessage key finding =
  packageKeyText key <> ": " <> case tfReason finding of
    NoFullRelease _ ->
      "skipped " <> version <> ": tag " <> tfTag finding <> " has no full GitHub release"
    TagMoved recorded current ->
      "upstream tag "
        <> tfTag finding
        <> " of "
        <> version
        <> " moved from commit "
        <> recorded
        <> " to "
        <> current
        <> "; run "
        <> rebuildCommand key
        <> " to accept the new source"
    TagMissing recorded ->
      "upstream tag "
        <> tfTag finding
        <> " of "
        <> version
        <> " no longer exists (recorded commit "
        <> recorded
        <> "); if upstream publishes it again, run "
        <> rebuildCommand key
  where
    version = renderPV (tfVersion finding)

-- | Why @update@ does not write a new revision of a version whose tag changed.
tagChangeRefusal :: PackageKey -> TagChange -> Text
tagChangeRefusal key change =
  "upstream tag "
    <> tcTag change
    <> case tcCurrent change of
      Just current -> " moved from commit " <> tcRecorded change <> " to " <> current
      Nothing -> " no longer exists (recorded commit " <> tcRecorded change <> ")"
    <> ", so this version is not revised; "
    <> rebuildCommand key
    <> " accepts a new source"

rebuildCommand :: PackageKey -> Text
rebuildCommand key = "`rebuild " <> packageKeyText key <> "`"
