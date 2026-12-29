{-# LANGUAGE OverloadedStrings #-}

-- | Smoke definitions for every overlay package with a hardcoded update
-- policy, and for the account packages, which have none. A floor definition runs the program's version or help option;
-- packages whose seed spec describes a richer smoke carry that one. Every
-- prebuilt package also gets the @layout@ check, which no definition names.
module Smoke.Definitions
  ( smokeDefinitions,
    lookupSmokeDef,
    definitionErrors,
    craftAppDef,
    craftApps,
  )
where

import Control.Monad (unless)
import Data.Aeson (Value (..), decodeStrict, encode, object, (.=))
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString.Lazy qualified as BL
import Data.Char (isDigit, isSpace)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8, encodeUtf8)
import Overlay.Version (comparePV, parseEbuildVersion, renderPV)
import Smoke.Check
  ( Check (..),
    CheckCtx (..),
    Command (..),
    Expect,
    Outcome (..),
    SmokeDef (..),
    Step (..),
    allOf,
    argv,
    check,
    definitionError,
    exitsWith,
    filesExist,
    firstLineIs,
    helpCheck,
    networked,
    outputContains,
    outputContainsPv,
    outputLacks,
    prefixUnsupported,
    shell,
    smokeDef,
    step,
    timeoutAfter,
    versionCheck,
  )
import Text.Read (readMaybe)
import Update.Types (PackageKey (..), mkPackageKey, packageKeyText)

lookupSmokeDef :: PackageKey -> Maybe SmokeDef
lookupSmokeDef = (`Map.lookup` smokeDefinitions)

-- | Invalid definitions, named by package; checked before any smoke work.
definitionErrors :: [Text]
definitionErrors =
  [ k <> ": " <> err
  | (PackageKey k, d) <- Map.toList smokeDefinitions,
    Just err <- [definitionError d]
  ]

smokeDefinitions :: Map PackageKey SmokeDef
smokeDefinitions =
  Map.mapWithKey withLayout . Map.fromList $
    [ -- Floor definitions.
      floorVersion "dev-db/dolt" "dolt" ["version"],
      (PackageKey "dev-lang/bun-bin", bunBinDef),
      floorVersion "dev-util/beads" "bd" ["version"],
      floorVersion "dev-util/crush" "crush" ["--version"],
      floorVersion "dev-util/grok-build-bin" "grok" ["--version"],
      (PackageKey "dev-util/hk", hkDef),
      floorVersion "dev-util/mise" "mise" ["--version"],
      (PackageKey "dev-util/opencode", opencodeDef),
      floorVersion "dev-util/openspec" "openspec" ["--version"],
      (PackageKey "dev-util/ralph-tui", ralphTuiDef),
      floorVersion "dev-util/usage" "usage" ["--version"],
      (PackageKey "media-fonts/craft-fonts", smokeDef (filesExist ["/usr/share/craft-fonts/fonts"]) []),
      -- Seed-spec smokes.
      (PackageKey "dev-build/node-gyp", nodeGypDef),
      (PackageKey "dev-db/badger", badgerDef),
      (PackageKey "dev-lang/deno-bin", denoBinDef),
      (PackageKey "dev-lisp/qlot", qlotDef),
      (PackageKey "dev-util/biodiff", versionAndHelp "biodiff"),
      (PackageKey "dev-util/cargo-llvm-cov", cargoLlvmCovDef),
      (PackageKey "dev-util/cargo-outdated", cargoOutdatedDef),
      (PackageKey "dev-util/cargo-update", cargoUpdateDef),
      (PackageKey "dev-util/rulesync", versionAndHelp "rulesync"),
      (PackageKey "dev-util/sccache", sccacheDef),
      (PackageKey "net-analyzer/caddy-analyzer", caddyAnalyzerDef),
      (PackageKey "dev-util/cmake-language-server", cmakeLanguageServerDef),
      (PackageKey "dev-util/autolith", autolithDef),
      (PackageKey "dev-util/gastown", gastownDef),
      (PackageKey "dev-util/codex", codexDef),
      (PackageKey "dev-util/codex-acp", smokeDef (exactFirstLine "codex-acp" "@agentclientprotocol/codex-acp {PV}") []),
      (PackageKey "dev-util/codex-as-mcp", smokeDef (helpCheck "/usr/bin/codex-as-mcp") []),
      (PackageKey "dev-util/claude-agent-acp", claudeAgentAcpDef),
      (PackageKey "dev-util/claude-code-bin", claudeCodeDef),
      (PackageKey "dev-util/claude-desktop-bin", claudeDesktopDef),
      (PackageKey "sec-keys/openpgp-keys-anthropic-claude-code", anthropicKeyDef),
      (PackageKey "dev-util/grok-bot-bin", grokBotDef),
      (PackageKey "dev-util/kiro-cli-bin", kiroCliDef),
      (PackageKey "dev-util/kiro-ide-bin", kiroIdeDef),
      (PackageKey "net-analyzer/witen-warden-bin", wardenDef),
      -- Account packages.
      (PackageKey "acct-group/witen-warden", accountGroupDef "witen-warden"),
      (PackageKey "acct-group/witen-plugins", accountGroupDef "witen-plugins"),
      (PackageKey "acct-user/witen-warden", wardenUserDef)
    ]
      <> [(mkPackageKey cat name, craftAppDef name) | (cat, name) <- craftApps]

-- | Add the @layout@ check, as the last one, to a package named @-bin@.
withLayout :: PackageKey -> SmokeDef -> SmokeDef
withLayout (PackageKey key) d
  | "-bin" `T.isSuffixOf` key = d {sdChecks = sdChecks d <> (layoutCheck :| [])}
  | otherwise = d

-- | @layout@: the tested version follows the layout rule for prebuilt
-- packages. The script reads Portage's record of its files, and prints a
-- line with the path for every fault.
layoutCheck :: Check
layoutCheck = check "layout" (step (\ctx -> argv ["bash", "-c", layoutWorkload ctx]) (exitsWith 0)) []

-- | The seven rules of the layout check, in order. Each prints at most five
-- faults, so that a package with many misplaced files keeps a readable log.
-- A program file is one that starts with the ELF magic; bash's own @read@
-- finds it without a process per file, which matters for an app with
-- thousands of files. A file that can be run but not read counts as one.
layoutWorkload :: CheckCtx -> Text
layoutWorkload ctx =
  T.unlines
    [ "export LC_ALL=C",
      "record=\"${EPREFIX}/var/db/pkg/" <> packageKeyText (ccKey ctx) <> "-" <> renderPV (ccVersion ctx) <> "/CONTENTS\"",
      "bin=\"${EPREFIX}/usr/bin\"",
      "failed=0",
      "report() {",
      "  [[ $# -eq 0 ]] && return",
      "  failed=1",
      "  [[ $# -gt 5 ]] && echo \"$# faults of one kind, the first 5 are:\" >&2",
      "  printf '%s\\n' \"${@:1:5}\" >&2",
      "}",
      "is_program() {",
      "  local magic=",
      "  if [[ ! -r $1 ]]; then [[ -x $1 ]]; return; fi",
      "  read -r -N 4 magic < \"$1\"",
      "  [[ $magic == $'\\177ELF' ]]",
      "}",
      -- Sets place to the bin folder, to a package's folder, or to nothing.
      "find_place() {",
      "  local root rest",
      "  for root in \"${EPREFIX}/usr/lib\" \"${EPREFIX}/usr/libexec\" \"${EPREFIX}/opt\"; do",
      "    rest=${1#\"$root\"/}",
      "    if [[ $rest != \"$1\" && $rest == */* ]]; then place=$root/${rest%%/*}; return; fi",
      "  done",
      "  place=",
      "  if [[ ${1%/*} == \"$bin\" ]]; then place=$bin; fi",
      "}",
      "if [[ ! -r $record || ! -s $record ]]; then",
      "  report \"no record of installed files: $record\"",
      "  exit 1",
      "fi",
      "declare -A seen commands opt_files",
      "files=0 programs=0 in_opt=0 folders=() opt=() in_usr=() scripts=() links=()",
      "misplaced=() split=() needless=() broken=() astray=()",
      "while read -r kind entry; do",
      "  case $kind in",
      "    obj) path=${entry% * *} ;;",
      "    sym) path=${entry%% -> *} ;;",
      "    dir) path=$entry/ ;;",
      "    *) continue ;;",
      "  esac",
      "  find_place \"$path\"",
      "  if [[ $place == \"${EPREFIX}\"/opt/* && -z ${opt_files[$place]} ]]; then",
      "    opt+=(\"$place\")",
      "    opt_files[$place]=0",
      "  fi",
      "  if [[ $kind != dir && $place == \"$bin\" ]]; then commands[$path]=1; fi",
      "  if [[ $kind == sym && $place == \"$bin\" ]]; then links+=(\"$path\"); fi",
      "  [[ $kind == obj ]] || continue",
      "  files=$((files + 1))",
      "  if [[ $place == \"${EPREFIX}\"/opt/* ]]; then opt_files[$place]=$((${opt_files[$place]} + 1)); fi",
      "  if ! is_program \"$path\"; then",
      "    if [[ $place == \"$bin\" ]]; then scripts+=(\"$path\"); fi",
      "    continue",
      "  fi",
      "  programs=$((programs + 1))",
      "  case $place in",
      "    '') misplaced+=(\"program file outside usr/bin and the folders under usr/lib, usr/libexec and opt: $path\"); continue ;;",
      "    \"${EPREFIX}\"/opt/*) in_opt=1 ;;",
      "    *) in_usr+=(\"program file in usr, although the package has others in opt: $path\") ;;",
      "  esac",
      "  if [[ $place != \"$bin\" && -z ${seen[$place]} ]]; then",
      "    folders+=(\"$place\")",
      "    seen[$place]=1",
      "  fi",
      "done < \"$record\"",
      "echo \"$files files, $programs of them program files\"",
      "if [[ $in_opt -eq 1 && ${#in_usr[@]} -gt 0 ]]; then",
      "  split=(\"${in_usr[@]}\")",
      "elif [[ ${#folders[@]} -gt 1 ]]; then",
      "  split=(\"${folders[@]/#/program files in more than one folder: }\")",
      "fi",
      "for folder in \"${opt[@]}\"; do",
      "  name=${folder##*/}",
      "  if [[ ${opt_files[$folder]} -lt 2 ]]; then",
      "    needless+=(\"opt folder with fewer than two files, but a single program belongs in usr/bin: $folder\")",
      "  fi",
      "  if [[ $name == *[!A-Za-z0-9._+-]* ]]; then",
      "    needless+=(\"opt folder with a character in its name that is not a letter, digit, '.', '_', '+' or '-': $folder\")",
      "  fi",
      "  if [[ -z ${commands[$bin/$name]} ]]; then",
      "    needless+=(\"opt folder without a command of its name in usr/bin: $folder\")",
      "  fi",
      "done",
      "for link in \"${links[@]}\"; do",
      "  if [[ ! -f $link || ! -x $link ]]; then broken+=(\"command that leads to no executable file: $link\"); fi",
      "done",
      "if [[ ${#folders[@]} -gt 0 ]]; then",
      "  for script in \"${scripts[@]}\"; do",
      "    { text=$(< \"$script\"); } 2>/dev/null",
      "    named=0",
      "    for folder in \"${folders[@]}\"; do",
      "      if [[ $text == *\"$folder\" || $text == *\"$folder\"[!A-Za-z0-9._+-]* ]]; then named=1; fi",
      "    done",
      "    [[ $named -eq 1 ]] || astray+=(\"script that does not name the folder with the package's program files: $script\")",
      "  done",
      "fi",
      "report \"${misplaced[@]}\"",
      "report \"${split[@]}\"",
      "report \"${needless[@]}\"",
      "report \"${broken[@]}\"",
      "report \"${astray[@]}\"",
      "if [[ ${#commands[@]} -eq 0 ]]; then report \"no command in $bin\"; fi",
      "exit \"$failed\""
    ]

