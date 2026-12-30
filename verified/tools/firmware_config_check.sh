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

# Checks that a linked ESP32 firmware is what the name of its configuration
# (verified/tools/device_firmware.sh) promises. ESP-IDF's Kconfig drops an
# option whose dependencies are off without a word: a configuration that
# asked for the proved collector without the verified core and the sandbox
# built the default firmware, and a measurement with it would have compared
# the default firmware with itself (master-sync's "experiment", 2026-12-20).
#
#   1. FAILS when a requested sdkconfig line (--requested, one CONFIG_X=V
#      per line, CONFIG_X=n for "not set") does not hold in the resolved
#      sdkconfig (--sdkconfig, the file the configuration step rewrote).
#   2. FAILS when the image (--syms: `nm` of toit.elf) lacks code the name
#      promises or has code it rules out, or when the generated sdkconfig.h
#      (--sdkconfig-h, what the VM was compiled with) lacks a define the name
#      promises (the collector's policy has no code of its own):
#        core         a symbol of the verified core's crate (18toit_verified_core)
#        verifier     toit_vmverify_verify (the install-time verifier, TOIT_SANDBOX)
#        cxx          toit::Interpreter::run(), at least 1 KB (the C++ interpreter
#                     of format 1; without it a stub that refuses format 1)
#        rgc          toit_gc_collect_inplace (the proved collector, TOIT_SANDBOX_RUST_GC)
#        experiment   toit_gc_collect_minor (TOIT_SANDBOX_RUST_GC_EXPERIMENT)
#        pin          _toit_hot_gc_flash_start (TOIT_SANDBOX_RUST_GC_PIN's section)
#        all          #define CONFIG_TOIT_SANDBOX_RUST_GC_ALL 1 (every process)
#      Configurations: default (cxx; no core, verifier, rgc), sandbox
#      (core, verifier; no cxx, rgc), rgc (sandbox + rgc; not all, no
#      experiment), rgcall (rgc + all), experiment (rgcall + experiment: the
#      minor and sweeping collections linked but never called; every heap
#      gets the compacting collection, hence +all), rgcall-pin (rgcall + pin).
#
# Usage: firmware_config_check.sh --config NAME --syms FILE --sdkconfig-h FILE
#            [--sdkconfig FILE --requested FILE]
#        firmware_config_check.sh --promises NAME   (prints the promises)
#        firmware_config_check.sh --self-test
# Exit status 0: the firmware keeps every promise; 1: it does not (each
# broken promise on a line starting "firmware check: FAIL:"); 2: usage.

set -u -o pipefail

CONFIG=""
SYMS=""
SDKCONFIG_H=""
SDKCONFIG=""
REQUESTED=""

# The promises of a configuration, one per line: "+MARKER" (must be in the
# firmware) or "-MARKER" (must not be).
promises() {
  case "$1" in
    default) printf '%s\n' +cxx -core -verifier -rgc -experiment -all ;;
    sandbox) printf '%s\n' +core +verifier -cxx -rgc -experiment -all ;;
    rgc) printf '%s\n' +core +verifier -cxx +rgc -all -experiment ;;
    rgcall) printf '%s\n' +core +verifier -cxx +rgc +all -experiment ;;
    experiment) printf '%s\n' +core +verifier -cxx +rgc +all +experiment ;;
    rgcall-pin) printf '%s\n' +core +verifier -cxx +rgc +all -experiment +pin ;;
    *) return 1 ;;
  esac
}

# Whether MARKER is in the firmware (status 0) or not (1).
has_marker() {
  case "$1" in
    core) grep -qE ' [tTwW] .*18toit_verified_core' "$SYMS" ;;
    verifier) grep -qE ' [tTwW] toit_vmverify_verify$' "$SYMS" ;;
    cxx)
      # The loop, not the stub that refuses format 1 without the interpreter
      # (74 bytes on the classic ESP32; the loop is 12 KB).
      local size
      size="$(awk 'NF == 4 && $3 ~ /^[tTwW]$/ && $4 == "_ZN4toit11Interpreter3runEv" { print $2; exit }' "$SYMS")"
      [ -n "$size" ] && [ $((16#$size)) -ge 1024 ] ;;
    rgc) grep -qE ' [tTwW] toit_gc_collect_inplace$' "$SYMS" ;;
    experiment) grep -qE ' [tTwW] toit_gc_collect_minor$' "$SYMS" ;;
    pin) grep -qE ' _toit_hot_gc_flash_start$' "$SYMS" ;;
    all) grep -qE '^#define CONFIG_TOIT_SANDBOX_RUST_GC_ALL 1$' "$SDKCONFIG_H" ;;
    *) echo "firmware_config_check.sh: unknown marker $1" >&2; return 2 ;;
  esac
}

