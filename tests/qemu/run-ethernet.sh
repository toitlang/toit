#!/usr/bin/env bash

# Copyright (C) 2026 Toit contributors.
# Use of this source code is governed by a Zero-Clause BSD license that can
# be found in the tests/LICENSE file.

set -eo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
out="${1:-$PWD/build/openeth}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
sdk="${TOIT_SDK_DIR:-$PWD/build/host/sdk}"
toit="$sdk/bin/toit"
export IDF_PATH="$PWD/third_party/esp-idf"
source "$IDF_PATH/export.sh"
export IDF_TARGET=esp32 IDF_CCACHE_ENABLE=1
idf.py -C toolchains/esp32 -B "$out/fw" \
  -DSDKCONFIG="$out/fw/sdkconfig" \
  -DSDKCONFIG_DEFAULTS="$PWD/toolchains/esp32/sdkconfig;$PWD/toolchains/idf/sdkconfig.tcpip.defaults;$PWD/toolchains/idf/sdkconfig.openeth.defaults" \
  -DTOIT_SDK_DIR="$sdk" -DCOMPONENTS="main;toit" firmware

config="$out/fw/config/sdkconfig.h"
if ! grep -q '^#define CONFIG_ETH_USE_OPENETH 1$' "$config" ||
    grep -q '^#define CONFIG_LWIP_ENABLE 1$' "$config" ||
    ! grep -q '^#define CONFIG_TOIT_SYSTEM_SOURCE "system/extensions/esp32/boot_bundled.toit"$' "$config"; then
  echo "Expected OpenETH enabled, lwIP disabled and a system without Wi-Fi." >&2
  exit 1
fi

for name in ethernet ethernet-provider ethernet-local ethernet-shared; do
  "$toit" compile --snapshot -O2 -Werror --project-root tests/qemu \
    -o "$out/$name.snapshot" "tests/qemu/$name.toit"
done

install_container() {
  local base=$1 output=$2 name=$3 snapshot=$4
  "$toit" tool firmware -e "$out/$base.envelope" container install \
    -o "$out/$output.envelope" "$name" "$out/$snapshot.snapshot"
}

run_image() {
  "$toit" tool firmware -e "$out/$1.envelope" extract --format image -o "$out/$1.bin"
  python3 tests/qemu/ethernet.py "$out/$1.bin"
}

echo "Testing the Ethernet provider in the client container"
install_container fw/firmware ethernet-local app ethernet-local
run_image ethernet-local

echo "Testing the Ethernet provider in a separate boot container"
install_container fw/firmware ethernet-provider provider ethernet-provider
install_container ethernet-provider ethernet app ethernet
run_image ethernet

echo "Testing the Ethernet provider in the system container"
"$toit" compile --snapshot -O2 -Werror --project-root system \
  -o "$out/system.snapshot" system/extensions/esp32/boot_openeth.toit
"$toit" tool firmware -e "$out/fw/firmware.envelope" container install --critical \
  -o "$out/system.envelope" system "$out/system.snapshot"
install_container system ethernet-system app ethernet
run_image ethernet-system

echo "Testing separate provider and client containers from one shared program"
install_container fw/firmware ethernet-shared shared ethernet-shared
run_image ethernet-shared