-- | Every slot installs @bun-\<PV\>@; only slot 0 adds @bun@.
bunBinDef :: SmokeDef
bunBinDef =
  smokeDef
    (check "version" (step (\ctx -> argv ["bun-" <> ccPv ctx, "--version"]) (allOf [exitsWith 0, outputContainsPv])) [])
    []

-- | Version, a script run, and the two update guards. The runs enable
-- @bash-completion@, so the build runs @deno@ to write the completion: a
-- prefix build whose binary still names the host's loader fails there,
-- before any check runs.
denoBinDef :: SmokeDef
denoBinDef =
  smokeDef
    (versionCheck "deno" ["--version"])
    [ check
        "eval"
        (step (const (argv ["deno", "eval", "console.log(Deno.version.deno)"])) (allOf [exitsWith 0, outputContainsPv]))
        [],
      check "update-check" (step (const (shell "printenv DENO_NO_UPDATE_CHECK")) (allOf [exitsWith 0, firstLineIs "1"])) [],
      check "upgrade-guard" (step (const (shell "stat -c %a \"${EPREFIX}/usr/bin/deno\"")) (modesAre 1)) []
    ]
    `withUse` ["dev-lang/deno-bin bash-completion"]

-- | @stat -c %a@ printed @n@ lines, each @555@ in a prefix run, where the
-- prefix owner's tools could otherwise rewrite the files, and @755@
-- natively.
modesAre :: Int -> Expect
modesAre n ctx o = do
  exitsWith 0 ctx o
  unless (got == replicate n want) $
    Left ("modes are " <> T.unwords got <> ", expected " <> T.unwords (replicate n want))
  where
    got = map T.strip (T.lines (oStdout o))
    want
      | T.null (ccEprefix ctx) = "755"
      | otherwise = "555"

floorVersion :: Text -> Text -> [Text] -> (PackageKey, SmokeDef)
floorVersion key prog args = (PackageKey key, smokeDef (versionCheck prog args) [])

versionAndHelp :: Text -> SmokeDef
versionAndHelp prog = smokeDef (versionCheck prog ["--version"]) [helpCheck prog]

-- | @version@: @prog --version@ exits 0 and its first line is @expected@.
exactFirstLine :: Text -> Text -> Check
exactFirstLine prog expected =
  check "version" (step (const (argv [prog, "--version"])) (allOf [exitsWith 0, firstLineIs expected])) []

-- | The 13 Storytold craft apps (category, name).
craftApps :: [(Text, Text)]
craftApps =
  [ ("app-office", "deckcraft"),
    ("app-office", "designcraft"),
    ("app-office", "gridcraft"),
    ("app-office", "wordcraft"),
    ("app-text", "pdfcraft"),
    ("media-gfx", "cadcraft"),
    ("media-gfx", "figcraft"),
    ("media-gfx", "lightcraft"),
    ("media-gfx", "photocraft"),
    ("media-gfx", "vectorcraft"),
    ("media-sound", "soundcraft"),
    ("media-video", "effectcraft"),
    ("media-video", "filmcraft")
  ]

-- | A loader trace of the binary itself, a headless start, a window
-- that takes a link, the setuid sandbox and the AppArmor profile. The trace
-- runs the ELF, not the command, which may be a shell wrapper. The variable
-- is set inside the script because a prefix run sets a command's
-- environment pairs on its login shell, and the path goes through
-- @$EPREFIX@ because shell text is not resolved. A trace exits 0 even when
-- something is missing, so the output is the signal: a missing library and
-- a missing symbol version both report @not found@.
grokBotDef :: SmokeDef
grokBotDef =
  ( smokeDef
      ( check
          "loads"
          ( step
              (const (shell "LD_TRACE_LOADED_OBJECTS=1 \"${EPREFIX}/opt/grok-bot/grok-bot\""))
              (allOf [exitsWith 0, outputLacks "not found"])
          )
          []
      )
      [ electronFonts ["grok-bot", "--version"],
        displayCheck "window" (displayStep "window" grokBotApp [] (const [windowStep grokBotApp, linkStep "grokbot://" "origin=second-instance"])),
        setuidSandbox grokBotApp,
        apparmorProfile grokBotApp
      ]
  )
    { sdExtraAtoms = ["x11-base/xorg-server", "x11-apps/xwininfo"],
      sdAcceptKeywords = apparmorKeywords
    }
    `withUse` (["dev-util/grok-bot-bin apparmor suid", virtualDisplayUse] <> pulseaudioUse <> gtkStackUse <> xdgUtilsUse)

-- | The app logs no line for its window, so the window is found by its
-- title. It logs to its output.
grokBotApp :: DesktopApp
grokBotApp =
  DesktopApp
    { daName = "grok-bot",
      daOptions = [],
      daLog = "$d/app",
      daWindow = "appears 90 'the window \"Grok Bot\"' sh -c 'xwininfo -root -tree 2>/dev/null | grep -qF \"\\\"Grok Bot\\\"\"'"
    }

-- | First line, a traced run that must read the installed update policy, a
-- headless start, a window that takes a link, the setuid sandbox and the
-- AppArmor profile. @--list-extensions@ reads the policy without a display;
-- @--version@ does not read it.
kiroIdeDef :: SmokeDef
kiroIdeDef =
  ( smokeDef
      (exactFirstLine "kiro" "{PV}")
      [ check "policy" (step (const (shell kiroPolicyWorkload)) readsInstalledPolicy) [],
        electronFonts ["kiro", "--verbose"],
        displayCheck "window" (displayStep "window" kiroIdeApp [] (const [windowStep kiroIdeApp, linkStep "kiro://smoke/" "handleProtocolUrl(): kiro://smoke/"])),
        setuidSandbox kiroIdeApp,
        apparmorProfile kiroIdeApp
      ]
  )
    { sdExtraAtoms = ["dev-debug/strace", "x11-base/xorg-server"],
      sdAcceptKeywords = apparmorKeywords
    }
    `withUse` (["dev-util/kiro-ide-bin apparmor suid", virtualDisplayUse] <> pulseaudioUse <> gtkStackUse <> xdgUtilsUse)

-- | With @--verbose@ the command stays attached and logs to its output,
-- which includes its environment, so a script must not export a text that it
-- waits for. The window is ready when its editor has loaded. One window
-- takes most of a container's 64 MB of @/dev/shm@, and a full one ends the
-- app, so the app keeps that memory in @/tmp@.
kiroIdeApp :: DesktopApp
kiroIdeApp =
  DesktopApp
    { daName = "kiro",
      daOptions = ["--verbose", "--disable-dev-shm-usage"],
      daLog = "$d/app",
      daWindow = "logged 90 'window reported ready'"
    }

-- | Trace Kiro's file calls, one file per thread so no call is split into
-- @unfinished@ and @resumed@ lines, and print every line that names a Kiro
-- policy directory. The pattern has no leading slash so that it matches the
-- host's directory and the prefix's alike. The exit status is Kiro's.
kiroPolicyWorkload :: Text
kiroPolicyWorkload =
  T.unlines
    [ "set -e",
      "d=/home/smoke/kiro-policy",
      "rm -rf \"$d\"",
      "mkdir -p \"$d\"",
      "rc=0",
      "strace -f -ff -qq -e trace=%file -e signal=none -o \"$d/t\" kiro --list-extensions >/dev/null || rc=$?",
      "grep -hF 'etc/kiro/' \"$d\"/t.* || true",
      "exit \"$rc\""
    ]

-- | Kiro exits 0, and the trace opens @${EPREFIX}/etc/kiro/policy.json@
-- with a file descriptor as the result. A prefix run must also leave the
-- host's @/etc/kiro@ alone, except for @managed-settings.json@: Kiro
-- hardcodes that path in a checksummed file too, and the package does not
-- install it.
readsInstalledPolicy :: Expect
readsInstalledPolicy ctx o = do
  exitsWith 0 ctx o
  unless (any opened traced) $
    Left ("trace has no successful open of " <> policy)
  case filter hostAccess traced of
    line : _ | not (T.null (ccEprefix ctx)) -> Left ("trace accesses the host's /etc/kiro: " <> line)
    _ -> Right ()
  where
    traced = map T.strip (T.lines (oStdout o))
    policy = ccEprefix ctx <> "/etc/kiro/policy.json"
    hostAccess line = "\"/etc/kiro/" `T.isInfixOf` T.replace "\"/etc/kiro/managed-settings.json\"" "" line
    opened line =
      "openat(" `T.isInfixOf` line
        && ("\"" <> policy <> "\"") `T.isInfixOf` line
        && returnsFd line
    returnsFd line = case T.breakOnEnd " = " line of
      (before, fd) -> not (T.null before) && not (T.null fd) && T.all isDigit fd

-- | Version, a loader trace of the installed runtime's @node@, a V3 session
-- through ACP, and the guards that keep that runtime in use: kiro-cli
-- extracts nothing into home, a prefix turns auto-update off, and a prefix
-- locks the runtime tree. A variable a check needs is set inside its
-- script, because a prefix run's env.d values override a command's
-- environment pairs.
kiroCliDef :: SmokeDef
kiroCliDef =
  smokeDef
    (versionCheck "kiro-cli" ["--version"])
    [ check
        "runtime-loads"
        ( step
            (const (shell (kiroRuntimeDir <> "LD_TRACE_LOADED_OBJECTS=1 \"$rt/node\"\n")))
            (allOf [exitsWith 0, outputLacks "not found"])
        )
        [],
      timeoutAfter 120 $
        check
          "v3-acp"
          ( step
              (const (shell kiroV3AcpWorkload))
              (allOf [outputContains "\"id\":1,\"result\"", outputContains "\"id\":2,\"result\""])
          )
          [],
      check "no-home" (step (const (shell kiroNoHomeWorkload)) (exitsWith 0)) [],
      check "auto-update" (step (const (shell "printenv KIRO_NO_AUTO_UPDATE")) setOnlyInPrefix) [],
      check
        "runtime-lock"
        (step (const (shell (kiroRuntimeDir <> "stat -c %a \"${EPREFIX}/usr/lib/kiro-cli\" \"$rt\"\n"))) (modesAre 2))
        []
    ]

-- | Sets @rt@ to the one runtime directory under
-- @${EPREFIX}/usr/lib/kiro-cli@; none, or more than one, fails.
kiroRuntimeDir :: Text
kiroRuntimeDir =
  T.unlines
    [ "set -- \"${EPREFIX}\"/usr/lib/kiro-cli/*-*/",
      "if [ \"$#\" -ne 1 ] || [ ! -d \"$1\" ]; then",
      "  echo \"expected one runtime directory, found: $*\" >&2",
      "  exit 1",
      "fi",
      "rt=${1%/}"
    ]

