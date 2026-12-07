#!/bin/bash
# Resume an interrupted bootstrap from a committed snapshot with a new script.
set -uo pipefail
ts() { date -u +%FT%TZ; }
install -o prefix -m 0755 /dl/bootstrap-prefix.sh /home/prefix/bootstrap-prefix.sh
echo "[$(ts)] resume start"
su - prefix -c "cd ~ && USE_CPU_CORES=${CORES:-8} ./bootstrap-prefix.sh /home/prefix/gentoo noninteractive" && rc=0 || rc=$?
echo "[$(ts)] bootstrap exit=$rc"
if [ "$rc" = 0 ]; then
  P=/home/prefix/gentoo
  echo "profile: $(readlink $P/etc/portage/make.profile)"
  echo "prefix glibc: $(ls $P/var/db/pkg/sys-libs/ | grep glibc)"
  echo "prefix gcc: $(ls $P/var/db/pkg/sys-devel/ | grep -E '^gcc-[0-9]')"
  echo "installed pkgs: $(ls -d $P/var/db/pkg/*/* | wc -l)"
  du -sh $P
fi
exit $rc
