{-# LANGUAGE OverloadedStrings #-}

-- | Planning and the full materialize path of the two Python ecosystems,
-- Uv and Pdm, on the packages that use them.
module Test.PythonPackages (tests) where

import CLI.Jobs (newPackSlot)
import CLI.Progress (noopMultiHandle)
import Config.Types (CheckCacheTtl (..))
import Data.Foldable (for_)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Overlay.Types (Ebuild (..))
import Overlay.Version (EbuildVersion, parseEbuildVersion, renderPVNoRev)
import System.Directory (copyFile, createDirectoryIfMissing, listDirectory)
import System.FilePath (takeFileName, (</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Assert (assertEq, assertRight, assertTrue)
import Test.FakeTools (Fake (..), Tool, archiveFiles, fixture, newFake)
import Test.Materialize
import Test.PdmBuilder (wheelTools)
import Test.Support (architecturesWithout, fakeCommit, plentyOfSpace, unusedVendorOps, writeMatchingCachesForPackage)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Test.UvBuilder (plainTools)
import Update.Apply (ApplyEnv (..), DepsWork (..))
import Update.Apply.TestSupport (applyDepsAndAssetsFromPlan, applyPackagePhase1)
import Update.Assets.Hash (FileDigests (..), hashFile)
import Update.Assets.Layout (localAssets)
import Update.Assets.Release (ReleaseMeta (..), ReleaseOps (..))
import Update.Check (PackageEntry (..), checkPackageDeps)
import Update.CheckCache (openCheckCache)
import Update.Deps.Plan (DepsPlanOps (..), planDepsPackageWithProgressDonor)
import Update.EbuildEdit (ebuildKeywords)
import Update.Go.Lanes (LaneTarget (..), PlanError (..), RuntimeLanePlan (..))
import Update.Go.Plan (noopPlanProgress)
import Update.Pdm.Deps (PdmDepsOps (..), mkPdmDepsOps)
import Update.Types (ApplyOutcome (..), EcosystemSpec (..), OutdatedLine (..), SuccessLine (..), UpdateReport (..), UpdateSource (..), UpdateStatus (..), mkPackageKey)
import Update.UpstreamFile (UpstreamFile (..))
import Update.UpstreamTag (UpstreamVersion (..))
import Update.Uv.Deps (UvDepsOps (..), mkUvDepsOps)

tests :: TestTree
tests =
  testGroup
    "PythonPackages"
    [ testGroup
        (T.unpack (pyName python))
        [ testCase "plan reads the lock subdirectory" (testPlanSubdirectory python),
          testCase "plan accepts a lock with a dynamic project version or local sources" (testPlanLocks python),
          testCase "plan names the tag of an unreadable lock" (testPlanUnreadable python),
          testCase "plan needs a GitHub source" (testPlanSource python),
          testCase "full path up to the published release" (testFullPath python),
          testCase "an array with another kind of word is refused" (testRefusedArray python),
          testCase "a slot that is only in a comment needs work" (testOnlyInComment python "=( python3_13 )" "=( python3_12 )"),
          testCase "an architecture without a dependency has no lane" (testDroppedArchitecture python),
          testCase "a tag that is only in a comment needs work" (testOnlyInComment python "/archive/refs/tags/release-0.1.10.tar.gz" "/archive/refs/tags/0.1.10.tar.gz"),
          testCase "a plan or source that cannot be built runs nothing" (testDispatchErrors python)
        ]
    | python <- [uvPackage, pdmPackage]
    ]

-- | What differs between the two ecosystems.
data Python = Python
  { -- | Name in error messages.
    pyName :: T.Text,
    pyEco :: Maybe FilePath -> EcosystemSpec,
    pyLock :: FilePath,
    -- | Captured locks that must be plannable.
    pyLocks :: [FilePath],
    pyPackage :: T.Text,
    pyOwner :: T.Text,
    -- | Subdirectories the slot probe is given. Pdm runs no probe.
    pyProbed :: [Maybe FilePath],
    pyTools :: IO [Tool],
    -- | Commands after the clone, for slot 3.14.
    pySync :: [T.Text],
    pyPackStep :: T.Text,
    pyPacked :: [FilePath]
  }

uvPackage, pdmPackage :: Python
uvPackage =
  Python
    { pyName = "Uv",
      pyEco = Uv,
      pyLock = "uv.lock",
      pyLocks = ["uv/codex-as-mcp.uv.lock", "uv/dynamic.uv.lock", "uv/sources.uv.lock", "uv/local.uv.lock"],
      pyPackage = "codex-as-mcp",
      pyOwner = "kky42",
      pyProbed = [Just "server"],
      pyTools = plainTools,
      pySync = ["uv sync --frozen --all-groups --no-install-project --python 3.14", "uv pip freeze"],
      pyPackStep = "packing sdists",
      pyPacked = ["sdists/plain-3.2.1.tar.gz"]
    }
pdmPackage =
  Python
    { pyName = "Pdm",
      pyEco = Pdm,
      pyLock = "pdm.lock",
      pyLocks = ["pdm/cmake-language-server.pdm.lock", "pdm/windows-marker.pdm.lock"],
      pyPackage = "cmake-language-server",
      pyOwner = "regen100",
      pyProbed = [],
      pyTools = wheelTools,
      pySync = ["pdm use -f /usr/bin/python3.14", "pdm sync -G dev --dry-run"],
      pyPackStep = "packing dists",
      pyPacked = ["dists/six-1.16.0-py2.py3-none-any.whl"]
    }

oldVersion, newVersion :: EbuildVersion
oldVersion = parseEbuildVersion "0.1.10"
newVersion = parseEbuildVersion "0.1.11"

-- | Upstream spells its tags without the @v@ of the policy.
rawTag :: EbuildVersion -> T.Text
rawTag version = "release-" <> renderPVNoRev version

-- | A Gentoo tree in which only 3.13 is stable.
writePythonSlots :: FilePath -> IO ()
writePythonSlots tree = do
  let dir = tree </> "dev-lang" </> "python"
  createDirectoryIfMissing True dir
  TIO.writeFile (dir </> "python-3.13.1.ebuild") "SLOT=\"3.13\"\nKEYWORDS=\"amd64 arm64\"\n"
  TIO.writeFile (dir </> "python-3.14.0.ebuild") "SLOT=\"3.14\"\nKEYWORDS=\"~amd64 ~arm64\"\n"

------------------------------------------------------------------------
-- Planning
------------------------------------------------------------------------

data Planned = Planned
  { pnResult :: Either PlanError RuntimeLanePlan,
    -- | Files that were requested, as @(tag, path)@.
    pnFiles :: [(T.Text, FilePath)],
    pnProbed :: [Maybe FilePath]
  }

-- | Plan with 'newVersion' and the local 'oldVersion' listed. The lock is the given text, and
-- @pyproject.toml@ has a Python requirement.
plan :: Python -> UpdateSource -> Maybe FilePath -> T.Text -> IO Planned
plan python source sub lock =
  withSystemTempDirectory "python-plan" $ \tree -> do
    writePythonSlots tree
    files <- newIORef []
    probes <- newIORef []
    base <- depsPlanOps tree Nothing
    let fetch _ _ tag file = do
          modifyIORef' files (<> [(tag, file)])
          pure (maybe FileMissing FileBody (lookup file [(under (pyLock python), lock), (under "pyproject.toml", "[project]\nrequires-python = \">=3.13\"\n")]))
        ops =
          base
            { dpoListVersions = \_ -> pure (Right [UpstreamVersion version (Just (rawTag version)) Nothing | version <- [newVersion, oldVersion]]),
              dpoFetchFile = fetch,
              dpoProbeUvSync = \_ _ _ probed slots -> do
                modifyIORef' probes (<> [probed])
                pure (Right (Set.fromList slots))
            }
    result <- planDepsPackageWithProgressDonor ops noopPlanProgress (pyEco python sub) source [oldVersion] [] Nothing
    Planned result <$> readIORef files <*> readIORef probes
  where
    under file = maybe file (</> file) sub

depsPlanOps :: FilePath -> Maybe FilePath -> IO DepsPlanOps
depsPlanOps tree overlay = do
  base <- mkDepsPlanOps (\_ -> pure (Left "versions unused")) unusedGoMod unusedNpm unusedBun unusedCargo overlay
  pure base {dpoGentooTree = tree}

upstream :: UpdateSource
upstream = GitHub "owner" "repo" "v"

-- | The lock says nothing about Python, so the project file is read too.
testPlanSubdirectory :: Python -> IO ()
testPlanSubdirectory python = do
  planned <- plan python upstream (Just "server") (if pyLock python == "uv.lock" then "version = 1\n" else "[metadata]\n")
  result <- assertRight "plan" (pnResult planned)
  assertEq "version" [newVersion] (glpUniquePVs result)
  assertEq
    "both files come from the subdirectory of the raw tag"
    [("release-0.1.11", "server/" <> pyLock python), ("release-0.1.11", "server/pyproject.toml")]
    (pnFiles planned)
  assertEq "the probe gets the subdirectory" (pyProbed python) (pnProbed planned)

testPlanLocks :: Python -> IO ()
testPlanLocks python =
  for_ (pyLocks python) $ \path -> do
    planned <- plan python upstream Nothing =<< fixture path
    result <- assertRight path (pnResult planned)
    assertEq path [newVersion] (glpUniquePVs result)
    assertEq "raw tag" [(newVersion, "release-0.1.11")] (glpUvTags result)

testPlanUnreadable :: Python -> IO ()
testPlanUnreadable python = do
  planned <- plan python upstream Nothing "package = 3\n"
  let reason = if pyLock python == "uv.lock" then "uv.lock is missing version" else "unreadable pdm.lock"
  assertEq "error" (Left (PlanProbeFailed (reason <> " at tag release-0.1.11"))) (pnResult planned)

testPlanSource :: Python -> IO ()
testPlanSource python = do
  planned <- plan python (Npm "package") Nothing "version = 1\n"
  assertEq "error" (Left (PlanFailed ("DepsAndAssets " <> pyName python <> " requires a GitHub update source"))) (pnResult planned)
  assertEq "no file is requested" [] (pnFiles planned)

------------------------------------------------------------------------
-- Materializing
------------------------------------------------------------------------

data Scene = Scene
  { scEnv :: ApplyEnv,
    scEntry :: PackageEntry,
    scOverlay :: FilePath,
    scPackageDir :: FilePath,
    scAssets :: FilePath,
    -- | The built archives, as they were when the Manifest was made.
    scDistdir :: FilePath,
    scFake :: Fake,
    scEvents :: IO [T.Text],
    -- | Created releases: tag, title and file names.
    scReleases :: IO [(T.Text, T.Text, [FilePath])]
  }

-- | An overlay with the old version on slot 3.13. The new version is listed
-- upstream and needs 3.14, which is not stable.
withScene :: Python -> (Scene -> IO a) -> IO a
withScene python use =
  withSystemTempDirectory "python-package" $ \tmp -> do
    let overlay = tmp </> "overlay"
        assets = tmp </> "assets"
        distdir = tmp </> "distdir"
        packageDir = overlay </> "dev-util" </> T.unpack (pyPackage python)
        entry =
          PackageEntry
            { peKey = mkPackageKey "dev-util" (pyPackage python),
              pePN = pyPackage python,
              peLocal = oldVersion,
              pePath = packageDir </> (T.unpack (pyPackage python) <> "-0.1.10.ebuild")
            }
    mapM_ (createDirectoryIfMissing True) [assets, distdir, packageDir]
    writePythonSlots (tmp </> "gentoo")
    TIO.writeFile (pePath entry) (ebuild python oldVersion "3.13")
    TIO.writeFile (packageDir </> "Manifest") ("DIST " <> pyPackage python <> "-0.1.10-deps.tar.xz 1 SHA512 deadbeef\n")
    writeMatchingCachesForPackage overlay "dev-util" (pyPackage python) packageDir
    events <- newIORef []
    releases <- newIORef []
    fake <- newFake [] Nothing =<< pyTools python
    slot <- newPackSlot
    base <- depsPlanOps (tmp </> "gentoo") (Just overlay)
    let tagged version = UpstreamVersion version (Just (rawTag version)) (Just (fakeCommit version))
        requires tag = if tag == rawTag newVersion then ">=3.14" else ">=3.13,<3.14"
        planOps =
          base
            { dpoListVersions = \_ -> pure (Right (map tagged [newVersion, oldVersion])),
              dpoFetchFile = \_ _ tag file ->
                pure . FileBody $
                  if file == "pyproject.toml"
                    then "[project]\nrequires-python = \"" <> requires tag <> "\"\n"
                    else "version = 1\n[metadata]\n",
              dpoProbeUvSync = \_ _ _ _ slots -> pure (Right (Set.fromList slots))
            }
        manifest _ name = do
          let file = T.unpack (T.replace ".ebuild" "-deps.tar.xz" (T.pack name))
          digests <- hashFile (distdir </> file)
          TIO.writeFile (packageDir </> "Manifest") ("DIST " <> T.pack file <> " 1 SHA512 " <> digestSHA512 digests <> "\n")
          pure (Right ())
        releaseOps =
          releaseMissing
            { roCreateReleaseWithAssets = \meta files -> do
                modifyIORef' releases (<> [(rmTag meta, rmName meta, map takeFileName files)])
                pure (Right ())
            }
    env <-
      mkMatEnv
        cleanGitOps
        assets
        overlay
        manifest
        releaseOps
        planOps
        fakeNpmSuccessOps
        fakeBunSuccessOps
        fakeCargoSuccessOps
        unusedVendorOps
        (Just (recordingMulti events))
    use
      Scene
        { scEnv =
            env
              { aeUvDepsOps = (mkUvDepsOps 1 slot (fkRun fake)) {udoFreeBytes = plentyOfSpace},
                aePdmDepsOps = (mkPdmDepsOps 1 slot (fkRun fake)) {pdoFreeBytes = plentyOfSpace},
                aeSeedDistfiles = \_ _ files -> Right () <$ for_ files (\file -> copyFile file (distdir </> takeFileName file))
              },
          scEntry = entry,
          scOverlay = overlay,
          scPackageDir = packageDir,
          scAssets = assets,
          scDistdir = distdir,
          scFake = fake,
          scEvents = reverse <$> readIORef events,
          scReleases = readIORef releases
        }

-- | The parts of the real ebuilds that an update reads or writes.
ebuild :: Python -> EbuildVersion -> T.Text -> T.Text
ebuild python version slot =
  T.unlines
    [ "EAPI=8",
      "PYTHON_COMPAT=( python" <> T.replace "." "_" slot <> " )",
      "inherit python-single-r1",
      -- Comments are the same in every version.
      "# python3_13 and /usr/bin/python3.13 stay, and so does archive/refs/tags/release-0.1.10.tar.gz",
      "# Upstream commit: " <> fakeCommit version,
      "SRC_URI=\"",
      "\thttps://github.com/" <> pyOwner python <> "/" <> pn <> "/archive/refs/tags/" <> rawTag version <> ".tar.gz",
      "\t\t-> ${P}.tar.gz",
      "\thttps://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/" <> pn <> "-${PV}/" <> pn <> "-${PV}-deps.tar.xz",
      "\"",
      "KEYWORDS=\"~amd64 ~arm64\"",
      "RDEPEND=\"dev-lang/python:" <> slot <> "\"",
      "src_install() {",
      "\t/usr/bin/python" <> slot <> " -m venv \"${T}/venv\" || die",
      "}"
    ]
  where
    pn = pyPackage python

testFullPath :: Python -> IO ()
testFullPath python =
  withScene python $ \scene -> do
    outcomes <- applyPackagePhase1 (scEnv scene) (scOverlay scene) (scEntry scene)
    expectSuccess "full path" outcomes
    commands <- fkLog (scFake scene)
    let clone = "git clone --depth 1 --branch release-0.1.11 https://github.com/" <> pyOwner python <> "/" <> pyPackage python <> ".git "
    assertEq "one clone, of the raw tag" [True] [clone `T.isPrefixOf` line | line <- commands, "git " `T.isInfixOf` line]
    assertEq "slot of the plan" (pySync python) (take 2 [T.drop 2 (snd (T.breakOn ") " line)) | line <- commands, "(" `T.isPrefixOf` line])
    packed <- archiveFiles (scDistdir scene </> (T.unpack pn <> "-0.1.11-deps.tar.xz"))
    assertEq "archive" (Set.fromList (pyPacked python)) (Map.keysSet packed)
    assertEq "release" [(pn <> "-0.1.11", "dev-util/" <> pn <> "-0.1.11", [T.unpack pn <> "-0.1.11-deps.tar.xz"])] =<< scReleases scene
    body <- TIO.readFile (scPackageDir scene </> (T.unpack pn <> "-0.1.11.ebuild"))
    assertEq "ebuild" (ebuild python newVersion "3.14") body
    steps <- scEvents scene
    assertEq
      "progress"
      [ "cloning upstream",
        pyPackStep python,
        "regenerating manifest",
        "smoke testing",
        "committing assets",
        "pushing assets",
        "uploading release asset",
        "verifying published asset"
      ]
      (dropWhile (/= "cloning upstream") [step | event <- steps, Just step <- [T.stripPrefix "step:" event]])
  where
    pn = pyPackage python

testRefusedArray :: Python -> IO ()
testRefusedArray python =
  withScene python $ \scene -> do
    let path = pePath (scEntry scene)
        body = T.replace "python3_13 )" "python3_{12..14} )" (ebuild python oldVersion "3.13")
        file = T.pack (takeFileName path)
    TIO.writeFile path body
    writeMatchingCachesForPackage (scOverlay scene) "dev-util" (pyPackage python) (scPackageDir scene)
    before <- listDirectory (scPackageDir scene)
    outcomes <- applyPackagePhase1 (scEnv scene) (scOverlay scene) (scEntry scene)
    expectHardFail "array" ("dev-util/" <> file <> ": cannot set PYTHON_COMPAT: python3_{12..14} is not a single slot") outcomes
    assertEq "unchanged" body =<< TIO.readFile path
    assertEq "nothing written" before =<< listDirectory (scPackageDir scene)

-- | The published version needs no work until the text is only in the comment
-- of 'ebuild'.
testOnlyInComment :: Python -> T.Text -> T.Text -> IO ()
testOnlyInComment python wanted other =
  withSystemTempDirectory "python-comment" $ \tmp -> do
    let packageDir = tmp </> "dev-util" </> T.unpack pn
        path = packageDir </> (T.unpack pn <> "-0.1.10.ebuild")
        entry = PackageEntry {peKey = mkPackageKey "dev-util" pn, pePN = pn, peLocal = oldVersion, pePath = path}
        good = ebuild python oldVersion "3.13"
    createDirectoryIfMissing True packageDir
    writePythonSlots (tmp </> "gentoo")
    TIO.writeFile (packageDir </> "Manifest") ("DIST " <> pn <> "-0.1.10-deps.tar.xz 1 SHA512 deadbeef\n")
    base <- depsPlanOps (tmp </> "gentoo") (Just tmp)
    (cache, _) <- openCheckCache CacheDisabled False tmp
    let ops =
          base
            { dpoListVersions = \_ -> pure (Right [UpstreamVersion oldVersion (Just (rawTag oldVersion)) (Just (fakeCommit oldVersion))]),
              dpoFetchFile = \_ _ _ file ->
                pure (FileBody (if file == "pyproject.toml" then "[project]\nrequires-python = \">=3.13,<3.14\"\n" else "version = 1\n[metadata]\n")),
              dpoProbeUvSync = \_ _ _ _ slots -> pure (Right (Set.fromList slots))
            }
        check body = do
          TIO.writeFile path body
          reportStatus <$> checkPackageDeps noopMultiHandle (\_ -> pure (Left "unused")) ops cache entry [Ebuild "dev-util" pn "0.1.10" path] (GitHub (pyOwner python) pn "v") (pyEco python Nothing) Set.empty
    assertEq "nothing to do" (Ok oldVersion) =<< check good
    check (T.replace wanted other good) >>= \case
      -- One line for each lane.
      Outdated lines_@(_ : _) | and [reusable | OutdatedLine {olAssetsReusable = reusable} <- lines_] -> pure ()
      status -> assertFailure ("expected work that needs no new files, got " <> show status)
  where
    pn = pyPackage python

-- | Applying a new version when only @amd64@ has every dependency.
testDroppedArchitecture :: Python -> IO ()
testDroppedArchitecture python =
  withScene python $ \scene -> do
    let env = scEnv scene
        ops gone = env {aeDepsPlanOps = (aeDepsPlanOps env) {dpoReadEbuildRule = architecturesWithout gone}}
        apply gone = applyPackagePhase1 (ops gone) (scOverlay scene) (scEntry scene)
        old = pePath (scEntry scene)
    -- The stable lane keeps the old version, which needs no change then.
    TIO.writeFile old . T.replace " ~arm64" "" =<< TIO.readFile old
    writeMatchingCachesForPackage (scOverlay scene) "dev-util" (pyPackage python) (scPackageDir scene)
    before <- listDirectory (scPackageDir scene)
    expectHardFail "none left" "no architecture has every dependency; missing: a/b" =<< apply ["amd64", "arm64"]
    assertEq "nothing written" before =<< listDirectory (scPackageDir scene)
    outcomes <- apply ["arm64"]
    expectSuccess "amd64 is left" outcomes
    let labels = [label | ApplySuccess _ lines_ _ <- outcomes, SuccessLine {slLabel = Just label} <- lines_]
    assertTrue ("lines: " <> show labels) (not (null labels) && not (any ("arm64" `T.isInfixOf`) labels))
    body <- TIO.readFile (scPackageDir scene </> (T.unpack (pyPackage python) <> "-0.1.11.ebuild"))
    assertEq "keywords" (Right ["~amd64"]) (ebuildKeywords body)

testDispatchErrors :: Python -> IO ()
testDispatchErrors python =
  for_ cases $ \(change, source, expected) ->
    withScene python $ \scene -> do
      let eco = pyEco python Nothing
      runtimePlan <-
        assertRight "plan"
          =<< planDepsPackageWithProgressDonor (aeDepsPlanOps (scEnv scene)) noopPlanProgress eco githubSource [oldVersion] [] Nothing
      before <- listDirectory (scPackageDir scene)
      let work =
            DepsWork
              { pdEco = eco,
                pdSource = source,
                pdPlan = change runtimePlan,
                pdLanePlan = change runtimePlan,
                pdLocalPVs = [oldVersion],
                pdContentFix = [],
                pdArchitectureChanges = [],
                pdForceFull = [],
                pdAssets = localAssets [],
                pdRefused = [],
                pdHypoProvider = Nothing
              }
      outcomes <- applyDepsAndAssetsFromPlan (scEnv scene) (scOverlay scene) (scEntry scene) work 0
      expectHardFail (T.unpack expected) expected outcomes
      assertEq "no command" [] =<< fkLog (scFake scene)
      assertEq "no release" [] =<< scReleases scene
      assertEq "no asset" [] =<< listDirectory (scAssets scene)
      assertEq "no ebuild" before =<< listDirectory (scPackageDir scene)
  where
    githubSource = GitHub (pyOwner python) (pyPackage python) "v"
    name = pyName python
    cases =
      [ (\p -> p {glpLanes = [lane {ltGoReq = Nothing} | lane <- glpLanes p]}, githubSource, name <> " plan is missing the python slot for this PV"),
        (\p -> p {glpUvTags = []}, githubSource, name <> " plan is missing the raw git tag for this PV"),
        (id, Npm "package", "DepsAndAssets " <> name <> " requires a GitHub update source")
      ]