-- | Send @initialize@ and @session/new@ to the V3 engine through a FIFO,
-- wait up to 90 seconds for the reply to @session/new@, then close
-- kiro-cli's input and stop it. Offline, GetProfile retries take about 13
-- seconds before the engine starts, and the placeholder key never reaches a
-- network. The exit status is kiro-cli's, which a stop makes 143; the
-- expectation does not read it.
kiroV3AcpWorkload :: Text
kiroV3AcpWorkload =
  T.unlines
    [ "d=\"$HOME/kiro-v3-acp\"",
      "rm -rf \"$d\"",
      "mkdir -p \"$d\"",
      "mkfifo \"$d/in\"",
      "export KIRO_API_KEY=smoke-placeholder KIRO_NO_AUTO_UPDATE=1",
      "kiro-cli acp --agent-engine v3 < \"$d/in\" > \"$d/out\" 2> \"$d/err\" &",
      "pid=$!",
      "exec 3> \"$d/in\"",
      "printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{}}}' >&3",
      "printf '{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{\"cwd\":\"%s\",\"mcpServers\":[]}}\\n' \"$HOME\" >&3",
      "i=0",
      "while [ \"$i\" -lt 90 ] && kill -0 \"$pid\" 2>/dev/null && ! grep -q '\"id\":2,' \"$d/out\"; do",
      "  sleep 1",
      "  i=$((i + 1))",
      "done",
      "exec 3>&-",
      "sleep 1",
      "kill \"$pid\" 2>/dev/null",
      "wait \"$pid\"",
      "rc=$?",
      "cat \"$d/out\"",
      "cat \"$d/err\" >&2",
      "echo \"kiro-cli exited $rc after ${i}s\" >&2",
      "exit \"$rc\""
    ]

-- | kiro-cli used the installed runtime and extracted none into home.
kiroNoHomeWorkload :: Text
kiroNoHomeWorkload =
  T.unlines
    [ "for p in \"$HOME/.local/share/kiro-cli/runtime\" \"$HOME/.local/share/kiro-cli/node\"; do",
      "  if [ -e \"$p\" ]; then echo \"kiro-cli extracted into home: $p\" >&2; exit 1; fi",
      "done"
    ]

-- | @printenv@ finds the variable set to @1@ in a prefix run, and unset
-- natively, where it prints nothing and exits 1.
setOnlyInPrefix :: Expect
setOnlyInPrefix ctx o
  | T.null (ccEprefix ctx) = do
      unless (T.null value) $ Left ("set natively to " <> value)
      exitsWith 1 ctx o
  | otherwise = allOf [exitsWith 0, firstLineIs "1"] ctx o
  where
    value = T.strip (oStdout o)

-- | @fonts@: a headless start reaches Chromium's display check, which comes
-- after font setup, without a fontconfig error. Neither run has a display.
-- The exit status differs between apps and is not checked.
electronFonts :: [Text] -> Check
electronFonts command =
  check
    "fonts"
    (step (const (argv command)) (allOf [outputContains "Missing X server", outputLacks "Fontconfig error"]))
    []

-- | The x86-64-v2 flags claude-code-bin's @REQUIRED_USE@ lists on amd64.
claudeCodeCpuUse :: Text
claudeCodeCpuUse = "dev-util/claude-code-bin cpu_flags_x86_popcnt cpu_flags_x86_sse3 cpu_flags_x86_ssse3 cpu_flags_x86_sse4_1 cpu_flags_x86_sse4_2"

-- | Version, the two update guards, the binary and its loader, the system
-- ripgrep, and whether Anthropic's published key still matches the key
-- package. @verify-sig@ makes every run check the signed checksums of the
-- exact downloads it installs.
claudeCodeDef :: SmokeDef
claudeCodeDef =
  smokeDef
    (exactFirstLine "claude" "{PV} (Claude Code)")
    [ check
        "doctor"
        ( step
            (const (argv ["claude", "doctor"]))
            (allOf [exitsWith 0, outputContains "Auto-updates: disabled (set by env: DISABLE_UPDATES)", outputContains "No installation issues found."])
        )
        [],
      check
        "update-guard"
        (step (const (shell claudeUpdateGuardWorkload)) (allOf [exitsWith 0, outputContains "disabled by your administrator"]))
        [],
      check "loads" (step (shell . claudeLoadsWorkload) loadsFromPrefix) [],
      check "search" (step (const (argv ["claude", "doctor"])) searchesWithSystemRg) [],
      networked (check "key-current" (step (const (shell claudeKeyCurrentWorkload)) keyMatchesPackage) [])
    ]
    `withUse` [claudeCodeCpuUse <> " verify-sig"]

-- | @claude update@ under the guard, then neither of the paths a native
-- install would write. The exit status is the update's.
claudeUpdateGuardWorkload :: Text
claudeUpdateGuardWorkload =
  T.unlines
    [ "claude update",
      "rc=$?",
      "for p in \"$HOME/.local/bin/claude\" \"$HOME/.local/share/claude\"; do",
      "  if [ -e \"$p\" ]; then echo \"claude update wrote $p\" >&2; exit 1; fi",
      "done",
      "exit \"$rc\""
    ]

-- | A loader trace of the installed ELF. A native install has no wrapper
-- directory; a prefix install's command is the wrapper, not the ELF.
claudeLoadsWorkload :: CheckCtx -> Text
claudeLoadsWorkload ctx
  | T.null (ccEprefix ctx) =
      T.unlines
        [ "if [ -e \"${EPREFIX}/usr/libexec/claude-code-bin\" ]; then",
          "  echo \"native install has ${EPREFIX}/usr/libexec/claude-code-bin\" >&2",
          "  exit 1",
          "fi",
          "LD_TRACE_LOADED_OBJECTS=1 \"${EPREFIX}/usr/bin/claude\""
        ]
  | otherwise =
      T.unlines
        [ "w=\"${EPREFIX}/usr/bin/claude\"",
          "if [ \"$(head -c 4 \"$w\")\" = \"$(printf '\\177ELF')\" ]; then",
          "  echo \"$w is an ELF file, not the wrapper\" >&2",
          "  exit 1",
          "fi",
          "LD_TRACE_LOADED_OBJECTS=1 \"${EPREFIX}/usr/libexec/claude-code-bin/claude\""
        ]

-- | The trace exits 0 without a missing library. In a prefix every path
-- it loads, the loader included, is under @${EPREFIX}@.
loadsFromPrefix :: Expect
loadsFromPrefix ctx o = do
  allOf [exitsWith 0, outputLacks "not found"] ctx o
  unless (T.null prefix) $
    case [w | w <- T.words (oStdout o), "/" `T.isPrefixOf` w, not ((prefix <> "/") `T.isPrefixOf` w)] of
      outside : _ -> Left ("the binary loads " <> outside <> " from outside the prefix")
      [] -> Right ()
  where
    prefix = ccEprefix ctx

-- | The @Search:@ line of @claude doctor@ names the system @rg@. The status
-- word on that line varies, so only the path is read.
searchesWithSystemRg :: Expect
searchesWithSystemRg ctx o = do
  exitsWith 0 ctx o
  case filter ("Search:" `T.isInfixOf`) (T.lines (oStdout o <> "\n" <> oStderr o)) of
    [] -> Left "claude doctor printed no Search: line"
    line : _
      | "bundled" `T.isInfixOf` T.toLower line -> Left ("search uses the bundled ripgrep: " <> T.strip line)
      | rg `T.isInfixOf` line -> Right ()
      | otherwise -> Left ("the Search: line does not name " <> rg <> ": " <> T.strip line)
  where
    rg = ccEprefix ctx <> "/usr/bin/rg"

anthropicKeyPackage :: Text
anthropicKeyPackage = "sec-keys/openpgp-keys-anthropic-claude-code"

anthropicKeyFingerprint :: Text
anthropicKeyFingerprint = "31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE"

-- | Download the published key and compare its size and SHA-512 with the
-- Manifest record of the installed key package's version. Exits 1 on a
-- mismatch and 2 when the inputs cannot be read.
claudeKeyCurrentWorkload :: Text
claudeKeyCurrentWorkload =
  T.unlines
    [ "d=\"$HOME/claude-key-current\"",
      "rm -rf \"$d\"",
      "mkdir -p \"$d\"",
      "pkg=" <> anthropicKeyPackage,
      "url=https://downloads.claude.ai/keys/claude-code.asc",
      "if ! wget -q -O \"$d/key.asc\" \"$url\"; then",
      "  echo \"could not download $url\" >&2",
      "  exit 2",
      "fi",
      "cpv=$(portageq best_version \"${EPREFIX}/\" \"$pkg\")",
      "repo=$(portageq get_repo_path \"${EPREFIX}/\" mndz)",
      "if [ -z \"$cpv\" ] || [ -z \"$repo\" ]; then",
      "  echo \"no installed $pkg, or no mndz repository\" >&2",
      "  exit 2",
      "fi",
      "pv=${cpv#\"$pkg\"-}",
      "pv=${pv%-r[0-9]*}",
      "dist=anthropic-claude-code-$pv.asc",
      "record=$(grep \"^DIST $dist \" \"$repo/$pkg/Manifest\")",
      "size=$(wc -c < \"$d/key.asc\")",
      "sum=$(sha512sum \"$d/key.asc\" | cut -d ' ' -f 1)",
      "echo \"installed: $cpv\"",
      "echo \"manifest: $record\"",
      "echo \"published: $dist $size SHA512 $sum\"",
      "case \"$record\" in",
      "  \"DIST $dist $size \"*\" SHA512 $sum\"*) exit 0 ;;",
      "esac",
      "exit 1"
    ]

-- | A mismatch names the key package to bump.
keyMatchesPackage :: Expect
keyMatchesPackage _ o = case oExit o of
  0 -> Right ()
  1 ->
    Left
      ( "the published key differs from the Manifest record; bump "
          <> anthropicKeyPackage
          <> " ("
          <> T.intercalate "; " (T.lines (T.strip (oStdout o)))
          <> ")"
      )
  code -> Left ("key check exited " <> T.pack (show code) <> ": " <> T.strip (oStderr o))

-- | Version, a loader trace, a headless start, a window that takes the
-- sign-in link, the setuid sandbox, the AppArmor profile, the parts of a
-- Cowork VM, and the signed release. No check has an account. @window@ and
-- @setuid-sandbox@ need network because the app shows its window only after
-- the login page has loaded.
claudeDesktopDef :: SmokeDef
claudeDesktopDef =
  ( smokeDef
      (exactFirstLine "claude-desktop" "{PV}")
      [ check
          "loads"
          (step (const (shell "LD_TRACE_LOADED_OBJECTS=1 \"${EPREFIX}/opt/claude-desktop/claude-desktop\"")) loadsFromPrefix)
          [],
        electronFonts ["claude-desktop", "--v=0"],
        networked (displayCheck "window" (displayStep "window" claudeDesktopApp [] claudeDesktopWindowSteps)),
        networked (setuidSandbox claudeDesktopApp),
        apparmorProfile claudeDesktopApp,
        timeoutAfter 180 $
          check
            "cowork"
            (step (const (shell claudeDesktopCoworkWorkload)) (allOf [validatesOk ["firmware", "virtiofsd"], findsCoworkParts, exitsWith 0]))
            [],
        networked . timeoutAfter 900 $
          check
            "signed-index"
            (step (shell . claudeDesktopSignedWorkload . ccPv) (allOf [validatesOk ["signature", "amd64", "arm64"], exitsWith 0]))
            []
      ]
  )
    { sdExtraAtoms = ["dev-debug/strace", "x11-base/xorg-server", "app-crypt/gnupg", anthropicKeyPackage],
      sdAcceptKeywords = apparmorKeywords
    }
    `withUse` ( [ "dev-util/claude-desktop-bin apparmor cowork suid",
                  "x11-libs/libxkbcommon X",
                  virtualDisplayUse
                ]
                  <> pulseaudioUse
                  <> gtkStackUse
                  <> xdgUtilsUse
              )

