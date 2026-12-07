#!/bin/bash
# Q5 spike: plain CentOS 7 (gcc 4.8.5 from vault) -> Gentoo Prefix RAP bootstrap.
set -euo pipefail
ts() { date -u +%FT%TZ; }
echo "[$(ts)] spike start"

# EOL: point yum at vault.centos.org
sed -i -e 's/^mirrorlist=/#mirrorlist=/' \
       -e 's|^#\?baseurl=http://mirror.centos.org|baseurl=http://vault.centos.org|' \
       /etc/yum.repos.d/CentOS-*.repo
yum -y -q install gcc gcc-c++ make patch which file diffutils bzip2 xz tar \
  wget curl perl findutils procps-ng >/dev/null
echo "[$(ts)] host toolchain: $(gcc --version | head -1); glibc $(ldd --version | head -1)"

useradd -m prefix
install -m 0755 /dl/bootstrap-prefix.sh /home/prefix/bootstrap-prefix.sh
chown prefix: /home/prefix/bootstrap-prefix.sh
echo "[$(ts)] bootstrap start"
su - prefix -c "cd ~ && USE_CPU_CORES=${CORES:-8} ./bootstrap-prefix.sh /home/prefix/gentoo noninteractive" \
  && rc=0 || rc=$?
echo "[$(ts)] bootstrap exit=$rc"
if [ "$rc" = 0 ]; then
  P=/home/prefix/gentoo
  echo "profile: $(readlink $P/etc/portage/make.profile)"
  echo "prefix glibc: $(ls $P/var/db/pkg/sys-libs/ | grep glibc)"
  echo "prefix gcc: $(ls $P/var/db/pkg/sys-devel/ | grep -E '^gcc-[0-9]')"
  echo "world pkgs: $(ls -d $P/var/db/pkg/*/* | wc -l)"
  du -sh $P
fi
exit $rc
