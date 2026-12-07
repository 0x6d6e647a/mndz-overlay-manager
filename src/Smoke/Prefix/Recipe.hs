{-# LANGUAGE OverloadedStrings #-}

-- | Pure renders for the prefix smoke image: a CentOS 7 container holding a
-- RAP Gentoo Prefix, built in two images.
--
-- * The bootstrap image (@smoke-prefix-bootstrap:local@) runs the pinned
--   and patched @bootstrap-prefix.sh@ with ccache in every stage, through a
--   static ccache built in a separate stage.
-- * The refresh image (@smoke-prefix:local@) is built @FROM@ it: it updates
--   @\@world@ against the managed tree, installs ccache and GNU time inside
--   the prefix, and adds an sccache binary built inside the prefix.
--
-- The build context holds the generated repository file, the EPEL key, the
-- patches, the prefix environment wrapper, and the run scripts.
module Smoke.Prefix.Recipe
  ( -- * Layout
    PrefixArch (..),
    lookupPrefixArch,
    prefixEprefix,
    prefixOwner,
    prefixOwnerHome,
    prefixEnvWrapper,
    prefixToolchainFile,
    prefixSccacheBinary,
    prefixRustcWrapper,

    -- * Generators
    prefixBootstrapGeneratorId,
    prefixRefreshGeneratorId,

    -- * Build context
    ContextFile (..),
    renderRepoFile,
    renderPrefixEnvWrapper,
    renderBootstrapScript,
    renderRefreshScript,
    toolchainKeySnippet,
    pruneBinpkgKeysLine,

    -- * Recipes
    renderPrefixBootstrapDockerfile,
    renderPrefixRefreshDockerfile,
    renderPrefixCachesExportDockerfile,
    prefixCachesSeed,
    prefixBootstrapContext,
    prefixRefreshContext,
  )
where

import Data.Text (Text)
import Data.Text qualified as T
import Smoke.Prefix.Data
  ( BootstrapPin (..),
    CcachePin (..),
    Mirror (..),
    bootstrapPin,
    bootstrapScriptUrl,
    ccachePin,
    ccacheTarballUrl,
    epelGpgKey,
    mirrorsFor,
    prefixPatches,
  )

-- | One supported host architecture.
data PrefixArch = PrefixArch
  { -- | Host @uname -m@.
    paUname :: String,
    -- | Portage @KEYWORDS@ token.
    paKeywords :: Text,
    -- | Profile under @profiles/@ that the prefix uses.
    paProfile :: Text,
    -- | The prefix @CHOST@.
    paChost :: Text,
    -- | The CPU part of the stage roots' names (@stage2-\<cpu\>-rap-linux-centos7@).
    paCpu :: Text
  }
  deriving (Eq, Show)

-- | Architectures with an official @centos:7@ image and a RAP
-- @kernel-3.2+@ profile; whether the managed tree still has the profile is
-- checked separately.
lookupPrefixArch :: String -> Maybe PrefixArch
lookupPrefixArch = \case
  "x86_64" -> Just (PrefixArch "x86_64" "amd64" "default/linux/amd64/23.0/no-multilib/prefix/kernel-3.2+" "x86_64-pc-linux-gnu" "x86_64")
  "amd64" -> lookupPrefixArch "x86_64"
  "aarch64" -> Just (PrefixArch "aarch64" "arm64" "default/linux/arm64/23.0/prefix/kernel-3.2+" "aarch64-unknown-linux-gnu" "aarch64")
  "arm64" -> lookupPrefixArch "aarch64"
  "ppc64le" -> Just (PrefixArch "ppc64le" "ppc64" "default/linux/ppc64le/23.0/prefix/kernel-3.2+" "powerpc64le-unknown-linux-gnu" "powerpc64le")
  _ -> Nothing

-- | The prefix's @EPREFIX@.
prefixEprefix :: Text
prefixEprefix = "/home/prefix/gentoo"

-- | The unprivileged user owning the prefix (created with the operator's
-- uid).
prefixOwner :: Text
prefixOwner = "prefix"

prefixOwnerHome :: Text
prefixOwnerHome = "/home/prefix"

-- | Runs a command in the prefix's login environment, like @startprefix@
-- without an interactive shell: @mndz-prefix-env [NAME=VALUE...] CMD ARGS@.
prefixEnvWrapper :: Text
prefixEnvWrapper = "/usr/local/bin/mndz-prefix-env"

-- | Written by the refresh layer: @key=@, @glibc=@, @gcc=@ lines.
prefixToolchainFile :: Text
prefixToolchainFile = prefixEprefix <> "/etc/mndz-toolchain"

prefixSccacheBinary :: Text
prefixSccacheBinary = prefixEprefix <> "/opt/mndz-compile/bin/sccache"

prefixRustcWrapper :: Text
prefixRustcWrapper = prefixEprefix <> "/opt/mndz-compile/bin/mndz-rustc-wrapper"

-- | Identity of the bootstrap recipe generator, part of the bootstrap
-- identity.
prefixBootstrapGeneratorId :: Text
prefixBootstrapGeneratorId = "mndz-overlay-manager-smoke-prefix-bootstrap-1"

-- | Identity of the refresh recipe generator.
prefixRefreshGeneratorId :: Text
prefixRefreshGeneratorId = "mndz-overlay-manager-smoke-prefix-refresh-4"

-- | A file of the build context, relative to its root.
data ContextFile = ContextFile
  { cfPath :: FilePath,
    cfBody :: Text,
    cfExecutable :: Bool
  }
  deriving (Eq, Show)

-- | yum repositories for the frozen CentOS 7.9.2009 and EPEL 7, each
-- listing every archive mirror of its family, with package signatures
-- checked. Repository metadata is not signed by the archives.
renderRepoFile :: String -> Text
renderRepoFile uname =
  T.unlines . concat $
    [ repo name ("CentOS-7 - " <> name) "centos" name "file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-7"
    | name <- ["os", "updates", "extras"]
    ]
      <> [repo "epel" "EPEL 7" "epel" "" "file:///etc/pki/rpm-gpg/RPM-GPG-KEY-EPEL-7"]
  where
    repo rid name family sub key =
      ["[mndz-" <> rid <> "]", "name=" <> name]
        <> case [T.replace "${repo}" sub (mBaseUrl m) | m <- mirrorsFor family uname] of
          [] -> []
          first : rest -> ("baseurl=" <> first) : map ("        " <>) rest
        <> ["failovermethod=priority", "enabled=1", "gpgcheck=1", "repo_gpgcheck=0", "gpgkey=" <> key, "skip_if_unavailable=0", ""]

-- | The prefix environment wrapper (see 'prefixEnvWrapper').
renderPrefixEnvWrapper :: Text
renderPrefixEnvWrapper =
  T.unlines
    [ "#!/bin/bash",
      "# Generated by mndz-overlay-manager. Do not edit.",
      "# mndz-prefix-env [NAME=VALUE...] COMMAND [ARG...]: run COMMAND in the",
      "# Gentoo Prefix's login environment, like startprefix without a shell.",
      "EPREFIX=" <> prefixEprefix,
      "vars=()",
      "while [[ $# -gt 0 && $1 == [A-Za-z_]*=* ]]; do vars+=(\"$1\"); shift; done",
      "user=$(id -un)",
      "home=$(getent passwd \"${user}\" | cut -d: -f6)",
      "exec env -i HOME=\"${home:-/}\" USER=\"${user}\" LOGNAME=\"${user}\" TERM=\"${TERM:-dumb}\" \\",
      "  SHELL=\"${EPREFIX}/bin/bash\" EPREFIX=\"${EPREFIX}\" \"${vars[@]}\" \\",
      "  \"${EPREFIX}/bin/bash\" -l -c 'exec \"$@\"' mndz-prefix-env \"$@\""
    ]

-- | Shell that sets @key@, @glibc@, and @gcc@ from the prefix's installed
-- glibc and gcc (@glibc-\<ver\>-gcc\<major\>@), as patch 0008 does.
toolchainKeySnippet :: Text
toolchainKeySnippet =
  T.unlines
    [ "glibc=$(cd \"${EPREFIX}\"/var/db/pkg/sys-libs && ls -d glibc-[0-9]* | sed -e 's/^glibc-//' -e 's/-r[0-9]*$//' | sort -V | tail -n1)",
      "gcc=$(cd \"${EPREFIX}\"/var/db/pkg/sys-devel && ls -d gcc-[0-9]* | sed -e 's/^gcc-//' -e 's/-r[0-9]*$//' | sort -V | tail -n1)",
      "[ -n \"${glibc}\" ] && [ -n \"${gcc}\" ] || { echo 'cannot read the prefix toolchain' >&2; exit 1; }",
      "key=glibc-${glibc}-gcc${gcc%%[._]*}"
    ]

-- | Shell line that prunes the binary-package keys under @root@, keeping the
-- current key directory @current@ (a shell word) and the most recently used
-- other one. Safe under @set -euo pipefail@: @grep -v@ exits 1 when it
-- selects nothing, which is the case whenever only the current key exists.
pruneBinpkgKeysLine :: Text -> Text -> Text
pruneBinpkgKeysLine root current =
  "ls -1td "
    <> root
    <> "/*/ 2>/dev/null | sed 's:/$::' | { grep -vx "
    <> current
    <> " || true; } | tail -n +2 | while read -r old; do rm -rf \"${old}\"; done"

-- | Where build steps bind the durable host copy of the build caches (the
-- @caches@ build context: @ccache/@ and @binpkgs/@).
prefixCachesSeed :: Text
prefixCachesSeed = "/mndz-seed"

-- | Shell line copying the seed's @name@ directory into @target@ without
-- overwriting existing files (@cp -an@).
seedLine :: Text -> Text -> Text
seedLine name target =
  "if [ -d " <> src <> " ]; then cp -an " <> src <> "/. " <> target <> "/; fi"
  where
    src = prefixCachesSeed <> "/" <> name

-- | Like 'seedLine', but only into an entirely empty @target@.
seedIfEmpty :: Text -> Text -> Text
seedIfEmpty name target =
  "{ [ -n \"$(ls -A " <> target <> ")\" ] || " <> seedLine name target <> "; }"

-- | Shell function @logged CMD...@: runs CMD with its full output appended
-- to @${LOG}@ and only progress lines (@* @, @!!! @, @>>> Emerging@) passed
-- on, so BuildKit's per-step log limit never clips what matters; on failure
-- the log's last lines follow.
loggedFunction :: [Text]
loggedFunction =
  [ "logged() {",
    "  local rc",
    "  set +e",
    "  \"$@\" 2>&1 | tee -a \"${LOG}\" | awk '/^\\* |^!!! |^>>> Emerging/ { print \"  \" $0; fflush() }'",
    "  rc=${PIPESTATUS[0]}",
    "  set -e",
    "  if [ \"${rc}\" -ne 0 ]; then",
    "    echo \"mndz: failed with exit ${rc}; last lines of ${LOG}:\" >&2",
    "    tail -n 150 \"${LOG}\" >&2",
    "  fi",
    "  return \"${rc}\"",
    "}"
  ]

-- | Driver of the bootstrap @RUN@, run as root:
--
-- 1. wrap the host compilers with the static ccache and create the
--    masquerade directories of stage 2 and the final prefix;
-- 2. seed the prefix's tree from the bound managed tree (so no snapshot
--    is downloaded), bootstrap stages 1 and 2 as the owner, then mark the
--    tree fresh and unpacked-free so stage 3 does not sync it, and finish;
-- 3. on any exit restore the compilers and delete the masquerade
--    directories (the ccache binary is a bind mount and never in a layer);
-- 4. point the prefix at @/var/db/repos/gentoo@ (bound by later builds and
--    runs), select the profile explicitly, and drop the tree copy.
renderBootstrapScript :: PrefixArch -> Text
renderBootstrapScript arch =
  T.unlines $
    [ "#!/bin/bash",
      "# Generated by mndz-overlay-manager. Do not edit.",
      "set -euo pipefail",
      "EPREFIX=" <> prefixEprefix,
      "OWNER=" <> prefixOwner,
      "CCACHE=/mndz-ccache/bin/ccache",
      "STAGE2=\"${EPREFIX}/stage2-" <> paCpu arch <> "-rap-linux-centos7\"",
      "LOG=/var/tmp/mndz-bootstrap.log",
      "ts() { date -u +%FT%TZ; }"
    ]
      <> loggedFunction
      <> [ "",
           "restore() {",
           "  local c",
           "  for c in gcc g++ c++; do",
           "    if [ -e \"/usr/bin/${c}.mndz-real\" ]; then mv -f \"/usr/bin/${c}.mndz-real\" \"/usr/bin/${c}\"; fi",
           "  done",
           "  rm -rf \"${EPREFIX}/usr/lib/ccache\" \"${STAGE2}/usr/lib/ccache\"",
           "}",
           "trap restore EXIT",
           "",
           "# Host compilers through the static ccache (stage 1 uses them).",
           "for c in gcc g++ c++; do",
           "  mv \"/usr/bin/${c}\" \"/usr/bin/${c}.mndz-real\"",
           "  printf '#!/bin/sh\\nexec %s /usr/bin/%s.mndz-real \"$@\"\\n' \"${CCACHE}\" \"${c}\" > \"/usr/bin/${c}\"",
           "  chmod 0755 \"/usr/bin/${c}\"",
           "done",
           "# Portage's FEATURES=ccache looks in ${EPREFIX}/usr/lib/ccache/bin (stages 2 and 3).",
           "for root in \"${STAGE2}\" \"${EPREFIX}\"; do",
           "  mkdir -p \"${root}/usr/lib/ccache/bin\"",
           "  for c in gcc g++ cc c++ " <> T.unwords [paChost arch <> "-" <> c | c <- ["gcc", "g++", "cc", "c++"]] <> "; do",
           "    ln -sfn \"${CCACHE}\" \"${root}/usr/lib/ccache/bin/${c}\"",
           "  done",
           "done",
           "",
           "# The managed tree instead of a downloaded snapshot.",
           "TREE=\"${EPREFIX}/var/db/repos/gentoo\"",
           "mkdir -p \"${TREE}\"",
           "tar -C /var/db/repos/gentoo --exclude=./.git -cf - . | tar -C \"${TREE}\" -xf -",
           "touch \"${TREE}/.unpacked\"",
           "chown -R \"${OWNER}:\" " <> prefixOwnerHome,
           "# BuildKit's GC may have evicted the build caches: seed them from the",
           "# durable host copy, never overwriting what the cache still holds.",
           seedLine "ccache" "/mndz-ccache/cache",
           seedLine "binpkgs" "/mndz-binpkgs",
           "# The build caches persist across builds (and owners): hand them to the owner.",
           "chown -R \"${OWNER}:\" /mndz-ccache/cache /mndz-binpkgs",
           "",
           "run_bootstrap() {",
           "  logged runuser -u \"${OWNER}\" -- env -i HOME=" <> prefixOwnerHome <> " USER=\"${OWNER}\" LOGNAME=\"${OWNER}\" SHELL=/bin/bash \\",
           "    PATH=/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin \\",
           "    FEATURES=ccache CCACHE_DIR=/mndz-ccache/cache CCACHE_COMPILERCHECK=content CCACHE_MAXSIZE=4G CCACHE_UMASK=002 \\",
           "    MNDZ_BINPKG_ROOT=/mndz-binpkgs USE_CPU_CORES=\"$(nproc)\" \"$@\" \\",
           "    /bin/bash -c 'cd ~ && ./bootstrap-prefix.sh \"$0\" noninteractive' \"${EPREFIX}\"",
           "}",
           "echo \"[$(ts)] mndz: bootstrap stages 1-2\"",
           "run_bootstrap STOP_BOOTSTRAP_AFTER=stage2",
           "# Stage 3 skips its tree sync only for a fresh tree without .unpacked.",
           "rm -f \"${TREE}/.unpacked\"",
           "date -u -R > \"${TREE}/metadata/timestamp\"",
           "echo \"[$(ts)] mndz: bootstrap stage 3\"",
           "run_bootstrap",
           "echo \"[$(ts)] mndz: bootstrap finished\"",
           "",
           "# Repositories are bound at /var/db/repos by later builds and runs.",
           "rm -rf \"${TREE}\"",
           "mkdir -p \"${EPREFIX}/etc/portage/repos.conf\"",
           "printf '%s\\n' '[DEFAULT]' 'main-repo = gentoo' '' '[gentoo]' 'location = /var/db/repos/gentoo' 'auto-sync = no' > \"${EPREFIX}/etc/portage/repos.conf/gentoo.conf\"",
           "ln -sfn /var/db/repos/gentoo/profiles/" <> paProfile arch <> " \"${EPREFIX}/etc/portage/make.profile\"",
           "chown -R \"${OWNER}:\" \"${EPREFIX}/etc/portage\"",
           "rm -f \"${LOG}\""
         ]