-- | The app reads managed settings only from the host's @/etc@, so a prefix
-- package installs none.
readsManagedSettings :: CheckCtx -> Bool
readsManagedSettings = T.null . ccEprefix

claudeDesktopApp :: DesktopApp
claudeDesktopApp =
  DesktopApp
    { daName = "claude-desktop",
      daOptions = ["--password-store=basic"],
      daLog = "$XDG_CONFIG_HOME/Claude/logs/main.log",
      daWindow = "logged 90 'main window shown'"
    }

-- | The window, the login page, the managed setting where the app reads it,
-- and a link of the sign-in's scheme that reaches the running app. The app
-- logs @second-instance@ for every second start, with a link or without
-- one, so the step waits for its report on the link.
claudeDesktopWindowSteps :: CheckCtx -> [DisplayStep]
claudeDesktopWindowSteps ctx =
  [windowStep claudeDesktopApp, ("login", ["logged 30 'at the login page'"])]
    <> [("setting", ["logged 10 \"managedKeys: [ 'disableAutoUpdates' ]\""]) | readsManagedSettings ctx]
    <> [linkStep "claude://cowork/smoke" "claudeURLHandler: unrecognized cowork path"]

-- | A desktop app that checks start on a virtual display, without an
-- account.
data DesktopApp = DesktopApp
  { -- | Its command, which also names its directory under @/opt@ and its
    -- AppArmor profile.
    daName :: Text,
    -- | Options of every start.
    daOptions :: [Text],
    -- | The file where it logs, in shell text.
    daLog :: Text,
    -- | The shell command that waits for its main window.
    daWindow :: Text
  }

-- | A name, and the shell commands that must all succeed to reach the step.
-- They can use what the session in 'displayWorkload' defines.
type DisplayStep = (Text, [Text])

windowStep :: DesktopApp -> DisplayStep
windowStep app = ("window", [daWindow app])

-- | Open a link the way a browser does, through the installed menu entry for
-- its scheme, until the running app logs a message that proves it got the
-- link. The link has no target, so the app opens nothing.
linkStep :: Text -> Text -> DisplayStep
linkStep link message = ("link", ["delivered '" <> link <> "' '" <> message <> "'"])

-- | An X server that only has a virtual display.
virtualDisplayUse :: Text
virtualDisplayUse = "x11-base/xorg-server xvfb minimal -xorg -udev -elogind -systemd"

-- | The apps' profiles use @abi/4.0@, which only testing versions have.
apparmorKeywords :: [Text]
apparmorKeywords = ["sec-policy/apparmor-profiles"]

-- | A path in the app's directory, in shell text.
appPath :: DesktopApp -> Text -> Text
appPath app file = "${EPREFIX}/opt/" <> daName app <> "/" <> file

-- | @setuid-sandbox@: without user namespaces, the app must run its setuid
-- helper to show its window. A process of the helper proves that it does: a
-- line of @ps@ that begins with the helper's path, so that the search does
-- not find itself. In a prefix the helper belongs to the prefix's owner and
-- cannot work, so only its mode is read.
setuidSandbox :: DesktopApp -> Check
setuidSandbox app =
  displayCheck "setuid-sandbox" (step (\ctx -> stCommand (byType ctx) ctx) (\ctx -> stExpect (byType ctx) ctx))
  where
    byType ctx
      | T.null (ccEprefix ctx) = starts
      | otherwise = step (const (shell ("stat -c %a \"" <> helper <> "\""))) (allOf [exitsWith 0, firstLineIs "4755"])
    starts = displayStep "setuid-sandbox" app ["--disable-namespace-sandbox"] (const [windowStep app, ("helper", [helperRuns])])
    helper = appPath app "chrome-sandbox"
    helperRuns = "appears 10 \"a process of " <> helper <> "\" sh -c 'ps -eo args | grep -q \"^$0 \"' \"" <> helper <> "\""

-- | @apparmor-profile@: the profile attaches to the installed app, and
-- natively it parses. @-Q@ skips the kernel load and @-K@ the cache, so the
-- parser needs no privilege. A prefix has no parser.
apparmorProfile :: DesktopApp -> Check
apparmorProfile app = check "apparmor-profile" (step (shell . workload) (exitsWith 0)) []
  where
    workload ctx =
      T.unlines $
        [ "profile=\"${EPREFIX}/etc/apparmor.d/" <> daName app <> "\"",
          "app=\"" <> appPath app (daName app) <> "\"",
          "path=$(sed -n 's|^profile .*\"\\(/[^\"]*\\)\".*|\\1|p' \"$profile\")",
          "if [ \"$path\" != \"$app\" ]; then",
          "  echo \"the profile attaches to '$path', not to $app\" >&2",
          "  exit 1",
          "fi",
          "if [ ! -f \"$path\" ] || [ ! -x \"$path\" ]; then",
          "  echo \"the profile attaches to $path, which is not an installed executable\" >&2",
          "  exit 1",
          "fi"
        ]
          <> ["apparmor_parser -Q -K \"$profile\"" | T.null (ccEprefix ctx)]

-- | A check with time for a display, an app's start and its steps.
displayCheck :: Text -> Step -> Check
displayCheck name only = timeoutAfter 240 (check name only [])

-- | Start an app with extra options on a virtual display, for the named
-- check. It passes when the app reaches every step.
displayStep :: Text -> DesktopApp -> [Text] -> (CheckCtx -> [DisplayStep]) -> Step
displayStep name app options steps =
  step
    (shell . displayWorkload (daName app <> "-" <> name) app options . steps)
    (\ctx -> allOf [validatesOk (map fst (steps ctx)), exitsWith 0] ctx)

-- | Start an app on a virtual display, in a D-Bus session and a home of its
-- own, and go through the steps until one fails. Prints @\<step\> ok@ for
-- each one it reaches, and stops waiting when the app exits.
displayWorkload :: Text -> DesktopApp -> [Text] -> [DisplayStep] -> Text
displayWorkload scratch app options steps =
  T.unlines $
    [ "d=\"$HOME/" <> scratch <> "\"",
      "rm -rf \"$d\"",
      "mkdir -p \"$d/home\"",
      "mkdir -m 700 \"$d/run\"",
      "export d HOME=\"$d/home\" XDG_CONFIG_HOME=\"$d/home/.config\" XDG_RUNTIME_DIR=\"$d/run\"",
      "cat > \"$d/session\" <<'SESSION'",
      "log=\"" <> daLog app <> "\"",
      T.unwords (daName app : daOptions app <> options) <> " > \"$d/app\" 2>&1 &",
      "app=$!",
      "# appears SECONDS WHAT COMMAND...: COMMAND succeeds while the app runs.",
      "appears() {",
      "  limit=$1 what=$2 i=0",
      "  shift 2",
      "  while ! \"$@\"; do",
      "    if ! kill -0 \"$app\" 2>/dev/null; then",
      "      tail -n 5 \"$d/app\" >&2",
      "      echo \"the app exited before $what appeared: $(tail -n 1 \"$d/app\")\" >&2",
      "      return 1",
      "    fi",
      "    if [ \"$i\" -ge \"$limit\" ]; then",
      "      tail -n 5 \"$log\" >&2",
      "      echo \"$what did not appear within $limit seconds\" >&2",
      "      return 1",
      "    fi",
      "    sleep 1",
      "    i=$((i + 1))",
      "  done",
      "}",
      "# logged SECONDS TEXT: the app writes TEXT to its log.",
      "logged() {",
      "  appears \"$1\" \"the message '$2'\" grep -aqsF -- \"$2\" \"$log\"",
      "}",
      "# opened LINK: the desktop's launcher finds a menu entry for LINK.",
      "opened() {",
      "  timeout -k 2 30 gio open \"$1\" > \"$d/link\" 2>&1",
      "  rc=$?",
      "  if [ \"$rc\" -ne 0 ]; then",
      "    tail -n 5 \"$d/link\" >&2",
      "    echo \"the launcher exited $rc for $1: $(tail -n 1 \"$d/link\")\" >&2",
      "    return 1",
      "  fi",
      "}",
      "# delivered LINK TEXT: the running app writes TEXT to its log for LINK. An",
      "# app may drop a link that arrives while its page loads, so open it again.",
      "delivered() {",
      "  for try in 1 2 3; do",
      "    opened \"$1\" || return 1",
      "    logged 15 \"$2\" && return 0",
      "    kill -0 \"$app\" 2>/dev/null || return 1",
      "  done",
      "  return 1",
      "}",
      "steps() {"
    ]
      <> concat [["  " <> command <> " || return 1" | command <- commands] <> ["  echo '" <> name <> " ok'"] | (name, commands) <- steps]
      <> [ "}",
           "steps > \"$d/steps\"",
           "rc=$?",
           "kill \"$app\" 2>/dev/null",
           "wait \"$app\"",
           "exit \"$rc\"",
           "SESSION",
           "Xvfb -displayfd 3 -screen 0 1280x800x24 -nolisten tcp 3> \"$d/display\" 2> \"$d/xvfb\" &",
           "xvfb=$!",
           "i=0",
           "while [ ! -s \"$d/display\" ]; do",
           "  if [ \"$i\" -ge 20 ] || ! kill -0 \"$xvfb\" 2>/dev/null; then",
           "    tail -n 5 \"$d/xvfb\" >&2",
           "    echo 'the virtual display did not start' >&2",
           "    kill \"$xvfb\" 2>/dev/null",
           "    exit 1",
           "  fi",
           "  sleep 1",
           "  i=$((i + 1))",
           "done",
           "# The session's services print to its output, so the results are in a file.",
           "DISPLAY=\":$(cat \"$d/display\")\" dbus-run-session -- sh \"$d/session\" >&2",
           "rc=$?",
           "cat \"$d/steps\" 2>/dev/null",
           "kill \"$xvfb\" 2>/dev/null",
           "wait \"$xvfb\"",
           "exit \"$rc\""
         ]

