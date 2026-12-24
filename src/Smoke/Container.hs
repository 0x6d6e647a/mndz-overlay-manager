{-# LANGUAGE OverloadedStrings #-}

-- | The container of one smoke run: create and remove, Portage
-- configuration and the check user, the sandbox probe, the emerge steps,
-- network attach and detach, and the checks.
--
-- Every Docker call goes through the injected 'CommandRunner'.
module Smoke.Container
  ( -- * Configuration
    SmokeContainerCfg (..),
    OverlayMount (..),
    StagedFetch (..),
    overlayMountArgs,
    smokeBinpkgsVolume,
    prefixBinpkgsVolume,
    prefixBinpkgsRoot,
    smokeDistfilesVolume,
    smokeDistDir,
    checkUser,
    checkHome,
    checkUidFor,
    prefixCheckUidFor,
    smokeContainerName,
    smokeCreateArgs,

    -- * Portage configuration
    portageConfigFiles,
    makeConfLines,
    prefixMakeConfLines,
    setupScript,
    prefixSetupScript,
    runSetupScript,

    -- * Disk measurements
    diskHookSetupLines,
    diskReportScript,
    DiskReport (..),
    parseDiskReport,
    diskReportAttrs,

    -- * Fetch shim
    FetchShimPaths (..),
    fetchShimPaths,
    stagedMountTarget,
    fetchShimScript,
    fetchMakeConfLines,
    fetchShimSetupLines,

    -- * Sandbox probe
    sandboxProbeArgs,
    sandboxProbeMessage,
    runSandboxProbe,

    -- * Emerge steps
    prefixOwnerArgv,
    dependenciesArgv,
    packageArgv,
    extrasArgv,

    -- * Session
    ExecUser (..),
    SmokeSession (..),
    smokeExecArgs,
    withSmokeContainer,

    -- * One run
    FailStage (..),
    RunResult (..),
    RunOutcome (..),
    runOutcomeSpan,
    renderFailStage,
    runLogDir,
    performRun,
    runNotStarted,
  )
where

import Control.Exception (finally)
import Control.Monad (void, when)
import Control.Monad.Trans.Except (runExceptT)
import Data.Aeson (object, (.=))
import Data.Aeson.Types (Pair)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.List (find, isPrefixOf)
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import GHC.Clock (getMonotonicTimeNSec)
import Metrics.Container (CgroupRoots)
import Metrics.Core (Attrs, Metrics (..), trySync, withSpan)
import Metrics.Core qualified as Metrics
import Metrics.Failure (stripAnsi)
import Metrics.Process (timeWrapArgs)
import Overlay.Types (Ebuild (..), ebuildAtom)
import Overlay.Version (renderPV, renderPVNoRev)
import Portage.MakeOpts (configureMakeOpts)
import Process.Owner (Owner, labelFlags)
import Process.Priority (EffectivePriority, defaultEffectivePriority, priorityToolCheck, priorityWrap)
import Smoke.Check
  ( CheckCtx (..),
    CheckIO (..),
    CheckResult (..),
    Command (..),
    Outcome (..),
    SmokeDef (..),
    failedCheckNames,
    runChecks,
  )
import Smoke.CompileCache
  ( Apply (..),
    CacheLayout (..),
    CacheReport (..),
    CacheState,
    CacheUse (..),
    HelperCfg (..),
    TrimCheck,
    applyScript,
    cacheLayoutFor,
    cacheMakeConfLines,
    cacheSetupLines,
    cacheStartScript,
    ccacheConf,
    ccacheConfPath,
    claimGoCheck,
    compileCacheMounts,
    compileCacheVolume,
    confcacheMarkerScript,
    configureCacheNote,
    goTrimCheckScript,
    goVersionScript,
    helperArgs,
    observeStart,
    parseReport,
    parseTrimCheck,
    portageBashrc,
    prefixBindScript,
    reportScript,
    withCacheSetup,
  )
import Smoke.Plan
  ( RunLanguages (..),
    RuntimeCap (..),
    SmokeRun (..),
    runAtom,
    runtimeCapPackages,
  )
import Smoke.Prefix.Recipe (prefixEnvWrapper, prefixEprefix, prefixOwner, prefixOwnerHome, pruneBinpkgKeysLine)
import Smoke.Runtime (initialTargets, resolveRuntime, verifyRuntime)
import Smoke.Tree (dockerSafe, shellQuote)
import Smoke.Type (SmokeType (..), smokeTypeLabel)
import System.Directory (createDirectoryIfMissing)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import Update.Process
  ( CommandRunner,
    Measure (..),
    ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
    Teardown,
  )
import Update.Process.Docker
  ( inspectRunning,
    measuredContainerExec,
    registerContainerCgroup,
    snapshotContainer,
    waitUntilRunning,
    withPackageContainer,
  )
import Update.Runtime.Ceilings (KeywordTier (..))
import Update.Types (PackageKey, packageKeyText)

data SmokeContainerCfg = SmokeContainerCfg
  { sccRunId :: String,
    -- | This command, recorded on the owner labels.
    sccOwner :: Owner,
    -- | Smoke image tag.
    sccImage :: String,
    -- | Tree snapshot image tag.
    sccSnapshot :: String,
    -- | What is mounted read-only at @/var/db/repos/mndz@.
    sccOverlay :: OverlayMount,
    -- | Run metrics @time/@ directory when recording.
    sccTimeDir :: Maybe FilePath,
    -- | Operator uid (the check user's uid, unless 0).
    sccOperatorUid :: Int,
    -- | Resolved @--jobs@.
    sccJobs :: Int,
    -- | Every overlay @category/package@, excluded from binary packages.
    sccOverlayNames :: [Text],
    -- | Compile cache use for this command's runs.
    sccCache :: CacheUse,
    -- | The manager's effective priority, applied to every workload exec.
    sccPriority :: EffectivePriority,
    -- | The smoke type of this command's runs and probe.
    sccType :: SmokeType,
    -- | The prefix toolchain key (@glibc-\<ver\>-gcc\<major\>@) its
    -- binary packages are stored under; empty for native runs.
    sccPrefixToolchain :: Text,
    -- | How the run's container is removed ('plainTeardown' outside @update@).
    sccTeardown :: Teardown
  }
  deriving (Eq, Show)

-- | The overlay of a run's container, always mounted read-only.
data OverlayMount
  = -- | The effective overlay worktree (absolute), for standalone @smoke@.
    WorktreeMount FilePath
  | -- | A gated unit's overlay snapshot (absolute) and, when the unit has
    -- unpublished distfiles, how they are served.
    SnapshotMount FilePath (Maybe StagedFetch)
  deriving (Eq, Show)

-- | Distfiles staged for a gated run.
data StagedFetch = StagedFetch
  { -- | Host directory holding exactly the unit's distfiles.
    sfDir :: FilePath,
    -- | @https://github.com/\<owner\>/\<assets-repo\>/releases/download/@.
    sfPrefix :: Text,
    sfPublishTags :: [Text]
  }
  deriving (Eq, Show)

-- | @--mount@ arguments for the overlay and, when staged, the staging
-- directory (both read-only).
overlayMountArgs :: OverlayMount -> [String]
overlayMountArgs = \case
  WorktreeMount dir -> bindRO dir
  SnapshotMount dir staged ->
    bindRO dir
      <> concat [["--mount", "type=bind,src=" <> sfDir sf <> ",dst=" <> stagedMountTarget <> ",readonly"] | Just sf <- [staged]]
  where
    bindRO dir = ["--mount", "type=bind,src=" <> dir <> ",dst=/var/db/repos/mndz,readonly"]

stagedFetchOf :: SmokeContainerCfg -> Maybe StagedFetch
stagedFetchOf cfg = case sccOverlay cfg of
  SnapshotMount _ staged -> staged
  WorktreeMount _ -> Nothing

smokeBinpkgsVolume :: String
smokeBinpkgsVolume = "mndz-smoke-binpkgs"

-- | Binary packages of prefix runs, one directory per prefix toolchain.
prefixBinpkgsVolume :: String
prefixBinpkgsVolume = "mndz-smoke-prefix-binpkgs"

-- | Where a prefix run container mounts 'prefixBinpkgsVolume'.
prefixBinpkgsRoot :: Text
prefixBinpkgsRoot = "/var/cache/mndz-prefix-binpkgs"

smokeDistfilesVolume :: String
smokeDistfilesVolume = "mndz-smoke-distfiles"

-- | Empty, container-local @DISTDIR@ of the package step.
smokeDistDir :: FilePath
smokeDistDir = "/var/tmp/smoke-distfiles"

checkUser :: String
checkUser = "smoke"

checkHome :: FilePath
checkHome = "/home/smoke"

-- | The operator's uid, or 1000 when the operator is root.
checkUidFor :: Int -> Int
checkUidFor 0 = 1000
checkUidFor uid = uid

-- | The check user of prefix runs: a user other than the prefix owner,
-- which has the operator's uid.
prefixCheckUidFor :: Int -> Int
prefixCheckUidFor operator = checkUidFor operator + 1

-- | @mndz-smoke-\<run-id\>-\<cat\>-\<pn\>-\<pvr\>[-plain|-tilde][-languages-off][-prefix]@.
smokeContainerName :: SmokeContainerCfg -> SmokeRun -> String
smokeContainerName cfg run =
  dockerSafe ("mndz-smoke-" <> sccRunId cfg <> "-" <> runSlug run <> suffix)
  where
    suffix = case sccType cfg of
      Native -> ""
      Prefix -> "-prefix"

runSlug :: SmokeRun -> String
runSlug run =
  let e = srEbuild run
   in T.unpack (ebuildCategory e <> "-" <> ebuildPackage e <> "-" <> ebuildVersion e)
        <> maybe "" (("-" <>) . tierSlug . capTier) (srCap run)
        <> (if srLanguages run == LanguagesOff then "-languages-off" else "")

tierSlug :: KeywordTier -> String
tierSlug = \case
  Plain -> "plain"
  Tilde -> "tilde"

-- | @docker create@ argv (no @docker@ binary). @SYS_ADMIN@ is the only added
-- capability; no token, GPG, or SSH variable is passed. With the compile
-- cache on, the package's private and shared cache is mounted. A
-- prefix run mounts the prefix binary-package volume instead of the native
-- one and shares the distfiles volume.
smokeCreateArgs :: SmokeContainerCfg -> SmokeRun -> [String]
smokeCreateArgs cfg run =
  [ "create",
    "--name",
    smokeContainerName cfg run
  ]
    <> labelFlags (sccRunId cfg) (sccOwner cfg)
    <> [ "--cap-add",
         "SYS_ADMIN",
         "--mount",
         "type=image,source=" <> sccSnapshot cfg <> ",target=/var/db/repos/gentoo"
       ]
    <> overlayMountArgs (sccOverlay cfg)
    <> [ "--mount",
         case sccType cfg of
           Native -> "type=volume,src=" <> smokeBinpkgsVolume <> ",dst=/var/cache/binpkgs"
           Prefix -> "type=volume,src=" <> prefixBinpkgsVolume <> ",dst=" <> T.unpack prefixBinpkgsRoot,
         "--mount",
         "type=volume,src=" <> smokeDistfilesVolume <> ",dst=/var/cache/distfiles"
       ]
    <> concat [["--mount", mount] | CacheOn _ <- [sccCache cfg], mount <- compileCacheMounts (sccType cfg) (srKey run)]
    <> concat [["--mount", "type=bind,src=" <> d <> ",dst=" <> d] | Just d <- [sccTimeDir cfg]]
    <> [sccImage cfg, "sleep", "infinity"]

------------------------------------------------------------------------
-- Portage configuration

-- | Lines appended to @/etc/portage/make.conf@. With the compile cache on,
-- @FEATURES@ gains @ccache@ and the cache settings follow.
makeConfLines :: CacheUse -> SmokeRun -> [Text]
makeConfLines cache run =
  [ "FEATURES=\"getbinpkg buildpkg" <> (case cache of CacheOn _ -> " ccache"; CacheOff -> "") <> "\"",
    "ACCEPT_LICENSE=\"*\""
  ]
    <> case cache of
      CacheOn budget -> cacheMakeConfLines (cacheLayoutFor Native) budget (capTier <$> srCap run)
      CacheOff -> []

-- | Lines of the prefix's @make.conf@ fragment: Portage's @sandbox@ off, as
-- in a stock RAP prefix (its bare-name @LD_PRELOAD@ breaks host programs),
-- written explicitly so it does not depend on the image's own @make.conf@;
-- the network, IPC and PID sandboxes on; binary packages under the
-- toolchain's directory, the shared distfiles, and the compile cache
-- settings when on.
prefixMakeConfLines :: Text -> Int -> CacheUse -> SmokeRun -> [Text]
prefixMakeConfLines toolchain jobs cache run =
  [ "FEATURES=\"${FEATURES} buildpkg -sandbox network-sandbox ipc-sandbox pid-sandbox" <> (case cache of CacheOn _ -> " ccache"; CacheOff -> "") <> "\"",
    "ACCEPT_LICENSE=\"*\"",
    "CFLAGS=\"-O2 -pipe\"",
    "CXXFLAGS=\"${CFLAGS}\"",
    "CPPFLAGS=\"${CPPFLAGS} -DMNDZ_SMOKE_PREFIX=1\"",
    "CGO_CPPFLAGS=\"${CGO_CPPFLAGS} -DMNDZ_SMOKE_PREFIX=1\"",
    "PKGDIR=\"" <> prefixBinpkgsRoot <> "/" <> toolchain <> "\"",
    "DISTDIR=\"/var/cache/distfiles\"",
    "MAKEOPTS=\"-j" <> tshow jobs <> " -l" <> tshow (jobs + 1) <> "\""
  ]
    <> case cache of
      CacheOn budget -> cacheMakeConfLines (cacheLayoutFor Prefix) budget (capTier <$> srCap run)
      CacheOff -> []

-- | Files written under @/etc/portage@ for a run: the @mndz@ repository, the
-- overlay and runtime-cap keyword accepts, definition
-- accepts, the runtime mask above the cap, and the USE lines: the
-- definition's, and one that turns off the package's language flags in a
-- languages-off run.
portageConfigFiles :: SmokeRun -> [Text] -> [Text] -> [(FilePath, Text)]
portageConfigFiles run extraAccepts uses =
  [ ( "/etc/portage/repos.conf/mndz.conf",
      T.unlines ["[mndz]", "location = /var/db/repos/mndz", "masters = gentoo", "auto-sync = no"]
    ),
    ("/etc/portage/package.accept_keywords/smoke", T.unlines accepts)
  ]
    <> [("/etc/portage/package.mask/smoke", T.unlines masks) | not (null masks)]
    <> [("/etc/portage/package.use/smoke", T.unlines useLines) | not (null useLines)]
  where
    useLines = uses <> [packageKeyText (srKey run) <> " L10N: -*" | srLanguages run == LanguagesOff]
    kw = "~" <> srArch run
    accepts =
      ["*/*::mndz " <> kw]
        <> [a <> " " <> kw | a <- initialTargets run]
        <> [a <> " " <> kw | a <- extraAccepts]
    masks =
      [ ">" <> pkg <> "-" <> renderPV (capCeiling cap)
      | Just cap <- [srCap run],
        pkg <- runtimeCapPackages (capRuntime cap)
      ]

-- | Root script: write the configuration, append to @make.conf@, and create
-- the check user with @uid@. With the compile cache on, it also writes the
-- ccache configuration and the bashrc hooks.
setupScript :: Int -> Int -> CacheUse -> SmokeRun -> [Text] -> [Text] -> Text
setupScript uid jobs cache run extraAccepts uses =
  T.unlines $
    ["set -eu"]
      <> concatMap writeFile' (portageConfigFiles run extraAccepts uses <> cacheFiles)
      <> ["printf '%s\\n' '' " <> T.unwords (map q (makeConfLines cache run)) <> " >> /etc/portage/make.conf"]
      <> [configureMakeOpts (tshow jobs)]
      <> (case cache of CacheOn _ -> cacheSetupLines (cacheLayoutFor Native); CacheOff -> [])
      <> ["useradd --create-home --uid " <> tshow uid <> " --user-group " <> T.pack checkUser]
  where
    writeFile' (path, body) =
      [ "mkdir -p " <> q (T.pack (takeDirectory path)),
        "printf '%s' " <> q body <> " > " <> q (T.pack path)
      ]
    q = T.pack . shellQuote . T.unpack
    cacheFiles = case cache of
      CacheOn budget -> [(T.unpack ccacheConfPath, ccacheConf (cacheLayoutFor Native) budget), ("/etc/portage/bashrc", portageBashrc (cacheLayoutFor Native))]
      CacheOff -> []

-- | Root script of a prefix run: the same Portage configuration under
-- @$EPREFIX/etc/portage@ (a @make.conf@ fragment instead of an append),
-- the toolchain's binary-package directory (pruned to it and the most
-- recently used other one), a distfiles volume the owner can write, the
-- package step's empty @DISTDIR@, the compile cache files of the prefix
-- layout, and a check user other than the owner.
prefixSetupScript :: Bool -> Int -> Text -> Int -> CacheUse -> SmokeRun -> [Text] -> [Text] -> Text
prefixSetupScript attempt checkUid toolchain jobs cache run extraAccepts uses =
  T.unlines $
    ["set -eu"]
      <> concatMap writeFile' ([(T.unpack prefixEprefix <> path, body) | (path, body) <- portageConfigFiles run extraAccepts uses] <> cacheFiles)
      <> [ "conf=" <> q (prefixEprefix <> "/etc/portage/make.conf"),
           "if [ -d \"$conf\" ]; then conf=\"$conf/9000-mndz-smoke.conf\"; fi",
           "printf '%s\\n' '' " <> T.unwords (map q (prefixMakeConfLines toolchain jobs cache run)) <> " >> \"$conf\"",
           "pkgdir=" <> q pkgdir,
           "mkdir -p \"$pkgdir\"",
           "chown " <> prefixOwner <> ": \"$pkgdir\"",
           "touch \"$pkgdir\"",
           pruneBinpkgKeysLine prefixBinpkgsRoot "\"$pkgdir\"",
           -- Not sticky: native Portage (uid 250) and the prefix owner both
           -- replace shared files such as @.layout.conf.*@ by rename.
           "chmod 0777 /var/cache/distfiles",
           -- Prefix Portage treats its owner as privileged and copies a
           -- rewritten file's owner (native's uid 250, unmapped in its
           -- sandbox), so the shared metadata files become the owner's.
           "find /var/cache/distfiles -maxdepth 1 -type f -name '.*' -exec chown " <> prefixOwner <> ": {} +",
           "install -d -o " <> prefixOwner <> " -g " <> prefixOwner <> " " <> T.pack smokeDistDir
         ]
      <> (case cache of CacheOn _ -> prefixBindScript attempt : cacheSetupLines (cacheLayoutFor Prefix); CacheOff -> [])
      <> ["useradd --create-home --uid " <> tshow checkUid <> " --user-group " <> T.pack checkUser]
  where
    pkgdir = prefixBinpkgsRoot <> "/" <> toolchain
    writeFile' (path, body) =
      [ "mkdir -p " <> q (T.pack (takeDirectory path)),
        "printf '%s' " <> q body <> " > " <> q (T.pack path)
      ]
        -- Files in the prefix belong to its owner, like the rest of it.
        <> ["chown -R " <> prefixOwner <> ": " <> q (T.pack (takeDirectory path)) | T.unpack prefixEprefix `isPrefixOf` path]
    q = T.pack . shellQuote . T.unpack
    cacheFiles = case cache of
      CacheOn budget -> [(T.unpack ccacheConfPath, ccacheConf (cacheLayoutFor Prefix) budget), (T.unpack (clBashrc (cacheLayoutFor Prefix)), portageBashrc (cacheLayoutFor Prefix))]
      CacheOff -> []

