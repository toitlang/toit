#!/usr/bin/env bash
# Copyright (C) 2026 Toit contributors.
# Use of this source code is governed by the LGPL-2.1 license in LICENSE.
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
deps="$root/.cache/nrf5340"
mkdir -p "$deps"
fetch() {
  local name=$1 url=$2 revision=$3
  local destination="$deps/$name"
  if [[ ! -d "$destination" ]]; then
    git init -q "$destination"
    git -C "$destination" remote add origin "$url"
    git -C "$destination" fetch --depth 1 origin "$revision"
    git -C "$destination" checkout --detach FETCH_HEAD
  fi
  [[ "$(git -C "$destination" rev-parse HEAD)" == "$revision" ]] || {
    echo "Unexpected revision in $destination (expected $revision)" >&2
    exit 1
  }
  [[ -z "$(git -C "$destination" status --porcelain --untracked-files=no)" ]] || {
    echo "Modified dependency in $destination" >&2
    exit 1
  }
}
if [[ "${1:-}" != "--openocd" || $# -gt 2 ]]; then
  echo "Usage: $0 --openocd [SDK-directory]" >&2
  exit 1
fi
openocd_revision=cb0c224e936091156ecf3025ba05657408ed64c8
fetch openocd https://github.com/openocd-org/openocd.git "$openocd_revision"
(
  cd "$deps/openocd"
  git submodule update --init --depth 1 -- jimtcl
  ./bootstrap
  # Limit the bundle to the USB dependency used by the FTDI adapter.
  pkgconfig=$(mktemp -d)
  trap 'rm -rf -- "$pkgconfig"' EXIT
  libusb_dir=$(pkg-config --variable=pcfiledir libusb-1.0)
  cp "$libusb_dir/libusb-1.0.pc" "$pkgconfig/"
  PKG_CONFIG_PATH= PKG_CONFIG_LIBDIR="$pkgconfig" \
    ./configure --enable-ftdi --enable-internal-jimtcl --without-capstone \
    --disable-werror --disable-doxygen-html --disable-doxygen-pdf
  make -j"${CMAKE_BUILD_PARALLEL_LEVEL:-4}"
)
if [[ $# == 2 ]]; then
  sdk="$2/lib/toit"
  share="$sdk/share/openocd"
  mkdir -p "$sdk/bin" "$share/scripts"
  executable=openocd
  if [[ -f "$deps/openocd/src/openocd.exe" ]]; then executable=openocd.exe; fi
  install -m 755 "$deps/openocd/src/$executable" "$sdk/bin/$executable"
  install -m 644 "$root/toolchains/nrf5340/openocd.cfg" "$share/nrf5340.cfg"
  install -m 644 "$deps/openocd/COPYING" "$share/COPYING"
  install -m 644 "$deps/openocd/jimtcl/LICENSE" "$share/JIMTCL-LICENSE"
  cp -R "$deps/openocd/tcl/." "$share/scripts/"
  printf '%s\n' "https://github.com/openocd-org/openocd/tree/$openocd_revision" > "$share/SOURCE"
fi