-- | Boot the firmware with software emulation, wait for virtiofsd's socket,
-- and trace the app's start without a display. Prints @firmware ok@ and
-- @virtiofsd ok@, then @part \<path\>@ for each part the app should find, and
-- every traced call that names one. One trace file per thread keeps each
-- call on one line. Needs no KVM, vsock device, account or VM image.
claudeDesktopCoworkWorkload :: Text
claudeDesktopCoworkWorkload =
  T.unlines
    [ "d=\"$HOME/claude-desktop-cowork\"",
      "rm -rf \"$d\"",
      "mkdir -p \"$d/home\" \"$d/share\"",
      "mkdir -m 700 \"$d/run\"",
      "export HOME=\"$d/home\" XDG_CONFIG_HOME=\"$d/home/.config\" XDG_RUNTIME_DIR=\"$d/run\"",
      "case \"$(uname -m)\" in",
      "  aarch64)",
      "    qemu=\"${EPREFIX}/usr/bin/qemu-system-aarch64\"",
      "    machine=virt cpu=cortex-a57",
      "    code=\"${EPREFIX}/usr/share/AAVMF/AAVMF_CODE.fd\"",
      "    vars=\"${EPREFIX}/usr/share/AAVMF/AAVMF_VARS.fd\"",
      "    ;;",
      "  *)",
      "    qemu=\"${EPREFIX}/usr/bin/qemu-system-x86_64\"",
      "    machine=q35 cpu=qemu64",
      "    code=\"${EPREFIX}/usr/share/OVMF/OVMF_CODE_4M.fd\"",
      "    vars=\"${EPREFIX}/usr/share/OVMF/OVMF_VARS_4M.fd\"",
      "    ;;",
      "esac",
      "virtiofsd=\"${EPREFIX}/usr/libexec/virtiofsd\"",
      "# within SECONDS PID COMMAND...: COMMAND succeeds while PID runs.",
      "within() {",
      "  left=$(($1 * 2)) pid=$2",
      "  shift 2",
      "  while ! \"$@\"; do",
      "    if [ \"$left\" -le 0 ] || ! kill -0 \"$pid\" 2>/dev/null; then return 1; fi",
      "    sleep 0.5",
      "    left=$((left - 1))",
      "  done",
      "}",
      "stop() { kill \"$1\" 2>/dev/null; wait \"$1\" 2>/dev/null; }",
      "rc=0",
      "",
      "cat \"$vars\" > \"$d/vars.fd\"",
      "\"$qemu\" -accel tcg -M \"$machine\" -cpu \"$cpu\" -m 256 -display none -monitor none -nic none -serial \"file:$d/serial\" \\",
      "  -drive \"if=pflash,unit=0,format=raw,readonly=on,file=$code\" \\",
      "  -drive \"if=pflash,unit=1,format=raw,file=$d/vars.fd\" > \"$d/qemu\" 2>&1 &",
      "vm=$!",
      "if within 60 \"$vm\" grep -aqs BdsDxe \"$d/serial\"; then",
      "  echo 'firmware ok'",
      "else",
      "  rc=1",
      "  tail -n 5 \"$d/qemu\" >&2",
      "  echo \"the firmware $code did not boot\" >&2",
      "fi",
      "stop \"$vm\"",
      "",
      "\"$virtiofsd\" --socket-path=\"$d/run/virtiofsd\" --shared-dir \"$d/share\" --sandbox none > \"$d/virtiofsd\" 2>&1 &",
      "fs=$!",
      "if within 10 \"$fs\" test -S \"$d/run/virtiofsd\"; then",
      "  echo 'virtiofsd ok'",
      "else",
      "  rc=1",
      "  tail -n 5 \"$d/virtiofsd\" >&2",
      "  echo \"$virtiofsd did not open its socket\" >&2",
      "fi",
      "stop \"$fs\"",
      "",
      "found() {",
      "  for part in \"$qemu\" \"$code\" \"$virtiofsd\"; do",
      "    cat \"$d\"/trace.* 2>/dev/null | grep -aF \"\\\"$part\\\"\" | grep -aqv ' = -1 ' || return 1",
      "  done",
      "}",
      "strace -f -ff -qq -e trace=%file -e signal=none -o \"$d/trace\" claude-desktop --ozone-platform=headless --disable-gpu > \"$d/app\" 2>&1 &",
      "app=$!",
      "within 60 \"$app\" found",
      "stop \"$app\"",
      "printf 'part %s\\n' \"$qemu\" \"$code\" \"$virtiofsd\"",
      "cat \"$d\"/trace.* 2>/dev/null | grep -aE '/(qemu-system-[a-z0-9_]+|(OVMF|AAVMF)_CODE[A-Za-z0-9_]*\\.fd|virtiofsd)\"'",
      "exit \"$rc\""
    ]

-- | The traced calls find every @part@ line's path, and in a prefix run none
-- of them names such a part outside the prefix.
findsCoworkParts :: Expect
findsCoworkParts ctx o =
  case ([p | p <- parts, not (any (finds p) calls)], filter outside calls) of
    (_, call : _) | not (T.null prefix) -> Left ("the app looks for a Cowork part outside the prefix: " <> call)
    (missing@(_ : _), _) -> Left ("the app does not find " <> T.intercalate ", " missing)
    _ | null parts -> Left "the script names no Cowork parts"
    _ -> Right ()
  where
    prefix = ccEprefix ctx
    (parts, calls) = foldMap (\l -> maybe ([], [l]) (\p -> ([p], [])) (T.stripPrefix "part " l)) (T.lines (oStdout o))
    finds p call = quoted p `T.isInfixOf` call && not (" = -1 " `T.isInfixOf` call)
    outside call = or [quoted host `T.isInfixOf` call | p <- parts, Just host <- [T.stripPrefix prefix p]]
    quoted p = "\"" <> p <> "\""

-- | Follow Anthropic's signature to both architectures' downloads: the key
-- package's key signs @Release@, which has the digest of each @Packages@
-- index, which has the digest of each @.deb@. Each @.deb@ must also be the
-- file that the Manifest records. Prints @signature ok@ and
-- @\<architecture\> ok@. The installed download is read from the package
-- step's directory, any other is fetched.
claudeDesktopSignedWorkload :: Text -> Text
claudeDesktopSignedWorkload pv =
  T.unlines
    [ "pv=" <> pv,
      "fingerprint=" <> anthropicKeyFingerprint,
      "base=https://downloads.claude.ai/claude-desktop/apt/stable",
      "d=\"$HOME/claude-desktop-signed\"",
      "rm -rf \"$d\"",
      "mkdir -p \"$d\"",
      "mkdir -m 700 \"$d/gnupg\"",
      "fail() { echo \"$*\" >&2; exit 1; }",
      "get() { wget -q -O \"$2\" \"$base/$1\" || fail \"could not download $base/$1\"; }",
      "digest() { \"$1\" < \"$2\" | cut -d ' ' -f 1; }",
      "",
      "get dists/stable/Release \"$d/Release\"",
      "get dists/stable/Release.gpg \"$d/Release.gpg\"",
      "gpg --homedir \"$d/gnupg\" --batch --quiet --import \"${EPREFIX}/usr/share/openpgp-keys/anthropic-claude-code.asc\"",
      "gpg --homedir \"$d/gnupg\" --batch --status-fd 1 --verify \"$d/Release.gpg\" \"$d/Release\" > \"$d/status\"",
      "# The last field is the primary key.",
      "grep -q \"^\\[GNUPG:\\] VALIDSIG .* $fingerprint\\$\" \"$d/status\" || fail \"Release is not signed by $fingerprint\"",
      "echo 'signature ok'",
      "",
      "manifest=\"$(portageq get_repo_path \"${EPREFIX}/\" mndz)/dev-util/claude-desktop-bin/Manifest\"",
      "for arch in amd64 arm64; do",
      "  index=main/binary-$arch/Packages",
      "  get \"dists/stable/$index\" \"$d/Packages\"",
      "  want=$(awk -v index_file=\"$index\" '/^[^ ]/ { sha256 = ($1 == \"SHA256:\") } sha256 && $3 == index_file { print $1 }' \"$d/Release\")",
      "  [ -n \"$want\" ] && [ \"$want\" = \"$(digest sha256sum \"$d/Packages\")\" ] || fail \"$index does not match Release\"",
      "",
      "  deb=claude-desktop_${pv}_$arch.deb",
      "  file=/var/tmp/smoke-distfiles/$deb",
      "  if [ ! -r \"$file\" ]; then",
      "    file=$d/$deb",
      "    get \"pool/main/c/claude-desktop/$deb\" \"$file\"",
      "  fi",
      "  want=$(awk -v version=\"$pv\" 'BEGIN { RS = \"\" } { entry = \"\\n\" $0 \"\\n\" } index(entry, \"\\nPackage: claude-desktop\\n\") && index(entry, \"\\nVersion: \" version \"\\n\")' \"$d/Packages\" | sed -n 's/^SHA256: //p')",
      "  [ -n \"$want\" ] && [ \"$want\" = \"$(digest sha256sum \"$file\")\" ] || fail \"$deb does not match the signed $index\"",
      "",
      "  record=\"DIST $deb $(wc -c < \"$file\") \"",
      "  case \"$(grep \"^DIST $deb \" \"$manifest\") \" in",
      "    \"$record\"*\" SHA512 $(digest sha512sum \"$file\") \"*) echo \"$arch ok\" ;;",
      "    *) fail \"$deb does not match its Manifest record\" ;;",
      "  esac",
      "  rm -f \"$d/$deb\"",
      "done"
    ]

-- | The installed key file holds exactly Anthropic's one primary key.
anthropicKeyDef :: SmokeDef
anthropicKeyDef =
  ( smokeDef
      ( check
          "fingerprint"
          ( step
              ( const
                  ( shell
                      ( T.unlines
                          [ "d=\"$HOME/anthropic-key\"",
                            "rm -rf \"$d\"",
                            "mkdir -m 700 -p \"$d\"",
                            "gpg --homedir \"$d\" --batch --with-colons --show-keys \"${EPREFIX}/usr/share/openpgp-keys/anthropic-claude-code.asc\""
                          ]
                      )
                  )
              )
              (onePrimaryKey anthropicKeyFingerprint)
          )
          []
      )
      []
  )
    { sdExtraAtoms = ["app-crypt/gnupg"]
    }

-- | @gpg --with-colons@ lists exactly one primary key, with this
-- fingerprint. A primary key's fingerprint is the first @fpr@ record after
-- its @pub@ record.
onePrimaryKey :: Text -> Expect
onePrimaryKey want ctx o = do
  exitsWith 0 ctx o
  let primaries = go (T.lines (oStdout o))
  unless (primaries == [want]) $
    Left ("expected the one primary key " <> want <> ", found: " <> T.intercalate ", " primaries)
  where
    go (l : rest)
      | "pub:" `T.isPrefixOf` l = case dropWhile (not . ("fpr:" `T.isPrefixOf`)) rest of
          f : rest' -> field9 f : go rest'
          [] -> ["(no fingerprint)"]
      | otherwise = go rest
    go [] = []
    field9 f = case drop 9 (T.splitOn ":" f) of
      v : _ -> v
      [] -> ""

-- | The version, then an ACP session that must start the installed
-- @claude@, and the same session with that command hidden, which must
-- start the fallback provider's path instead.
claudeAgentAcpDef :: SmokeDef
claudeAgentAcpDef =
  ( smokeDef
      (exactFirstLine "claude-agent-acp" "{PV}")
      [ timeoutAfter 120 $
          check "acp-session" (step (const (shell claudeAcpSessionWorkload)) (acpExecutes "/usr/bin/claude" [])) [],
        timeoutAfter 120 $
          check "acp-fallback" (step (const (shell claudeAcpFallbackWorkload)) (acpExecutes "/opt/bin/claude" ["/usr/bin/claude"])) []
      ]
  )
    { sdExtraAtoms = ["dev-debug/strace"],
      sdPackageUse = [claudeCodeCpuUse]
    }

-- | A fresh scratch directory @d@ under the check user's home.
acpScratch :: Text -> Text
acpScratch name =
  T.unlines
    [ "d=\"$HOME/" <> name <> "\"",
      "rm -rf \"$d\"",
      "mkdir -p \"$d\""
    ]

-- | Send @initialize@ and @session/new@ through a FIFO under
-- @strace -f -e trace=execve@, wait up to 60 seconds for the reply to
-- @session/new@, then close the adapter's input and stop it. Prints the
-- replies, then every traced @execve@. One trace file per thread keeps
-- each call on one line. The placeholder key never reaches a network.
acpTracedSession :: Text
acpTracedSession =
  T.unlines
    [ "mkfifo \"$d/in\"",
      "export ANTHROPIC_API_KEY=smoke-placeholder",
      "strace -f -ff -qq -e trace=execve -e signal=none -o \"$d/t\" claude-agent-acp < \"$d/in\" > \"$d/out\" 2> \"$d/err\" &",
      "pid=$!",
      "exec 3> \"$d/in\"",
      "printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{}}}' >&3",
      "printf '{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{\"cwd\":\"%s\",\"mcpServers\":[]}}\\n' \"$HOME\" >&3",
      "i=0",
      "while [ \"$i\" -lt 60 ] && kill -0 \"$pid\" 2>/dev/null && ! grep -q '\"id\":2,' \"$d/out\"; do",
      "  sleep 1",
      "  i=$((i + 1))",
      "done",
      "exec 3>&-",
      "sleep 1",
      "kill \"$pid\" 2>/dev/null",
      "wait \"$pid\"",
      "rc=$?",
      "cat \"$d/out\"",
      "grep -h '^execve(' \"$d\"/t.* || true",
      "cat \"$d/err\" >&2",
      "echo \"claude-agent-acp exited $rc after ${i}s\" >&2",
      "exit \"$rc\""
    ]

