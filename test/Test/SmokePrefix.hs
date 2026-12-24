{-# LANGUAGE OverloadedStrings #-}

-- | The prefix smoke type's embedded data, identity, recipes, sidecar, and
-- image ensure.
module Test.SmokePrefix (tests) where

import Control.Monad (forM_)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isInfixOf, isPrefixOf, stripPrefix)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (UTCTime (..), addUTCTime, fromGregorian)
import Network.HTTP.Client (requestHeaders)
import Process.Owner (Owner (..))
import Smoke.CompileCache (prefixBindScript)
import Smoke.Prefix.Data
import Smoke.Prefix.Image
import Smoke.Prefix.Recipe
import Smoke.Preflight (gatePrerequisites)
import Smoke.Recipe (renderSmokeDockerfile)
import System.Directory (copyFile, createDirectoryIfMissing, doesDirectoryExist, doesFileExist)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Process (callProcess, readProcessWithExitCode)
import Test.Assert (assertEq, assertTrue)
import Test.HttpFake (fakeResponse)
import Test.Owner (sampleLabelFlags)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase)
import Update.Assets.Hash (FileDigests (..), hashFile)
import Update.DiskSpace (DiskSpaceProbe (..))
import Update.GitHub (newGitHubLatch)
import Update.Materialize (lookupRecipeArch)
import Update.Process (ProcessMode (..), ProcessRequest (..), ProcessResult (..), productionCommandRunner)

tests :: TestTree
tests =
  testGroup
    "SmokePrefix"
    [ testGroup
        "data"
        [ testCase "pins match the validated bootstrap" testPins,
          testCase "0001-0007 give the validated patched script" testPatchedHash,
          testCase "0001-0008 apply to ef64407 and f27d934" testFullSeries,
          testCase "every patch states its root cause" testPatchHeaders,
          testCase "several mirrors per repository family" testMirrors
        ],
      testGroup
        "identity"
        [ testCase "each part changes the identity" testIdentityParts,
          testCase "owner uid is part of the generator" testIdentityUid
        ],
      testGroup
        "recipe"
        [ testCase "shared cache binds and rollback" testBinds,
          testCase "ccache stage: pinned tarball, static build" testRecipeCcacheStage,
          testCase "bootstrap: base, repos, owner, pinned and patched script" testRecipeBootstrapStage,
          testCase "bootstrap RUN: caches, tree, ccache binary in one step" testRecipeBootstrapRun,
          testCase "bootstrap script: trap before wrapping, cleanup on exit" testBootstrapScriptCleanup,
          testCase "bootstrap script: managed tree, no stage-3 sync, profile" testBootstrapScriptTree,
          testCase "bootstrap asserts a stock host toolchain" testRecipeAssertions,
          testCase "every repository lists several mirrors" testRepoFile,
          testCase "refresh: world update, tools, pruned binpkgs" testRecipeRefresh,
          testCase "refresh final stage has no tree or overlay" testRecipeRefreshFinal,
          testCase "binpkg prune runs under pipefail, keeps current and newest other" testPruneBinpkgKeys,
          testCase "build caches are seeded from the durable copy" testRecipeCacheSeed,
          testCase "cache export recipe" testRecipeCacheExport,
          testCase "no cache id shared with the native image" testRecipeCacheIds,
          testCase "prefix env wrapper runs a login shell of the prefix" testEnvWrapper
        ],
      testGroup
        "sidecar"
        [ testCase "round trip with and without a stale pin" testSidecarRoundTrip,
          testCase "toolchain record" testToolchainFile
        ],
      testGroup
        "ensure"
        [ testCase "first build bootstraps and refreshes" testFirstBuild,
          testCase "recorded images are reused" testReuse,
          testCase "tree moved alone builds nothing" testTreeMoved,
          testCase "pin bumped rebuilds the bootstrap" testPinBumped,
          testCase "reset rebuilds the bootstrap" testReset,
          testCase "refresh interval passed refreshes only" testRefreshInterval,
          testCase "sccache version change refreshes only" testSccacheChange,
          testCase "failed refresh keeps the images and suggests a reset" testRefreshFails,
          testCase "failed bootstrap names the hash mismatch" testBootstrapHashMismatch,
          testCase "unsupported architecture fails before any build" testUnsupportedArch,
          testCase "tree without the profile fails before any build" testMissingProfile,
          testCase "replaced images are removed" testReplacedRemoved,
          testCase "bootstrap and refresh save their caches to the durable copy" testCachesSaved,
          testCase "an empty export keeps the durable copy" testCachesEmptyExport,
          testCase "a failed export warns and keeps the durable copy" testCachesExportFails
        ],
      testGroup
        "update prerequisites"
        [ testCase "unsupported architecture names it" testPrereqArch,
          testCase "order: definitions, preflight, flavors" testPrereqOrder
        ],
      testGroup
        "stale pin"
        [ testCase "stale after 14 quiet days" testStaleDecision,
          testCase "due check records a stale pin and warns" testStaleRecorded,
          testCase "warning repeats without a request" testStaleRepeats,
          testCase "failed request warns and stays due" testStaleRequestFails,
          testCase "recent upstream commit is not stale" testStaleRecent,
          testCase "token only when the command has one" testStaleToken
        ]
    ]

fixture :: String -> FilePath
fixture commit = "test/fixtures/prefix/bootstrap-prefix-" <> commit <> ".sh"

sha256File :: FilePath -> IO String
sha256File path = T.unpack . digestSHA256 <$> hashFile path

testPins :: IO ()
testPins = do
  assertEq "commit" "ef64407c55c036b31006e725b247da0b4a99291c" (bpCommit bootstrapPin)
  assertEq "script sha" "06875ba79bb124f27bc69210397d1b9b0163fe3903b71540a97f4c228b444163" (bpSha256 bootstrapPin)
  assertEq
    "raw url"
    "https://raw.githubusercontent.com/gentoo/prefix/ef64407c55c036b31006e725b247da0b4a99291c/scripts/bootstrap-prefix.sh"
    (bootstrapScriptUrl bootstrapPin)
  got <- sha256File (fixture "ef64407")
  assertEq "fixture is the pinned script" (T.unpack (bpSha256 bootstrapPin)) got
  assertEq "ccache version" "3.7.12" (cpVersion ccachePin)
  assertEq "ccache sha" "a02f4e8360dc6618bc494ca35b0ae21cea080f804a4898eab1ad3fcd108eb400" (cpSha256 ccachePin)
  assertTrue "ccache url" ("ccache-3.7.12.tar.xz" `T.isSuffixOf` ccacheTarballUrl ccachePin)

-- | Apply the given embedded patches in order with @patch -p1@ to a copy of
-- the fixture; the patched script's path or the failing patch.
applySeries :: FilePath -> String -> [(FilePath, Text)] -> IO (Either String FilePath)
applySeries tmp commit patches = do
  let root = tmp </> commit
      script = root </> "scripts" </> "bootstrap-prefix.sh"
  createDirectoryIfMissing True (root </> "scripts")
  copyFile (fixture commit) script
  go root script patches
  where
    go _ script [] = pure (Right script)
    go root script ((name, body) : rest) = do
      (code, out, err) <- readProcessWithExitCode "patch" ["-s", "-p1", "--no-backup-if-mismatch", "-d", root] (T.unpack body)
      case code of
        ExitSuccess -> go root script rest
        _ -> pure (Left (name <> ": " <> out <> err))

