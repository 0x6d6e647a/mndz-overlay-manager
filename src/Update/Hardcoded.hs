{-# LANGUAGE OverloadedStrings #-}

module Update.Hardcoded
  ( hardcodedPolicies,
    lookupPolicy,
    lookupHardcoded,
    lookupArches,
    isAccountPackage,
    storytoldCraftAppNames,
    isStorytoldCraftApp,
    isInstallTreePackage,
  )
where

import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Update.Types
  ( CargoSource (..),
    EcosystemSpec (..),
    Feed (..),
    PackageKey (..),
    PackagePolicy (..),
    ReleaseChannel (..),
    UpdateSource (..),
    UpdateTechnique (..),
    splitPackageKey,
  )

-- | Hardcoded package → source + technique policy (no inference).
hardcodedPolicies :: Map PackageKey PackagePolicy
hardcodedPolicies =
  Map.fromList
    [ renamed
        "dev-lang/bun-bin"
        (GitHub "oven-sh" "bun" "bun-v")
        prebuiltArches,
      renamed
        "dev-lang/deno-bin"
        (GitHub "denoland" "deno" "v")
        prebuiltArches,
      renamed
        "dev-util/grok-build-bin"
        ( Http
            { httpPrimary = "https://x.ai/cli/stable",
              httpFallback =
                Just
                  "https://storage.googleapis.com/grok-build-public-artifacts/cli/stable"
            }
        )
        prebuiltArches,
      renamed
        "dev-util/grok-bot-bin"
        ( HttpJson
            { httpJsonFeeds =
                [ Feed (Just "amd64") "https://api2.cursor.sh/updates/api/download/stable/linux-x64/sand",
                  Feed (Just "arm64") "https://api2.cursor.sh/updates/api/download/stable/linux-arm64/sand"
                ],
              httpJsonField = "version"
            }
        )
        prebuiltArches,
      channelPolicy
        "dev-util/claude-code-bin"
        [ ReleaseChannel
            { rcLabel = "latest",
              rcSource = claudeCodeFeed "latest"
            },
          ReleaseChannel
            { rcLabel = "stable",
              rcSource = claudeCodeFeed "stable"
            }
        ],
      renamed
        "dev-util/claude-desktop-bin"
        ( AptIndex
            { aptPackage = "claude-desktop",
              aptIndexFeeds =
                [ Feed (Just "amd64") "https://downloads.claude.ai/claude-desktop/apt/stable/dists/stable/main/binary-amd64/Packages",
                  Feed (Just "arm64") "https://downloads.claude.ai/claude-desktop/apt/stable/dists/stable/main/binary-arm64/Packages"
                ]
            }
        )
        prebuiltArches,
      policy
        "sec-keys/openpgp-keys-anthropic-claude-code"
        ( Http
            { httpPrimary = "https://downloads.claude.ai/keys/claude-code.asc",
              httpFallback = Nothing
            }
        )
        ( Unsupported
            "Anthropic publishes the signing key at an unversioned URL; a key change is a manual bump"
        ),
      renamed
        "dev-util/kiro-cli-bin"
        ( HttpJson
            { httpJsonFeeds =
                [Feed Nothing "https://desktop-release.q.us-east-1.amazonaws.com/latest/manifest.json"],
              httpJsonField = "version"
            }
        )
        prebuiltArches,
      renamed
        "dev-util/kiro-ide-bin"
        ( HttpJson
            { httpJsonFeeds =
                [ Feed (Just "amd64") "https://prod.download.desktop.kiro.dev/stable/metadata-linux-x64-stable.json",
                  Feed (Just "arm64") "https://prod.download.desktop.kiro.dev/stable/metadata-linux-arm64-stable.json"
                ],
              httpJsonField = "currentRelease"
            }
        )
        prebuiltArches,
      renamed
        "net-analyzer/witen-warden-bin"
        ( Http
            { httpPrimary = "https://www.witenlabs.com/api/releases/warden/version",
              httpFallback = Nothing
            }
        )
        ["amd64"],
      renamed
        "dev-lisp/qlot"
        (GitHub "fukamachi" "qlot" "")
        ["amd64", "ppc", "ppc64", "riscv", "sparc", "x86", "x64-macos"],
      policy
        "dev-build/node-gyp"
        (Npm "node-gyp")
        (DepsAndAssets NpmEco),
      policy
        "dev-db/dolt"
        (GitHub "dolthub" "dolt" "v")
        (DepsAndAssets (Go (Just "go"))),
      policy
        "dev-util/beads"
        (GitHub "gastownhall" "beads" "v")
        (DepsAndAssets (Go Nothing)),
      policy
        "dev-util/crush"
        (GitHub "charmbracelet" "crush" "v")
        (DepsAndAssets (Go Nothing)),
      policy
        "dev-db/badger"
        (GitHub "dgraph-io" "badger" "v")
        (DepsAndAssets (Go Nothing)),
      policy
        "dev-util/gastown"
        (GitHub "gastownhall" "gastown" "v")
        (DepsAndAssets (Go Nothing)),
      policy
        "dev-util/openspec"
        (Npm "@fission-ai/openspec")
        (DepsAndAssets NpmEco),
      policy
        "dev-util/rulesync"
        (Npm "rulesync")
        (DepsAndAssets NpmEco),
      policyFor
        "dev-util/claude-agent-acp"
        (Npm "@agentclientprotocol/claude-agent-acp")
        (DepsAndAssets NpmEco)
        ["amd64", "arm64"],
      policyFor
        "dev-util/codex-acp"
        (Npm "@agentclientprotocol/codex-acp")
        (DepsAndAssets NpmEco)
        ["amd64"],
      policy
        "dev-util/ralph-tui"
        (GitHub "subsy" "ralph-tui" "v")
        (DepsAndAssets Bun),
      policy
        "dev-util/opencode"
        (GitHub "anomalyco" "opencode" "v")
        (DepsAndAssets Bun),
      policy
        "dev-util/hk"
        (GitHub "jdx" "hk" "v")
        (DepsAndAssets (Cargo Nothing Nothing CargoGitTag)),
      policy
        "dev-util/mise"
        (GitHub "jdx" "mise" "v")
        (DepsAndAssets (Cargo Nothing Nothing CargoGitTag)),
      policy
        "dev-util/usage"
        (GitHub "jdx" "usage" "v")
        (DepsAndAssets (Cargo Nothing (Just "cli") CargoGitTag)),
      policy
        "dev-util/biodiff"
        (GitHub "8051enthusiast" "biodiff" "v")
        (DepsAndAssets (Cargo Nothing Nothing CargoCratesIo)),
      policy
        "dev-util/cargo-llvm-cov"
        (GitHub "taiki-e" "cargo-llvm-cov" "v")
        (DepsAndAssets (Cargo Nothing Nothing CargoGitTagGenerateLock)),
      policy
        "dev-util/cargo-outdated"
        (GitHub "kbknapp" "cargo-outdated" "v")
        (DepsAndAssets (Cargo Nothing Nothing CargoCratesIo)),
      policy
        "dev-util/cargo-update"
        (GitHub "nabijaczleweli" "cargo-update" "v")
        (DepsAndAssets (Cargo Nothing Nothing CargoCratesIo)),
      policyFor
        "dev-util/sccache"
        (GitHub "mozilla" "sccache" "v")
        (DepsAndAssets (Cargo Nothing Nothing CargoCratesIo))
        ["amd64", "arm64", "ppc64", "loong"],
      policyFor
        "dev-util/codex"
        (GitHub "openai" "codex" "rust-v")
        (DepsAndAssets (Cargo (Just "codex-rs") (Just "codex-rs/cli") CargoGitTag))
        ["amd64"],
      policy
        "dev-util/autolith"
        (GitHub "luciusmagn" "autolith" "v")
        (DepsAndAssets Sbcl),
      policy
        "dev-util/codex-as-mcp"
        (GitHub "kky42" "codex-as-mcp" "v")
        (DepsAndAssets (Uv Nothing)),
      policy
        "dev-util/cmake-language-server"
        (GitHub "regen100" "cmake-language-server" "v")
        (DepsAndAssets (Pdm Nothing)),
      policyFor
        "net-analyzer/caddy-analyzer"
        (GitHub "lenny-ts" "caddy-analyzer" "v")
        (DepsAndAssets (Go Nothing))
        ["amd64", "arm", "arm64"],
      policyFor
        "media-gfx/photocraft"
        (GitHub "storytold" "photocraft" "v")
        (DepsAndAssets (Cargo Nothing (Just "apps/photocraft") CargoGitTag))
        ["amd64", "x86", "arm", "arm64", "ppc64", "loong", "riscv", "sparc", "s390"],
      policy
        "media-fonts/craft-fonts"
        (GitHub "storytold" "craft-fonts" "v")
        (Unsupported "storytold/craft-fonts publishes no comparable numeric tag"),
      policyFor
        "app-office/gridcraft"
        (GitHub "storytold" "gridcraft" "v")
        (DepsAndAssets (Cargo Nothing (Just "apps/gridcraft") CargoGitTag))
        craftArches,
      policyFor
        "app-office/wordcraft"
        (GitHub "storytold" "wordcraft" "v")
        (DepsAndAssets (Cargo Nothing (Just "apps/wordcraft") CargoGitTag))
        craftArches,
      policyFor
        "app-office/designcraft"
        (GitHub "storytold" "designcraft" "v")
        (DepsAndAssets (Cargo Nothing (Just "apps/designcraft") CargoGitTag))
        craftArches,
      policyFor
        "app-office/deckcraft"
        (GitHub "storytold" "deckcraft" "v")
        (DepsAndAssets (Cargo Nothing (Just "apps/deckcraft") CargoGitTag))
        craftArches,
      policyFor
        "media-gfx/cadcraft"
        (GitHub "storytold" "cadcraft" "v")
        (DepsAndAssets (Cargo Nothing (Just "apps/cadcraft") CargoGitTag))
        craftArches,
      policyFor
        "media-gfx/figcraft"
        (GitHub "storytold" "figcraft" "v")
        (DepsAndAssets (Cargo Nothing (Just "apps/figcraft") CargoGitTag))
        craftArches,
      policyFor
        "media-gfx/vectorcraft"
        (GitHub "storytold" "vectorcraft" "v")
        (DepsAndAssets (Cargo Nothing (Just "apps/vectorcraft") CargoGitTag))
        craftArches,
      policyFor
        "media-gfx/lightcraft"
        (GitHub "storytold" "lightcraft" "v")
        (DepsAndAssets (Cargo Nothing (Just "apps/lightcraft") CargoGitTag))
        craftArches,
      policyFor
        "media-sound/soundcraft"
        (GitHub "storytold" "soundcraft" "v")
        (DepsAndAssets (Cargo Nothing (Just "apps/soundcraft") CargoGitTag))
        craftArches,
      policyFor
        "media-video/filmcraft"
        (GitHub "storytold" "filmcraft" "v")
        (DepsAndAssets (Cargo Nothing (Just "apps/filmcraft") CargoGitTag))
        craftArches,
      policyFor
        "app-text/pdfcraft"
        (GitHub "storytold" "pdfcraft" "v")
        (DepsAndAssets (Cargo Nothing (Just "apps/pdfcraft") CargoGitTag))
        craftArches,
      policyFor
        "media-video/effectcraft"
        (GitHub "storytold" "effectcraft" "v")
        (DepsAndAssets (Cargo Nothing (Just "apps/effectcraft") CargoGitTag))
        craftArches
    ]
  where
    craftArches =
      ["amd64", "x86", "arm", "arm64", "ppc64", "loong", "riscv", "sparc", "s390"]
    prebuiltArches = ["amd64", "arm64"]
    policy key src tech = policyFor key src tech []
    renamed key src = policyFor key src GitMvAndManifest
    policyFor key src tech arches =
      ( PackageKey key,
        PackagePolicy
          { policySource = src,
            policyTechnique = tech,
            policyArches = arches,
            policyChannels = []
          }
      )
    -- The default (first) channel's source is the policy source.
    channelPolicy key chans =
      ( PackageKey key,
        PackagePolicy
          { policySource = case chans of
              c : _ -> rcSource c
              [] -> Http {httpPrimary = "", httpFallback = Nothing},
            policyTechnique = GitMvAndManifest,
            policyArches = prebuiltArches,
            policyChannels = chans
          }
      )
    claudeCodeFeed channel =
      Http
        { httpPrimary = "https://downloads.claude.ai/claude-code-releases/" <> channel,
          httpFallback = Nothing
        }

lookupPolicy :: PackageKey -> Maybe PackagePolicy
lookupPolicy = (`Map.lookup` hardcodedPolicies)

-- | Source-only lookup (for outdated checks).
lookupHardcoded :: PackageKey -> Maybe UpdateSource
lookupHardcoded key = policySource <$> lookupPolicy key

-- | 'policyArches' of a package; none without a policy.
lookupArches :: PackageKey -> [Text]
lookupArches key = maybe [] policyArches (lookupPolicy key)

-- | Packages in the @acct-user@ and @acct-group@ categories. They declare a
-- system account, have no upstream, and need no update policy.
isAccountPackage :: PackageKey -> Bool
isAccountPackage key = case splitPackageKey key of
  Just (cat, _) -> cat `elem` ["acct-user", "acct-group"]
  Nothing -> False

-- | Storytold craft apps: Cargo GitTag policies whose GitHub owner is
-- @storytold@. They take git crates from the crates tarball's vendored
-- directories, not from @GIT_CRATES@.
storytoldCraftAppNames :: Set Text
storytoldCraftAppNames =
  Set.fromList
    [ pn
    | (key, policy) <- Map.toList hardcodedPolicies,
      GitHub {ghOwner = "storytold"} <- [policySource policy],
      DepsAndAssets Cargo {cargoSource = CargoGitTag} <- [policyTechnique policy],
      Just (_, pn) <- [splitPackageKey key]
    ]

isStorytoldCraftApp :: Text -> Bool
isStorytoldCraftApp pn = pn `Set.member` storytoldCraftAppNames

-- | Bun packages whose archive is the installed @node_modules@ tree, so that
-- the ebuild needs no @bun install@.
isInstallTreePackage :: PackageKey -> Bool
isInstallTreePackage key = key == PackageKey "dev-util/opencode"
