{-# LANGUAGE OverloadedStrings #-}

module Update.Assets.Layout
  ( SidecarPaths (..),
    sidecarPaths,
    packageAssetsDir,
    DistfileKind (..),
    distfileKindForEcosystem,
    distfileTarballName,
    vendorTarballName,
    depsTarballName,
    cratesTarballName,
    modelsDistfileName,
    AssetsPlan (..),
    localAssets,
    assetsRevision,
    assetVersion,
    releaseTag,
    releaseName,
    commitMessage,
    rustyV8DirName,
    rustyV8SidecarPaths,
    rustyV8SnapshotBasename,
    rustyV8ReleaseTag,
    rustyV8ReleaseName,
    rustyV8CommitMessage,
  )
where

import Data.Maybe (fromMaybe, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Version (EbuildVersion, renderPVNoRev, samePV)
import System.FilePath ((</>))
import Update.Types (EcosystemSpec (..))

-- | Absolute (or assets-root-relative) paths for the three sidecars.
data SidecarPaths = SidecarPaths
  { spSha256 :: FilePath,
    spSha512 :: FilePath,
    spB3 :: FilePath
  }
  deriving (Eq, Show)

packageAssetsDir :: FilePath -> Text -> Text -> FilePath
packageAssetsDir assetsRoot category package =
  assetsRoot </> T.unpack category </> T.unpack package

-- | @{category}/{package}/{distfile}.{sha256,sha512,b3}@ under assets root.
sidecarPaths :: FilePath -> Text -> Text -> FilePath -> SidecarPaths
sidecarPaths assetsRoot category package distfile =
  let dir = packageAssetsDir assetsRoot category package
   in SidecarPaths
        { spSha256 = dir </> distfile <> ".sha256",
          spSha512 = dir </> distfile <> ".sha512",
          spB3 = dir </> distfile <> ".b3"
        }

-- | Distfile kind for assets release basenames.
data DistfileKind
  = VendorDist
  | DepsDist
  | CratesDist
  deriving (Eq, Show)

distfileKindForEcosystem :: EcosystemSpec -> DistfileKind
distfileKindForEcosystem (Go _) = VendorDist
distfileKindForEcosystem NpmEco = DepsDist
distfileKindForEcosystem Bun = DepsDist
distfileKindForEcosystem Cargo {} = CratesDist
distfileKindForEcosystem Sbcl = DepsDist
distfileKindForEcosystem (Uv _) = DepsDist
distfileKindForEcosystem (Pdm _) = DepsDist

-- | @{pn}-{pv}-vendor|deps|crates.tar.xz@ (overlay PN, never npm scope / Cargo.toml name).
distfileTarballName :: DistfileKind -> Text -> Text -> FilePath
distfileTarballName kind pn pv =
  T.unpack pn <> "-" <> T.unpack pv <> suffix
  where
    suffix = case kind of
      VendorDist -> "-vendor.tar.xz"
      DepsDist -> "-deps.tar.xz"
      CratesDist -> "-crates.tar.xz"

-- | Go vendor distfile basename (always overlay PN).
vendorTarballName :: Text -> Text -> FilePath
vendorTarballName = distfileTarballName VendorDist

-- | npm/Bun deps distfile basename (always overlay PN).
depsTarballName :: Text -> Text -> FilePath
depsTarballName = distfileTarballName DepsDist

-- | Cargo crates distfile basename (always overlay PN).
cratesTarballName :: Text -> Text -> FilePath
cratesTarballName = distfileTarballName CratesDist

-- | Models.dev API snapshot basename: @{pn}-{pv}-models.json@.
modelsDistfileName :: Text -> Text -> FilePath
modelsDistfileName pn pv =
  T.unpack pn <> "-" <> T.unpack pv <> "-models.json"

-- | Which assets revisions a package's units use.
data AssetsPlan = AssetsPlan
  { -- | Revision suffix by version. A version without one is not listed.
    aplRevisions :: [(EbuildVersion, Text)],
    -- | @rebuild@: the revisions are new, and upstream files are downloaded
    -- again.
    aplRebuild :: Bool
  }
  deriving (Eq, Show)

-- | The revisions that the local ebuilds already have.
localAssets :: [(EbuildVersion, Text)] -> AssetsPlan
localAssets revs = AssetsPlan {aplRevisions = revs, aplRebuild = False}

assetsRevision :: AssetsPlan -> EbuildVersion -> Maybe Text
assetsRevision assets ver = listToMaybe [rev | (pv, rev) <- aplRevisions assets, samePV pv ver]

-- | The version in a unit's release tag and distfile names: the PV followed
-- by its assets revision, if it has one.
assetVersion :: AssetsPlan -> EbuildVersion -> Text
assetVersion assets ver =
  renderPVNoRev ver <> fromMaybe "" (assetsRevision assets ver)

releaseTag :: Text -> Text -> Text
releaseTag pn pv = pn <> "-" <> pv

releaseName :: Text -> Text -> Text -> Text
releaseName category pn pv =
  category <> "/" <> pn <> "-" <> pv

commitMessage :: Text -> Text -> Text -> Text
commitMessage category pn pv =
  category <> "/" <> pn <> ": " <> pv

-- | Pin-keyed rusty-v8 identity is not an overlay @{category}/{package}@.
rustyV8DirName :: FilePath
rustyV8DirName = "rusty-v8"

-- | @{assets-root}/rusty-v8/{distfile}.{sha256,sha512,b3}@.
rustyV8SidecarPaths :: FilePath -> FilePath -> SidecarPaths
rustyV8SidecarPaths assetsRoot distfile =
  let dir = assetsRoot </> rustyV8DirName
   in SidecarPaths
        { spSha256 = dir </> distfile <> ".sha256",
          spSha512 = dir </> distfile <> ".sha512",
          spB3 = dir </> distfile <> ".b3"
        }

-- | rusty_v8+submodules snapshot basename keyed by crates.io @v8@ version.
rustyV8SnapshotBasename :: Text -> FilePath
rustyV8SnapshotBasename ver =
  T.unpack ("rusty-v8-" <> ver <> "-with-submodules.tar.xz")

-- | GitHub @tag_name@ for a rusty_v8 snapshot (crate version, not overlay PV).
rustyV8ReleaseTag :: Text -> Text
rustyV8ReleaseTag ver = "rusty-v8-" <> ver

-- | GitHub release @name@ equals the tag (not @{category}/{pn}-{pv}@).
rustyV8ReleaseName :: Text -> Text
rustyV8ReleaseName = rustyV8ReleaseTag

-- | Assets commit / release body: @rusty-v8: ${ver}@.
rustyV8CommitMessage :: Text -> Text
rustyV8CommitMessage ver = "rusty-v8: " <> ver