testPatchedHash :: IO ()
testPatchedHash = withSystemTempDirectory "om-prefix-patch" $ \tmp -> do
  let first7 = [p | p@(n, _) <- prefixPatches, any (`isPrefixOf` n) ["0001", "0002", "0003", "0004", "0005", "0006", "0007"]]
  assertEq "seven patches" 7 (length first7)
  r <- applySeries tmp "ef64407" first7
  case r of
    Left err -> assertFailure err
    Right script -> assertEq "patched sha" "79edfd0fec9601916e814eb2e7736f320b2b8cda560fefba7ade1959e9bfa22d" =<< sha256File script

testFullSeries :: IO ()
testFullSeries = withSystemTempDirectory "om-prefix-series" $ \tmp -> do
  assertEq "names in order" ["0001", "0002", "0003", "0004", "0005", "0006", "0007", "0008"] (map (take 4 . fst) prefixPatches)
  forM_ ["ef64407", "f27d934"] $ \commit -> do
    r <- applySeries tmp commit prefixPatches
    case r of
      Left err -> assertFailure (commit <> ": " <> err)
      Right script -> do
        body <- TIO.readFile script
        assertTrue (commit <> ": 0008 keys binpkgs by toolchain") ("glibc-${glibcv}-gcc${gccv}" `T.isInfixOf` body)
        assertTrue (commit <> ": 0008 narrowed the stage3 buildpkg hook") (not ("\t\texport FEATURES=\"${FEATURES} buildpkg\"" `T.isInfixOf` body))
        -- On a fresh prefix the @system pass builds nearly everything and
        -- the @world pass after it is a no-op, so both use the store.
        let finalPasses = length (filter ("\tfinal_emerge \"${eflags[@]}\" || return 1" ==) (T.lines body))
        assertEq (commit <> ": 0008 covers the final @system and @world passes") 2 finalPasses

testPatchHeaders :: IO ()
testPatchHeaders =
  forM_ prefixPatches $ \(name, body) -> do
    let header = T.strip (fst (T.breakOn "--- a/" body))
    assertTrue (name <> " has a header") (not (T.null header))
    assertTrue (name <> " states its root cause") ("Root cause" `T.isInfixOf` header)

testMirrors :: IO ()
testMirrors = do
  assertTrue "centos x86_64" (length (mirrorsFor "centos" "x86_64") >= 3)
  assertTrue "centos aarch64" (length (mirrorsFor "centos" "aarch64") >= 2)
  assertTrue "epel" (length (mirrorsFor "epel" "x86_64") >= 2)
  forM_ prefixMirrors $ \m -> do
    assertTrue "https" ("https://" `T.isPrefixOf` mBaseUrl m)
    assertTrue "basearch" ("$basearch" `T.isInfixOf` mBaseUrl m)
  assertTrue "epel key" ("BEGIN PGP PUBLIC KEY BLOCK" `T.isInfixOf` epelGpgKey)

testIdentityParts :: IO ()
testIdentityParts = do
  let base = currentBootstrapIdentity "gen-1" "sha256:aaa"
      key = bootstrapIdentityKey base
      variants =
        [ ("generator", base {biGenerator = "gen-2"}),
          ("digest", base {biBaseDigest = "sha256:bbb"}),
          ("commit", base {biCommit = "f27d934aad49924c08af98c373f61b42ef0d1fd4"}),
          ("script sha", base {biScriptSha256 = "c8b49cb4"}),
          ("patch series", base {biPatchSeries = "other"}),
          ("ccache", base {biCcache = "3.7.13:x"})
        ]
  forM_ variants $ \(label, v) -> assertTrue (label <> " changes the key") (bootstrapIdentityKey v /= key)
  assertEq "pinned commit" (bpCommit bootstrapPin) (biCommit base)
  assertEq "series hash" patchSeriesHash (biPatchSeries base)
  assertEq "stable" key (bootstrapIdentityKey (currentBootstrapIdentity "gen-1" "sha256:aaa"))

testIdentityUid :: IO ()
testIdentityUid = do
  let a = bootstrapIdentityFor 1000 "sha256:aaa"
      b = bootstrapIdentityFor 1001 "sha256:aaa"
  assertTrue "uid changes the identity" (bootstrapIdentityKey a /= bootstrapIdentityKey b)
  assertEq "base digest recorded" "sha256:aaa" (biBaseDigest a)

------------------------------------------------------------------------
-- Recipes

amd64 :: PrefixArch
amd64 = case lookupPrefixArch "x86_64" of
  Just a -> a
  Nothing -> error "x86_64 is supported"

centosDigest :: Text
centosDigest = "sha256:dead07b4d8ed7e29e98de0f4504d87e8880d4347859d839686a31da35a3b532f"

bootRecipe :: Text
bootRecipe = renderPrefixBootstrapDockerfile amd64 centosDigest 1000

-- | The lines of one stage, from its @FROM@ to the next.
stage :: Text -> Text -> [Text]
stage name recipe =
  let ls = T.lines recipe
      start = dropWhile (\l -> not ("FROM " `T.isPrefixOf` l && (" AS " <> name) `T.isSuffixOf` l)) ls
   in case start of
        [] -> []
        first : rest -> first : takeWhile (not . ("FROM " `T.isPrefixOf`)) rest

-- | The final stage: from the last @FROM@ on.
finalStage :: Text -> [Text]
finalStage recipe = reverse (takeWhile (not . ("FROM " `T.isPrefixOf`)) (reverse (T.lines recipe))) <> []

has :: [Text] -> Text -> Bool
has ls needle = any (needle `T.isInfixOf`) ls

testRecipeCcacheStage :: IO ()
testRecipeCcacheStage = do
  let st = stage "ccache" bootRecipe
  assertTrue "glibc-static in the ccache stage" (has st "yum -y install glibc-static")
  assertTrue "tarball url" (has st (ccacheTarballUrl ccachePin))
  assertTrue "tarball sha checked" (has st ("echo '" <> cpSha256 ccachePin <> "  /tmp/ccache.tar.xz' | sha256sum -c -"))
  assertTrue "static build" (has st "./configure --with-bundled-zlib LDFLAGS=-static")
  assertTrue "static asserted" (has st "grep -q 'statically linked'")
  assertTrue "binary out" (has st "install -D -m 0755 ccache /out/ccache")
  assertEq "glibc-static only there" 1 (length (filter ("glibc-static" `T.isInfixOf`) (T.lines bootRecipe)) - length (filter ("rpm -q glibc-static" `T.isInfixOf`) (T.lines bootRecipe)))

testRecipeBootstrapStage :: IO ()
testRecipeBootstrapStage = do
  let host = stage "host" bootRecipe
      st = stage "bootstrap" bootRecipe
  assertTrue "centos:7 by digest" (has host ("FROM centos:7@" <> centosDigest <> " AS host"))
  assertTrue "repo file" (has host "COPY mndz-prefix.repo /etc/yum.repos.d/mndz-prefix.repo")
  assertTrue "stock repos removed" (has host "rm -f /etc/yum.repos.d/CentOS-*.repo")
  assertTrue "plain gcc" (has host "yum -y install gcc gcc-c++")
  assertTrue "no devtoolset" (not (has host "devtoolset"))
  assertTrue "owner with the operator uid" (has st ("useradd -m -o -u 1000 " <> prefixOwner))
  assertTrue "script url" (has st (bootstrapScriptUrl bootstrapPin))
  assertTrue "script sha" (has st ("echo '" <> bpSha256 bootstrapPin <> "  /tmp/mndz-script/scripts/bootstrap-prefix.sh' | sha256sum -c -"))
  assertTrue "mismatch is named" (has st "sha256 mismatch")
  assertTrue "patches applied in order" (has st "for p in /tmp/mndz-patches/*.patch")
  assertTrue "a failing patch fails" (has st "does not apply")
  assertTrue "wrapper installed" (has st ("COPY --chmod=0755 mndz-prefix-env " <> prefixEnvWrapper))