-- | The setup script of one run: the priority tool check (when a priority
-- change applies), 'setupScript', then the fetch shim when the run has
-- staged distfiles.
runSetupScript :: SmokeContainerCfg -> SmokeDef -> SmokeRun -> Text
runSetupScript = setupWithSharing True

setupWithSharing :: Bool -> SmokeContainerCfg -> SmokeDef -> SmokeRun -> Text
setupWithSharing attempt cfg def run =
  T.unlines (maybe [] pure (priorityToolCheck (sccPriority cfg)))
    <> ( case sccType cfg of
           Native -> setupScript (checkUidFor (sccOperatorUid cfg)) (sccJobs cfg) (sccCache cfg) run (sdAcceptKeywords def) (sdPackageUse def)
           Prefix -> prefixSetupScript attempt (prefixCheckUidFor (sccOperatorUid cfg)) (sccPrefixToolchain cfg) (sccJobs cfg) (sccCache cfg) run (sdAcceptKeywords def) (sdPackageUse def)
       )
    <> T.unlines (maybe [] (fetchShimSetupLines (sccType cfg) fetchShimPaths) (stagedFetchOf cfg))
    -- The time directory is set only while metrics are recording.
    <> T.unlines (if isJust (sccTimeDir cfg) then diskHookSetupLines (cacheLayoutFor (sccType cfg)) else [])
    <> (case sccCache cfg of CacheOff -> ""; CacheOn _ -> cacheStartScript)