check() {
  local fail=0 line key value p marker have
  if [ -n "$REQUESTED" ]; then
    while read -r line; do
      [ -n "$line" ] || continue
      key="${line%%=*}"
      value="${line#*=}"
      have="$(grep -E "^(# )?$key(=| is not set)" "$SDKCONFIG" | head -1)"
      [ -n "$have" ] || have="no line for it"
      if [ "$value" = n ]; then
        if grep -qE "^$key=" "$SDKCONFIG"; then
          echo "firmware check: FAIL: $CONFIG: requested $line, the configuration has $have"
          fail=1
        fi
      elif ! grep -qxF -- "$line" "$SDKCONFIG"; then
        echo "firmware check: FAIL: $CONFIG: requested $line, the configuration has $have (Kconfig dropped it: is an option it depends on off?)"
        fail=1
      fi
    done < "$REQUESTED"
  fi
  while read -r p; do
    marker="${p#?}"
    has_marker "$marker"
    case "$p:$?" in
      +*:0|-*:1) echo "ok: $CONFIG: $marker $( [ "${p:0:1}" = + ] && echo present || echo absent)" ;;
      +*:1) echo "firmware check: FAIL: $CONFIG: promises $marker, the firmware does not have it"; fail=1 ;;
      -*:0) echo "firmware check: FAIL: $CONFIG: rules out $marker, the firmware has it"; fail=1 ;;
      *) fail=1 ;;
    esac
  done < <(promises "$CONFIG")
  return $fail
}