-- | The bootstrap RUN: the one with the tree bind.
bootstrapRun :: [Text]
bootstrapRun =
  let st = stage "bootstrap" bootRecipe
      start = dropWhile (not . ("RUN --mount=type=bind,from=ccache" `T.isPrefixOf`)) st
   in takeWhile (not . T.null) start

testRecipeBootstrapRun :: IO ()
testRecipeBootstrapRun = do
  assertTrue "ccache binary bound from its stage" (has bootstrapRun "--mount=type=bind,from=ccache,source=/out/ccache,target=/mndz-ccache/bin/ccache")
  -- Without uid=, so --no-cache (reset) keeps the persistent caches.
  assertTrue "ccache cache" (has bootstrapRun "--mount=type=cache,id=mndz-smoke-prefix-build-ccache,target=/mndz-ccache/cache \\")
  assertTrue "binpkg cache" (has bootstrapRun "--mount=type=cache,id=mndz-smoke-prefix-build-binpkgs,target=/mndz-binpkgs \\")
  assertTrue "no uid on cache mounts" (not (any ("uid=" `T.isInfixOf`) bootstrapRun))
  assertTrue "driver hands the caches to the owner" (has bootScript "chown -R \"${OWNER}:\" /mndz-ccache/cache /mndz-binpkgs")
  assertTrue "tree bound" (has bootstrapRun "--mount=type=bind,from=gentoo,target=/var/db/repos/gentoo")
  assertTrue "runs the driver" (has bootstrapRun "/usr/local/libexec/mndz-bootstrap.sh")
  assertTrue "no COPY of ccache into a layer" (not (has (T.lines bootRecipe) "COPY --from=ccache"))

bootScript :: [Text]
bootScript = T.lines (renderBootstrapScript amd64)

indexOf :: Text -> [Text] -> Int
indexOf needle ls = length (takeWhile (not . (needle `T.isInfixOf`)) ls)

testBootstrapScriptCleanup :: IO ()
testBootstrapScriptCleanup = do
  assertTrue "trap set" (has bootScript "trap restore EXIT")
  assertTrue "trap before the compilers are wrapped" (indexOf "trap restore EXIT" bootScript < indexOf "mv \"/usr/bin/${c}\" \"/usr/bin/${c}.mndz-real\"" bootScript)
  assertTrue "trap before the bootstrap" (indexOf "trap restore EXIT" bootScript < indexOf "run_bootstrap STOP_BOOTSTRAP_AFTER=stage2" bootScript)
  let restore = takeWhile (/= "}") (dropWhile (/= "restore() {") bootScript)
  assertTrue "restores the compilers" (has restore "mv -f \"/usr/bin/${c}.mndz-real\" \"/usr/bin/${c}\"")
  assertTrue "deletes the masquerade dirs" (has restore "rm -rf \"${EPREFIX}/usr/lib/ccache\" \"${STAGE2}/usr/lib/ccache\"")
  assertTrue "stage2 root" (has bootScript "STAGE2=\"${EPREFIX}/stage2-x86_64-rap-linux-centos7\"")
  assertTrue "masquerade names" (has bootScript "x86_64-pc-linux-gnu-g++")
  forM_ ["FEATURES=ccache", "CCACHE_DIR=/mndz-ccache/cache", "CCACHE_COMPILERCHECK=content", "CCACHE_MAXSIZE=4G", "CCACHE_UMASK=002", "MNDZ_BINPKG_ROOT=/mndz-binpkgs"] $ \v ->
    assertTrue ("bootstrap env " <> T.unpack v) (has bootScript v)
  assertTrue "as the owner" (has bootScript "runuser -u \"${OWNER}\" -- env -i")
  assertTrue "SHELL for the start script" (has bootScript "SHELL=/bin/bash")

testBootstrapScriptTree :: IO ()
testBootstrapScriptTree = do
  assertTrue "tree copied" (has bootScript "tar -C /var/db/repos/gentoo --exclude=./.git -cf - . | tar -C \"${TREE}\" -xf -")
  assertTrue "unpacked marker" (has bootScript "touch \"${TREE}/.unpacked\"")
  assertTrue "stages 1-2 first" (indexOf "run_bootstrap STOP_BOOTSTRAP_AFTER=stage2" bootScript < indexOf "rm -f \"${TREE}/.unpacked\"" bootScript)
  assertTrue "fresh timestamp before stage 3" (indexOf "date -u -R > \"${TREE}/metadata/timestamp\"" bootScript < indexOf "echo \"[$(ts)] mndz: bootstrap stage 3\"" bootScript)
  assertTrue "tree copy dropped" (has bootScript "rm -rf \"${TREE}\"")
  assertTrue "repos.conf at the bound tree" (has bootScript "'location = /var/db/repos/gentoo'")
  assertTrue "kernel-3.2+ profile explicitly" (has bootScript "ln -sfn /var/db/repos/gentoo/profiles/default/linux/amd64/23.0/no-multilib/prefix/kernel-3.2+ \"${EPREFIX}/etc/portage/make.profile\"")

testRecipeAssertions :: IO ()
testRecipeAssertions = do
  let ls = T.lines bootRecipe
  assertTrue "rpm -V" (has ls "RUN rpm -V gcc gcc-c++")
  assertTrue "no glibc-static" (has ls "! rpm -q glibc-static")
  assertTrue "no ccache links" (has ls "-lname '/mndz-ccache/*'")
  assertTrue "profile checked" (has ls "kernel-3.2+")
  assertTrue "asserts after the bootstrap RUN" (indexOf "RUN rpm -V gcc gcc-c++" ls > indexOf "/usr/local/libexec/mndz-bootstrap.sh" ls)

testRepoFile :: IO ()
testRepoFile = do
  let body = renderRepoFile "x86_64"
      sections = filter (not . T.null . T.strip) (T.splitOn "\n[" body)
  assertEq "os, updates, extras, epel" 4 (length sections)
  forM_ sections $ \sec -> do
    let urls = [l | l <- T.lines sec, "https://" `T.isInfixOf` l]
    assertTrue "several mirrors" (length urls >= 2)
    assertTrue "gpgcheck on" ("gpgcheck=1" `T.isInfixOf` sec)
  assertTrue "vault" ("https://vault.centos.org/7.9.2009/os/$basearch/" `T.isInfixOf` body)
  assertTrue "kernel.org archive" ("https://archive.kernel.org/centos-vault/7.9.2009/updates/$basearch/" `T.isInfixOf` body)
  assertTrue "epel archive" ("https://archive.fedoraproject.org/pub/archive/epel/7/$basearch/" `T.isInfixOf` body)
  assertTrue "altarch for arm64" ("altarch" `T.isInfixOf` renderRepoFile "aarch64")

refreshRecipe :: Text
refreshRecipe = renderPrefixRefreshDockerfile amd64 (T.pack prefixBootstrapTag)

