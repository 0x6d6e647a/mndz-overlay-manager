{-# LANGUAGE OverloadedStrings #-}

module Test.Support
  ( referenceRows,
    fromJson,
    pythonSlots,
    dualArchGoCeilings,
    offlineDepsPlanOps,
    goModNeeds,
    mkTestApplyEnv,
    planOne,
    planAndApply,
    planAndApplyWith,
    latestIs,
    taggedVersions,
    fakeCommit,
    fakeTagArchive,
    listTagged,
    fullyReleased,
    sidecarsDirty,
    testOverlayTarget,
    writeMatchingCacheFile,
    writeMatchingCachesForPackage,
    mockEgencacheWriteMatching,
    peakFetcher,
    plentyOfSpace,
    nearlyFull,
    scratchStore,
    filesOver,
    unusedVendorOps,
    unusedReleaseOps,
    installScript,
    installStub,
    procStat,
    waitGone,
    printedLines,
    reusedReleases,
    everyArchitectureStays,
    architecturesWithout,
    onlyKeywords,
    fetching,
    grokBotFeed,
    renameTo,
    crushWork,
    withEbuildOf,
    withMode,
    collectEbuilds,
  )
where

import CLI.Jobs (newPackSlot)
import CLI.Progress
  ( noopMultiHandle,
  )
import CLI.Results (reportOutcomes)
import Codec.Compression.GZip qualified as GZip
import Colog (LogAction, Message, usingLoggerT)
import Config.Types (CheckCacheTtl (..))
import Control.Concurrent (threadDelay)
import Control.Concurrent.MVar (MVar)
import Control.Exception (IOException, bracket_, try)
import Control.Monad (void)
import Data.Aeson qualified as Aeson
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BSC
import Data.ByteString.Lazy qualified as BL
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.List (isSuffixOf)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, maybeToList)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Text.IO qualified as TIO
import Metrics.Core (noopMetrics)
import Overlay.Discovery (DiscoveryError, collectOverlay)
import Overlay.Types (Ebuild)
import Overlay.Version
  ( EbuildVersion (..),
    parseEbuildVersion,
    renderPV,
  )
import System.Directory (createDirectoryIfMissing)
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (createTempDirectory, getCanonicalTemporaryDirectory, withSystemTempDirectory)
import System.Posix.Files (accessModes, fileMode, getFileStatus, intersectFileModes, setFileMode)
import System.Posix.Types (FileMode)
import System.Process (readProcess)
import Text.Printf (printf)
import Update.Apply
  ( ApplyEnv (..),
    DepsWork (..),
    ManifestRun,
    PackagePlanResult (..),
    PlanEnv (..),
    PlannedWork (..),
    newPublishControl,
    planPackage,
    planResultToOutcome,
  )
import Update.Apply.TestSupport
  ( Architectures (..),
    EbuildArchitectures (..),
    applyNeedsWork,
    renderPVNoRev,
  )
import Update.Architectures.Plan (EbuildRule (..), ReadEbuildRule)
import Update.Assets.Layout (localAssets)
import Update.Assets.Release
  ( ReleaseFailure (..),
    ReleaseOps (..),
  )
import Update.Bun.Cache (BunCacheOps (..), productionBunCacheOps)
import Update.Cargo.Crates (CargoOps (..), productionCargoOps)
import Update.Check (PackageEntry (..), RenameWork (..), groupByPackage)
import Update.CheckCache (openCheckCache)
import Update.Deps.Plan (DepsPlanOps (..), productionDepsPlanOpsWithLatch)
import Update.DiskSpace (ReadFreeBytes)
import Update.Gate (passThroughGate)
import Update.Gate.Staging (copyStagingFile)
import Update.Git (GitOps (..), OverlayTarget (..))
import Update.GitHub (newGitHubLatch)
import Update.Go.Lanes (RuntimeLanePlan)
import Update.Go.Vendor
  ( VendorOps (..),
  )
import Update.Http (HttpLbs)
import Update.Md5Cache
  ( EgencacheRequest (..),
    cacheFilePath,
    ebuildFileMd5,
    listNonLiveEbuildVersions,
  )
import Update.Npm.Cache (productionNpmCacheOps)
import Update.OverlayTree (newTreeLock, withNewTreeLock)
import Update.OverlayWaves (overlayCeilingProviderForKey)
import Update.Pdm.Deps (PdmDepsOps (..), productionPdmDepsOps)
import Update.Runtime.Ceilings
  ( Arch,
    ArchCeilings (..),
    RuntimeCeilings (..),
  )