claudeAcpSessionWorkload :: Text
claudeAcpSessionWorkload = acpScratch "claude-acp-session" <> acpTracedSession

-- | The traced session inside a user and mount namespace the check user
-- creates: a tmpfs on @${EPREFIX}/opt@ holds the installed @claude@ at
-- @${EPREFIX}/opt/bin/claude@, and an empty file without execute
-- permission hides @${EPREFIX}/usr/bin/claude@.
claudeAcpFallbackWorkload :: Text
claudeAcpFallbackWorkload =
  acpScratch "claude-acp-fallback"
    <> T.unlines
      [ ": > \"$d/hidden\"",
        "chmod 644 \"$d/hidden\"",
        "cat > \"$d/inner\" <<'INNER'",
        "if [ ! -d \"${EPREFIX}/opt\" ]; then echo \"no ${EPREFIX}/opt to mount over\" >&2; exit 1; fi",
        "mount -t tmpfs tmpfs \"${EPREFIX}/opt\" || exit 1",
        "mkdir -p \"${EPREFIX}/opt/bin\" || exit 1",
        ": > \"${EPREFIX}/opt/bin/claude\" || exit 1",
        "mount --bind \"${EPREFIX}/usr/bin/claude\" \"${EPREFIX}/opt/bin/claude\" || exit 1",
        "mount --bind \"$d/hidden\" \"${EPREFIX}/usr/bin/claude\" || exit 1"
      ]
    <> acpTracedSession
    <> T.unlines
      [ "INNER",
        "export d",
        "unshare --user --map-root-user --mount sh \"$d/inner\""
      ]

-- | Both replies arrived, the trace executed @${EPREFIX}@ plus @want@, and
-- it never tried any @${EPREFIX}@ plus @avoid@ path.
acpExecutes :: Text -> [Text] -> Expect
acpExecutes want avoid ctx o = do
  outputContains "\"id\":1,\"result\"" ctx o
  outputContains "\"id\":2,\"result\"" ctx o
  unless (any (\l -> call want `T.isPrefixOf` l && " = 0" `T.isSuffixOf` l) traced) $
    Left ("the trace does not execute " <> ccEprefix ctx <> want)
  case [p | p <- avoid, any (call p `T.isPrefixOf`) traced] of
    p : _ -> Left ("the trace executes " <> ccEprefix ctx <> p)
    [] -> Right ()
  where
    traced = filter ("execve(" `T.isPrefixOf`) (map T.strip (T.lines (oStdout o)))
    call p = "execve(\"" <> ccEprefix ctx <> p <> "\""

-- | Gentoo's pulseaudio stack with the flags its @alsa-plugin@ path needs.
pulseaudioUse :: [Text]
pulseaudioUse = ["media-libs/libpulse X", "media-plugins/alsa-plugins pulseaudio"]

-- | Flags of the GTK stack behind @libsecret@'s secret service and Electron
-- apps. Native resolves these from Gentoo's binary packages, which carry
-- them; the prefix builds from source on a profile that does not.
gtkStackUse :: [Text]
gtkStackUse =
  [ "app-crypt/gcr:0 gtk",
    "x11-libs/cairo X",
    "media-libs/libglvnd X",
    "media-libs/freetype harfbuzz"
  ]

-- | @xdg-utils@ builds its manual pages with @xmlto[text]@. Native installs
-- @xdg-utils@ as a binary package and never needs it; the prefix does.
xdgUtilsUse :: [Text]
xdgUtilsUse = ["app-text/xmlto text"]

-- | Append @package.use@ lines to a definition.
withUse :: SmokeDef -> [Text] -> SmokeDef
withUse d uses = d {sdPackageUse = sdPackageUse d <> uses}

-- | @\<name\> --version@ and @\<name\>-cli --version@, offline, no display.
-- The apps' default @USE=X@ needs @libxkbcommon[X]@, and their @xdg-utils@
-- dependency needs 'xdgUtilsUse' in prefix.
craftAppDef :: Text -> SmokeDef
craftAppDef name =
  smokeDef
    (versionCheck name ["--version"])
    [(versionCheck (name <> "-cli") ["--version"]) {ckName = "cli-version"}]
    `withUse` ("x11-libs/libxkbcommon X" : xdgUtilsUse)

badgerDef :: SmokeDef
badgerDef =
  smokeDef
    (check "help" (step (const (argv ["badger", "--help"])) (allOf [exitsWith 0, outputContains "Available Commands"])) [])
    []

-- | Upstream @qlot --version@ exits 255 after printing; that status is accepted.
qlotDef :: SmokeDef
qlotDef =
  smokeDef
    (check "version" (step (const (argv ["qlot", "--version"])) (allOf [exitsWithAny [0, 255], outputContainsPv])) [])
    []

exitsWithAny :: [Int] -> Expect
exitsWithAny codes _ o
  | oExit o `elem` codes = Right ()
  | otherwise = Left ("exited " <> T.pack (show (oExit o)) <> ", expected one of " <> T.pack (show codes))

-- | Version, plus a validation of a configuration that amends @hk:/Config.pkl@
-- and imports @hk:/Builtins.pkl@. A build without its embedded Pkl modules
-- reports a version but rejects both imports. The check starts from empty HK
-- and Pkl caches and sets offline mode, so nothing can be fetched.
hkDef :: SmokeDef
hkDef =
  smokeDef
    (versionCheck "hk" ["--version"])
    [ check
        "embedded-pkl"
        (step (const (shell hkEmbeddedPklWorkload)) (allOf [exitsWith 0, outputContains "is valid"]))
        []
    ]

hkEmbeddedPklWorkload :: Text
hkEmbeddedPklWorkload =
  T.unlines
    [ "set -e",
      "d=/home/smoke/hk-embedded-pkl",
      "rm -rf \"$d\"",
      "mkdir -p \"$d/project\"",
      "cd \"$d/project\"",
      "git init -q .",
      "cat > hk.pkl <<'EOF'",
      "amends \"hk:/Config.pkl\"",
      "import \"hk:/Builtins.pkl\"",
      "",
      "hooks {",
      "  [\"check\"] {",
      "    steps {",
      "      [\"fmt\"] = Builtins.prettier",
      "    }",
      "  }",
      "}",
      "EOF",
      "export HK_CACHE_DIR=\"$d/cache\" HK_PKL_CACHE_DIR=\"$d/pkl-cache\"",
      "export HK_STATE_DIR=\"$d/state\" HK_CONFIG_DIR=\"$d/config\" HK_PKL_OFFLINE=1",
      "hk validate"
    ]

-- | Version, plus a file search through a private server that ends with the
-- command. A build that finds no @rg@ reports a version but fails the search.
-- The directory is outside Git because opencode searches a Git repository
-- with an in-process engine instead of @rg@.
opencodeDef :: SmokeDef
opencodeDef =
  smokeDef
    (versionCheck "opencode" ["--version"])
    [ check
        "search"
        (step (const (shell opencodeSearchWorkload)) (allOf [exitsWith 0, outputContains "\"path\":\"needle-file.txt\""]))
        []
    ]

opencodeSearchWorkload :: Text
opencodeSearchWorkload =
  T.unlines
    [ "set -e",
      "d=/home/smoke/opencode-search",
      "rm -rf \"$d\"",
      "mkdir -p \"$d\"",
      "echo needle > \"$d/needle-file.txt\"",
      "opencode api --standalone get \"/api/fs/find?query=needle&location%5Bdirectory%5D=$d\""
    ]

-- | Version, the bundled skills, the installed @package.json@, and a drawn
-- start screen. @--version@ passes without the skills, the themes or a
-- loadable UI library, so each of the others covers one of those.
ralphTuiDef :: SmokeDef
ralphTuiDef =
  smokeDef
    (versionCheck "ralph-tui" ["--version"])
    [ check "skills" (step (const (argv ["ralph-tui", "skills", "list"])) (allOf [exitsWith 0, outputContains "ralph-tui-prd"])) [],
      check "info" (step (const (argv ["ralph-tui", "info"])) (allOf [exitsWith 0, outputContainsPv])) [],
      timeoutAfter 60 $
        check
          "tui"
          (step (const (shell ralphTuiWorkload)) (allOf [outputContains "drawn", outputLacks "Theme loading failed"]))
          []
    ]

-- | Start the interface in a pseudo-terminal with a bundled theme, and print
-- @drawn@ when its start screen appeared or the end of its output when not.
-- The dummy remote lets it start without an agent or a project. It does not
-- exit by itself, so @timeout@ ends it and its exit status means nothing.
ralphTuiWorkload :: Text
ralphTuiWorkload =
  T.unlines
    [ "d=\"$HOME/ralph-smoke\"",
      "rm -rf \"$d\"",
      "mkdir -p \"$d/.config/ralph-tui\"",
      "cd \"$d\"",
      "export HOME=\"$d\" TERM=xterm-256color",
      "printf '[remotes.smoke]\\nhost = \"127.0.0.1\"\\nport = 1\\ntoken = \"smoke\"\\n' > .config/ralph-tui/remotes.toml",
      "timeout -k 2 20 script -qec 'stty rows 40 cols 120; ralph-tui run --remote-only --theme dracula' out </dev/null >/dev/null 2>&1",
      "if grep -aq 'Getting Started' out; then echo drawn; else tail -c 1500 out; fi"
    ]

-- | Version, a coverage run with Gentoo's Rust, and one with a simulated
-- compiler that bundles its own LLVM tools. The matching Gentoo slot is
-- installed too, so a wrapper that ignores the bundled tools still measures
-- the crate; only the markers the bundled tools leave show which ones ran.
cargoLlvmCovDef :: SmokeDef
cargoLlvmCovDef =
  smokeDef
    (versionCheck "cargo" ["llvm-cov", "--version"])
    [ timeoutAfter 600 $
        check
          "coverage"
          (step (const (argv ["cargo", "new", "--lib", "--vcs", "none", "demo"])) (exitsWith 0))
          [ step
              (const (shell "cd demo && env -u LLVM_COV -u LLVM_PROFDATA cargo llvm-cov"))
              (exitsWith 0)
          ],
      timeoutAfter 600 $
        check
          "bundled-tools"
          (step (const (shell cargoLlvmCovBundledWorkload)) (exitsWith 0))
          [ step
              (const (argv ["ls", cargoLlvmCovBundledDir <> "/markers"]))
              (allOf [exitsWith 0, outputContains "llvm-cov", outputContains "llvm-profdata"])
          ]
    ]

cargoLlvmCovBundledDir :: Text
cargoLlvmCovBundledDir = "/home/smoke/llvm-cov-bundled"

