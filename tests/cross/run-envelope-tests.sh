#!/usr/bin/env bash
# Copyright (C) 2026 Toit contributors.
# Use of this source code is governed by a Zero-Clause BSD license that can
# be found in the tests/LICENSE file.

# Runs the firmware of a host envelope in the ways the firmware tool can
# extract it. Envelopes for other architectures ('make TARGET=<target> sdk')
# run with qemu-user.
#
# Usage: tests/cross/run-envelope-tests.sh <target>
# where <target> is host, aarch64, riscv64, armv7, raspbian,
# arm-linux-gnueabi, or host32.
#
# The envelope's 'run-image' runs with the loader and libraries of the
# sysroot that the target was built with (build/<target>/sysroot). The
# firmware of the host and of the 32-bit x86 target (host32) runs directly,
# with the libraries of the host.
#
# If the SDK of the target has a native folder, the firmware is also
# extracted as native code. The generated code is compiled with clang++, or
# with TOIT_CXX, which must be able to compile for the target. Without the
# folder, the native modes are skipped, or fail if REQUIRE_NATIVE is 1.

set -euo pipefail

TARGET="${1:?Usage: $0 <target>}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TOIT="${TOIT:-${ROOT_DIR}/build/host/sdk/bin/toit}"
ENVELOPE="${ENVELOPE:-${ROOT_DIR}/build/${TARGET}/firmware.envelope}"
SYSROOT="${SYSROOT:-${ROOT_DIR}/build/${TARGET}/sysroot}"

case "${TARGET}" in
  host) QEMU=""; CLANG_TARGET="$(uname -m)-linux-gnu" ;;
  aarch64) QEMU=qemu-aarch64; CLANG_TARGET=aarch64-linux-gnu ;;
  riscv64) QEMU=qemu-riscv64; CLANG_TARGET=riscv64-linux-gnu ;;
  armv7|raspbian) QEMU=qemu-arm; CLANG_TARGET=arm-linux-gnueabihf ;;
  arm-linux-gnueabi) QEMU=qemu-arm; CLANG_TARGET=arm-linux-gnueabi ;;
  host32) QEMU=""; CLANG_TARGET=i686-linux-gnu ;;
  *) echo "Unknown target: ${TARGET}" >&2; exit 2 ;;
esac
QEMU="${QEMU_USER:-${QEMU}}"

# Each firmware gets two minutes. On macOS, timeout comes with the GNU
# coreutils as gtimeout, and without either the firmware runs without a limit.
RUNNER=()
if command -v timeout >/dev/null 2>&1; then
  RUNNER=(timeout 120)
elif command -v gtimeout >/dev/null 2>&1; then
  RUNNER=(gtimeout 120)
fi
if [[ -n "${QEMU}" ]]; then
  if ! command -v "${QEMU}" >/dev/null 2>&1; then
    echo "QEMU executable not found: ${QEMU}" >&2
    exit 2
  fi
  if [[ ! -d "${SYSROOT}" ]]; then
    echo "Sysroot not found: ${SYSROOT}" >&2
    exit 2
  fi
  RUNNER+=("${QEMU}" -L "${SYSROOT}")
fi
if [[ ! -f "${ENVELOPE}" ]]; then
  echo "Envelope not found: ${ENVELOPE}" >&2
  exit 2
fi

TEMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TEMP_DIR}"' EXIT
# The firmware tool saves the snapshots that stack traces are decoded with.
export XDG_STATE_HOME="${TEMP_DIR}/state"

# Two containers that are installed from source, so they can be combined, and
# one that runs a snapshot, which always runs its bytecodes.
mkdir -p "${TEMP_DIR}/app"
touch "${TEMP_DIR}/app/package.yaml"
cat > "${TEMP_DIR}/app/first.toit" <<'EOF'
fib n/int -> int: return n < 2 ? n : (fib n - 1) + (fib n - 2)
main: print "TOIT-CROSS-FIRST: $(fib 20)"
EOF
cat > "${TEMP_DIR}/app/second.toit" <<'EOF'
main:
  // Doubles and integers that don't fit in a small integer go through the
  // runtime of native code.
  sum := 0.0
  10.repeat: sum += it * 0.5
  big := 1
  62.repeat: big *= 2
  print "TOIT-CROSS-SECOND: $(List 10: it * it) $sum $(1.5 * 2.25) $(1 << 62) $(big >> 52)"
EOF
cat > "${TEMP_DIR}/app/snapshot.toit" <<'EOF'
main: print "TOIT-CROSS-SNAPSHOT"
EOF
"${TOIT}" compile --snapshot -o "${TEMP_DIR}/snapshot.snapshot" "${TEMP_DIR}/app/snapshot.toit"

ENVELOPE_WITH_CONTAINERS="${TEMP_DIR}/containers.envelope"
"${TOIT}" tool firmware -e "${ENVELOPE}" container install \
    -o "${ENVELOPE_WITH_CONTAINERS}" first "${TEMP_DIR}/app/first.toit"
