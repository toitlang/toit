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

# Builds (compiles and links; never flashes) an ESP32 firmware of this
# checkout in one of the named configurations of the device measurements,
# then checks that the firmware is what the name promises
# (firmware_config_check.sh: every requested sdkconfig line survived the
# configuration step, the image has the verified core, the verifier, the
# collector the name says, and not the code the name rules out). A
# configuration whose options Kconfig dropped fails here instead of
# building another firmware under its name.
#
# The configurations (toolchains/CHIP/sdkconfig plus):
#   default     nothing: the firmware `make esp32` builds.
#   sandbox     the verified core, format 2, no C++ interpreter, sandboxes
#               (verified/tools/device_config.sh's configuration), the core's
#               loop in IRAM; on the classic ESP32 also the IRAM lines that
#               needs (Kconfig help of TOIT_VERIFIED_CORE_LOOP_IN_IRAM): no
#               ESP_WIFI_RX_IRAM_OPT, the heap's and the ring buffer's
#               functions in flash.
#   rgc         sandbox + the proved collector for sandboxed heaps
#               (TOIT_SANDBOX_RUST_GC).
#   rgcall      rgc + for every process (TOIT_SANDBOX_RUST_GC_ALL).
#   experiment  rgcall + the proved minor and sweeping collections linked
#               (TOIT_SANDBOX_RUST_GC_EXPERIMENT); since the redesign of
#               2026-12-26 no device mode selects them and every heap gets
#               the C++ collector (the option's Kconfig help).
#   rgcall-pin  rgcall + the collector's hot code pinned in flash
#               (TOIT_SANDBOX_RUST_GC_PIN; classic ESP32 only).
# Further CONFIG_X=V words after the configuration are added (and checked)
# too, replacing the configuration's line for the same option; CONFIG_X=n
# means "not set".
#
# Usage: device_firmware.sh [--out DIR] [--jobs N] CHIP CONFIG [CONFIG_X=V...]
#        device_firmware.sh --list            the configurations and their lines
# CHIP: any toolchains/<chip> with an sdkconfig (esp32, esp32c6, ...).
# The build directory is DIR/CHIP-CONFIG (default build/firmware). Needs the
# host SDK (make sdk, build/host) and ESP-IDF: IDF_PATH, else this
# checkout's third_party/esp-idf, else the main checkout's (a worktree links
# only its components); its tools under IDF_TOOLS_PATH (default
# ~/.espressif). ESP-IDF's environment is set up in a subshell for the build
# only. Exit status 0: built and checked; 1: the build or the check failed;
# 2: usage; 3 (a line starting "SKIP:"): no ESP-IDF or no host SDK.

set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"

CONFIGS=(default sandbox rgc rgcall experiment rgcall-pin)

# The sdkconfig lines of configuration $1 on chip $2.
config_lines() {
  local core=(CONFIG_TOIT_VERIFIED_CORE=y CONFIG_TOIT_BYTECODE_FORMAT_2=y CONFIG_TOIT_CXX_INTERPRETER=n
              CONFIG_TOIT_SANDBOX=y CONFIG_TOIT_VERIFIED_CORE_LOOP_IN_IRAM=y)
  if [ "$2" = esp32 ]; then
    core+=(CONFIG_ESP_WIFI_RX_IRAM_OPT=n CONFIG_ESP32_WIFI_RX_IRAM_OPT=n
           CONFIG_HEAP_PLACE_FUNCTION_INTO_FLASH=y CONFIG_RINGBUF_PLACE_FUNCTIONS_INTO_FLASH=y)
  fi
  local all=(CONFIG_TOIT_SANDBOX_RUST_GC=y CONFIG_TOIT_SANDBOX_RUST_GC_ALL=y)
  case "$1" in
    default) ;;
    sandbox) printf '%s\n' "${core[@]}" ;;
    rgc) printf '%s\n' "${core[@]}" CONFIG_TOIT_SANDBOX_RUST_GC=y ;;
    rgcall) printf '%s\n' "${core[@]}" "${all[@]}" ;;
    experiment) printf '%s\n' "${core[@]}" "${all[@]}" CONFIG_TOIT_SANDBOX_RUST_GC_EXPERIMENT=y ;;
    rgcall-pin)
      [ "$2" = esp32 ] || { echo "device_firmware: rgcall-pin needs the classic ESP32 (TOIT_PIN_HOT_FLASH_CODE)" >&2; return 2; }
      printf '%s\n' "${core[@]}" "${all[@]}" CONFIG_TOIT_SANDBOX_RUST_GC_PIN=y ;;
    *) echo "device_firmware: unknown configuration '$1' (${CONFIGS[*]})" >&2; return 2 ;;
  esac
}

OUT="$REPO/build/firmware"
JOBS="${JOBS:-$(nproc)}"
while [ $# -gt 0 ]; do
  case "$1" in
    --out) shift; OUT="$1" ;;
    --jobs) shift; JOBS="$1" ;;
    --list-names) printf '%s\n' "${CONFIGS[@]}"; exit 0 ;;
    --list)
      for c in "${CONFIGS[@]}"; do
        for chip in esp32 esp32c6; do
          lines="$(config_lines "$c" "$chip" 2> /dev/null)" || lines="(not for this chip)"
          echo "$c ($chip): $(echo ${lines:-(nothing added)})"
        done
      done
      exit 0 ;;
    -h|--help|"") sed -n '/^# Builds (compiles/,/^# 2: usage/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "device_firmware: unknown option $1" >&2; exit 2 ;;
    *) break ;;
  esac
  shift
