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

# The device configuration of the VM's C++, hardware-free: configures (does
# not build) the ESP-IDF firmware project toolchains/TARGET with the
# configuration the sandbox claim is about, and gives the compile command
# of a VM source file from its compile_commands.json, as the firmware build
# would run it (the device GCC of the ESP-IDF tools, every define and
# include path of the toit_vm component, the generated sdkconfig.h).
#
# The configuration: toolchains/TARGET/sdkconfig plus
#   CONFIG_TOIT_VERIFIED_CORE=y CONFIG_TOIT_BYTECODE_FORMAT_2=y
#   CONFIG_TOIT_CXX_INTERPRETER=n CONFIG_TOIT_SANDBOX=y
# (a firmware that installs untrusted containers; measure-3's `f2`, every
# other option at its Kconfig default) and, on the classic ESP32, the
# IRAM lines such a firmware needs (Kconfig help of
# TOIT_VERIFIED_CORE_LOOP_IN_IRAM).
#
# Usage:
#   device_config.sh TARGET                prints the configured build directory
#   device_config.sh --command TARGET FILE prints the compile command of FILE
#                                          (a path under src/), one word per line
#   device_config.sh --compiler TARGET     prints the C++ compiler's path
# TARGET: esp32, esp32s3, esp32c6 (any toolchains/<chip> with an sdkconfig),
# such a chip with the suffix -rgc or -rgcall (the proved collector, below),
# or ec618 (CMake, toolchains/ec618.cmake; see below).
# The build directory is $DEVICE_CONFIG_DIR/TARGET (default
# build/device-config/TARGET); it is configured again when its inputs
# changed (the sdkconfig, toolchains/TARGET, toolchains/idf, the VM's
# CMakeLists.txt files, the ESP-IDF version). ESP-IDF: IDF_PATH, else the
# main checkout's third_party/esp-idf (a worktree links only its
# components); its tools under IDF_TOOLS_PATH (default ~/.espressif).
# Exit status 3, with a line starting "SKIP:", when ESP-IDF or its tools
# are not installed.

set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"

MODE=dir
case "${1:-}" in
  --command) MODE=command; shift ;;
  --compiler) MODE=compiler; shift ;;
  -h|--help|"") sed -n '/^# The device configuration/,/^# are not installed/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac
TARGET="$1"
# A variant CHIP-rgc or CHIP-rgcall of an ESP-IDF chip: the same
# configuration with the proved collector, CONFIG_TOIT_SANDBOX_RUST_GC=y
# (-rgcall also CONFIG_TOIT_SANDBOX_RUST_GC_ALL=y), as the firmware
# variants f2rgc and f2rgcall have it; its own build directory.
CHIP="$TARGET"
VARIANT=()
case "$TARGET" in
  *-rgcall) CHIP="${TARGET%-rgcall}"; VARIANT=(CONFIG_TOIT_SANDBOX_RUST_GC=y CONFIG_TOIT_SANDBOX_RUST_GC_ALL=y) ;;
  *-rgc) CHIP="${TARGET%-rgc}"; VARIANT=(CONFIG_TOIT_SANDBOX_RUST_GC=y) ;;
esac