-- | The simulated @rustc@ answers only @--print target-libdir@ itself.
cargoLlvmCovBundledWorkload :: Text
cargoLlvmCovBundledWorkload =
  T.unlines
    [ "set -e",
      "d=" <> cargoLlvmCovBundledDir,
      "rm -rf \"$d\"",
      "mkdir -p \"$d/rustlib/lib\" \"$d/rustlib/bin\" \"$d/markers\"",
      "rustc=$(command -v rustc)",
      "major=$(\"$rustc\" -vV | sed -n 's/^LLVM version: \\([0-9]*\\).*/\\1/p')",
      "cat > \"$d/rustc\" <<EOF",
      "#!/bin/sh",
      "if [ \"\\$*\" = '--print target-libdir' ]; then",
      "  echo '$d/rustlib/lib'",
      "else",
      "  exec '$rustc' \"\\$@\"",
      "fi",
      "EOF",
      "for tool in llvm-cov llvm-profdata; do",
      "  real=\"${EPREFIX}/usr/lib/llvm/$major/bin/$tool\"",
      "  test -x \"$real\"",
      "  cat > \"$d/rustlib/bin/$tool\" <<EOF",
      "#!/bin/sh",
      ": > '$d/markers/$tool'",
      "exec '$real' \"\\$@\"",
      "EOF",
      "done",
      "chmod +x \"$d/rustc\" \"$d/rustlib/bin/llvm-cov\" \"$d/rustlib/bin/llvm-profdata\"",
      "cd \"$d\"",
      "cargo new --lib --vcs none demo",
      "cd demo",
      "env -u LLVM_COV -u LLVM_PROFDATA RUSTC=\"$d/rustc\" cargo llvm-cov"
    ]

-- | Version, plus an offline @configure@ of a minimal addon with the
-- wrapper's variables unset, so its nodedir and python defaults are what
-- node-gyp uses. With nodedir set node-gyp reads the installed headers and
-- never downloads; a default that misses them fails here.
nodeGypDef :: SmokeDef
nodeGypDef =
  smokeDef
    (versionCheck "node-gyp" ["--version"])
    [ timeoutAfter 300 $
        check
          "configure"
          (step (const (shell nodeGypConfigureWorkload)) (exitsWith 0))
          [ step
              (const (argv ["ls", nodeGypConfigureDir <> "/build"]))
              (allOf [exitsWith 0, outputContains "config.gypi"])
          ]
    ]

nodeGypConfigureDir :: Text
nodeGypConfigureDir = "/home/smoke/node-gyp-configure"

nodeGypConfigureWorkload :: Text
nodeGypConfigureWorkload =
  T.unlines
    [ "set -e",
      "d=" <> nodeGypConfigureDir,
      "rm -rf \"$d\"",
      "mkdir -p \"$d\"",
      "cd \"$d\"",
      ": > addon.cc",
      "cat > binding.gyp <<'EOF'",
      "{ \"targets\": [ { \"target_name\": \"addon\", \"sources\": [ \"addon.cc\" ] } ] }",
      "EOF",
      "env -u npm_config_nodedir -u npm_config_python -u PYTHON node-gyp configure"
    ]

cargoOutdatedDef :: SmokeDef
cargoOutdatedDef =
  smokeDef
    (versionCheck "cargo" ["outdated", "--version"])
    [ check "help" (step (const (argv ["cargo", "outdated", "--help"])) (exitsWith 0)) [],
      networked . timeoutAfter 300 $
        check
          "outdated"
          (step (const (argv ["cargo", "new", "--vcs", "none", "demo"])) (exitsWith 0))
          [ step (const (shell "printf 'libc = \"0.1\"\\n' >> demo/Cargo.toml")) (exitsWith 0),
            step
              (const (shell "cd demo && CARGO_HOME=/home/smoke/cargo-home cargo outdated"))
              (allOf [exitsWith 0, outputContains "libc"])
          ]
    ]
    `withUse` gtkStackUse

-- | Version, help, and a local cache check. The cache check compiles one C
-- file twice and builds a @--lib@ crate twice through @RUSTC_WRAPPER@ (a
-- binary crate is not cacheable), against a temporary cache directory and a
-- Unix-socket server, so it needs neither network nor loopback. The first
-- step always stops the server; the second step reads the saved statistics
-- and requires a hit for each language. @dev-lang/rust-bin@ (stable on
-- amd64, so no keyword acceptance) gives the Rust leg a compiler.
sccacheDef :: SmokeDef
sccacheDef =
  ( smokeDef
      (versionCheck "sccache" ["--version"])
      [ helpCheck "sccache",
        timeoutAfter 600 $
          check
            "cache"
            (step (const (shell sccacheWorkload)) (exitsWith 0))
            [step (const (argv ["cat", sccacheStatsFile])) (allOf [exitsWith 0, statsHit "C/C++", statsHit "Rust"])]
      ]
  )
    { sdExtraAtoms = ["dev-lang/rust-bin"]
    }

sccacheStatsFile :: Text
sccacheStatsFile = "/home/smoke/sccache-stats.txt"

-- | Run both workloads, save the statistics, and always stop the server.
-- The exit status reports only a failed compile, not a cache miss.
sccacheWorkload :: Text
sccacheWorkload =
  T.unlines
    [ "export SCCACHE_DIR=/home/smoke/sccache-cache SCCACHE_SERVER_UDS=/home/smoke/sccache.sock",
      "rm -rf \"$SCCACHE_DIR\" demo hello.c hello.o",
      "rc=0",
      "sccache --start-server || rc=1",
      "printf 'int main(void) { return 0; }\\n' > hello.c",
      "sccache gcc -c hello.c -o hello.o || rc=1",
      "sccache gcc -c hello.c -o hello.o || rc=1",
      "cargo new --lib --vcs none demo || rc=1",
      "( cd demo",
      "  export CARGO_INCREMENTAL=0 RUSTC_WRAPPER=sccache",
      "  cargo build && cargo clean && cargo build ) || rc=1",
      "sccache --show-stats > " <> sccacheStatsFile <> " || rc=1",
      "sccache --stop-server || rc=1",
      "exit $rc"
    ]

-- | The statistics list at least one cache hit for the language.
statsHit :: Text -> Expect
statsHit lang _ o =
  case [n | l <- T.lines (oStdout o), Just n <- [hits l]] of
    n : _ | n >= 1 -> Right ()
    n : _ -> Left ("cache hits for " <> lang <> " is " <> T.pack (show n) <> ", expected at least 1")
    [] -> Left ("statistics have no cache hits line for " <> lang)
  where
    prefix = "Cache hits (" <> lang <> ")"
    hits l
      | prefix `T.isPrefixOf` T.strip l = readInt (T.takeWhileEnd (not . isSpace) (T.strip l))
      | otherwise = Nothing
    readInt :: Text -> Maybe Integer
    readInt = readMaybe . T.unpack

cargoUpdateDef :: SmokeDef
cargoUpdateDef =
  smokeDef
    (versionCheck "cargo" ["install-update", "--version"])
    [ check "help" (step (const (argv ["cargo", "install-update", "--help"])) (exitsWith 0)) [],
      check "config-help" (step (const (argv ["cargo", "install-update-config", "--help"])) (exitsWith 0)) []
    ]
    `withUse` gtkStackUse

caddyAnalyzerDef :: SmokeDef
caddyAnalyzerDef =
  smokeDef
    (versionCheck "caddy-analyze" ["--version"])
    [ helpCheck "caddy-analyze",
      check
        "completion"
        (step (const (argv ["caddy-analyze", "completion", "bash"])) (allOf [exitsWith 0, outputContains "caddy-analyze"]))
        [],
      check
        "analyze"
        (step (const (shell ("printf '%s\\n' " <> T.unwords (map quote syntheticLog) <> " > access.log"))) (exitsWith 0))
        [ step
            (const (argv ["caddy-analyze", "--no-auto-download", "-f", "json", "access.log"]))
            (allOf [exitsWith 0, jsonTotalRequests (length syntheticLog)])
        ]
    ]
  where
    quote t = "'" <> t <> "'"

-- | Three Caddy JSON access-log lines.
syntheticLog :: [Text]
syntheticLog =
  [ "{\"level\":\"info\",\"ts\":1763280000." <> i <> ",\"logger\":\"http.log.access\",\"msg\":\"handled request\",\"request\":{\"remote_ip\":\"192.0.2." <> i <> "\",\"client_ip\":\"192.0.2." <> i <> "\",\"proto\":\"HTTP/1.1\",\"method\":\"GET\",\"host\":\"example.test\",\"uri\":\"/page" <> i <> "\",\"headers\":{\"User-Agent\":[\"smoke\"]}},\"bytes_read\":0,\"duration\":0.0012,\"size\":512,\"status\":200,\"resp_headers\":{}}"
  | i <- ["1", "2", "3"]
  ]

-- | Standard output is a JSON object whose @total_requests@ is @n@.
jsonTotalRequests :: Int -> Expect
jsonTotalRequests n _ o =
  case decodeStrict (encodeUtf8 (oStdout o)) of
    Just (Object obj) -> case KM.lookup "total_requests" obj of
      Just (Number x) | x == fromIntegral n -> Right ()
      other -> Left ("total_requests is " <> T.pack (show other) <> ", expected " <> T.pack (show n))
    _ -> Left "output is not a JSON object"

-- | Version, the formatter alone, a server session that uses both @cmake@
-- and @cmake-format@, and a search for bytecode that the build's pdm would
-- leave in the live Python tree.
cmakeLanguageServerDef :: SmokeDef
cmakeLanguageServerDef =
  ( smokeDef
      ( check
          "version"
          ( step
              (const (argv ["cmake-language-server", "--version"]))
              (\ctx -> allOf [exitsWith 0, outputContains ("cmake-language-server " <> ccPv ctx)] ctx)
          )
          []
      )
      [ check
          "format"
          (step (const ((argv ["cmake-format", "-"]) {cmdStdin = "PROJECT( x )\n"})) (allOf [exitsWith 0, firstLineIs "project(x)"]))
          [],
        check
          "session"
          ( step
              (const ((argv ["cmake-language-server"]) {cmdStdin = cmakeSession}))
              (allOf [exitsWith 0, outputContains "add_executable", outputContains "project(x)"])
          )
          [],
        check "no-stray-bytecode" (step (const (shell strayBytecodeWorkload)) (exitsWith 0)) []
      ]
  )
    { -- pdm and these of its dependencies are testing-only in Gentoo.
      sdAcceptKeywords =
        [ "dev-python/pdm",
          "dev-python/dep-logic",
          "dev-python/hishel",
          "dev-python/httpx2",
          "dev-python/pbs-installer",
          "dev-python/unearth"
        ]
    }

-- | A whole language-server session, sent at once: initialize, complete
-- @add_exec@, format @PROJECT( x )@, shut down and exit. Each text has its
-- own document, because @cmake-format@ rejects the incomplete command. The
-- server gets both texts from the messages, so neither file exists, but it
-- runs @cmake-format@ in the document's directory, which must.
cmakeSession :: Text
cmakeSession =
  T.concat . map (lspFrame . object . (("jsonrpc" .= ("2.0" :: Text)) :)) $
    [ request 1 "initialize" ["processId" .= Null, "rootUri" .= Null, "capabilities" .= object []],
      didOpen formatted "PROJECT( x )\n",
      didOpen completed "add_exec\n",
      request 2 "textDocument/completion" [document completed, "position" .= object ["line" .= int 0, "character" .= int 8]],
      request 3 "textDocument/formatting" [document formatted, "options" .= object ["tabSize" .= int 2, "insertSpaces" .= True]],
      ["id" .= int 4, method "shutdown"],
      [method "exit"]
    ]
  where
    formatted = "file:///tmp/CMakeLists.txt"
    completed = "file:///tmp/incomplete.cmake"
    int = id :: Int -> Int
    method name = "method" .= (name :: Text)
    request i name params = ["id" .= int i, method name, "params" .= object params]
    document uri = "textDocument" .= object ["uri" .= (uri :: Text)]
    didOpen uri text =
      [ method "textDocument/didOpen",
        "params" .= object ["textDocument" .= object (opened uri text)]
      ]
    opened uri text =
      [ "uri" .= (uri :: Text),
        "languageId" .= ("cmake" :: Text),
        "version" .= int 1,
        "text" .= (text :: Text)
      ]