-- | Driver of the refresh @RUN@, run as root with the managed tree bound at
-- @/var/db/repos/gentoo@ and the binary-package cache at @/mndz-binpkgs@.
-- Updates the prefix, stores binary packages under the toolchain's key,
-- prunes the keys down to the current one and the most recently used other,
-- and records the toolchain.
renderRefreshScript :: Text
renderRefreshScript =
  T.unlines $
    [ "#!/bin/bash",
      "# Generated by mndz-overlay-manager. Do not edit.",
      "set -euo pipefail",
      "EPREFIX=" <> prefixEprefix,
      "OWNER=" <> prefixOwner,
      "LOG=/var/tmp/mndz-refresh.log",
      "ts() { date -u +%FT%TZ; }"
    ]
      <> loggedFunction
      <> [ "emerge_owner() {",
           "  logged runuser -u \"${OWNER}\" -- " <> prefixEnvWrapper <> " \\",
           "    PKGDIR=\"/mndz-binpkgs/${key}\" FEATURES=buildpkg MAKEOPTS=\"-j$(nproc)\" \\",
           "    EMERGE_DEFAULT_OPTS='--quiet-build=y --with-bdeps=n --usepkg' \\",
           "    emerge --color n \"$@\"",
           "}",
           toolchainKeySnippet,
           "# BuildKit's GC may have evicted the binary-package cache: seed it from",
           "# the durable host copy, never overwriting what the cache still holds.",
           seedLine "binpkgs" "/mndz-binpkgs",
           "mkdir -p \"/mndz-binpkgs/${key}\"",
           "chown -R \"${OWNER}:\" /mndz-binpkgs",
           "echo \"[$(ts)] mndz: refresh with binary packages of ${key}\"",
           "emerge_owner --oneshot sys-apps/portage",
           "emerge_owner --update --deep --newuse @world",
           "emerge_owner --noreplace dev-util/ccache sys-process/time sys-apps/sandbox sys-apps/util-linux",
           toolchainKeySnippet,
           "mkdir -p \"/mndz-binpkgs/${key}\"",
           "touch \"/mndz-binpkgs/${key}\"",
           "# Keep the current key and the most recently used other one.",
           pruneBinpkgKeysLine "/mndz-binpkgs" "\"/mndz-binpkgs/${key}\"",
           "printf 'key=%s\\nglibc=%s\\ngcc=%s\\n' \"${key}\" \"${glibc}\" \"${gcc}\" > " <> prefixToolchainFile,
           "rm -f \"${LOG}\"",
           "echo \"[$(ts)] mndz: refresh finished (${key})\""
         ]

