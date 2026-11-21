{-# LANGUAGE OverloadedStrings #-}

module Test.DiskSpace (tests) where

import Control.Concurrent.Async (wait, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar, tryPutMVar, tryReadMVar)
import Control.Monad (void)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Ratio ((%))
import Data.Set qualified as Set
import Data.Text qualified as T
import Metrics.Core (noopMetrics)
import Overlay.Version (EbuildVersion, parseEbuildVersion)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Timeout (timeout)
import Test.Assert (assertEq, assertRight, assertTrue)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.Apply
  ( ClassifiedPvUnit (..),
    ClassifyPackageResult (..),
    PlannedWork (..),
    PvDiskEstimate (..),
    buildUnitPlanFromPvEstimates,
    buildUnitPlansFromClassified,
    classifyPackageUnits,
    estimateFullTempNeed,
    estimateReuseTempNeed,
  )
import Update.Assets.Release
  ( ReleaseAsset (..),
    ReleaseInfo (..),
    ReleaseOps (..),
  )
import Update.DiskSpace
  ( DiskGateOk (..),
    DiskSpaceProbe (..),
    ManifestDistEntry (..),
    MaterializeClass (..),
    UnitDiskPlan (..),
    combineSameDeviceNeeds,
    concurrentSumNeed,
    copyWithDiskAdmission,
    diskGateWait,
    diskUnitStaged,
    estimateNeedBytes,
    evaluateDiskFeasibility,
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
    materializeClassForEcosystem,
    maxNeed,
    newDiskAdmission,
    parseManifestDistEntries,
    presentDistfileNeed,
    reserveDistCopy,
    runDiskSpaceGate,
    safetyMarginBytes,
    withDiskUnit,
  )
import Update.Go.Lanes
  ( PlannedEbuild (..),
    RuntimeLanePlan (..),
  )
import Update.Types
  ( EcosystemSpec (..),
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
      testCase "max and concurrent sum jobs 1 and 2" testMaxAndConcurrent,
      testCase "same-device combined needs" testSameDeviceCombine,
      testCase "same-device gates probe free bytes once" testSameDeviceProbe,
      testCase "concurrent reservations yield and reconcile staged bytes" testConcurrentAdmission,
      testCase "cross-device admission is atomic and retained storage still counts" testCrossDeviceAdmission,
      testCase "actual archive copies reserve space on their destination" testArchiveCopyAdmission,
      testCase "late gate dependency fails its disk waiter with device details" testLateDependencyAdmission,
      testCase "unrelated claim can still release space for a late dependency" testIndependentRelease,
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
      testCase "classify probe error → hard-fail" testClassifyProbeError,
      testCase "gate needs-work only not full inventory" testGateNeedsWorkOnly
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
  [ UnitDiskPlan (PackageKey "a/a") FullGo (3 * giB) 0,
    UnitDiskPlan (PackageKey "b/b") FullGo (2 * giB) 0,
    UnitDiskPlan (PackageKey "c/c") FullGo (1 * giB) 0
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
      plans = [UnitDiskPlan a ReusePath 35 25, UnitDiskPlan b ReusePath 41 0]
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
      plans = [UnitDiskPlan a ReusePath 60 10, UnitDiskPlan b ReusePath 60 0]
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
      plans = [UnitDiskPlan key ReusePath 60 0]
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

testLateDependencyAdmission :: IO ()
testLateDependencyAdmission = do
  free <- newIORef (100 :: Integer)
  let probe = DiskSpaceProbe {dspFreeBytes = \_ -> Right <$> readIORef free, dspDeviceId = const (pure (Right 8))}
      a = mkPackageKey "dev-util" "a"
      b = mkPackageKey "dev-util" "b"
      plans = [UnitDiskPlan a ReusePath 60 0, UnitDiskPlan b ReusePath 60 0]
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
      plans = [UnitDiskPlan a ReusePath 40 0, UnitDiskPlan b ReusePath 60 0, UnitDiskPlan c ReusePath 30 0]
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
        [ PvDiskEstimate FullGo (1 * giB) 0,
          PvDiskEstimate FullGo (2 * giB) 0,
          PvDiskEstimate FullGo (3 * giB) 0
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
        [ UnitDiskPlan (PackageKey "a/a") ReusePath reuseNeed 0,
          UnitDiskPlan (PackageKey "b/b") FullGo fullNeed 0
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
            cpuTempBaseline = Just (10 * 1024 * 1024)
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
      roCreateReleaseWithAssets = \_ _ -> pure (Left "unused")
    }

mkDepsWork :: EcosystemSpec -> [EbuildVersion] -> PlannedWork
mkDepsWork eco needPVs =
  PlannedDeps
    { pdEco = eco,
      pdSource = GitHub "o" "r" "v",
      pdPlan =
        RuntimeLanePlan
          { glpLanes = [],
            glpEbuilds =
              [ PlannedEbuild
                  { pePV = pv,
                    peKeywords = [],
                    peLanes = []
                  }
              | pv <- needPVs
              ],
            glpUniquePVs = needPVs,
            glpRuntimeAtom = "dev-lang/go",
            glpDirectTagFloors = [],
            glpFloorPolicy = Nothing,
            glpUvTags = []
          },
      pdLocalPVs = [],
      pdContentFix = [],
      pdForceFull = [],
      pdHypoProvider = Nothing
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
        key
        pn
        (mkDepsWork (Go Nothing) [pv])
    case result of
      ClassifyOk k [u] -> do
        assertEq "key" key k
        assertEq "reuse class" ReusePath (cpuClass u)
        assertEq "size baseline" (Just (42 * 1024 * 1024)) (cpuTempBaseline u)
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
        [UnitDiskPlan (PackageKey "dev-util/crush") FullGo oneNeed 0]
      inventoryUnits =
        needsWorkUnits
          <> [ UnitDiskPlan (PackageKey ("dev-util/pkg" <> T.pack (show n))) FullGo oneNeed 0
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
