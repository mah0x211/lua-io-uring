#!/usr/bin/env sh

set -ex

mkdir -p ./coverage
# impl is the symbolic link that the build points at the directory it
# compiles. lcov does not follow it, so capture from that directory. The
# data names the sources by their impl/ paths, so -b . with --no-external
# keeps only the files in this repository.
srcdir=$(readlink ./impl | tr -d '\n')
lcov -c -d "./${srcdir}" -b . --no-external -o coverage/lcov.info.all
sed "s|impl/|${srcdir}|" coverage/lcov.info.all > coverage/lcov.info
# genhtml -o coverage/html coverage/lcov.info