import Update.Sbcl.Deps (SbclDepsOps (..), productionSbclDepsOps)
import Update.Shutdown (newShutdown)
import Update.SourceArchive (SourceArchiveOps (..))
import Update.TempWorkspace (newRunId, openRunRootWith)
import Update.Types
  ( ApplyOutcome,
    EcosystemSpec (..),
    Fetcher,
    SuccessLine (..),
    UpdateSource (..),
    fetched,
  )
import Update.UpstreamFile (UpstreamFile (..), UpstreamFiles, newUpstreamFiles)
import Update.UpstreamStore (UpstreamStore, openUpstreamStore)
import Update.UpstreamTag
  ( ReleaseLookup (..),
    UpstreamVersion (..),
    untaggedVersion,
  )
import Update.Uv.Deps (UvDepsOps (..), productionUvDepsOps)
import Update.Uv.Python (PythonSlotInventory, inventoryFromRows, parseFinalPyVer)

-- | What @update@ prints to standard output for these outcomes.
printedLines :: [ApplyOutcome] -> IO [T.Text]
printedLines outcomes = do
  printed <- newIORef []
  _ <- usingLoggerT (mempty :: LogAction IO Message) (reportOutcomes (\l -> atomicModifyIORef' printed (\ls -> (ls <> [l], ()))) (\_ -> pure []) outcomes)
  readIORef printed

-- | Per version line, the release whose assets it reused.
reusedReleases :: [SuccessLine] -> [Maybe T.Text]
reusedReleases lines_ = [release | SuccessLine {slAssetsReused = release} <- lines_]

-- | The rows of a table in @test/fixtures/references@, without its header.
referenceRows :: FilePath -> IO [[T.Text]]
referenceRows name = map (T.splitOn "\t") . drop 1 . T.lines <$> TIO.readFile ("test/fixtures/references" </> name)

-- | Give a path another mode while the action runs. A mode without read
-- permission does not stop root.
withMode :: FileMode -> FilePath -> IO a -> IO a
withMode mode path action = do
  before <- intersectFileModes accessModes . fileMode <$> getFileStatus path
  bracket_ (setFileMode path mode) (setFileMode path before) action

-- | Python slots from the slot, version and keywords of ebuilds.
pythonSlots :: [(T.Text, T.Text, [T.Text])] -> PythonSlotInventory
pythonSlots rows = inventoryFromRows [(slot, version pv, keywords) | (slot, pv, keywords) <- rows]
  where
    version pv = fromMaybe (error ("not a final version: " <> T.unpack pv)) (parseFinalPyVer pv)

-- | A reference column that holds JSON.
fromJson :: (Aeson.FromJSON a) => T.Text -> a
fromJson column = either (\err -> error ("not the expected JSON: " <> T.unpack column <> ": " <> err)) id (Aeson.eitherDecodeStrict (encodeUtf8 column))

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

-- | 'goPathsDirty' of a clean worktree in which checksum sidecars were just
-- written.
sidecarsDirty :: FilePath -> [FilePath] -> IO (Either T.Text Bool)
sidecarsDirty _ paths = pure (Right (any (".sha256" `isSuffixOf`) paths))

-- | A store of upstream files in a new directory. The run of the test suite
-- removes it.
scratchStore :: IO UpstreamStore
scratchStore = do
  tmp <- getCanonicalTemporaryDirectory
  openUpstreamStore (\_ -> pure ()) =<< createTempDirectory tmp "om-store-"

-- | A run's reader of upstream files over this HTTP runner and token.
filesOver :: HttpLbs -> Maybe T.Text -> IO UpstreamFiles
filesOver http token = do
  latch <- newGitHubLatch
  newUpstreamFiles noopMetrics http latch token =<< scratchStore

-- | An answer for tests that are not about architectures.
everyArchitectureStays :: ReadEbuildRule
everyArchitectureStays = architecturesWithout []

-- | A dependency @a/b@ of every ebuild is missing on these architectures.
architecturesWithout :: [Arch] -> ReadEbuildRule
architecturesWithout gone _ _ =
  pure . Right $
    EbuildRule
      { erArchitectures = \arches ->
          Architectures
            { arStaying = arches `Set.difference` Set.fromList gone,
              arMissing = Map.fromSet (const (Set.singleton "a/b")) (arches `Set.intersection` Set.fromList gone),
              arRules = Set.empty
            },
        erWithoutDownload = const Set.empty
      }

-- | Planner operations for tests. A listing, a @go.mod@ read or an HTTP request
-- that the test does not fake fails instead of going to the network. Every
-- version is released.
offlineDepsPlanOps :: IO DepsPlanOps
offlineDepsPlanOps = do
  latch <- newGitHubLatch
  store <- scratchStore
  base <- productionDepsPlanOpsWithLatch noopMetrics (\_ -> pure (Left "unused http")) latch everyArchitectureStays store "/nonexistent/gentoo-tree" (Just "tok") Nothing
  pure
    base
      { dpoListVersions = \_ -> pure (Left "unused"),
        dpoReleases = fullyReleased,
        dpoFetchGoMod = \_ -> pure (FileFailed "unused")
      }

-- | The @go.mod@ of every tag needs this Go version.
goModNeeds :: T.Text -> DepsPlanOps -> DepsPlanOps
goModNeeds version ops = ops {dpoFetchGoMod = \_ -> pure (FileBody ("module x\ngo " <> version <> "\n"))}

-- | Minimal ApplyEnv for content-fix / unit-apply tests. The function changes
-- 'offlineDepsPlanOps' for the test.
mkTestApplyEnv ::
  GitOps ->
  (DepsPlanOps -> DepsPlanOps) ->
  ManifestRun ->
  ReleaseOps ->
  VendorOps ->
  Maybe FilePath ->
  MVar () ->
  MVar () ->
  IO ApplyEnv
mkTestApplyEnv gitOps adjustPlanOps ebuildRun releaseOps vendorOps assetsRoot assetsLock overlayLock = do
  treeLock <- newTreeLock
  depsOps <- adjustPlanOps <$> offlineDepsPlanOps
  tempRun <- newRunId >>= openRunRootWith
  (cache, _) <- openCheckCache CacheDisabled False "/tmp"
  compressSlot <- newPackSlot
  inFlight <- newIORef Map.empty
  shutdown <- newShutdown
  publish <- newPublishControl (Just testOverlayTarget) (\_ _ _ -> pure (Right ())) (\_ _ _ _ _ -> pure (Right ()))
  pure
    ApplyEnv
      { aeHttpLbs = \_ -> pure (Left "unused http"),
        aeGitOps = gitOps,
        aeEbuildRunner = const ebuildRun,
        aeEgencacheRunner = mockEgencacheWriteMatching,
        aeVendorOps = vendorOps,
        aeNpmCacheOps = productionNpmCacheOps compressSlot,
        aeBunCacheOps = (productionBunCacheOps compressSlot) {bcoFreeBytes = plentyOfSpace},
        aeCargoOps = (productionCargoOps compressSlot) {coFreeBytes = plentyOfSpace},
        aeCargoCommits = mempty,
        aeCargoGitLocks = mempty,
        aeCraftLanguagePins = mempty,
        aeSbclDepsOps = (productionSbclDepsOps compressSlot) {sdoFreeBytes = plentyOfSpace},
        aeUvDepsOps = (productionUvDepsOps compressSlot) {udoFreeBytes = plentyOfSpace},
        aePdmDepsOps = (productionPdmDepsOps compressSlot) {pdoFreeBytes = plentyOfSpace},
        aeSeedDistfiles = \_ _ _ -> pure (Right ()),
        aeSourceArchives = SourceArchiveOps (\_ _ -> pure (Right True)) (\_ -> pure (Right ())) (\_ _ -> pure (Right ())),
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
        aeFreeBytes = plentyOfSpace,
        aeWithDiskUnit = \_ _ action -> Right <$> action,
        aeInFlight = inFlight,
        aeShutdown = shutdown
      }

-- | Plan a package of the overlay with the latest versions that this fetcher
-- gives. The overlay package that its runtime ceilings come from counts as
-- selected.
planOne :: Fetcher -> ApplyEnv -> FilePath -> PackageEntry -> IO PackagePlanResult
planOne fetch env overlayRoot entry = do
  byPkg <- groupByPackage <$> (either (fail . show) pure =<< collectEbuilds overlayRoot)
  planPackage planEnv byPkg entry
  where
    key = peKey entry
    planEnv =
      PlanEnv
        { peFetcher = fetch,
          peDepsPlanOps = (aeDepsPlanOps env) {dpoOverlayRoot = Just overlayRoot},
          peCheckCache = aeCheckCache env,
          peNetJobs = aeJobs env,
          peMulti = aeMulti env,
          peSelectedKeys = key : maybeToList (overlayCeilingProviderForKey key),
          peObserveTree = withNewTreeLock
        }

-- | 'planOne', and apply the plan as @update@ does.
planAndApplyWith :: Fetcher -> ApplyEnv -> FilePath -> PackageEntry -> IO [ApplyOutcome]
planAndApplyWith fetch env overlayRoot entry =
  planOne fetch env overlayRoot entry >>= \case
    PlanNeedsWork _ work -> applyNeedsWork env overlayRoot entry work
    result -> pure (maybeToList (planResultToOutcome result))

-- | 'planAndApplyWith' for a package without one latest version. Asking for
-- one fails.
planAndApply :: ApplyEnv -> FilePath -> PackageEntry -> IO [ApplyOutcome]
planAndApply = planAndApplyWith (\_ -> pure (Left "unused"))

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

-- | More free space than any builder or admission check asks for, whatever
-- the host has. Give it to every test that builds or materializes.
plentyOfSpace :: ReadFreeBytes
plentyOfSpace _ = pure (Right (1024 * 1024 * 1024 * 1024))

-- | One MiB, which is too little for every builder and admission check.
nearlyFull :: ReadFreeBytes
nearlyFull _ = pure (Right (1024 * 1024))

unusedVendorOps :: VendorOps
unusedVendorOps =
  VendorOps
    { voClone = \_ _ _ -> pure (Left "unused"),
      voHostGoVersion = pure (Right "1.26.5"),
      voGoModDownload = \_ -> pure (Left "unused"),
      voTarXz = \_ _ _ -> pure (Left "unused"),
      voFreeBytes = plentyOfSpace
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

-- | Grok Bot's stable feed: version, commit, and the two names of an
-- architecture in the download URL.
grokBotFeed :: T.Text -> T.Text -> T.Text -> T.Text -> BL.ByteString
grokBotFeed ver commit linux debArch =
  let deb =
        "https://downloads.cursor.com/grokbot/stable/"
          <> commit
          <> "/linux/"
          <> linux
          <> "/grok-bot_"
          <> ver
          <> "_"
          <> debArch
          <> ".deb"
      obj =
        "{\"version\":\""
          <> ver
          <> "\",\"commitSha\":\""
          <> commit
          <> "\",\"debUrl\":\""
          <> deb
          <> "\"}"
   in BL.fromStrict (encodeUtf8 obj)

-- | A fetch whose versions exist for every architecture.
fetching :: (UpdateSource -> IO (Either T.Text EbuildVersion)) -> Fetcher
fetching = (fmap (fmap fetched) .)

-- | An ebuild with these @KEYWORDS@ and no flag rules.
onlyKeywords :: [T.Text] -> EbuildArchitectures
onlyKeywords keywords = EbuildArchitectures keywords Set.empty

-- | Every upstream has this latest version.
latestIs :: T.Text -> Fetcher
latestIs version _ = pure (Right (fetched (parseEbuildVersion version)))

-- | Planned work that renames a package to this version, for ebuilds that have
-- @KEYWORDS="~amd64"@.
renameTo :: T.Text -> PlannedWork
renameTo version =
  PlannedGitMv
    RenameWork
      { rwTarget = parseEbuildVersion version,
        rwArchitectures = onlyKeywords ["~amd64"],
        rwChange = Nothing,
        rwWaits = False
      }

-- | Planned work on charmbracelet's crush: the plan, its local versions, and
-- those of them that change without a new version.
crushWork :: RuntimeLanePlan -> [EbuildVersion] -> [EbuildVersion] -> DepsWork
crushWork plan localPVs contentFix =
  DepsWork
    { pdEco = Go Nothing,
      pdSource = GitHub "charmbracelet" "crush" "v",
      pdPlan = plan,
      pdLanePlan = plan,
      pdLocalPVs = localPVs,
      pdContentFix = contentFix,
      pdArchitectureChanges = [],
      pdForceFull = [],
      pdAssets = localAssets [],
      pdRefused = [],
      pdHypoProvider = Nothing
    }

-- | Put a package's ebuild on disk with these @KEYWORDS@.
withEbuildOf :: PackageEntry -> T.Text -> (PackageEntry -> IO a) -> IO a
withEbuildOf entry keywords use =
  withSystemTempDirectory "om-ebuild" $ \tmp -> do
    let path = tmp </> (T.unpack (pePN entry <> "-" <> renderPV (peLocal entry)) <> ".ebuild")
    TIO.writeFile path ("EAPI=8\nKEYWORDS=\"" <> keywords <> "\"\n")
    use entry {pePath = path}

-- | The ebuilds of an overlay whose directories can all be read.
collectEbuilds :: FilePath -> IO (Either DiscoveryError [Ebuild])
collectEbuilds = fmap (fmap fst) . collectOverlay