testRecipeRefresh :: IO ()
testRecipeRefresh = do
  let st = stage "refresh" refreshRecipe
      script = T.lines renderRefreshScript
  assertTrue "from the bootstrap image" (has st ("FROM " <> T.pack prefixBootstrapTag <> " AS refresh"))
  assertTrue "tree bound" (has st "--mount=type=bind,from=gentoo,target=/var/db/repos/gentoo")
  assertTrue "binpkg cache" (has st "--mount=type=cache,id=mndz-smoke-prefix-build-binpkgs,target=/mndz-binpkgs")
  assertTrue "portage first" (indexOf "emerge_owner --oneshot sys-apps/portage" script < indexOf "emerge_owner --update --deep --newuse @world" script)
  assertTrue "ccache and time in the prefix" (has script "emerge_owner --noreplace dev-util/ccache sys-process/time")
  assertTrue "as the owner in the prefix env" (has script ("runuser -u \"${OWNER}\" -- " <> prefixEnvWrapper))
  assertTrue "binpkgs per key" (has script "PKGDIR=\"/mndz-binpkgs/${key}\" FEATURES=buildpkg")
  assertTrue "prune keeps current and one other" (has script "{ grep -vx \"/mndz-binpkgs/${key}\" || true; } | tail -n +2")
  assertTrue "toolchain recorded" (has script ("> " <> prefixToolchainFile))
  let sc = stage "sccache" refreshRecipe
  assertTrue "overlay bound for sccache" (has sc "--mount=type=bind,from=mndz,target=/var/db/repos/mndz")
  assertTrue "sccache >= 0.20.0" (has sc "\">=dev-util/sccache-0.20.0\"")
  assertTrue "built in the prefix" (has sc ("install -D -m 0755 " <> prefixEprefix <> "/usr/bin/sccache /out/sccache"))

testRecipeRefreshFinal :: IO ()
testRecipeRefreshFinal = do
  let final = finalStage refreshRecipe
  assertTrue "binary copied in" (has final ("COPY --from=sccache /out/sccache " <> prefixSccacheBinary))
  assertTrue "wrapper" (has final prefixRustcWrapper)
  assertTrue "version check" (has final (prefixSccacheBinary <> " --version"))
  -- Run metrics exec /usr/bin/time in every container; CentOS 7 has none.
  assertTrue "GNU time at /usr/bin/time" (has final ("ln -sfn " <> prefixEprefix <> "/usr/bin/time /usr/bin/time"))
  assertTrue "owner home traversable by the check user" (has final ("chmod 0755 " <> prefixOwnerHome))
  assertTrue "asserted GNU, as another user" (has final "runuser -u nobody -- /usr/bin/time --version 2>&1 | grep -q 'GNU Time'")
  -- The profile's C.UTF-8 must exist, or Ruby and others fall back to ASCII.
  assertTrue "C.UTF-8 compiled by the owner" (has final ("runuser -u prefix -- " <> prefixEprefix <> "/usr/bin/localedef -i C -f UTF-8 C.UTF-8"))
  assertTrue "C.UTF-8 asserted" (has final ("env -i LC_ALL=C.UTF-8 " <> prefixEprefix <> "/usr/bin/locale charmap)\" = UTF-8"))
  assertTrue "no tree or overlay mount" (not (has final "from=gentoo" || has final "from=mndz"))
  assertTrue "no repos.conf for mndz in the final image" (not (has final "mndz.conf"))
  assertTrue "refresh stage only binds the tree" (not (has (stage "refresh" refreshRecipe) "COPY --from"))

testRecipeCacheIds :: IO ()
testRecipeCacheIds = do
  let native = case lookupRecipeArch "x86_64" of
        Just a -> renderSmokeDockerfile a "sha256:abc"
        Nothing -> error "x86_64"
      ids t = [w | w <- T.splitOn "," t, "id=" `T.isPrefixOf` w]
      prefixIds = concatMap ids (T.words (bootRecipe <> refreshRecipe))
      nativeIds = concatMap ids (T.words native)
  assertTrue "prefix has cache ids" (length prefixIds >= 2)
  assertEq "disjoint" [] (filter (`elem` nativeIds) prefixIds)

testEnvWrapper :: IO ()
testEnvWrapper = do
  let w = T.lines renderPrefixEnvWrapper
  assertTrue "clean env" (has w "exec env -i")
  assertTrue "login shell of the prefix" (has w "\"${EPREFIX}/bin/bash\" -l -c 'exec \"$@\"'")
  assertTrue "EPREFIX" (has w ("EPREFIX=" <> prefixEprefix))

------------------------------------------------------------------------
-- Sidecar

epoch :: UTCTime
epoch = UTCTime (fromGregorian 2026 11 1) 0

sampleSidecar :: PrefixSidecar
sampleSidecar =
  PrefixSidecar
    { psVersion = prefixSidecarSchemaVersion,
      psBootstrapId = "sha256:boot",
      psBootstrapTag = T.pack prefixBootstrapTag,
      psBootstrap = bootstrapIdentityFor 1000 centosDigest,
      psBootstrappedAt = epoch,
      psRefreshId = "sha256:ref",
      psRefreshTag = T.pack prefixImageTag,
      psRefreshGenerator = prefixRefreshGeneratorId,
      psRefreshBase = "sha256:boot",
      psRefreshedAt = addUTCTime 3600 epoch,
      psToolchain = Toolchain "glibc-2.43-gcc16" "2.43" "16.2.1",
      psTreeCommit = "old-commit",
      psSccacheOverlayVersion = Just "0.20.1",
      psPinCheck = PinCheck (Just epoch) Nothing
    }

testSidecarRoundTrip :: IO ()
testSidecarRoundTrip = do
  let rt s = decodePrefixSidecar (LBS.toStrict (encodePrefixSidecar s))
  assertEq "plain" (Right sampleSidecar) (rt sampleSidecar)
  let stale = sampleSidecar {psPinCheck = PinCheck (Just epoch) (Just (StalePin "f27d934aad49924c08af98c373f61b42ef0d1fd4" epoch)), psSccacheOverlayVersion = Nothing}
  assertEq "stale, no sccache" (Right stale) (rt stale)
  assertTrue "other version is a miss" (either (const True) (const False) (decodePrefixSidecar (LBS.toStrict (encodePrefixSidecar sampleSidecar {psVersion = 2}))))

testToolchainFile :: IO ()
testToolchainFile = do
  assertEq "parsed" (Right (Toolchain "glibc-2.43-gcc16" "2.43" "16.2.1")) (parseToolchainFile "key=glibc-2.43-gcc16\nglibc=2.43\ngcc=16.2.1\n")
  assertTrue "missing key" (either (const True) (const False) (parseToolchainFile "glibc=2.43\n"))

------------------------------------------------------------------------
-- Ensure over scripted Docker

data Fake = Fake
  { fImages :: IORef (Map.Map String String),
    fCalls :: IORef [[String]],
    fBootOk :: Bool,
    fRefreshOk :: Bool,
    fBootOutput :: String,
    fCounter :: IORef Int,
    -- | What a cache export writes under its @--output@ destination (files
    -- per part); 'Nothing' fails the export.
    fExport :: Maybe [(FilePath, [FilePath])]
  }

newFake :: [(String, String)] -> IO Fake
newFake imgs =
  Fake <$> newIORef (Map.fromList imgs) <*> newIORef [] <*> pure True <*> pure True <*> pure "" <*> newIORef 0 <*> pure (Just exportedCaches)

-- | A non-empty export of both parts.
exportedCaches :: [(FilePath, [FilePath])]
exportedCaches = [("binpkgs", ["glibc-2.43-gcc16" </> "Packages"]), ("ccache", ["0" </> "stats"])]