"${TOIT}" tool firmware -e "${ENVELOPE_WITH_CONTAINERS}" container install \
    second "${TEMP_DIR}/app/second.toit"
"${TOIT}" tool firmware -e "${ENVELOPE_WITH_CONTAINERS}" container install \
    snapshot "${TEMP_DIR}/snapshot.snapshot"

EXPECTED=(
  "TOIT-CROSS-FIRST: 6765"
  "TOIT-CROSS-SECOND: [0, 1, 4, 9, 16, 25, 36, 49, 64, 81] 22.5 3.375 4611686018427387904 1024"
  "TOIT-CROSS-SNAPSHOT"
)

# An envelope with a program that throws, for testing stack traces.
cat > "${TEMP_DIR}/app/crash.toit" <<'EOF'
crash x: throw "TOIT-CROSS-CRASH $x"
main: crash 42
EOF
CRASH_ENVELOPE="${TEMP_DIR}/crash.envelope"
"${TOIT}" tool firmware -e "${ENVELOPE}" container install \
    -o "${CRASH_ENVELOPE}" crash "${TEMP_DIR}/app/crash.toit"

# Extracts the envelope into the directory and prints the output of the firmware.
run_firmware() {
  local envelope="$1"
  local dir="$2"
  shift 2
  mkdir -p "${dir}/inactive"
  "${TOIT}" tool firmware -e "${envelope}" extract "$@" \
      --format=tar -o "${dir}/firmware.tar" >&2 || return 1
  tar x -f "${dir}/firmware.tar" -C "${dir}" || return 1
  # Bash 3.2, which macOS has, doesn't allow expanding an empty array
  # with 'set -u'.
  ${RUNNER[@]+"${RUNNER[@]}"} "${dir}/ota0/run-image" \
      "${dir}/ota0" "${dir}/inactive" 2>&1 || true
}

run_mode() {
  local mode="$1"
  shift
  echo "=== ${TARGET} ${mode}"
  local output
  output="$(run_firmware "${ENVELOPE_WITH_CONTAINERS}" "${TEMP_DIR}/${mode}" "$@")"
  for line in "${EXPECTED[@]}"; do
    if [[ "${output}" != *"${line}"* ]]; then
      echo "${output}"
      echo "${TARGET} ${mode} firmware didn't print: ${line}" >&2
      exit 1
    fi
  done

  # The stack trace can be decoded, and has the paths in the source archive.
  output="$(run_firmware "${CRASH_ENVELOPE}" "${TEMP_DIR}/${mode}-crash" "$@")"
  local message decoded
  message="$(sed -n 's/^jag decode //p' <<< "${output}" | head -1)"
  decoded="$("${TOIT}" decode "${message}" 2>&1)" || true
  for line in "TOIT-CROSS-CRASH 42" "/app/crash.toit:1:" "/app/crash.toit:2:"; do
    if [[ "${decoded}" != *"${line}"* ]]; then
      echo "${output}"
      echo "${decoded}"
      echo "${TARGET} ${mode} stack trace doesn't have: ${line}" >&2
      exit 1
    fi
  done
}

run_mode plain
run_mode combined --combine

NATIVE_DIR="${NATIVE_DIR:-${ROOT_DIR}/build/${TARGET}/sdk/lib/toit/native}"
if [[ -n "${CLANG_TARGET}" && -f "${NATIVE_DIR}/native.flags" ]]; then
  native_support=(--directory "${NATIVE_DIR}" --target "${CLANG_TARGET}")
  if [[ "${TARGET}" == host && "$(uname)" == Darwin ]]; then
    # The macOS envelope has all the architectures of its run-image.
    native_support=(--directory "${NATIVE_DIR}")
    for arch in $(lipo -archs "${ROOT_DIR}/build/host/run_image/toit_run_image"); do
      native_support+=(--arch "${arch}")
    done
  fi
  if [[ -n "${QEMU}" ]]; then
    native_support+=(--sysroot "${TARGET}")
    export TOIT_SYSROOT="${SYSROOT}"
  fi
  for envelope in "${ENVELOPE_WITH_CONTAINERS}" "${CRASH_ENVELOPE}"; do
    "${TOIT}" tool firmware -e "${envelope}" native-support add "${native_support[@]}"
  done
  run_mode native --native
  run_mode combined-native --combine --native

  # Without the interpreter, all containers must have their sources.
  "${TOIT}" tool firmware -e "${ENVELOPE_WITH_CONTAINERS}" container uninstall snapshot
  EXPECTED=("${EXPECTED[@]:0:2}")
  run_mode native-no-interpreter --native --no-interpreter
  run_mode combined-native-no-interpreter --combine --native --no-interpreter
elif [[ "${REQUIRE_NATIVE:-}" == 1 ]]; then
  echo "The SDK for ${TARGET} has no support for native code" >&2
  exit 1
else
  echo "=== ${TARGET} native modes skipped: the SDK has no support for native code"
fi

echo "All ${TARGET} firmware modes passed."
