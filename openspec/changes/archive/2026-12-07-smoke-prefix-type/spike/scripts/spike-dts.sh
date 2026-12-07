#!/bin/bash
# Q14 spike: CentOS 7 + devtoolset-11 (no base gcc) -> Gentoo Prefix RAP bootstrap.
set -euo pipefail
ts() { date -u +%FT%TZ; }
echo "[$(ts)] spike start"

# EOL: point yum at vault.centos.org
sed -i -e 's/^mirrorlist=/#mirrorlist=/' \
       -e 's|^#\?baseurl=http://mirror.centos.org|baseurl=http://vault.centos.org|' \
       /etc/yum.repos.d/CentOS-*.repo
# 2026-12-02 ~17:07Z vault.centos.org began returning 403 for every *.sqlite.bz2
# repodata file; archive.kernel.org serves byte-identical repomd.xml for 7.9.2009.
sed -i -e 's|http://vault.centos.org/centos/$releasever|https://archive.kernel.org/centos-vault/7.9.2009|' \
       /etc/yum.repos.d/CentOS-*.repo
cat > /etc/yum.repos.d/sclo-rh.repo <<EOF
[sclo-rh]
name=SCLo rh (vault)
baseurl=https://archive.kernel.org/centos-vault/7.9.2009/sclo/x86_64/rh/
gpgcheck=0
EOF
yum -y -q install devtoolset-11-gcc devtoolset-11-gcc-c++ devtoolset-11-binutils make patch which file diffutils bzip2 xz tar \
  wget curl perl findutils procps-ng >/dev/null
# bootstrap-prefix.sh resets PATH to /usr/bin:/bin and only appends the user's
# gcc dir (noninteractive) when no gcc is found there, so base gcc must be absent.
if rpm -q gcc gcc-c++ >/dev/null 2>&1 || [ -e /usr/bin/gcc ]; then echo "base gcc present: $(rpm -q gcc gcc-c++)"; exit 3; fi
echo "[$(ts)] host toolchain: $(scl enable devtoolset-11 -- gcc --version | head -1); glibc $(ldd --version | head -1)"

useradd -m prefix
install -m 0755 /dl/bootstrap-prefix.sh /home/prefix/bootstrap-prefix.sh
chown prefix: /home/prefix/bootstrap-prefix.sh
echo "[$(ts)] bootstrap start"
# Plain `scl enable` exports LD_LIBRARY_PATH, which bootstrap-prefix.sh refuses
# ("EEEEEK!"). Source the enable script for PATH, then drop the library/pkg-config
# vars; dts binaries find their own libs via RPATH (checked separately).
su - prefix -c ". /opt/rh/devtoolset-11/enable && unset LD_LIBRARY_PATH PKG_CONFIG_PATH && echo \"bootstrap gcc: \$(gcc --version | head -1)\" && cd ~ && USE_CPU_CORES=${CORES:-8} ./bootstrap-prefix.sh /home/prefix/gentoo noninteractive" \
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
