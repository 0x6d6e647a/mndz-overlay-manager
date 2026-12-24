{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

module Test.Support
  ( dualArchGoCeilings,
    mkTestApplyEnv,
    taggedVersions,
    fakeCommit,
    fakeTagArchive,
    listTagged,
    fullyReleased,
    testOverlayTarget,
    writeMatchingCacheFile,
    writeMatchingCachesForPackage,
    mockEgencacheWriteMatching,
    peakFetcher,
    unusedVendorOps,
    unusedReleaseOps,
    installScript,
    installStub,
    procStat,
    waitGone,
  )
where

import CLI.Jobs (mapConcurrentlyN, newPackSlot, newWorkBudget, withWorkSlot, workBudgetCapacity)
import CLI.Parser (ColorMode (..), resolveVerbosity)
import CLI.Parser qualified as V
import CLI.Progress
  ( ActiveJob (..),
    DrawPlan (..),
    JobRow (..),
    MultiHandle (..),
    MultiState (..),
    PanelIO (..),
    ProgressConfig,
    defaultPanelIO,
    mkProgressConfig,
    multiHandle,
    noopMultiHandle,
    pauseActivePanel,
    planDraw,
    renderMulti,
    resumeActivePanel,
    withMultiProgressIO,
    withStepProgressIO,
  )
import Codec.Compression.GZip qualified as GZip
import Colog (LogAction (..), Message, Msg (..))
import Colog qualified as C
import Config.Loader (ConfigError (..), loadConfig)
import Config.Types (CheckCacheTtl (..), OverlayConfig (..))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (mapConcurrently, race)
import Control.Concurrent.MVar (MVar, newMVar)
import Control.Exception (IOException, SomeException, throwIO, try)
import Control.Monad (forever, unless, void)
import Data.Aeson (eitherDecodeStrict')
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BSC
import Data.ByteString.Lazy qualified as BL
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (nub, sort, sortBy)
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Text.IO qualified as TIO
import GHC.Stack (callStack)
import Logging.Bootstrap
  ( fmtMessageColored,
    mkLogHold,
    showSeverityColored,
    verbosityToSeverity,
  )
import Overlay.Discovery
  ( DiscoveryError (..),
    collectEbuilds,
    parseEbuildFileName,
  )
import Overlay.Types (Ebuild (..), ebuildAtom)
import Overlay.Validation (validateOverlay)
import Overlay.Version
  ( EbuildVersion (..),
    comparePV,
    parseEbuildVersion,
    prettyVersion,
  )
import System.Directory (createDirectoryIfMissing, doesFileExist, makeAbsolute)
import System.Exit (exitFailure)
import System.FilePath (takeDirectory, (</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Temp (withSystemTempDirectory)
import System.Process (readProcess)
import Text.Printf (printf)
import Update.Apply
  ( ApplyEnv (..),
    ManifestRun,
    applyPackagePhase1Tracked,
    foldExitHardFail,
    newPublishControl,
  )
import Update.Apply.Errors
  ( ApplyUnitError (..),
    applyUnitErrorMessage,
    applyUnitHardFail,
  )
import Update.Apply.TestSupport
  ( applyPackagePhase1,
    contentFixNeeded,
    fullPathMaterializeSteps,
    goPublishAndOverlay,
    markSuccessLinesReused,
    materializePlan,
    materializeStepTotalUpper,
    newEbuildFileName,
    renderPVNoRev,
    reusePathMaterializeSteps,
    reviseMaterializeStepTotal,
    signedOverlayCommit,
  )
import Update.Assets.Hash (FileDigests (..), digestSHA512, hashBytes, sidecarLine)
import Update.Assets.Layout (cratesTarballName, depsTarballName, vendorTarballName)
import Update.Assets.Release
  ( ReleaseAsset (..),
    ReleaseFailure (..),
    ReleaseInfo (..),
    ReleaseOps (..),
    findAssetByName,
    lookupNamedAsset,
    parseReleaseInfo,
  )
import Update.Auth (resolveGitHubTokenWith)
import Update.Bun.Cache (productionBunCacheOps)
import Update.Cargo.Crates (productionCargoOps)
import Update.Cargo.Msrv
  ( combineMsrv,
    normalizeRustVersion,
    parseRustMinVerFromEbuild,
    parseRustVersionField,
  )
import Update.Check (PackageEntry (..), groupNewest)
import Update.CheckCache (openCheckCache)
import Update.Deps.Plan (DepsPlanOps (..), productionDepsPlanOps)
import Update.EbuildEdit
  ( assetsSrcUriParameterized,
    ebuildHasDevLangGoBdepend,
    ebuildNeedsCargoContentFix,
    ebuildNeedsContentFix,
    ensureCargoAssetsSrcUri,
    ensureGoBdepend,
    ensureNodejsBdepend,
    ensureRustMinVer,
    goBdependAtom,
    goBdependMatches,
    keywordsMatch,
    manifestHasVendorDist,
    nextRevisionVersion,
    nodejsBdependMatches,
    parameterizeAssetsSrcUri,
    parseManifestVendorSHA512,
    setKeywords,
    writeVersionForPlannedPV,
  )
import Update.Engines (parseEnginesMinimum)
import Update.Gate (passThroughGate)
import Update.Gate.Staging (copyStagingFile)
import Update.Git (GitOps (..), OverlayTarget (..))
import Update.GitHub (stripAndParse)
import Update.Go.Lanes
  ( GapLine (..),
    LaneId (..),
    LaneTarget (..),
    PlanError (..),
    PlannedEbuild (..),
    RuntimeLanePlan (..),
    VersionCandidate (..),
    assembleKeywords,
    buildGapLines,
    collapsePlannedEbuilds,
    extrasToDelete,
    filterCandidateVersions,
    laneLabel,
    laneLabelWith,
    ltLane,
    maxVersionUnder,
    missingTargets,
    planErrorMessage,
    planFromTargets,
    planNeedsWork,
    selectAllLaneTargets,
    zeroPlannedPVsError,
    pattern LaneAmd64Plain,
    pattern LaneAmd64Tilde,
    pattern LaneArm64Plain,
    pattern LaneArm64Tilde,
  )
import Update.Go.ModFetch (GoModKey (..), withGoModCache)
import Update.Go.Plan
  ( PlanOps (..),
    PlanProgress (..),
    noopPlanProgress,
    planGoPackage,
    planGoPackageWithProgress,
  )
import Update.Go.Vendor
  ( VendorOps (..),
    VendorProgress (..),
    VendorResult (..),
    buildVendorTarball,
    noopVendorProgress,
  )
import Update.Go.Version
  ( compareGoVersions,
    enrichGoModDownloadError,
    goVersionTooOldMessage,
    hostMeetsGoRequirement,
    looksLikeToolchainError,
    parseGoModGoDirective,
    parseGoVersionOutput,
    parseGoVersionToken,
  )
import Update.GpgAgent
  ( GpgAgentOps (..),
    Keygrip (..),
    ensureGpgReady,
    newGpgHandle,
    parseKeyinfoCached,
    parseSignCapableKeygrip,
    pinentryChildEnv,
    teardownGpgHandle,
  )
import Update.Hardcoded (lookupHardcoded, lookupPolicy)
import Update.Md5Cache
  ( EgencacheRequest (..),
    GencacheAction (..),
    PackageCacheIssue (..),
    VersionCacheStatus (..),
    buildRepositoriesConfiguration,
    cacheFilePath,
    checkLayoutCacheFormats,
    classifyVersionCache,
    decideGencacheAction,
    ebuildFileMd5,
    gencachePackages,
    inspectPackageCache,
    listNonLiveEbuildVersions,
    packageCacheGateError,
    readCacheMd5Field,
  )
import Update.Npm.Cache (productionNpmCacheOps)
import Update.OverlayTree (newTreeLock, withNewTreeLock)
import Update.Pdm.Deps (productionPdmDepsOps)
import Update.Preflight (checkToolsOnPath, goAssetsRequiredTools, updateRequiredTools)
import Update.Resolve (resolveSource)
import Update.Runtime.Ceilings
  ( ArchCeilings (..),
    RuntimeCeilings (..),
    RuntimeEbuildMeta (..),
    computeCeilings,
    discoverGoCeilingsWith,
    emptyCeilings,
    isLiveRuntimeVersion,
    keywordsHasBare,
    keywordsHasTildeOrBare,
    mergeCeilingsMax,
    normalizeArchToken,
    parseKeywordsField,
    parseRuntimeEbuildMeta,
  )
import Update.Sbcl.Deps (productionSbclDepsOps)
import Update.Shutdown (newShutdown)
import Update.SourceArchive (SourceArchiveOps (..))
import Update.SshAgent
  ( SshAgentOps (..),
    SshSession (..),
    ensureSshAgent,
  )
import Update.Targets (TargetError (..), resolveTargetToken, resolveTargets)
import Update.TempWorkspace (newRunId, openRunRootWith)
import Update.Types
  ( ApplyOutcome (..),
    EcosystemSpec (..),
    OutdatedLine (..),
    PackageKey (..),
    PackagePolicy (..),
    SuccessLine (..),
    UpdateReport (..),
    UpdateSource (..),
    UpdateStatus (..),
    UpdateTechnique (..),
    mkPackageKey,
    packageKeyText,
  )
import Update.UpstreamTag
  ( ReleaseLookup (..),
    UpstreamVersion (..),
    untaggedVersion,
  )
import Update.Uv.Deps (productionUvDepsOps)

-- | Dual-arch Go ceilings helper for tests.
dualArchGoCeilings :: Maybe T.Text -> Maybe T.Text -> RuntimeCeilings
dualArchGoCeilings plainTok tildeTok =
  let plain = parseEbuildVersion <$> plainTok
      tilde = parseEbuildVersion <$> tildeTok
      ac = ArchCeilings {acPlain = plain, acTilde = tilde}
   in RuntimeCeilings
        { rcAtom = "dev-lang/go",
          rcByArch = Map.fromList [("amd64", ac), ("arm64", ac)]
        }

-- | Versions as their source lists them. A GitHub source gives each one the
-- tag its policy prefix predicts and its own made-up commit.
taggedVersions :: UpdateSource -> [EbuildVersion] -> [UpstreamVersion]
taggedVersions src = map one
  where
    one ver = case src of
      GitHub _ _ prefix ->
        UpstreamVersion
          { upVersion = ver,
            upTag = Just (prefix <> renderPVNoRev ver),
            upCommit = Just (fakeCommit ver)
          }
      _ -> untaggedVersion ver

-- | A 40-hex commit that differs between versions.
fakeCommit :: EbuildVersion -> T.Text
fakeCommit = T.justifyLeft 40 'c' . T.map (\c -> if c == '.' then 'a' else c) . renderPVNoRev

-- | The start of a GitHub tag archive: a gzipped tar whose pax global header
-- has the given comment, or a plain first entry.
fakeTagArchive :: Maybe T.Text -> BS.ByteString
fakeTagArchive mCommit = BL.toStrict (GZip.compress (BL.fromStrict tar))
  where
    tar = case mCommit of
      Nothing -> entry '5' "foo-1.0/" "" <> BS.replicate 1024 0
      Just commit ->
        entry 'g' "pax_global_header" ("52 comment=" <> encodeUtf8 commit <> "\n")
          <> entry '5' "foo-1.0/" ""
          <> BS.replicate 1024 0
    entry kind name body = header kind name (BS.length body) <> padded 512 body
    header kind name size =
      padded 512 $
        padded 124 name
          <> BSC.pack (printf "%011o" size)
          <> BS.replicate 21 0
          <> BSC.singleton kind
    padded n bytes = bytes <> BS.replicate ((n - BS.length bytes) `mod` n) 0

-- | A version-list fake as a tagged listing.
listTagged ::
  (UpdateSource -> IO (Either T.Text [EbuildVersion])) ->
  UpdateSource ->
  IO (Either T.Text [UpstreamVersion])
listTagged list src = fmap (taggedVersions src) <$> list src

-- | Every tag has a full release.
fullyReleased :: ReleaseLookup
fullyReleased =
  ReleaseLookup
    { rlFullRelease = \_ _ _ -> pure (Right True),
      rlCommitDate = \_ _ _ -> pure Nothing
    }

-- | Minimal ApplyEnv for content-fix / unit-apply tests.
mkTestApplyEnv ::
  GitOps ->
  PlanOps ->
  ManifestRun ->
  ReleaseOps ->
  VendorOps ->
  Maybe FilePath ->
  MVar () ->
  MVar () ->
  IO ApplyEnv
mkTestApplyEnv gitOps planOps ebuildRun releaseOps vendorOps assetsRoot assetsLock overlayLock = do
  treeLock <- newTreeLock
  depsBase <- productionDepsPlanOps "/nonexistent/gentoo-tree" (Just "tok") 1 Nothing
  tempRun <- newRunId >>= openRunRootWith
  let depsOps =
        depsBase
          { dpoGentooTree = poGentooTree planOps,
            dpoListVersions = poListVersions planOps,
            dpoReleases = poReleases planOps,
            dpoOnUpstreamTags = \_ _ _ -> pure (),
            dpoFetchGoMod = poFetchGoMod planOps,
            dpoWorkBudget = poWorkBudget planOps,
            dpoGoCeilingsCache = poCeilingsCache planOps
          }
  (cache, _) <- openCheckCache CacheDisabled False "/tmp"
  compressSlot <- newPackSlot
  inFlight <- newIORef Map.empty
  shutdown <- newShutdown
  publish <- newPublishControl (Just testOverlayTarget) (\_ _ _ -> pure (Right ())) (\_ _ _ _ _ -> pure (Right ()))
  pure
    ApplyEnv
      { aeFetcher = \_ -> pure (Left "unused"),
        aeHttpLbs = \_ -> pure (Left "unused http"),
        aeGitOps = gitOps,
        aeEbuildRunner = const ebuildRun,
        aeEgencacheRunner = mockEgencacheWriteMatching,
        aeVendorOps = vendorOps,
        aeNpmCacheOps = productionNpmCacheOps compressSlot,
        aeBunCacheOps = productionBunCacheOps compressSlot,
        aeCargoOps = productionCargoOps compressSlot,
        aeCargoCommits = mempty,
        aeCargoGitLocks = mempty,
        aeCraftLanguagePins = mempty,
        aeSbclDepsOps = productionSbclDepsOps compressSlot,
        aeUvDepsOps = productionUvDepsOps compressSlot,
        aePdmDepsOps = productionPdmDepsOps compressSlot,
        aeSeedDistfiles = \_ _ _ -> pure (Right ()),
        aeSourceArchives = SourceArchiveOps (\_ _ -> pure (Right ())) (\_ -> pure (Right ())) (\_ _ -> pure (Right ())),
        aeReleaseOps = releaseOps,
        aeAssetsRoot = assetsRoot,
        aeGitHubToken = Just "tok",
        aeAssetsOwner = "0x6d6e647a",
        aeAssetsRepo = "mndz-overlay-assets",
        aeAssetsLock = assetsLock,
        aeOverlayLock = overlayLock,
        aeTreeLock = treeLock,
        aeJobs = 1,
        aeXzThreads = 1,
        aePackSlot = compressSlot,
        aeMulti = noopMultiHandle,
        aePlanOps = planOps,
        aeDepsPlanOps = depsOps,
        aeTempRun = tempRun,
        aeCheckCache = cache,
        aeMaterializeDocker = Nothing,
        aeAtomClosure = Nothing,
        aeGitOperationsHealth = pure (Right ()),
        aeReleaseSigningSession = pure (),
        aeGate = passThroughGate,
        aeHold = \_ -> pure (Right "/held/test-entry"),
        aePublish = publish,
        aeDiskAdmission = Nothing,
        aeStageCopy = \_ _ -> copyStagingFile,
        aeReserveDistFetch = \_ _ _ -> pure (Right ()),
        aeWithDiskUnit = \_ _ action -> Right <$> action,
        aeInFlight = inFlight,
        aeShutdown = shutdown
      }

-- | Write a matching md5-dict cache file for one ebuild.

-- | Write a matching md5-dict cache file for one ebuild.
writeMatchingCacheFile :: FilePath -> T.Text -> T.Text -> T.Text -> FilePath -> IO ()
writeMatchingCacheFile overlayRoot category pn verText ebuildPath = do
  md5 <- withNewTreeLock $ \tree -> ebuildFileMd5 tree ebuildPath
  let cpath = cacheFilePath overlayRoot category pn verText
  createDirectoryIfMissing True (takeDirectory cpath)
  TIO.writeFile cpath ("_md5_=" <> md5 <> "\nDESCRIPTION=test\n")

-- | Matching cache for every non-live ebuild under a package directory.

-- | Matching cache for every non-live ebuild under a package directory.
writeMatchingCachesForPackage :: FilePath -> T.Text -> T.Text -> FilePath -> IO ()
writeMatchingCachesForPackage overlayRoot category pn pkgDir = do
  vers <- withNewTreeLock $ \tree -> listNonLiveEbuildVersions tree pkgDir pn
  mapM_ (uncurry (writeMatchingCacheFile overlayRoot category pn)) vers

-- | Mock egencache: rewrite matching cache entries for requested atoms.

-- | Mock egencache: rewrite matching cache entries for requested atoms.
mockEgencacheWriteMatching :: EgencacheRequest -> IO (Either T.Text ())
mockEgencacheWriteMatching req = do
  let root = erOverlayRoot req
      atoms =
        if null (erAtoms req)
          then []
          else erAtoms req
  if null atoms
    then pure (Right ())
    else do
      mapM_
        ( \atom ->
            case T.breakOn "/" atom of
              (cat, rest)
                | Just ('/', pn) <- T.uncons rest -> do
                    let pkgDir = root </> T.unpack cat </> T.unpack pn
                    writeMatchingCachesForPackage root cat pn pkgDir
                | otherwise -> pure ()
        )
        atoms
      pure (Right ())

unusedVendorOps :: VendorOps
unusedVendorOps =
  VendorOps
    { voClone = \_ _ _ -> pure (Left "unused"),
      voHostGoVersion = pure (Right "1.26.5"),
      voGoModDownload = \_ -> pure (Left "unused"),
      voTarXz = \_ _ _ -> pure (Left "unused")
    }

unusedReleaseOps :: ReleaseOps
unusedReleaseOps =
  ReleaseOps
    { roGetReleaseByTag = \_ _ _ -> pure (Right Nothing),
      roDownloadAsset = \_ _ -> pure (Left "unused"),
      roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "unused"))
    }

testOverlayTarget :: OverlayTarget
testOverlayTarget = OverlayTarget "refs/heads/main" "upstream" "refs/heads/stable" "https://github.com/org/overlay.git"

-- | Fetcher that records its peak number of simultaneous callers.
peakFetcher :: IORef (Int, Int) -> UpdateSource -> IO (Either T.Text EbuildVersion)
peakFetcher ref _ = do
  atomicModifyIORef' ref (\(cur, peak) -> ((cur + 1, max peak (cur + 1)), ()))
  threadDelay 100_000
  atomicModifyIORef' ref (\(cur, peak) -> ((cur - 1, peak), ()))
  pure (Right (parseEbuildVersion "0.1.0"))

-- | Write @script@ to @path@ as an executable, replacing what is there. Use
-- this for every program a test runs: the @install@ child is the only process
-- that opens it for writing. If this process did, a child forked by a
-- concurrent test could keep it open, and running it would fail with ETXTBSY.
installScript :: FilePath -> String -> IO ()
installScript path script =
  void (readProcess "install" ["-m", "755", "/dev/stdin", path] script)

-- | Install @dir/name@ as an executable @sh@ script with @body@.
installStub :: FilePath -> FilePath -> [String] -> IO ()
installStub dir name body =
  installScript (dir </> name) (unlines ("#!/bin/sh" : body))

-- | Fields of @/proc/<pid>/stat@ after the command name: state, ppid, pgrp,
-- session, and so on. 'Nothing' once the process is gone.
procStat :: String -> IO (Maybe [String])
procStat pid = do
  body <- try @IOException $ do
    text <- readFile ("/proc" </> pid </> "stat")
    length text `seq` pure text
  pure $ case body of
    Left _ -> Nothing
    Right text ->
      case break (== ')') (reverse text) of
        (afterName, _ : _) -> Just (words (reverse afterName))
        _ -> Nothing

-- | Gone, or a zombie waiting for its reaper.
processGone :: String -> IO Bool
processGone pid = do
  st <- procStat pid
  pure $ case st of
    Nothing -> True
    Just ("Z" : _) -> True
    Just _ -> False

waitGone :: Int -> String -> IO Bool
waitGone budgetMs pid = do
  gone <- processGone pid
  if gone || budgetMs <= 0
    then pure gone
    else threadDelay 100_000 >> waitGone (budgetMs - 100) pid