fakeRun :: Fake -> ProcessRequest -> IO ProcessResult
fakeRun fake req = case prMode req of
  ExecCmd "docker" args -> dockerCall args
  ExecCmd "sh" ("-c" : script : rest)
    | "exec docker" `isInfixOf` script, _logPath : args <- rest -> dockerCall args
    | otherwise -> productionCommandRunner req {prMode = ExecCmd "sh" ("-c" : script : rest)}
  ExecCmd "git" _ -> productionCommandRunner req
  _ -> pure (bad "unexpected command")
  where
    ok out = ProcessResult ExitSuccess out ""
    bad = ProcessResult (ExitFailure 1) ""
    dockerCall args = do
      modifyIORef' (fCalls fake) (++ [args])
      imgs <- readIORef (fImages fake)
      case args of
        ["image", "inspect", "--format", "{{.Id}}", ref] -> pure $ case Map.lookup ref imgs of
          Just iid -> ok iid
          Nothing -> bad "No such image"
        ["info", "--format", "{{json .}}"] ->
          pure (ok "{\"DockerRootDir\":\"/nonexistent-docker-root\",\"DriverStatus\":[[\"driver-type\",\"io.containerd.snapshotter.v1\"]],\"Containerd\":{\"Address\":\"/var/run/docker/containerd/containerd.sock\"}}")
        "build" : rest
          | Just dest <- outputOf rest -> case fExport fake of
              Nothing -> pure (bad "export failed")
              Just parts -> do
                forM_ parts $ \(part, files) -> do
                  createDirectoryIfMissing True (dest </> part)
                  forM_ files $ \f -> do
                    createDirectoryIfMissing True (takeDirectory (dest </> part </> f))
                    writeFile (dest </> part </> f) "x"
                pure (ok "")
          | Just tag <- tagOf rest -> do
              let isBoot = tag == prefixBootstrapTag
              if (isBoot && fBootOk fake) || (not isBoot && fRefreshOk fake)
                then do
                  n <- readIORef (fCounter fake)
                  writeIORef (fCounter fake) (n + 1)
                  modifyIORef' (fImages fake) (Map.insert tag ("sha256:" <> (if isBoot then "boot" else "ref") <> show (n + 1)))
                  pure (ok "")
                else pure (ProcessResult (ExitFailure 1) "" (if isBoot then fBootOutput fake else "emerge -uDN @world failed"))
        "run" : "--rm" : rest
          | Just ["--network", "none", "--entrypoint", "cat", _, _] <- stripPrefix (sampleLabelFlags "r1") rest ->
              pure (ok "key=glibc-2.43-gcc16\nglibc=2.43\ngcc=16.2.1\n")
        "rmi" : _ -> pure (ok "")
        _ -> pure (bad ("unexpected docker " <> unwords args))
    tagOf ("-t" : t : _) = Just t
    tagOf (_ : xs) = tagOf xs
    tagOf [] = Nothing
    outputOf ("--output" : o : _) = stripPrefix "type=local,dest=" o
    outputOf (_ : xs) = outputOf xs
    outputOf [] = Nothing

-- | The cache exports run, in order.
exports :: Fake -> IO [[String]]
exports fake = do
  calls <- readIORef (fCalls fake)
  pure [c | c@("build" : rest) <- calls, "--output" `elem` rest]

builds :: Fake -> IO [String]
builds fake = do
  calls <- readIORef (fCalls fake)
  pure [t | "build" : rest <- calls, Just t <- [tagAfter rest]]
  where
    tagAfter ("-t" : t : _) = Just t
    tagAfter (_ : xs) = tagAfter xs
    tagAfter [] = Nothing

plenty :: DiskSpaceProbe
plenty = DiskSpaceProbe (\_ -> pure (Right (100 * 1024 * 1024 * 1024))) (\_ -> pure (Right 1))

-- | A tree with the amd64 profile, a committed overlay with sccache 0.20.1,
-- and the smoke cache directory.
data Env = Env
  { eCache :: FilePath,
    eTree :: FilePath,
    eOverlay :: FilePath,
    eWarns :: IORef [Text],
    eRequests :: IORef Int
  }

withEnv :: (Env -> IO ()) -> IO ()
withEnv k = withSystemTempDirectory "om-prefix-image" $ \tmp -> do
  let tree = tmp </> "tree"
      overlay = tmp </> "overlay"
  createDirectoryIfMissing True (tree </> "profiles" </> T.unpack (paProfile amd64))
  createDirectoryIfMissing True (overlay </> "dev-util" </> "sccache")
  let git args = callProcess "git" (["-C", overlay, "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false"] <> args)
  git ["init", "-q"]
  TIO.writeFile (overlay </> "dev-util" </> "sccache" </> "sccache-0.20.1.ebuild") "EAPI=8\n"
  git ["add", "."]
  git ["commit", "-q", "-m", "seed"]
  Env (tmp </> "smoke") tree overlay <$> newIORef [] <*> newIORef 0 >>= k

-- | Now is ten days after 'epoch'.
now0 :: UTCTime
now0 = addUTCTime (10 * 24 * 3600) epoch

cfgFor :: Env -> Fake -> PrefixImageConfig
cfgFor env fake =
  PrefixImageConfig
    { picRun = fakeRun fake,
      picRunId = "r1",
      picOwner = Owner 4242 (Just 100),
      picProbe = plenty,
      picCacheDir = eCache env,
      picUname = "x86_64",
      picGentooTree = eTree env,
      picGentooCommit = "c0ffee",
      picOverlay = eOverlay env,
      picOwnerUid = 1000,
      picNow = pure now0,
      picRefreshInterval = 30 * 24 * 3600,
      picPinCheckInterval = 3 * 24 * 3600,
      picUpstreamHead = do
        modifyIORef' (eRequests env) (+ 1)
        pure (Right (UpstreamCommit (bpCommit bootstrapPin) epoch)),
      picReset = False,
      picWarn = \w -> modifyIORef' (eWarns env) (++ [w]),
      picProgress = \_ -> pure ()
    }

-- | A sidecar matching this program and the recorded images, checked
-- recently (so no pin request is due).
current :: PrefixSidecar
current = sampleSidecar {psPinCheck = PinCheck (Just (addUTCTime (9 * 24 * 3600) epoch)) Nothing}

recorded :: [(String, String)]
recorded = [(prefixBootstrapTag, "sha256:boot"), (prefixImageTag, "sha256:ref")]

writeSide :: Env -> PrefixSidecar -> IO ()
writeSide env s = do
  createDirectoryIfMissing True (eCache env)
  BS.writeFile (prefixSidecarPath (eCache env)) (LBS.toStrict (encodePrefixSidecar s))

readSide :: Env -> IO PrefixSidecar
readSide env = BS.readFile (prefixSidecarPath (eCache env)) >>= either assertFailure pure . decodePrefixSidecar

testFirstBuild :: IO ()
testFirstBuild = withEnv $ \env -> do
  fake <- newFake []
  got <- ensurePrefixImage (cfgFor env fake)
  assertEq "bootstrapped" (Right PrefixBootstrapped) got
  assertEq "bootstrap then refresh" [prefixBootstrapTag, prefixImageTag] =<< builds fake
  side <- readSide env
  assertEq "pinned commit" (bpCommit bootstrapPin) (biCommit (psBootstrap side))
  assertEq "glibc" "2.43" (tcGlibc (psToolchain side))
  assertEq "toolchain key" "glibc-2.43-gcc16" (tcKey (psToolchain side))
  assertEq "refresh on the new bootstrap" (psBootstrapId side) (psRefreshBase side)
  assertEq "tree commit" "c0ffee" (psTreeCommit side)
  assertEq "sccache" (Just "0.20.1") (psSccacheOverlayVersion side)
  assertTrue "recipes kept" =<< doesFileExist (prefixRecipeDir (eCache env) </> "bootstrap.Dockerfile")
  assertTrue "refresh recipe kept" =<< doesFileExist (prefixRecipeDir (eCache env) </> "refresh.Dockerfile")
  assertTrue "patches in the context" =<< doesFileExist (prefixRecipeDir (eCache env) </> "bootstrap-context" </> "patches" </> "0008-rap-stage3-binpkgs-final-passes.patch")
  warns <- readIORef (eWarns env)
  assertTrue "hours warning" (any ("several hours" `T.isInfixOf`) warns)