# The EC618 (Cortex-M3) is no ESP-IDF target: its VM library is configured
# with CMake and toolchains/ec618.cmake (the firmware's `make ec618-link`
# with the sandbox configuration: the verified core, format 2, sandboxes,
# no C++ interpreter), with the SDK-pinned GNU Arm GCC (EC618_GCC_PATH, as
# the Makefile defaults it; else verified/check.sh's search) and the PLAT
# SDK headers (third_party/luatos-soc-ec618).
if [ "$TARGET" = ec618 ]; then
  gcc_path="${EC618_GCC_PATH:-}"
  if [ -z "$gcc_path" ] || [ ! -x "$gcc_path/bin/arm-none-eabi-g++" ]; then
    gcc_path="$(ls -d "$HOME"/.xmake/packages/g/gnu_rm/2021.10/*/ 2> /dev/null | head -1)"
    gcc_path="${gcc_path%/}"
  fi
  if [ -z "$gcc_path" ] || [ ! -x "$gcc_path/bin/arm-none-eabi-g++" ]; then
    echo "SKIP: no EC618 GCC (EC618_GCC_PATH, ~/.xmake/packages/g/gnu_rm/2021.10)"
    exit 3
  fi
  [ -d "$REPO/third_party/luatos-soc-ec618/PLAT" ] || { echo "SKIP: no EC618 PLAT SDK (third_party/luatos-soc-ec618)"; exit 3; }
  OUT="${DEVICE_CONFIG_DIR:-$REPO/build/device-config}"
  B="$OUT/ec618"
  mkdir -p "$OUT"
  stamp="$( {
    echo "$gcc_path"
    (cd "$REPO" && git ls-files -s -- toolchains/ec618.cmake toolchains/ec618 CMakeLists.txt src/CMakeLists.txt verified/CMakeLists.txt 2> /dev/null)
    (cd "$REPO" && git diff --no-ext-diff -- toolchains/ec618.cmake toolchains/ec618 CMakeLists.txt src/CMakeLists.txt verified/CMakeLists.txt 2> /dev/null)
  } | sha256sum | cut -d' ' -f1)"
  (
    flock 9
    if [ ! -f "$B/compile_commands.json" ] || [ "$(cat "$B.stamp" 2> /dev/null)" != "$stamp" ]; then
      rm -rf "$B"
      mkdir -p "$B"
      (cd "$B" && IGNORE_SUBMODULE=1 cmake "$REPO" -G Ninja -DCMAKE_BUILD_TYPE=Release \
         -DCMAKE_TOOLCHAIN_FILE="$REPO/toolchains/ec618.cmake" -DEC618_GCC_PATH="$gcc_path" \
         -DTOIT_VERIFIED_CORE=ON -DTOIT_BYTECODE_FORMAT=2 -DTOIT_CXX_INTERPRETER=OFF -DTOIT_SANDBOX=ON \
         -DCMAKE_EXPORT_COMPILE_COMMANDS=ON --no-warn-unused-cli > "$OUT/ec618-configure.log" 2>&1) \
        || { tail -30 "$OUT/ec618-configure.log" >&2; echo "device_config: configuring ec618 failed ($OUT/ec618-configure.log)" >&2; exit 1; }
      echo "$stamp" > "$B.stamp"
    fi
  ) 9> "$OUT/ec618.lock" || exit $?
fi

[ "$CHIP" = ec618 ] || [ -f "$REPO/toolchains/$CHIP/sdkconfig" ] || { echo "device_config: no toolchains/$CHIP/sdkconfig" >&2; exit 2; }
if [ "$TARGET" != ec618 ]; then

if [ -z "${IDF_PATH:-}" ] || [ ! -f "${IDF_PATH:-}/export.sh" ]; then
  IDF_PATH="$REPO/third_party/esp-idf"
  if [ ! -f "$IDF_PATH/export.sh" ]; then
    main="$(git -C "$REPO" worktree list --porcelain | sed -n '1s/^worktree //p')"
    IDF_PATH="$main/third_party/esp-idf"
  fi
fi
if [ ! -f "$IDF_PATH/export.sh" ] || [ ! -f "$IDF_PATH/tools/cmake/project.cmake" ]; then
  echo "SKIP: no ESP-IDF checkout ($IDF_PATH; set IDF_PATH)"
  exit 3
fi
export IDF_PATH IDF_TOOLS_PATH="${IDF_TOOLS_PATH:-$HOME/.espressif}"

OUT="${DEVICE_CONFIG_DIR:-$REPO/build/device-config}"
B="$OUT/$TARGET"
mkdir -p "$OUT"