------------------------------------------------------------------------
-- Disk measurements

diskMarkerDir :: Text
diskMarkerDir = "/var/tmp/mndz-builddir-sizes"

-- | Root setup lines: a @post_src_install@ hook that appends
-- @\<category\>/\<pf\> \<kb\>@ of the Portage build directory to a marker
-- file the sandbox may write.
diskHookSetupLines :: CacheLayout -> [Text]
diskHookSetupLines layout =
  [ "install -d -m 2775 -o root -g " <> clBuildGroup layout <> " " <> diskMarkerDir,
    "cat >> " <> clBashrc layout <> " <<'MNDZ_DISK'",
    "post_src_install() {",
    "\taddwrite " <> diskMarkerDir,
    "\tlocal kb",
    "\tkb=$(du -sk \"${PORTAGE_BUILDDIR}\" 2>/dev/null | cut -f1)",
    "\techo \"${CATEGORY}/${PF} ${kb:-?}\" >> " <> diskMarkerDir <> "/sizes",
    "}",
    "MNDZ_DISK"
  ]

-- | Root script: build and distfiles sizes followed by free-space observations.
diskReportScript :: Text
diskReportScript =
  T.unlines
    [ "cat " <> diskMarkerDir <> "/sizes 2>/dev/null",
      "echo ---",
      "du -sk " <> T.pack smokeDistDir <> " 2>/dev/null | cut -f1",
      "echo ---",
      "for path in / /var/tmp /var/cache/binpkgs /var/cache/distfiles /var/db/repos/mndz " <> T.pack smokeDistDir <> "; do",
      "  df -Pk \"$path\" 2>/dev/null | awk -v path=\"$path\" 'NR == 2 { print path, $4 }'",
      "done"
    ]