-- | The bootstrap recipe. @digest@ pins @centos:7@'s platform manifest;
-- @uid@ is the prefix owner's uid.
renderPrefixBootstrapDockerfile :: PrefixArch -> Text -> Int -> Text
renderPrefixBootstrapDockerfile arch digest uid =
  T.unlines
    [ "# syntax=docker/dockerfile:1",
      "# Generated by mndz-overlay-manager. Do not edit.",
      "",
      "FROM centos:7@" <> digest <> " AS host",
      "",
      "COPY RPM-GPG-KEY-EPEL-7 /etc/pki/rpm-gpg/RPM-GPG-KEY-EPEL-7",
      "COPY mndz-prefix.repo /etc/yum.repos.d/mndz-prefix.repo",
      "RUN rm -f /etc/yum.repos.d/CentOS-*.repo \\",
      " && yum -y install gcc gcc-c++ make patch which file diffutils bzip2 xz tar wget curl perl findutils procps-ng \\",
      " && yum clean all",
      "",
      "FROM host AS ccache",
      "",
      "RUN yum -y install glibc-static \\",
      " && curl -fsSL -o /tmp/ccache.tar.xz '" <> ccacheTarballUrl ccachePin <> "' \\",
      " && echo '" <> cpSha256 ccachePin <> "  /tmp/ccache.tar.xz' | sha256sum -c - \\",
      " && mkdir -p /tmp/ccache && tar -xJf /tmp/ccache.tar.xz -C /tmp/ccache \\",
      " && cd /tmp/ccache/ccache-" <> cpVersion ccachePin <> " \\",
      " && ./configure --with-bundled-zlib LDFLAGS=-static \\",
      " && make -j\"$(nproc)\" \\",
      " && install -D -m 0755 ccache /out/ccache \\",
      " && (file /out/ccache | grep -q 'statically linked' || { echo 'the bootstrap ccache is not statically linked' >&2; exit 1; })",
      "",
      "FROM host AS bootstrap",
      "",
      "RUN useradd -m -o -u " <> tshow uid <> " " <> prefixOwner,
      "COPY --chmod=0755 mndz-prefix-env " <> prefixEnvWrapper,
      "COPY --chmod=0755 mndz-bootstrap.sh /usr/local/libexec/mndz-bootstrap.sh",
      "COPY patches/ /tmp/mndz-patches/",
      "RUN mkdir -p /tmp/mndz-script/scripts \\",
      " && curl -fsSL -o /tmp/mndz-script/scripts/bootstrap-prefix.sh '" <> bootstrapScriptUrl bootstrapPin <> "' \\",
      " && (echo '" <> bpSha256 bootstrapPin <> "  /tmp/mndz-script/scripts/bootstrap-prefix.sh' | sha256sum -c - \\",
      "     || { echo 'bootstrap-prefix.sh: sha256 mismatch, expected " <> bpSha256 bootstrapPin <> "' >&2; exit 1; }) \\",
      " && for p in /tmp/mndz-patches/*.patch; do \\",
      "      patch -d /tmp/mndz-script -p1 --no-backup-if-mismatch < \"$p\" \\",
      "        || { echo \"bootstrap-prefix.sh: patch ${p##*/} does not apply\" >&2; exit 1; }; \\",
      "    done \\",
      " && install -o " <> prefixOwner <> " -m 0755 /tmp/mndz-script/scripts/bootstrap-prefix.sh " <> prefixOwnerHome <> "/bootstrap-prefix.sh \\",
      " && rm -rf /tmp/mndz-script /tmp/mndz-patches",
      "",
      "RUN --mount=type=bind,from=ccache,source=/out/ccache,target=/mndz-ccache/bin/ccache \\",
      -- No uid= on cache mounts: BuildKit keys such a mount on a scratch
      -- layer that --no-cache rebuilds, which orphans the cache on reset.
      -- The driver chowns them instead.
      "    --mount=type=cache,id=mndz-smoke-prefix-build-ccache,target=/mndz-ccache/cache \\",
      "    --mount=type=cache,id=mndz-smoke-prefix-build-binpkgs,target=/mndz-binpkgs \\",
      "    --mount=type=bind,from=gentoo,target=/var/db/repos/gentoo \\",
      "    --mount=type=bind,from=caches,target=" <> prefixCachesSeed <> " \\",
      "    /usr/local/libexec/mndz-bootstrap.sh",
      "",
      "# The host toolchain is CentOS's own and the static libraries stayed in the ccache stage.",
      "RUN rpm -V gcc gcc-c++ \\",
      " && ! rpm -q glibc-static >/dev/null \\",
      " && ! find " <> prefixEprefix <> " -lname '/mndz-ccache/*' -print -quit | grep -q . \\",
      " && test \"$(readlink " <> prefixEprefix <> "/etc/portage/make.profile)\" = /var/db/repos/gentoo/profiles/" <> paProfile arch,
      ""
    ]

