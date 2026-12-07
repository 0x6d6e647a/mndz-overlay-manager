# Shared helpers for the ccache spike (sourced as root inside centos:7).
setup_repos() {
  # Q17 A: several vault mirrors per repo, yum fails over natively.
  local m="https://archive.kernel.org/centos-vault/7.9.2009 https://vault.centos.org/7.9.2009 https://mirror.nsc.liu.se/centos-store/7.9.2009"
  rm -f /etc/yum.repos.d/*.repo
  local r
  for r in os updates extras; do
    { echo "[$r]"; echo "name=$r"; echo -n "baseurl="; for u in $m; do echo "        $u/$r/x86_64/"; done; echo "gpgcheck=0"; } >> /etc/yum.repos.d/vault.repo
  done
}
build_static_ccache() {
  yum -y -q install glibc-static >/dev/null
  mkdir -p /tmp/cc && tar xJf /dl-ccache/ccache-3.7.12.tar.xz -C /tmp/cc
  ( cd /tmp/cc/ccache-3.7.12 && ./configure -q --with-bundled-zlib LDFLAGS=-static >/dev/null && make -s -j8 >/dev/null 2>&1 ) || return 1
  install -D -m 0755 /tmp/cc/ccache-3.7.12/ccache /opt/ccache/bin/ccache
  file /opt/ccache/bin/ccache | grep -q 'statically linked' || { echo "ccache not static"; return 1; }
}
wrap_host_compilers() {
  local c
  for c in gcc g++ c++; do
    mv /usr/bin/$c /usr/bin/$c.real
    printf '#!/bin/sh\nexec /opt/ccache/bin/ccache /usr/bin/%s.real "$@"\n' $c > /usr/bin/$c; chmod 755 /usr/bin/$c
  done
}
