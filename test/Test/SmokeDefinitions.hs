{-# LANGUAGE OverloadedStrings #-}

-- | Unit coverage for the per-package smoke definitions with a fake exec.
-- Shell workloads whose own logic decides the result also run for real
-- under the host's @sh@, against a scratch tree.
module Test.SmokeDefinitions (tests) where

import Control.Exception (finally)
import Control.Monad (forM_)
import Data.Aeson (Value, eitherDecodeStrict, withObject, (.:))
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Overlay.Version (parseEbuildVersion)
import Smoke.Check
  ( Check (..),
    CheckCtx (..),
    CheckIO (..),
    CheckResult (..),
    Command (..),
    Outcome (..),
    PrefixSupport (..),
    SmokeDef (..),
    Step (..),
    failedCheckNames,
    runChecks,
  )
import Smoke.Container (smokeDistDir)
import Smoke.Definitions (craftApps, definitionErrors, smokeDefinitions)
import System.Directory (createDirectory, createDirectoryIfMissing, doesFileExist, removeFile)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (createDevice, createSymbolicLink, setFileMode, socketMode, unionFileModes)
import System.Posix.Types (FileMode)
import System.Process (CreateProcess (..), callProcess, proc, readCreateProcessWithExitCode)
import Test.Assert (assertEq, assertTrue)
import Test.Support (installScript)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.Hardcoded (hardcodedPolicies)
import Update.Types (PackageKey (..))

tests :: TestTree
tests =
  testGroup
    "SmokeDefinitions"
    [ testCase "definitions cover exactly the hardcoded policies and the account packages" $
        assertEq
          "keys"
          (Set.fromList (Map.keys hardcodedPolicies) <> Set.fromList accountPackages)
          (Map.keysSet smokeDefinitions),
      testCase "account packages have no policy" $
        assertEq "with a policy" [] (filter (`Map.member` hardcodedPolicies) accountPackages),
      testCase "check names are unique within each definition" $
        assertEq
          "duplicates"
          []
          [ k
          | (k, d) <- Map.toList smokeDefinitions,
            let names = map ckName (NE.toList (sdChecks d)),
            length names /= length (Map.keys (Map.fromList [(n, ()) | n <- names]))
          ],
      testCase "only five checks declare network" $
        assertEq
          "networked"
          [ (PackageKey "dev-util/cargo-outdated", "outdated"),
            (PackageKey "dev-util/claude-code-bin", "key-current"),
            (PackageKey "dev-util/claude-desktop-bin", "window"),
            (PackageKey "dev-util/claude-desktop-bin", "setuid-sandbox"),
            (PackageKey "dev-util/claude-desktop-bin", "signed-index")
          ]
          [(k, ckName c) | (k, d) <- Map.toList smokeDefinitions, c <- NE.toList (sdChecks d), ckNetwork c],
      testCase "every prefix-unsupported declaration has a reason" $ do
        assertEq "no invalid definitions" [] definitionErrors
        assertEq
          "unsupported without a reason"
          []
          [k | (k, d) <- Map.toList smokeDefinitions, PrefixUnsupported r <- [sdPrefix d], T.null (T.strip r)],
      testCase "shell snippets resolve absolute paths through EPREFIX" testEprefixAudit,
      testCase "craft app: both commands run offline" testCraftApp,
      testCase "qlot: status 255 is accepted" testQlot,
      testCase "cargo-llvm-cov: bundled LLVM tools must run" testCargoLlvmCov,
      testCase "node-gyp: offline configure with the wrapper defaults" testNodeGyp,
      testCase "cargo-outdated: network check expects libc" testCargoOutdated,
      testCase "caddy-analyzer: JSON request count" testCaddyAnalyzer,
      testCase "autolith: independent offline installed checks" testAutolith,
      testCase "autolith: automatic recovery only before 0.72.0" testAutolithEarlier,
      testCase "bun-bin: runs the slotted binary" testBunBin,
      testCase "cmake-language-server: accepts testing pdm" $
        assertTrue "keywords" ("dev-python/pdm" `elem` sdAcceptKeywords (def cmakeServerKey)),
      testCase "cmake-language-server: four offline checks, natively and in a prefix" testCmakeServer,
      testCase "cmake-language-server: each check fails on its own" testCmakeServerFailures,
      testCase "cmake-language-server: session messages are framed by their length" testCmakeServerFrames,
      testCase "cmake-language-server: no-stray-bytecode searches the Python directories" testCmakeServerBytecodeReal,
      testCase "USE lines and check groups where Gentoo defaults fall short" testUseAndGroups,
      testCase "layout: every package named -bin has the check, and no other" testLayoutPackages,
      testCase "layout: a misplaced program fails only layout" testLayoutAlone,
      testCase "layout: packages that follow the rule pass" testLayoutPassesReal,
      testCase "layout: each rule names the path at fault" testLayoutFailuresReal,
      testCase "layout: at most five faults for one rule" testLayoutLimitReal,
      testCase "layout: a missing or empty record fails" testLayoutRecordReal,
      testCase "kiro-ide: first line is the PV" testKiroIde,
      testCase "kiro-ide: policy and fonts checks" testKiroIdeChecks,
      testCase "kiro-ide: the policy check reads the installed file" testKiroIdePolicy,
      testCase "kiro-ide: window names the step that was not reached" testKiroIdeWindowReal,
      testCase "grok-bot: every check passes, natively and in a prefix" testGrokBot,
      testCase "grok-bot: each check fails on its own" testGrokBotFailures,
      testCase "grok-bot: window names the step that was not reached" testGrokBotWindowReal,
      testCase "deno-bin: version, eval and update guards, with completions" testDenoBin,
      testCase "deno-bin: each check fails on its own" testDenoBinFailures,
      testCase "deno-bin: upgrade guard reads the installed mode" testDenoBinUpgradeGuardReal,
      testCase "kiro-cli-bin: runtime, V3 and prefix guard checks" testKiroCli,
      testCase "kiro-cli-bin: each check fails on its own" testKiroCliFailures,
      testCase "kiro-cli-bin: runtime checks need exactly one runtime directory" testKiroCliRuntimeReal,
      testCase "kiro-cli-bin: no-home finds a runtime extracted into home" testKiroCliNoHomeReal,
      testCase "kiro-cli-bin: v3-acp drives an ACP server through the FIFO" testKiroCliV3AcpReal,
      testCase "witen-warden: validate may fail overall but parts must be ok" testWarden,
      testCase "witen-warden: a profile that does not parse fails only its check" testWardenProfile,
      testCase "witen-warden: unsupported in prefix, with the reason" testWardenPrefix,
      testCase "acct-group: native group and prefix declaration" testAccountGroups,
      testCase "acct-user: the native account" testAccountUserNative,
      testCase "acct-user: the declaration in a prefix" testAccountUserPrefix,
      testCase "opencode: offline file search" testOpencode,
      testCase "ralph-tui: four offline checks, natively and in a prefix" testRalphTui,
      testCase "ralph-tui: each check fails on its own" testRalphTuiFailures,
      testCase "ralph-tui: tui reads the drawn screen, not the exit status" testRalphTuiScreenReal,
      testCase "sccache: version, help, and a cache check with C and Rust hits" testSccache,
      testCase "sccache: a missed second compile fails the cache check" testSccacheMiss,
      testCase "claude-code-bin: every check passes, natively and in a prefix" testClaudeCode,
      testCase "claude-code-bin: the doctor phrases are required" testClaudeCodeDoctor,
      testCase "claude-code-bin: a bundled Search: line fails" testClaudeCodeBundledSearch,
      testCase "claude-code-bin: loads fails on a host loader or a native wrapper directory" testClaudeCodeLoads,
      testCase "claude-code-bin: a key mismatch names the key package" testClaudeCodeKeyMismatch,
      testCase "anthropic key: a second primary key or another fingerprint fails" testAnthropicKey,
      testCase "claude-agent-acp: both sessions pass with the expected execve" testClaudeAgentAcp,
      testCase "claude-agent-acp: results without the expected execve fail" testClaudeAgentAcpNoExec,
      testCase "claude-agent-acp: acp-fallback fails when the trace executes usr/bin/claude" testClaudeAgentAcpFallback,
      testCase "claude-code-bin: key-current compares the download with the Manifest record" testClaudeKeyCurrentReal,
      testCase "claude-code-bin: update-guard finds a home install" testClaudeUpdateGuardReal,
      testCase "claude-code-bin: loads checks the wrapper, then traces the ELF in a prefix" testClaudeLoadsReal,
      testCase "claude-agent-acp: sessions drive the adapter and print the trace" testClaudeAcpReal,
      testCase "claude-desktop-bin: every check passes, natively and in a prefix" testClaudeDesktop,
      testCase "claude-desktop-bin: version, loads and fonts fail on their own" testClaudeDesktopFailures,
      testCase "claude-desktop-bin: window names the step that was not reached" testClaudeDesktopWindowReal,
      testCase "desktop apps: setuid-sandbox needs a running helper" testSetuidSandboxReal,
      testCase "desktop apps: apparmor-profile checks the path, then the syntax" testApparmorProfileReal,
      testCase "claude-desktop-bin: cowork names the part that is missing" testClaudeDesktopCoworkReal,
      testCase "claude-desktop-bin: signed-index names the file that does not match" testClaudeDesktopSignedReal
    ]

def :: Text -> SmokeDef
def k = case Map.lookup (PackageKey k) smokeDefinitions of
  Just d -> d
  Nothing -> error ("no definition for " <> T.unpack k)

ctxFor :: Text -> Text -> CheckCtx
ctxFor k pv = CheckCtx {ccKey = PackageKey k, ccVersion = parseEbuildVersion pv, ccPv = pv, ccEprefix = ""}

-- | The same ebuild in a prefix run.
prefixCtxFor :: Text -> Text -> CheckCtx
prefixCtxFor k pv = (ctxFor k pv) {ccEprefix = prefixRoot}

prefixRoot :: Text
prefixRoot = "/home/prefix/gentoo"

-- | Run a definition against a fake exec; returns results, commands with
-- limits, and network events.
runDef :: Text -> Text -> (Command -> Outcome) -> IO ([CheckResult], [(Int, [Text])], [Text])
runDef k pv = runDefIn (ctxFor k pv)

-- | 'runDef' for a given run context, native or prefix.
runDefIn :: CheckCtx -> (Command -> Outcome) -> IO ([CheckResult], [(Int, [Text])], [Text])
runDefIn ctx respond = do
  cmds <- newIORef []
  net <- newIORef []
  let cio =
        CheckIO
          { cioExec = \limit cmd -> do
              modifyIORef' cmds (++ [(limit, cmdArgv cmd)])
              modifyIORef' net (++ ["exec"])
              pure (respond cmd),
            cioNetwork = \up -> do
              modifyIORef' net (++ [if up then "attach" else "detach"])
              pure (Right ())
          }
  rs <- runChecks cio ctx (sdChecks (def k))
  (,,) rs <$> readIORef cmds <*> readIORef net
  where
    PackageKey k = ccKey ctx

ok :: Text -> Outcome
ok o = Outcome 0 o ""

testCraftApp :: IO ()
testCraftApp = do
  assertEq "13 apps" 13 (length craftApps)
  (rs, cmds, net) <- runDef "media-gfx/photocraft" "0.1.1" $ \cmd -> ok (T.unwords (take 1 (cmdArgv cmd)) <> " 0.1.1")
  assertEq "passes" [] (failedCheckNames rs)
  assertEq "both commands" [["photocraft", "--version"], ["photocraft-cli", "--version"]] (map snd cmds)
  assertTrue "offline" ("attach" `notElem` net)

testQlot :: IO ()
testQlot = do
  (rs, _, _) <- runDef "dev-lisp/qlot" "1.8.4" (\_ -> Outcome 255 "Qlot 1.8.4\n" "")
  assertEq "255 accepted" [] (failedCheckNames rs)
  (rs', _, _) <- runDef "dev-lisp/qlot" "1.8.4" (\_ -> Outcome 1 "Qlot 1.8.4\n" "")
  assertEq "1 rejected" ["version"] (failedCheckNames rs')

testCargoLlvmCov :: IO ()
testCargoLlvmCov = do
  let respond measured markers cmd = case cmdArgv cmd of
        ["cargo", "llvm-cov", "--version"] -> ok "cargo-llvm-cov 0.9.2"
        "ls" : _ -> ok markers
        args
          | any ("llvm-cov-bundled" `T.isInfixOf`) args -> measured
          | otherwise -> ok ""
      run measured markers = runDef "dev-util/cargo-llvm-cov" "0.9.2" (respond measured markers)
      both = "llvm-cov\nllvm-profdata\n"
  (rs, cmds, net) <- run (ok "") both
  assertEq "passes" [] (failedCheckNames rs)
  assertEq "three checks" ["version", "coverage", "bundled-tools"] (map crName rs)
  assertTrue "offline" ("attach" `notElem` net)
  assertTrue
    "measures with the simulated compiler and both variables unset"
    (any (any ("env -u LLVM_COV -u LLVM_PROFDATA RUSTC=\"$d/rustc\" cargo llvm-cov" `T.isInfixOf`) . snd) cmds)
  (failed, _, _) <- run (Outcome 1 "" "error: failed to find llvm-tools-preview") both
  assertEq "failed measurement fails only bundled-tools" ["bundled-tools"] (failedCheckNames failed)
  forM_ ["", "llvm-cov\n", "llvm-profdata\n"] $ \markers -> do
    (missing, _, _) <- run (ok "") markers
    assertEq "missing marker fails only bundled-tools" ["bundled-tools"] (failedCheckNames missing)

testNodeGyp :: IO ()
testNodeGyp = do
  let respond configured listing cmd = case cmdArgv cmd of
        ["node-gyp", "--version"] -> ok "v13.1.0"
        "ls" : _ -> listing
        args
          | any ("node-gyp configure" `T.isInfixOf`) args -> configured
          | otherwise -> ok ""
      run configured listing = runDef "dev-build/node-gyp" "13.1.0" (respond configured listing)
      generated = ok "Makefile\naddon.target.mk\nbinding.Makefile\nconfig.gypi\n"
  (rs, cmds, net) <- run (ok "gyp info ok") generated
  assertEq "passes" [] (failedCheckNames rs)
  assertEq "two checks" ["version", "configure"] (map crName rs)
  assertTrue "offline" ("attach" `notElem` net)
  assertTrue "not networked" (not (any ckNetwork (sdChecks (def "dev-build/node-gyp"))))
  assertTrue
    "configures with the wrapper's variables unset"
    (any (any ("env -u npm_config_nodedir -u npm_config_python -u PYTHON node-gyp configure" `T.isInfixOf`) . snd) cmds)
  assertTrue "configure runs under a 300 s limit" ((300, ["ls", "/home/smoke/node-gyp-configure/build"]) `elem` cmds)
  (failed, _, _) <- run (Outcome 1 "" "gyp ERR! configure error") generated
  assertEq "failed configure fails only configure" ["configure"] (failedCheckNames failed)
  forM_ [ok "Makefile\n", Outcome 2 "" "ls: cannot access"] $ \listing -> do
    (missing, _, _) <- run (ok "gyp info ok") listing
    assertEq "missing config.gypi fails only configure" ["configure"] (failedCheckNames missing)

testCargoOutdated :: IO ()
testCargoOutdated = do
  let respond cmd
        | "outdated --version" `T.isInfixOf` T.unwords (cmdArgv cmd) = ok "cargo-outdated 0.19.0"
        | "cargo outdated" `T.isInfixOf` T.unwords (cmdArgv cmd) = ok "Name  Project  Compat\nlibc  0.1.12   ---"
        | otherwise = ok ""
  (rs, cmds, net) <- runDef "dev-util/cargo-outdated" "0.19.0" respond
  assertEq "passes" [] (failedCheckNames rs)
  assertTrue "throwaway crate depends on libc 0.1" (any (any ("libc = \"0.1\"" `T.isInfixOf`) . snd) cmds)
  assertTrue "temporary CARGO_HOME" (any (any ("CARGO_HOME=/home/smoke/cargo-home" `T.isInfixOf`) . snd) cmds)
  assertEq "attached around the network check only" ["exec", "exec", "attach", "exec", "exec", "exec", "detach"] net
  (rs', _, _) <- runDef "dev-util/cargo-outdated" "0.19.0" $ \cmd ->
    if "cd demo" `T.isInfixOf` T.unwords (cmdArgv cmd) then ok "All dependencies are up to date" else respond cmd
  assertEq "libc missing fails" ["outdated"] (failedCheckNames rs')

testCaddyAnalyzer :: IO ()
testCaddyAnalyzer = do
  let respond n cmd
        | cmdArgv cmd == ["caddy-analyze", "--no-auto-download", "-f", "json", "access.log"] =
            Outcome 0 ("{\"total_requests\": " <> n <> ", \"parse_errors\": 0}") "warning: geoip: no GeoIP mmdb file found"
        | otherwise = ok "caddy-analyze version 0.8.1 caddy-analyze"
  (rs, cmds, _) <- runDef "net-analyzer/caddy-analyzer" "0.8.1" (respond "3")
  assertEq "passes" [] (failedCheckNames rs)
  assertTrue "writes the synthetic log" (any (any ("> access.log" `T.isInfixOf`) . snd) cmds)
  (rs', _, _) <- runDef "net-analyzer/caddy-analyzer" "0.8.1" (respond "2")
  assertEq "wrong count fails" ["analyze"] (failedCheckNames rs')

testAutolith :: IO ()
testAutolith = do
  let respond cmd = case reverse (cmdArgv cmd) of
        "--version" : _ -> ok "autolith version 0.72.2"
        "active" : _ -> ok "(:SBCL-GENERATIONS-IMAGE-PROBE :VERSION 1)"
        "recovery" : _ -> ok "(:RECOVERY-PROBE :VERSION 2)"
        "runtime-data" : _ -> ok "0.72.2"
        "forced-failure" : _ ->
          Outcome 86 "" "Injected active execution failure (86)\nRun autolith --pristine to start a pristine session.\n"
        "explicit-recovery" : _ ->
          Outcome 0 "autolith version 0.72.2\nPristine checkout at abc" "Starting clean committed source abc."
        "registry" : _ -> ok "Default registry and installed search worker OK"
        "lodes" : _ -> ok "Lodes OK"
        ["/usr/share/autolith/script/bootstrap"] -> Outcome 1 "" "Re-emerge dev-util/autolith"
        _ -> ok ""
  (rs, cmds, net) <- runDef "dev-util/autolith" "0.72.2" respond
  assertEq "passes" [] (failedCheckNames rs)
  assertTrue "offline" ("attach" `notElem` net)
  assertEq "one command per check" 12 (length cmds)
  (failed, _, _) <- runDef "dev-util/autolith" "0.72.2" $ \cmd ->
    case reverse (cmdArgv cmd) of
      "active" : _ -> ok "no probe record"
      "explicit-recovery" : _ -> ok "autolith version 0.72.2"
      _ -> respond cmd
  assertEq "missing probe and recovery evidence fail independently" ["active", "explicit-recovery"] (failedCheckNames failed)
  (autoRecovers, _, _) <- runDef "dev-util/autolith" "0.72.2" $ \cmd ->
    case reverse (cmdArgv cmd) of
      "forced-failure" : _ ->
        Outcome 0 "autolith version 0.72.2" "Injected active execution failure (86)\nStarting clean committed source abc."
      _ -> respond cmd
  assertEq "failure that auto-recovers fails only forced-failure" ["forced-failure"] (failedCheckNames autoRecovers)
  (noRecovery, _, _) <- runDef "dev-util/autolith" "0.72.2" $ \cmd ->
    case reverse (cmdArgv cmd) of
      "explicit-recovery" : _ -> Outcome 0 "autolith version 0.72.2" ""
      _ -> respond cmd
  assertEq "recovery without output fails only explicit-recovery" ["explicit-recovery"] (failedCheckNames noRecovery)
  (inactiveLode, _, _) <- runDef "dev-util/autolith" "0.72.2" $ \cmd ->
    case reverse (cmdArgv cmd) of
      "lodes" : _ -> Outcome 1 "LODE smoke-lode active" "Lode autolith-lsp is not active"
      _ -> respond cmd
  assertEq "inactive lode fails only lodes" ["lodes"] (failedCheckNames inactiveLode)

-- | A version before 0.72.0 recovers from a forced failure on its own, and the
-- same check is held to that contract only for such versions.
testAutolithEarlier :: IO ()
testAutolithEarlier = do
  let respond cmd = case reverse (cmdArgv cmd) of
        "--version" : _ -> ok "autolith version 0.71.1"
        "active" : _ -> ok "(:SBCL-GENERATIONS-IMAGE-PROBE :VERSION 1)"
        "recovery" : _ -> ok "(:RECOVERY-PROBE :VERSION 2)"
        "runtime-data" : _ -> ok "0.71.1"
        "forced-failure" : _ ->
          Outcome 0 "autolith version 0.71.1\nPristine checkout at abc" "Active Autolith exited with status 86.\nStarting clean committed source abc."
        "explicit-recovery" : _ ->
          Outcome 0 "autolith version 0.71.1\nPristine checkout at abc" "Starting clean committed source abc."
        "registry" : _ -> ok "Default registry and installed search worker OK"
        "lodes" : _ -> ok "Lodes OK"
        ["/usr/share/autolith/script/bootstrap"] -> Outcome 1 "" "Re-emerge dev-util/autolith"
        _ -> ok ""
  (rs, _, _) <- runDef "dev-util/autolith" "0.71.1" respond
  assertEq "automatic recovery passes before 0.72.0" [] (failedCheckNames rs)
  (stops, _, _) <- runDef "dev-util/autolith" "0.71.1" $ \cmd ->
    case reverse (cmdArgv cmd) of
      "forced-failure" : _ -> Outcome 86 "" "Injected active execution failure (86)\nRun autolith --pristine to start a pristine session.\n"
      _ -> respond cmd
  assertEq "no automatic recovery fails before 0.72.0" ["forced-failure"] (failedCheckNames stops)
  (limit, _, _) <- runDef "dev-util/autolith" "0.72.0" $ \cmd ->
    case reverse (cmdArgv cmd) of
      "forced-failure" : _ -> Outcome 0 "autolith version 0.72.0\nPristine checkout at abc" "Active Autolith exited with status 86.\nStarting clean committed source abc."
      "--version" : _ -> ok "autolith version 0.72.0"
      "runtime-data" : _ -> ok "0.72.0"
      "explicit-recovery" : _ -> Outcome 0 "autolith version 0.72.0\nPristine checkout at abc" "Starting clean committed source abc."
      _ -> respond cmd
  assertEq "automatic recovery fails from 0.72.0" ["forced-failure"] (failedCheckNames limit)

testLayoutPackages :: IO ()
testLayoutPackages = do
  let prebuilt = ["dev-lang/bun-bin", "dev-lang/deno-bin", "dev-util/claude-code-bin", "dev-util/claude-desktop-bin", "dev-util/grok-bot-bin", "dev-util/grok-build-bin", "dev-util/kiro-cli-bin", "dev-util/kiro-ide-bin", "net-analyzer/witen-warden-bin"]
      names d = map ckName (NE.toList (sdChecks d))
  assertEq "with the check" prebuilt [k | (PackageKey k, d) <- Map.toList smokeDefinitions, "layout" `elem` names d]
  assertEq "named -bin" prebuilt [k | PackageKey k <- Map.keys smokeDefinitions, "-bin" `T.isSuffixOf` k]
  forM_ prebuilt $ \k -> do
    assertEq (T.unpack k <> " runs it last") "layout" (last (names (def k)))
    assertTrue (T.unpack k <> " runs it offline") (not (ckNetwork (checkNamed k "layout")))

testLayoutAlone :: IO ()
testLayoutAlone = do
  let k = "dev-lang/deno-bin"
      fault = Outcome 1 "" "program file outside usr/bin and the folders under usr/lib, usr/libexec and opt: /usr/share/deno/deno\n"
  forM_ [ctxFor k "2.9.8", prefixCtxFor k "2.9.8"] $ \ctx -> do
    let healthy = denoRespond (ok "2.9.8\n") (ok "1\n") (ok (modeFor ctx <> "\n"))
    (rs, _, _) <- runDefIn ctx (\cmd -> if isLayout (cmdArgv cmd) then fault else healthy cmd)
    assertEq "only layout fails" ["layout"] (failedCheckNames rs)
    assertTrue "the reason names the program" (any ("/usr/share/deno/deno" `T.isInfixOf`) [why | r <- rs, Just why <- [crFailure r]])

-- | One file of a stand-in package, by its path under the root.
data Installed
  = -- | An ELF file.
    Program FilePath
  | -- | An executable script, which can name the root.
    Script FilePath (FilePath -> String)
  | -- | A file without the execute bit.
    Plain FilePath
  | -- | A link and its target.
    Link FilePath FilePath
  | -- | An empty directory.
    Folder FilePath

-- | Install a stand-in package under a root and record it as Portage does.
-- The version has a revision, which is part of the record's path.
installStandIn :: FilePath -> [Installed] -> IO ()
installStandIn root files = do
  entries <- mapM install files
  writeRecord root (unlines entries)
  where
    install = \case
      Program path -> do
        place path $ \file -> BS.writeFile file "\DELELF\STX\SOH\SOH\NUL" >> setFileMode file 0o755
        pure (obj path)
      Script path body -> do
        place path (\file -> installScript file (body root))
        pure (obj path)
      Plain path -> do
        place path (`writeFile` "data\n")
        pure (obj path)
      Link path target -> do
        place path (createSymbolicLink target)
        pure ("sym " <> root </> path <> " -> " <> target <> " 1798021860")
      Folder path -> do
        createDirectoryIfMissing True (root </> path)
        pure ("dir " <> root </> path)
    place path create = do
      createDirectoryIfMissing True (takeDirectory (root </> path))
      create (root </> path)
    obj path = "obj " <> root </> path <> " d02ccf9c146dfc20f5ce4cce9f243c8e 1798021860"

layoutKey :: Text
layoutKey = "dev-lang/deno-bin"

layoutContexts :: [CheckCtx]
layoutContexts = [ctxFor layoutKey "2.9.8-r1", prefixCtxFor layoutKey "2.9.8-r1"]

writeRecord :: FilePath -> String -> IO ()
writeRecord root content = do
  let record = root </> layoutRecord
  createDirectoryIfMissing True (takeDirectory record)
  writeFile record content

layoutRecord :: FilePath
layoutRecord = "var/db/pkg/dev-lang/deno-bin-2.9.8-r1/CONTENTS"

-- | The real script's faults, in each run type, for a tree that the action
-- prepares. An empty list means that the check passed.
layoutFaults :: (FilePath -> IO ()) -> (FilePath -> [Text] -> IO ()) -> IO ()
layoutFaults prepare judge = withScratch $ \root -> do
  prepare root
  forM_ layoutContexts $ \ctx -> do
    r <- realCheck root ctx layoutKey "layout"
    let faults = filter (not . T.null) (drop 1 (dropWhile (/= "--- stderr") (T.lines (crLog r))))
    assertEq ("the check fails exactly when it prints a fault: " <> show faults) (not (null faults)) (isJust (crFailure r))
    judge root faults

-- | A script that starts the program at a path under the root.
starts :: FilePath -> FilePath -> String
starts path root = "#!/bin/sh\nexport A=1\nexec \"" <> root </> path <> "\" \"$@\"\n"

-- | An app in a folder under @opt@, without its command.
appIn :: FilePath -> [Installed]
appIn folder = [Program (folder </> "foo"), Program (folder </> "libffmpeg.so"), Plain (folder </> "resources/app data.pak")]

testLayoutPassesReal :: IO ()
testLayoutPassesReal =
  forM_
    [ ("a single program", [Program "usr/bin/foo", Folder "usr/share/doc/foo", Plain "usr/share/doc/foo/README"]),
      ("a second name for it", [Program "usr/bin/bun-1.5.0", Link "usr/bin/bun" "bun-1.5.0", Link "usr/bin/bunx" "bun-1.5.0"]),
      ("a program with a folder under usr/lib", [Program "usr/bin/foo", Program "usr/lib/foo/1.0-ab/node", Plain "usr/lib/foo/1.0-ab/tui.js"]),
      ("a program with a folder under usr/libexec", [Program "usr/bin/foo", Program "usr/libexec/foo/prepare", Program "usr/libexec/foo/smoke", Plain "usr/lib/systemd/system/foo.service"]),
      ("an app in opt", Link "usr/bin/foo" "../../opt/foo/foo" : Link "usr/share/foo/foo" "../../../opt/foo/foo" : appIn "opt/foo"),
      ("an app in opt with a script of its own", Link "usr/bin/foo" "../../opt/foo/bin/foo" : Script "opt/foo/bin/foo" (const "#!/bin/sh\n") : appIn "opt/foo"),
      ("a prefix script for a single program", [Script "usr/bin/foo" (starts "usr/libexec/foo-bin/foo"), Program "usr/libexec/foo-bin/foo"]),
      ("a prefix script for an app in opt", Script "usr/bin/foo" (starts "opt/foo/foo") : appIn "opt/foo"),
      ("no program file", [Script "usr/bin/foo" (starts "usr/share/foo/foo.jar"), Plain "usr/share/foo/foo.jar"])
    ]
    $ \(label, files) -> layoutFaults (`installStandIn` files) (\_ faults -> assertEq label [] faults)

testLayoutFailuresReal :: IO ()
testLayoutFailuresReal = do
  let misplaced = "program file outside usr/bin and the folders under usr/lib, usr/libexec and opt: "
      inUsr = "program file in usr, although the package has others in opt: "
      folders = "program files in more than one folder: "
      lone = "opt folder with fewer than two files, but a single program belongs in usr/bin: "
      character = "opt folder with a character in its name that is not a letter, digit, '.', '_', '+' or '-': "
      unnamed = "opt folder without a command of its name in usr/bin: "
      broken = "command that leads to no executable file: "
      astray = "script that does not name the folder with the package's program files: "
      command = Program "usr/bin/foo"
      app = Link "usr/bin/foo" "../../opt/foo/foo" : appIn "opt/foo"
      wrapped script = Script "usr/bin/foo" script : appIn "opt/foo"
  forM_
    [ -- Rule 2: every program file has an allowed place.
      ("a program under usr/share", [Link "usr/bin/foo" "../share/foo/foo", Program "usr/share/foo/foo"], [(misplaced, "usr/share/foo/foo")]),
      ("a program in a folder under usr/bin", [command, Program "usr/bin/foo.d/helper"], [(misplaced, "usr/bin/foo.d/helper")]),
      ("a library under usr/lib64", [command, Program "usr/lib64/foo/libfoo.so"], [(misplaced, "usr/lib64/foo/libfoo.so")]),
      ("a library directly in usr/lib", [command, Program "usr/lib/libfoo.so"], [(misplaced, "usr/lib/libfoo.so")]),
      ("a program directly in opt", [command, Program "opt/helper"], [(misplaced, "opt/helper")]),
      ("a path with spaces", [command, Program "usr/share/Foo Bar/foo  2"], [(misplaced, "usr/share/Foo Bar/foo  2")]),
      -- Rule 3: one folder, and none beside an app in opt.
      ("two folders in usr", [command, Program "usr/lib/foo/a", Program "usr/libexec/foo/b"], [(folders, "usr/lib/foo"), (folders, "usr/libexec/foo")]),
      ("an app in opt with a program in usr/bin", app <> [Program "usr/bin/foo-helper"], [(inUsr, "usr/bin/foo-helper")]),
      ("an app in opt with a folder in usr", app <> [Program "usr/lib/foo/node"], [(inUsr, "usr/lib/foo/node")]),
      ("two apps in opt", app <> [Link "usr/bin/bar" "../../opt/bar/foo"] <> appIn "opt/bar", [(folders, "opt/foo"), (folders, "opt/bar")]),
      -- Rule 4: a folder in opt is needed and named after its command.
      ("a lone program in opt", [Link "usr/bin/foo" "../../opt/foo/foo", Program "opt/foo/foo"], [(lone, "opt/foo")]),
      ("a lone program with a second name in opt", [Link "usr/bin/foo" "../../opt/foo/foo", Program "opt/foo/foo", Link "opt/foo/bar" "foo"], [(lone, "opt/foo")]),
      ("a program in opt/bin", [Link "usr/bin/foo" "../../opt/bin/foo", Program "opt/bin/foo"], [(lone, "opt/bin"), (unnamed, "opt/bin")]),
      ("an empty folder in opt", [command, Folder "opt/foo"], [(lone, "opt/foo")]),
      ("a folder with a space", Link "usr/bin/Foo Bar" "../../opt/Foo Bar/foo" : appIn "opt/Foo Bar", [(character, "opt/Foo Bar")]),
      ("a folder with a letter outside ASCII", Link "usr/bin/fo\246" "../../opt/fo\246/foo" : appIn "opt/fo\246", [(character, "opt/fo\246")]),
      ("a folder named otherwise", Link "usr/bin/foo" "../../opt/foo-desktop-bin/foo" : appIn "opt/foo-desktop-bin", [(unnamed, "opt/foo-desktop-bin")]),
      -- Rule 5: links lead to a file that can be executed.
      ("a broken link", app <> [Link "usr/bin/bar" "../../opt/foo/bar"], [(broken, "usr/bin/bar")]),
      ("a link to a file without the execute bit", app <> [Link "usr/bin/bar" "../../opt/foo/resources/app data.pak"], [(broken, "usr/bin/bar")]),
      ("a link to a folder", app <> [Link "usr/bin/bar" "../../opt/foo"], [(broken, "usr/bin/bar")]),
      -- Rule 6: scripts name the folder that holds the program files.
      ("a script for something else", wrapped (starts "usr/share/foo/foo"), [(astray, "usr/bin/foo")]),
      ("a script for a folder with a longer name", wrapped (starts "opt/foobar/foo"), [(astray, "usr/bin/foo")]),
      -- Rule 7: there is a command.
      ("no command", [Program "usr/lib/foo/foo", Script "usr/sbin/foo" (starts "usr/lib/foo/foo")], [("no command in ", "usr/bin")])
    ]
    $ \(label, files, expected) ->
      layoutFaults (`installStandIn` files) $ \root faults ->
        assertEq label [text <> T.pack (root </> path) | (text, path) <- expected] faults
  -- A program that can be run but not read still counts as a program.
  layoutFaults
    (\root -> installStandIn root [command, Program "usr/share/foo/helper"] >> setFileMode (root </> "usr/share/foo/helper") 0o111)
    (\root faults -> assertEq "an unreadable program" [misplaced <> T.pack (root </> "usr/share/foo/helper")] faults)
  -- A record without the prefix's root, as from an ebuild that ignores it.
  withScratch $ \host -> layoutFaults
    ( \root -> do
        installStandIn host [Program "usr/bin/foo"]
        writeRecord root =<< readFile (host </> layoutRecord)
    )
    $ \root faults ->
      assertEq
        "a program outside the prefix"
        [misplaced <> T.pack (host </> "usr/bin/foo"), "no command in " <> T.pack (root </> "usr/bin")]
        faults

testLayoutLimitReal :: IO ()
testLayoutLimitReal = do
  let stray n = "usr/share/foo/lib" <> show n <> ".so"
      links = [Link ("usr/bin/gone" <> show n) "nowhere" | n <- [1 .. 6 :: Int]]
  layoutFaults (`installStandIn` (Program "usr/bin/foo" : map (Program . stray) [1 .. 7 :: Int] <> links)) $ \root faults -> do
    let at path = T.pack (root </> path)
        naming path = length (filter (at path `T.isSuffixOf`) faults)
    assertEq "the first five programs" [1, 1, 1, 1, 1, 0, 0] (map (naming . stray) [1 .. 7 :: Int])
    assertEq "the first five links, counted on their own" [1, 1, 1, 1, 1, 0] [naming ("usr/bin/gone" <> show n) | n <- [1 .. 6 :: Int]]
    assertEq "the totals" ["7 faults of one kind, the first 5 are:", "6 faults of one kind, the first 5 are:"] (filter ("faults of one kind" `T.isInfixOf`) faults)
    assertEq "no other line" 12 (length faults)

testLayoutRecordReal :: IO ()
testLayoutRecordReal = do
  let noRecord root = assertEq "names the record" ["no record of installed files: " <> T.pack (root </> layoutRecord)]
      installed root = installStandIn root [Program "usr/bin/foo"]
  layoutFaults (\root -> installed root >> removeFile (root </> layoutRecord)) noRecord
  layoutFaults (\root -> installed root >> writeRecord root "") noRecord

testKiroIde :: IO ()
testKiroIde = do
  let ctx = ctxFor kiroIdeKey "1.4.178"
      respond version = kiroRespond ctx version (ok (policyOpen "/etc/kiro/policy.json" "26")) displayMissing
  (rs, _, _) <- runDefIn ctx (respond "1.4.178\n5cce6a0\nx64")
  assertEq "passes" [] (failedCheckNames rs)
  (rs', _, _) <- runDefIn ctx (respond "Kiro 1.4.178\n")
  assertEq "first line must equal PV" ["version"] (failedCheckNames rs')

kiroIdeKey :: Text
kiroIdeKey = "dev-util/kiro-ide-bin"

-- | Fake Kiro: the version output, the policy check's printed trace lines,
-- and the headless start.
kiroRespond :: CheckCtx -> Text -> Outcome -> Outcome -> Command -> Outcome
kiroRespond ctx version policy fonts cmd = case cmdArgv cmd of
  ["kiro", "--version"] -> ok version
  ["kiro", "--verbose"] -> fonts
  ["sh", "-c", script]
    | "strace" `T.isInfixOf` script -> policy
    | Just o <- desktopAppRespond ctx script -> o
    | "Xvfb" `T.isInfixOf` script -> ok "window ok\nlink ok\n"
  _ -> ok ""

-- | One strace line for an open of @path@ with @result@.
policyOpen :: Text -> Text -> Text
policyOpen path result = "openat(AT_FDCWD, \"" <> path <> "\", O_RDONLY|O_CLOEXEC) = " <> result

-- | Chromium's report when it starts without a display, after font setup.
displayMissing :: Outcome
displayMissing =
  Outcome 0 "" "[1214/101010.123456:ERROR:ui/ozone/platform/x11/ozone_platform_x11.cc:257] Missing X server or $DISPLAY\n"

-- | The same report preceded by bundled fontconfig's failure.
fontconfigError :: Outcome
fontconfigError =
  displayMissing {oStderr = "Fontconfig error: Cannot load default config file: File not found\n" <> oStderr displayMissing}

testKiroIdeChecks :: IO ()
testKiroIdeChecks = do
  let d = def kiroIdeKey
      checks = NE.toList (sdChecks d)
      policyFor ctx = ok (policyOpen (ccEprefix ctx <> "/etc/kiro/policy.json") "26")
      respond ctx = kiroRespond ctx "1.6.8\n" (policyFor ctx)
  assertEq "checks" ["version", "policy", "fonts", "window", "setuid-sandbox", "apparmor-profile", "layout"] (map ckName checks)
  assertTrue "offline" (not (any ckNetwork checks))
  noEnvPairs kiroIdeKey
  assertEq "a trace and a virtual display" ["dev-debug/strace", "x11-base/xorg-server"] (sdExtraAtoms d)
  forM_ [ctxFor, prefixCtxFor] $ \ctxOf -> do
    let ctx = ctxOf kiroIdeKey "1.6.8"
        run = runDefIn ctx . respond ctx
        failing needle outcome =
          failedCheckNames . fst3
            <$> runDefIn ctx (\cmd -> if needle `T.isInfixOf` T.unwords (cmdArgv cmd) then outcome else respond ctx displayMissing cmd)
    (rs, cmds, net) <- run displayMissing
    assertEq "passes" [] (failedCheckNames rs)
    assertTrue "offline run" ("attach" `notElem` net)
    let scripts = concatMap snd cmds
    assertTrue
      "traces the CLI's file calls one file per thread"
      (any ("strace -f -ff -qq -e trace=%file -e signal=none -o \"$d/t\" kiro --list-extensions" `T.isInfixOf`) scripts)
    assertTrue "headless start" ((60, ["kiro", "--verbose"]) `elem` cmds)
    assertTrue "no command turns the app's sandbox off" (not (any ("--no-sandbox" `T.isInfixOf`) scripts))
    assertTrue "any exit status" . null . failedCheckNames . fst3 =<< run displayMissing {oExit = 1}
    (fontErr, _, _) <- run fontconfigError
    assertEq "fontconfig error fails only fonts" ["fonts"] (failedCheckNames fontErr)
    (early, _, _) <- run (Outcome 1 "" "Error: something else\n")
    assertEq "stop before the display check fails only fonts" ["fonts"] (failedCheckNames early)
    assertEq "no link fails only window" ["window"] =<< failing "handleProtocolUrl" (Outcome 1 "window ok\n" "")
    assertEq "no helper fails only setuid-sandbox" ["setuid-sandbox"] =<< failing "/chrome-sandbox" (Outcome 1 "" "")
    assertEq "a profile error fails only its check" ["apparmor-profile"] =<< failing "/etc/apparmor.d/" (Outcome 1 "" "AppArmor parser error")

testKiroIdeWindowReal :: IO ()
testKiroIdeWindowReal = withScratch $ \root -> do
  desktopFakes root $
    displayFakes
      <> [ gioFake,
           ( "bin/kiro",
             -- The app prints its environment, as the real one does.
             secondStart
               "kiro"
               [ "echo '[main] a second instance wants to open a window' >> \"$d/app\"",
                 "case \"$*\" in *kiro://*) cat \"$EPREFIX/link.log\" >> \"$d/app\" ;; esac"
               ]
               <> [ "env",
                    "[ ! -e \"$EPREFIX/app.exits\" ] || { echo 'no usable sandbox' >&2; exit 1; }",
                    "cat \"$EPREFIX/app.log\"",
                    "exec tail -f /dev/null"
                  ]
           )
         ]
  let native = ctxFor kiroIdeKey "1.6.8"
      prefix = native {ccEprefix = T.pack root}
      app = writeFile (root </> "app.log") . unlines
      link = writeFile (root </> "link.log") . unlines
      entry = writeFile (root </> "entry")
  app ["[main] window reported ready (id: 1)"]
  link ["[main] URLHandlerChannel#handleProtocolUrl(): kiro://smoke/"]
  entry "kiro --open-url %U"
  forM_ [native, prefix] $ \ctx ->
    assertEq "passes" Nothing =<< realFailure root ctx kiroIdeKey "window"
  started <- readFile (root </> "started")
  assertEq
    "both options and the sandbox, and only the entry gives the app the link"
    (concat (replicate 2 ["kiro --verbose --disable-dev-shm-usage", "gio open kiro://smoke/", "kiro --open-url kiro://smoke/"]))
    (lines started)
  link ["[main] URLHandlerChannel#handleProtocolUrl(): file:///"]
  failsNaming root prefix "window" ["not ok: link", "handleProtocolUrl(): kiro://smoke/", "within 15 seconds"]
  link []
  failsWithoutLink root [native, prefix] "kiro %F" "handleProtocolUrl(): kiro://smoke/"
  app []
  failsNaming root native "window" ["not ok: window, link", "window reported ready", "within 90 seconds"]
  writeFile (root </> "app.exits") ""
  failsNaming root native "window" ["not ok: window, link", "the app exited", "no usable sandbox"]

testKiroIdePolicy :: IO ()
testKiroIdePolicy = do
  let prefixed = prefixRoot <> "/etc/kiro/policy.json"
      native = policyRun (ctxFor kiroIdeKey "1.6.8")
      prefix = policyRun (prefixCtxFor kiroIdeKey "1.6.8")
      policyRun ctx policy = runDefIn ctx (kiroRespond ctx "1.6.8\n" policy displayMissing)
      failed run policy = failedCheckNames . fst3 <$> run policy
  assertEq "native reads /etc/kiro" [] =<< failed native (ok (policyOpen "/etc/kiro/policy.json" "26"))
  assertEq "prefix reads the prefix's policy" [] =<< failed prefix (ok (policyOpen prefixed "26"))
  assertEq "prefix reads the host's policy" ["policy"] =<< failed prefix (ok (policyOpen "/etc/kiro/policy.json" "26"))
  let alsoTraced extra = ok (T.unlines [policyOpen prefixed "24", extra])
      managedSettings = policyOpen "/etc/kiro/managed-settings.json" "-1 ENOENT (No such file or directory)"
  assertEq "prefix may try the host's managed settings" [] =<< failed prefix (alsoTraced managedSettings)
  assertEq "native may try the managed settings" [] =<< failed native (ok (T.unlines [policyOpen "/etc/kiro/policy.json" "24", managedSettings]))
  forM_
    [ "access(\"/etc/kiro/sandbox.json\", R_OK) = -1 ENOENT (No such file or directory)",
      "statx(AT_FDCWD, \"/etc/kiro/\", AT_STATX_SYNC_AS_STAT, STATX_ALL, 0x7ffd) = -1 ENOENT (No such file or directory)",
      "renameat2(AT_FDCWD, \"/etc/kiro/managed-settings.json\", AT_FDCWD, \"/etc/kiro/old.json\", 0) = -1 ENOENT (No such file or directory)"
    ]
    $ \extra -> assertEq ("prefix names another host path: " <> T.unpack extra) ["policy"] =<< failed prefix (alsoTraced extra)
  forM_ [(native, "/etc/kiro/policy.json"), (prefix, prefixed)] $ \(run, path) -> do
    assertEq "missing file" ["policy"] =<< failed run (ok (policyOpen path "-1 ENOENT (No such file or directory)"))
    assertEq "non-zero exit" ["policy"] =<< failed run (Outcome 1 (policyOpen path "26") "")
    assertEq "no trace" ["policy"] =<< failed run (ok "")

grokBotKey :: Text
grokBotKey = "dev-util/grok-bot-bin"

-- | Fake grok-bot, with the outcome of the loader trace.
grokBotRespond :: Outcome -> CheckCtx -> Command -> Outcome
grokBotRespond loads ctx cmd = case cmdArgv cmd of
  ["grok-bot", "--version"] -> displayMissing {oExit = 1}
  ["sh", "-c", script]
    | "LD_TRACE_LOADED_OBJECTS" `T.isInfixOf` script -> loads
    | Just o <- desktopAppRespond ctx script -> o
    | "Xvfb" `T.isInfixOf` script -> ok "window ok\nlink ok\n"
  _ -> ok ""

-- | Expected outcomes of the checks that every desktop app has.
desktopAppRespond :: CheckCtx -> Text -> Maybe Outcome
desktopAppRespond ctx script
  | "/chrome-sandbox" `T.isInfixOf` script = Just (ok (if T.null (ccEprefix ctx) then "window ok\nhelper ok\n" else "4755\n"))
  | "/etc/apparmor.d/" `T.isInfixOf` script = Just (ok "")
  | otherwise = Nothing

-- | Whether a command is the @layout@ check's, by the record that it reads.
isLayout :: [Text] -> Bool
isLayout = any ("${EPREFIX}/var/db/pkg/" `T.isInfixOf`)

cleanTrace :: Outcome
cleanTrace =
  ok
    ( T.unlines
        [ "\tlinux-vdso.so.1 (0x00007ffd5c5f2000)",
          "\tlibgtk-3.so.0 => /home/prefix/gentoo/usr/lib64/libgtk-3.so.0 (0x00007f0c1a000000)",
          "\tlibc.so.6 => /home/prefix/gentoo/lib64/libc.so.6 (0x00007f0c19c00000)"
        ]
    )

testGrokBot :: IO ()
testGrokBot = do
  let checks = NE.toList (sdChecks (def grokBotKey))
  assertEq "checks" ["loads", "fonts", "window", "setuid-sandbox", "apparmor-profile", "layout"] (map ckName checks)
  assertTrue "offline" (not (any ckNetwork checks))
  noEnvPairs grokBotKey
  forM_ [ctxFor, prefixCtxFor] $ \ctxOf -> do
    let ctx = ctxOf grokBotKey "1.6.0"
    (rs, cmds, net) <- runDefIn ctx (grokBotRespond cleanTrace ctx)
    assertEq "passes" [] (failedCheckNames rs)
    assertTrue "offline run" ("attach" `notElem` net)
    assertTrue "headless start runs the command" ((60, ["grok-bot", "--version"]) `elem` cmds)
    let scripts = concatMap snd cmds
    assertTrue
      "loads traces the ELF through $EPREFIX"
      (any ("LD_TRACE_LOADED_OBJECTS=1 \"${EPREFIX}/opt/grok-bot/grok-bot\"" `T.isInfixOf`) scripts)
    assertTrue "no command turns the app's sandbox off" (not (any ("--no-sandbox" `T.isInfixOf`) scripts))

testGrokBotFailures :: IO ()
testGrokBotFailures = do
  let prefix = prefixCtxFor grokBotKey "1.6.0"
      native = ctxFor grokBotKey "1.6.0"
      loading trace = failedCheckNames . fst3 <$> runDefIn prefix (grokBotRespond trace prefix)
      failing ctx needle outcome =
        failedCheckNames . fst3
          <$> runDefIn ctx (\cmd -> if needle `T.isInfixOf` T.unwords (cmdArgv cmd) then outcome else grokBotRespond cleanTrace ctx cmd)
      hostLoader =
        T.unlines
          [ "/lib64/libc.so.6: version `GLIBC_2.25' not found (required by /home/prefix/gentoo/opt/grok-bot/grok-bot)",
            "\tlibc.so.6 => /lib64/libc.so.6 (0x00007f0c19c00000)"
          ]
  assertEq "missing symbol version fails only loads" ["loads"] =<< loading (ok hostLoader)
  assertEq "missing library fails only loads" ["loads"] =<< loading (ok "\tlibgtk-3.so.0 => not found\n")
  assertEq "loader error status fails only loads" ["loads"] =<< loading (Outcome 127 "" "")
  forM_ [native, prefix] $ \ctx -> do
    assertEq "fontconfig error fails only fonts" ["fonts"] =<< failing ctx "grok-bot --version" fontconfigError
    assertEq "no display report fails only fonts" ["fonts"] =<< failing ctx "grok-bot --version" (Outcome 1 "" "Trace/breakpoint trap\n")
    assertEq "no link fails only window" ["window"] =<< failing ctx "origin=second-instance" (Outcome 1 "window ok\n" "")
    assertEq "a profile error fails only its check" ["apparmor-profile"] =<< failing ctx "/etc/apparmor.d/" (Outcome 1 "" "AppArmor parser error")
  assertEq "no helper fails only setuid-sandbox" ["setuid-sandbox"] =<< failing native "/chrome-sandbox" (Outcome 1 "window ok\n" "")
  assertEq "a helper without setuid fails only setuid-sandbox" ["setuid-sandbox"] =<< failing prefix "/chrome-sandbox" (ok "755\n")

-- | Stand-ins for the X server, which reports its display, and for the D-Bus
-- session, whose services print to the same output, not always whole lines.
displayFakes :: [(FilePath, [String])]
displayFakes =
  [ ("bin/Xvfb", ["echo 7 >&3", "exec tail -f /dev/null"]),
    ("bin/dbus-run-session", ["shift", "printf \"display $DISPLAY\"", "exec \"$@\""])
  ]

-- | A stand-in for GLib's launcher. It runs the command of the installed
-- entry, @$EPREFIX/entry@, with the link in place of @%U@. @%F@ carries only
-- files, so it drops the link. Without an entry it fails as the real one
-- does.
gioFake :: (FilePath, [String])
gioFake =
  ( "bin/gio",
    [ "echo \"gio $*\" >> \"$EPREFIX/started\"",
      "[ -e \"$EPREFIX/entry\" ] || { echo \"gio: $2: Operation not supported\" >&2; exit 2; }",
      "link=$2",
      "set --",
      "for word in $(cat \"$EPREFIX/entry\"); do",
      "  case \"$word\" in",
      "    %U) set -- \"$@\" \"$link\" ;;",
      "    %F) ;;",
      "    *) set -- \"$@\" \"$word\" ;;",
      "  esac",
      "done",
      "\"$@\"",
      "exit 0"
    ]
  )

-- | The start of a stand-in app: record the start. When the app runs
-- already, report a second start with these commands and end.
secondStart :: String -> [String] -> [String]
secondStart name report =
  ["echo \"" <> name <> " $*\" >> \"$EPREFIX/started\"", "if [ -e \"$d/running\" ]; then"]
    <> map ("  " <>) report
    <> ["  exit 0", "fi", "echo $$ > \"$d/running\""]

testGrokBotWindowReal :: IO ()
testGrokBotWindowReal = withScratch $ \root -> do
  desktopFakes root $
    displayFakes
      <> [ gioFake,
           ("bin/xwininfo", ["cat \"$HOME/windows\""]),
           ( "bin/grok-bot",
             secondStart
               "grok-bot"
               [ "echo '[sand] second-instance: focusing the window' >> \"$d/app\"",
                 "case \"$*\" in *grokbot://*) cat \"$EPREFIX/link.log\" >> \"$d/app\" ;; esac"
               ]
               <> [ "[ ! -e \"$EPREFIX/app.exits\" ] || { echo 'no usable sandbox' >&2; exit 1; }",
                    "cp \"$EPREFIX/windows\" \"$HOME/windows\"",
                    "exec tail -f /dev/null"
                  ]
           )
         ]
  let native = ctxFor grokBotKey "1.6.0"
      prefix = native {ccEprefix = T.pack root}
      windows = writeFile (root </> "windows") . unlines
      link = writeFile (root </> "link.log") . unlines
      entry = writeFile (root </> "entry")
      other = "     0x400001 \"grok-bot\": (\"grok-bot\" \"Grok-bot\")  10x10+10+10  +10+10"
      window = "     0x200003 \"Grok Bot\": (\"grok-bot\" \"grok-bot\")  1040x760+120+20  +120+20"
      received = "[sand] deep-link: rejected reason=authority origin=second-instance"
  windows [other, window]
  link [received]
  entry "grok-bot -- %U"
  forM_ [native, prefix] $ \ctx ->
    assertEq "passes" Nothing =<< realFailure root ctx grokBotKey "window"
  started <- readFile (root </> "started")
  assertEq
    "only the entry gives the app the link"
    (concat (replicate 2 ["grok-bot ", "gio open grokbot://", "grok-bot -- grokbot://"]))
    (lines started)
  link ["[sand] deep-link: rejected reason=authority origin=argv"]
  failsNaming root prefix "window" ["not ok: link", "origin=second-instance"]
  link [received]
  failsWithoutLink root [native, prefix] "grok-bot -- %F" "origin=second-instance"
  windows [other]
  failsNaming root native "window" ["not ok: window, link", "Grok Bot", "within 90 seconds"]
  writeFile (root </> "app.exits") ""
  failsNaming root native "window" ["not ok: window, link", "the app exited", "no usable sandbox"]

-- | @window@ fails and names the link step when the entry drops the link,
-- so that the app reports only a second start, and when no entry handles it.
failsWithoutLink :: FilePath -> [CheckCtx] -> String -> Text -> IO ()
failsWithoutLink root ctxs dropping message =
  forM_ ctxs $ \ctx -> do
    writeFile (root </> "entry") dropping
    failsNaming root ctx "window" ["not ok: link", message, "within 15 seconds"]
    removeFile (root </> "entry")
    failsNaming root ctx "window" ["not ok: link", "the launcher exited 2", "Operation not supported"]

-- | The desktop apps, with the name of their command and directory.
desktopApps :: [(Text, FilePath)]
desktopApps = [(grokBotKey, "grok-bot"), (desktopKey, "claude-desktop"), (kiroIdeKey, "kiro")]

testSetuidSandboxReal :: IO ()
testSetuidSandboxReal =
  forM_ desktopApps $ \(key, name) -> withScratch $ \root -> do
    desktopFakes root $
      displayFakes
        <> [ ("bin/ps", ["cat \"$EPREFIX/processes\""]),
             ("bin/xwininfo", ["cat \"$HOME/windows\""]),
             -- Each app's window shows in the way that its check looks for.
             ( "bin" </> name,
               [ "echo \"$*\" >> \"$EPREFIX/started\"",
                 "[ ! -e \"$EPREFIX/app.exits\" ] || { echo 'the helper is not configured correctly' >&2; exit 1; }",
                 "mkdir -p \"$XDG_CONFIG_HOME/Claude/logs\"",
                 "echo 'main window shown 894 ms after launch' > \"$XDG_CONFIG_HOME/Claude/logs/main.log\"",
                 "echo '     0x200003 \"Grok Bot\": (\"grok-bot\" \"grok-bot\")' > \"$HOME/windows\"",
                 "echo '[main] window reported ready (id: 1)'",
                 "exec tail -f /dev/null"
               ]
             )
           ]
    let native = ctxFor key "1.6.0"
        prefix = native {ccEprefix = T.pack root}
        helper = root </> "opt" </> name </> "chrome-sandbox"
        processes = writeFile (root </> "processes") . unlines
        search = ["COMMAND", "sh -c ps -eo args | grep -q \"^$0 \" " <> helper, "grep -q ^" <> helper <> " "]
        fails ctx = failsNaming root ctx "setuid-sandbox"
        setMode mode = setFileMode helper (mode :: FileMode)
    createDirectoryIfMissing True (takeDirectory helper)
    writeFile helper ""
    -- A prefix run reads the mode and starts nothing.
    setMode 0o4755
    assertEq "a setuid helper passes in a prefix" Nothing =<< realFailure root prefix key "setuid-sandbox"
    setMode 0o755
    fails prefix ["\"755\"", "\"4755\""]
    assertTrue "a prefix run starts no app" . not =<< doesFileExist (root </> "started")
    -- A native run looks for the window and the helper's process.
    processes (search <> [helper <> " " <> root </> "opt" </> name </> name <> " --type=zygote"])
    assertEq "a running helper passes" Nothing =<< realFailure root native key "setuid-sandbox"
    started <- readFile (root </> "started")
    assertTrue "user namespaces are off" ("--disable-namespace-sandbox" `T.isInfixOf` T.pack started)
    assertTrue "the sandbox is on" (not ("--no-sandbox" `T.isInfixOf` T.pack started))
    processes search
    fails native ["not ok: helper", "a process of " <> T.pack helper]
    writeFile (root </> "app.exits") ""
    fails native ["not ok: window, helper", "the app exited", "the helper is not configured correctly"]

testApparmorProfileReal :: IO ()
testApparmorProfileReal =
  forM_ desktopApps $ \(key, name) -> withScratch $ \root -> do
    desktopFakes
      root
      [ ( "bin/apparmor_parser",
          [ "echo \"$*\" >> \"$EPREFIX/parsed\"",
            "[ ! -e \"$EPREFIX/broken\" ] || { echo 'AppArmor parser error at line 5: syntax error' >&2; exit 1; }"
          ]
        ),
        ("opt" </> name </> name, ["exit 0"])
      ]
    let native = ctxFor key "1.6.0"
        prefix = native {ccEprefix = T.pack root}
        app = root </> "opt" </> name </> name
        profile = root </> "etc/apparmor.d" </> name
        attach line = writeFile profile (unlines ["abi <abi/4.0>,", line, "  userns,", "}"])
        fails ctx = failsNaming root ctx "apparmor-profile"
        passes what ctx = assertEq what Nothing =<< realFailure root ctx key "apparmor-profile"
    createDirectoryIfMissing True (takeDirectory profile)
    attach ("profile \"" <> name <> "\" \"" <> app <> "\" flags=(unconfined) {")
    writeFile (root </> "broken") ""
    passes "a prefix run passes" prefix
    assertTrue "a prefix run does not parse" . not =<< doesFileExist (root </> "parsed")
    fails native ["AppArmor parser error"]
    removeFile (root </> "broken")
    attach ("profile " <> name <> " \"" <> app <> "\" flags=(unconfined) {")
    passes "a native run passes" native
    parsed <- readFile (root </> "parsed")
    assertEq "parses without the kernel and the cache" (replicate 2 ("-Q -K " <> profile)) (lines parsed)
    forM_ [native, prefix] $ \ctx -> do
      attach ("profile " <> name <> " \"/opt/Other App/app\" flags=(unconfined) {")
      fails ctx ["attaches to '/opt/Other App/app'"]
      attach ("profile " <> name <> " \"" <> app <> "\" flags=(unconfined) {")
      setFileMode app 0o644
      fails ctx [T.pack app, "not an installed executable"]
      setFileMode app 0o755

fst3 :: (a, b, c) -> a
fst3 (a, _, _) = a

-- | The named check of a package's definition.
checkNamed :: Text -> Text -> Check
checkNamed k name = case [c | c <- NE.toList (sdChecks (def k)), ckName c == name] of
  c : _ -> c
  [] -> error ("no check " <> T.unpack name <> " for " <> T.unpack k)

-- | Every step of the definition, in a native and a prefix run, sets no
-- environment pairs: a prefix run's env.d values would override them.
noEnvPairs :: Text -> IO ()
noEnvPairs k =
  forM_ [ctxFor k "1.0.0", prefixCtxFor k "1.0.0"] $ \ctx ->
    assertEq
      (T.unpack k <> " environment pairs")
      []
      [(ckName c, cmdEnv cmd) | c <- NE.toList (sdChecks (def k)), s <- NE.toList (ckSteps c), let cmd = stCommand s ctx, not (null (cmdEnv cmd))]

-- | Fake deno: the version, @eval@, @printenv@ and @stat@ outcomes.
denoRespond :: Outcome -> Outcome -> Outcome -> Command -> Outcome
denoRespond eval updateCheck guard cmd = case cmdArgv cmd of
  ["deno", "--version"] -> ok "deno 2.9.8 (stable, release, x86_64-unknown-linux-gnu)\nv8 14.6\ntypescript 5.9.2"
  ["deno", "eval", _] -> eval
  ["sh", "-c", script]
    | "printenv" `T.isInfixOf` script -> updateCheck
    | "stat" `T.isInfixOf` script -> guard
  _ -> ok ""

-- | Mode the upgrade guard and the runtime lock expect for the run type.
modeFor :: CheckCtx -> Text
modeFor ctx = if T.null (ccEprefix ctx) then "755" else "555"

testDenoBin :: IO ()
testDenoBin = do
  let k = "dev-lang/deno-bin"
      d = def k
  assertEq "checks" ["version", "eval", "update-check", "upgrade-guard", "layout"] (map ckName (NE.toList (sdChecks d)))
  assertTrue "offline" (not (any ckNetwork (sdChecks d)))
  assertEq "completions build" ["dev-lang/deno-bin bash-completion"] (sdPackageUse d)
  noEnvPairs k
  forM_ [ctxFor k "2.9.8", prefixCtxFor k "2.9.8"] $ \ctx -> do
    (rs, cmds, net) <- runDefIn ctx (denoRespond (ok "2.9.8\n") (ok "1\n") (ok (modeFor ctx <> "\n")))
    assertEq ("passes with EPREFIX=" <> T.unpack (ccEprefix ctx)) [] (failedCheckNames rs)
    assertTrue "offline run" ("attach" `notElem` net)
    assertTrue "evaluates the version" ((60, ["deno", "eval", "console.log(Deno.version.deno)"]) `elem` cmds)
    assertTrue
      "stats the binary through $EPREFIX"
      (any (any ("stat -c %a \"${EPREFIX}/usr/bin/deno\"" `T.isInfixOf`) . snd) cmds)

testDenoBinFailures :: IO ()
testDenoBinFailures = do
  let k = "dev-lang/deno-bin"
      failed ctx eval updateCheck guard = failedCheckNames . fst3 <$> runDefIn ctx (denoRespond eval updateCheck guard)
  forM_ [ctxFor k "2.9.8", prefixCtxFor k "2.9.8"] $ \ctx -> do
    let mode = ok (modeFor ctx <> "\n")
    assertEq "another version fails only eval" ["eval"] =<< failed ctx (ok "2.9.7\n") (ok "1\n") mode
    assertEq "eval error fails only eval" ["eval"] =<< failed ctx (Outcome 1 "2.9.8\n" "error: Uncaught") (ok "1\n") mode
    assertEq "unset variable fails only update-check" ["update-check"] =<< failed ctx (ok "2.9.8\n") (Outcome 1 "" "") mode
    assertEq "another value fails only update-check" ["update-check"] =<< failed ctx (ok "2.9.8\n") (ok "0\n") mode
    assertEq "stat error fails only upgrade-guard" ["upgrade-guard"] =<< failed ctx (ok "2.9.8\n") (ok "1\n") (Outcome 1 "" "stat: cannot statx")
  assertEq "writable in a prefix fails" ["upgrade-guard"] =<< failed (prefixCtxFor k "2.9.8") (ok "2.9.8\n") (ok "1\n") (ok "755\n")
  assertEq "read-only natively fails" ["upgrade-guard"] =<< failed (ctxFor k "2.9.8") (ok "2.9.8\n") (ok "1\n") (ok "555\n")

-- | The guard's own script, run for real against a scratch @EPREFIX@.
testDenoBinUpgradeGuardReal :: IO ()
testDenoBinUpgradeGuardReal = do
  let k = "dev-lang/deno-bin"
      guardWith mode = withScratch $ \root -> do
        forM_ mode $ \m -> do
          createDirectoryIfMissing True (root </> "usr/bin")
          installScript (root </> "usr/bin/deno") "#!/bin/sh\n"
          setFileMode (root </> "usr/bin/deno") m
        (,) <$> realFailure root (ctxFor k "2.9.8") k "upgrade-guard" <*> realFailure root (prefixCtxFor k "2.9.8") k "upgrade-guard"
  (native555, prefix555) <- guardWith (Just 0o555)
  assertEq "0555 passes in a prefix" Nothing prefix555
  assertTrue "0555 fails natively" (isJust native555)
  (native755, prefix755) <- guardWith (Just 0o755)
  assertEq "0755 passes natively" Nothing native755
  assertTrue "0755 fails in a prefix" (isJust prefix755)
  (nativeMissing, prefixMissing) <- guardWith Nothing
  assertTrue "a missing binary fails both" (isJust nativeMissing && isJust prefixMissing)

-- | Outcomes of a fake kiro-cli, one per check after @version@.
data KiroFake = KiroFake
  { kfLoads :: Outcome,
    kfAcp :: Outcome,
    kfHome :: Outcome,
    kfAutoUpdate :: Outcome,
    kfLock :: Outcome
  }

-- | A fake whose every check passes in the given run type.
kiroPasses :: CheckCtx -> KiroFake
kiroPasses ctx =
  KiroFake
    { kfLoads = cleanTrace,
      kfAcp = Outcome 143 acpReplies "kiro-cli exited 143 after 14s\n",
      kfHome = ok "",
      kfAutoUpdate = if T.null (ccEprefix ctx) then Outcome 1 "" "" else ok "1\n",
      kfLock = ok (T.unlines (replicate 2 (modeFor ctx)))
    }

acpReplies :: Text
acpReplies =
  T.unlines
    [ "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1,\"agentCapabilities\":{}}}",
      "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"s-1\"}}"
    ]

kiroCliRespond :: KiroFake -> Command -> Outcome
kiroCliRespond f cmd = case cmdArgv cmd of
  ["kiro-cli", "--version"] -> ok "kiro-cli 3.8.1\n"
  ["sh", "-c", script]
    | "LD_TRACE_LOADED_OBJECTS" `T.isInfixOf` script -> kfLoads f
    | "--agent-engine v3" `T.isInfixOf` script -> kfAcp f
    | ".local/share/kiro-cli" `T.isInfixOf` script -> kfHome f
    | "printenv KIRO_NO_AUTO_UPDATE" `T.isInfixOf` script -> kfAutoUpdate f
    | "stat -c %a" `T.isInfixOf` script -> kfLock f
  _ -> ok ""

testKiroCli :: IO ()
testKiroCli = do
  let k = "dev-util/kiro-cli-bin"
      d = def k
      checks = NE.toList (sdChecks d)
  assertEq
    "checks"
    ["version", "runtime-loads", "v3-acp", "no-home", "auto-update", "runtime-lock", "layout"]
    (map ckName checks)
  assertTrue "offline" (not (any ckNetwork checks))
  assertEq "v3-acp limit" [120] [ckTimeout c | c <- checks, ckName c == "v3-acp"]
  assertTrue "other checks keep the default limit" (all ((== 60) . ckTimeout) [c | c <- checks, ckName c /= "v3-acp"])
  noEnvPairs k
  let acpScripts =
        [ script
        | s <- NE.toList (ckSteps (checkNamed k "v3-acp")),
          script <- drop 2 (cmdArgv (stCommand s (ctxFor k "3.8.1")))
        ]
      keyValues script = map (T.takeWhile (`notElem` (" \t\n;\"'" :: String))) (drop 1 (T.splitOn "KIRO_API_KEY=" script))
  assertTrue "v3-acp turns auto-update off inside the script" (any ("KIRO_NO_AUTO_UPDATE=1" `T.isInfixOf`) acpScripts)
  assertEq "v3-acp sets only the placeholder key" ["smoke-placeholder"] (concatMap keyValues acpScripts)
  assertTrue "v3-acp starts the V3 engine" (any ("kiro-cli acp --agent-engine v3" `T.isInfixOf`) acpScripts)
  forM_ [ctxFor k "3.8.1", prefixCtxFor k "3.8.1"] $ \ctx -> do
    (rs, _, net) <- runDefIn ctx (kiroCliRespond (kiroPasses ctx))
    assertEq ("passes with EPREFIX=" <> T.unpack (ccEprefix ctx)) [] (failedCheckNames rs)
    assertTrue "offline run" ("attach" `notElem` net)

testKiroCliFailures :: IO ()
testKiroCliFailures = do
  let k = "dev-util/kiro-cli-bin"
      native = ctxFor k "3.8.1"
      prefix = prefixCtxFor k "3.8.1"
      failed ctx edit = failedCheckNames . fst3 <$> runDefIn ctx (kiroCliRespond (edit (kiroPasses ctx)))
      hostLoader =
        T.unlines
          [ "/lib64/libc.so.6: version `GLIBC_2.28' not found (required by /home/prefix/gentoo/usr/lib/kiro-cli/3.8.1-0a1b/node)",
            "\tlibc.so.6 => /lib64/libc.so.6 (0x00007f0c19c00000)"
          ]
  forM_ [native, prefix] $ \ctx -> do
    assertEq "missing symbol version fails only runtime-loads" ["runtime-loads"] =<< failed ctx (\f -> f {kfLoads = ok hostLoader})
    assertEq "missing library fails only runtime-loads" ["runtime-loads"] =<< failed ctx (\f -> f {kfLoads = ok "\tlibstdc++.so.6 => not found\n"})
    assertEq "no runtime directory fails only runtime-loads" ["runtime-loads"] =<< failed ctx (\f -> f {kfLoads = Outcome 1 "" "expected one runtime directory, found: *-*/\n"})
    forM_ [0, 1, 143] $ \code ->
      assertEq ("both results pass with exit " <> show code) [] =<< failed ctx (\f -> f {kfAcp = (kfAcp f) {oExit = code}})
    let withoutSession = T.unlines (take 1 (T.lines acpReplies)) <> "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32603}}\n"
    assertEq "no session/new result fails only v3-acp" ["v3-acp"] =<< failed ctx (\f -> f {kfAcp = Outcome 143 withoutSession ""})
    assertEq "no reply fails only v3-acp" ["v3-acp"] =<< failed ctx (\f -> f {kfAcp = Outcome 0 "" "error: runtime failed to start\n"})
    assertEq "runtime in home fails only no-home" ["no-home"] =<< failed ctx (\f -> f {kfHome = Outcome 1 "" "kiro-cli extracted into home: /home/smoke/.local/share/kiro-cli/runtime\n"})
  assertEq "unset in a prefix fails" ["auto-update"] =<< failed prefix (\f -> f {kfAutoUpdate = Outcome 1 "" ""})
  assertEq "set natively fails" ["auto-update"] =<< failed native (\f -> f {kfAutoUpdate = ok "1\n"})
  assertEq "set to another value in a prefix fails" ["auto-update"] =<< failed prefix (\f -> f {kfAutoUpdate = ok "0\n"})
  assertEq "unlocked in a prefix fails" ["runtime-lock"] =<< failed prefix (\f -> f {kfLock = ok "755\n755\n"})
  assertEq "runtime unlocked under a locked parent fails" ["runtime-lock"] =<< failed prefix (\f -> f {kfLock = ok "555\n755\n"})
  assertEq "locked natively fails" ["runtime-lock"] =<< failed native (\f -> f {kfLock = ok "555\n555\n"})

-- | The runtime checks' own scripts, run for real against a scratch
-- @EPREFIX@ holding zero, one or two runtime directories.
testKiroCliRuntimeReal :: IO ()
testKiroCliRuntimeReal = do
  let k = "dev-util/kiro-cli-bin"
      native = ctxFor k "3.8.1"
      prefix = prefixCtxFor k "3.8.1"
      tree parentMode dirMode dirs act = withScratch $ \root -> do
        kiroRuntimeTree root parentMode dirMode dirs
        act root
  forM_ [[], ["3.8.1-0a1b", "3.8.0-2c3d"]] $ \dirs ->
    tree 0o755 0o755 dirs $ \root -> forM_ [native, prefix] $ \ctx -> do
      loads <- realFailure root ctx k "runtime-loads"
      assertTrue (show (length dirs) <> " runtime directories fail runtime-loads") (isJust loads)
      lock <- realFailure root ctx k "runtime-lock"
      assertTrue (show (length dirs) <> " runtime directories fail runtime-lock") (isJust lock)
  tree 0o755 0o755 ["3.8.1-0a1b"] $ \root -> do
    loads <- realFailure root native k "runtime-loads"
    assertEq "one runtime directory loads" Nothing loads
    assertEq "normal modes pass natively" Nothing =<< realFailure root native k "runtime-lock"
    assertTrue "normal modes fail in a prefix" . isJust =<< realFailure root prefix k "runtime-lock"
  tree 0o555 0o555 ["3.8.1-0a1b"] $ \root -> do
    assertEq "a locked tree passes in a prefix" Nothing =<< realFailure root prefix k "runtime-lock"
    assertTrue "a locked tree fails natively" . isJust =<< realFailure root native k "runtime-lock"
  tree 0o755 0o555 ["3.8.1-0a1b"] $ \root ->
    assertTrue "a writable parent fails in a prefix" . isJust =<< realFailure root prefix k "runtime-lock"

testKiroCliNoHomeReal :: IO ()
testKiroCliNoHomeReal = do
  let k = "dev-util/kiro-cli-bin"
  withScratch $ \root -> do
    createDirectoryIfMissing True (root </> ".local/share/kiro-cli/run-receipts")
    assertEq "other kiro-cli state passes" Nothing =<< realFailure root (ctxFor k "3.8.1") k "no-home"
  forM_ ["runtime", "node"] $ \name -> withScratch $ \root -> do
    createDirectoryIfMissing True (root </> ".local/share/kiro-cli" </> name)
    failure <- realFailure root (ctxFor k "3.8.1") k "no-home"
    assertTrue ("~/.local/share/kiro-cli/" <> name <> " fails") (isJust failure)

-- | The v3-acp script against a stand-in @kiro-cli@ that answers each
-- request with a result and reports its arguments, key and input.
testKiroCliV3AcpReal :: IO ()
testKiroCliV3AcpReal = withScratch $ \root -> do
  let k = "dev-util/kiro-cli-bin"
  createDirectoryIfMissing True (root </> "bin")
  installScript
    (root </> "bin/kiro-cli")
    ( unlines
        [ "#!/bin/sh",
          "echo \"args: $*\" >&2",
          "echo \"env: $KIRO_API_KEY $KIRO_NO_AUTO_UPDATE\" >&2",
          "while IFS= read -r line; do",
          "  echo \"got: $line\" >&2",
          "  id=$(printf '%s\\n' \"$line\" | sed -n 's/.*\"id\":\\([0-9]*\\).*/\\1/p')",
          "  printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":{}}\\n' \"$id\"",
          "done"
        ]
    )
  r <- realCheck root (ctxFor k "3.8.1") k "v3-acp"
  assertEq "passes" Nothing (crFailure r)
  forM_
    [ "args: acp --agent-engine v3",
      "env: smoke-placeholder 1",
      "\"method\":\"initialize\"",
      "\"method\":\"session/new\"",
      "\"cwd\":\"" <> T.pack root <> "\"",
      "kiro-cli exited 0"
    ]
    $ \needle -> assertTrue ("log has " <> T.unpack needle) (needle `T.isInfixOf` crLog r)

-- | A scratch root, made writable again before it is removed.
withScratch :: (FilePath -> IO a) -> IO a
withScratch act =
  withSystemTempDirectory "smoke-definitions" $ \root ->
    act root `finally` callProcess "chmod" ["-R", "u+w", root]

-- | @usr/lib/kiro-cli@ at @parentMode@ under the root, holding the named
-- runtime directories at @dirMode@, each with a stub @node@.
kiroRuntimeTree :: FilePath -> FileMode -> FileMode -> [FilePath] -> IO ()
kiroRuntimeTree root parentMode dirMode dirs = do
  let lib = root </> "usr/lib/kiro-cli"
  createDirectoryIfMissing True lib
  forM_ dirs $ \d -> do
    createDirectory (lib </> d)
    installScript (lib </> d </> "node") "#!/bin/sh\n"
    setFileMode (lib </> d) dirMode
  setFileMode lib parentMode

-- | Run one check of a definition for real, with @EPREFIX@ and @HOME@ at
-- the scratch root in either run type and its @bin@ first on @PATH@, and
-- judge it in the given run context.
realCheck :: FilePath -> CheckCtx -> Text -> Text -> IO CheckResult
realCheck root ctx k name = do
  base <- getEnvironment
  let path = root </> "bin" <> maybe "" (':' :) (lookup "PATH" base)
      env = [("EPREFIX", root), ("HOME", root), ("PATH", path)] <> [kv | kv@(n, _) <- base, n `notElem` ["EPREFIX", "HOME", "PATH"]]
      cio =
        CheckIO
          { cioExec = \_ cmd -> case map T.unpack (cmdArgv cmd) of
              prog : args -> do
                (code, out, err) <- readCreateProcessWithExitCode (proc prog args) {env = Just env, cwd = Just root} ""
                pure (Outcome (exitCodeInt code) (T.pack out) (T.pack err))
              [] -> pure (Outcome 127 "" "empty command"),
            cioNetwork = \_ -> pure (Right ())
          }
  rs <- runChecks cio ctx (checkNamed k name :| [])
  case rs of
    [r] -> pure r
    _ -> error "one check, one result"
  where
    exitCodeInt = \case
      ExitSuccess -> 0
      ExitFailure n -> n

realFailure :: FilePath -> CheckCtx -> Text -> Text -> IO (Maybe Text)
realFailure root ctx k name = crFailure <$> realCheck root ctx k name

cmakeServerKey :: Text
cmakeServerKey = "dev-util/cmake-language-server"

-- | Outcomes of the fake package, one per check after @version@.
data CmakeFake = CmakeFake
  { cfFormat :: Outcome,
    cfSession :: Outcome,
    cfBytecode :: Outcome
  }

cmakePasses :: CmakeFake
cmakePasses =
  CmakeFake
    { cfFormat = ok "project(x)\n",
      cfSession = ok (cmakeReplies "add_executable" "project(x)\\n"),
      cfBytecode = ok ""
    }

-- | The server's replies to the completion and the formatting request.
cmakeReplies :: Text -> Text -> Text
cmakeReplies label formatted =
  T.concat
    [ "{\"id\": 2, \"jsonrpc\": \"2.0\", \"result\": {\"items\": [{\"label\": \"" <> label <> "\"}]}}",
      "{\"id\": 3, \"jsonrpc\": \"2.0\", \"result\": [{\"newText\": \"" <> formatted <> "\"}]}"
    ]

cmakeRespond :: CmakeFake -> Command -> Outcome
cmakeRespond fake cmd = case cmdArgv cmd of
  ["cmake-language-server", "--version"] -> ok "cmake-language-server 0.1.11\n"
  ["cmake-language-server"] -> cfSession fake
  ["cmake-format", "-"] | cmdStdin cmd == "PROJECT( x )\n" -> cfFormat fake
  ["sh", "-c", _] -> cfBytecode fake
  _ -> Outcome 127 "" "unexpected command"

cmakeContexts :: [CheckCtx]
cmakeContexts = [ctxFor cmakeServerKey "0.1.11", prefixCtxFor cmakeServerKey "0.1.11"]

testCmakeServer :: IO ()
testCmakeServer = forM_ cmakeContexts $ \ctx -> do
  (rs, cmds, net) <- runDefIn ctx (cmakeRespond cmakePasses)
  assertEq "passes" [] (failedCheckNames rs)
  assertEq "checks" ["version", "format", "session", "no-stray-bytecode"] (map crName rs)
  assertEq "one command per check" 4 (length cmds)
  assertTrue "offline" ("attach" `notElem` net)

testCmakeServerFailures :: IO ()
testCmakeServerFailures = forM_ cmakeContexts $ \ctx -> do
  let failed respond = failedCheckNames . fst3 <$> runDefIn ctx respond
      with fake = failed (cmakeRespond fake)
      noInterpreter = Outcome 127 "" "sh: python3.13: not found\n"
      session = cmakePasses {cfSession = ok (cmakeReplies "add_executable" "project(x)\\n")}
  assertEq "wrong version" ["version"] =<< failed (\cmd -> if cmdArgv cmd == ["cmake-language-server", "--version"] then ok "cmake-language-server 0.1.10\n" else cmakeRespond cmakePasses cmd)
  assertEq "formatter cannot start" ["format"] =<< with cmakePasses {cfFormat = noInterpreter}
  assertEq "formatter changes nothing" ["format"] =<< with cmakePasses {cfFormat = ok "PROJECT( x )\n"}
  assertEq "no completion" ["session"] =<< with session {cfSession = ok (cmakeReplies "" "project(x)\\n")}
  assertEq "no formatting" ["session"] =<< with session {cfSession = ok (cmakeReplies "add_executable" "")}
  assertEq "server exits 1" ["session"] =<< with session {cfSession = (cfSession session) {oExit = 1}}
  assertEq "stray bytecode" ["no-stray-bytecode"] =<< with cmakePasses {cfBytecode = Outcome 1 "x.cpython-313.pyc\n" ""}

-- | Every body is exactly as long as its header says, and the methods come
-- in the order a client sends them.
testCmakeServerFrames :: IO ()
testCmakeServerFrames = do
  let input = mconcat [cmdStdin (stCommand s (ctxFor cmakeServerKey "0.1.11")) | s <- NE.toList (ckSteps (checkNamed cmakeServerKey "session"))]
  messages <- either fail pure (frames (encodeUtf8 input))
  assertEq
    "methods"
    [ Just "initialize",
      Just "textDocument/didOpen",
      Just "textDocument/didOpen",
      Just "textDocument/completion",
      Just "textDocument/formatting",
      Just "shutdown",
      Just "exit"
    ]
    (map methodOf messages)
  where
    frames bytes
      | BS.null bytes = Right []
      | otherwise = do
          afterName <- maybe (Left "no Content-Length header") Right (BS.stripPrefix "Content-Length: " bytes)
          (len, afterLen) <- maybe (Left "no length") Right (BC.readInt afterName)
          rest <- maybe (Left "no blank line after the header") Right (BS.stripPrefix "\r\n\r\n" afterLen)
          let (body, more) = BS.splitAt len rest
          message <- eitherDecodeStrict body
          (message :) <$> frames more
    methodOf :: Value -> Maybe Text
    methodOf = parseMaybe (withObject "message" (.: "method"))

testCmakeServerBytecodeReal :: IO ()
testCmakeServerBytecodeReal = do
  let failureOf files = withScratch $ \root -> do
        forM_ files $ \file -> do
          createDirectoryIfMissing True (takeDirectory (root </> file))
          writeFile (root </> file) ""
        checked root
      checked root = mapM (\ctx -> realCheck root ctx cmakeServerKey "no-stray-bytecode") cmakeContexts
      matching =
        [ "usr/lib/python3.13/__pycache__/abc.cpython-313.pyc",
          "usr/lib/python3.14/__pycache__/abc.cpython-314.opt-1.pyc",
          "usr/lib/python3.14/site-packages/packaging/__pycache__/version.cpython-314.pyc",
          "usr/lib/python3.14t/__pycache__/abc.cpython-314t.pyc"
        ]
      stray = "usr/lib/python3.14/site-packages/packaging/__pycache__/version.cpython-313.pyc"
  clean <- failureOf matching
  assertEq "matching bytecode passes" [Nothing, Nothing] (map crFailure clean)
  dirty <- failureOf (stray : matching)
  forM_ dirty $ \r -> do
    assertTrue "bytecode for 3.13 under 3.14 fails" (isJust (crFailure r))
    assertTrue "the file is named" (T.pack stray `T.isInfixOf` crLog r)
    assertTrue "matching files are not named" (not (any ((`T.isInfixOf` crLog r) . T.pack) matching))
  none <- failureOf ["usr/lib/python-exec/python3.14/pdm"]
  assertTrue "no Python directory fails" (all (isJust . crFailure) none)

testBunBin :: IO ()
testBunBin = do
  (rs, cmds, _) <- runDef "dev-lang/bun-bin" "1.4.2" (\_ -> ok "1.4.2")
  assertEq "passes" [] (failedCheckNames rs)
  assertEq "slotted name" [["bun-1.4.2", "--version"]] [args | (_, args) <- cmds, take 1 args /= ["bash"]]

testOpencode :: IO ()
testOpencode = do
  let respond search cmd
        | cmdArgv cmd == ["opencode", "--version"] = ok "2.4.5"
        | otherwise = search
      found = "{\"data\":[{\"path\":\"needle-file.txt\",\"type\":\"file\"}]}"
      run search = runDef "dev-util/opencode" "2.4.5" (respond search)
  (rs, cmds, net) <- run (ok found)
  assertEq "passes" [] (failedCheckNames rs)
  assertEq "both checks" ["version", "search"] (map crName rs)
  assertTrue "offline" ("attach" `notElem` net)
  assertTrue "private server" (any (any ("opencode api --standalone get" `T.isInfixOf`) . snd) cmds)
  (failed, _, _) <- run (Outcome 1 found "HTTP 500")
  assertEq "non-zero exit fails only search" ["search"] (failedCheckNames failed)
  (missing, _, _) <- run (ok "{\"data\":[]}")
  assertEq "result without the file fails only search" ["search"] (failedCheckNames missing)

ralphKey :: Text
ralphKey = "dev-util/ralph-tui"

ralphContexts :: [CheckCtx]
ralphContexts = [ctxFor ralphKey "0.12.0", prefixCtxFor ralphKey "0.12.0"]

-- | A complete install.
ralphRespond :: Command -> Outcome
ralphRespond cmd = case cmdArgv cmd of
  ["ralph-tui", "--version"] -> ok "0.12.0\n"
  ["ralph-tui", "skills", "list"] -> ok "Bundled skills:\n  ralph-tui-prd\n  ralph-tui-create-json\n"
  ["ralph-tui", "info"] -> ok "ralph-tui version: 0.12.0\n"
  ["sh", "-c", script] | "ralph-tui run --remote-only --theme dracula" `T.isInfixOf` script -> ok "drawn\n"
  args -> Outcome 127 "" ("unexpected " <> T.unwords args)

testRalphTui :: IO ()
testRalphTui = do
  let checks = NE.toList (sdChecks (def ralphKey))
  assertTrue "no check declares network" (not (any ckNetwork checks))
  assertEq "tui limit" 60 (ckTimeout (checkNamed ralphKey "tui"))
  noEnvPairs ralphKey
  forM_ ralphContexts $ \ctx -> do
    (rs, cmds, net) <- runDefIn ctx ralphRespond
    assertEq "passes" [] (failedCheckNames rs)
    assertEq "checks" ["version", "skills", "info", "tui"] (map crName rs)
    assertEq "one command per check" 4 (length cmds)
    assertTrue "offline" ("attach" `notElem` net)

testRalphTuiFailures :: IO ()
testRalphTuiFailures = forM_ ralphContexts $ \ctx -> do
  let failedWith match outcome =
        failedCheckNames . fst3
          <$> runDefIn ctx (\cmd -> if match (cmdArgv cmd) then outcome else ralphRespond cmd)
      command args = failedWith (== "ralph-tui" : args)
      tui = failedWith ((== Just "sh") . fmap NE.head . NE.nonEmpty)
  assertEq "wrong version" ["version"] =<< command ["--version"] (ok "0.11.0\n")
  assertEq "version exits 1" ["version"] =<< command ["--version"] (Outcome 1 "0.12.0\n" "")
  assertEq "no bundled skills" ["skills"] =<< command ["skills", "list"] (ok "No skills found\n")
  assertEq "skills exits 1" ["skills"] =<< command ["skills", "list"] (Outcome 1 "ralph-tui-prd\n" "")
  assertEq "no package.json" ["info"] =<< command ["info"] (ok "ralph-tui version: unknown\n")
  assertEq "info exits 1" ["info"] =<< command ["info"] (Outcome 1 "0.12.0\n" "")
  assertEq "nothing drawn" ["tui"] =<< tui (ok "Failed to open library\n")
  assertEq "theme error" ["tui"] =<< tui (ok "drawn\nTheme loading failed: dracula\n")
  assertEq "any exit status" [] =<< tui (Outcome 1 "drawn\n" "")

-- | The tui script with stand-ins for @script@, which records a command's
-- output in a file, and for @ralph-tui@.
testRalphTuiScreenReal :: IO ()
testRalphTuiScreenReal = do
  let run lines' = withScratch $ \root -> do
        createDirectory (root </> "bin")
        installScript (root </> "bin/script") "#!/bin/sh\nsh -c \"$2\" > \"$3\" 2>&1\n"
        installScript (root </> "bin/ralph-tui") (unlines (["#!/bin/sh", "echo \"$*\" > \"$HOME/args\""] <> lines' <> ["exit 1"]))
        r <- realCheck root (ctxFor ralphKey "0.12.0") ralphKey "tui"
        args <- readFile (root </> "ralph-smoke/args")
        remotes <- readFile (root </> "ralph-smoke/.config/ralph-tui/remotes.toml")
        assertEq "arguments" "run --remote-only --theme dracula\n" args
        assertEq "the dummy remote" "[remotes.smoke]\nhost = \"127.0.0.1\"\nport = 1\ntoken = \"smoke\"\n" remotes
        pure r
  drawn <- run ["echo 'Getting Started'"]
  assertEq "a drawn screen passes whatever the exit status" Nothing (crFailure drawn)
  blank <- run ["echo 'Cannot open libopentui.so'"]
  assertTrue "no screen fails" (isJust (crFailure blank))
  assertTrue "the program's own output is logged" ("Cannot open libopentui.so" `T.isInfixOf` crLog blank)

testUseAndGroups :: IO ()
testUseAndGroups = do
  let uses k = sdPackageUse (def k)
  assertTrue "craft apps" (all (\(c, n) -> "x11-libs/libxkbcommon X" `elem` uses (c <> "/" <> n)) craftApps)
  assertTrue "grok-bot pulseaudio" ("media-plugins/alsa-plugins pulseaudio" `elem` uses "dev-util/grok-bot-bin")
  assertTrue "kiro-ide pulseaudio" ("media-libs/libpulse X" `elem` uses kiroIdeKey)
  -- Flags the prefix needs when it builds from source what native takes
  -- from Gentoo's binary packages.
  assertTrue "craft apps xmlto" (all (\(c, n) -> "app-text/xmlto text" `elem` uses (c <> "/" <> n)) craftApps)
  let gtkStack = ["app-crypt/gcr:0 gtk", "x11-libs/cairo X", "media-libs/libglvnd X", "media-libs/freetype harfbuzz"]
  forM_ ["dev-util/cargo-outdated", "dev-util/cargo-update", "dev-util/claude-desktop-bin", "dev-util/grok-bot-bin", kiroIdeKey] $ \k ->
    assertTrue (T.unpack k <> " GTK stack") (all (`elem` uses k) gtkStack)
  assertEq "autolith" ["dev-lisp/sbcl source"] (uses "dev-util/autolith")
  let claudeCpu = "dev-util/claude-code-bin cpu_flags_x86_popcnt cpu_flags_x86_sse3 cpu_flags_x86_ssse3 cpu_flags_x86_sse4_1 cpu_flags_x86_sse4_2"
  assertEq "claude-agent-acp: claude-code-bin's x86-64-v2 flags" [claudeCpu] (uses "dev-util/claude-agent-acp")
  assertEq "claude-code-bin: x86-64-v2 flags and verify-sig" [claudeCpu <> " verify-sig"] (uses "dev-util/claude-code-bin")
  assertEq "claude-agent-acp traces with strace" ["dev-debug/strace"] (sdExtraAtoms (def "dev-util/claude-agent-acp"))
  assertTrue "claude-desktop-bin's flags" ("dev-util/claude-desktop-bin apparmor cowork suid" `elem` uses desktopKey)
  assertTrue "grok-bot's flags" ("dev-util/grok-bot-bin apparmor suid" `elem` uses grokBotKey)
  assertTrue "kiro-ide's flags" ("dev-util/kiro-ide-bin apparmor suid" `elem` uses kiroIdeKey)
  forM_ (map fst desktopApps) $ \k -> do
    assertTrue (T.unpack k <> " xmlto") ("app-text/xmlto text" `elem` uses k)
    assertTrue (T.unpack k <> " virtual display") ("x11-base/xorg-server xvfb minimal -xorg -udev -elogind -systemd" `elem` uses k)
    assertEq (T.unpack k <> " accepts the profiles that have abi/4.0") ["sec-policy/apparmor-profiles"] (sdAcceptKeywords (def k))
  assertEq "grok-bot needs a virtual display and its windows" ["x11-base/xorg-server", "x11-apps/xwininfo"] (sdExtraAtoms (def grokBotKey))
  assertEq
    "claude-desktop-bin traces, needs a virtual display, and verifies a signature"
    ["dev-debug/strace", "x11-base/xorg-server", "app-crypt/gnupg", "sec-keys/openpgp-keys-anthropic-claude-code"]
    (sdExtraAtoms (def "dev-util/claude-desktop-bin"))
  assertEq "the key check uses gnupg" ["app-crypt/gnupg"] (sdExtraAtoms (def "sec-keys/openpgp-keys-anthropic-claude-code"))
  assertEq "warden builds with its profile" ["net-analyzer/witen-warden-bin apparmor"] (uses "net-analyzer/witen-warden-bin")
  assertEq "warden group" ["witen-warden"] (sdCheckGroups (def "net-analyzer/witen-warden-bin"))
  assertEq
    "no other package joins a group"
    [PackageKey "net-analyzer/witen-warden-bin"]
    [k | (k, d) <- Map.toList smokeDefinitions, not (null (sdCheckGroups d))]

-- | The packages with a smoke definition and no update policy.
accountPackages :: [PackageKey]
accountPackages =
  [ PackageKey "acct-group/witen-plugins",
    PackageKey "acct-group/witen-warden",
    PackageKey "acct-user/witen-warden"
  ]

wardenValidate :: Text
wardenValidate =
  T.unlines
    [ "config          ok      /etc/witen/warden.toml",
      "config_schema   ok",
      "actuator        ok",
      "firewall_nft    ok",
      "admin_socket    failed  daemon not running",
      "status: failed"
    ]

-- | Warden 0.1.48 with the given @validate@ output and parser outcome.
wardenRespond :: Text -> Outcome -> Command -> Outcome
wardenRespond validate parser cmd = case cmdArgv cmd of
  ["warden", "--version"] -> ok "warden 0.1.48"
  ["warden", "version", "--json"] -> ok "{\"name\":\"warden\",\"version\":\"0.1.48\"}"
  ["warden", "validate"] -> Outcome 1 validate ""
  ["apparmor_parser", "-Q", "-K", "/etc/apparmor.d/usr.bin.warden"] -> parser
  args | isLayout args -> ok ""
  other -> Outcome 127 "" ("unexpected command: " <> T.unwords other)

testWarden :: IO ()
testWarden = do
  (rs, _, net) <- runDef "net-analyzer/witen-warden-bin" "0.1.48" (wardenRespond wardenValidate (ok ""))
  assertEq "partial ok passes" [] (failedCheckNames rs)
  assertTrue "offline" ("attach" `notElem` net)
  (rs', _, _) <- runDef "net-analyzer/witen-warden-bin" "0.1.48" (wardenRespond (T.replace "actuator        ok" "actuator        failed" wardenValidate) (ok ""))
  assertEq "actuator failure fails" ["validate"] (failedCheckNames rs')

testWardenProfile :: IO ()
testWardenProfile = do
  let broken = Outcome 1 "" "AppArmor parser error: Invalid capability nonsense."
  (rs, _, _) <- runDef "net-analyzer/witen-warden-bin" "0.1.48" (wardenRespond wardenValidate broken)
  assertEq "only the profile check fails" ["apparmor-profile"] (failedCheckNames rs)

testWardenPrefix :: IO ()
testWardenPrefix = case sdPrefix (def "net-analyzer/witen-warden-bin") of
  PrefixUnsupported reason -> assertTrue "names the host's nft" ("/usr/sbin/nft" `T.isInfixOf` reason)
  PrefixSupported -> assertTrue "declared prefix-unsupported" False

-- | Failed checks of one account package under a fixed command outcome.
accountFailures :: CheckCtx -> Outcome -> IO [Text]
accountFailures ctx o = do
  (rs, _, net) <- runDefIn ctx (const o)
  assertEq "one check" ["account"] (map crName rs)
  assertTrue "offline" ("attach" `notElem` net)
  pure (failedCheckNames rs)

testAccountGroups :: IO ()
testAccountGroups =
  forM_ ["witen-warden", "witen-plugins"] $ \name -> do
    let key = "acct-group/" <> name
        native = accountFailures (ctxFor key "0")
        prefix = accountFailures (prefixCtxFor key "0")
    (_, nativeCmds, _) <- runDef key "0" (const (ok ""))
    assertEq "asks the group database" [["getent", "group", name]] (map snd nativeCmds)
    assertEq "native group passes" [] =<< native (ok (name <> ":x:971:\n"))
    assertEq "missing native group fails" ["account"] =<< native (Outcome 2 "" "")
    (_, prefixCmds, _) <- runDefIn (prefixCtxFor key "0") (const (ok ""))
    assertTrue "reads its own sysusers.d file" (any (any (("/usr/lib/sysusers.d/acct-group-" <> name <> ".conf") `T.isInfixOf`) . snd) prefixCmds)
    assertEq "declared group passes" [] =<< prefix (ok ("g\t" <> name <> "\t-\n"))
    assertEq "another group fails" ["account"] =<< prefix (ok "g\tother\t-\n")
    assertEq "missing file fails" ["account"] =<< prefix (Outcome 1 "" "No such file or directory")

testAccountUserNative :: IO ()
testAccountUserNative = do
  let good =
        T.unlines
          [ "witen-warden:x:971:971:Witen Warden:/var/lib/witen:/sbin/nologin",
            "witen-warden",
            "witen-warden witen-plugins",
            "700 witen-warden:witen-warden"
          ]
      run = accountFailures (ctxFor "acct-user/witen-warden" "0")
      broken what from to = do
        assertTrue ("fixture has " <> T.unpack from) (from `T.isInfixOf` good)
        assertEq what ["account"] =<< run (ok (T.replace from to good))
  assertEq "the account passes" [] =<< run (ok good)
  broken "wrong primary group" "\nwiten-warden\n" "\nusers\n"
  broken "missing witen-plugins" " witen-plugins" ""
  broken "wrong home" ":/var/lib/witen:" ":/home/witen:"
  broken "wrong shell" "/sbin/nologin" "/bin/bash"
  broken "home readable by others" "700 " "755 "
  broken "home owned by root" "700 witen-warden:witen-warden" "700 root:root"
  assertEq "missing user or group" ["account"] =<< run (Outcome 2 "" "")

testAccountUserPrefix :: IO ()
testAccountUserPrefix = do
  let good =
        T.unlines
          [ "u\twiten-warden\t-:witen-warden\tWiten\\ Warden\\ daemon\t/var/lib/witen\t/sbin/nologin",
            "m\twiten-warden\twiten-plugins"
          ]
      ctx = prefixCtxFor "acct-user/witen-warden" "0"
      run = accountFailures ctx
      broken what from to = do
        assertTrue ("fixture has " <> T.unpack from) (from `T.isInfixOf` good)
        assertEq what ["account"] =<< run (ok (T.replace from to good))
  (_, cmds, _) <- runDefIn ctx (const (ok good))
  assertTrue "reads its sysusers.d file" (any (any ("/usr/lib/sysusers.d/acct-user-witen-warden.conf" `T.isInfixOf`) . snd) cmds)
  assertEq "the declaration passes" [] =<< run (ok good)
  broken "wrong primary group" "-:witen-warden" "-:users"
  broken "missing witen-plugins" "m\twiten-warden\twiten-plugins" ""
  broken "wrong home" "/var/lib/witen" "/home/witen"
  broken "wrong shell" "/sbin/nologin" "-"
  assertEq "missing file" ["account"] =<< run (Outcome 1 "" "No such file or directory")

sccacheStats :: Text -> Text -> Text
sccacheStats c rust =
  T.unlines
    [ "Compile requests                      4",
      "Cache hits                            2",
      "Cache hits (C/C++)                    " <> c,
      "Cache hits (Rust)                     " <> rust,
      "Cache misses                          2"
    ]

sccacheRespond :: Text -> Command -> Outcome
sccacheRespond stats cmd = case cmdArgv cmd of
  ["sccache", "--version"] -> ok "sccache 0.20.1"
  ["cat", _] -> ok stats
  _ -> ok ""

testSccache :: IO ()
testSccache = do
  (rs, cmds, net) <- runDef "dev-util/sccache" "0.20.1" (sccacheRespond (sccacheStats "1" "1"))
  assertEq "all three checks pass" [] (failedCheckNames rs)
  assertEq "three checks" ["version", "help", "cache"] (map crName rs)
  assertTrue "offline" ("attach" `notElem` net)
  assertEq "extra atom gives the Rust leg a compiler" ["dev-lang/rust-bin"] (sdExtraAtoms (def "dev-util/sccache"))
  assertTrue
    "workload uses a temporary cache directory and a library crate"
    ( any
        ( \(_, argvs) ->
            any ("SCCACHE_DIR=" `T.isInfixOf`) argvs
              && any ("cargo new --lib" `T.isInfixOf`) argvs
              && any ("RUSTC_WRAPPER=sccache" `T.isInfixOf`) argvs
        )
        cmds
    )

testSccacheMiss :: IO ()
testSccacheMiss = do
  let stops cmds = [() | (_, argvs) <- cmds, any ("sccache --stop-server" `T.isInfixOf`) argvs]
  (rs, cmds, _) <- runDef "dev-util/sccache" "0.20.1" (sccacheRespond (sccacheStats "0" "1"))
  assertEq "C miss fails" ["cache"] (failedCheckNames rs)
  assertEq "server stop runs on a miss" 1 (length (stops cmds))
  (rs', cmds', _) <- runDef "dev-util/sccache" "0.20.1" (sccacheRespond (sccacheStats "1" "0"))
  assertEq "Rust miss fails" ["cache"] (failedCheckNames rs')
  assertEq "server stop runs on a Rust miss" 1 (length (stops cmds'))
  (rs'', cmds'', _) <- runDef "dev-util/sccache" "0.20.1" (sccacheRespond (sccacheStats "1" "1"))
  assertEq "passes" [] (failedCheckNames rs'')
  assertEq "server stop runs on a pass" 1 (length (stops cmds''))
  (rs3, _, _) <- runDef "dev-util/sccache" "0.20.1" (sccacheRespond "no statistics here\n")
  assertEq "missing hit lines fail" ["cache"] (failedCheckNames rs3)

-- | Absolute paths in shell text are not resolved by the prefix run, so they
-- must go through @$EPREFIX@ (empty natively). Paths of the container's own
-- system, the check user's home, and scratch locations are allowed.
testEprefixAudit :: IO ()
testEprefixAudit = do
  assertEq "detects a system path" ["/usr/lib*/autolith/libexec/installed-check"] (unresolvedPaths "for check in /usr/lib*/autolith/libexec/installed-check; do")
  assertEq "accepts EPREFIX" [] (unresolvedPaths "for check in \"${EPREFIX}\"/usr/lib*/x; do ls $EPREFIX/opt/y")
  assertEq "accepts the check user's home and scratch" [] (unresolvedPaths "cd /home/smoke/usr/x && ls /tmp/a /dev/null")
  assertEq
    "unresolved absolute paths in shell snippets"
    []
    [ (k, ckName c, path)
    | (PackageKey k, d) <- Map.toList smokeDefinitions,
      c <- NE.toList (sdChecks d),
      s <- NE.toList (ckSteps c),
      script <- shellText (cmdArgv (stCommand s (ctxFor k "1.0.0"))),
      path <- unresolvedPaths script
    ]
  where
    shellText = \case
      prog : "-c" : script : _ | prog `elem` ["sh", "bash"] -> [script]
      _ -> []

-- | Absolute system paths in shell text that are not under @$EPREFIX@.
unresolvedPaths :: Text -> [Text]
unresolvedPaths script =
  [ T.takeWhile (\ch -> ch /= ' ' && ch /= '"' && ch /= '\'' && ch /= ';') rest
  | (before, rest) <- T.breakOnAll "/" script,
    any (`T.isPrefixOf` rest) systemRoots,
    not (any (`T.isSuffixOf` before) ["${EPREFIX}", "$EPREFIX", "${EPREFIX}\"", "$EPREFIX\""]),
    -- A path inside a longer path (/home/smoke/usr/...) is not a root.
    T.null before || T.last before `elem` (" \t\n\"'=:(" :: String)
  ]
  where
    systemRoots = ["/usr/", "/opt/", "/etc/", "/lib", "/bin/", "/sbin/", "/var/lib/"]

------------------------------------------------------------------------
-- Claude Code
------------------------------------------------------------------------

claudeKey :: Text
claudeKey = "dev-util/claude-code-bin"

claudeDoctorOut :: Text -> Text
claudeDoctorOut eprefix =
  T.unlines
    [ "Diagnostics",
      " \x2514 Currently running: native (2.1.355)",
      " \x2514 Search: OK (" <> eprefix <> "/usr/bin/rg)",
      " \x2514 Auto-updates: disabled (set by env: DISABLE_UPDATES)",
      "",
      "No installation issues found."
    ]

-- | A loader trace whose every path is under @root@.
claudeLoaderTrace :: Text -> Text
claudeLoaderTrace root =
  T.unlines
    [ "\tlinux-vdso.so.1 (0x00007ffc)",
      "\tlibc.so.6 => " <> root <> "/lib64/libc.so.6 (0x00007f00)",
      "\t" <> root <> "/lib64/ld-linux-x86-64.so.2 (0x00007f01)"
    ]

-- | Expected outcomes for every claude-code-bin command in this run.
claudeRespond :: CheckCtx -> Command -> Outcome
claudeRespond ctx cmd = case cmdArgv cmd of
  ["claude", "--version"] -> ok (ccPv ctx <> " (Claude Code)")
  ["claude", "doctor"] -> ok (claudeDoctorOut (ccEprefix ctx))
  args
    | isLayout args -> ok ""
    | has "claude update" -> ok "Updates are disabled by your administrator"
    | has "LD_TRACE_LOADED_OBJECTS" -> ok (claudeLoaderTrace (ccEprefix ctx))
    | has "portageq" -> ok "installed: sec-keys/openpgp-keys-anthropic-claude-code-20260401"
    | otherwise -> Outcome 127 "" ("unexpected " <> T.unwords args)
    where
      has needle = any (needle `T.isInfixOf`) args

claudeCtxs :: [CheckCtx]
claudeCtxs = [ctxFor claudeKey "2.1.355", prefixCtxFor claudeKey "2.1.355"]

testClaudeCode :: IO ()
testClaudeCode =
  forM_ claudeCtxs $ \ctx -> do
    (rs, cmds, net) <- runDefIn ctx (claudeRespond ctx)
    assertEq "passes" [] (failedCheckNames rs)
    assertEq "checks" ["version", "doctor", "update-guard", "loads", "search", "key-current", "layout"] (map crName rs)
    assertEq "network only around key-current" ["exec", "exec", "exec", "exec", "exec", "attach", "exec", "detach", "exec"] net
    let scripts = concatMap snd cmds
        wants = if T.null (ccEprefix ctx) then "/usr/libexec/claude-code-bin\"" else "/usr/libexec/claude-code-bin/claude\""
    assertTrue "loads names the installed ELF" (any (wants `T.isInfixOf`) scripts)
    assertTrue "key-current reads the installed key package's Manifest" (any ("portageq best_version" `T.isInfixOf`) scripts)

testClaudeCodeDoctor :: IO ()
testClaudeCodeDoctor =
  forM_ ["Auto-updates: disabled (set by env: DISABLE_UPDATES)", "No installation issues found."] $ \phrase -> do
    let ctx = prefixCtxFor claudeKey "2.1.355"
        respond cmd
          | cmdArgv cmd == ["claude", "doctor"] = ok (T.replace phrase "" (claudeDoctorOut (ccEprefix ctx)))
          | otherwise = claudeRespond ctx cmd
    (rs, _, _) <- runDefIn ctx respond
    assertEq ("without " <> T.unpack phrase) ["doctor"] (failedCheckNames rs)

testClaudeCodeBundledSearch :: IO ()
testClaudeCodeBundledSearch = do
  let ctx = ctxFor claudeKey "2.1.355"
      respond line cmd
        | cmdArgv cmd == ["claude", "doctor"] = ok (T.replace " \x2514 Search: OK (/usr/bin/rg)" line (claudeDoctorOut ""))
        | otherwise = claudeRespond ctx cmd
  (rs, _, _) <- runDefIn ctx (respond " \x2514 Search: OK (bundled)")
  assertEq "bundled fails" ["search"] (failedCheckNames rs)
  (rs', _, _) <- runDefIn ctx (respond " \x2514 Search: OK (/usr/local/bin/rg)")
  assertEq "another rg fails" ["search"] (failedCheckNames rs')
  let pctx = prefixCtxFor claudeKey "2.1.355"
      prespond cmd
        | cmdArgv cmd == ["claude", "doctor"] = ok (claudeDoctorOut "")
        | otherwise = claudeRespond pctx cmd
  (rs'', _, _) <- runDefIn pctx prespond
  assertEq "the host's rg fails in a prefix" ["search"] (failedCheckNames rs'')

testClaudeCodeLoads :: IO ()
testClaudeCodeLoads = do
  let pctx = prefixCtxFor claudeKey "2.1.355"
      hostLoader cmd
        | "LD_TRACE_LOADED_OBJECTS" `T.isInfixOf` T.unwords (cmdArgv cmd) = ok (claudeLoaderTrace "")
        | otherwise = claudeRespond pctx cmd
  (rs, _, _) <- runDefIn pctx hostLoader
  assertEq "host loader in a prefix fails" ["loads"] (failedCheckNames rs)
  let nctx = ctxFor claudeKey "2.1.355"
      wrapperDir cmd
        | "LD_TRACE_LOADED_OBJECTS" `T.isInfixOf` T.unwords (cmdArgv cmd) =
            Outcome 1 "" "native install has /usr/libexec/claude-code-bin"
        | otherwise = claudeRespond nctx cmd
  (rs', _, _) <- runDefIn nctx wrapperDir
  assertEq "native wrapper directory fails" ["loads"] (failedCheckNames rs')
  let missing cmd
        | "LD_TRACE_LOADED_OBJECTS" `T.isInfixOf` T.unwords (cmdArgv cmd) = ok "\tlibfoo.so.1 => not found"
        | otherwise = claudeRespond nctx cmd
  (rs'', _, _) <- runDefIn nctx missing
  assertEq "missing library fails" ["loads"] (failedCheckNames rs'')

testClaudeCodeKeyMismatch :: IO ()
testClaudeCodeKeyMismatch = do
  let ctx = ctxFor claudeKey "2.1.355"
      respond cmd
        | "portageq" `T.isInfixOf` T.unwords (cmdArgv cmd) = Outcome 1 "installed: x\nmanifest: DIST a 1\npublished: a 2" ""
        | otherwise = claudeRespond ctx cmd
  (rs, _, _) <- runDefIn ctx respond
  assertEq "only key-current fails" ["key-current"] (failedCheckNames rs)
  case [f | r <- rs, crName r == "key-current", Just f <- [crFailure r]] of
    f : _ -> assertTrue ("names the key package: " <> T.unpack f) ("sec-keys/openpgp-keys-anthropic-claude-code" `T.isInfixOf` f)
    [] -> assertTrue "key-current failed" False

testAnthropicKey :: IO ()
testAnthropicKey = do
  let k = "sec-keys/openpgp-keys-anthropic-claude-code"
      fpr = "31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE"
      primary f = ["pub:-:4096:1:BAA929FF1A7ECACE:1774828800:::-:::scESC::::::23::0:", "fpr:::::::::" <> f <> ":"]
      sub = ["sub:-:4096:1:0123456789ABCDEF:1774828800::::::e::::::23:", "fpr:::::::::0000000000000000000000000123456789ABCDEF:"]
      run ls = do
        (rs, cmds, net) <- runDef k "20260401" (\_ -> ok (T.unlines ls))
        pure (failedCheckNames rs, concatMap snd cmds, net)
  (good, cmds, net) <- run (primary fpr)
  assertEq "one primary key passes" [] good
  assertTrue "reads the installed key" (any ("${EPREFIX}/usr/share/openpgp-keys/anthropic-claude-code.asc" `T.isInfixOf`) cmds)
  assertTrue "offline" ("attach" `notElem` net)
  (withSub, _, _) <- run (primary fpr <> sub)
  assertEq "a subkey is not a primary key" [] withSub
  (second, _, _) <- run (primary fpr <> primary "0000000000000000000000000000000000000001")
  assertEq "a second primary key fails" ["fingerprint"] second
  (other, _, _) <- run (primary "0000000000000000000000000000000000000001")
  assertEq "another fingerprint fails" ["fingerprint"] other

-- | ACP replies, then the traced execve lines.
acpOut :: [Text] -> Text
acpOut execs =
  T.unlines $
    [ "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1}}",
      "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"s\"}}"
    ]
      <> execs

execOk :: Text -> Text
execOk p = "execve(\"" <> p <> "\", [\"" <> p <> "\"], 0x7ffd /* 30 vars */) = 0"

acpKey :: Text
acpKey = "dev-util/claude-agent-acp"

acpRespond :: CheckCtx -> [Text] -> [Text] -> Command -> Outcome
acpRespond ctx session fallback cmd
  | has "unshare --user --map-root-user --mount" = ok (acpOut fallback)
  | has "claude-agent-acp <" = ok (acpOut session)
  | otherwise = ok (ccPv ctx)
  where
    has needle = any (needle `T.isInfixOf`) (cmdArgv cmd)

testClaudeAgentAcp :: IO ()
testClaudeAgentAcp =
  forM_ [ctxFor acpKey "0.119.0", prefixCtxFor acpKey "0.119.0"] $ \ctx -> do
    let e = ccEprefix ctx
    (rs, cmds, net) <-
      runDefIn ctx (acpRespond ctx [execOk "/usr/bin/node", execOk (e <> "/usr/bin/claude")] [execOk (e <> "/opt/bin/claude")])
    assertEq "passes" [] (failedCheckNames rs)
    assertEq "checks" ["version", "acp-session", "acp-fallback"] (map crName rs)
    assertTrue "offline" ("attach" `notElem` net)
    let scripts = concatMap snd cmds
    assertTrue "traces execve" (any ("strace -f -ff -qq -e trace=execve" `T.isInfixOf`) scripts)
    assertTrue "hides the command with a bind mount" (any ("mount --bind \"$d/hidden\" \"${EPREFIX}/usr/bin/claude\"" `T.isInfixOf`) scripts)
    assertTrue "mounts a tmpfs on opt" (any ("mount -t tmpfs tmpfs \"${EPREFIX}/opt\"" `T.isInfixOf`) scripts)

testClaudeAgentAcpNoExec :: IO ()
testClaudeAgentAcpNoExec = do
  let ctx = prefixCtxFor acpKey "0.119.0"
      e = ccEprefix ctx
      failed = execve (e <> "/usr/bin/claude") " = -1 ENOENT (No such file or directory)"
      execve p r = "execve(\"" <> p <> "\", [\"" <> p <> "\"], 0x7ffd /* 30 vars */)" <> r
  (bundled, _, _) <- runDefIn ctx (acpRespond ctx [execOk "/usr/lib/node_modules/claude-agent-acp/cli.js"] [execOk (e <> "/opt/bin/claude")])
  assertEq "a bundled CLI fails the session" ["acp-session"] (failedCheckNames bundled)
  (host, _, _) <- runDefIn ctx (acpRespond ctx [execOk "/usr/bin/claude"] [execOk (e <> "/opt/bin/claude")])
  assertEq "the host's claude fails in a prefix" ["acp-session"] (failedCheckNames host)
  (attempt, _, _) <- runDefIn ctx (acpRespond ctx [failed] [execOk (e <> "/opt/bin/claude")])
  assertEq "a failed execve is not an execution" ["acp-session"] (failedCheckNames attempt)
  (noFallback, _, _) <- runDefIn ctx (acpRespond ctx [execOk (e <> "/usr/bin/claude")] [])
  assertEq "no fallback execve fails" ["acp-fallback"] (failedCheckNames noFallback)
  let noReplies cmd
        | "claude-agent-acp <" `T.isInfixOf` T.unwords (cmdArgv cmd) = ok (execOk (e <> "/usr/bin/claude"))
        | otherwise = acpRespond ctx [] [] cmd
  (rs, _, _) <- runDefIn ctx noReplies
  assertTrue "an execve without replies fails" ("acp-session" `elem` failedCheckNames rs)

testClaudeAgentAcpFallback :: IO ()
testClaudeAgentAcpFallback =
  forM_ [ctxFor acpKey "0.119.0", prefixCtxFor acpKey "0.119.0"] $ \ctx -> do
    let e = ccEprefix ctx
        session = [execOk (e <> "/usr/bin/claude")]
        tried = "execve(\"" <> e <> "/usr/bin/claude\", [\"claude\"], 0x7ffd /* 30 vars */) = -1 EACCES (Permission denied)"
    (both, _, _) <- runDefIn ctx (acpRespond ctx session [execOk (e <> "/opt/bin/claude"), execOk (e <> "/usr/bin/claude")])
    assertEq "executing usr/bin/claude fails the fallback" ["acp-fallback"] (failedCheckNames both)
    (attempt, _, _) <- runDefIn ctx (acpRespond ctx session [tried, execOk (e <> "/opt/bin/claude")])
    assertEq "even an attempt fails the fallback" ["acp-fallback"] (failedCheckNames attempt)

-- | A fake @strace@: writes the line in @$HOME/exec@ as the traced execve,
-- then runs the command after its options.
fakeStrace :: String
fakeStrace =
  unlines
    [ "#!/bin/sh",
      "out=",
      "while [ \"$#\" -gt 0 ]; do",
      "  case \"$1\" in",
      "    -o) out=$2; shift 2 ;;",
      "    -e) shift 2 ;;",
      "    -*) shift ;;",
      "    *) break ;;",
      "  esac",
      "done",
      "printf 'execve(\"%s\", [\"claude\"], 0x7ffd /* 3 vars */) = 0\\n' \"$(cat \"$HOME/exec\")\" > \"$out.1\"",
      "exec \"$@\""
    ]

-- | A fake ACP adapter answering every request with an empty result.
fakeAcpAdapter :: String
fakeAcpAdapter =
  unlines
    [ "#!/bin/sh",
      "echo \"key: $ANTHROPIC_API_KEY\" >&2",
      "while IFS= read -r line; do",
      "  id=$(printf '%s\\n' \"$line\" | sed -n 's/.*\"id\":\\([0-9]*\\).*/\\1/p')",
      "  printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":{}}\\n' \"$id\"",
      "done"
    ]

testClaudeKeyCurrentReal :: IO ()
testClaudeKeyCurrentReal = withScratch $ \root -> do
  let pkgDir = root </> "repo/sec-keys/openpgp-keys-anthropic-claude-code"
      key = "-----BEGIN PGP PUBLIC KEY BLOCK-----\nsmoke\n-----END PGP PUBLIC KEY BLOCK-----\n"
  createDirectoryIfMissing True (root </> "bin")
  createDirectoryIfMissing True pkgDir
  writeFile (root </> "key.asc") key
  installScript (root </> "bin/wget") (unlines ["#!/bin/sh", "while [ \"$1\" != -O ]; do shift; done", "cp \"$HOME/key.asc\" \"$2\""])
  installScript
    (root </> "bin/portageq")
    ( unlines
        [ "#!/bin/sh",
          "case \"$1\" in",
          "  best_version) echo sec-keys/openpgp-keys-anthropic-claude-code-20260401-r1 ;;",
          "  get_repo_path) echo \"$HOME/repo\" ;;",
          "esac"
        ]
    )
  (_, sha, _) <- readCreateProcessWithExitCode (proc "sha512sum" [root </> "key.asc"]) ""
  let digest = takeWhile (/= ' ') sha
      manifest d = "DIST anthropic-claude-code-20260401.asc " <> show (length key) <> " BLAKE2B 00 SHA512 " <> d <> "\n"
      k = "dev-util/claude-code-bin"
  writeFile (pkgDir </> "Manifest") (manifest digest)
  r <- realCheck root (ctxFor k "2.1.355") k "key-current"
  assertEq "matching record passes" Nothing (crFailure r)
  writeFile (pkgDir </> "Manifest") (manifest (replicate 128 '0'))
  failure <- realFailure root (ctxFor k "2.1.355") k "key-current"
  assertTrue ("a different digest names the package: " <> show failure) (maybe False ("sec-keys/openpgp-keys-anthropic-claude-code" `T.isInfixOf`) failure)

testClaudeUpdateGuardReal :: IO ()
testClaudeUpdateGuardReal = withScratch $ \root -> do
  let k = "dev-util/claude-code-bin"
  createDirectoryIfMissing True (root </> "bin")
  installScript (root </> "bin/claude") (unlines ["#!/bin/sh", "echo 'Updates are disabled by your administrator'"])
  clean <- realFailure root (ctxFor k "2.1.355") k "update-guard"
  assertEq "guarded update passes" Nothing clean
  createDirectoryIfMissing True (root </> ".local/share/claude")
  wrote <- realFailure root (ctxFor k "2.1.355") k "update-guard"
  assertTrue "a home install fails" (isJust wrote)

testClaudeLoadsReal :: IO ()
testClaudeLoadsReal = withScratch $ \root -> do
  let k = "dev-util/claude-code-bin"
      ctx = (ctxFor k "2.1.355") {ccEprefix = T.pack root}
  createDirectoryIfMissing True (root </> "usr/bin")
  createDirectoryIfMissing True (root </> "usr/libexec/claude-code-bin")
  -- A script stands in for the ELF, so the trace is of the host's sh,
  -- whose libraries are all outside the prefix.
  installScript (root </> "usr/libexec/claude-code-bin/claude") "#!/bin/sh\n"
  installScript (root </> "usr/bin/claude") "#!/bin/sh\nexec \"$EPREFIX/usr/libexec/claude-code-bin/claude\" \"$@\"\n"
  host <- realFailure root ctx k "loads"
  assertTrue ("a wrapper passes the ELF test, and host libraries fail the trace: " <> show host) (maybe False ("outside the prefix" `T.isInfixOf`) host)
  writeFile (root </> "usr/bin/claude") "\DELELF\STX\SOH\SOH"
  elf <- realFailure root ctx k "loads"
  assertTrue ("an ELF at usr/bin/claude fails: " <> show elf) (maybe False ("ELF" `T.isInfixOf`) elf)

testClaudeAcpReal :: IO ()
testClaudeAcpReal = withScratch $ \root -> do
  let k = "dev-util/claude-agent-acp"
      ctx = (ctxFor k "0.119.0") {ccEprefix = T.pack root}
  createDirectoryIfMissing True (root </> "bin")
  createDirectoryIfMissing True (root </> "opt")
  createDirectoryIfMissing True (root </> "usr/bin")
  installScript (root </> "usr/bin/claude") "#!/bin/sh\n"
  installScript (root </> "bin/strace") fakeStrace
  installScript (root </> "bin/claude-agent-acp") fakeAcpAdapter
  -- The namespace and the mounts are the kernel's; the fakes keep the
  -- script's own steps.
  installScript (root </> "bin/unshare") (unlines ["#!/bin/sh", "echo \"unshare: $*\" >&2", "while [ \"$1\" != sh ]; do shift; done", "exec \"$@\""])
  installScript (root </> "bin/mount") (unlines ["#!/bin/sh", "echo \"mount: $*\" >&2"])
  writeFile (root </> "exec") (root </> "usr/bin/claude")
  session <- realCheck root ctx k "acp-session"
  assertEq "session passes" Nothing (crFailure session)
  forM_ ["key: smoke-placeholder", "\"method\":\"session/new\""] $ \needle ->
    assertTrue ("session log has " <> T.unpack needle) (needle `T.isInfixOf` crLog session)
  writeFile (root </> "exec") (root </> "opt/bin/claude")
  fallback <- realCheck root ctx k "acp-fallback"
  assertEq "fallback passes" Nothing (crFailure fallback)
  forM_
    [ "unshare: --user --map-root-user --mount sh",
      "mount: -t tmpfs tmpfs " <> T.pack root <> "/opt",
      "mount: --bind " <> T.pack root <> "/usr/bin/claude " <> T.pack root <> "/opt/bin/claude",
      "mount: --bind " <> T.pack root <> "/claude-acp-fallback/hidden " <> T.pack root <> "/usr/bin/claude"
    ]
    $ \needle -> assertTrue ("fallback log has " <> T.unpack needle) (needle `T.isInfixOf` crLog fallback)

------------------------------------------------------------------------
-- Claude Desktop
------------------------------------------------------------------------

desktopKey :: Text
desktopKey = "dev-util/claude-desktop-bin"

desktopCtxs :: [CheckCtx]
desktopCtxs = [ctxFor desktopKey "20.3155.1", prefixCtxFor desktopKey "20.3155.1"]

-- | Successful lookups of the three Cowork parts under a root.
coworkTrace :: Text -> [Text]
coworkTrace root =
  [ "access(\"" <> root <> "/usr/bin/qemu-system-x86_64\", R_OK) = 0",
    "access(\"" <> root <> "/usr/share/OVMF/OVMF_CODE_4M.fd\", R_OK) = 0",
    "access(\"" <> root <> "/usr/libexec/virtiofsd\", R_OK) = 0"
  ]

coworkOutput :: Text -> [Text] -> Text
coworkOutput root calls =
  T.unlines $
    ["firmware ok", "virtiofsd ok"]
      <> map (("part " <> root) <>) ["/usr/bin/qemu-system-x86_64", "/usr/share/OVMF/OVMF_CODE_4M.fd", "/usr/libexec/virtiofsd"]
      <> calls

-- | Expected outcomes for every claude-desktop-bin command in this run.
desktopRespond :: CheckCtx -> Command -> Outcome
desktopRespond ctx cmd = case cmdArgv cmd of
  ["claude-desktop", "--version"] -> ok (ccPv ctx)
  ["claude-desktop", "--v=0"] -> displayMissing
  args
    | isLayout args -> ok ""
    | has "LD_TRACE_LOADED_OBJECTS" -> ok (claudeLoaderTrace (ccEprefix ctx))
    | Just o <- desktopAppRespond ctx (T.unwords args) -> o
    | has "Xvfb" -> ok (T.unlines (["window ok", "login ok"] <> ["setting ok" | T.null (ccEprefix ctx)] <> ["link ok"]))
    | has "qemu-system" -> ok (coworkOutput (ccEprefix ctx) (coworkTrace (ccEprefix ctx)))
    | has "VALIDSIG" -> ok "signature ok\namd64 ok\narm64 ok\n"
    | otherwise -> Outcome 127 "" ("unexpected " <> T.unwords args)
    where
      has needle = any (needle `T.isInfixOf`) args

testClaudeDesktop :: IO ()
testClaudeDesktop =
  forM_ desktopCtxs $ \ctx -> do
    (rs, cmds, net) <- runDefIn ctx (desktopRespond ctx)
    assertEq "passes" [] (failedCheckNames rs)
    assertEq "checks" ["version", "loads", "fonts", "window", "setuid-sandbox", "apparmor-profile", "cowork", "signed-index", "layout"] (map crName rs)
    assertEq
      "network only around window, setuid-sandbox and signed-index"
      ( ["exec", "exec", "exec"]
          <> concat (replicate 2 ["attach", "exec", "detach"])
          <> ["exec", "exec"]
          <> ["attach", "exec", "detach", "exec"]
      )
      net
    let scripts = concatMap snd cmds
    assertTrue "no command turns the app's sandbox off" (not (any ("--no-sandbox" `T.isInfixOf`) scripts))
    assertTrue "signed-index reads the installed download" (any (T.pack smokeDistDir `T.isInfixOf`) scripts)

testClaudeDesktopFailures :: IO ()
testClaudeDesktopFailures = do
  let failing ctx matches outcome = failedCheckNames . fst3 <$> runDefIn ctx (\cmd -> if matches (T.unwords (cmdArgv cmd)) then outcome else desktopRespond ctx cmd)
      native = ctxFor desktopKey "20.3155.1"
      prefix = prefixCtxFor desktopKey "20.3155.1"
      trace = ("LD_TRACE_LOADED_OBJECTS" `T.isInfixOf`)
      window = ("claude://" `T.isInfixOf`)
      cowork = ("qemu-system" `T.isInfixOf`)
      coworkWith root = ok . coworkOutput root
  forM_ desktopCtxs $ \ctx -> do
    assertEq "wrong version" ["version"] =<< failing ctx (== "claude-desktop --version") (ok "20.3155.2")
    assertEq "missing library" ["loads"] =<< failing ctx trace (ok "\tlibgbm.so.1 => not found")
    assertEq "fontconfig error" ["fonts"] =<< failing ctx (== "claude-desktop --v=0") fontconfigError
    assertEq "no message about the display" ["fonts"] =<< failing ctx (== "claude-desktop --v=0") (Outcome 1 "" "Trace/breakpoint trap\n")
    assertEq "no setuid helper" ["setuid-sandbox"] =<< failing ctx ("/chrome-sandbox" `T.isInfixOf`) (Outcome 1 "window ok\n" "")
    assertEq "a profile that does not parse" ["apparmor-profile"] =<< failing ctx ("/etc/apparmor.d/" `T.isInfixOf`) (Outcome 1 "" "AppArmor parser error")
  assertEq "the host's loader in a prefix" ["loads"] =<< failing prefix trace (ok (claudeLoaderTrace ""))
  -- Only a native run looks for the managed setting.
  let withoutSetting = ok "window ok\nlogin ok\nlink ok\n"
  assertEq "native without the setting" ["window"] =<< failing native window withoutSetting
  assertEq "prefix without the setting" [] =<< failing prefix window withoutSetting
  -- In a prefix the app may find a part only under the prefix.
  let hostVirtiofsd = "access(\"/usr/libexec/virtiofsd\", R_OK) = 0"
      trace3 = coworkTrace prefixRoot
  assertEq "the host's virtiofsd instead" ["cowork"] =<< failing prefix cowork (coworkWith prefixRoot (take 2 trace3 <> [hostVirtiofsd]))
  assertEq "the host's virtiofsd as well" ["cowork"] =<< failing prefix cowork (coworkWith prefixRoot (hostVirtiofsd : trace3))
  assertEq "a failed lookup" ["cowork"] =<< failing prefix cowork (coworkWith prefixRoot (take 2 trace3 <> [T.replace "= 0" "= -1 ENOENT (No such file or directory)" (last trace3)]))
  assertEq "a trace of another architecture's parts" ["cowork"] =<< failing native cowork (ok "firmware ok\nvirtiofsd ok\n")

-- | The scratch root's @bin@ with the tools that both workloads poll with.
-- The short wait lets a step that is never reached fail quickly.
desktopFakes :: FilePath -> [(FilePath, [String])] -> IO ()
desktopFakes root scripts = do
  createDirectoryIfMissing True (root </> "bin")
  forM_ (("bin/sleep", ["command -p sleep 0.02"]) : scripts) $ \(name, body) -> do
    createDirectoryIfMissing True (takeDirectory (root </> name))
    installScript (root </> name) (unlines ("#!/bin/sh" : body))

-- | A check that must fail with every one of these texts in its reason.
failsNaming :: FilePath -> CheckCtx -> Text -> [Text] -> IO ()
failsNaming root ctx name needles = do
  let PackageKey key = ccKey ctx
  failure <- realFailure root ctx key name
  forM_ needles $ \needle ->
    assertTrue (T.unpack name <> " names " <> T.unpack needle <> ": " <> show failure) (maybe False (needle `T.isInfixOf`) failure)

testClaudeDesktopWindowReal :: IO ()
testClaudeDesktopWindowReal = withScratch $ \root -> do
  desktopFakes root $
    displayFakes
      <> [ gioFake,
           ( "bin/claude-desktop",
             "log=\"$XDG_CONFIG_HOME/Claude/logs/main.log\""
               : secondStart
                 "claude-desktop"
                 [ "echo 'second-instance: the main window is made; it is shown now' >> \"$log\"",
                   "[ ! -e \"$EPREFIX/link.ends\" ] || { kill \"$(cat \"$d/running\")\"; exit 0; }",
                   "if [ -e \"$EPREFIX/link.lost\" ]; then rm \"$EPREFIX/link.lost\"; exit 0; fi",
                   "case \"$*\" in *claude://*) cat \"$EPREFIX/link.log\" >> \"$log\" ;; esac"
                 ]
                 <> [ "mkdir -p \"${log%/*}\"",
                      "cat \"$EPREFIX/app.log\" > \"$log\"",
                      "[ ! -e \"$EPREFIX/app.exits\" ] || { echo 'no usable sandbox' >&2; exit 1; }",
                      "exec tail -f /dev/null"
                    ]
           )
         ]
  let native = ctxFor desktopKey "20.3155.1"
      prefix = native {ccEprefix = T.pack root}
      setting = "[managedConfig] configuration at launch { type: 'none', managedKeys: [ 'disableAutoUpdates' ] }"
      shown = "main window shown 894 ms after launch"
      login = "window 1 at the login page (stepUp: no)"
      app = writeFile (root </> "app.log") . unlines
      startsWithLink = ["claude-desktop --password-store=basic", "gio open claude://cowork/smoke", "claude-desktop claude://cowork/smoke"]
  writeFile (root </> "link.log") "[warn] claudeURLHandler: unrecognized cowork path { pathname: '/smoke' }\n"
  writeFile (root </> "entry") "claude-desktop %U"
  app [setting, shown, login]
  assertEq "native passes" Nothing =<< realFailure root native desktopKey "window"
  app [shown, login]
  assertEq "prefix passes without the setting" Nothing =<< realFailure root prefix desktopKey "window"
  started <- readFile (root </> "started")
  assertEq "only the entry gives the app the link" (startsWithLink <> startsWithLink) (lines started)
  let opens = length . filter (== "gio open claude://cowork/smoke") . lines <$> readFile (root </> "started")
      restart = writeFile (root </> "started") ""
  restart
  writeFile (root </> "link.lost") ""
  assertEq "a link that the app drops while its page loads is opened again" Nothing =<< realFailure root prefix desktopKey "window"
  assertEq "opened twice" 2 =<< opens
  restart
  writeFile (root </> "link.ends") ""
  failsNaming root prefix "window" ["not ok: link", "the app exited"]
  assertEq "not opened for an app that has ended" 1 =<< opens
  removeFile (root </> "link.ends")
  failsNaming root native "window" ["setting", "disableAutoUpdates"]
  app [setting, shown, login]
  failsWithoutLink root [native, prefix] "claude-desktop %F" "unrecognized cowork path"
  app [shown]
  failsNaming root prefix "window" ["not ok: login", "at the login page"]
  app []
  failsNaming root prefix "window" ["not ok: window", "main window shown"]
  writeFile (root </> "app.exits") ""
  failsNaming root prefix "window" ["not ok: window", "the app exited"]
  installScript (root </> "bin/Xvfb") "#!/bin/sh\necho 'no screens' >&2\nexit 1\n"
  failsNaming root prefix "window" ["the virtual display did not start"]

testClaudeDesktopCoworkReal :: IO ()
testClaudeDesktopCoworkReal = withScratch $ \root -> do
  let boots = ["for a; do case \"$a\" in file:*) serial=${a#file:} ;; esac; done", "echo 'BdsDxe: starting Boot0001' > \"$serial\"", "exec tail -f /dev/null"]
      listens = ["ln \"$EPREFIX/socket\" \"${1#--socket-path=}\"", "exec tail -f /dev/null"]
      qemu = "usr/bin/qemu-system-x86_64"
      code = "usr/share/OVMF/OVMF_CODE_4M.fd"
      virtiofsd = "usr/libexec/virtiofsd"
      native = ctxFor desktopKey "20.3155.1"
      prefix = native {ccEprefix = T.pack root}
      replace name body = installScript (root </> name) (unlines ("#!/bin/sh" : body))
      trace = writeFile (root </> "trace") . T.unpack . T.unlines
      good = coworkTrace (T.pack root)
  desktopFakes
    root
    [ ("bin/uname", ["echo x86_64"]),
      ("bin/strace", ["while [ \"$1\" != -o ]; do shift; done", "cp \"$EPREFIX/trace\" \"$2.1\""]),
      (qemu, boots),
      (virtiofsd, listens)
    ]
  createDevice (root </> "socket") (socketMode `unionFileModes` 0o600) 0
  createDirectoryIfMissing True (takeDirectory (root </> code))
  writeFile (root </> code) "code"
  writeFile (root </> "usr/share/OVMF/OVMF_VARS_4M.fd") "vars"
  trace good
  forM_ [native, prefix] $ \ctx ->
    assertEq "passes" Nothing =<< realFailure root ctx desktopKey "cowork"
  forM_ (zip [0 ..] [qemu, code, virtiofsd]) $ \(i, part) -> do
    trace [call | (j, call) <- zip [0 :: Int ..] good, j /= i]
    failsNaming root prefix "cowork" ["does not find", T.pack part]
  trace (good <> ["access(\"/usr/libexec/virtiofsd\", R_OK) = -1 ENOENT (No such file or directory)"])
  failsNaming root prefix "cowork" ["outside the prefix", "/usr/libexec/virtiofsd"]
  trace good
  replace qemu ["echo 'could not read the flash image' >&2", "exit 1"]
  failsNaming root prefix "cowork" ["not ok: firmware"]
  replace qemu boots
  replace virtiofsd ["echo 'no permission' >&2", "exit 1"]
  failsNaming root prefix "cowork" ["not ok: virtiofsd", "did not open its socket"]

testClaudeDesktopSignedReal :: IO ()
testClaudeDesktopSignedReal = withScratch $ \root -> do
  desktopFakes
    root
    [ ( "bin/wget",
        [ "while [ \"$1\" != -O ]; do shift; done",
          "cp \"$EPREFIX/www/${3#https://downloads.claude.ai/claude-desktop/apt/stable/}\" \"$2\""
        ]
      ),
      ("bin/gpg", ["case \"$*\" in *--verify*) cat \"$EPREFIX/status\" ;; esac"]),
      ("bin/portageq", ["echo \"$EPREFIX/repo\""])
    ]
  let ctx = ctxFor desktopKey "20.3155.1"
      fingerprint = "31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE"
      put path body = createDirectoryIfMissing True (takeDirectory (root </> path)) >> writeFile (root </> path) body
      digest tool path = do
        (_, out, _) <- readCreateProcessWithExitCode (proc tool [root </> path]) ""
        pure (takeWhile (/= ' ') out)
      deb arch = "claude-desktop_20.3155.1_" <> arch <> ".deb"
      pool arch = "www/pool/main/c/claude-desktop/" <> deb arch
      index arch = "main/binary-" <> arch <> "/Packages"
      arches = ["amd64", "arm64"]
      -- Another package has the tested version, and another version is listed.
      entry package version sha = unlines ["Package: " <> package, "Version: " <> version, "SHA256: " <> sha]
      writeIndexes = do
        forM_ arches $ \arch -> do
          sha <- digest "sha256sum" (pool arch)
          put ("www/dists/stable/" <> index arch) $
            entry "other" "20.3155.1" "00" <> "\n" <> entry "claude-desktop" "20.3155.2" "11" <> "\n" <> entry "claude-desktop" "20.3155.1" sha
        shas <- mapM (digest "sha256sum" . ("www/dists/stable/" <>) . index) arches
        put "www/dists/stable/Release" . unlines $
          ["Suite: stable", "MD5Sum:"]
            <> [" 00 1 " <> index arch | arch <- arches]
            <> ["SHA256:"]
            <> [" " <> sha <> " 1 " <> index arch | (arch, sha) <- zip arches shas]
      writeManifest = do
        records <- mapM (\arch -> (\sha -> "DIST " <> deb arch <> " 6 BLAKE2B 00 SHA512 " <> sha) <$> digest "sha512sum" (pool arch)) arches
        put "repo/dev-util/claude-desktop-bin/Manifest" (unlines records)
      signedBy key = put "status" ("[GNUPG:] VALIDSIG " <> key <> " 2026-12-27 1798000000 0 4 0 1 10 00 " <> key <> "\n")
      restore = do
        forM_ arches $ \arch -> put (pool arch) (arch <> "\n")
        writeIndexes
        writeManifest
        signedBy fingerprint
  put "www/dists/stable/Release.gpg" "signature"
  restore
  assertEq "passes" Nothing =<< realFailure root ctx desktopKey "signed-index"
  signedBy (replicate 40 'A')
  failsNaming root ctx "signed-index" ["not ok: signature", T.pack fingerprint]
  put "status" "[GNUPG:] BADSIG BAA929FF1A7ECACE Anthropic\n"
  failsNaming root ctx "signed-index" ["not ok: signature", T.pack fingerprint]
  forM_ arches $ \arch -> do
    restore
    appendFile (root </> "www/dists/stable" </> index arch) "\nPackage: added\n"
    failsNaming root ctx "signed-index" [T.pack (index arch) <> " does not match Release"]
    restore
    put (pool arch) "other\n"
    failsNaming root ctx "signed-index" [T.pack (deb arch) <> " does not match the signed"]
    writeIndexes
    failsNaming root ctx "signed-index" [T.pack (deb arch) <> " does not match its Manifest record"]
  restore
  assertEq "passes again" Nothing =<< realFailure root ctx desktopKey "signed-index"