testReuse :: IO ()
testReuse = withEnv $ \env -> do
  writeSide env current
  fake <- newFake recorded
  got <- ensurePrefixImage (cfgFor env fake)
  assertEq "reused" (Right PrefixReused) got
  assertEq "no build" [] =<< builds fake
  assertEq "no pin request within the interval" 0 =<< readIORef (eRequests env)

testTreeMoved :: IO ()
testTreeMoved = withEnv $ \env -> do
  writeSide env current {psTreeCommit = "older"}
  fake <- newFake recorded
  got <- ensurePrefixImage (cfgFor env fake) {picGentooCommit = "newer"}
  assertEq "reused" (Right PrefixReused) got
  assertEq "no build" [] =<< builds fake

testPinBumped :: IO ()
testPinBumped = withEnv $ \env -> do
  writeSide env current {psBootstrap = (psBootstrap current) {biCommit = "3ca65d1c2ddedd984f2c5b7a569769cbfc7f70f4"}}
  fake <- newFake recorded
  got <- ensurePrefixImage (cfgFor env fake)
  assertEq "bootstrapped" (Right PrefixBootstrapped) got
  assertEq "bootstrap then refresh" [prefixBootstrapTag, prefixImageTag] =<< builds fake

testReset :: IO ()
testReset = withEnv $ \env -> do
  writeSide env current
  fake <- newFake recorded
  got <- ensurePrefixImage (cfgFor env fake) {picReset = True}
  assertEq "bootstrapped" (Right PrefixBootstrapped) got
  assertEq "bootstrap then refresh" [prefixBootstrapTag, prefixImageTag] =<< builds fake
  calls <- readIORef (fCalls fake)
  assertTrue "the bootstrap ignores cached layers" (any (\c -> take 1 c == ["build"] && "--no-cache" `elem` c && prefixBootstrapTag `elem` c) calls)
  assertTrue "the refresh may reuse them" (not (any (\c -> take 1 c == ["build"] && "--no-cache" `elem` c && prefixImageTag `elem` c) calls))

testRefreshInterval :: IO ()
testRefreshInterval = withEnv $ \env -> do
  writeSide env current
  fake <- newFake recorded
  got <- ensurePrefixImage (cfgFor env fake) {picRefreshInterval = 7 * 24 * 3600}
  assertEq "refreshed" (Right PrefixRefreshed) got
  assertEq "refresh only" [prefixImageTag] =<< builds fake
  side <- readSide env
  assertEq "bootstrap kept" "sha256:boot" (psBootstrapId side)
  assertEq "refresh time is now" now0 (psRefreshedAt side)
  assertEq "current tree" "c0ffee" (psTreeCommit side)

testSccacheChange :: IO ()
testSccacheChange = withEnv $ \env -> do
  writeSide env current {psSccacheOverlayVersion = Just "0.20.0"}
  fake <- newFake recorded
  got <- ensurePrefixImage (cfgFor env fake)
  assertEq "refreshed" (Right PrefixRefreshed) got
  assertEq "refresh only" [prefixImageTag] =<< builds fake

testRefreshFails :: IO ()
testRefreshFails = withEnv $ \env -> do
  writeSide env current {psRefreshGenerator = "old-refresh"}
  fake0 <- newFake recorded
  let fake = fake0 {fRefreshOk = False}
  got <- ensurePrefixImage (cfgFor env fake)
  case got of
    Left err -> do
      assertTrue "names the refresh" ("refresh failed" `T.isInfixOf` err)
      assertTrue "suggests the reset" ("--reset-prefix-image" `T.isInfixOf` err)
    Right o -> assertFailure ("expected failure, got " <> show o)
  assertEq "no bootstrap" [prefixImageTag] =<< builds fake
  calls <- readIORef (fCalls fake)
  assertTrue "previous image not removed" (not (any ((== ["rmi"]) . take 1) calls))
  imgs <- readIORef (fImages fake)
  assertEq "previous image still there" (Just "sha256:ref") (Map.lookup prefixImageTag imgs)
  side <- readSide env
  assertEq "previous refresh recorded" "sha256:ref" (psRefreshId side)

testBootstrapHashMismatch :: IO ()
testBootstrapHashMismatch = withEnv $ \env -> do
  fake0 <- newFake []
  let fake = fake0 {fBootOk = False, fBootOutput = "bootstrap-prefix.sh: sha256 mismatch, expected 0687"}
  got <- ensurePrefixImage (cfgFor env fake)
  case got of
    Left err -> assertTrue "names the hash mismatch" ("pinned sha256" `T.isInfixOf` err)
    Right o -> assertFailure ("expected failure, got " <> show o)
  assertEq "no refresh" [prefixBootstrapTag] =<< builds fake

testUnsupportedArch :: IO ()
testUnsupportedArch = withEnv $ \env -> do
  fake <- newFake []
  got <- ensurePrefixImage (cfgFor env fake) {picUname = "riscv64"}
  case got of
    Left err -> assertTrue "names the arch" ("riscv64" `T.isInfixOf` err)
    Right o -> assertFailure ("expected failure, got " <> show o)
  assertEq "no build" [] =<< builds fake
  assertEq "no docker at all" [] =<< readIORef (fCalls fake)

testMissingProfile :: IO ()
testMissingProfile = withEnv $ \env -> do
  fake <- newFake []
  got <- ensurePrefixImage (cfgFor env fake) {picGentooTree = eTree env </> "nonexistent"}
  case got of
    Left err -> do
      assertTrue "names the arch" ("x86_64" `T.isInfixOf` err)
      assertTrue "names the profile" ("kernel-3.2+" `T.isInfixOf` err)
    Right o -> assertFailure ("expected failure, got " <> show o)
  assertEq "no build" [] =<< builds fake

testReplacedRemoved :: IO ()
testReplacedRemoved = withEnv $ \env -> do
  writeSide env current
  fake <- newFake recorded
  _ <- ensurePrefixImage (cfgFor env fake) {picReset = True}
  calls <- readIORef (fCalls fake)
  assertTrue "old bootstrap removed" (["rmi", "sha256:boot"] `elem` calls)
  assertTrue "old refresh removed" (["rmi", "sha256:ref"] `elem` calls)
  assertTrue "native image untouched" (not (any (\c -> take 1 c == ["rmi"] && any ("smoke:local" `isInfixOf`) c) calls))

------------------------------------------------------------------------
-- Stale pin

testStaleDecision :: IO ()
testStaleDecision = do
  let pin = bpCommit bootstrapPin
      day = 24 * 3600
  assertTrue "same commit" (isNothing (stalePinAfter pin now0 (UpstreamCommit pin epoch)))
  assertTrue "newer, quiet 14 days" (isJust (stalePinAfter pin (addUTCTime (14 * day) epoch) (UpstreamCommit "f27d934" epoch)))
  assertTrue "newer, 5 days" (isNothing (stalePinAfter pin (addUTCTime (5 * day) epoch) (UpstreamCommit "f27d934" epoch)))
  assertTrue "due when never checked" (pinCheckDue (3 * day) now0 (PinCheck Nothing Nothing))
  assertTrue "not due within the interval" (not (pinCheckDue (3 * day) now0 (PinCheck (Just (addUTCTime (-day) now0)) Nothing)))

