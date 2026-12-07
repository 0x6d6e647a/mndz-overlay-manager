#!/bin/bash
# Q19.2 spike: plain CentOS 7 gcc (Q5 A) RAP bootstrap with ccache in every stage.
# RUN=cold|warm. /ccache is a docker volume shared between runs; /out is a host dir.
set -euo pipefail
ts() { date -u +%FT%TZ; }
echo "[$(ts)] spike start RUN=${RUN}"
. /scripts/ccache-lib.sh
setup_repos
yum -y -q install gcc gcc-c++ make patch which file diffutils bzip2 xz tar \
  wget curl perl findutils procps-ng >/dev/null
build_static_ccache
wrap_host_compilers                      # stage 1: host gcc/g++ via ccache
echo "[$(ts)] host toolchain: $(gcc --version | head -1); glibc $(ldd --version | head -1)"

useradd -m prefix
P=/home/prefix/gentoo
# stages 2+3: portage FEATURES=ccache looks for ${EPREFIX}/usr/lib*/ccache/bin
for root in "$P/stage2-x86_64-rap-linux-centos7" "$P"; do
  mkdir -p "$root/usr/lib/ccache/bin"
  for c in gcc g++ cc c++ x86_64-pc-linux-gnu-gcc x86_64-pc-linux-gnu-g++ x86_64-pc-linux-gnu-cc x86_64-pc-linux-gnu-c++; do
    ln -s /opt/ccache/bin/ccache "$root/usr/lib/ccache/bin/$c"
  done
done
chown -R prefix: /home/prefix
chown prefix: /ccache
CC_ENV="CCACHE_DIR=/ccache CCACHE_COMPILERCHECK=content CCACHE_MAXSIZE=40G CCACHE_UMASK=002"
env $CC_ENV /opt/ccache/bin/ccache -z >/dev/null

# stats snapshots every 2 min, to split hits by stage afterwards
( while :; do echo "== $(ts)"; env $CC_ENV /opt/ccache/bin/ccache -s; sleep 120; done ) > /out/ccache-stats-${RUN}.log 2>&1 &

install -m 0755 /dl/bootstrap-prefix.sh /home/prefix/bootstrap-prefix.sh
chown prefix: /home/prefix/bootstrap-prefix.sh
echo "[$(ts)] bootstrap start"
su - prefix -c "export $CC_ENV FEATURES=ccache && cd ~ && USE_CPU_CORES=${CORES:-8} ./bootstrap-prefix.sh $P noninteractive" \
  && rc=0 || rc=$?
echo "[$(ts)] bootstrap exit=$rc"
echo "== $(ts) final" >> /out/ccache-stats-${RUN}.log; env $CC_ENV /opt/ccache/bin/ccache -s >> /out/ccache-stats-${RUN}.log
env $CC_ENV /opt/ccache/bin/ccache -s
if [ "$rc" = 0 ]; then
  echo "profile: $(readlink $P/etc/portage/make.profile)"
  echo "prefix glibc: $(ls $P/var/db/pkg/sys-libs/ | grep glibc)"
  echo "prefix gcc: $(ls $P/var/db/pkg/sys-devel/ | grep -E '^gcc-[0-9]')"
  echo "world pkgs: $(ls -d $P/var/db/pkg/*/* | wc -l)"
  du -sh $P
fi
exit $rc
