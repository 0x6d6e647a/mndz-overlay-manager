{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- | Free-space estimation and command-level feasibility gate for @update@.
--
-- Pure need math (baselines × ecosystem factors + fixed margin), multi-unit
-- max / concurrent-sum under @--jobs@, same-device merge, injectable free-space
-- probes (production uses POSIX @statvfs@).
module Update.DiskSpace
  ( -- * Constants
    safetyMarginBytes,
    factorGoFull,
    factorCargo,
    factorCargoGitVendor,
    factorNpmBun,
    factorInstallTree,
    factorSbcl,
    factorUv,
    factorPdm,
    factorReuse,
    factorDistDirFetch,
    floorGoTemp,
    floorCargoTemp,
    floorCargoGitVendorTemp,
    floorNpmBunTemp,
    floorInstallTreeTemp,
    floorSbclTemp,
    floorUvTemp,
    floorPdmTemp,
    floorReuseTemp,
    floorGitMvDist,

    -- * Classification
    MaterializeClass (..),
    materializeClassForEcosystem,
    materializeClassFull,
    materializeClassFullFor,

    -- * Pure estimates
    estimateNeedBytes,
    maxNeed,
    concurrentSumNeed,
    combineSameDeviceNeeds,

    -- * Manifest baselines
    ManifestDistEntry (..),
    parseManifestDistEntries,
    lookupManifestBaselineBySuffix,
    lookupManifestBaselineForClass,

    -- * Roots and free space
    resolveTempRoot,
    ReadFreeBytes,
    getFreeBytes,
    getDeviceId,
    directoryTreeBytes,

    -- * Manifest fetch estimate
    FetchFile (..),
    FetchEstimate (..),
    manifestFetchFiles,
    estimateManifestFetch,

    -- * Unit plans and gate
    FsRole (..),
    UnitDiskPlan (..),
    unitPlan,
    DiskSpaceProbe (..),
    productionDiskSpaceProbe,
    DiskGateOk (..),
    evaluateDiskFeasibility,
    runDiskSpaceGate,
    formatBytesHuman,
    checkTempNeedAtAdmit,
    checkPostCloneSpace,
    checkPostCloneForClass,
    postCloneRemainingEstimate,
    presentDistfileNeed,
    readManifestMaybe,
    readMd5CacheSrcUri,
    DiskAdmission,
    newDiskAdmission,
    extendDiskPlans,
    withDiskUnit,
    reserveDistCopy,
    reserveDistFetch,
    seedWithDiskAdmission,
    settleManifestFetch,
    copyWithDiskAdmission,
    diskStaged,
    diskCopyDone,
    diskFetchDone,
    diskUnitStaged,
    diskGateWait,
    AdmissionNode (..),
    diskBlockedOn,
  )
where

import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Concurrent.STM (TVar, atomically, check, newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (finally, mask, try)
import Control.Monad (when)
import Data.Aeson ((.=))
import Data.Containers.ListUtils (nubOrd)
import Data.Either (fromRight)
import Data.List (sortBy)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, mapMaybe)
import Data.Ord (Down (..), comparing)
import Data.Ratio (denominator, numerator, (%))
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Metrics.Core (Metrics, withSpan)
import System.Directory
  ( doesDirectoryExist,
    doesFileExist,
    getFileSize,
    getTemporaryDirectory,
    listDirectory,
  )
import System.Environment (lookupEnv)
import System.FilePath (takeDirectory, (</>))
import System.Posix.Files
  ( deviceID,
    fileSize,
    getFileStatus,
    getSymbolicLinkStatus,
    isDirectory,
    isRegularFile,
    isSymbolicLink,
  )
import System.Posix.Types (DeviceID)
import Update.DiskSpace.StatVfs (freeBytesStatvfs)
import Update.Hardcoded (isInstallTreePackage, isStorytoldCraftApp)
import Update.Types
  ( EcosystemSpec (..),
    PackageKey (..),
    splitPackageKey,
  )

------------------------------------------------------------------------
-- Constants (named product values; calibrate without changing formula)
------------------------------------------------------------------------

-- | Fixed safety margin added to every filesystem need estimate.
safetyMarginBytes :: Integer
safetyMarginBytes = 256 * 1024 * 1024

factorGoFull :: Rational
factorGoFull = 5

factorCargo :: Rational
factorCargo = 12

-- | 'factorCargo' plus the transient @cargo vendor@ copy of the staged
-- registry crates (design R1). Measured on designcraft 0.21.1: 654,475,038
-- bytes of staged crates for a 50,580,748-byte crates tarball, 12.9x.
factorCargoGitVendor :: Rational
factorCargoGitVendor = factorCargo + 13

factorNpmBun :: Rational
factorNpmBun = 4

-- | An installed tree for two architectures and the arm64 build check.
-- Measured on opencode 2.6.7: 2,614 MiB of clone, packages and Bun's arm64
-- program plus 359 MiB of archive, 8.3x the archive.
factorInstallTree :: Rational
factorInstallTree = 9

factorSbcl :: Rational
factorSbcl = 10

factorUv :: Rational
factorUv = 4

factorPdm :: Rational
factorPdm = 4

-- | Near-exact reuse / DISTDIR fetch growth (≤ ~10%).
factorReuse :: Rational
factorReuse = 11 % 10

factorDistDirFetch :: Rational
factorDistDirFetch = 11 % 10

floorGoTemp :: Integer
floorGoTemp = 3 * giB

floorCargoTemp :: Integer
floorCargoTemp = (3 * giB) `div` 2

-- | 'floorCargoTemp' plus one staged-crates copy for git vendoring.
floorCargoGitVendorTemp :: Integer
floorCargoGitVendorTemp = floorCargoTemp + giB

floorNpmBunTemp :: Integer
floorNpmBunTemp = (3 * giB) `div` 2

floorInstallTreeTemp :: Integer
floorInstallTreeTemp = 3 * giB

floorSbclTemp :: Integer
floorSbclTemp = 2 * giB

floorUvTemp :: Integer
floorUvTemp = giB

floorPdmTemp :: Integer
floorPdmTemp = 512 * 1024 * 1024

floorReuseTemp :: Integer
floorReuseTemp = 512 * 1024 * 1024

-- | Manager DISTDIR floor for GitMv / unknown missing distfile fetches.
floorGitMvDist :: Integer
floorGitMvDist = 512 * 1024 * 1024

giB :: Integer
giB = 1024 * 1024 * 1024

------------------------------------------------------------------------
-- Classification
------------------------------------------------------------------------

-- | How a unit will write to temp / distfiles.
data MaterializeClass
  = FullGo
  | FullCargo
  | -- | Full-path Cargo for a Storytold craft app, which also vendors git
    -- crates (a transient copy of the staged registry crates).
    FullCargoGitVendor
  | FullNpmBun
  | -- | Full-path Bun for a package whose archive is the installed tree.
    FullInstallTree
  | FullSbcl
  | FullUv
  | FullPdm
  | ReusePath
  | GitMvFetch
  deriving (Eq, Show)

materializeClassForEcosystem :: EcosystemSpec -> MaterializeClass
materializeClassForEcosystem eco =
  case eco of
    Go _ -> FullGo
    Cargo {} -> FullCargo
    NpmEco -> FullNpmBun
    Bun -> FullNpmBun
    Sbcl -> FullSbcl
    Uv _ -> FullUv
    Pdm _ -> FullPdm

-- | Full-path class for an ecosystem (never reuse).
materializeClassFull :: EcosystemSpec -> MaterializeClass
materializeClassFull = materializeClassForEcosystem

-- | Full-path class for one package: Storytold craft apps vendor git crates,
-- and some Bun packages keep their installed tree.
materializeClassFullFor :: PackageKey -> EcosystemSpec -> MaterializeClass
materializeClassFullFor key eco =
  case (materializeClassFull eco, splitPackageKey key) of
    (FullCargo, Just (_, pn)) | isStorytoldCraftApp pn -> FullCargoGitVendor
    (FullNpmBun, _) | isInstallTreePackage key -> FullInstallTree
    (cls, _) -> cls

------------------------------------------------------------------------
-- Pure estimates
------------------------------------------------------------------------

-- | @floor_or (baseline × factor) + margin@; no baseline → ecosystem floor + margin.
estimateNeedBytes :: MaterializeClass -> Maybe Integer -> Integer
estimateNeedBytes cls mBaseline =
  let body = case mBaseline of
        Just b | b > 0 -> scaleUp b (factorFor cls)
        _ -> floorFor cls
   in body + safetyMarginBytes

factorFor :: MaterializeClass -> Rational
factorFor = \case
  FullGo -> factorGoFull
  FullCargo -> factorCargo
  FullCargoGitVendor -> factorCargoGitVendor
  FullNpmBun -> factorNpmBun
  FullInstallTree -> factorInstallTree
  FullSbcl -> factorSbcl
  FullUv -> factorUv
  FullPdm -> factorPdm
  ReusePath -> factorReuse
  GitMvFetch -> factorDistDirFetch

floorFor :: MaterializeClass -> Integer
floorFor = \case
  FullGo -> floorGoTemp
  FullCargo -> floorCargoTemp
  FullCargoGitVendor -> floorCargoGitVendorTemp
  FullNpmBun -> floorNpmBunTemp
  FullInstallTree -> floorInstallTreeTemp
  FullSbcl -> floorSbclTemp
  FullUv -> floorUvTemp
  FullPdm -> floorPdmTemp
  ReusePath -> floorReuseTemp
  GitMvFetch -> floorGitMvDist

scaleUp :: Integer -> Rational -> Integer
scaleUp n r =
  let num = numerator r
      den = denominator r
   in (n * num + den - 1) `div` den

-- | Largest single-unit need (0 when empty).
maxNeed :: [Integer] -> Integer
maxNeed [] = 0
maxNeed xs = maximum xs

-- | Sum of the up to @n@ largest unit needs (package job concurrency).
concurrentSumNeed :: Int -> [Integer] -> Integer
concurrentSumNeed n xs
  | n <= 0 = 0
  | otherwise =
      let top = take n (sortBy (comparing Down) xs)
       in sum top

-- | When two path need lists share a device, combine unit needs for that device.
-- Each list entry is one unit's need on that path; same-index units that write to
-- both paths on the same device contribute the sum of their path needs as one unit.
combineSameDeviceNeeds :: [Integer] -> [Integer] -> [Integer]
combineSameDeviceNeeds as bs =
  case (as, bs) of
    ([], ys) -> ys
    (xs, []) -> xs
    _ ->
      -- Pairwise max-length zip: unit i contributes a_i + b_i when both present.
      let len = max (length as) (length bs)
          aPad = as ++ replicate (len - length as) 0
          bPad = bs ++ replicate (len - length bs) 0
       in zipWith (+) aPad bPad

------------------------------------------------------------------------
-- Manifest DIST parse
------------------------------------------------------------------------

data ManifestDistEntry = ManifestDistEntry
  { mdeName :: Text,
    mdeSize :: Integer
  }
  deriving (Eq, Show)

-- | Parse @DIST \<name\> \<size\> …@ lines from Manifest content.
parseManifestDistEntries :: Text -> [ManifestDistEntry]
parseManifestDistEntries content =
  mapMaybe parseLine (T.lines content)
  where
    parseLine ln =
      case T.words ln of
        ("DIST" : name : sizeTxt : _)
          | Just sz <- readInteger sizeTxt,
            sz >= 0 ->
              Just ManifestDistEntry {mdeName = name, mdeSize = sz}
        _ -> Nothing

readInteger :: Text -> Maybe Integer
readInteger t =
  case reads (T.unpack t) of
    [(n, "")] -> Just n
    _ -> Nothing

-- | Largest DIST size whose basename contains @suffix@ (e.g. @-vendor.tar.xz@).
lookupManifestBaselineBySuffix :: Text -> Text -> Maybe Integer
lookupManifestBaselineBySuffix content suffix =
  let matching =
        [ mdeSize e
        | e <- parseManifestDistEntries content,
          suffix `T.isInfixOf` mdeName e,
          mdeSize e > 0
        ]
   in case matching of
        [] -> Nothing
        xs -> Just (maximum xs)

lookupManifestBaselineForClass :: Text -> MaterializeClass -> Maybe Integer
lookupManifestBaselineForClass content cls =
  case cls of
    FullGo -> lookupManifestBaselineBySuffix content "-vendor.tar.xz"
    FullCargo -> lookupManifestBaselineBySuffix content "-crates.tar.xz"
    FullCargoGitVendor -> lookupManifestBaselineBySuffix content "-crates.tar.xz"
    FullNpmBun -> lookupManifestBaselineBySuffix content "-deps.tar.xz"
    FullInstallTree -> lookupManifestBaselineBySuffix content "-deps.tar.xz"
    FullSbcl -> lookupManifestBaselineBySuffix content "-deps.tar.xz"
    FullUv -> lookupManifestBaselineBySuffix content "-deps.tar.xz"
    FullPdm -> lookupManifestBaselineBySuffix content "-deps.tar.xz"
    ReusePath ->
      firstJust
        [ lookupManifestBaselineBySuffix content "-vendor.tar.xz",
          lookupManifestBaselineBySuffix content "-deps.tar.xz",
          lookupManifestBaselineBySuffix content "-crates.tar.xz"
        ]
    GitMvFetch ->
      case [mdeSize e | e <- parseManifestDistEntries content, mdeSize e > 0] of
        [] -> Nothing
        xs -> Just (maximum xs)

firstJust :: [Maybe a] -> Maybe a
firstJust [] = Nothing
firstJust (Just x : _) = Just x
firstJust (Nothing : xs) = firstJust xs

------------------------------------------------------------------------
-- Roots + free space (production + injectable)
------------------------------------------------------------------------

-- | Effective temp root: usable @TMPDIR@, else process temporary directory.
resolveTempRoot :: IO FilePath
resolveTempRoot = do
  mTmp <- lookupEnv "TMPDIR"
  case mTmp of
    Just p | not (null p) -> do
      ok <- doesDirectoryExist p
      if ok then pure p else getTemporaryDirectory
    _ -> getTemporaryDirectory

-- | How a caller measures free space. Production passes 'getFreeBytes'; a
-- test passes a fixed answer, so its result does not depend on the host.
type ReadFreeBytes = FilePath -> IO (Either Text Integer)

-- | Free bytes available to non-root on the filesystem backing @path@.
getFreeBytes :: ReadFreeBytes
getFreeBytes path = do
  result <- try @IOError $ getFreeBytesStatvfs path
  pure $ case result of
    Left e ->
      Left $
        "failed to measure free space for "
          <> T.pack path
          <> ": "
          <> T.pack (show e)
    Right n -> Right n

-- | Production free-space probe via portable @statvfs@ binding.
getFreeBytesStatvfs :: FilePath -> IO Integer
getFreeBytesStatvfs = freeBytesStatvfs

-- | Filesystem device id for same-device merge (via @stat@).
getDeviceId :: FilePath -> IO (Either Text DeviceID)
getDeviceId path = do
  result <- try @IOError $ deviceID <$> getFileStatus path
  pure $ case result of
    Left e ->
      Left $
        "failed to resolve device for "
          <> T.pack path
          <> ": "
          <> T.pack (show e)
    Right d -> Right d

-- | Best-effort sum of regular file sizes under a directory (symlink-safe skip).
directoryTreeBytes :: FilePath -> IO (Either Text Integer)
directoryTreeBytes root = do
  result <- try @IOError $ go root
  pure $ case result of
    Left e ->
      Left $
        "failed to measure directory size for "
          <> T.pack root
          <> ": "
          <> T.pack (show e)
    Right n -> Right n
  where
    go dir = do
      names <- listDirectory dir
      foldl' (\acc n -> (+) <$> acc <*> entry (dir </> n)) (pure 0) names
    entry p = do
      st <- getSymbolicLinkStatus p
      if isSymbolicLink st
        then pure 0
        else
          if isDirectory st
            then go p
            else
              if isRegularFile st
                then pure (fromIntegral (fileSize st) :: Integer)
                else pure 0

------------------------------------------------------------------------
-- Unit plans
------------------------------------------------------------------------

data FsRole
  = RoleTemp
  | RoleManagerDist
  deriving (Eq, Show)

-- | Per-package concurrent unit (multi-PV sequential → one unit at peak).
data UnitDiskPlan = UnitDiskPlan
  { udpKey :: PackageKey,
    udpClass :: MaterializeClass,
    -- | Peak temp reservation for this unit (0 if none).
    udpTempNeed :: Integer,
    -- | Peak manager DISTDIR need the command-level gate counts (0 if present / none).
    udpDistNeed :: Integer,
    -- | Peak manager DISTDIR bytes admission reserves at unit start, without
    -- the gate's safety margin. Settled when the unit's manifest run ends.
    udpDistFetch :: Integer,
    -- | Fallbacks the estimate used, reported by the gate.
    udpWarnings :: [Text]
  }
  deriving (Eq, Show)

-- | A plan whose admission reservation equals its gate need on the distfiles
-- side and which carries no warnings.
unitPlan :: PackageKey -> MaterializeClass -> Integer -> Integer -> UnitDiskPlan
unitPlan key cls temp dist = UnitDiskPlan key cls temp dist dist []

-- | Injectable free-space / device probes for tests.
data DiskSpaceProbe = DiskSpaceProbe
  { dspFreeBytes :: FilePath -> IO (Either Text Integer),
    dspDeviceId :: FilePath -> IO (Either Text Integer)
  }

productionDiskSpaceProbe :: DiskSpaceProbe
productionDiskSpaceProbe =
  DiskSpaceProbe
    { dspFreeBytes = getFreeBytes,
      dspDeviceId = fmap (fmap fromIntegral) . getDeviceId
    }

-- | Already-present distfile under manager path contributes 0 need.
presentDistfileNeed ::
  (FilePath -> IO Bool) ->
  FilePath ->
  FilePath ->
  Integer ->
  IO Integer
presentDistfileNeed fileExists distDir basename compressedSize = do
  exists <- fileExists (distDir </> basename)
  pure $
    if exists
      then 0
      else estimateNeedBytes GitMvFetch (Just compressedSize)

-- | Best-effort Manifest read under a package directory.
readManifestMaybe :: FilePath -> IO (Maybe Text)
readManifestMaybe dir = do
  let man = dir </> "Manifest"
  exists <- doesFileExist man
  if not exists
    then pure Nothing
    else do
      result <- try @IOError (TIO.readFile man)
      pure $ case result of
        Left _ -> Nothing
        Right t -> Just t

------------------------------------------------------------------------
-- Manifest fetch estimate (DepsAndAssets)
------------------------------------------------------------------------

-- | One upstream distfile the manifest run fetches: its name in the newest
-- local PV's cache (the Manifest records that name) and under the target PV.
data FetchFile = FetchFile
  { ffOld :: Text,
    ffNew :: Text
  }
  deriving (Eq, Show)

-- | Bytes the manifest run is expected to fetch, and why the estimate fell
-- back, when it did.
data FetchEstimate = FetchEstimate
  { feBytes :: Integer,
    feFallback :: Maybe Text
  }
  deriving (Eq, Show)

-- | Upstream distfiles named by an md5-cache @SRC_URI@: assets-repository
-- URLs are dropped, @->@ names win over the URL basename, and USE-group
-- tokens are ignored because the manifest run fetches every group. Names map
-- from the newest local PV to the target PV.
manifestFetchFiles :: Text -> Text -> Text -> Text -> [FetchFile]
manifestFetchFiles assetsPrefix oldPv newPv srcUri =
  nubOrd' (go (T.words srcUri))
  where
    go = \case
      [] -> []
      (tok : rest)
        | grouping tok -> go rest
      (url : "->" : name : rest) -> keep url name <> go rest
      (url : rest) -> keep url (urlBasename url) <> go rest
    grouping tok = tok `elem` ["(", ")", "||"] || "?" `T.isSuffixOf` tok
    keep url name
      | assetsPrefix `T.isPrefixOf` url = []
      | not ("://" `T.isInfixOf` url) = []
      | T.null name = []
      | otherwise = [FetchFile {ffOld = name, ffNew = T.replace oldPv newPv name}]
    urlBasename = T.takeWhileEnd (/= '/') . T.takeWhile (\c -> c /= '?' && c /= '#')
    nubOrd' = foldr (\f acc -> f : filter (/= f) acc) []

-- | Names of the unit's own assets, which are not upstream fetches.
isAssetDistName :: Text -> Bool
isAssetDistName name = any (`T.isSuffixOf` name) ["-vendor.tar.xz", "-deps.tar.xz", "-crates.tar.xz"]

-- | Estimate the manifest fetch from the Manifest and the listed files, each
-- with whether its target name is already present in the manager distfiles.
-- 'Nothing' means the md5-cache entry was unavailable. Sizes the Manifest
-- lacks fall back to its largest non-asset @DIST@ size, then to the distfile
-- fetch floor; measured sizes scale with the distfile fetch factor.
estimateManifestFetch :: [ManifestDistEntry] -> Maybe [(FetchFile, Bool)] -> FetchEstimate
estimateManifestFetch entries = \case
  Nothing -> fallbackAll "md5-cache entry unavailable"
  Just files ->
    let sized = map (sizeOf . fst) (filter (not . snd) files)
        missing = [name | (name, Nothing) <- sized]
        measured = sum [n | (_, Just n) <- sized]
        fallbacks = [n | (_, Nothing) <- sized, Just n <- [largest]]
        floors = if null missing || isJust largest then 0 else floorGitMvDist
        reason =
          if null missing
            then Nothing
            else Just ("no Manifest size for " <> T.intercalate ", " missing)
     in FetchEstimate
          { feBytes = scaleUp (measured + sum fallbacks) factorDistDirFetch + floors,
            feFallback = reason
          }
  where
    sizes = Map.fromList [(mdeName e, mdeSize e) | e <- entries]
    largest = case [mdeSize e | e <- entries, mdeSize e > 0, not (isAssetDistName (mdeName e))] of
      [] -> Nothing
      xs -> Just (maximum xs)
    sizeOf f = (ffOld f, Map.lookup (ffOld f) sizes)
    fallbackAll why =
      FetchEstimate
        { feBytes = maybe floorGitMvDist (`scaleUp` factorDistDirFetch) largest,
          feFallback = Just why
        }

-- | The @SRC_URI@ of an md5-cache entry file, 'Nothing' when it cannot be read.
readMd5CacheSrcUri :: FilePath -> IO (Maybe Text)
readMd5CacheSrcUri path = do
  result <- try @IOError (TIO.readFile path)
  pure $ case result of
    Left _ -> Nothing
    Right body -> Just (T.unwords [T.drop (T.length "SRC_URI=") l | l <- T.lines body, "SRC_URI=" `T.isPrefixOf` l])

------------------------------------------------------------------------
-- Feasibility evaluation
------------------------------------------------------------------------

newtype DiskGateOk = DiskGateOk
  { dgoWarnings :: [Text]
  }
  deriving (Eq, Show)

-- | Pure-ish evaluation given free maps and unit plans.
evaluateDiskFeasibility ::
  Int ->
  FilePath ->
  Integer ->
  Integer ->
  FilePath ->
  Integer ->
  Integer ->
  -- | temp and manager on same device
  Bool ->
  [UnitDiskPlan] ->
  Either Text DiskGateOk
evaluateDiskFeasibility
  jobs
  tempRoot
  tempFree
  tempDev
  distPath
  distFree
  distDev
  sameDevice
  units =
    let tempNeeds = map udpTempNeed units
        distNeeds = map udpDistNeed units
        warnings = nubOrd (concatMap udpWarnings units)
     in if sameDevice || tempDev == distDev
          then
            let combined = combineSameDeviceNeeds tempNeeds distNeeds
                free = min tempFree distFree
                pathLabel =
                  T.pack tempRoot
                    <> " + manager distfiles "
                    <> T.pack distPath
                    <> " (same device)"
             in checkOne jobs pathLabel free combined warnings
          else case checkOne jobs ("temp root " <> T.pack tempRoot) tempFree tempNeeds warnings of
            Left err -> Left err
            Right (DiskGateOk w1) ->
              case checkOne
                jobs
                ("manager distfiles " <> T.pack distPath)
                distFree
                distNeeds
                w1 of
                Left err -> Left err
                Right ok -> Right ok

checkOne :: Int -> Text -> Integer -> [Integer] -> [Text] -> Either Text DiskGateOk
checkOne jobs label free needs warnings =
  let mx = maxNeed needs
      conc = concurrentSumNeed jobs needs
   in if mx <= 0 && conc <= 0
        then Right (DiskGateOk warnings)
        else
          if free < mx
            then
              Left $
                insufficientMsg
                  jobs
                  label
                  free
                  mx
                  "max unit need"
            else
              if free < conc
                then
                  Left $
                    insufficientMsg
                      jobs
                      label
                      free
                      conc
                      "concurrent sum"
                else Right (DiskGateOk warnings)

insufficientMsg :: Int -> Text -> Integer -> Integer -> Text -> Text
insufficientMsg jobs label free need reason =
  "insufficient free space for update under --jobs "
    <> T.pack (show jobs)
    <> ":\n  "
    <> label
    <> "  free: "
    <> formatBytesHuman free
    <> "  need: "
    <> formatBytesHuman need
    <> " ("
    <> reason
    <> ")\n  hint: free space, or TMPDIR=$HOME/local/tmp, or lower --jobs"

formatBytesHuman :: Integer -> Text
formatBytesHuman n
  | n < 0 = "-" <> formatBytesHuman (-n)
  | n >= giB =
      let (q, r) = n `divMod` giB
          tenths = (r * 10) `div` giB
       in T.pack (show q)
            <> if tenths == 0
              then "G"
              else "." <> T.pack (show tenths) <> "G"
  | n >= 1024 * 1024 =
      T.pack (show (n `div` (1024 * 1024))) <> "M"
  | n >= 1024 =
      T.pack (show (n `div` 1024)) <> "K"
  | otherwise = T.pack (show n) <> "B"

-- | Measure free space and evaluate the command-level gate.
runDiskSpaceGate ::
  DiskSpaceProbe ->
  Int ->
  FilePath ->
  FilePath ->
  [UnitDiskPlan] ->
  IO (Either Text DiskGateOk)
runDiskSpaceGate probe jobs tempRoot distPath units = do
  if null units
    then pure (Right (DiskGateOk []))
    else do
      eTempDev <- dspDeviceId probe tempRoot
      eDistDev <- dspDeviceId probe distPath
      case (,) <$> eTempDev <*> eDistDev of
        Left err -> pure (Left err)
        Right (tempDev, distDev) -> do
          eTempFree <- dspFreeBytes probe tempRoot
          let sameDevice = tempDev == distDev
          eDistFree <- if sameDevice then pure eTempFree else dspFreeBytes probe distPath
          pure $ do
            tempFree <- eTempFree
            distFree <- eDistFree
            evaluateDiskFeasibility
              jobs
              tempRoot
              tempFree
              tempDev
              distPath
              distFree
              distDev
              sameDevice
              units

------------------------------------------------------------------------
-- Mutation admission

-- | One package's reservation. Outstanding demand is kept per device in
-- three buckets, each cleared by its own step: the unit's start demand, the
-- DISTDIR copy, and the manifest fetch.
data DiskClaim = DiskClaim
  { dcStart :: Map Integer Integer,
    dcCopy :: Map Integer Integer,
    dcFetch :: Map Integer Integer,
    dcRetained :: Integer
  }

emptyClaim :: DiskClaim
emptyClaim = DiskClaim Map.empty Map.empty Map.empty 0

-- | Something that can be blocked, or that blocks another: a package, or the
-- shared materialize image.
data AdmissionNode
  = NodePackage PackageKey
  | NodeImage
  deriving (Eq, Ord, Show)

-- | The package behind a node, if it is one.
nodePackage :: AdmissionNode -> Maybe PackageKey
nodePackage = \case
  NodePackage key -> Just key
  NodeImage -> Nothing

renderNode :: AdmissionNode -> Text
renderNode = \case
  NodePackage key -> unPackageKey key
  NodeImage -> "the materialize image"

claimOutstanding :: DiskClaim -> Map Integer Integer
claimOutstanding claim = Map.unionsWith (+) [dcStart claim, dcCopy claim, dcFetch claim]

data AdmissionState = AdmissionState
  { dasGeneration :: Integer,
    dasPlans :: Map PackageKey UnitDiskPlan,
    dasClaims :: Map PackageKey DiskClaim,
    dasWaiting :: Set PackageKey,
    -- | What a package waits for at its own gate or atom wait. Written by the
    -- waiter, so it holds whether or not the package has a claim.
    dasWaits :: Map AdmissionNode (Set AdmissionNode),
    -- | Prerequisites the scheduler registers for nodes that have not started
    -- or are held back. Written only through 'diskBlockedOn'.
    dasBlocked :: Map AdmissionNode (Set AdmissionNode)
  }

data DiskAdmission = DiskAdmission
  { daProbe :: DiskSpaceProbe,
    daMetrics :: Metrics,
    daWorkspace :: FilePath,
    daPaths :: Map Integer FilePath,
    daTempDevice :: Integer,
    daDistDevice :: Integer,
    daLock :: MVar (),
    daState :: TVar AdmissionState
  }

newDiskAdmission ::
  DiskSpaceProbe ->
  Metrics ->
  FilePath ->
  FilePath ->
  FilePath ->
  [UnitDiskPlan] ->
  IO (Either Text DiskAdmission)
newDiskAdmission probe metrics tempRoot distPath workspace units = do
  temp <- dspDeviceId probe tempRoot
  dist <- dspDeviceId probe distPath
  case (,) <$> temp <*> dist of
    Left err -> pure (Left err)
    Right (tempDev, distDev) -> do
      lock <- newMVar ()
      state <- newTVarIO (AdmissionState 0 (Map.fromList [(udpKey p, p) | p <- units]) Map.empty Set.empty Map.empty Map.empty)
      let paths = Map.insert tempDev tempRoot (Map.singleton distDev distPath)
      pure (Right (DiskAdmission probe metrics workspace paths tempDev distDev lock state))

editAdmission :: DiskAdmission -> (AdmissionState -> AdmissionState) -> IO ()
editAdmission admission edit =
  withMVar (daLock admission) $ \() -> do
    previous <- readTVarIO (daState admission)
    publishAdmission admission previous (edit previous)

publishAdmission :: DiskAdmission -> AdmissionState -> AdmissionState -> IO ()
publishAdmission admission previous next =
  atomically (writeTVar (daState admission) next {dasGeneration = dasGeneration previous + 1})

extendDiskPlans :: DiskAdmission -> [UnitDiskPlan] -> IO ()
extendDiskPlans admission plans =
  editAdmission admission $ \st ->
    st {dasPlans = Map.union (Map.fromList [(udpKey p, p) | p <- plans]) (dasPlans st)}

measureRetained :: DiskAdmission -> PackageKey -> IO Integer
measureRetained admission key =
  fromRight 0 <$> directoryTreeBytes (daWorkspace admission </> T.unpack (unPackageKey key))

adjustClaim :: DiskAdmission -> PackageKey -> (DiskClaim -> DiskClaim) -> IO ()
adjustClaim admission key edit =
  editAdmission admission $ \st -> st {dasClaims = Map.adjust edit key (dasClaims st)}

-- | The unit has finished its temp-side work. Its start demand ends and the
-- staging it keeps on disk is measured again; a reserved copy or fetch stays.
diskStaged :: DiskAdmission -> PackageKey -> IO ()
diskStaged admission key = do
  retained <- measureRetained admission key
  adjustClaim admission key $ \claim -> claim {dcStart = Map.empty, dcRetained = retained}

-- | The DISTDIR copy has ended, whether it finished, failed or was cancelled.
-- Written bytes are reflected in the filesystem probe.
diskCopyDone :: DiskAdmission -> PackageKey -> IO ()
diskCopyDone admission key = adjustClaim admission key $ \claim -> claim {dcCopy = Map.empty}

-- | The manifest run has ended, whether it finished or failed. Fetched bytes
-- are reflected in the filesystem probe.
diskFetchDone :: DiskAdmission -> PackageKey -> IO ()
diskFetchDone admission key = adjustClaim admission key $ \claim -> claim {dcFetch = Map.empty}

-- | The current PV has finished materializing and writing manager distfiles.
-- Those bytes are now reflected in the filesystem probe, including any
-- output that will stay on disk until the gate settles. Clears every bucket.
diskUnitStaged :: DiskAdmission -> PackageKey -> IO ()
diskUnitStaged admission key = do
  retained <- measureRetained admission key
  adjustClaim admission key $ \claim ->
    claim {dcStart = Map.empty, dcCopy = Map.empty, dcFetch = Map.empty, dcRetained = retained}

-- | Record what a package waits for at its gate or atom wait; the empty set
-- ends the wait. The package needs no claim: a package that has finished its
-- file work and holds no reservation still contributes its edges.
diskGateWait :: DiskAdmission -> PackageKey -> Set PackageKey -> IO ()
diskGateWait admission key deps =
  editAdmission admission $ \st ->
    st {dasWaits = replaceEdges (NodePackage key) (Set.map NodePackage deps) (dasWaits st)}

-- | Replace the scheduler-registered blockers of each listed node in one edit;
-- an empty set clears the node. Every call wakes the waiters for space, since
-- a package that was blocked may now be able to run, or the reverse.
diskBlockedOn :: DiskAdmission -> [(AdmissionNode, Set AdmissionNode)] -> IO ()
diskBlockedOn admission edges =
  editAdmission admission $ \st ->
    st {dasBlocked = foldl' (\acc (node, blockers) -> replaceEdges node blockers acc) (dasBlocked st) edges}

replaceEdges :: AdmissionNode -> Set AdmissionNode -> Map AdmissionNode (Set AdmissionNode) -> Map AdmissionNode (Set AdmissionNode)
replaceEdges node targets
  | Set.null targets = Map.delete node
  | otherwise = Map.insert node targets

-- | Everything a node waits for, from both writers.
nodeEdges :: AdmissionState -> AdmissionNode -> Set AdmissionNode
nodeEdges st node =
  Set.union
    (Map.findWithDefault Set.empty node (dasWaits st))
    (Map.findWithDefault Set.empty node (dasBlocked st))

-- | The nodes that wait for the requester, nearest first. Each appears once.
dependentsOf :: AdmissionState -> AdmissionNode -> [AdmissionNode]
dependentsOf st root = go (Set.singleton root) [root]
  where
    owners = Map.unionWith Set.union (dasWaits st) (dasBlocked st)
    waitingOn nodes = Set.fromList [owner | (owner, targets) <- Map.toList owners, any (`Set.member` targets) nodes]
    go seen frontier =
      let next = Set.toList (waitingOn frontier `Set.difference` seen)
       in if null next then [] else next <> go (Set.union seen (Set.fromList next)) next

data DiskDecision
  = DiskGranted
  | DiskWait Integer Integer FilePath Integer Integer
  | DiskRefused Text

-- | Hold reservations for one PV's lifetime. A suspended slot never
-- releases a disk claim. Final cleanup (including retention on failure)
-- ends the claim, and subsequent admissions measure the resulting free space.
withDiskUnit ::
  DiskAdmission ->
  PackageKey ->
  (Text -> IO ()) ->
  (IO () -> IO ()) ->
  IO a ->
  IO (Either Text a)
withDiskUnit admission key status outsideSlot action = mask $ \restore ->
  let cleanup = editAdmission admission $ \st ->
        st
          { dasClaims = Map.delete key (dasClaims st),
            dasWaiting = Set.delete key (dasWaiting st),
            dasWaits = Map.delete (NodePackage key) (dasWaits st)
          }
   in (awaitDisk admission key status outsideSlot StartDiskUnit >>= traverse (const (restore action)))
        `finally` cleanup

-- | Reserve the copy to the manager DISTDIR from the staged artifacts.
-- The source bytes are already reflected in live free space, even when
-- source and destination share a device. The caller ends the reservation
-- with 'diskCopyDone' once the copy has finished, failed or been cancelled.
reserveDistCopy :: DiskAdmission -> PackageKey -> (Text -> IO ()) -> (IO () -> IO ()) -> [FilePath] -> IO (Either Text ())
reserveDistCopy = reserveStaged CopyToDevice

-- | Reserve, run and settle the copy of a unit's staged artifacts into the
-- manager DISTDIR as one bracket, so a copy that fails part way or is
-- cancelled still ends its reservation. Files it wrote stay visible through
-- live free space. The wait for space remains interruptible under the mask.
seedWithDiskAdmission ::
  DiskAdmission ->
  PackageKey ->
  (Text -> IO ()) ->
  (IO () -> IO ()) ->
  ([FilePath] -> IO (Either Text ())) ->
  [FilePath] ->
  IO (Either Text ())
seedWithDiskAdmission admission key status outsideSlot seed paths = mask $ \restore ->
  reserveDistCopy admission key status outsideSlot paths >>= \case
    Left err -> pure (Left err)
    Right () -> restore (seed paths) `finally` diskCopyDone admission key

-- | Run a unit's @ebuild … manifest@ and end its fetch reservation when the
-- run ends, however it ends. The fetched bytes are then in live free space.
settleManifestFetch :: DiskAdmission -> PackageKey -> IO a -> IO a
settleManifestFetch admission key run = run `finally` diskFetchDone admission key

-- | Reserve the manifest run's write of the given staged artifacts into the
-- manager DISTDIR. The bytes are written after the reservation, so it stays
-- until 'diskFetchDone', including while the package waits for a provider.
reserveDistFetch :: DiskAdmission -> PackageKey -> (Text -> IO ()) -> (IO () -> IO ()) -> [FilePath] -> IO (Either Text ())
reserveDistFetch = reserveStaged FetchToDevice

reserveStaged :: (Integer -> Integer -> DiskRequest) -> DiskAdmission -> PackageKey -> (Text -> IO ()) -> (IO () -> IO ()) -> [FilePath] -> IO (Either Text ())
reserveStaged request admission key status outsideSlot paths = do
  measured <- try @IOError (sum <$> traverse getFileSize paths)
  case measured of
    Left err -> pure (Left ("could not measure staged distfiles for " <> unPackageKey key <> ": " <> T.pack (show err)))
    Right bytes -> do
      diskStaged admission key
      awaitDisk admission key status outsideSlot (request (daDistDevice admission) bytes)

-- | Reserve only actual hard-link fallback copies on a managed device.
copyWithDiskAdmission ::
  DiskAdmission ->
  PackageKey ->
  (Text -> IO ()) ->
  (IO () -> IO ()) ->
  (FilePath -> FilePath -> IO (Either Text ())) ->
  FilePath ->
  FilePath ->
  IO (Either Text ())
copyWithDiskAdmission admission key status outsideSlot copy source target = do
  device <- dspDeviceId (daProbe admission) (takeDirectory target)
  case device of
    Left err -> pure (Left err)
    Right dev
      | Map.member dev (daPaths admission) -> do
          measured <- try @IOError (getFileSize source)
          case measured of
            Left err -> pure (Left ("could not measure staged distfile " <> T.pack source <> ": " <> T.pack (show err)))
            Right bytes ->
              awaitDisk admission key status outsideSlot (CopyToDevice dev bytes) >>= \case
                Left err -> pure (Left err)
                Right () -> copy source target `finally` diskUnitStaged admission key
      | otherwise -> copy source target

data DiskRequest = StartDiskUnit | CopyToDevice Integer Integer | FetchToDevice Integer Integer

awaitDisk :: DiskAdmission -> PackageKey -> (Text -> IO ()) -> (IO () -> IO ()) -> DiskRequest -> IO (Either Text ())
awaitDisk admission key status outsideSlot request =
  tryDiskAdmission admission key request >>= \case
    DiskGranted -> pure (Right ())
    DiskRefused err -> pure (Left err)
    DiskWait generation dev path free need -> do
      status ("waiting for free space on " <> T.pack path)
      outsideSlot
        $ withSpan
          (daMetrics admission)
          "slot.wait"
          [ "kind" .= ("disk" :: Text),
            "capacity" .= free,
            "device" .= dev,
            "path" .= path,
            "additional_bytes" .= need,
            "package" .= unPackageKey key
          ]
        $ atomically
        $ do
          st <- readTVar (daState admission)
          check (dasGeneration st /= generation)
      awaitDisk admission key status outsideSlot request

tryDiskAdmission :: DiskAdmission -> PackageKey -> DiskRequest -> IO DiskDecision
tryDiskAdmission admission key request =
  withMVar (daLock admission) $ \() -> do
    st <- readTVarIO (daState admission)
    let previous = Map.findWithDefault emptyClaim key (dasClaims st)
        positive = Map.filter (> 0) . Map.fromListWith (+)
        -- The bytes the request adds and the claim a grant leaves behind.
        granting = case request of
          StartDiskUnit ->
            ( \p ->
                let start = positive [(daTempDevice admission, udpTempNeed p)]
                    fetch = positive [(daDistDevice admission, udpDistFetch p)]
                 in (previous {dcStart = start, dcCopy = Map.empty, dcFetch = fetch}, Map.unionWith (+) start fetch)
            )
              <$> Map.lookup key (dasPlans st)
          CopyToDevice dev bytes ->
            let copy = positive [(dev, bytes)]
             in Just (previous {dcCopy = copy}, copy)
          FetchToDevice dev bytes ->
            let fetch = positive [(dev, bytes)]
             in Just (previous {dcFetch = Map.unionWith (+) (dcFetch previous) fetch}, fetch)
    case granting of
      Nothing -> pure DiskGranted
      Just (claim, need) -> do
        let outstanding = Map.unionsWith (+) (map claimOutstanding (Map.elems (Map.delete key (dasClaims st))))
            -- What this package already holds on the device, beside the request.
            own = Map.unionWith (-) (claimOutstanding claim) need
            held dev = Map.findWithDefault 0 dev outstanding + Map.findWithDefault 0 dev own
            probe dev (path, bytes) = do
              free <- dspFreeBytes (daProbe admission) path
              pure ((dev,path,,bytes,held dev) <$> free)
        sampled <- Map.traverseWithKey probe (Map.intersectionWith (,) (daPaths admission) need)
        case sequence sampled of
          Left err -> pure (DiskRefused err)
          Right devices -> case filter (\(_, _, free, bytes, reserved) -> free < bytes + reserved) (Map.elems devices) of
            [] -> do
              publishAdmission
                admission
                st
                st
                  { dasClaims = Map.insert key claim (dasClaims st),
                    dasWaiting = Set.delete key (dasWaiting st)
                  }
              pure DiskGranted
            (dev, path, free, bytes, reserved) : _ -> do
              let waiting = Set.insert key (dasWaiting st)
                  claims = dasClaims st
                  affected = dependentsOf st (NodePackage key)
                  runnable seen node
                    | Set.member node seen || maybe False (`Set.member` waiting) (nodePackage node) = False
                    | otherwise = all (runnable (Set.insert node seen)) (nodeEdges st node)
                  canRelease = any (runnable Set.empty . NodePackage) (Map.keys claims)
                  onTemp = dev == daTempDevice admission
                  retained = if onTemp then sum (map dcRetained (Map.elems claims)) else 0
                  holders = [(holder, kept) | onTemp, (holder, owned) <- Map.toList claims, let kept = dcRetained owned, kept > 0]
                  persist = waiting /= dasWaiting st
                  generation = dasGeneration st + if persist then 1 else 0
              when persist (publishAdmission admission st st {dasWaiting = waiting})
              if canRelease
                then pure (DiskWait generation dev path free bytes)
                else
                  pure $
                    DiskRefused $
                      "disk admission stalled for "
                        <> unPackageKey key
                        <> (if null affected then "" else " needed by " <> T.intercalate ", " (map renderNode affected))
                        <> " on "
                        <> T.pack path
                        <> " (device "
                        <> T.pack (show dev)
                        <> ")"
                        <> ", free "
                        <> T.pack (show free)
                        <> " bytes"
                        <> ", retained "
                        <> T.pack (show retained)
                        <> " bytes"
                        <> ( if null holders
                               then ""
                               else " (" <> T.intercalate ", " [unPackageKey holder <> " " <> T.pack (show kept) <> " bytes" | (holder, kept) <- holders] <> ")"
                           )
                        <> ", outstanding "
                        <> T.pack (show reserved)
                        <> " bytes"
                        <> ", additional demand "
                        <> T.pack (show bytes)
                        <> " bytes"

------------------------------------------------------------------------
-- Unit-level rechecks
------------------------------------------------------------------------

-- | At full-path admit: re-measure temp free space vs this unit's need.
checkTempNeedAtAdmit ::
  ReadFreeBytes ->
  FilePath ->
  Integer ->
  IO (Either Text ())
checkTempNeedAtAdmit freeBytes tempRoot need =
  if need <= 0
    then pure (Right ())
    else do
      ef <- freeBytes tempRoot
      pure $ case ef of
        Left err -> Left err
        Right free ->
          if free < need
            then
              Left $
                "insufficient free space at full-path admit for temp root "
                  <> T.pack tempRoot
                  <> ": free "
                  <> formatBytesHuman free
                  <> ", need "
                  <> formatBytesHuman need
                  <> " (hint: free space or TMPDIR on roomier storage)"
            else Right ()

-- | Conservative remaining-phase estimate after clone (download/pack peak).
postCloneRemainingEstimate :: MaterializeClass -> Integer
postCloneRemainingEstimate cls =
  -- Remaining work is roughly on the order of the ecosystem floor body
  -- (not including the command-level margin, which is reapplied here once).
  -- FullCargo also stages extracted registry crates + the compressed tarball
  -- (manager-owned pack), so budget ~2× the floor body after clone.
  case cls of
    FullCargo -> 2 * floorCargoTemp + safetyMarginBytes
    FullCargoGitVendor -> 2 * floorCargoTemp + giB + safetyMarginBytes
    FullUv -> floorUvTemp + safetyMarginBytes
    FullPdm -> floorPdmTemp + safetyMarginBytes
    FullGo -> floorFor cls + safetyMarginBytes
    FullNpmBun -> floorFor cls + safetyMarginBytes
    FullInstallTree -> floorFor cls + safetyMarginBytes
    FullSbcl -> floorFor cls + safetyMarginBytes
    ReusePath -> floorFor cls + safetyMarginBytes
    GitMvFetch -> floorFor cls + safetyMarginBytes

-- | Resolve the temp root and recheck its free space after clone for @cls@.
checkPostCloneForClass :: ReadFreeBytes -> MaterializeClass -> FilePath -> IO (Either Text ())
checkPostCloneForClass freeBytes cls workTree = do
  tempRoot <- resolveTempRoot
  checkPostCloneSpace
    freeBytes
    tempRoot
    workTree
    (postCloneRemainingEstimate cls)

-- | After clone: when tree size is known, fail if measured + remaining > free.
checkPostCloneSpace ::
  ReadFreeBytes ->
  FilePath ->
  FilePath ->
  -- | remaining phase estimate (bytes)
  Integer ->
  IO (Either Text ())
checkPostCloneSpace freeBytes tempRoot workTree remainingEstimate = do
  mMeasured <- directoryTreeBytes workTree
  case mMeasured of
    Left _ ->
      -- Measurement unavailable: skip cleanly (command gate + admit still apply).
      pure (Right ())
    Right measured -> do
      ef <- freeBytes tempRoot
      pure $ case ef of
        Left _ -> Right ()
        Right free ->
          let need = measured + remainingEstimate
           in if free < need
                then
                  Left $
                    "work tree after clone exceeds free temp space: measured "
                      <> formatBytesHuman measured
                      <> " + remaining "
                      <> formatBytesHuman remainingEstimate
                      <> " > free "
                      <> formatBytesHuman free
                      <> " under "
                      <> T.pack tempRoot
                else Right ()