self_test() {
  local dir status=0 here
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
  dir="$(mktemp -d)"
  trap 'rm -rf "$dir"' RETURN
  # The symbols of each kind of firmware (as `nm -S -n` prints them).
  printf '%s\n' '4008128c 00002f2e T _ZN4toit11Interpreter3runEv' '4010452c 00000161 T toit_start' > "$dir/syms-default"
  # A sandbox firmware keeps a stub of Interpreter::run (it refuses format 1).
  printf '%s\n' '4010452c 00000161 T toit_start' \
    '40081698 0000004a T _ZN4toit11Interpreter3runEv' \
    '400d0040 00000011 t _RNvNvNtCs1a2b3c_18toit_verified_core7machine8cold_run0' \
    '400e0000 00000100 T toit_vmverify_verify' > "$dir/syms-sandbox"
  { cat "$dir/syms-sandbox"; echo '400f0000 00000200 T toit_gc_collect_inplace'; } > "$dir/syms-rgc"
  { cat "$dir/syms-rgc"; echo '400f0200 00000200 T toit_gc_collect_minor'; } > "$dir/syms-experiment"
  { cat "$dir/syms-rgc"; echo '400d4000 A _toit_hot_gc_flash_start'; } > "$dir/syms-pin"
  echo '#define CONFIG_TOIT_VERIFIED_CORE 1' > "$dir/h-rgc"
  printf '%s\n' '#define CONFIG_TOIT_VERIFIED_CORE 1' '#define CONFIG_TOIT_SANDBOX_RUST_GC_ALL 1' > "$dir/h-all"
  : > "$dir/h-default"
  printf '%s\n' 'CONFIG_TOIT_VERIFIED_CORE=y' 'CONFIG_TOIT_SANDBOX=y' 'CONFIG_TOIT_SANDBOX_RUST_GC=y' \
    'CONFIG_TOIT_SANDBOX_RUST_GC_EXPERIMENT=y' '# CONFIG_TOIT_CXX_INTERPRETER is not set' > "$dir/sdk-experiment"
  # master-sync's "experiment": the collector options without the core and
  # the sandbox; the configuration step dropped them.
  printf '%s\n' '# CONFIG_TOIT_VERIFIED_CORE is not set' 'CONFIG_TOIT_CXX_INTERPRETER=y' > "$dir/sdk-dropped"
  printf '%s\n' 'CONFIG_TOIT_SANDBOX_RUST_GC=y' 'CONFIG_TOIT_SANDBOX_RUST_GC_EXPERIMENT=y' > "$dir/req-experiment"
  printf '%s\n' 'CONFIG_TOIT_VERIFIED_CORE=y' 'CONFIG_TOIT_CXX_INTERPRETER=n' > "$dir/req-core"
  # Each case: expected status, configuration, symbols, sdkconfig.h, and
  # optionally the resolved sdkconfig and the requested lines.
  local cases=(
    "0 default syms-default h-default"
    "0 sandbox syms-sandbox h-rgc"
    "0 rgc syms-rgc h-rgc"
    "0 rgcall syms-rgc h-all"
    "0 experiment syms-experiment h-all sdk-experiment req-experiment"
    "0 experiment syms-experiment h-all sdk-experiment req-core"
    "0 rgcall-pin syms-pin h-all"
    # An experiment whose heaps would not all get the compacting collection.
    "1 experiment syms-experiment h-rgc"
    # The defect: an "experiment" that is the default firmware.
    "1 experiment syms-default h-default"
    "1 experiment syms-experiment h-all sdk-dropped req-experiment"
    "1 sandbox syms-default h-default"
    "1 default syms-sandbox h-default"
    "1 rgc syms-sandbox h-rgc"
    "1 rgc syms-rgc h-all"
    "1 rgcall syms-rgc h-rgc"
    "1 rgcall syms-experiment h-all"
    "1 rgcall-pin syms-rgc h-all"
    "1 sandbox syms-sandbox h-rgc sdk-dropped req-core"
    # A sandbox firmware that still links the C++ interpreter.
    "1 sandbox syms-both h-rgc"
  )
  cat "$dir/syms-default" "$dir/syms-sandbox" > "$dir/syms-both"
  local c want name syms h sdk req args got
  for c in "${cases[@]}"; do
    read -r want name syms h sdk req <<< "$c"
    args=(--config "$name" --syms "$dir/$syms" --sdkconfig-h "$dir/$h")
    [ -n "${sdk:-}" ] && args+=(--sdkconfig "$dir/$sdk" --requested "$dir/$req")
    bash "$here" "${args[@]}" > "$dir/out" 2>&1
    got=$?
    if [ "$got" != "$want" ]; then
      cat "$dir/out"
      echo "FAIL: case '$c': exit status $got, expected $want"
      status=1
    elif [ "$want" = 1 ] && ! grep -q '^firmware check: FAIL:' "$dir/out"; then
      cat "$dir/out"
      echo "FAIL: case '$c': no FAIL line"
      status=1
    fi
  done
  # Every configuration of device_firmware.sh has promises.
  local cfg
  for cfg in $(bash "$(dirname "$here")/device_firmware.sh" --list-names); do
    promises "$cfg" > /dev/null || { echo "FAIL: configuration $cfg of device_firmware.sh has no promises"; status=1; }
  done
  if [ $status = 0 ]; then
    echo "firmware config check self-test: passed (${#cases[@]} cases)"
  else
    echo "firmware config check self-test: FAILED"
  fi
  return $status
}

while [ $# -gt 0 ]; do
  case "$1" in
    --config) shift; CONFIG="$1" ;;
    --syms) shift; SYMS="$1" ;;
    --sdkconfig-h) shift; SDKCONFIG_H="$1" ;;
    --sdkconfig) shift; SDKCONFIG="$1" ;;
    --requested) shift; REQUESTED="$1" ;;
    --promises) shift; promises "$1"; exit $? ;;
    --self-test) self_test; exit $? ;;
    -h|--help) sed -n '/^# Checks that a linked/,/^# broken promise/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "firmware_config_check.sh: unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done
if [ -z "$CONFIG" ] || [ -z "$SYMS" ] || [ -z "$SDKCONFIG_H" ]; then
  echo "firmware_config_check.sh: --config, --syms and --sdkconfig-h are required" >&2
  exit 2
fi
if [ -n "$REQUESTED" ] && [ -z "$SDKCONFIG" ]; then
  echo "firmware_config_check.sh: --requested needs --sdkconfig" >&2
  exit 2
fi
promises "$CONFIG" > /dev/null || { echo "firmware_config_check.sh: no promises for configuration '$CONFIG'" >&2; exit 2; }
check