data DiskReport = DiskReport
  { -- | Build directory size per package built, in KiB.
    drBuildDirs :: [(Text, Integer)],
    drDistfilesKb :: Either Text Integer,
    drWritableLayer :: Either Text Integer,
    drFreeKb :: [(Text, Integer)]
  }
  deriving (Eq, Show)

-- | Parse 'diskReportScript' output and @docker inspect --size@'s
-- @SizeRw@ (each as read, or the reason it could not be).
parseDiskReport :: Either Text Text -> Either Text Text -> DiskReport
parseDiskReport script sizeRw =
  DiskReport
    { drBuildDirs = either (const []) builds script,
      drDistfilesKb = script >>= distfiles,
      drWritableLayer = sizeRw >>= number "writable layer size",
      drFreeKb = either (const []) (sizes . afterSeparator . afterSeparator) script
    }
  where
    split = T.breakOn "---"
    afterSeparator = T.drop 3 . snd . split
    builds = sizes . fst . split
    sizes out =
      [ (pkg, kb)
      | l <- T.lines out,
        [pkg, n] <- [T.words l],
        Right kb <- [number "" n]
      ]
    distfiles out = case T.words (fst (split (afterSeparator out))) of
      n : _ -> number "distfiles size" n
      [] -> Left "the package step's distfiles size could not be read"
    number what raw = case reads (T.unpack (T.strip raw)) of
      [(n, "")] -> Right n
      _ -> Left ("unreadable " <> what <> ": " <> T.strip raw)

diskReportAttrs :: DiskReport -> [Pair]
diskReportAttrs r =
  [ "build_dirs" .= [object ["package" .= p, "kb" .= kb] | (p, kb) <- drBuildDirs r],
    either ("distfiles_error" .=) ("distfiles_kb" .=) (drDistfilesKb r),
    either ("writable_layer_error" .=) ("writable_layer_bytes" .=) (drWritableLayer r),
    "filesystems" .= [object ["path" .= p, "available_bytes" .= (kb * 1024)] | (p, kb) <- drFreeKb r]
  ]

------------------------------------------------------------------------
-- Fetch shim

-- | Where the shim and its inputs live. Tests point these at a scratch
-- directory.
data FetchShimPaths = FetchShimPaths
  { fspShim :: Text,
    -- | Directory of the staged distfiles.
    fspStaged :: Text,
    -- | Files holding Portage's stock @FETCHCOMMAND@ and @RESUMECOMMAND@.
    fspStockFetch :: Text,
    fspStockResume :: Text
  }
  deriving (Eq, Show)

fetchShimPaths :: FetchShimPaths
fetchShimPaths =
  FetchShimPaths
    { fspShim = "/usr/local/libexec/mndz-fetch",
      fspStaged = T.pack stagedMountTarget,
      fspStockFetch = "/usr/local/libexec/mndz-fetch.d/fetch",
      fspStockResume = "/usr/local/libexec/mndz-fetch.d/resume"
    }

stagedMountTarget :: FilePath
stagedMountTarget = "/var/cache/mndz-staged"

-- | POSIX @sh@ fetch command: @mndz-fetch URI DISTDIR FILE [resume]@. A URI
-- under one of the unit’s publish tags at the assets download @prefix@ is copied from the staged directory by
-- its basename, or fails naming the URI when not staged. Any other URI runs
-- Portage's stock command. Portage verifies the result against the
-- Manifest either way.
fetchShimScript :: FetchShimPaths -> Text -> [Text] -> Text
fetchShimScript paths prefix tags =
  T.unlines $
    [ "#!/bin/sh",
      "# Generated by mndz-overlay-manager: serves staged distfiles to a gated smoke run.",
      "URI=$1 DISTDIR=$2 FILE=$3",
      "export URI DISTDIR FILE"
    ]
      <> (if null tags then [] else stagedCase)
      <> [ "if [ \"${4:-}\" = resume ]; then stock=" <> q (fspStockResume paths) <> "; else stock=" <> q (fspStockFetch paths) <> "; fi",
           "eval \"exec $(cat \"$stock\")\""
         ]
  where
    q = T.pack . shellQuote . T.unpack
    stagedCase =
      [ "case $URI in",
        T.intercalate "|" [q (prefix <> tag <> "/") <> "*" | tag <- tags] <> ")",
        "\tbase=${URI##*/}",
        "\tif [ -f " <> q (fspStaged paths) <> "/\"$base\" ]; then",
        "\t\texec cp -f " <> q (fspStaged paths) <> "/\"$base\" \"$DISTDIR/$FILE\"",
        "\tfi",
        "\techo \"mndz: unstaged assets URL $URI\" >&2",
        "\texit 1",
        "\t;;",
        "esac"
      ]

-- | @make.conf@ lines routing Portage's fetches through the shim.
fetchMakeConfLines :: FetchShimPaths -> [Text]
fetchMakeConfLines paths =
  [ "FETCHCOMMAND=\"" <> fspShim paths <> " \\\"\\${URI}\\\" \\\"\\${DISTDIR}\\\" \\\"\\${FILE}\\\"\"",
    "RESUMECOMMAND=\"" <> fspShim paths <> " \\\"\\${URI}\\\" \\\"\\${DISTDIR}\\\" \\\"\\${FILE}\\\" resume\""
  ]

