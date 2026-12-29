#!/bin/bash
# Copyright (C) 2026 Toit contributors.
set -eo pipefail
export CCACHE_DIR="${CCACHE_DIR:-$PWD/bench/out/ccache}"
export IDF_PATH="$PWD/third_party/esp-idf"
source "$IDF_PATH/export.sh"
export IDF_TARGET=esp32 IDF_CCACHE_ENABLE=1
for mode in "$@"; do
  out="$PWD/bench/out/$mode"
  mkdir -p "$out"
  printf 'CONFIG_TOIT_TLS=%s\nCONFIG_TOIT_SYSTEM_SOURCE="system/extensions/esp32/boot_openeth.toit"\n' "$mode" >"$out/overrides"
  idf.py -C toolchains/esp32 -B "$out" \
    -DSDKCONFIG="$out/sdkconfig" \
    -DSDKCONFIG_DEFAULTS="$PWD/toolchains/esp32/sdkconfig;$PWD/toolchains/idf/sdkconfig.tcpip.defaults;$PWD/toolchains/idf/sdkconfig.openeth.defaults;$out/overrides" \
    -DTOIT_SDK_DIR="$PWD/build/host/sdk" -DCOMPONENTS="main;toit" firmware
done