testStaleRecorded :: IO ()
testStaleRecorded = withEnv $ \env -> do
  writeSide env sampleSidecar {psPinCheck = PinCheck (Just epoch) Nothing}
  fake <- newFake recorded
  let quiet = addUTCTime (-(5 * 24 * 3600)) epoch
      cfg = (cfgFor env fake) {picUpstreamHead = modifyIORef' (eRequests env) (+ 1) >> pure (Right (UpstreamCommit "f27d934aad49924c08af98c373f61b42ef0d1fd4" quiet))}
  got <- ensurePrefixImage cfg
  assertEq "reused" (Right PrefixReused) got
  assertEq "one request" 1 =<< readIORef (eRequests env)
  warns <- readIORef (eWarns env)
  assertTrue "warning names both commits" (any (\w -> "ef64407c55c0" `T.isInfixOf` w && "f27d934aad49" `T.isInfixOf` w) warns)
  side <- readSide env
  assertEq "recorded" (PinCheck (Just now0) (Just (StalePin "f27d934aad49924c08af98c373f61b42ef0d1fd4" quiet))) (psPinCheck side)

testStaleRepeats :: IO ()
testStaleRepeats = withEnv $ \env -> do
  writeSide env current {psPinCheck = PinCheck (Just (addUTCTime (9 * 24 * 3600) epoch)) (Just (StalePin "f27d934aad49924c08af98c373f61b42ef0d1fd4" epoch))}
  fake <- newFake recorded
  got <- ensurePrefixImage (cfgFor env fake)
  assertEq "reused" (Right PrefixReused) got
  assertEq "no request" 0 =<< readIORef (eRequests env)
  warns <- readIORef (eWarns env)
  assertTrue "warned" (any ("is stale" `T.isInfixOf`) warns)

testStaleRequestFails :: IO ()
testStaleRequestFails = withEnv $ \env -> do
  let before = PinCheck (Just epoch) Nothing
  writeSide env current {psPinCheck = before}
  fake <- newFake recorded
  got <- ensurePrefixImage (cfgFor env fake) {picUpstreamHead = pure (Left "connection refused")}
  assertEq "continues" (Right PrefixReused) got
  warns <- readIORef (eWarns env)
  assertTrue "warned" (any ("connection refused" `T.isInfixOf`) warns)
  side <- readSide env
  assertEq "check left due" before (psPinCheck side)

testStaleRecent :: IO ()
testStaleRecent = withEnv $ \env -> do
  writeSide env current {psPinCheck = PinCheck (Just epoch) Nothing}
  fake <- newFake recorded
  let recent = addUTCTime (5 * 24 * 3600) epoch
  _ <- ensurePrefixImage (cfgFor env fake) {picUpstreamHead = pure (Right (UpstreamCommit "f27d934aad49924c08af98c373f61b42ef0d1fd4" recent))}
  warns <- readIORef (eWarns env)
  assertTrue "not stale" (not (any ("is stale" `T.isInfixOf`) warns))
  side <- readSide env
  assertEq "checked, not stale" (PinCheck (Just now0) Nothing) (psPinCheck side)

testStaleToken :: IO ()
testStaleToken = do
  let body = "[{\"sha\":\"f27d934aad49924c08af98c373f61b42ef0d1fd4\",\"commit\":{\"committer\":{\"date\":\"2026-12-01T22:39:17Z\"}}}]"
  forM_ [(Nothing, False), (Just "github_pat_x", True)] $ \(token, expectAuth) -> do
    seen <- newIORef []
    latch <- newGitHubLatch
    let http req = do
          modifyIORef' seen (++ [requestHeaders req])
          pure (Right (fakeResponse 200 body))
    got <- githubUpstreamBootstrapHead latch http token
    assertEq "parsed" (Right (UpstreamCommit "f27d934aad49924c08af98c373f61b42ef0d1fd4" (UTCTime (fromGregorian 2026 12 1) (22 * 3600 + 39 * 60 + 17)))) got
    hdrs <- readIORef seen
    assertEq "authorization" expectAuth (any (any ((== "Authorization") . fst)) hdrs)

------------------------------------------------------------------------
-- Update prerequisites

testPrereqArch :: IO ()
testPrereqArch = withEnv $ \env -> do
  riscv <- prefixArchFor (eTree env) "riscv64"
  case gatePrerequisites "riscv64" [] (Right ()) riscv of
    Left err -> assertTrue "names the arch" ("riscv64" `T.isInfixOf` err && "prefix" `T.isInfixOf` err)
    Right () -> assertFailure "riscv64 has no centos:7 image"
  amd <- prefixArchFor (eTree env) "x86_64"
  assertEq "amd64 with its profile" (Right ()) (gatePrerequisites "x86_64" [] (Right ()) amd)
  noProfile <- prefixArchFor (eTree env </> "missing") "x86_64"
  assertTrue "tree without the profile" (either ("kernel-3.2+" `T.isInfixOf`) (const False) (gatePrerequisites "x86_64" [] (Right ()) noProfile))

testPrereqOrder :: IO ()
testPrereqOrder = do
  let unsupported = Left "the prefix smoke type does not support host architecture x" :: Either Text ()
  assertEq "definitions first" (Left "invalid smoke definitions: dev-util/x: no reason") (gatePrerequisites "x86_64" ["dev-util/x: no reason"] (Left "old docker") unsupported)
  assertEq "then the host preflight" (Left "old docker") (gatePrerequisites "x86_64" [] (Left "old docker") unsupported)
  assertEq "then the prefix architecture" unsupported (gatePrerequisites "x86_64" [] (Right ()) unsupported)

-- | Runs the prune line for real under @set -euo pipefail@: with only the
-- current key it must succeed (the 8.1 refresh failed there), and with
-- older keys it keeps the newest other one.
testPruneBinpkgKeys :: IO ()
testPruneBinpkgKeys = withSystemTempDirectory "om-prefix-prune" $ \tmp -> do
  let root = tmp </> "binpkgs"
      dir k = root </> k
      run key = do
        let script = "set -euo pipefail; " <> pruneBinpkgKeysLine (T.pack root) (T.pack (show (dir key))) <> "; echo done"
        readProcessWithExitCode "bash" ["-c", T.unpack script] ""
  createDirectoryIfMissing True (dir "glibc-2.43-gcc16")
  (code, out, err) <- run "glibc-2.43-gcc16"
  assertEq ("only the current key: " <> err) (ExitSuccess, "done\n") (code, out)
  forM_ ["glibc-2.41-gcc14", "glibc-2.42-gcc15"] $ \k -> do
    createDirectoryIfMissing True (dir k)
    callProcess "touch" ["-d", if k == "glibc-2.41-gcc14" then "2026-01-01" else "2026-06-01", dir k]
  (code2, _, err2) <- run "glibc-2.43-gcc16"
  assertEq ("older keys: " <> err2) ExitSuccess code2
  assertTrue "current kept" =<< doesDirectoryExist (dir "glibc-2.43-gcc16")
  assertTrue "newest other kept" =<< doesDirectoryExist (dir "glibc-2.42-gcc15")
  assertTrue "oldest pruned" . not =<< doesDirectoryExist (dir "glibc-2.41-gcc14")

------------------------------------------------------------------------
-- Durable build caches

testRecipeCacheSeed :: IO ()
testRecipeCacheSeed = do
  let seedBind = "--mount=type=bind,from=caches,target=" <> prefixCachesSeed
  assertTrue "bootstrap RUN binds the caches" (has bootstrapRun seedBind)
  assertTrue "refresh RUN binds the caches" (has (stage "refresh" refreshRecipe) seedBind)
  assertTrue "sccache stage does not" (not (has (stage "sccache" refreshRecipe) seedBind))
  let seeds name target = "if [ -d /mndz-seed/" <> name <> " ]; then cp -an /mndz-seed/" <> name <> "/. " <> target <> "/; fi"
      refreshScript = T.lines renderRefreshScript
  assertTrue "bootstrap seeds ccache" (has bootScript (seeds "ccache" "/mndz-ccache/cache"))
  assertTrue "bootstrap seeds binpkgs" (has bootScript (seeds "binpkgs" "/mndz-binpkgs"))
  assertTrue "seeded before the chown" (indexOf (seeds "binpkgs" "/mndz-binpkgs") bootScript < indexOf "chown -R \"${OWNER}:\" /mndz-ccache/cache /mndz-binpkgs" bootScript)
  assertTrue "refresh seeds binpkgs" (has refreshScript (seeds "binpkgs" "/mndz-binpkgs"))
  assertTrue "refresh does not seed ccache" (not (has refreshScript "/mndz-seed/ccache"))
  assertTrue "refresh seeds before its first emerge" (indexOf (seeds "binpkgs" "/mndz-binpkgs") refreshScript < indexOf "emerge_owner --oneshot" refreshScript)

testRecipeCacheExport :: IO ()
testRecipeCacheExport = do
  let both = T.lines (renderPrefixCachesExportDockerfile "sha256:abc" True)
      binOnly = T.lines (renderPrefixCachesExportDockerfile "sha256:abc" False)
  assertTrue "pinned base" (has both "FROM centos:7@sha256:abc AS export")
  assertTrue "nonce" (has both "ARG MNDZ_EXPORT" && has both "${MNDZ_EXPORT}")
  assertTrue "binpkgs copied" (has both "cp -a /mndz-binpkgs /out/binpkgs" && has binOnly "cp -a /mndz-binpkgs /out/binpkgs")
  assertTrue "ccache copied with ccache" (has both "cp -a /mndz-ccache/cache /out/ccache")
  assertTrue "no ccache without it" (not (has binOnly "ccache"))
  assertTrue "only the copy is exported" (has both "FROM scratch" && has both "COPY --from=export /out /")
  assertTrue "same cache ids as the builds" (has both "id=mndz-smoke-prefix-build-binpkgs" && has both "id=mndz-smoke-prefix-build-ccache")
  -- An evicted mount behind a cached build step is refilled, a live one is
  -- copied as is (so pruned keys stay pruned).
  assertTrue "binds the durable copy" (has both ("--mount=type=bind,from=caches,target=" <> prefixCachesSeed))
  assertTrue "refills only an empty binpkgs mount" (has both "{ [ -n \"$(ls -A /mndz-binpkgs)\" ] || if [ -d /mndz-seed/binpkgs ]; then cp -an /mndz-seed/binpkgs/. /mndz-binpkgs/; fi; }")
  assertTrue "refills only an empty ccache mount" (has both "{ [ -n \"$(ls -A /mndz-ccache/cache)\" ] || if [ -d /mndz-seed/ccache ]; then cp -an /mndz-seed/ccache/. /mndz-ccache/cache/; fi; }")
  assertTrue "refill before the copy" (indexOf "ls -A /mndz-binpkgs" both < indexOf "cp -a /mndz-binpkgs /out/binpkgs" both)

testCachesSaved :: IO ()
testCachesSaved = withEnv $ \env -> do
  fake <- newFake []
  got <- ensurePrefixImage (cfgFor env fake)
  assertEq "bootstrapped" (Right PrefixBootstrapped) got
  let cdir = prefixCachesDir (eCache env)
  calls <- readIORef (fCalls fake)
  let builtWithCaches tag = any (\c -> take 1 c == ["build"] && tag `elem` c && ("caches=" <> cdir) `elem` c) calls
  assertTrue "bootstrap gets the caches context" (builtWithCaches prefixBootstrapTag)
  assertTrue "refresh gets the caches context" (builtWithCaches prefixImageTag)
  assertEq "one export after each build" 2 . length =<< exports fake
  assertTrue "binpkgs saved" =<< doesFileExist (cdir </> "binpkgs" </> "glibc-2.43-gcc16" </> "Packages")
  assertTrue "ccache saved" =<< doesFileExist (cdir </> "ccache" </> "0" </> "stats")
  assertTrue "staging removed" . not =<< doesDirectoryExist (prefixRecipeDir (eCache env) </> "caches.new")
  warns <- readIORef (eWarns env)
  assertTrue ("no cache warning: " <> show warns) (not (any ("build cache" `T.isInfixOf`) warns))

testCachesEmptyExport :: IO ()
testCachesEmptyExport = withEnv $ \env -> do
  writeSide env current
  let cdir = prefixCachesDir (eCache env)
      old = cdir </> "binpkgs" </> "glibc-2.42-gcc15" </> "Packages"
  createDirectoryIfMissing True (takeDirectory old)
  writeFile old "kept"
  fake0 <- newFake recorded
  let fake = fake0 {fExport = Just [("binpkgs", [])]}
  got <- ensurePrefixImage (cfgFor env fake) {picRefreshInterval = 7 * 24 * 3600}
  assertEq "refreshed" (Right PrefixRefreshed) got
  assertTrue "previous copy kept" =<< doesFileExist old
  warns <- readIORef (eWarns env)
  assertTrue "warned" (any ("came back empty" `T.isInfixOf`) warns)

testCachesExportFails :: IO ()
testCachesExportFails = withEnv $ \env -> do
  writeSide env current
  let cdir = prefixCachesDir (eCache env)
      old = cdir </> "binpkgs" </> "glibc-2.43-gcc16" </> "Packages"
  createDirectoryIfMissing True (takeDirectory old)
  writeFile old "kept"
  fake0 <- newFake recorded
  let fake = fake0 {fExport = Nothing}
  got <- ensurePrefixImage (cfgFor env fake) {picRefreshInterval = 7 * 24 * 3600}
  assertEq "the refresh still succeeds" (Right PrefixRefreshed) got
  assertTrue "previous copy kept" =<< doesFileExist old
  warns <- readIORef (eWarns env)
  assertTrue "warned with the log" (any ("could not save the prefix build caches" `T.isInfixOf`) warns)

testBinds :: IO ()
testBinds = forM_ ["250", "1000"] $ \uid ->
  forM_ ["none", "go", "sccache"] $ \failAt -> do
    let script =
          T.unlines
            [ "set -eu",
              "id() { echo " <> uid <> "; }",
              "install() { :; }",
              "umount() { echo unmount \"$1\"; }",
              "bind() { echo \"$@\" >&3; case \"$*\" in */" <> failAt <> ") echo denied >&2; return 1;; esac; }",
              "exec 3>&1",
              T.replace "/root/mndz-mount" "bind" (prefixBindScript True)
            ]
    (code, out, err) <- readProcessWithExitCode "sh" ["-s"] (T.unpack script)
    assertEq err ExitSuccess code
    assertTrue "plain bind or idmap" ((if uid == "250" then "--bind" else "X-mount.idmap=b:250:1000:1 b:0:0:1") `isInfixOf` out)
    assertEq "unwind only successful first bind" (failAt == "sccache") ("unmount /var/cache/mndz-compile/go" `isInfixOf` out)
    assertTrue "reported outcome" ((if failAt == "none" then "mndz-cache-shared" else "mndz-cache-private denied") `isInfixOf` out)
    assertEq "always drop staging" "unmount /root/mndz-compile-shared" (last (lines out))