done
[ $# -ge 2 ] || { echo "usage: device_firmware.sh [--out DIR] [--jobs N] CHIP CONFIG [CONFIG_X=V...]" >&2; exit 2; }
CHIP="$1"; CONFIG="$2"; shift 2
[ -f "$REPO/toolchains/$CHIP/sdkconfig" ] || { echo "device_firmware: no toolchains/$CHIP/sdkconfig" >&2; exit 2; }
lines_text="$(config_lines "$CONFIG" "$CHIP")" || exit 2
LINES=()
while read -r line; do [ -z "$line" ] || LINES+=("$line"); done <<< "$lines_text"
for line in "$@"; do
  [[ "$line" =~ ^CONFIG_[A-Za-z0-9_]+=.+$ ]] || { echo "device_firmware: not a CONFIG_X=V word: $line" >&2; exit 2; }
  LINES+=("$line")
done

if [ -z "${IDF_PATH:-}" ] || [ ! -f "${IDF_PATH:-}/export.sh" ]; then
  IDF_PATH="$REPO/third_party/esp-idf"
  if [ ! -f "$IDF_PATH/export.sh" ]; then
    main="$(git -C "$REPO" worktree list --porcelain | sed -n '1s/^worktree //p')"
    IDF_PATH="$main/third_party/esp-idf"
  fi
fi
if [ ! -f "$IDF_PATH/export.sh" ] || [ ! -f "$IDF_PATH/tools/idf.py" ]; then
  echo "SKIP: no ESP-IDF checkout ($IDF_PATH; set IDF_PATH)"
  exit 3
fi
[ -x "$REPO/build/host/sdk/bin/toit" ] || { echo "SKIP: no host SDK (build/host/sdk/bin/toit; make sdk or tools/worktree-setup.sh)"; exit 3; }
export IDF_PATH IDF_TOOLS_PATH="${IDF_TOOLS_PATH:-$HOME/.espressif}"
pinned="$(git -C "$REPO" ls-tree HEAD third_party/esp-idf | awk '{ print $3 }')"
have="$(git -C "$IDF_PATH" rev-parse HEAD 2> /dev/null || echo unknown)"
[ "$pinned" = "$have" ] || echo "note: ESP-IDF at $IDF_PATH is $have, this checkout pins $pinned"

B="$OUT/$CHIP-$CONFIG"
mkdir -p "$B"
cp "$REPO/toolchains/$CHIP/sdkconfig" "$B.sdkconfig"
: > "$B.requested"
for line in "${LINES[@]}"; do
  key="${line%%=*}"
  sed -i "/^$key=/d;/^# $key is not set/d" "$B.sdkconfig"
  case "$line" in
    *=n) echo "# $key is not set" >> "$B.sdkconfig" ;;
    *) echo "$line" >> "$B.sdkconfig" ;;
  esac
  # A later word for the same option replaces the earlier one.
  sed -i "/^$key=/d" "$B.requested"
  echo "$line" >> "$B.requested"
done
what="${LINES[*]-}"
echo "device_firmware: $CHIP $CONFIG in $B: ${what:-nothing added to the sdkconfig}"

case "$CHIP" in
  esp32|esp32s2|esp32s3) PREFIX="xtensa-$CHIP-elf-" ;;
  *) PREFIX=riscv32-esp-elf- ;;
esac
# The build and the check, with ESP-IDF's environment (in a subshell).
status=0
(
  # shellcheck disable=SC1091
  . "$IDF_PATH/export.sh" > "$B.export.log" 2>&1 \
    || { echo "SKIP: ESP-IDF's export.sh failed (see $B.export.log)"; exit 3; }
  cd "$REPO"
  # IDF_SKIP_CHECK_SUBMODULES: the build never updates (writes to) the
  # ESP-IDF checkout, which may be the main checkout's.
  export IDF_TARGET="$CHIP" IDF_CCACHE_ENABLE=1 IGNORE_SUBMODULE=1 IDF_SKIP_CHECK_SUBMODULES=1
  # As idf.py would configure it (verified/tools/device_config.sh does the
  # same; no Python in verified/).
  cmake -S "toolchains/$CHIP" -B "$B" -G Ninja -DIDF_TARGET="$CHIP" -DSDKCONFIG="$B.sdkconfig" \
      -DPYTHON_DEPS_CHECKED=1 -DESP_PLATFORM=1 -DCCACHE_ENABLE=1 > "$B.configure.log" 2>&1 \
    || { tail -30 "$B.configure.log"; echo "device_firmware: configuring failed ($B.configure.log)"; exit 1; }
  ninja -C "$B" -j "$JOBS" all > "$B.build.log" 2>&1 \
    || { grep -E 'FAILED|error|FAIL' "$B.build.log" | head -40; echo "device_firmware: the build failed ($B.build.log)"; exit 1; }
  "${PREFIX}nm" -S -n "$B/toit.elf" > "$B.syms"
  "${PREFIX}size" -A "$B/toit.elf" > "$B.sections"
) || status=$?
[ $status = 0 ] || exit $status

bash "$HERE/firmware_config_check.sh" --config "$CONFIG" --syms "$B.syms" --sdkconfig-h "$B/config/sdkconfig.h" \
  --sdkconfig "$B.sdkconfig" --requested "$B.requested" || {
  echo "device_firmware: FAIL: the $CHIP firmware built as '$CONFIG' is not what the name promises (above)"
  exit 1
}
grep -E '^\.(iram0\.text|iram0\.vectors|dram0\.data|dram0\.bss|flash\.text|flash\.rodata|flash\.toit_hot|flash\.toit_hot_gc) ' "$B.sections" || true
echo "device_firmware: $CHIP $CONFIG ok: toit.bin $(stat -c %s "$B/toit.bin") bytes"