# The sdkconfig of the configuration.
sdk="$(mktemp "${TMPDIR:-/tmp}/device-config.XXXXXX")"
trap 'rm -f "$sdk"' EXIT
cp "$REPO/toolchains/$CHIP/sdkconfig" "$sdk"
lines=(CONFIG_TOIT_VERIFIED_CORE=y CONFIG_TOIT_BYTECODE_FORMAT_2=y CONFIG_TOIT_CXX_INTERPRETER=n CONFIG_TOIT_SANDBOX=y)
if [ "$CHIP" = esp32 ]; then
  lines+=(CONFIG_ESP_WIFI_RX_IRAM_OPT=n CONFIG_ESP32_WIFI_RX_IRAM_OPT=n
          CONFIG_HEAP_PLACE_FUNCTION_INTO_FLASH=y CONFIG_RINGBUF_PLACE_FUNCTIONS_INTO_FLASH=y)
fi
lines+=("${VARIANT[@]}")
for line in "${lines[@]}"; do
  key="${line%%=*}"
  sed -i "/^$key=/d;/^# $key is not set/d" "$sdk"
  case "$line" in
    *=n) echo "# $key is not set" >> "$sdk" ;;
    *) echo "$line" >> "$sdk" ;;
  esac
done

# The inputs of the configuration, hashed: a change configures again.
stamp="$( {
  sha256sum "$sdk" | cut -d' ' -f1
  (cd "$REPO" && git ls-files -s -- "toolchains/$CHIP" toolchains/idf CMakeLists.txt src/CMakeLists.txt verified/CMakeLists.txt 2> /dev/null)
  (cd "$REPO" && git diff --no-ext-diff -- "toolchains/$CHIP" toolchains/idf CMakeLists.txt src/CMakeLists.txt verified/CMakeLists.txt 2> /dev/null)
  cat "$IDF_PATH/tools/cmake/version.cmake"
  echo "$IDF_PATH"
} | sha256sum | cut -d' ' -f1)"

configure() {
  # The ESP-IDF environment (its tools on the PATH) for the configuration
  # step only, in a subshell.
  (
    # shellcheck disable=SC1091
    . "$IDF_PATH/export.sh" > "$OUT/$TARGET-export.log" 2>&1 \
      || { echo "SKIP: ESP-IDF's export.sh failed (its tools are not installed? see $OUT/$TARGET-export.log)"; exit 3; }
    rm -rf "$B"
    mkdir -p "$B"
    cp "$sdk" "$B.sdkconfig"
    cd "$REPO"
    IGNORE_SUBMODULE=1 IDF_TARGET="$CHIP" cmake -S "toolchains/$CHIP" -B "$B" -G Ninja \
      -DIDF_TARGET="$CHIP" -DSDKCONFIG="$B.sdkconfig" -DPYTHON_DEPS_CHECKED=1 -DESP_PLATFORM=1 \
      -DCCACHE_ENABLE=0 > "$OUT/$TARGET-configure.log" 2>&1 \
      || { tail -30 "$OUT/$TARGET-configure.log" >&2; echo "device_config: configuring $TARGET failed ($OUT/$TARGET-configure.log)" >&2; exit 1; }
  )
}

(
  flock 9
  if [ ! -f "$B/compile_commands.json" ] || [ "$(cat "$B.stamp" 2> /dev/null)" != "$stamp" ]; then
    configure || exit $?
    echo "$stamp" > "$B.stamp"
  fi
) 9> "$OUT/$TARGET.lock" || exit $?
fi

# The compile command of a file: compile_commands.json as CMake writes it
# (one "command" line before the "file" line of its entry), unescaped, as
# words.
command_of() {
  local file="$1" line
  line="$(awk -v f="\"file\": \"$file\"" '
    /^ *"command": / { cmd = $0 }
    index($0, f) > 0 { print cmd; exit }' "$B/compile_commands.json")"
  [ -n "$line" ] || { echo "device_config: no compile command for $file in $B/compile_commands.json" >&2; return 1; }
  line="$(printf '%s\n' "$line" | sed -E 's/^ *"command": "//; s/",? *$//; s/\\"/"/g; s/\\\\/\\/g')"
  local words
  eval "words=($line)"
  printf '%s\n' "${words[@]}"
}

case "$MODE" in
  dir) echo "$B" ;;
  command) command_of "$REPO/${2#./}" ;;
  compiler) command_of "$REPO/src/objects.cc" | awk 'NR == 1' ;;
esac
