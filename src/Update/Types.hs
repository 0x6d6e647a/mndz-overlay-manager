{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

module Update.Types
  ( UpdateSource (..),
    PackageKey (..),
    packageKeyText,
    mkPackageKey,
    splitPackageKey,
    OutdatedLine (..),
    formatOutdatedLine,
    formatRemoval,
    UpdateStatus (..),
    UpdateReport (..),
    reportNeedsWork,
    Fetcher,
    EcosystemSpec (..),
    CargoSource (..),
    UpdateTechnique (..),
    PackagePolicy (..),
    ReleaseChannel (..),
    SuccessLine (..),
    ApplyOutcome (..),
    outcomeIsHardFail,
    techniqueNeedsAssets,
    ecosystemIsGo,
    ecosystemIsNpm,
    ecosystemIsBun,
    ecosystemIsCargo,
    ecosystemIsSbcl,
    ecosystemIsUv,
    ecosystemIsPdm,
  )
where

import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Version (EbuildVersion, prettyVersion, renderPVNoRev)

-- | Where to fetch the latest upstream version.
data UpdateSource
  = GitHub
      { ghOwner :: Text,
        ghRepo :: Text,
        ghTagPrefix :: Text
      }
  | Npm
      { npmPackage :: Text
      }
  | Http
      { httpPrimary :: Text,
        httpFallback :: Maybe Text
      }
  | -- | JSON object body. Every URL must yield the same version field.
    HttpJson
      { httpJsonUrls :: [Text],
        httpJsonField :: Text
      }
  | -- | Debian package name, and one @Packages@ index per architecture. The
    -- version is the newest one that every index lists.
    AptIndex
      { aptPackage :: Text,
        aptIndexUrls :: [Text]
      }
  deriving (Eq, Ord, Show)

-- | @category/package@ key.
newtype PackageKey = PackageKey {unPackageKey :: Text}
  deriving (Eq, Ord, Show)

packageKeyText :: PackageKey -> Text
packageKeyText = unPackageKey

mkPackageKey :: Text -> Text -> PackageKey
mkPackageKey cat pkg = PackageKey (cat <> "/" <> pkg)

-- | Split @category/package@ into category and package name.
splitPackageKey :: PackageKey -> Maybe (Text, Text)
splitPackageKey (PackageKey t) =
  case T.breakOn "/" t of
    (cat, rest)
      | not (T.null cat),
        Just ('/', pkg) <- T.uncons rest,
        not (T.null pkg) ->
          Just (cat, pkg)
    _ -> Nothing

-- | One outdated stdout line.
data OutdatedLine
  = -- | Version gap. GitMv latest lines leave the label unset.
    OutdatedLine
      { olFrom :: EbuildVersion,
        olTo :: EbuildVersion,
        -- | e.g. @Just "(dev-lang/go amd64)"@ for runtime-lane lines.
        olLabel :: Maybe Text,
        -- | Same-PV overlay/Manifest content fix (apply may reuse release assets).
        olAssetsReusable :: Bool
      }
  | -- | Non-live PV apply would delete. Revision is stripped at format time.
    OutdatedRemoval
      { orPV :: EbuildVersion
      }
  | -- | Trailing note. The package prefix is added by 'formatOutdatedLine'.
    OutdatedNote
      { onNote :: Text
      }
  deriving (Eq, Show)

-- | Operator stdout for one outdated line.
formatOutdatedLine :: PackageKey -> OutdatedLine -> Text
formatOutdatedLine key = \case
  OutdatedLine {olFrom, olTo, olLabel, olAssetsReusable} ->
    packageKeyText key
      <> " "
      <> prettyVersion olFrom
      <> " -> "
      <> prettyVersion olTo
      <> case olLabel of
        Nothing -> ""
        Just lab -> " " <> lab
      <> if olAssetsReusable then " [assets reusable]" else ""
  OutdatedRemoval {orPV} -> formatRemoval key orPV
  OutdatedNote {onNote} ->
    packageKeyText key <> ": " <> onNote

-- | The stdout line for a version that is, or would be, removed.
formatRemoval :: PackageKey -> EbuildVersion -> Text
formatRemoval key pv = packageKeyText key <> " " <> renderPVNoRev pv <> " -> removed"

data UpdateStatus
  = -- | One or more outdated transitions (non-deps: single unlabeled line).
    Outdated [OutdatedLine]
  | Ok EbuildVersion
  | -- | local, remote
    Ahead EbuildVersion EbuildVersion
  | Unconfigured
  | FetchError Text
  | -- | 'Unsupported' technique: not fetched, nothing printed. Carries the
    -- policy reason.
    SkippedUnsupported Text
  deriving (Eq, Show)

data UpdateReport = UpdateReport
  { reportKey :: PackageKey,
    reportStatus :: UpdateStatus,
    -- | Stderr warnings logged alongside the status, one per line: a
    -- keep-set failure while stdout lines are still emitted, or a release
    -- channel that is ahead of upstream.
    reportWarnings :: [Text],
    -- | Versions the last step of @update@ would remove, oldest first,
    -- whatever the status is. Printed after the lines of the status.
    reportLeftovers :: [EbuildVersion]
  }
  deriving (Eq, Show)

-- | Whether @update@ would do something for the package.
reportNeedsWork :: UpdateReport -> Bool
reportNeedsWork report = case reportStatus report of
  Outdated _ -> True
  _ -> not (null (reportLeftovers report))

-- | One success stdout line after apply/commit.
data SuccessLine
  = SuccessLine
      { slFrom :: EbuildVersion,
        slTo :: EbuildVersion,
        slLabel :: Maybe Text,
        -- | Tag of the existing release whose assets were reused, if any.
        slAssetsReused :: Maybe Text
      }
  | -- | A version that a prune unit removed.
    SuccessRemoval EbuildVersion
  deriving (Eq, Show)

-- | Injectable fetch function for tests and production.
type Fetcher = UpdateSource -> IO (Either Text EbuildVersion)

-- | Language-deps ecosystem under 'DepsAndAssets'.
data EcosystemSpec
  = -- | Optional subdirectory containing go.mod relative to repo root.
    Go (Maybe FilePath)
  | NpmEco
  | Bun
  | -- | Optional lock/workdir subdir (Cargo.lock) and package subdir (binary Cargo.toml / rust-version).
    -- 'Nothing' means repository root for that role.
    Cargo
      { cargoLockSubdir :: Maybe FilePath,
        cargoPackageSubdir :: Maybe FilePath,
        -- | Where the buildable source tree comes from at apply time.
        cargoSource :: CargoSource
      }
  | -- | Autolith-style SBCL deps tarball (@.qlot/@ + vendored fff) and @sbcl.version@ floor.
    Sbcl
  | -- | Optional subdirectory containing @uv.lock@. 'Nothing' means repository root.
    Uv {uvLockSubdir :: Maybe FilePath}
  | -- | Optional subdirectory containing @pdm.lock@. 'Nothing' means repository root.
    Pdm {pdmLockSubdir :: Maybe FilePath}
  deriving (Eq, Show)

-- | Materialize provenance for a Cargo package. Version detection and
-- tag-floor probing stay GitHub-based for every provenance.
data CargoSource
  = -- | Clone the GitHub tag and require an existing @Cargo.lock@
    -- (hk, mise, usage, codex, Storytold craft apps).
    CargoGitTag
  | -- | Clone the GitHub tag. When @Cargo.lock@ is absent at the lock root,
    -- create it with @cargo generate-lockfile@ before @pycargoebuild@.
    CargoGitTagGenerateLock
  | -- | Fetch and unpack the published crates.io @.crate@ for the target PV.
    CargoCratesIo
  deriving (Eq, Show)

-- | How (or whether) to apply a version bump in the overlay.
data UpdateTechnique
  = GitMvAndManifest
  | DepsAndAssets EcosystemSpec
  | Unsupported Text
  deriving (Eq, Show)

-- | True when the technique publishes to mndz-overlay-assets.
techniqueNeedsAssets :: UpdateTechnique -> Bool
techniqueNeedsAssets (DepsAndAssets _) = True
techniqueNeedsAssets _ = False

ecosystemIsGo :: EcosystemSpec -> Bool
ecosystemIsGo (Go _) = True
ecosystemIsGo _ = False

ecosystemIsNpm :: EcosystemSpec -> Bool
ecosystemIsNpm NpmEco = True
ecosystemIsNpm _ = False

ecosystemIsBun :: EcosystemSpec -> Bool
ecosystemIsBun Bun = True
ecosystemIsBun _ = False

ecosystemIsCargo :: EcosystemSpec -> Bool
ecosystemIsCargo Cargo {} = True
ecosystemIsCargo _ = False

ecosystemIsSbcl :: EcosystemSpec -> Bool
ecosystemIsSbcl Sbcl = True
ecosystemIsSbcl _ = False

ecosystemIsUv :: EcosystemSpec -> Bool
ecosystemIsUv Uv {} = True
ecosystemIsUv _ = False

ecosystemIsPdm :: EcosystemSpec -> Bool
ecosystemIsPdm Pdm {} = True
ecosystemIsPdm _ = False

-- | One upstream release channel of a 'GitMvAndManifest' package.
data ReleaseChannel = ReleaseChannel
  { -- | Operator-facing name, e.g. @latest@.
    rcLabel :: Text,
    rcSource :: UpdateSource
  }
  deriving (Eq, Show)

-- | Hardcoded per-package source and apply technique.
data PackagePolicy = PackagePolicy
  { -- | For a channel package, the default (first) channel's source.
    policySource :: UpdateSource,
    policyTechnique :: UpdateTechnique,
    -- | Runtime-lane arches that may participate. Empty means every arch
    -- discovered on the runtime package (current default).
    policyLaneArches :: [Text],
    -- | Ordered release channels, default first. Empty means one feed
    -- ('policySource').
    policyChannels :: [ReleaseChannel]
  }
  deriving (Eq, Show)

-- | Result of attempting to update one package (or one PV commit unit).
data ApplyOutcome
  = -- | Success means the unit is already signed-committed in overlay HEAD.
    -- Path list is for tests/logging only (not a deferred-commit contract).
    ApplySuccess PackageKey [SuccessLine] [FilePath]
  | ApplySoftSkip PackageKey Text
  | -- | message, half-applied (overlay mutated), assets already published
    ApplyHardFail PackageKey Text Bool Bool
  deriving (Eq, Show)

outcomeIsHardFail :: ApplyOutcome -> Bool
outcomeIsHardFail ApplyHardFail {} = True
outcomeIsHardFail _ = False