-- | The refresh recipe, @FROM@ the bootstrap image @base@ (its image id).
--
-- * @refresh@: binds the managed tree and runs 'renderRefreshScript'.
-- * @sccache@: also binds the overlay's committed @HEAD@ as repository
--   @mndz@, emerges @>=dev-util/sccache-0.20.0@ inside the prefix from
--   whichever repository has the higher version, and copies the binary out.
-- * final: @refresh@ plus only that binary and its wrapper.
renderPrefixRefreshDockerfile :: PrefixArch -> Text -> Text
renderPrefixRefreshDockerfile arch base =
  T.unlines
    [ "# syntax=docker/dockerfile:1",
      "# Generated by mndz-overlay-manager. Do not edit.",
      "",
      "FROM " <> base <> " AS refresh",
      "",
      "COPY --chmod=0755 mndz-refresh.sh /usr/local/libexec/mndz-refresh.sh",
      "RUN " <> gentooBind <> " \\",
      binpkgsMount,
      "    --mount=type=bind,from=caches,target=" <> prefixCachesSeed <> " \\",
      "    /usr/local/libexec/mndz-refresh.sh",
      "",
      "FROM refresh AS sccache",
      "",
      "RUN " <> gentooBind <> " \\",
      "    --mount=type=bind,from=mndz,target=/var/db/repos/mndz \\",
      binpkgsMount,
      "    mkdir -p " <> portage <> "/repos.conf " <> portage <> "/package.accept_keywords " <> portage <> "/package.license \\",
      " && printf '%s\\n' '[mndz]' 'location = /var/db/repos/mndz' 'masters = gentoo' 'auto-sync = no' > " <> portage <> "/repos.conf/mndz.conf \\",
      " && echo 'dev-util/sccache ~" <> paKeywords arch <> "' > " <> portage <> "/package.accept_keywords/sccache \\",
      " && echo 'dev-util/sccache *' > " <> portage <> "/package.license/sccache \\",
      " && runuser -u " <> prefixOwner <> " -- " <> prefixEnvWrapper <> " \\",
      "      PKGDIR=\"/mndz-binpkgs/$(sed -n 's/^key=//p' " <> prefixToolchainFile <> ")\" FEATURES=buildpkg \\",
      "      emerge --color n --quiet-build=y --usepkg --oneshot \">=dev-util/sccache-0.20.0\" \\",
      " && install -D -m 0755 " <> prefixEprefix <> "/usr/bin/sccache /out/sccache",
      "",
      "FROM refresh",
      "",
      "COPY --from=sccache /out/sccache " <> prefixSccacheBinary,
      "RUN printf '%s\\n' '#!/bin/sh' 'exec " <> prefixSccacheBinary <> " \"$@\"' > " <> prefixRustcWrapper <> " \\",
      " && chmod 0755 " <> prefixRustcWrapper <> " \\",
      " && " <> prefixSccacheBinary <> " --version \\",
      -- Run metrics wrap every exec in /usr/bin/time, which CentOS 7 lacks:
      -- point it at the prefix's GNU time (it runs from any environment).
      " && ln -sfn " <> prefixEprefix <> "/usr/bin/time /usr/bin/time \\",
      -- useradd -m leaves the owner's home 0700; checks run as another user
      -- and must reach EPREFIX.
      " && chmod 0755 " <> prefixOwnerHome <> " \\",
      " && runuser -u nobody -- /usr/bin/time --version 2>&1 | grep -q 'GNU Time' \\",
      -- The profile sets LANG and LC_MESSAGES to C.UTF-8, but the RAP
      -- bootstrap compiles no locales: setlocale fails and tools such as Ruby
      -- fall back to ASCII.
      " && runuser -u " <> prefixOwner <> " -- " <> prefixEprefix <> "/usr/bin/localedef -i C -f UTF-8 C.UTF-8 \\",
      " && test \"$(runuser -u nobody -- env -i LC_ALL=C.UTF-8 " <> prefixEprefix <> "/usr/bin/locale charmap)\" = UTF-8",
      ""
    ]
  where
    portage = prefixEprefix <> "/etc/portage"
    gentooBind = "--mount=type=bind,from=gentoo,target=/var/db/repos/gentoo"
    binpkgsMount = "    --mount=type=cache,id=mndz-smoke-prefix-build-binpkgs,target=/mndz-binpkgs \\"

