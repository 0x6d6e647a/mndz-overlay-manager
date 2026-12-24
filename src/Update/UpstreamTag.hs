-- | Upstream versions with the git tag and commit they came from, and what a
-- run found out about those tags.
module Update.UpstreamTag
  ( UpstreamVersion (..),
    untaggedVersion,
    ReleaseLookup (..),
    SkippedVersion (..),
    UpstreamTags (..),
    lookupTagCommit,
    TagFinding (..),
    TagReason (..),
    FindingLevel (..),
  )
where

import Data.Maybe (listToMaybe)
import Data.Text (Text)
import Data.Time.Clock (UTCTime)
import Overlay.Version (EbuildVersion)

-- | One version an update source offers. An npm version has no tag.
data UpstreamVersion = UpstreamVersion
  { upVersion :: EbuildVersion,
    -- | Tag name in its upstream spelling.
    upTag :: Maybe Text,
    -- | Commit the tag points to (the peeled commit of an annotated tag).
    upCommit :: Maybe Text
  }
  deriving (Eq, Ord, Show)

-- | A version from a source without git tags.
untaggedVersion :: EbuildVersion -> UpstreamVersion
untaggedVersion ver = UpstreamVersion {upVersion = ver, upTag = Nothing, upCommit = Nothing}

-- | GitHub lookups that decide whether planning may use a new version. The
-- first two arguments are the repository's owner and name.
data ReleaseLookup = ReleaseLookup
  { -- | Whether a tag has a published release that is neither a draft nor a
    -- prerelease. No release at all is 'False', any other failure 'Left'.
    rlFullRelease :: Text -> Text -> Text -> IO (Either Text Bool),
    -- | When a commit was made. 'Nothing' when it cannot be read.
    rlCommitDate :: Text -> Text -> Text -> IO (Maybe UTCTime)
  }

-- | A newer version that planning passed over because its tag has no full
-- GitHub release.
data SkippedVersion = SkippedVersion
  { svVersion :: EbuildVersion,
    svTag :: Text,
    svCommitDate :: Maybe UTCTime
  }
  deriving (Eq, Show)

-- | What planning learned about a GitHub source's tags.
data UpstreamTags = UpstreamTags
  { utSkipped :: [SkippedVersion],
    -- | Tags of the local and planned versions. A local version whose tag is
    -- not here has none upstream.
    utKnown :: [UpstreamVersion],
    -- | When the newest local version's commit was made. Read only when a
    -- version was skipped.
    utLocalDate :: Maybe UTCTime
  }
  deriving (Eq, Show)

-- | Commit of a tag, by its exact name.
lookupTagCommit :: UpstreamTags -> Text -> Maybe Text
lookupTagCommit tags name =
  listToMaybe [commit | UpstreamVersion {upTag = Just t, upCommit = Just commit} <- utKnown tags, t == name]

data FindingLevel = FindingInfo | FindingWarning
  deriving (Eq, Show)

data TagReason
  = -- | Date of the tag's commit, when known.
    NoFullRelease (Maybe UTCTime)
  | -- | Recorded commit, current commit.
    TagMoved Text Text
  | -- | Recorded commit. The tag no longer exists.
    TagMissing Text
  deriving (Eq, Show)

-- | One thing worth telling the operator about an upstream tag.
data TagFinding = TagFinding
  { tfVersion :: EbuildVersion,
    tfTag :: Text,
    tfReason :: TagReason,
    tfLevel :: FindingLevel,
    -- | The finding rests on a check-cache entry instead of a live listing.
    tfCached :: Bool
  }
  deriving (Eq, Show)
