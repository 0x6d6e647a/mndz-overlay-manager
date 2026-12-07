#!/bin/bash
# Sanity-check a finished RAP prefix: runs as the prefix user via startprefix-style env.
P=/home/prefix/gentoo
echo "host glibc: $(ldd --version | head -1)"
echo "world pkgs: $(ls -d $P/var/db/pkg/*/* | wc -l)"
echo "size: $(du -sh $P 2>/dev/null | cut -f1)  (stage1/2 dirs: $(du -sch $P/stage[12]-* 2>/dev/null | tail -1 | cut -f1))"
su - prefix -c "
  export PATH=$P/usr/bin:$P/bin:$P/usr/sbin:$P/sbin
  cd /tmp && printf '#include <iostream>\n#include <cstdio>\n#include <gnu/libc-version.h>\nint main(){std::cout<<\"hello from prefix, glibc \"<<gnu_get_libc_version()<<std::endl;}\n' > t.cc
  g++ -O2 t.cc -o t && ./t && readelf -l t | grep interpreter && readelf -d t | grep -E 'RUNPATH|RPATH'
  emerge --version
  emerge -pv --nodeps app-misc/hello 2>&1 | tail -2
  emerge --info 2>&1 | grep -E '^(CHOST|ACCEPT_KEYWORDS|FEATURES)=' | cut -c1-200
"