-- | Recipe that copies the BuildKit cache mounts out (with
-- @--output type=local@) to refresh their durable host copy: @binpkgs/@,
-- plus @ccache/@ when @withCcache@. @MNDZ_EXPORT@ (a nonce) keeps the copy
-- from ever being cached. @digest@ pins @centos:7@, as in the bootstrap.
-- A mount that is entirely empty (evicted while the build step itself was
-- cached, so it never seeded) is first refilled from the durable copy; a
-- non-empty one is copied as is, so keys the refresh pruned stay pruned.
renderPrefixCachesExportDockerfile :: Text -> Bool -> Text
renderPrefixCachesExportDockerfile digest withCcache =
  T.unlines $
    [ "# syntax=docker/dockerfile:1",
      "# Generated by mndz-overlay-manager. Do not edit.",
      "",
      "FROM centos:7@" <> digest <> " AS export",
      "ARG MNDZ_EXPORT",
      "RUN --mount=type=cache,id=mndz-smoke-prefix-build-binpkgs,target=/mndz-binpkgs \\"
    ]
      <> ["    --mount=type=cache,id=mndz-smoke-prefix-build-ccache,target=/mndz-ccache/cache \\" | withCcache]
      <> [ "    --mount=type=bind,from=caches,target=" <> prefixCachesSeed <> " \\",
           "    echo \"export ${MNDZ_EXPORT}\" \\",
           " && " <> seedIfEmpty "binpkgs" "/mndz-binpkgs" <> " \\"
         ]
      <> [" && " <> seedIfEmpty "ccache" "/mndz-ccache/cache" <> " \\" | withCcache]
      <> [ " && mkdir -p /out \\",
           " && cp -a /mndz-binpkgs /out/binpkgs" <> if withCcache then " \\" else ""
         ]
      <> [" && cp -a /mndz-ccache/cache /out/ccache" | withCcache]
      <> [ "",
           "FROM scratch",
           "COPY --from=export /out /"
         ]

-- | Build context files of the bootstrap recipe.
prefixBootstrapContext :: PrefixArch -> [ContextFile]
prefixBootstrapContext arch =
  [ ContextFile "mndz-prefix.repo" (renderRepoFile (paUname arch)) False,
    ContextFile "RPM-GPG-KEY-EPEL-7" epelGpgKey False,
    ContextFile "mndz-prefix-env" renderPrefixEnvWrapper True,
    ContextFile "mndz-bootstrap.sh" (renderBootstrapScript arch) True
  ]
    <> [ContextFile ("patches/" <> name) body False | (name, body) <- prefixPatches]

-- | Build context files of the refresh recipe.
prefixRefreshContext :: [ContextFile]
prefixRefreshContext = [ContextFile "mndz-refresh.sh" renderRefreshScript True]

tshow :: (Show a) => a -> Text
tshow = T.pack . show