-- | Root setup lines: capture Portage's stock commands before overriding
-- them, write the shim, and append 'fetchMakeConfLines' (to the prefix's
-- @make.conf@ fragment in a prefix run, where Portage's tools run in the
-- prefix environment).
fetchShimSetupLines :: SmokeType -> FetchShimPaths -> StagedFetch -> [Text]
fetchShimSetupLines ty paths sf =
  [ "mkdir -p " <> q (T.pack (takeDirectory (T.unpack (fspStockFetch paths)))) <> " " <> q (T.pack (takeDirectory (T.unpack (fspShim paths)))),
    portageq <> "envvar FETCHCOMMAND > " <> q (fspStockFetch paths),
    portageq <> "envvar RESUMECOMMAND > " <> q (fspStockResume paths),
    "printf '%s' " <> q (fetchShimScript paths (sfPrefix sf) (sfPublishTags sf)) <> " > " <> q (fspShim paths),
    "chmod 0755 " <> q (fspShim paths),
    "printf '%s\\n' " <> T.unwords (map q (fetchMakeConfLines paths)) <> " >> " <> makeConf
  ]
  where
    q = T.pack . shellQuote . T.unpack
    (portageq, makeConf) = case ty of
      Native -> ("portageq ", "/etc/portage/make.conf")
      Prefix -> (prefixEnvWrapper <> " portageq ", "\"$conf\"")

------------------------------------------------------------------------
-- Sandbox probe

-- | @docker run@ argv of the probe: same privileges as a run container. The
-- prefix probe runs as the prefix owner, in the child user namespace its
-- emerges run in ('prefixOwnerArgv').
sandboxProbeArgs :: SmokeContainerCfg -> [String]
sandboxProbeArgs cfg =
  ["run", "--rm"]
    <> labelFlags (sccRunId cfg) (sccOwner cfg)
    <> ["--cap-add", "SYS_ADMIN", "--network", "none"]
    <> case sccType cfg of
      Native -> [sccImage cfg, "sh", "-c", probe]
      Prefix -> ["--user", T.unpack prefixOwner, sccImage cfg] <> prefixOwnerArgv [] ["sh", "-c", probe]
  where
    probe = "unshare --net true && unshare --ipc true && unshare --pid --fork true"

sandboxProbeMessage :: SmokeType -> Text -> Text
sandboxProbeMessage ty detail = case ty of
  Native ->
    "Portage's network, IPC, and PID sandboxes cannot be enforced on this host: \
    \a container with SYS_ADMIN could not create the namespaces ("
      <> detail
      <> ")"
  Prefix ->
    "Portage's network, IPC, and PID sandboxes cannot be enforced for the prefix smoke type on this host: \
    \the prefix owner could not create the namespaces in a container with SYS_ADMIN ("
      <> detail
      <> ")"

runSandboxProbe :: CommandRunner -> SmokeContainerCfg -> IO (Either Text ())
runSandboxProbe run cfg = do
  res <- run (dockerReq Timed (sandboxProbeArgs cfg) "")
  pure $
    if prExitCode res == ExitSuccess
      then Right ()
      else Left (sandboxProbeMessage (sccType cfg) (T.strip (T.pack (prStderr res <> prStdout res))))

------------------------------------------------------------------------
-- Emerge steps

atomFor :: SmokeRun -> String
atomFor run = T.unpack ("=" <> ebuildAtom (srEbuild run) <> "::mndz")

-- | A command run by the prefix owner in the prefix environment with the
-- given variables, inside a child user namespace mapping the owner to
-- itself. The owner holds no capability in the container, so Portage could
-- not create its sandbox namespaces; in the child namespace it can, while
-- every file it writes stays the owner's.
prefixOwnerArgv :: [(String, String)] -> [String] -> [String]
prefixOwnerArgv vars cmd =
  [T.unpack prefixEnvWrapper]
    <> [k <> "=" <> v | (k, v) <- vars]
    <> ["unshare", "--user", "--map-current-user", "--keep-caps", "--"]
    <> cmd

excludeFlags :: [Text] -> [String]
excludeFlags [] = []
excludeFlags names =
  let joined = T.unpack (T.unwords names)
   in ["--usepkg-exclude", joined, "--buildpkg-exclude", joined]

-- | Dependencies of the package under test, binary packages allowed except
-- for overlay packages.
dependenciesArgv :: [Text] -> SmokeRun -> [String]
dependenciesArgv names run =
  ["emerge", "--oneshot", "--onlydeps", "--jobs=1", "--quiet-build=n", "--usepkg"]
    <> excludeFlags names
    <> [atomFor run]

-- | The package under test, from source, no binary package written. Runs
-- with @DISTDIR=@'smokeDistDir'.
packageArgv :: SmokeRun -> [String]
packageArgv run =
  ["emerge", "--oneshot", "--jobs=1", "--quiet-build=n", "--usepkg=n", "--buildpkg=n", atomFor run]

-- | @usermod@ arguments adding the check user to @groups@.
groupsArgs :: [Text] -> [String]
groupsArgs gs = ["--append", "--groups", T.unpack (T.intercalate "," gs), checkUser]

extrasArgv :: [Text] -> [String]
extrasArgv atoms = ["emerge", "--oneshot", "--jobs=1", "--usepkg"] <> map T.unpack atoms

------------------------------------------------------------------------
-- Session

-- | Who runs a request: root, the check user, or the prefix owner.
data ExecUser = AsRoot | AsCheckUser | AsPrefixOwner
  deriving (Eq, Show)

data SmokeSession = SmokeSession
  { ssName :: String,
    ssRecording :: Bool,
    -- | Run a workload request in the container at the effective priority.
    ssExec :: ExecUser -> ProcessRequest -> IO ProcessResult,
    -- | Run the root setup script, without the priority prelude (the
    -- script checks for the priority tools).
    ssSetup :: ProcessRequest -> IO ProcessResult,
    -- | Attach ('True') to or detach from the default bridge.
    ssNetwork :: Bool -> IO (Either Text ()),
    -- | Whether the container runs. A container Docker no longer knows does
    -- not.
    ssRunning :: IO Bool
  }

-- | @docker exec@ argv for an in-container request at @priority@. With
-- @innerTime@, the command runs under GNU time writing that @.inner@ file;
-- the priority prelude runs outside GNU time, which still measures the
-- command.
smokeExecArgs :: SmokeType -> EffectivePriority -> String -> ExecUser -> Maybe FilePath -> ProcessRequest -> [String]
smokeExecArgs ty priority name user innerTime req =
  ["exec"]
    <> userFlags
    <> concat [["--env", k <> "=" <> v] | (k, v) <- fromMaybe [] (prEnv req)]
    <> ["-i" | not (null (prStdin req))]
    <> [name]
    <> inner
  where
    -- The prefix check user does not have the operator's uid (the prefix
    -- owner does), so it cannot write GNU time's file in the bind-mounted
    -- metrics directory. A measured check therefore execs as root, and time
    -- (as root) runs the command through runuser as the check user.
    viaRoot = ty == Prefix && user == AsCheckUser && isJust innerTime
    userFlags
      | viaRoot = ["--workdir", checkHome]
      | otherwise = case user of
          AsRoot -> []
          AsCheckUser -> ["--user", checkUser, "--workdir", checkHome]
          AsPrefixOwner -> ["--user", T.unpack prefixOwner, "--workdir", T.unpack prefixOwnerHome]
    command = case prMode req of
      ExecCmd c as -> c : as
      ShellCmd s -> ["sh", "-c", s]
    cmdline
      | viaRoot = ["runuser", "-u", checkUser, "--"] <> command
      | otherwise = command
    inner = priorityWrap priority $ case innerTime of
      Nothing -> cmdline
      Just file -> let (t, ts) = timeWrapArgs file cmdline in t : ts

