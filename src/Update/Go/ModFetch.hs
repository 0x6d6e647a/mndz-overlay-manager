{-# LANGUAGE OverloadedStrings #-}

module Update.Go.ModFetch
  ( GoModKey (..),
    GoModFetcher,
    fetchGoModAtTag,
    parseGoReqFromMod,
    fetchGoReq,
  )
where

import Data.Text (Text)
import Data.Text qualified as T
import System.FilePath (normalise)
import Update.Go.Version (parseGoModGoDirective)
import Update.Requirement (Requirement (..))
import Update.UpstreamFile (UpstreamFile (..), UpstreamFiles, fetchFileAtTag)

-- | Which go.mod to read: the one in a subdirectory of a repository at a tag.
data GoModKey = GoModKey
  { gmkOwner :: Text,
    gmkRepo :: Text,
    gmkTag :: Text,
    gmkSubdir :: Maybe FilePath
  }
  deriving (Eq, Show)

-- | Fetch a go.mod. Injectable for tests.
type GoModFetcher = GoModKey -> IO UpstreamFile

-- | Parse @go@ directive version from go.mod body.
parseGoReqFromMod :: Text -> Maybe Text
parseGoReqFromMod = parseGoModGoDirective

-- | The @go@ directive of a go.mod. A failed fetch is an error.
fetchGoReq :: GoModFetcher -> GoModKey -> IO (Either Text (Requirement Text))
fetchGoReq fetch key = do
  fetched <- fetch key
  pure $ case fetched of
    FileMissing -> Right (Unreadable ("tag " <> gmkTag key <> " has no " <> path))
    FileFailed err -> Left err
    FileBody body ->
      Right (maybe (Unreadable (path <> " has no readable go version")) Readable (parseGoReqFromMod body))
  where
    path = T.pack (goModPath key)

-- | Path of the go.mod in the repository.
goModPath :: GoModKey -> FilePath
goModPath key =
  case dropWhile (== '/') . normalise <$> gmkSubdir key of
    Just sub | not (null sub) -> sub <> "/go.mod"
    _ -> "go.mod"

-- | Read the go.mod of a tag.
fetchGoModAtTag :: UpstreamFiles -> GoModFetcher
fetchGoModAtTag files key =
  fetchFileAtTag files (gmkOwner key) (gmkRepo key) (gmkTag key) (goModPath key)
