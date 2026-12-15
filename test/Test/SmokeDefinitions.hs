{-# LANGUAGE OverloadedStrings #-}

-- | Unit coverage for the per-package smoke definitions with a fake exec.
module Test.SmokeDefinitions (tests) where

import Control.Monad (forM_)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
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
import Smoke.Definitions (craftApps, definitionErrors, smokeDefinitions)
import Test.Assert (assertEq, assertTrue)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.Hardcoded (hardcodedPolicies)
import Update.Types (PackageKey (..))

tests :: TestTree
tests =
  testGroup
    "SmokeDefinitions"
    [ testCase "definitions cover exactly the hardcoded policies" $
        assertEq "keys" (Map.keys hardcodedPolicies) (Map.keys smokeDefinitions),
      testCase "check names are unique within each definition" $
        assertEq
          "duplicates"
          []
          [ k
          | (k, d) <- Map.toList smokeDefinitions,
            let names = map ckName (NE.toList (sdChecks d)),
            length names /= length (Map.keys (Map.fromList [(n, ()) | n <- names]))
          ],
      testCase "only cargo-outdated declares network" $
        assertEq
          "networked"
          [PackageKey "dev-util/cargo-outdated"]
          [k | (k, d) <- Map.toList smokeDefinitions, any ckNetwork (sdChecks d)],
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
        assertTrue "keywords" ("dev-python/pdm" `elem` sdAcceptKeywords (def "dev-util/cmake-language-server")),
      testCase "USE lines and check groups where Gentoo defaults fall short" testUseAndGroups,
      testCase "kiro-ide: first line is the PV" testKiroIde,
      testCase "kiro-ide: policy and fonts checks" testKiroIdeChecks,
      testCase "kiro-ide: the policy check reads the installed file" testKiroIdePolicy,
      testCase "grok-bot: files, loader trace and fonts checks" testGrokBot,
      testCase "grok-bot: loader trace and fonts fail independently" testGrokBotFailures,
      testCase "witen-warden: validate may fail overall but parts must be ok" testWarden,
      testCase "opencode: offline file search" testOpencode,
      testCase "sccache: version, help, and a cache check with C and Rust hits" testSccache,
      testCase "sccache: a missed second compile fails the cache check" testSccacheMiss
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
        ["/usr/share/autolith/script/bootstrap"] -> Outcome 1 "" "Re-emerge dev-util/autolith"
        _ -> ok ""
  (rs, cmds, net) <- runDef "dev-util/autolith" "0.72.2" respond
  assertEq "passes" [] (failedCheckNames rs)
  assertTrue "offline" ("attach" `notElem` net)
  assertEq "one command per check" 11 (length cmds)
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

testKiroIde :: IO ()
testKiroIde = do
  let respond version = kiroRespond version (ok (policyOpen "/etc/kiro/policy.json" "26")) displayMissing
  (rs, _, _) <- runDef "dev-util/kiro-ide-bin" "1.4.178" (respond "1.4.178\n5cce6a0\nx64")
  assertEq "passes" [] (failedCheckNames rs)
  (rs', _, _) <- runDef "dev-util/kiro-ide-bin" "1.4.178" (respond "Kiro 1.4.178\n")
  assertEq "first line must equal PV" ["version"] (failedCheckNames rs')

-- | Fake Kiro: the version output, the policy check's printed trace lines,
-- and the headless start.
kiroRespond :: Text -> Outcome -> Outcome -> Command -> Outcome
kiroRespond version policy fonts cmd = case cmdArgv cmd of
  ["kiro", "--version"] -> ok version
  ["kiro", "--verbose"] -> fonts
  ["sh", "-c", script] | "strace" `T.isInfixOf` script -> policy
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
  let d = def "dev-util/kiro-ide-bin"
      respond = kiroRespond "1.6.8\n" (ok (policyOpen "/etc/kiro/policy.json" "26"))
      run = runDef "dev-util/kiro-ide-bin" "1.6.8" . respond
  assertEq "checks" ["version", "policy", "fonts"] (map ckName (NE.toList (sdChecks d)))
  assertTrue "offline" (not (any ckNetwork (sdChecks d)))
  assertEq "strace is the only extra atom" ["dev-debug/strace"] (sdExtraAtoms d)
  (rs, cmds, net) <- run displayMissing
  assertEq "passes" [] (failedCheckNames rs)
  assertTrue "offline run" ("attach" `notElem` net)
  assertTrue
    "traces the CLI's file calls one file per thread"
    (any (any ("strace -f -ff -qq -e trace=%file -e signal=none -o \"$d/t\" kiro --list-extensions" `T.isInfixOf`) . snd) cmds)
  assertTrue "headless start" ((60, ["kiro", "--verbose"]) `elem` cmds)
  assertTrue "any exit status" . null . failedCheckNames . fst3 =<< run displayMissing {oExit = 1}
  (fontErr, _, _) <- run fontconfigError
  assertEq "fontconfig error fails only fonts" ["fonts"] (failedCheckNames fontErr)
  (early, _, _) <- run (Outcome 1 "" "Error: something else\n")
  assertEq "stop before the display check fails only fonts" ["fonts"] (failedCheckNames early)

testKiroIdePolicy :: IO ()
testKiroIdePolicy = do
  let prefixed = prefixRoot <> "/etc/kiro/policy.json"
      native = runDefIn (ctxFor "dev-util/kiro-ide-bin" "1.6.8") . policyRun
      prefix = runDefIn (prefixCtxFor "dev-util/kiro-ide-bin" "1.6.8") . policyRun
      policyRun policy = kiroRespond "1.6.8\n" policy displayMissing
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

-- | Fake grok-bot: the loader trace and the headless start.
grokBotRespond :: Outcome -> Outcome -> Command -> Outcome
grokBotRespond loads fonts cmd = case cmdArgv cmd of
  ["grok-bot", "--version"] -> fonts
  ["sh", "-c", script] | "LD_TRACE_LOADED_OBJECTS" `T.isInfixOf` script -> loads
  _ -> ok ""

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
  let d = def "dev-util/grok-bot-bin"
      checks = NE.toList (sdChecks d)
  assertEq "checks" ["files", "loads", "fonts"] (map ckName checks)
  assertTrue "offline" (not (any ckNetwork checks))
  forM_ [c | c <- checks, ckName c == "loads"] $ \c -> do
    let cmd = stCommand (NE.head (ckSteps c)) (ctxFor "dev-util/grok-bot-bin" "1.6.0")
    assertEq "loads sets no environment pairs" [] (cmdEnv cmd)
    assertTrue
      "loads traces the ELF through $EPREFIX"
      (any ("LD_TRACE_LOADED_OBJECTS=1 \"${EPREFIX}/opt/Grok Bot/grok-bot\"" `T.isInfixOf`) (cmdArgv cmd))
  forM_ [ctxFor, prefixCtxFor] $ \ctxOf -> do
    (rs, cmds, net) <- runDefIn (ctxOf "dev-util/grok-bot-bin" "1.6.0") (grokBotRespond cleanTrace displayMissing {oExit = 1})
    assertEq "passes" [] (failedCheckNames rs)
    assertTrue "offline run" ("attach" `notElem` net)
    assertTrue "headless start runs the command" ((60, ["grok-bot", "--version"]) `elem` cmds)

testGrokBotFailures :: IO ()
testGrokBotFailures = do
  let run loads fonts = failedCheckNames . fst3 <$> runDefIn (prefixCtxFor "dev-util/grok-bot-bin" "1.6.0") (grokBotRespond loads fonts)
      hostLoader =
        T.unlines
          [ "/lib64/libc.so.6: version `GLIBC_2.25' not found (required by /home/prefix/gentoo/opt/Grok Bot/grok-bot)",
            "\tlibc.so.6 => /lib64/libc.so.6 (0x00007f0c19c00000)"
          ]
      missingLib = "\tlibgtk-3.so.0 => not found\n"
  assertEq "missing symbol version fails only loads" ["loads"] =<< run (ok hostLoader) displayMissing
  assertEq "missing library fails only loads" ["loads"] =<< run (ok missingLib) displayMissing
  assertEq "loader error status fails only loads" ["loads"] =<< run (Outcome 127 "" "") displayMissing
  assertEq "fontconfig error fails only fonts" ["fonts"] =<< run cleanTrace fontconfigError
  assertEq "no display report fails only fonts" ["fonts"] =<< run cleanTrace (Outcome 1 "" "Trace/breakpoint trap\n")

fst3 :: (a, b, c) -> a
fst3 (a, _, _) = a

testBunBin :: IO ()
testBunBin = do
  (rs, cmds, _) <- runDef "dev-lang/bun-bin" "1.4.2" (\_ -> ok "1.4.2")
  assertEq "passes" [] (failedCheckNames rs)
  assertEq "slotted name" [["bun-1.4.2", "--version"]] (map snd cmds)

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

testUseAndGroups :: IO ()
testUseAndGroups = do
  let uses k = sdPackageUse (def k)
  assertTrue "craft apps" (all (\(c, n) -> "x11-libs/libxkbcommon X" `elem` uses (c <> "/" <> n)) craftApps)
  assertTrue "grok-bot pulseaudio" ("media-plugins/alsa-plugins pulseaudio" `elem` uses "dev-util/grok-bot-bin")
  assertTrue "kiro-ide pulseaudio" ("media-libs/libpulse X" `elem` uses "dev-util/kiro-ide-bin")
  -- Flags the prefix needs when it builds from source what native takes
  -- from Gentoo's binary packages.
  assertTrue "craft apps xmlto" (all (\(c, n) -> "app-text/xmlto text" `elem` uses (c <> "/" <> n)) craftApps)
  let gtkStack = ["app-crypt/gcr:0 gtk", "x11-libs/cairo X", "media-libs/libglvnd X", "media-libs/freetype harfbuzz"]
  forM_ ["dev-util/cargo-outdated", "dev-util/cargo-update", "dev-util/grok-bot-bin", "dev-util/kiro-ide-bin"] $ \k ->
    assertTrue (T.unpack k <> " GTK stack") (all (`elem` uses k) gtkStack)
  assertTrue "grok-bot xmlto" ("app-text/xmlto text" `elem` uses "dev-util/grok-bot-bin")
  assertEq "autolith" ["dev-lisp/sbcl source"] (uses "dev-util/autolith")
  assertTrue "claude-code CPU flags" (any ("cpu_flags_x86_avx2" `T.isInfixOf`) (uses "dev-util/claude-agent-acp"))
  assertEq "warden group" ["witen-warden"] (sdCheckGroups (def "net-analyzer/witen-warden-bin"))
  assertEq
    "no other package joins a group"
    [PackageKey "net-analyzer/witen-warden-bin"]
    [k | (k, d) <- Map.toList smokeDefinitions, not (null (sdCheckGroups d))]

testWarden :: IO ()
testWarden = do
  let validate =
        T.unlines
          [ "config          ok      /etc/witen/warden.toml",
            "config_schema   ok",
            "actuator        ok",
            "firewall_nft    ok",
            "admin_socket    failed  daemon not running",
            "status: failed"
          ]
      respond out cmd = case cmdArgv cmd of
        ["warden", "--version"] -> ok "warden 0.1.48"
        ["warden", "version", "--json"] -> ok "{\"name\":\"warden\",\"version\":\"0.1.48\"}"
        ["warden", "validate"] -> Outcome 1 out ""
        _ -> ok ""
  (rs, _, _) <- runDef "net-analyzer/witen-warden-bin" "0.1.48" (respond validate)
  assertEq "partial ok passes" [] (failedCheckNames rs)
  (rs', _, _) <- runDef "net-analyzer/witen-warden-bin" "0.1.48" (respond (T.replace "actuator        ok" "actuator        failed" validate))
  assertEq "actuator failure fails" ["validate"] (failedCheckNames rs')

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