-- | Create and start the run's container, run the continuation, and remove
-- the container on return or exception. When recording, the session is a
-- @container.session@ span and the container's cgroup totals are written as
-- a @container@ event before removal.
withSmokeContainer ::
  Metrics ->
  CgroupRoots ->
  CommandRunner ->
  SmokeContainerCfg ->
  SmokeRun ->
  (SmokeSession -> IO a) ->
  IO (Either Text a)
withSmokeContainer m roots run cfg smokeRun k = do
  let name = smokeContainerName cfg smokeRun
      recording = mEnabled m && isJust (sccTimeDir cfg)
  withSpan m "container.session" ["container" .= name, "image" .= sccImage cfg] $ do
    let createOnce = dockerE Lifecycle run (smokeCreateArgs cfg smokeRun)
        create = do
          first <- createOnce
          result <- case first of
            Left err
              | CacheOn _ <- sccCache cfg,
                missingCachePath err -> do
                  -- The caller still holds the package lock. Another command
                  -- may have reset this package after our startup preparation.
                  let key = packageKeyText (srKey smokeRun)
                      helper = HelperCfg (sccImage cfg) (checkUidFor (sccOperatorUid cfg)) (sccRunId cfg) (sccOwner cfg)
                      repair = applyScript (hcPrefixUid helper) (Apply [] [] [key] [key] False)
                  repaired <- dockerE Timed run (helperArgs helper repair)
                  case repaired of
                    Right _ -> createOnce
                    Left why -> pure (Left (err <> " (cache repair failed: " <> why <> ")"))
            _ -> pure first
          pure (either (Left . ("could not create smoke container: " <>)) (const (Right ())) result)
        start = either (Left . ("could not start smoke container: " <>)) (const (Right ())) <$> dockerE Timed run ["start", name]
    withPackageContainer m (sccTeardown cfg) run "smoke container" name create start $ do
      ready <- waitUntilRunning run name
      case ready of
        Left err -> pure (Left ("could not start smoke container: " <> err))
        Right () -> do
          mCgroup <-
            if recording
              then registerContainerCgroup m roots run name
              else pure Nothing
          let session =
                SmokeSession
                  { ssName = name,
                    ssRecording = mEnabled m,
                    ssExec = execIn (sccPriority cfg) name,
                    ssSetup = execIn defaultEffectivePriority name AsRoot,
                    ssNetwork = network name,
                    ssRunning = (== Right True) <$> inspectRunning run name
                  }
          (Right <$> k session)
            `finally` do
              when recording (recordDisk name)
              snapshotContainer m roots name mCgroup
  where
    missingCachePath err =
      let msg = T.toLower err
          mentions = any (`T.isInfixOf` msg)
       in mentions ["no such file or directory", "does not exist", "not found", "missing"]
            && mentions [T.pack compileCacheVolume, "volume-subpath", "volume subpath", "volume sub-path"]
    execIn priority name user req =
      case (mEnabled m, sccTimeDir cfg) of
        (True, Just dir) ->
          measuredContainerExec m run name dir (\f -> wrap priority name user f req) req
        _ -> run (wrap priority name user Nothing req)
    wrap priority name user innerTime req =
      ProcessRequest
        { prMode = ExecCmd "docker" (smokeExecArgs (sccType cfg) priority name user innerTime req),
          prCwd = Nothing,
          prEnv = Nothing,
          prStdin = prStdin req,
          prMeasure = maybe Timed (const TimedContainerExec) innerTime
        }
    network name up =
      void <$> dockerE Timed run ["network", if up then "connect" else "disconnect", "bridge", name]
    -- Best effort: never changes the run's outcome.
    recordDisk name = do
      script <- trySync (dockerE Timed run ["exec", name, "sh", "-c", T.unpack diskReportScript])
      sizeRw <- trySync (dockerE Timed run ["container", "inspect", "--size", "--format", "{{.SizeRw}}", name])
      let flat = either (Left . T.pack . show) (fmap T.pack)
      void . trySync $
        mEvent
          m
          "smoke.disk"
          ( [ "container" .= name,
              "package" .= packageKeyText (srKey smokeRun),
              "run" .= runSlug smokeRun,
              "scope" .= scope
            ]
              <> diskReportAttrs (parseDiskReport (flat script) (flat sizeRw))
          )
    scope :: Text
    scope = case sccOverlay cfg of
      SnapshotMount {} -> "gate"
      WorktreeMount {} -> "standalone"

------------------------------------------------------------------------
-- One run

data FailStage
  = -- | The container failed or was stopped, whatever step was running.
    FailContainer
  | FailDependencies
  | FailBuild
  | -- | Names of the failed checks (or the extra atoms that did not install).
    FailCheck [Text]
  deriving (Eq, Show)

-- | @container@, @dependencies@, @build@, or @check <names>@.
renderFailStage :: FailStage -> Text
renderFailStage = \case
  FailContainer -> "container"
  FailDependencies -> "dependencies"
  FailBuild -> "build"
  FailCheck names -> T.unwords ("check" : names)

data RunResult
  = RunPass
  | -- | Stage, a one-line reason, and the log file holding the details.
    RunFail FailStage Text FilePath
  deriving (Eq, Show)

-- | A run's result and, with the compile cache on, its cache statistics.
data RunOutcome = RunOutcome
  { roResult :: RunResult,
    roCache :: Maybe CacheReport
  }
  deriving (Eq, Show)

-- | How a run's span ends: a failed run carries its stage and reason.
runOutcomeSpan :: RunOutcome -> (Metrics.Outcome, Attrs)
runOutcomeSpan r = case roResult r of
  RunPass -> (Metrics.OutcomeOk, [])
  RunFail stage why _ -> (Metrics.OutcomeFail, ["stage" .= renderFailStage stage, "reason" .= why])

-- | @\<logs\>/\<cat\>-\<pn\>-\<pvr\>[-plain|-tilde][-languages-off]-\<type\>@.
runLogDir :: FilePath -> SmokeType -> SmokeRun -> FilePath
runLogDir logsRoot ty run = logsRoot </> (runSlug run <> "-" <> T.unpack (smokeTypeLabel ty))

