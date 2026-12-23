#!/usr/bin/env bash
# Copyright (C) 2026 Toit contributors.
#
# This library is free software; you can redistribute it and/or
# modify it under the terms of the GNU Lesser General Public
# License as published by the Free Software Foundation; version
# 2.1 only.
#
# This library is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
# Lesser General Public License for more details.
#
# The license can be found in the file `LICENSE` in the top level
# directory of this repository.

# Builds a host VM with the devices' memory behavior and runs the sandbox
# tests on it: a 32-bit host build (toolchains/host32.cmake) configured with
# TOIT_HOST_SMALL_PAGES, which uses the devices' 4 kB object-heap pages
# instead of the 32 kB of host builds (src/top_small_pages.h). Device memory
# problems (heap shapes, stack growth, the sandbox heap floor) can be
# reproduced with it on the host.
#
# verified/check.sh section sandbox-4k (in the gate) builds build/host32-4k
# with this script and the four proved-collector options and runs the
# sandbox tests there. A default build never defines TOIT_HOST_SMALL_PAGES,
# so the proved and rendered sources are the same text with or without it.
#
# A stack in a 4 kB page holds about 140 frames of a simple recursion (about
# 1,300 with 32 kB pages), as on a device: the sandbox tests that recurse
# deeper scale their depths in this configuration (tests/sandbox/
# CMakeLists.txt, SANDBOX_DEPTH_PERCENT).
#
# Usage: tools/host-small-pages.sh [--build-only] [--jobs N]
#                                  [--cmake-option -DNAME=VALUE]... [-- CTEST-ARGS...]
#   Builds in build/host32-4k (needs the host build, build/host, for its
#   toit; `make sdk` first) and runs `ctest -R '^tests/sandbox/'` there,
#   or with CTEST-ARGS instead of `-R '^tests/sandbox/'` (for example
#   `-- -R scheduler-starvation --output-on-failure`).
#   --build-only: configure and build, no tests. --jobs: for ninja and
#   ctest (default: nproc). --cmake-option: a CMake option for the build
#   directory (also applied to an existing one; repeatable), for example the
#   proved collectors (`verified/check.sh --rust-gc-cmake-options`).
# Environment: BUILD_DIR (default build/host32-4k).

set -euo pipefail

BUILD_ONLY=0
JOBS="$(nproc)"
CTEST_ARGS=()
CMAKE_OPTIONS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --build-only) BUILD_ONLY=1 ;;
    --jobs) JOBS="$2"; shift ;;
    --cmake-option) CMAKE_OPTIONS+=("$2"); shift ;;
    -h|--help) sed -n '/^# Builds/,/^# Environment/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --) shift; CTEST_ARGS=("$@"); break ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
[ ${#CTEST_ARGS[@]} -eq 0 ] && CTEST_ARGS=(-R '^tests/sandbox/')

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="${BUILD_DIR:-$REPO/build/host32-4k}"
HOST_TOIT="$REPO/build/host/sdk/bin/toit"
if [ ! -x "$HOST_TOIT" ]; then
  echo "No host toit at $HOST_TOIT: run 'make sdk' first." >&2
  exit 2
fi

if [ ! -f "$BUILD/CMakeCache.txt" ]; then
  mkdir -p "$BUILD"
  cmake -S "$REPO" -B "$BUILD" -G Ninja \
      -DHOST_TOIT="$HOST_TOIT" \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_TOOLCHAIN_FILE="$REPO/toolchains/host32.cmake" \
      -DTOIT_HOST_SMALL_PAGES=ON \
      "${CMAKE_OPTIONS[@]}" \
      --no-warn-unused-cli
elif [ ${#CMAKE_OPTIONS[@]} -gt 0 ]; then
  cmake "${CMAKE_OPTIONS[@]}" "$BUILD" > /dev/null
fi
if ! grep -q '^TOIT_HOST_SMALL_PAGES:BOOL=ON' "$BUILD/CMakeCache.txt"; then
  echo "$BUILD is not configured with TOIT_HOST_SMALL_PAGES=ON." >&2
  exit 2
fi

# The SDK (as `make sdk` builds it) and what the tests use.
ninja -C "$BUILD" -j "$JOBS" build_tools build_version_file
ninja -C "$BUILD" -j "$JOBS" build_test_assets
# Registers the tests (the globs of the test directories).
cmake "$BUILD" > /dev/null

[ "$BUILD_ONLY" = 1 ] && exit 0
cd "$BUILD"
exec ctest -j "$JOBS" "${CTEST_ARGS[@]}"
