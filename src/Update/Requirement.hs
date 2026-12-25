-- | What a file in the source of a version says about the runtime the version
-- needs.
module Update.Requirement
  ( Requirement (..),
    UnreadableVersion (..),
  )
where

import Data.Text (Text)
import Overlay.Version (EbuildVersion)

data Requirement a
  = Readable a
  | -- | The file is absent, or states nothing that can be read, and why. A
    -- failed download is an error instead: it says nothing about the version.
    Unreadable Text
  deriving (Eq, Show)

-- | A version whose runtime requirement cannot be read, and why.
data UnreadableVersion = UnreadableVersion
  { urVersion :: EbuildVersion,
    urReason :: Text
  }
  deriving (Eq, Show)