-- | Configure the container, run the three emerge steps, detach the
-- network, and run the checks. Each step's output goes to its own log file
-- under @logDir@. @progress@ receives the stage name as each begins.
--
-- With the compile cache on, the Go trim check runs after the dependencies
-- step for a Go version not yet checked in this command (its result never
-- changes the run's), a failure in a configure phase that used the
-- configure cache says so, and the run's cache statistics are collected at
-- the end.
--
-- A run that fails while its container is no longer running fails with stage
-- 'FailContainer', naming the step that was running.
performRun ::
  SmokeSession ->
  SmokeContainerCfg ->
  CacheState ->
  PackageKey ->
  SmokeDef ->
  SmokeRun ->
  FilePath ->
  (Text -> IO ()) ->
  IO RunOutcome
performRun session cfg cacheState key def run logDir progress = do
  createDirectoryIfMissing True logDir
  progress "dependencies"
  (setup, shared) <- withCacheSetup cacheState (sccType cfg) (sccCache cfg) $ \attempt ->
    logged "setup" . ssSetup session $ request (ExecCmd "sh" ["-s"]) Nothing (T.unpack (setupWithSharing attempt cfg def run))
  case setup of
    Left (why, file) -> do
      result <- blameContainer (RunFail FailContainer ("container setup failed: " <> why) file)
      pure (RunOutcome result Nothing)
    Right out -> do
      recreated <- case sccCache cfg of
        CacheOff -> pure False
        CacheOn _ -> observeStart cacheState out
      trimRef <- newIORef Nothing
      result <- afterSetup trimRef >>= blameContainer
      report <- case sccCache cfg of
        CacheOff -> pure Nothing
        CacheOn _ -> do
          res <- rootSh (reportScript (ssRecording session))
          trim <- readIORef trimRef
          pure (Just (parseReport (T.pack (prStdout res)) trim) {crRecreated = recreated, crShared = shared})
      pure (RunOutcome result report)
  where
    -- Every step ends in an ordinary failed command when the container is
    -- gone, so a failed run looks at the container once, at its end.
    blameContainer = \case
      RunPass -> pure RunPass
      RunFail stage why file -> do
        running <- ssRunning session
        let step' = case stage of
              FailContainer -> "setup"
              _ -> renderFailStage stage
        pure $
          if running
            then RunFail stage why file
            else RunFail FailContainer ("container stopped during " <> step' <> ": " <> why) file
    runtimeLog = logDir </> "runtime.log"
    probe args = do
      let locale = [("LC_ALL", "C")]
          (user, argv', env) = case sccType cfg of
            Native -> (AsRoot, args, Just locale)
            Prefix -> (AsPrefixOwner, prefixOwnerArgv locale args, Nothing)
      start <- getMonotonicTimeNSec
      res <- case argv' of
        c : as -> ssExec session user (request (ExecCmd c as) env "")
        [] -> pure (ProcessResult (ExitFailure 1) "" "empty probe")
      end <- getMonotonicTimeNSec
      TIO.appendFile runtimeLog $ T.unlines [tshow args, exitText (prExitCode res) <> " duration_us=" <> tshow ((end - start) `div` 1000), "stdout", T.pack (prStdout res), "stderr", T.pack (prStderr res)]
      pure res
    runtimeFailure why = RunFail FailDependencies (runAtom run <> " " <> why) runtimeLog
    afterSetup trimRef = do
      let names = sccOverlayNames cfg
          args = dependenciesArgv names run
      TIO.writeFile runtimeLog (runAtom run <> "\n" <> fromMaybe "" (lookup "/etc/portage/package.accept_keywords/smoke" (portageConfigFiles run (sdAcceptKeywords def) [])))
      resolved <- runExceptT (resolveRuntime probe args (excludeFlags names) run)
      case resolved of
        Left why -> pure (runtimeFailure why)
        Right target -> do
          mapM_ (TIO.appendFile runtimeLog . (<> "\n") . ("expected " <>)) target
          deps <- emerge "dependencies" args Nothing
          case deps of
            Left (why, file) -> pure (RunFail FailDependencies why file)
            Right () -> do
              verified <- runExceptT (mapM_ (verifyRuntime probe) target)
              either (pure . runtimeFailure) (const (build trimRef)) verified
    build trimRef = do
      goTrimCheck trimRef
      progress "build"
      pkg <- emerge "build" (packageArgv run) (Just [("DISTDIR", smokeDistDir)])
      case pkg of
        Left (why, file) -> pure (RunFail FailBuild why file)
        Right () -> do
          extras <- case sdExtraAtoms def of
            [] -> pure (Right ())
            atoms -> do
              progress "extras"
              r <- emerge "extras" (extrasArgv atoms) Nothing
              pure (either (\(why, file) -> Left (FailCheck ("install" : atoms), why, file)) Right r)
          groups <- case sdCheckGroups def of
            [] -> pure extras
            gs -> case extras of
              Left e -> pure (Left e)
              Right () ->
                either (\(why, file) -> Left (FailCheck ["groups"], why, file)) Right
                  <$> step "groups" AsRoot (groupsMode gs) Nothing ""
          case groups of
            Left (stage, why, file) -> pure (RunFail stage why file)
            Right () -> do
              detached <- ssNetwork session False
              case detached of
                Left err -> do
                  let file = logDir </> "network.log"
                  TIO.writeFile file err
                  pure (RunFail (FailCheck ["network"]) ("could not detach the network: " <> err) file)
                Right () -> checks
    ctx =
      CheckCtx
        { ccKey = key,
          ccVersion = srVersion run,
          ccPv = renderPVNoRev (srVersion run),
          ccEprefix = case sccType cfg of
            Native -> ""
            Prefix -> prefixEprefix
        }
    -- In a prefix run the prefix has no system groups of its own, so the
    -- definition's groups are created on the container's system when missing.
    groupsMode gs = case sccType cfg of
      Native -> ExecCmd "usermod" (groupsArgs gs)
      Prefix ->
        ExecCmd
          "sh"
          ( [ "-c",
              "for g; do getent group \"$g\" >/dev/null || groupadd \"$g\" || exit 1; done; usermod --append --groups \"$(IFS=,; echo \"$*\")\" " <> checkUser,
              "sh"
            ]
              <> map T.unpack gs
          )
    request mode env stdin = ProcessRequest {prMode = mode, prCwd = Nothing, prEnv = env, prStdin = stdin, prMeasure = Timed}
    step label user mode env stdin = void <$> logged label (ssExec session user (request mode env stdin))
    -- Run, write the output to @label.log@, and classify the exit.
    logged label exec = do
      let file = logDir </> (label <> ".log")
      res <- exec
      let output = T.pack (prStdout res <> prStderr res)
          diskError = if "no space left on device" `T.isInfixOf` T.toCaseFold output then ": no space left on device" else ""
      TIO.writeFile file output
      pure $
        if prExitCode res == ExitSuccess
          then Right (prStdout res)
          else Left (exitText (prExitCode res) <> diskError <> tailNote res, file)
    emerge label args env = case (sccType cfg, args) of
      (_, []) -> pure (Right ())
      (Native, c : as) -> step label AsRoot (ExecCmd c as) env "" >>= either (fmap Left . configureNote) (pure . Right)
      (Prefix, _) ->
        case prefixOwnerArgv (fromMaybe [] env) args of
          c : as -> step label AsPrefixOwner (ExecCmd c as) Nothing "" >>= either (fmap Left . configureNote) (pure . Right)
          [] -> pure (Right ())
    -- A root shell; in a prefix run in the prefix environment (its ccache
    -- and go).
    inPrefixEnv vars cmd = case sccType cfg of
      Native -> (cmd, if null vars then Nothing else Just vars)
      Prefix -> (T.unpack prefixEnvWrapper : [k <> "=" <> v | (k, v) <- vars] <> cmd, Nothing)
    rootSh :: Text -> IO ProcessResult
    rootSh script =
      let (argv', env') = inPrefixEnv [] ["sh", "-c", T.unpack script]
       in case argv' of
            c : as -> ssExec session AsRoot ProcessRequest {prMode = ExecCmd c as, prCwd = Nothing, prEnv = env', prStdin = "", prMeasure = Timed}
            [] -> pure (ProcessResult (ExitFailure 1) "" "empty command")
    -- A failure in a configure phase that loaded a configure cache names it.
    configureNote (why, file) = case sccCache cfg of
      CacheOff -> pure (why, file)
      CacheOn _ -> do
        body <- TIO.readFile file
        if "failed (configure phase)" `T.isInfixOf` body
          then do
            markers <- rootSh (T.pack confcacheMarkerScript)
            pure $
              if T.null (T.strip (T.pack (prStdout markers)))
                then (why, file)
                else (why <> "; " <> configureCacheNote, file)
          else pure (why, file)
    goTrimCheck :: IORef (Maybe (Text, TrimCheck)) -> IO ()
    goTrimCheck ref = case sccCache cfg of
      CacheOff -> pure ()
      CacheOn _ -> do
        found <- rootSh (T.pack goVersionScript)
        let version = T.strip (T.pack (prStdout found))
        when (prExitCode found == ExitSuccess && not (T.null version)) $ do
          first <- claimGoCheck cacheState version
          when first $ do
            progress "go trim check"
            let (trimArgv, trimEnv) = inPrefixEnv [("TMPDIR", "/var/tmp")] ["sh", "-s"]
            res <-
              ssExec
                session
                AsRoot
                ProcessRequest
                  { prMode = ExecCmd (head' trimArgv) (drop 1 trimArgv),
                    prCwd = Nothing,
                    prEnv = trimEnv,
                    prStdin = T.unpack goTrimCheckScript,
                    prMeasure = Timed
                  }
            TIO.writeFile (logDir </> "go-trim-check.log") (T.pack (prStdout res) <> T.pack (prStderr res))
            writeIORef ref (Just (version, parseTrimCheck (T.pack (prStdout res))))
    checks = do
      results <- runChecks checkIO ctx (sdChecks def)
      mapM_ writeCheckLog results
      pure $ case [r | r@CheckResult {crFailure = Just _} <- results] of
        [] -> RunPass
        failedResults@(first : _) ->
          RunFail
            (FailCheck (failedCheckNames results))
            (T.intercalate "; " [crName r <> ": " <> why | r@CheckResult {crFailure = Just why} <- failedResults])
            (checkLogPath (crName first))
    checkLogPath name = logDir </> ("check-" <> T.unpack name <> ".log")
    writeCheckLog r =
      TIO.writeFile (checkLogPath (crName r)) (crLog r <> maybe "" ("FAILED: " <>) (crFailure r))
    checkIO =
      CheckIO
        { cioExec = \limit cmd -> do
            progress "check"
            res <-
              ssExec
                session
                AsCheckUser
                ProcessRequest
                  { prMode =
                      ExecCmd
                        "timeout"
                        ( ["--kill-after=5", show limit]
                            <> case sccType cfg of
                              Native -> loginEnvArgv <> map T.unpack (cmdArgv cmd)
                              Prefix -> [T.unpack prefixEnvWrapper] <> [T.unpack (k <> "=" <> v) | (k, v) <- cmdEnv cmd] <> map T.unpack (cmdArgv cmd)
                        ),
                    prCwd = Nothing,
                    prEnv = case sccType cfg of
                      Native | not (null (cmdEnv cmd)) -> Just [(T.unpack k, T.unpack v) | (k, v) <- cmdEnv cmd]
                      _ -> Nothing,
                    prStdin = T.unpack (cmdStdin cmd),
                    prMeasure = Timed
                  }
            pure
              Outcome
                { oExit = case prExitCode res of
                    ExitSuccess -> 0
                    ExitFailure n -> n,
                  oStdout = T.pack (prStdout res),
                  oStderr = T.pack (prStderr res)
                },
          cioNetwork = ssNetwork session
        }

-- | The outcome of a run whose container was not created, not started, or
-- not ready, with the reason in a log file under @logDir@.
runNotStarted :: FilePath -> Text -> IO RunOutcome
runNotStarted logDir why = do
  createDirectoryIfMissing True logDir
  let file = logDir </> "container.log"
  TIO.writeFile file why
  pure (RunOutcome (RunFail FailContainer why file) Nothing)

head' :: [String] -> String
head' = \case
  c : _ -> c
  [] -> "true"

-- | @docker exec@ does not read @/etc/profile@, so variables a user's login
-- shell gets from @/etc/env.d@ (such as @SBCL_HOME@) would be missing. Each
-- check command runs after sourcing it.
loginEnvArgv :: [String]
loginEnvArgv = ["sh", "-c", ". /etc/profile && exec \"$@\"", "sh"]

exitText :: ExitCode -> Text
exitText = \case
  ExitSuccess -> "exit 0"
  ExitFailure n -> "exit " <> tshow n

-- | Select the terminal failure from Portage output before falling back
-- to a short excerpt of the stage output.
tailNote :: ProcessResult -> Text
tailNote res =
  case fetchFailure ls of
    Just failure -> ": " <> failure
    Nothing -> case reverse errorLines of
      err : _ -> ": " <> T.intercalate " | " (err <> maybe [] pure pkgConfig)
      [] -> case reverse ls of
        [] -> ""
        line : _ -> ": " <> T.take 240 line
  where
    ls =
      filter useful $
        map (T.strip . stripAnsi) (T.lines (T.pack (prStdout res <> "\n" <> prStderr res)))
    useful line = not (T.null line || "Unable to configure loopback interface:" `T.isPrefixOf` line)
    errorLines =
      [ err : filter (not . T.null) [reason]
      | (err, reason) <- zip ls (drop 1 ls <> [""]),
        "* ERROR:" `T.isPrefixOf` err
      ]
    pkgConfig = find ("was not found in the pkg-config search path" `T.isInfixOf`) ls

-- Portage announces each attempt before the fetch command runs. An
-- unsuccessful mirror attempt only becomes relevant when Portage aborts.
fetchFailure :: [Text] -> Maybe Text
fetchFailure = lastFailure . foldl' stepFetch (Nothing, Nothing, Nothing)
  where
    lastFailure (_, _, failure) = failure
    stepFetch (attempt, shim, previous) line
      | Just uri <- quotedAfter ">>> Downloading '" line =
          (Just uri, Nothing, previous)
      | Just uri <- T.stripPrefix "mndz: unstaged assets URL " line =
          (Just uri, Just line, previous)
      | Just file <- quotedAfter "!!! Couldn't download '" line =
          let matching = attempt >>= \uri -> if ("/" <> file) `T.isSuffixOf` uri then Just uri else Nothing
              reason = case matching of
                Nothing -> line
                Just uri -> fromMaybe (line <> " URL: " <> uri) shim
           in (Nothing, Nothing, Just reason)
      | ">>> Emerging " `T.isPrefixOf` line =
          (Nothing, Nothing, Nothing)
      | otherwise = (attempt, shim, previous)
    quotedAfter prefix line = T.takeWhile (/= '\'') <$> T.stripPrefix prefix line

dockerReq :: Measure -> [String] -> String -> ProcessRequest
dockerReq measure args stdin =
  ProcessRequest
    { prMode = ExecCmd "docker" args,
      prCwd = Nothing,
      prEnv = Nothing,
      prStdin = stdin,
      prMeasure = measure
    }

dockerE :: Measure -> CommandRunner -> [String] -> IO (Either Text String)
dockerE measure run args = do
  res <- run (dockerReq measure args "")
  pure $
    if prExitCode res == ExitSuccess
      then Right (prStdout res)
      else Left (T.strip (T.pack (prStderr res)))

tshow :: (Show a) => a -> Text
tshow = T.pack . show
