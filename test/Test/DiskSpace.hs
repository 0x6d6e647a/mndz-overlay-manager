{-# LANGUAGE OverloadedStrings #-}

module Test.DiskSpace (tests) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (cancel, wait, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar, tryPutMVar, tryReadMVar)
import Control.Exception (ErrorCall (..), throwIO, try)
import Control.Monad (void)
import Data.Foldable (for_)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Maybe (listToMaybe)
import Data.Ratio ((%))
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Metrics.Core (noopMetrics)
import Overlay.Version (EbuildVersion, parseEbuildVersion)
import System.Directory (createDirectoryIfMissing, doesFileExist, removeFile)
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Timeout (timeout)
import Test.Assert (assertEq, assertRight, assertTrue)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.Apply
  ( ClassifiedPvUnit (..),
    ClassifyPackageResult (..),
    DepsWork (..),
    PvDiskEstimate (..),
    buildUnitPlanFromPvEstimates,
    buildUnitPlansFromClassified,
    classifyPackageUnits,
    estimateFullTempNeed,
    estimateReuseTempNeed,
  )
import Update.Assets.Layout (AssetsPlan (..), localAssets)
import Update.Assets.Release
  ( ReleaseAsset (..),
    ReleaseFailure (..),
    ReleaseInfo (..),
    ReleaseOps (..),
  )
import Update.DiskSpace
  ( AdmissionNode (..),
    DiskAdmission,
    DiskGateOk (..),
    DiskSpaceProbe (..),
    FetchEstimate (..),
    FetchFile (..),
    ManifestDistEntry (..),
    MaterializeClass (..),
    UnitDiskPlan (..),
    combineSameDeviceNeeds,
    concurrentSumNeed,
    copyWithDiskAdmission,
    diskBlockedOn,
    diskCopyDone,
    diskFetchDone,
    diskGateWait,
    diskStaged,
    diskUnitStaged,
    estimateManifestFetch,
    estimateNeedBytes,
    evaluateDiskFeasibility,
    extendDiskPlans,
    factorCargo,
    factorGoFull,
    factorNpmBun,
    factorPdm,
    factorReuse,
    factorSbcl,
    factorUv,
    floorCargoTemp,
    floorGitMvDist,
    floorGoTemp,
    floorNpmBunTemp,
    floorPdmTemp,
    floorReuseTemp,
    floorSbclTemp,
    floorUvTemp,
    getFreeBytes,
    lookupManifestBaselineBySuffix,
    lookupManifestBaselineForClass,
    manifestFetchFiles,
    materializeClassForEcosystem,
    materializeClassFullFor,
    maxNeed,
    newDiskAdmission,
    parseManifestDistEntries,
    presentDistfileNeed,
    reserveDistCopy,
    reserveDistFetch,
    runDiskSpaceGate,
    safetyMarginBytes,
    seedWithDiskAdmission,
    settleManifestFetch,
    unitPlan,
    withDiskUnit,
  )
import Update.Runtime.Lanes
  ( PlannedEbuild (..),
    RuntimeLanePlan (..),
  )
import Update.Types
  ( CargoSource (..),
    EcosystemSpec (..),
    PackageKey (..),
    UpdateSource (..),
    mkPackageKey,
  )

tests :: TestTree
tests =
  testGroup
    "DiskSpace"
    [ testCase "margin and floors include 256 MiB" testMarginAndFloors,
      testCase "baseline times factors" testFactors,
      testCase "craft app estimate covers the git vendor copy" testCraftGitVendorEstimate,
      testCase "opencode estimate covers its unpacked packages" testInstallTreeEstimate,
      testCase "max and concurrent sum jobs 1 and 2" testMaxAndConcurrent,
      testCase "same-device combined needs" testSameDeviceCombine,
      testCase "same-device gates probe free bytes once" testSameDeviceProbe,
      testCase "concurrent reservations yield and reconcile staged bytes" testConcurrentAdmission,
      testCase "cross-device admission is atomic and retained storage still counts" testCrossDeviceAdmission,
      testCase "actual archive copies reserve space on their destination" testArchiveCopyAdmission,
      testCase "settle steps clear only their own bucket" testSettleBuckets,
      testCase "finished copy is not counted while its package waits for a provider" testCopyHandoff,
      testCase "split devices reconcile only the distfiles device" testCopyHandoffSplitDevice,
      testCase "request above live free space still waits or fails" testAboveLiveFree,
      testCase "fetch reservation survives dependency registration" testFetchReservationPersists,
      testCase "failed copy ends its reservation and keeps the written file visible" testSeedBracketFailure,
      testCase "cancelled copy ends its reservation and keeps the written file visible" testSeedBracketCancel,
      testCase "late gate dependency fails its disk waiter with device details" testLateDependencyAdmission,
      testCase "unrelated claim can still release space for a late dependency" testIndependentRelease,
      testCase "gate wait without a reservation still blocks its dependents" testGateWaitWithoutReservation,
      testCase "image waiter stalls when its pending gate key is the requester" testStallImageWaiter,
      testCase "withheld consumer stalls its provider" testStallWithheldConsumer,
      testCase "delayed commit blocked on the image stalls" testStallDelayedCommit,
      testCase "stall report names a direct dependent and its retained bytes" testStallDirectDependent,
      testCase "stall report lists each dependent once" testStallCycleOnce,
      testCase "clearing a blocker wakes a sleeping waiter" testClearWakesWaiter,
      testCase "registering a blocker wakes a sleeping waiter into a stall" testRegisterWakesWaiter,
      testCase "queued package without blockers still releases capacity" testEligibleQueuedPackage,
      testCase "independent package keeps a blocked chain from stalling" testIndependentPackageRelease,
      testCase "gate fails when free below max" testGateFailMax,
      testCase "gate fails when free below concurrent sum" testGateFailConcurrent,
      testCase "gate passes with ample free" testGatePass,
      testCase "Host Portage DISTDIR not measured" testPortageNotMeasured,
      testCase "Manifest DIST size parse" testManifestParse,
      testCase "present distfile zeros need" testPresentDistfileZero,
      testCase "production getFreeBytes smoke" testGetFreeBytesSmoke,
      testCase "multi-PV max single PV unit plan" testMultiPvMaxUnit,
      testCase "mixed reuse and full concurrent sum" testMixedReuseFullConcurrent,
      testCase "reuse vs full estimate helpers" testReuseFullHelpers,
      testCase "classified units omit empty" testClassifiedOmitEmpty,
      testCase "classify asset+size → reuse" testClassifyReuseWithSize,
      testCase "classify no asset → full" testClassifyFullMissing,
      testCase "classify by assets revision" testClassifyAssetsRev,
      testCase "classify probe error → hard-fail" testClassifyProbeError,
      testCase "gate needs-work only not full inventory" testGateNeedsWorkOnly,
      testCase "fetch estimate lists upstream files of a Cargo-like SRC_URI" testFetchFilesCargoLike,
      testCase "fetch estimate maps names, sizes and present files" testFetchEstimateMapped,
      testCase "fetch estimate falls back with a warning" testFetchEstimateFallbacks,
      testCase "classified unit carries the estimate with its warning" testClassifyFetchEstimate,
      testCase "several PVs take the largest fetch" testFetchLargestPv,
      testCase "gate counts the fetch with one margin, admission without" testFetchGateAndAdmission,
      testCase "failed manifest run ends the fetch reservation and its bytes stay visible" testManifestSettleFailure,
      testCase "manifest run that throws ends the fetch reservation" testManifestSettleThrows,
      testCase "GitMv planned fetch ends right after its manifest run" testManifestSettleGitMv,
      testCase "full-path fetch reservation persists through a provider wait" testFetchPersistsFullPath,
      testCase "reuse fetch reservation persists through a provider wait" testFetchPersistsReuse
    ]

giB :: Integer
giB = 1024 * 1024 * 1024

testMarginAndFloors :: IO ()
testMarginAndFloors = do
  assertEq "margin" (256 * 1024 * 1024) safetyMarginBytes
  assertEq "go floor+margin" (floorGoTemp + safetyMarginBytes) (estimateNeedBytes FullGo Nothing)
  assertEq "cargo floor+margin" (floorCargoTemp + safetyMarginBytes) (estimateNeedBytes FullCargo Nothing)
  assertEq "npm floor+margin" (floorNpmBunTemp + safetyMarginBytes) (estimateNeedBytes FullNpmBun Nothing)
  assertEq "sbcl floor+margin" (floorSbclTemp + safetyMarginBytes) (estimateNeedBytes FullSbcl Nothing)
  assertEq "uv floor" floorUvTemp giB
  assertEq "uv floor+margin" (floorUvTemp + safetyMarginBytes) (estimateNeedBytes FullUv Nothing)
  assertEq "pdm floor" (512 * 1024 * 1024) floorPdmTemp
  assertEq "pdm floor+margin" (floorPdmTemp + safetyMarginBytes) (estimateNeedBytes FullPdm Nothing)
  assertEq "reuse without size" (floorReuseTemp + safetyMarginBytes) (estimateNeedBytes ReusePath Nothing)
  assertEq "gitmv floor+margin" (floorGitMvDist + safetyMarginBytes) (estimateNeedBytes GitMvFetch Nothing)

-- | A Storytold craft app's full-path estimate exceeds a non-craft Cargo
-- unit's for the same baseline, by the transient vendor copy (design R1).
testCraftGitVendorEstimate :: IO ()
testCraftGitVendorEstimate = do
  let base = 50580748 -- designcraft 0.21.1 crates tarball
      cargo = Cargo Nothing Nothing CargoGitTag
      craftCls = materializeClassFullFor (PackageKey "app-office/designcraft") cargo
      plainCls = materializeClassFullFor (PackageKey "dev-util/hk") cargo
      codexCls = materializeClassFullFor (PackageKey "dev-util/codex") cargo
  assertEq "craft class" FullCargoGitVendor craftCls
  assertEq "non-craft class" FullCargo plainCls
  assertEq "codex class" FullCargo codexCls
  let craftNeed = estimateNeedBytes craftCls (Just base)
      plainNeed = estimateNeedBytes plainCls (Just base)
      -- Measured on that unit: staged registry crates.
      stagedCrates = 654475038
  assertTrue "craft estimate exceeds non-craft" (craftNeed > plainNeed)
  assertTrue "difference covers one staged-crates copy" (craftNeed - plainNeed >= stagedCrates)
  assertTrue
    "craft floor exceeds non-craft floor"
    (estimateNeedBytes craftCls Nothing > estimateNeedBytes plainCls Nothing)
  assertEq "go stays Go" FullGo (materializeClassFullFor (PackageKey "app-office/designcraft") (Go Nothing))

-- | Opencode's archive is the installed tree for two architectures, which
-- needs more space per archive byte than another Bun package does.
testInstallTreeEstimate :: IO ()
testInstallTreeEstimate = do
  assertAtLeast "Manifest baseline" 3200000000 =<< estimate "opencode" (Just 376274560)
  assertAtLeast "no baseline" 3200000000 =<< estimate "opencode" Nothing
  assertEq "another Bun package" (4 * 376274560 + safetyMarginBytes) =<< estimate "ralph-tui" (Just 376274560)
  where
    assertAtLeast label wanted got = assertTrue (label <> ": " <> show got) (got >= wanted)
    -- What the free-space gate asks for.
    estimate :: T.Text -> Maybe Integer -> IO Integer
    estimate pn baseline =
      withSystemTempDirectory "mndz-install-tree-estimate-" $ \tmp -> do
        let dir = tmp </> "dev-util" </> T.unpack pn
        createDirectoryIfMissing True dir
        for_ baseline $ \size ->
          TIO.writeFile (dir </> "Manifest") ("DIST " <> pn <> "-1.0.0-deps.tar.xz " <> T.pack (show size) <> " SHA512 ab\n")
        classified <-
          classifyPackageUnits
            (fakeReleaseOps (pure (Right Nothing)))
            "owner"
            "repo"
            tmp
            (tmp </> "dist")
            (PackageKey ("dev-util/" <> pn))
            pn
            (mkDepsWork Bun [parseEbuildVersion "2.0.0"])
        case classified of
          ClassifyOk _ units | [plan] <- buildUnitPlansFromClassified units -> pure (udpTempNeed plan)
          other -> fail ("unexpected: " <> show other)

testFactors :: IO ()
testFactors = do
  let base = 100 * 1024 * 1024 -- 100 MiB
  assertEq "go factor 5" (5 * base + safetyMarginBytes) (estimateNeedBytes FullGo (Just base))
  assertEq "cargo factor 12" (12 * base + safetyMarginBytes) (estimateNeedBytes FullCargo (Just base))
  assertEq "npm factor 4" (4 * base + safetyMarginBytes) (estimateNeedBytes FullNpmBun (Just base))
  assertEq "sbcl factor 10" (10 * base + safetyMarginBytes) (estimateNeedBytes FullSbcl (Just base))
  assertEq "uv factor 4" (4 * base + safetyMarginBytes) (estimateNeedBytes FullUv (Just base))
  assertEq "pdm factor 4" (4 * base + safetyMarginBytes) (estimateNeedBytes FullPdm (Just base))
  assertEq "uv class" FullUv (materializeClassForEcosystem (Uv Nothing))
  assertEq "pdm class" FullPdm (materializeClassForEcosystem (Pdm Nothing))
  -- 1.1 × base = 110 MiB
  assertEq "reuse 1.1" ((base * 11) `div` 10 + safetyMarginBytes) (estimateNeedBytes ReusePath (Just base))
  -- sanity: named factors match design table
  assertEq "factor go" 5 (numeratorLike factorGoFull)
  assertEq "factor cargo" 12 (numeratorLike factorCargo)
  assertEq "factor npm" 4 (numeratorLike factorNpmBun)
  assertEq "factor sbcl" 10 (numeratorLike factorSbcl)
  assertEq "factor uv" 4 (numeratorLike factorUv)
  assertEq "factor pdm" 4 (numeratorLike factorPdm)
  assertTrue "reuse ~1.1" (factorReuse > 1 && factorReuse < (12 % 10) + (1 % 100))
  where
    numeratorLike r = round (fromRational r :: Double) :: Integer

testMaxAndConcurrent :: IO ()
testMaxAndConcurrent = do
  let needs = [1 * giB, 2 * giB, 3 * giB]
  assertEq "max" (3 * giB) (maxNeed needs)
  assertEq "jobs 1" (3 * giB) (concurrentSumNeed 1 needs)
  assertEq "jobs 2" (5 * giB) (concurrentSumNeed 2 needs)
  assertEq "jobs 3" (6 * giB) (concurrentSumNeed 3 needs)
  assertEq "empty max" 0 (maxNeed [])
  assertEq "empty conc" 0 (concurrentSumNeed 2 [])

testSameDeviceCombine :: IO ()
testSameDeviceCombine = do
  assertEq "zip sum" [3, 5, 4] (combineSameDeviceNeeds [1, 2, 4] [2, 3])
  assertEq "left only" [1, 2] (combineSameDeviceNeeds [1, 2] [])
  assertEq "right only" [9] (combineSameDeviceNeeds [] [9])

sampleUnits :: [UnitDiskPlan]
sampleUnits =
  [ unitPlan (PackageKey "a/a") FullGo (3 * giB) 0,
    unitPlan (PackageKey "b/b") FullGo (2 * giB) 0,
    unitPlan (PackageKey "c/c") FullGo (1 * giB) 0
  ]

testGateFailMax :: IO ()
testGateFailMax = do
  let err =
        evaluateDiskFeasibility
          1
          "/tmp"
          (1 * giB) -- free below largest unit
          1
          "/cache/dist"
          (100 * giB)
          2
          False
          sampleUnits
  case err of
    Left msg -> assertTrue "mentions temp" ("temp root" `T.isInfixOf` msg || "/tmp" `T.isInfixOf` msg)
    Right _ -> fail "expected gate failure for free < max"

testGateFailConcurrent :: IO ()
testGateFailConcurrent = do
  -- free fits max (3G) but not concurrent sum under jobs 2 (5G)
  let err =
        evaluateDiskFeasibility
          2
          "/tmp"
          (4 * giB)
          1
          "/cache/dist"
          (100 * giB)
          2
          False
          sampleUnits
  case err of
    Left msg -> do
      assertTrue "concurrent" ("concurrent" `T.isInfixOf` msg)
      assertTrue "jobs hint" ("--jobs" `T.isInfixOf` msg)
    Right _ -> fail "expected concurrent sum failure"

testGatePass :: IO ()
testGatePass = do
  let probe =
        DiskSpaceProbe
          { dspFreeBytes = \_ -> pure (Right (20 * giB)),
            dspDeviceId = \p -> pure (Right (if p == "/tmp" then 1 else 2))
          }
  ok <-
    runDiskSpaceGate
      probe
      2
      "/tmp"
      "/cache/dist"
      sampleUnits
  DiskGateOk warns <- assertRight "gate pass" ok
  assertEq "no warnings" [] warns

testSameDeviceProbe :: IO ()
testSameDeviceProbe = do
  probed <- newIORef []
  let probe =
        DiskSpaceProbe
          { dspDeviceId = const (pure (Right 1)),
            dspFreeBytes = \path -> do
              modifyIORef' probed (path :)
              pure (Right (20 * giB))
          }
  _ <- assertRight "combined budget is sufficient" =<< runDiskSpaceGate probe 2 "/tmp" "/cache/dist" sampleUnits
  assertEq "one measurement for the shared device" ["/tmp"] =<< readIORef probed

-- | The host Portage DISTDIR is outside the manager's disk gate.
testPortageNotMeasured :: IO ()
testPortageNotMeasured = do
  probed <- newIORef []
  let probe =
        DiskSpaceProbe
          { dspFreeBytes = \p -> do
              modifyIORef' probed (p :)
              pure (Right (if p == "/var/cache/distfiles" then 100 * 1024 * 1024 else 20 * giB)),
            dspDeviceId = \p -> pure (Right (if p == "/tmp" then 1 else 2))
          }
  ok <- runDiskSpaceGate probe 1 "/tmp" "/cache/dist" sampleUnits
  DiskGateOk warns <- assertRight "gate passes" ok
  assertEq "no warnings" [] warns
  paths <- readIORef probed
  assertTrue "host Portage DISTDIR not probed" ("/var/cache/distfiles" `notElem` paths)

testConcurrentAdmission :: IO ()
testConcurrentAdmission = do
  free <- newIORef (100 :: Integer)
  let probe = DiskSpaceProbe {dspFreeBytes = \_ -> Right <$> readIORef free, dspDeviceId = const (pure (Right 1))}
      a = mkPackageKey "dev-util" "a"
      b = mkPackageKey "dev-util" "b"
      plans = [unitPlan a ReusePath 35 25, unitPlan b ReusePath 41 0]
  admission <- assertRight "same-device admission" =<< newDiskAdmission probe noopMetrics "/tmp" "/cache" "/absent" plans
  blocked <- newEmptyMVar
  done <- newEmptyMVar
  result <- timeout 5000000 $
    withDiskUnit admission a (const (pure ())) id $
      withAsync (withDiskUnit admission b (\_ -> void (tryPutMVar blocked ())) id (putMVar done ())) $ \second -> do
        -- Simulate additional external pressure while A still needs its reservation.
        writeIORef free 99
        takeMVar blocked
        assertEq "B did not enter while A reserved both roots" Nothing =<< tryReadMVar done
        writeIORef free 41
        diskUnitStaged admission a
        wait second
  assertEq "physical free space subtracts staged data once" (Just (Right (Right ()))) result

testCrossDeviceAdmission :: IO ()
testCrossDeviceAdmission = do
  distFree <- newIORef (5 :: Integer)
  let probe =
        DiskSpaceProbe
          { dspFreeBytes = \path -> if path == "/tmp" then pure (Right 70) else Right <$> readIORef distFree,
            dspDeviceId = \path -> pure (Right (if path == "/tmp" then 1 else 2))
          }
      a = mkPackageKey "dev-util" "a"
      b = mkPackageKey "dev-util" "b"
      plans = [unitPlan a ReusePath 60 10, unitPlan b ReusePath 60 0]
  admission <- assertRight "two device admission" =<< newDiskAdmission probe noopMetrics "/tmp" "/cache" "/absent" plans
  failed <- withDiskUnit admission a (const (pure ())) id (pure ())
  assertTrue "reports dist device" (either (T.isInfixOf "/cache (device 2)") (const False) failed)
  assertEq "denied dist reservation leaves temp available" (Right ()) =<< withDiskUnit admission b (const (pure ())) id (pure ())
  writeIORef distFree 12
  _ <- withDiskUnit admission a (const (pure ())) id (writeIORef distFree 2)
  retained <- withDiskUnit admission a (const (pure ())) id (pure ())
  assertTrue "failed or persistent files remain in free-space readings" (either (T.isInfixOf "free 2 bytes") (const False) retained)

testArchiveCopyAdmission :: IO ()
testArchiveCopyAdmission = withSystemTempDirectory "om-copy-admission" $ \tmp -> do
  let archive = tmp </> "asset"
      distPath = tmp </> "dist"
      key = mkPackageKey "dev-util" "a"
  writeFile archive (replicate 10 'x')
  createDirectoryIfMissing True distPath
  dist <- newIORef (9 :: Integer)
  let probe =
        DiskSpaceProbe
          { dspFreeBytes = \p -> if p == tmp then pure (Right 100) else Right <$> readIORef dist,
            dspDeviceId = \p -> pure (Right (if p == tmp then 1 else 2))
          }
      plans = [unitPlan key ReusePath 60 0]
  admission <- assertRight "admission" =<< newDiskAdmission probe noopMetrics tmp distPath tmp plans
  let status = const (pure ())
      copy _ dst = writeFile dst (replicate 10 'x') >> writeIORef dist 1 >> pure (Right ())
      sourceCopy = copyWithDiskAdmission admission key status id copy archive (distPath </> "asset")
  result <-
    assertRight "initial temp reservation"
      =<< withDiskUnit
        admission
        key
        status
        id
        ( do
            blocked <- sourceCopy
            assertTrue
              "fallback reports measured cross-device copy demand"
              (either (\err -> "device 2" `T.isInfixOf` err && "additional demand 10 bytes" `T.isInfixOf` err) (const False) blocked)
            writeIORef dist 11
            sourceCopy
        )
  assertEq "fallback fits after space is available" (Right ()) result
  later <- withDiskUnit admission key status id (reserveDistCopy admission key status id [archive])
  case later of
    Right (Left err) -> assertTrue "next PV sees the previous persistent copy" ("free 1 bytes" `T.isInfixOf` err)
    _ -> fail ("expected the next PV to require additional distfiles space, got " <> show later)

-- | Whether a unit with no other work is admitted now (it waits otherwise).
admitsNow :: DiskAdmission -> PackageKey -> IO Bool
admitsNow admission key =
  (== Just (Right ())) <$> timeout 200000 (withDiskUnit admission key (const (pure ())) id (pure ()))

writeBytes :: FilePath -> Int -> IO ()
writeBytes path n = createDirectoryIfMissing True (takeDirectory path) >> writeFile path (replicate n 'x')

testSettleBuckets :: IO ()
testSettleBuckets = withSystemTempDirectory "om-buckets" $ \tmp -> do
  let a = mkPackageKey "dev-util" "a"
      onTemp = mkPackageKey "dev-util" "on-temp"
      onDist = mkPackageKey "dev-util" "on-dist"
      probe =
        DiskSpaceProbe
          { dspFreeBytes = \_ -> pure (Right 100),
            dspDeviceId = \p -> pure (Right (if p == tmp </> "dist" then 2 else 1))
          }
      plans = [unitPlan a ReusePath 40 30, unitPlan onTemp ReusePath 70 0, unitPlan onDist ReusePath 0 80]
      distCopy = tmp </> "stage" </> "copy"
  writeBytes distCopy 20
  admission <- assertRight "admission" =<< newDiskAdmission probe noopMetrics tmp (tmp </> "dist") (tmp </> "work") plans
  let waits what key = admitsNow admission key >>= assertTrue what . not
      admits what key = admitsNow admission key >>= assertTrue what
  result <- withDiskUnit admission a (const (pure ())) id $ do
    waits "start demand holds the temp device" onTemp
    waits "planned fetch holds the distfiles device" onDist
    diskStaged admission a
    admits "staged step clears the start bucket" onTemp
    waits "staged step keeps the fetch bucket" onDist
    assertEq "copy reserved beside the fetch" (Right ()) =<< reserveDistCopy admission a (const (pure ())) id [distCopy]
    waits "copy and fetch both hold the distfiles device" onDist
    diskCopyDone admission a
    waits "copy step keeps the fetch bucket" onDist
    diskFetchDone admission a
    admits "fetch step clears the last bucket" onDist
  assertEq "unit ran" (Right ()) result

-- | A copied 60 bytes (free 140 → 80) and now waits for B, which needs 50.
testCopyHandoff :: IO ()
testCopyHandoff = withSystemTempDirectory "om-handoff" $ \tmp -> do
  free <- newIORef (140 :: Integer)
  let a = mkPackageKey "dev-util" "a"
      b = mkPackageKey "dev-util" "b"
      probe = DiskSpaceProbe {dspFreeBytes = \_ -> Right <$> readIORef free, dspDeviceId = const (pure (Right 1))}
      plans = [unitPlan a ReusePath 0 0, unitPlan b ReusePath 50 0]
      staged = tmp </> "staged"
  writeBytes staged 60
  admission <- assertRight "admission" =<< newDiskAdmission probe noopMetrics tmp tmp (tmp </> "work") plans
  result <- withDiskUnit admission a (const (pure ())) id $ do
    assertEq "copy reserved" (Right ()) =<< reserveDistCopy admission a (const (pure ())) id [staged]
    writeIORef free 80
    diskGateWait admission a (Set.singleton b)
    before <- withDiskUnit admission b (const (pure ())) id (pure ())
    case before of
      Left err ->
        mapM_
          (\piece -> assertTrue (T.unpack piece) (piece `T.isInfixOf` err))
          ["dev-util/b needed by dev-util/a", "free 80 bytes", "outstanding 60 bytes", "additional demand 50 bytes"]
      Right () -> fail "B was admitted while the finished copy still counted"
    diskCopyDone admission a
    withDiskUnit admission b (const (pure ())) id (pure ())
  assertEq "B admitted once the copy settled" (Right (Right ())) result

testCopyHandoffSplitDevice :: IO ()
testCopyHandoffSplitDevice = withSystemTempDirectory "om-handoff-split" $ \tmp -> do
  distFree <- newIORef (140 :: Integer)
  let a = mkPackageKey "dev-util" "a"
      b = mkPackageKey "dev-util" "b"
      c = mkPackageKey "dev-util" "c"
      distPath = tmp </> "dist"
      probe =
        DiskSpaceProbe
          { dspFreeBytes = \p -> if p == distPath then Right <$> readIORef distFree else pure (Right 100),
            dspDeviceId = \p -> pure (Right (if p == distPath then 2 else 1))
          }
      plans = [unitPlan a ReusePath 0 0, unitPlan b ReusePath 0 50, unitPlan c ReusePath 120 0]
      staged = tmp </> "staged"
  writeBytes staged 60
  writeBytes (tmp </> "work" </> "dev-util" </> "a" </> "kept") 25
  admission <- assertRight "admission" =<< newDiskAdmission probe noopMetrics tmp distPath (tmp </> "work") plans
  result <- withDiskUnit admission a (const (pure ())) id $ do
    assertEq "copy reserved" (Right ()) =<< reserveDistCopy admission a (const (pure ())) id [staged]
    writeIORef distFree 80
    diskGateWait admission a (Set.singleton b)
    before <- withDiskUnit admission b (const (pure ())) id (pure ())
    assertTrue "B refused on the distfiles device while the copy counts" (either (T.isInfixOf "device 2") (const False) before)
    diskCopyDone admission a
    admitted <- withDiskUnit admission b (const (pure ())) id (pure ())
    diskGateWait admission a (Set.singleton c)
    tempFull <- withDiskUnit admission c (const (pure ())) id (pure ())
    pure (admitted, tempFull)
  case result of
    Right (admitted, Left err) -> do
      assertEq "B admitted after the copy settled" (Right ()) admitted
      mapM_
        (\piece -> assertTrue (T.unpack piece) (piece `T.isInfixOf` err))
        ["device 1", "free 100 bytes", "retained 25 bytes", "outstanding 0 bytes"]
    _ -> fail ("expected the temp device to keep its retained staging, got " <> show result)

testAboveLiveFree :: IO ()
testAboveLiveFree = withSystemTempDirectory "om-above-free" $ \tmp -> do
  free <- newIORef (40 :: Integer)
  let a = mkPackageKey "dev-util" "a"
      b = mkPackageKey "dev-util" "b"
      probe = DiskSpaceProbe {dspFreeBytes = \_ -> Right <$> readIORef free, dspDeviceId = const (pure (Right 1))}
      plans = [unitPlan a ReusePath 0 0, unitPlan b ReusePath 50 0]
      staged = tmp </> "staged"
  writeBytes staged 10
  admission <- assertRight "admission" =<< newDiskAdmission probe noopMetrics tmp tmp (tmp </> "work") plans
  result <- withDiskUnit admission a (const (pure ())) id $ do
    assertEq "copy reserved" (Right ()) =<< reserveDistCopy admission a (const (pure ())) id [staged]
    diskCopyDone admission a
    -- A runs on, so B waits for space instead of failing.
    waiting <- timeout 200000 (withDiskUnit admission b (const (pure ())) id (pure ()))
    assertEq "B waits while A can still release space" Nothing waiting
    -- Nothing can release space for A's provider.
    diskGateWait admission a (Set.singleton b)
    withDiskUnit admission b (const (pure ())) id (pure ())
  case result of
    Right (Left err) ->
      mapM_
        (\piece -> assertTrue (T.unpack piece) (piece `T.isInfixOf` err))
        ["dev-util/b needed by dev-util/a", "free 40 bytes", "outstanding 0 bytes", "additional demand 50 bytes"]
    _ -> fail ("expected a disk stall once nothing could release space, got " <> show result)

-- | A reuse unit reserved 60 bytes the manifest run has yet to write. Waiting
-- for a provider writes nothing, so the reservation must keep counting.
testFetchReservationPersists :: IO ()
testFetchReservationPersists = withSystemTempDirectory "om-fetch-persists" $ \tmp -> do
  let a = mkPackageKey "dev-util" "a"
      b = mkPackageKey "dev-util" "b"
      probe = DiskSpaceProbe {dspFreeBytes = \_ -> pure (Right 100), dspDeviceId = const (pure (Right 1))}
      plans = [unitPlan a ReusePath 0 0, unitPlan b ReusePath 50 0]
      staged = tmp </> "staged"
  writeBytes staged 60
  admission <- assertRight "admission" =<< newDiskAdmission probe noopMetrics tmp tmp (tmp </> "work") plans
  result <- withDiskUnit admission a (const (pure ())) id $ do
    assertEq "fetch reserved" (Right ()) =<< reserveDistFetch admission a (const (pure ())) id [staged]
    waiting <- timeout 200000 (withDiskUnit admission b (const (pure ())) id (pure ()))
    assertEq "B waits while the fetch is reserved" Nothing waiting
    diskGateWait admission a (Set.singleton b)
    withDiskUnit admission b (const (pure ())) id (pure ())
  case result of
    Right (Left err) ->
      mapM_
        (\piece -> assertTrue (T.unpack piece) (piece `T.isInfixOf` err))
        ["dev-util/b needed by dev-util/a", "free 100 bytes", "outstanding 60 bytes"]
    _ -> fail ("expected registering the dependency to keep the reservation, got " <> show result)

-- | Two staged files of 30 bytes copy into a 140-byte DISTDIR; the first one
-- lands (free 110) and the copy then ends early. B needs 100, C needs 120.
seedBracketFixture ::
  (DiskAdmission -> PackageKey -> PackageKey -> PackageKey -> IORef Integer -> [FilePath] -> IO a) ->
  IO a
seedBracketFixture k = withSystemTempDirectory "om-seed-bracket" $ \tmp -> do
  free <- newIORef (140 :: Integer)
  let a = mkPackageKey "dev-util" "a"
      b = mkPackageKey "dev-util" "b"
      c = mkPackageKey "dev-util" "c"
      probe = DiskSpaceProbe {dspFreeBytes = \_ -> Right <$> readIORef free, dspDeviceId = const (pure (Right 1))}
      plans = [unitPlan a ReusePath 0 0, unitPlan b ReusePath 100 0, unitPlan c ReusePath 120 0]
      staged = [tmp </> "staged" </> "one", tmp </> "staged" </> "two"]
  mapM_ (`writeBytes` 30) staged
  admission <- assertRight "admission" =<< newDiskAdmission probe noopMetrics tmp tmp (tmp </> "work") plans
  k admission a b c free staged

landedPath :: [FilePath] -> FilePath
landedPath staged = maybe "landed" ((</> "landed") . takeDirectory) (listToMaybe staged)

firstFileLands :: IORef Integer -> FilePath -> IO ()
firstFileLands free dist = writeBytes dist 30 >> modifyIORef' free (subtract 30)

testSeedBracketFailure :: IO ()
testSeedBracketFailure = seedBracketFixture $ \admission a b c free staged -> do
  let dist = landedPath staged
      seed _ = firstFileLands free dist >> pure (Left "no space left on device")
      quiet = const (pure ())
  result <- withDiskUnit admission a quiet id $ do
    seeded <- seedWithDiskAdmission admission a quiet id seed staged
    landed <- doesFileExist dist
    admitted <- timeout 200000 (withDiskUnit admission b quiet id (pure ()))
    above <- timeout 200000 (withDiskUnit admission c quiet id (pure ()))
    pure (seeded, landed, admitted, above)
  assertEq
    "the failed copy no longer counts, the written file still does"
    (Right (Left "no space left on device", True, Just (Right ()), Nothing))
    result
  assertEq "free space reflects the first file" 110 =<< readIORef free

testSeedBracketCancel :: IO ()
testSeedBracketCancel = seedBracketFixture $ \admission a b c free staged -> do
  started <- newEmptyMVar
  let dist = landedPath staged
      seed _ = firstFileLands free dist >> putMVar started () >> threadDelay maxBound >> pure (Right ())
      quiet = const (pure ())
  result <- withDiskUnit admission a quiet id $ do
    withAsync (seedWithDiskAdmission admission a quiet id seed staged) $ \copying -> do
      takeMVar started
      cancel copying
    landed <- doesFileExist dist
    admitted <- timeout 200000 (withDiskUnit admission b quiet id (pure ()))
    above <- timeout 200000 (withDiskUnit admission c quiet id (pure ()))
    pure (landed, admitted, above)
  assertEq
    "the cancelled copy no longer counts, the written file still does"
    (Right (True, Just (Right ()), Nothing))
    result
  assertEq "free space reflects the first file" 110 =<< readIORef free
  assertEq "nothing outlives the unit" (Just (Right ())) =<< timeout 200000 (withDiskUnit admission b (const (pure ())) id (pure ()))

-- | An md5-cache @SRC_URI@ modeled on a Cargo package: a source tarball,
-- git-crate tarballs under @->@ names, the assets crates tarball, and a
-- USE-conditional group.
cargoLikeSrcUri :: T.Text
cargoLikeSrcUri =
  T.unwords
    [ "https://h.example/wordcraft-0.18.1.tar.gz",
      "https://g.example/a.tar.gz -> craft-libs-a.tar.gz",
      "https://g.example/b.tar.gz -> craft-libs-b.tar.gz",
      "https://g.example/c.tar.gz -> egui-c.tar.gz",
      "https://github.com/owner/repo/releases/download/wordcraft-0.18.1/wordcraft-0.18.1-vendor.tar.xz",
      "foo? ( https://x.example/extra-0.18.1.dat )"
    ]

cargoLikeManifest :: T.Text
cargoLikeManifest =
  T.unlines
    [ "DIST wordcraft-0.18.1.tar.gz 1000 BLAKE2B x",
      "DIST craft-libs-a.tar.gz 800 BLAKE2B x",
      "DIST craft-libs-b.tar.gz 600 BLAKE2B x",
      "DIST egui-c.tar.gz 400 BLAKE2B x",
      "DIST extra-0.18.1.dat 100 BLAKE2B x",
      "DIST wordcraft-0.18.1-vendor.tar.xz 5000 BLAKE2B x"
    ]

assetsPrefixFixture :: T.Text
assetsPrefixFixture = "https://github.com/owner/repo/releases/download/"

testFetchFilesCargoLike :: IO ()
testFetchFilesCargoLike =
  assertEq
    "upstream files only, names mapped to the target PV"
    [ FetchFile "wordcraft-0.18.1.tar.gz" "wordcraft-0.19.0.tar.gz",
      FetchFile "craft-libs-a.tar.gz" "craft-libs-a.tar.gz",
      FetchFile "craft-libs-b.tar.gz" "craft-libs-b.tar.gz",
      FetchFile "egui-c.tar.gz" "egui-c.tar.gz",
      FetchFile "extra-0.18.1.dat" "extra-0.19.0.dat"
    ]
    (manifestFetchFiles assetsPrefixFixture "0.18.1" "0.19.0" cargoLikeSrcUri)

testFetchEstimateMapped :: IO ()
testFetchEstimateMapped = do
  let entries = parseManifestDistEntries cargoLikeManifest
      files = manifestFetchFiles assetsPrefixFixture "0.18.1" "0.19.0" cargoLikeSrcUri
      estimate present = estimateManifestFetch entries (Just [(f, ffNew f `elem` present) | f <- files])
  -- 1000 + 800 + 600 + 400 + 100, scaled by the 1.1 distfile factor.
  assertEq "all files, USE group included, asset excluded" (FetchEstimate 3190 Nothing) (estimate [])
  -- The mapped name is the one checked for presence; zero bytes for it.
  assertEq "present mapped name counts zero" (FetchEstimate 2090 Nothing) (estimate ["wordcraft-0.19.0.tar.gz"])
  assertEq "everything present" (FetchEstimate 0 Nothing) (estimate (map ffNew files))

testFetchEstimateFallbacks :: IO ()
testFetchEstimateFallbacks = do
  let entries = parseManifestDistEntries cargoLikeManifest
      files = [FetchFile "wordcraft-0.18.1.tar.gz" "w", FetchFile "unlisted.tar.gz" "u"]
      listed = Just [(f, False) | f <- files]
  -- No md5-cache entry: the largest non-asset DIST size (1000, not the 5000 asset), scaled.
  assertEq "no md5-cache" (FetchEstimate 1100 (Just "md5-cache entry unavailable")) (estimateManifestFetch entries Nothing)
  -- A listed name without a DIST line uses the same figure for that file.
  assertEq
    "name without DIST line"
    (FetchEstimate (1100 + 1100) (Just "no Manifest size for unlisted.tar.gz"))
    (estimateManifestFetch entries listed)
  -- No Manifest at all: the distfile fetch floor, once.
  assertEq "no Manifest" (FetchEstimate floorGitMvDist (Just "md5-cache entry unavailable")) (estimateManifestFetch [] Nothing)
  assertEq
    "listed names, no Manifest"
    (FetchEstimate floorGitMvDist (Just "no Manifest size for wordcraft-0.18.1.tar.gz, unlisted.tar.gz"))
    (estimateManifestFetch [] listed)

-- | The real reads: md5-cache of the newest local PV, Manifest, and DISTDIR.
testClassifyFetchEstimate :: IO ()
testClassifyFetchEstimate =
  withSystemTempDirectory "mndz-fetch-estimate-" $ \tmp -> do
    let key = PackageKey "dev-util/wordcraft"
        pkgDir = tmp </> "dev-util" </> "wordcraft"
        cacheDir = tmp </> "metadata" </> "md5-cache" </> "dev-util"
        distDir = tmp </> "dist"
        old = parseEbuildVersion "0.18.1"
        new = parseEbuildVersion "0.19.0"
        classify local = do
          result <-
            classifyPackageUnits
              (fakeReleaseOps (pure (Right Nothing)))
              "owner"
              "repo"
              tmp
              distDir
              key
              "wordcraft"
              ((mkDepsWork (Go Nothing) [new]) {pdLocalPVs = local})
          case result of
            ClassifyOk _ [u] -> pure u
            other -> fail ("unexpected: " <> show other)
    createDirectoryIfMissing True pkgDir
    createDirectoryIfMissing True cacheDir
    createDirectoryIfMissing True distDir
    TIO.writeFile (pkgDir </> "Manifest") cargoLikeManifest
    TIO.writeFile (cacheDir </> "wordcraft-0.18.1") ("EAPI=8\nSRC_URI=" <> cargoLikeSrcUri <> "\n")
    TIO.writeFile (distDir </> "wordcraft-0.19.0.tar.gz") "present"
    withCache <- classify [old]
    assertEq "estimate from the cache, present name zero" 2090 (cpuDistFetch withCache)
    assertEq "no warning" [] (cpuFetchWarnings withCache)
    -- Without a local PV there is no cache to read.
    fallback <- classify []
    assertEq "fallback uses the largest non-asset DIST" 1100 (cpuDistFetch fallback)
    assertTrue
      "warning names the package"
      (any (\w -> "dev-util/wordcraft" `T.isInfixOf` w && "md5-cache entry unavailable" `T.isInfixOf` w) (cpuFetchWarnings fallback))
    -- A new package without a Manifest: the floor.
    removeFile (pkgDir </> "Manifest")
    bare <- classify []
    assertEq "no Manifest uses the floor" floorGitMvDist (cpuDistFetch bare)
    let plans = buildUnitPlansFromClassified [bare]
    case plans of
      [p] -> do
        assertEq "gate need is the fetch plus one margin" (floorGitMvDist + safetyMarginBytes) (udpDistNeed p)
        assertEq "admission reserves the fetch alone" floorGitMvDist (udpDistFetch p)
        assertEq "plan carries the warning" (cpuFetchWarnings bare) (udpWarnings p)
      other -> fail ("expected one plan, got " <> show other)

testFetchLargestPv :: IO ()
testFetchLargestPv = do
  let unit n =
        ClassifiedPvUnit
          { cpuKey = PackageKey "dev-util/crush",
            cpuPN = "crush",
            cpuPV = parseEbuildVersion (T.pack (show n) <> ".0.0"),
            cpuEco = Go Nothing,
            cpuClass = FullGo,
            cpuTempBaseline = Nothing,
            cpuDistFetch = n * 100,
            cpuFetchWarnings = []
          }
  case buildUnitPlansFromClassified [unit 1, unit 3, unit 2] of
    [p] -> do
      assertEq "largest fetch, not the sum" 300 (udpDistFetch p)
      assertEq "one margin" (300 + safetyMarginBytes) (udpDistNeed p)
    other -> fail ("expected one plan, got " <> show other)

testFetchGateAndAdmission :: IO ()
testFetchGateAndAdmission = do
  let key = mkPackageKey "dev-util" "wordcraft"
      fetch = 30 * 1024 * 1024
      plan = UnitDiskPlan key FullGo 0 (fetch + safetyMarginBytes) fetch ["fallback"]
  -- The gate refuses a distfiles device that fits the fetch but not the margin, and says where.
  case evaluateDiskFeasibility 1 "/tmp" (100 * giB) 1 "/cache/dist" (fetch + 1024) 2 False [plan] of
    Left err -> assertTrue "names the manager distfiles path" ("manager distfiles /cache/dist" `T.isInfixOf` err)
    Right _ -> fail "gate should refuse without room for the margin"
  case evaluateDiskFeasibility 1 "/tmp" (100 * giB) 1 "/cache/dist" (fetch + safetyMarginBytes) 2 False [plan] of
    Left err -> fail ("gate should pass: " <> T.unpack err)
    Right (DiskGateOk warns) -> assertEq "warnings reach the gate result" ["fallback"] warns
  -- Admission reserves the fetch without the margin.
  let probe =
        DiskSpaceProbe
          { dspFreeBytes = \p -> pure (Right (if p == "/tmp" then 100 * giB else fetch + 1024)),
            dspDeviceId = \p -> pure (Right (if p == "/tmp" then 1 else 2))
          }
  admission <- assertRight "admission" =<< newDiskAdmission probe noopMetrics "/tmp" "/cache/dist" "/absent" [plan]
  assertEq "fetch fits without the margin" (Right ()) =<< withDiskUnit admission key (const (pure ())) id (pure ())

-- | A unit planned 60 fetch bytes on a 100-byte device; B needs 60 and C 80.
manifestFixture ::
  (DiskAdmission -> PackageKey -> PackageKey -> PackageKey -> IORef Integer -> IO a) ->
  IO a
manifestFixture k = do
  free <- newIORef (100 :: Integer)
  let a = mkPackageKey "dev-util" "a"
      b = mkPackageKey "dev-util" "b"
      c = mkPackageKey "dev-util" "c"
      probe = DiskSpaceProbe {dspFreeBytes = \_ -> Right <$> readIORef free, dspDeviceId = const (pure (Right 1))}
      plans = [unitPlan a GitMvFetch 0 60, unitPlan b ReusePath 60 0, unitPlan c ReusePath 80 0]
  admission <- assertRight "admission" =<< newDiskAdmission probe noopMetrics "/tmp" "/cache" "/absent" plans
  k admission a b c free

manifestFetched :: IORef Integer -> Either T.Text () -> IO (Either T.Text ())
manifestFetched free result = modifyIORef' free (subtract 30) >> pure result

testManifestSettleFailure :: IO ()
testManifestSettleFailure = manifestFixture $ \admission a b c free -> do
  let quiet = const (pure ())
  result <- withDiskUnit admission a quiet id $ do
    held <- timeout 200000 (withDiskUnit admission b quiet id (pure ()))
    assertEq "the planned fetch holds the device" Nothing held
    ran <- settleManifestFetch admission a (manifestFetched free (Left "ebuild manifest failed"))
    admitted <- timeout 200000 (withDiskUnit admission b quiet id (pure ()))
    above <- timeout 200000 (withDiskUnit admission c quiet id (pure ()))
    pure (ran, admitted, above)
  assertEq
    "the failed run no longer counts, the fetched bytes still do"
    (Right (Left "ebuild manifest failed", Just (Right ()), Nothing))
    result

testManifestSettleThrows :: IO ()
testManifestSettleThrows = manifestFixture $ \admission a b _ free -> do
  let quiet = const (pure ())
  result <- withDiskUnit admission a quiet id $ do
    _ <- try @ErrorCall (settleManifestFetch admission a (modifyIORef' free (subtract 30) >> throwIO (ErrorCall "killed")))
    timeout 200000 (withDiskUnit admission b quiet id (pure ()))
  assertEq "a run that throws ends the reservation" (Right (Just (Right ()))) result

testManifestSettleGitMv :: IO ()
testManifestSettleGitMv = manifestFixture $ \admission a b c free -> do
  let quiet = const (pure ())
  result <- withDiskUnit admission a quiet id $ do
    _ <- settleManifestFetch admission a (manifestFetched free (Right ()))
    -- The unit is still running (its gate has not started), yet its plan no longer counts.
    admitted <- timeout 200000 (withDiskUnit admission b quiet id (pure ()))
    above <- timeout 200000 (withDiskUnit admission c quiet id (pure ()))
    pure (admitted, above)
  assertEq "released after the run, before the gate" (Right (Just (Right ()), Nothing)) result

-- | A unit with a planned 40-byte fetch waits for provider B on a device
-- with 100 free bytes. Nothing has been fetched yet, so the plan still counts.
persistFixture ::
  Integer ->
  (DiskAdmission -> PackageKey -> PackageKey -> IORef Integer -> FilePath -> IO a) ->
  IO a
persistFixture providerNeed k = withSystemTempDirectory "om-persist" $ \tmp -> do
  free <- newIORef (100 :: Integer)
  let a = mkPackageKey "dev-util" "a"
      b = mkPackageKey "dev-util" "b"
      probe = DiskSpaceProbe {dspFreeBytes = \_ -> Right <$> readIORef free, dspDeviceId = const (pure (Right 1))}
      plans = [unitPlan a ReusePath 0 40, unitPlan b ReusePath providerNeed 0]
  admission <- assertRight "admission" =<< newDiskAdmission probe noopMetrics tmp tmp (tmp </> "work") plans
  k admission a b free tmp

testFetchPersistsFullPath :: IO ()
testFetchPersistsFullPath = persistFixture 70 $ \admission a b free tmp -> do
  let quiet = const (pure ())
      staged = tmp </> "staged"
  writeBytes staged 20
  result <- withDiskUnit admission a quiet id $ do
    -- The copy lands and settles; the manifest fetch has not started.
    assertEq "copy" (Right ()) =<< seedWithDiskAdmission admission a quiet id (\_ -> modifyIORef' free (subtract 20) >> pure (Right ())) [staged]
    diskGateWait admission a (Set.singleton b)
    waiting <- withDiskUnit admission b quiet id (pure ())
    _ <- settleManifestFetch admission a (pure (Right ()))
    admitted <- withDiskUnit admission b quiet id (pure ())
    pure (waiting, admitted)
  case result of
    Right (Left err, admitted) -> do
      assertTrue "planned fetch still outstanding" ("outstanding 40 bytes" `T.isInfixOf` err)
      assertEq "admitted once the manifest run ended" (Right ()) admitted
    _ -> fail ("expected the planned fetch to hold across the wait, got " <> show result)

testFetchPersistsReuse :: IO ()
testFetchPersistsReuse = persistFixture 40 $ \admission a b _ tmp -> do
  let quiet = const (pure ())
      assetFile = tmp </> "asset"
  writeBytes assetFile 30
  result <- withDiskUnit admission a quiet id $ do
    assertEq "reserved" (Right ()) =<< reserveDistFetch admission a quiet id [assetFile]
    diskGateWait admission a (Set.singleton b)
    waiting <- withDiskUnit admission b quiet id (pure ())
    _ <- settleManifestFetch admission a (pure (Right ()))
    admitted <- withDiskUnit admission b quiet id (pure ())
    pure (waiting, admitted)
  case result of
    Right (Left err, admitted) -> do
      assertTrue "planned fetch and downloaded assets outstanding" ("outstanding 70 bytes" `T.isInfixOf` err)
      assertEq "admitted once the manifest run ended" (Right ()) admitted
    _ -> fail ("expected the reservation to hold across the wait, got " <> show result)

testLateDependencyAdmission :: IO ()
testLateDependencyAdmission = do
  free <- newIORef (100 :: Integer)
  let probe = DiskSpaceProbe {dspFreeBytes = \_ -> Right <$> readIORef free, dspDeviceId = const (pure (Right 8))}
      a = mkPackageKey "dev-util" "a"
      b = mkPackageKey "dev-util" "b"
      plans = [unitPlan a ReusePath 60 0, unitPlan b ReusePath 60 0]
  admission <- assertRight "admission" =<< newDiskAdmission probe noopMetrics "/tmp" "/cache" "/absent" plans
  result <- timeout 5000000 $ withDiskUnit admission a (const (pure ())) id $ do
    writeIORef free 40
    diskUnitStaged admission a
    diskGateWait admission a (Set.singleton b)
    withDiskUnit admission b (const (pure ())) id (pure ())
  case result of
    Just (Right (Left err)) ->
      mapM_
        (\piece -> assertTrue (T.unpack piece) (piece `T.isInfixOf` err))
        ["dev-util/b needed by dev-util/a", "device 8", "free 40 bytes", "additional demand 60 bytes"]
    _ -> fail ("expected an actionable disk stall, got " <> show result)

testIndependentRelease :: IO ()
testIndependentRelease = do
  free <- newIORef (100 :: Integer)
  let probe = DiskSpaceProbe {dspFreeBytes = \_ -> Right <$> readIORef free, dspDeviceId = const (pure (Right 1))}
      a = mkPackageKey "dev-util" "a"
      b = mkPackageKey "dev-util" "b"
      c = mkPackageKey "dev-util" "c"
      plans = [unitPlan a ReusePath 40 0, unitPlan b ReusePath 60 0, unitPlan c ReusePath 30 0]
  admission <- assertRight "admission" =<< newDiskAdmission probe noopMetrics "/tmp" "/cache" "/absent" plans
  active <- newEmptyMVar
  finish <- newEmptyMVar
  blocked <- newEmptyMVar
  let hold :: PackageKey -> IO a -> IO (Either T.Text a)
      hold key = withDiskUnit admission key (const (pure ())) id
  result <- timeout 5000000 $
    hold a $
      withAsync (hold c (putMVar active () >> takeMVar finish >> writeIORef free 60)) $ \independent -> do
        takeMVar active
        writeIORef free 30
        diskUnitStaged admission a
        diskUnitStaged admission c
        diskGateWait admission a (Set.singleton b)
        withAsync (withDiskUnit admission b (\_ -> void (tryPutMVar blocked ())) id (pure ())) $ \dependent -> do
          takeMVar blocked
          putMVar finish ()
          assertEq "independent package completed" (Right ()) =<< wait independent
          wait dependent
  assertEq "B waits for C to release space" (Just (Right (Right ()))) result

-- | P finished its file work and holds no reservation. It waits at its gate
-- for C, which waits for space, and A (which holds a claim) waits for P.
testGateWaitWithoutReservation :: IO ()
testGateWaitWithoutReservation = do
  let probe = DiskSpaceProbe {dspFreeBytes = \_ -> pure (Right 40), dspDeviceId = const (pure (Right 1))}
      a = mkPackageKey "dev-util" "a"
      p = mkPackageKey "dev-util" "p"
      c = mkPackageKey "dev-util" "c"
      plans = [unitPlan a ReusePath 0 0, unitPlan c ReusePath 50 0]
  admission <- assertRight "admission" =<< newDiskAdmission probe noopMetrics "/tmp" "/cache" "/absent" plans
  result <- timeout 5000000 $
    withDiskUnit admission a (const (pure ())) id $ do
      diskGateWait admission a (Set.singleton p)
      diskGateWait admission p (Set.singleton c)
      withDiskUnit admission c (const (pure ())) id (pure ())
  case result of
    Just (Right (Left err)) ->
      assertTrue "the chain names P then A" ("dev-util/c needed by dev-util/p, dev-util/a" `T.isInfixOf` err)
    _ -> fail ("expected a stall for the gate wait without a reservation, got " <> show result)

-- | A holds a claim and keeps 40 bytes of staging on a device with 40 free
-- bytes. Q needs 50, so it waits for space. B is another package.
stallFixture ::
  (DiskAdmission -> IORef Integer -> PackageKey -> PackageKey -> PackageKey -> IO a) ->
  IO a
stallFixture k = withSystemTempDirectory "om-stall" $ \tmp -> do
  free <- newIORef (40 :: Integer)
  let a = mkPackageKey "dev-util" "a"
      b = mkPackageKey "dev-util" "b"
      q = mkPackageKey "dev-util" "q"
      probe = DiskSpaceProbe {dspFreeBytes = \_ -> Right <$> readIORef free, dspDeviceId = const (pure (Right 1))}
      plans = [unitPlan a ReusePath 0 0, unitPlan q ReusePath 50 0]
  writeBytes (tmp </> "work" </> "dev-util" </> "a" </> "kept") 40
  admission <- assertRight "admission" =<< newDiskAdmission probe noopMetrics tmp tmp (tmp </> "work") plans
  k admission free a b q

-- | A's staging is measured, then the request of Q is made under a bound.
requestWhileHolding :: DiskAdmission -> PackageKey -> PackageKey -> IO () -> IO (Maybe (Either T.Text (Either T.Text ())))
requestWhileHolding admission a q setup =
  timeout 5000000 $
    withDiskUnit admission a (const (pure ())) id $ do
      diskUnitStaged admission a
      setup
      withDiskUnit admission q (const (pure ())) id (pure ())

assertStall :: String -> [T.Text] -> Maybe (Either T.Text (Either T.Text ())) -> IO ()
assertStall what pieces = \case
  Just (Right (Left err)) ->
    mapM_ (\piece -> assertTrue (what <> ": " <> T.unpack piece <> " in " <> T.unpack err) (piece `T.isInfixOf` err)) pieces
  other -> fail (what <> ": expected a disk stall, got " <> show other)

testStallImageWaiter :: IO ()
testStallImageWaiter = stallFixture $ \admission _ a b q -> do
  result <- requestWhileHolding admission a q $ do
    diskGateWait admission a (Set.singleton b)
    diskBlockedOn admission [(NodePackage b, Set.singleton NodeImage), (NodeImage, Set.singleton (NodePackage q))]
  assertStall
    "chain through the image"
    [ "dev-util/q needed by the materialize image, dev-util/b, dev-util/a",
      "retained 40 bytes (dev-util/a 40 bytes)",
      "free 40 bytes",
      "additional demand 50 bytes"
    ]
    result

testStallWithheldConsumer :: IO ()
testStallWithheldConsumer = stallFixture $ \admission _ a b q -> do
  result <- requestWhileHolding admission a q $ do
    diskGateWait admission a (Set.singleton b)
    diskBlockedOn admission [(NodePackage b, Set.singleton (NodePackage q))]
  assertStall "withheld consumer" ["dev-util/q needed by dev-util/b, dev-util/a"] result

testStallDelayedCommit :: IO ()
testStallDelayedCommit = stallFixture $ \admission _ a consumer q -> do
  let bun = mkPackageKey "app-misc" "bun-bin"
  result <- requestWhileHolding admission a q $ do
    diskGateWait admission a (Set.singleton consumer)
    diskBlockedOn
      admission
      [ (NodePackage consumer, Set.singleton (NodePackage bun)),
        (NodePackage bun, Set.singleton NodeImage),
        (NodeImage, Set.singleton (NodePackage q))
      ]
  assertStall
    "delayed commit"
    ["dev-util/q needed by the materialize image, app-misc/bun-bin, dev-util/b, dev-util/a"]
    result

testStallDirectDependent :: IO ()
testStallDirectDependent = stallFixture $ \admission _ a _ q -> do
  result <- requestWhileHolding admission a q (diskGateWait admission a (Set.singleton q))
  assertStall "direct dependent" ["dev-util/q needed by dev-util/a on ", "retained 40 bytes (dev-util/a 40 bytes)"] result

testStallCycleOnce :: IO ()
testStallCycleOnce = stallFixture $ \admission _ a b q -> do
  result <- requestWhileHolding admission a q $ do
    diskGateWait admission a (Set.fromList [b, q])
    diskGateWait admission b (Set.fromList [a, q])
  assertStall "cyclic wait" ["dev-util/q needed by dev-util/a, dev-util/b on "] result

-- | Q waits while A can still run, then the blocker clears and space appears
-- without any other edit. Only the clearing wakes Q.
testClearWakesWaiter :: IO ()
testClearWakesWaiter = stallFixture $ \admission free a b q -> do
  let gateKey = mkPackageKey "dev-util" "gate-key"
  blocked <- newEmptyMVar
  result <- timeout 5000000 $
    withDiskUnit admission a (const (pure ())) id $ do
      diskGateWait admission a (Set.singleton b)
      diskBlockedOn admission [(NodePackage b, Set.singleton NodeImage), (NodeImage, Set.singleton (NodePackage gateKey))]
      withAsync (withDiskUnit admission q (\_ -> void (tryPutMVar blocked ())) id (pure ())) $ \waiter -> do
        takeMVar blocked
        assertEq "Q waits while the pending gate key can still run" Nothing =<< timeout 200000 (wait waiter)
        writeIORef free 60
        diskBlockedOn admission [(NodeImage, Set.empty)]
        wait waiter
  assertEq "Q admitted after the blocker cleared" (Just (Right (Right ()))) result

-- | Q sleeps while A can run. A late registration makes A unable to run, so
-- Q must wake and report the stall instead of sleeping forever.
testRegisterWakesWaiter :: IO ()
testRegisterWakesWaiter = stallFixture $ \admission _ a b q -> do
  blocked <- newEmptyMVar
  result <- timeout 5000000 $
    withDiskUnit admission a (const (pure ())) id $ do
      diskGateWait admission a (Set.singleton b)
      withAsync (withDiskUnit admission q (\_ -> void (tryPutMVar blocked ())) id (pure ())) $ \waiter -> do
        takeMVar blocked
        assertEq "Q waits while B can still run" Nothing =<< timeout 200000 (wait waiter)
        diskBlockedOn admission [(NodePackage b, Set.singleton NodeImage), (NodeImage, Set.singleton (NodePackage q))]
        wait waiter
  assertStall "late registration" ["dev-util/q needed by the materialize image, dev-util/b, dev-util/a"] result

-- | B is queued and held by nothing, so A can still finish through it.
testEligibleQueuedPackage :: IO ()
testEligibleQueuedPackage = stallFixture $ \admission free a b q -> do
  blocked <- newEmptyMVar
  result <- timeout 5000000 $
    withDiskUnit admission a (const (pure ())) id $ do
      diskGateWait admission a (Set.singleton b)
      withAsync (withDiskUnit admission q (\_ -> void (tryPutMVar blocked ())) id (pure ())) $ \waiter -> do
        takeMVar blocked
        assertEq "Q waits for B and A" Nothing =<< timeout 200000 (wait waiter)
        writeIORef free 60
        diskGateWait admission a Set.empty
        wait waiter
  assertEq "Q admitted once B and A released their space" (Just (Right (Right ()))) result

-- | A depends on a chain that is blocked, yet C holds a claim and can finish.
testIndependentPackageRelease :: IO ()
testIndependentPackageRelease = stallFixture $ \admission free a b q -> do
  let c = mkPackageKey "dev-util" "c"
  extendDiskPlans admission [unitPlan c ReusePath 0 0]
  active <- newEmptyMVar
  finish <- newEmptyMVar
  blocked <- newEmptyMVar
  result <- timeout 5000000 $
    withDiskUnit admission a (const (pure ())) id $ do
      diskGateWait admission a (Set.singleton b)
      diskBlockedOn admission [(NodePackage b, Set.singleton NodeImage), (NodeImage, Set.singleton (NodePackage q))]
      withAsync (withDiskUnit admission c (const (pure ())) id (putMVar active () >> takeMVar finish >> writeIORef free 60)) $ \independent -> do
        -- C holds its claim before Q asks, or Q would find no one to wait for.
        takeMVar active
        withAsync (withDiskUnit admission q (\_ -> void (tryPutMVar blocked ())) id (pure ())) $ \waiter -> do
          takeMVar blocked
          assertEq "Q waits while C can still release space" Nothing =<< timeout 200000 (wait waiter)
          putMVar finish ()
          assertEq "independent package completed" (Right ()) =<< wait independent
          wait waiter
  assertEq "Q admitted after C released space" (Just (Right (Right ()))) result

testManifestParse :: IO ()
testManifestParse = do
  let man =
        T.unlines
          [ "DIST crush-0.84.0-vendor.tar.xz 104857600 BLAKE2B deadbeef SHA512 cafebabe",
            "DIST other-1.0.tar.gz 50 SHA512 abc",
            "EBUILD crush-0.84.0.ebuild 123 BLAKE2B x SHA512 y",
            "DIST bad-line",
            "DIST beads-1.0-vendor.tar.xz 209715200 BLAKE2B a SHA512 b"
          ]
      entries = parseManifestDistEntries man
  assertEq
    "two DIST"
    [ ManifestDistEntry "crush-0.84.0-vendor.tar.xz" 104857600,
      ManifestDistEntry "other-1.0.tar.gz" 50,
      ManifestDistEntry "beads-1.0-vendor.tar.xz" 209715200
    ]
    entries
  assertEq
    "largest vendor"
    (Just 209715200)
    (lookupManifestBaselineBySuffix man "-vendor.tar.xz")
  assertEq
    "go class"
    (Just 209715200)
    (lookupManifestBaselineForClass man FullGo)

testPresentDistfileZero :: IO ()
testPresentDistfileZero =
  withSystemTempDirectory "mndz-diskspace-test-" $ \tmp -> do
    let distDir = tmp </> "distfiles"
        name = "pkg-1.0-vendor.tar.xz"
    createDirectoryIfMissing True distDir
    writeFile (distDir </> name) "x"
    needPresent <-
      presentDistfileNeed doesFileExist distDir name (100 * 1024 * 1024)
    assertEq "present → 0" 0 needPresent
    needMissing <-
      presentDistfileNeed doesFileExist distDir "missing.tar.xz" (100 * 1024 * 1024)
    assertTrue "missing > 0" (needMissing > 0)

-- | Smoke: production @statvfs@ path returns non-negative free bytes.
testGetFreeBytesSmoke :: IO ()
testGetFreeBytesSmoke =
  withSystemTempDirectory "mndz-diskspace-statvfs-" $ \tmp -> do
    result <- getFreeBytes tmp
    n <- assertRight "getFreeBytes succeeds" result
    assertTrue "free bytes non-negative" (n >= 0)

testMultiPvMaxUnit :: IO ()
testMultiPvMaxUnit = do
  let key = PackageKey "dev-util/crush"
      estimates =
        [ PvDiskEstimate FullGo (1 * giB) 0 0 [],
          PvDiskEstimate FullGo (2 * giB) 0 0 [],
          PvDiskEstimate FullGo (3 * giB) 0 0 []
        ]
  case buildUnitPlanFromPvEstimates key estimates of
    Nothing -> fail "expected unit plan"
    Just u -> do
      assertEq "temp is max not sum" (3 * giB) (udpTempNeed u)
      assertEq "key" key (udpKey u)
  -- Concurrent sum for a single package unit is just that unit's need.
  let units = case buildUnitPlanFromPvEstimates key estimates of
        Just u -> [u]
        Nothing -> []
  assertEq "jobs any → max only" (3 * giB) (concurrentSumNeed 4 (map udpTempNeed units))

testMixedReuseFullConcurrent :: IO ()
testMixedReuseFullConcurrent = do
  let reuseNeed = estimateNeedBytes ReusePath (Just (100 * 1024 * 1024))
      fullNeed = estimateNeedBytes FullGo (Just (100 * 1024 * 1024))
      units =
        [ unitPlan (PackageKey "a/a") ReusePath reuseNeed 0,
          unitPlan (PackageKey "b/b") FullGo fullNeed 0
        ]
      needs = map udpTempNeed units
  assertTrue "full > reuse" (fullNeed > reuseNeed)
  assertEq "jobs 1 is max" (maxNeed needs) (concurrentSumNeed 1 needs)
  assertEq "jobs 2 is sum" (reuseNeed + fullNeed) (concurrentSumNeed 2 needs)
  let err =
        evaluateDiskFeasibility
          2
          "/tmp"
          (reuseNeed + fullNeed - 1)
          1
          "/cache/dist"
          (100 * giB)
          2
          False
          units
  case err of
    Left msg -> assertTrue "concurrent" ("concurrent" `T.isInfixOf` msg)
    Right _ -> fail "expected concurrent sum failure for mixed units"

testReuseFullHelpers :: IO ()
testReuseFullHelpers = do
  let base = 50 * 1024 * 1024
  assertEq
    "reuse helper"
    (estimateNeedBytes ReusePath (Just base))
    (estimateReuseTempNeed (Just base))
  assertEq
    "full helper"
    (estimateNeedBytes FullGo (Just base))
    (estimateFullTempNeed (Go Nothing) (Just base))

testClassifiedOmitEmpty :: IO ()
testClassifiedOmitEmpty = do
  let key = PackageKey "dev-util/crush"
      pv = parseEbuildVersion "1.0.0"
      unit =
        ClassifiedPvUnit
          { cpuKey = key,
            cpuPN = "crush",
            cpuPV = pv,
            cpuEco = Go Nothing,
            cpuClass = FullGo,
            cpuTempBaseline = Just (10 * 1024 * 1024),
            cpuDistFetch = 0,
            cpuFetchWarnings = []
          }
      plans = buildUnitPlansFromClassified [unit]
  case plans of
    [p] -> assertTrue "temp > 0" (udpTempNeed p > 0)
    _ -> fail ("expected one unit, got " <> show (length plans))

fakeReleaseOps ::
  IO (Either T.Text (Maybe ReleaseInfo)) ->
  ReleaseOps
fakeReleaseOps getTag =
  ReleaseOps
    { roGetReleaseByTag = \_ _ _ -> getTag,
      roDownloadAsset = \_ _ -> pure (Left "unused"),
      roCreateReleaseWithAssets = \_ _ -> pure (Left (ReleaseCreateFailed "unused"))
    }

mkDepsWork :: EcosystemSpec -> [EbuildVersion] -> DepsWork
mkDepsWork = mkDepsWorkWith (localAssets []) []

mkDepsWorkWith :: AssetsPlan -> [EbuildVersion] -> EcosystemSpec -> [EbuildVersion] -> DepsWork
mkDepsWorkWith assets forced eco needPVs =
  DepsWork
    { pdEco = eco,
      pdSource = GitHub "o" "r" "v",
      pdPlan = plan,
      pdLanePlan = plan,
      pdLocalPVs = [],
      pdContentFix = [],
      pdArchitectureChanges = [],
      pdForceFull = forced,
      pdAssets = assets,
      pdRefused = [],
      pdHypoProvider = Nothing
    }
  where
    plan =
      RuntimeLanePlan
        { rlpLanes = [],
          rlpEbuilds =
            [ PlannedEbuild
                { pePV = pv,
                  peKeywords = [],
                  peLanes = [],
                  peArchitectures = Nothing
                }
            | pv <- needPVs
            ],
          rlpUniquePVs = needPVs,
          rlpRuntimeAtom = "dev-lang/go",
          rlpDirectTagFloors = [],
          rlpFloorPolicy = Nothing,
          rlpUvTags = [],
          rlpUpstreamTags = Nothing,
          rlpUnreadable = Just []
        }

testClassifyReuseWithSize :: IO ()
testClassifyReuseWithSize =
  withSystemTempDirectory "mndz-classify-" $ \tmp -> do
    let key = PackageKey "dev-util/crush"
        pn = "crush"
        pv = parseEbuildVersion "0.84.0"
        assetName = "crush-0.84.0-vendor.tar.xz"
        ops =
          fakeReleaseOps $
            pure $
              Right $
                Just
                  ReleaseInfo
                    { riId = 1,
                      riTag = "crush-0.84.0",
                      riAssets =
                        [ ReleaseAsset
                            { raName = T.pack assetName,
                              raBrowserDownloadUrl = "https://example/asset",
                              raSize = Just (42 * 1024 * 1024)
                            }
                        ]
                    }
    result <-
      classifyPackageUnits
        ops
        "owner"
        "repo"
        tmp
        (tmp </> "dist")
        key
        pn
        (mkDepsWork (Go Nothing) [pv])
    case result of
      ClassifyOk k [u] -> do
        assertEq "key" key k
        assertEq "reuse class" ReusePath (cpuClass u)
        assertEq "size baseline" (Just (42 * 1024 * 1024)) (cpuTempBaseline u)
      other -> fail ("unexpected: " <> show other)

-- | The assets revision is part of the release tag and the asset name.
testClassifyAssetsRev :: IO ()
testClassifyAssetsRev =
  withSystemTempDirectory "mndz-classify-rev-" $ \tmp -> do
    let pv = parseEbuildVersion "0.84.0"
        released tag =
          ReleaseInfo
            { riId = 1,
              riTag = tag,
              riAssets = [ReleaseAsset {raName = tag <> "-vendor.tar.xz", raBrowserDownloadUrl = "https://example/asset", raSize = Just 5}]
            }
        ops tags = (fakeReleaseOps (pure (Right Nothing))) {roGetReleaseByTag = \_ _ tag -> pure (Right (if tag `elem` tags then Just (released tag) else Nothing))}
        classify tags rebuild =
          classifyPackageUnits
            (ops tags)
            "owner"
            "repo"
            tmp
            (tmp </> "dist")
            (PackageKey "dev-util/crush")
            "crush"
            (mkDepsWorkWith (AssetsPlan [(pv, "-r1")] rebuild) [pv | rebuild] (Go Nothing) [pv])
    kept <- classify ["crush-0.84.0", "crush-0.84.0-r1"] False
    case kept of
      ClassifyOk _ [u] -> assertEq "revised release reused" (ReusePath, Just 5) (cpuClass u, cpuTempBaseline u)
      other -> fail ("unexpected: " <> show other)
    new <- classify ["crush-0.84.0"] True
    case new of
      ClassifyOk _ [u] -> assertEq "the plain release is not used" FullGo (cpuClass u)
      other -> fail ("unexpected: " <> show other)
    taken <- classify ["crush-0.84.0", "crush-0.84.0-r1"] True
    case taken of
      ClassifyHardFail _ err -> assertTrue "names the taken release" ("owner/repo crush-0.84.0-r1 cannot be reused or fully published" `T.isInfixOf` err)
      other -> fail ("unexpected: " <> show other)

testClassifyFullMissing :: IO ()
testClassifyFullMissing =
  withSystemTempDirectory "mndz-classify-full-" $ \tmp -> do
    let key = PackageKey "dev-util/crush"
        pn = "crush"
        pv = parseEbuildVersion "0.84.0"
        ops = fakeReleaseOps (pure (Right Nothing))
    result <-
      classifyPackageUnits
        ops
        "owner"
        "repo"
        tmp
        (tmp </> "dist")
        key
        pn
        (mkDepsWork (Go Nothing) [pv])
    case result of
      ClassifyOk _ [u] -> assertEq "full go" FullGo (cpuClass u)
      other -> fail ("unexpected: " <> show other)

testClassifyProbeError :: IO ()
testClassifyProbeError =
  withSystemTempDirectory "mndz-classify-err-" $ \tmp -> do
    let key = PackageKey "dev-util/crush"
        pn = "crush"
        pv = parseEbuildVersion "0.84.0"
        ops = fakeReleaseOps (pure (Left "network boom"))
    result <-
      classifyPackageUnits
        ops
        "owner"
        "repo"
        tmp
        (tmp </> "dist")
        key
        pn
        (mkDepsWork (Go Nothing) [pv])
    case result of
      ClassifyHardFail k msg -> do
        assertEq "key" key k
        assertTrue "mentions lookup" ("release asset lookup failed" `T.isInfixOf` msg)
      other -> fail ("unexpected: " <> show other)

-- | Free space for one needs-work unit passes; full-inventory estimate would fail.
testGateNeedsWorkOnly :: IO ()
testGateNeedsWorkOnly = do
  let oneNeed = estimateNeedBytes FullGo (Just (100 * 1024 * 1024))
      needsWorkUnits =
        [unitPlan (PackageKey "dev-util/crush") FullGo oneNeed 0]
      inventoryUnits =
        needsWorkUnits
          <> [ unitPlan (PackageKey ("dev-util/pkg" <> T.pack (show n))) FullGo oneNeed 0
             | n <- [1 .. 5 :: Int]
             ]
      free = oneNeed + (10 * 1024 * 1024) -- fits one, not six concurrent
  case evaluateDiskFeasibility
    6
    "/tmp"
    free
    1
    "/cache/dist"
    (100 * giB)
    2
    False
    needsWorkUnits of
    Left err -> fail ("needs-work should pass: " <> T.unpack err)
    Right _ -> pure ()
  case evaluateDiskFeasibility
    6
    "/tmp"
    free
    1
    "/cache/dist"
    (100 * giB)
    2
    False
    inventoryUnits of
    Left _ -> pure ()
    Right _ -> fail "full inventory should fail concurrent sum"