-- | One message in the language server protocol's base framing. The length
-- counts bytes, not characters.
lspFrame :: Value -> Text
lspFrame message = "Content-Length: " <> T.pack (show (BL.length body)) <> "\r\n\r\n" <> decodeUtf8 (BL.toStrict body)
  where
    body = encode message

-- | Name every @.pyc@ under @${EPREFIX}/usr/lib/python3.*@ that belongs to a
-- Python version other than its directory's. A free-threaded build may tag
-- its files with or without the @t@ of its directory, so both are accepted.
-- No Python directory at all fails too: there was nothing to search.
strayBytecodeWorkload :: Text
strayBytecodeWorkload =
  T.unlines
    [ "found=0",
      "rc=0",
      "for d in \"${EPREFIX}\"/usr/lib/python3.*; do",
      "  [ -d \"$d\" ] || continue",
      "  found=1",
      "  tag=3${d##*/python3.}",
      "  tag=${tag%t}",
      "  stray=$(find \"$d\" -name '*.cpython-*.pyc' ! -name \"*.cpython-${tag}[.t]*\") || rc=1",
      "  if [ -n \"$stray\" ]; then",
      "    printf '%s\\n' \"$stray\"",
      "    rc=1",
      "  fi",
      "done",
      "if [ \"$found\" -eq 0 ]; then",
      "  echo 'no Python directory to search' >&2",
      "  exit 1",
      "fi",
      "exit \"$rc\""
    ]

-- | @--version@ alone does not prove the relocated helper works; a session
-- start (stopped after five seconds by its own @timeout@) must not report a
-- missing helper under the Portage work directory.
autolithDef :: SmokeDef
autolithDef =
  ( smokeDef
      ( check
          "version"
          (step (const (argv ["autolith", "--version"])) (allOf [exitsWith 0, installedVersion]))
          []
      )
      [ installedCheck 30 "active" [exitsWith 0, outputContains "(:SBCL-GENERATIONS-IMAGE-PROBE"],
        installedCheck 30 "recovery" [exitsWith 0, outputContains "(:RECOVERY-PROBE"],
        installedCheck 30 "inputs" [exitsWith 0],
        installedCheck 30 "runtime-data" [exitsWith 0, firstLineIs "{PV}"],
        installedCheck 30 "git-parity" [exitsWith 0],
        installedCheck 30 "clone" [exitsWith 0],
        installedCheck 600 "forced-failure" [forcedFailure],
        installedCheck
          600
          "explicit-recovery"
          [ exitsWith 0,
            outputContains "Starting clean committed source",
            outputContains "Pristine checkout at",
            installedVersion
          ],
        timeoutAfter 30 $
          check
            "bootstrap"
            (step (const (argv ["/usr/share/autolith/script/bootstrap"])) (allOf [exitsWith 1, outputContains "Re-emerge dev-util/autolith"]))
            [],
        installedCheck 600 "registry" [exitsWith 0, outputContains "Default registry and installed search worker OK"],
        installedCheck 60 "lodes" [exitsWith 0, outputContains "Lodes OK"]
      ]
  )
    { sdPackageUse = ["dev-lisp/sbcl source"]
    }
  where
    -- Upstream stopped recovering automatically in 0.72.0, and an earlier
    -- version stays in the overlay for lanes that cannot run the newest.
    forcedFailure ctx
      | recoversAutomatically =
          allOf
            [ exitsWith 0,
              outputContains "Active Autolith exited with status 86.",
              outputContains "Starting clean committed source",
              outputContains "Pristine checkout at",
              installedVersion
            ]
            ctx
      | otherwise =
          allOf
            [ exitsWith 86,
              outputContains "Injected active execution failure (86)",
              outputContains "Run autolith --pristine to start a pristine session.",
              outputLacks "Starting clean committed source"
            ]
            ctx
      where
        recoversAutomatically =
          comparePV (ccVersion ctx) (parseEbuildVersion "0.72.0") == Just LT
    installedVersion ctx outcome
      | expected `elem` map T.strip (T.lines (oStdout outcome)) = Right ()
      | otherwise = Left ("expected version line " <> expected)
      where
        expected = "autolith version " <> ccPv ctx
    installedCheck seconds name expectations =
      timeoutAfter seconds $
        check
          name
          (step (const (argv ["bash", "-c", dispatch, "autolith-smoke", name])) (allOf expectations))
          []
    dispatch =
      "for check in \"${EPREFIX}\"/usr/lib*/autolith/libexec/installed-check; do "
        <> "if test -x \"$check\"; then exec \"$check\" "
        <> "\"$@\"; fi; done; echo 'Autolith installed-check is missing' >&2; exit 1"

gastownDef :: SmokeDef
gastownDef =
  smokeDef
    (versionCheck "gt" ["version"])
    [ timeoutAfter 300 $
        check
          "town"
          (step (const (argv ["dolt", "config", "--global", "--add", "user.name", "Gastown Smoke"])) (exitsWith 0))
          [ step (const (argv ["dolt", "config", "--global", "--add", "user.email", "smoke@example.invalid"])) (exitsWith 0),
            step (const (argv ["gt", "install", "/home/smoke/town", "--name", "smoke"])) (exitsWith 0),
            step
              (const (shell "cd /home/smoke/town && gt status"))
              (allOf [exitsWith 0, outputContains "smoke", outputContainsCI "dolt"])
          ]
    ]

outputContainsCI :: Text -> Expect
outputContainsCI needle _ o
  | T.toLower needle `T.isInfixOf` T.toLower (oStdout o <> oStderr o) = Right ()
  | otherwise = Left ("output does not mention " <> needle)

codexDef :: SmokeDef
codexDef =
  smokeDef
    (versionCheck "codex" ["--version"])
    [ check
        "completion"
        (step (const (argv ["codex", "completion", "bash"])) (allOf [exitsWith 0, outputContains "_codex()"]))
        [],
      helpCheck "codex-code-mode-host"
    ]

-- | Safe version smoke with the daemon stopped: @validate@ may report an
-- overall failure, but the four static parts must be ok. The runs enable
-- @apparmor@, and the installed profile must parse: @-Q@ skips the kernel
-- load and @-K@ the cache, so the parser needs no privilege.
wardenDef :: SmokeDef
wardenDef =
  -- The configuration is readable by root and the witen-warden group only.
  prefixUnsupported "it is a root firewall service and runs the host's /usr/sbin/nft" $
    ( smokeDef
        (exactFirstLine "warden" "warden {PV}")
        [ check
            "version-json"
            (step (const (argv ["warden", "version", "--json"])) (\ctx -> allOf [exitsWith 0, outputContains ("\"version\":\"" <> ccPv ctx <> "\"")] ctx))
            [],
          check
            "validate"
            (step (const (argv ["warden", "validate"])) (validatesOk ["config", "config_schema", "actuator", "firewall_nft"]))
            [],
          check
            "apparmor-profile"
            (step (const (argv ["apparmor_parser", "-Q", "-K", "/etc/apparmor.d/usr.bin.warden"])) (exitsWith 0))
            []
        ]
    )
      { sdCheckGroups = ["witen-warden"]
      }
      `withUse` ["net-analyzer/witen-warden-bin apparmor"]

-- | @account@: natively the group exists. A prefix cannot create accounts,
-- so there the installed @sysusers.d@ file must declare it.
accountGroupDef :: Text -> SmokeDef
accountGroupDef name =
  smokeDef (check "account" (step command expect) []) []
  where
    command ctx
      | T.null (ccEprefix ctx) = argv ["getent", "group", name]
      | otherwise = readSysusers ("acct-group-" <> name)
    expect ctx
      | T.null (ccEprefix ctx) = exitsWith 0 ctx
      | otherwise = allOf [exitsWith 0, declares ("group " <> name) isGroup] ctx
    isGroup = \case
      "g" : declared : _ -> declared == name
      _ -> False

-- | @account@: natively the user's groups, home, shell, and home mode. In a
-- prefix, the same values in the installed @sysusers.d@ file. The expected
-- values are written here, so a typo in the ebuild cannot confirm itself.
wardenUserDef :: SmokeDef
wardenUserDef =
  smokeDef (check "account" (step command expect) []) []
  where
    user = "witen-warden"
    plugins = "witen-plugins"
    home = "/var/lib/witen"
    nologin = "/sbin/nologin"
    command ctx
      | T.null (ccEprefix ctx) =
          shell . T.unlines $
            [ "set -e",
              "getent passwd " <> user,
              "id -gn " <> user,
              "id -Gn " <> user,
              "stat -c '%a %U:%G' \"${EPREFIX}" <> home <> "\""
            ]
      | otherwise = readSysusers ("acct-user-" <> user)
    expect ctx o
      | T.null (ccEprefix ctx) = exitsWith 0 ctx o >> nativeAccount (map T.strip (T.lines (oStdout o)))
      | otherwise =
          allOf
            [ exitsWith 0,
              declares ("user " <> user <> " with home " <> home <> " and shell " <> nologin) isUser,
              declares (user <> " as a member of " <> plugins) (== ["m", user, plugins])
            ]
            ctx
            o
    nativeAccount = \case
      [passwd, primary, groups, homeStat] -> do
        let (gotHome, gotShell) = case T.splitOn ":" passwd of
              [_, _, _, _, _, h, s] -> (h, s)
              _ -> ("", "")
        same "home" home gotHome
        same "shell" nologin gotShell
        same "primary group" user primary
        unless (plugins `elem` T.words groups) $
          Left (user <> " is not in " <> plugins <> ": " <> groups)
        same "home mode and owner" ("700 " <> user <> ":" <> user) homeStat
      other -> Left ("unexpected account output: " <> T.intercalate " | " other)
    same what want got =
      unless (got == want) $ Left (what <> " is " <> got <> ", expected " <> want)
    isUser = \case
      ["u", name, ids, _, gotHome, gotShell] ->
        name == user && snd (T.breakOnEnd ":" ids) == user && gotHome == home && gotShell == nologin
      _ -> False

-- | Print an account package's installed @sysusers.d@ file.
readSysusers :: Text -> Command
readSysusers name = shell ("cat \"${EPREFIX}/usr/lib/sysusers.d/" <> name <> ".conf\"")

-- | Some line's tab-separated @sysusers.d@ fields satisfy the predicate.
declares :: Text -> ([Text] -> Bool) -> Expect
declares what matches _ o =
  unless (any (matches . T.splitOn "\t") (T.lines (oStdout o))) $
    Left ("sysusers.d file does not declare " <> what)

-- | Each named part has a @\<name\> ok@ line, whatever the overall status.
validatesOk :: [Text] -> Expect
validatesOk parts _ o =
  case [p | p <- parts, not (any (isOk p) (T.lines (oStdout o <> "\n" <> oStderr o)))] of
    [] -> Right ()
    missing -> Left ("not ok: " <> T.intercalate ", " missing)
  where
    isOk p line = case T.words (T.dropWhile isSpace line) of
      name : status : _ -> name == p && T.toLower status == "ok"
      _ -> False
