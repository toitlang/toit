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

# Checks the proved collector (verified/gc, README.md):
#   verus    Verus with 64-bit words, the bridge included (the spec and
#            core crates imported from their exported metadata; they are
#            verified by verified/check.sh, here only exported).
#   verus32  The same with 32-bit words (i686).
#            Both with the Verus installations of verified/check.sh
#            (verified/tools/verus_target.sh: the pinned Verus,
#            verified/VERUS-PIN, and the vstd every proof of the gate
#            uses), JSON output with the per-function resource use
#            (--json-dir DIR: copied to DIR/gc.json and DIR/gc.word32.json,
#            the device configuration's to DIR/gc-dev.json and
#            DIR/gc-dev.word32.json, for verified/check.sh section
#            rlimit-margin). Each verifies four configurations: no crate
#            features (devices), the hosts' features (HOST_FEATURES), the
#            EXPERIMENTAL device features (DEVICE_FEATURES) and the
#            EXPERIMENTAL device configuration A with the 512-entry mark
#            stack (DEVICE_A512_FEATURES).
#   audit    The escape hatches of src/ against the crate's entries in
#            verified/TRUSTED.toml (counts per file and kind; unlisted or
#            changed counts fail; verified/tools/trust_audit.toit checks the
#            same entries with the repository's audit), cross-checked with
#            `verus --no-cheating`: every location it rejects must be listed.
#   test     cargo test, 64-bit and i686.
#   nopanic  The collector behind a C entry (nopanic/) linked for riscv32imac
#            and thumbv7m with --gc-sections: no panic or formatting
#            machinery may survive; prints the code size.
#
# Usage: verified/gc/check.sh [--only NAME[,NAME...]] [--json-dir DIR]
# Exit code non-zero on any failure.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERIFIED="$(cd "$HERE/.." && pwd)"
REPO="$(cd "$VERIFIED/.." && pwd)"
BUILD="$REPO/build/gc-check"
mkdir -p "$BUILD"
export TMPDIR="${TMPDIR:-$REPO/build/tmp}"
mkdir -p "$TMPDIR"
JOBS="${JOBS:-6}"

ONLY=""
JSON_DIR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --only) shift; ONLY="$1" ;;
    --json-dir) shift; JSON_DIR="$1" ;;
    -h|--help) sed -n '/^# Checks/,/^# Exit/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
HOST_FEATURES="--cfg feature=\"large-mark-stack\" --cfg feature=\"page-guess\" --cfg feature=\"page-shift\" --cfg feature=\"fused-slide\" --cfg feature=\"page-bracket\" --cfg feature=\"mark-scan\" --cfg feature=\"page-bounds\""
# The EXPERIMENTAL device configuration (Kconfig
# TOIT_SANDBOX_RUST_GC_EXPERIMENT_FEATURES; DEVICE-GEN.md section 19): the
# hosts' features with the 512-entry mark stack instead of the 1024-entry one.
DEVICE_FEATURES="--cfg feature=\"mark-stack-512\" --cfg feature=\"page-guess\" --cfg feature=\"page-shift\" --cfg feature=\"fused-slide\" --cfg feature=\"page-bracket\" --cfg feature=\"mark-scan\" --cfg feature=\"page-bounds\""
# The EXPERIMENTAL device configuration A with the 512-entry mark stack
# (DEVICE-GEN.md stage 10): mark-scan, fused-slide and page-bounds only.
DEVICE_A512_FEATURES="--cfg feature=\"mark-stack-512\" --cfg feature=\"fused-slide\" --cfg feature=\"mark-scan\" --cfg feature=\"page-bounds\""
want() { [ -z "$ONLY" ] || [[ ",$ONLY," == *",$1,"* ]]; }

FAILED=0
fail() { echo "FAIL: $*"; FAILED=1; }
section() { echo; echo "== $*"; }

W64_TARGET=x86_64-unknown-linux-gnu
W32_TARGET=i686-unknown-linux-gnu
# The Verus installation for TARGET (verified/tools/verus_target.sh).
pinned_verus() {
  flock "$REPO/build/.verus-target.lock" "$VERIFIED/tools/verus_target.sh" "$1" "$REPO/build/verus-$1"
}
CORE_CFGS=(--cfg toit_vcore_hosted --cfg 'feature="checked-loop"' --cfg 'feature="layout-tables"' --cfg 'feature="preempt-a-lot"')

# The spec's and the core's metadata for the import, per word width, cached
# by the hash of their sources and of the Verus installations (stamps).
deps_hash() {
  (cd "$VERIFIED" && { find spec/src core/src spec/Cargo.toml core/Cargo.toml -type f -print0 | sort -z \
     | xargs -0 sha256sum; cat "$REPO"/build/verus-*-unknown-linux-gnu/stamp 2> /dev/null; } | sha256sum | cut -c1-16)
}
export_deps() {  # VERUS OUTDIR [TARGET-ARGS...]
  local verus="$1" out="$2"; shift 2
  if [ -f "$out/done" ]; then return 0; fi
  mkdir -p "$out"
  (cd "$VERIFIED/spec" && "$verus" --crate-type=lib "$@" --crate-name toit_spec src/lib.rs --no-verify \
      --export "$out/toit_spec.vir" --compile -o "$out/libtoit_spec.rlib") > "$out/spec.log" 2>&1 || return 1
  (cd "$VERIFIED/core" && "$verus" --crate-type=lib "$@" --crate-name toit_verified_core "${CORE_CFGS[@]}" \
      --extern "toit_spec=$out/libtoit_spec.rlib" --import "toit_spec=$out/toit_spec.vir" src/lib.rs --no-verify \
      --export "$out/toit_verified_core.vir" --compile -o "$out/libtoit_verified_core.rlib") > "$out/core.log" 2>&1 || return 1
  touch "$out/done"
}
bridge_args() {  # OUTDIR
  echo "--cfg toit_gc_bridge --extern toit_spec=$1/libtoit_spec.rlib --import toit_spec=$1/toit_spec.vir" \
       "--extern toit_verified_core=$1/libtoit_verified_core.rlib --import toit_verified_core=$1/toit_verified_core.vir"
}
run_verus() {  # NAME VERUS LOG JSON [ARGS...]
  local name="$1" verus="$2" log="$3" json="$4"; shift 4
  local start end rc verified errors total smt
  start=$(date +%s.%N)
  (cd "$HERE" && "$verus" --crate-type=lib "$@" src/lib.rs --output-json --time-expanded) > "$json" 2> "$log"
  rc=$?
  end=$(date +%s.%N)
  read -r verified errors total smt <<< "$(jq -r 'select(.["verification-results"])
      | "\(.["verification-results"].verified) \(.["verification-results"].errors) \(.["times-ms"].total) \(.["times-ms"].smt["smt-run"])"' \
      "$json" 2> /dev/null | tail -1)"
  printf '%-8s %s verified, %s errors; total %s ms (SMT %s ms), wall %s s\n' "$name" "${verified:-?}" "${errors:-?}" \
    "${total:-?}" "${smt:-?}" "$(awk -v s="$start" -v e="$end" 'BEGIN { printf "%.1f", e - s }')"
  if [ "$rc" -ne 0 ] || [ -z "$verified" ] || [ "${errors:-1}" != 0 ]; then
    grep -E '^error|^ *--> ' "$log" | head -40
    fail "$name: Verus did not report 0 errors (log: $log)"
  fi
}

# The pinned Verus (verified/VERUS-PIN, verified/tools/verus_pinned.sh) first
# on the PATH, its Z3 the solver; never another version.
if want verus || want verus32 || want audit; then
  if VERUS_DIR="$("$VERIFIED/tools/verus_pinned.sh")"; then
    export PATH="$VERUS_DIR:$PATH" VERUS_Z3_PATH="$VERUS_DIR/z3"
  else
    fail "the pinned Verus cannot be located (verified/tools/verus_pinned.sh, see above)"
  fi
fi

# The installations first: their stamps are part of the cache key.
V64=""; V32=""
if want verus || want audit; then
  V64="$(pinned_verus "$W64_TARGET")" || fail "cannot set up Verus for $W64_TARGET (verified/tools/verus_target.sh)"
fi
if want verus32; then
  V32="$(pinned_verus "$W32_TARGET")" || fail "cannot set up Verus for $W32_TARGET (verified/tools/verus_target.sh)"
fi
HASH="$(deps_hash)"
D64="$REPO/build/gcdeps/$HASH/w64"
D32="$REPO/build/gcdeps/$HASH/w32"

if want verus && [ -n "$V64" ]; then
  section "Verus, 64-bit words ($(verus --version 2>/dev/null | sed -n 's/^ *Version: //p'), $W64_TARGET)"
  if export_deps "$V64" "$D64" --target "$W64_TARGET"; then
    # shellcheck disable=SC2046
    run_verus gc "$V64" "$BUILD/verus64.log" "$BUILD/verus64.json" --target "$W64_TARGET" $(bridge_args "$D64")
    # The host features (Cargo.toml: large-mark-stack, page-guess) change the
    # mark stack size and add the page guess: verified as well.
    # shellcheck disable=SC2046
    run_verus gc-host "$V64" "$BUILD/verus64h.log" "$BUILD/verus64h.json" --target "$W64_TARGET" $(bridge_args "$D64") $HOST_FEATURES
    # The EXPERIMENTAL device features (mark-stack-512 instead of large-mark-stack).
    # shellcheck disable=SC2046
    run_verus gc-dev "$V64" "$BUILD/verus64d.log" "$BUILD/verus64d.json" --target "$W64_TARGET" $(bridge_args "$D64") $DEVICE_FEATURES
    # shellcheck disable=SC2046
    run_verus gc-a512 "$V64" "$BUILD/verus64a.log" "$BUILD/verus64a.json" --target "$W64_TARGET" $(bridge_args "$D64") $DEVICE_A512_FEATURES
    [ -n "$JSON_DIR" ] && cp "$BUILD/verus64.json" "$JSON_DIR/gc.json" && cp "$BUILD/verus64d.json" "$JSON_DIR/gc-dev.json"
  else
    fail "cannot export the spec and core crates (logs in $D64)"
  fi
fi

if want verus32 && [ -n "$V32" ]; then
  section "Verus, 32-bit words ($W32_TARGET)"
  if export_deps "$V32" "$D32" --target "$W32_TARGET"; then
    # shellcheck disable=SC2046
    run_verus gc32 "$V32" "$BUILD/verus32.log" "$BUILD/verus32.json" --target "$W32_TARGET" $(bridge_args "$D32")
    # shellcheck disable=SC2046
    run_verus gc32-host "$V32" "$BUILD/verus32h.log" "$BUILD/verus32h.json" --target "$W32_TARGET" $(bridge_args "$D32") $HOST_FEATURES
    # shellcheck disable=SC2046
    run_verus gc32-dev "$V32" "$BUILD/verus32d.log" "$BUILD/verus32d.json" --target "$W32_TARGET" $(bridge_args "$D32") $DEVICE_FEATURES
    # shellcheck disable=SC2046
    run_verus gc32-a512 "$V32" "$BUILD/verus32a.log" "$BUILD/verus32a.json" --target "$W32_TARGET" $(bridge_args "$D32") $DEVICE_A512_FEATURES
    [ -n "$JSON_DIR" ] && cp "$BUILD/verus32.json" "$JSON_DIR/gc.word32.json" && cp "$BUILD/verus32d.json" "$JSON_DIR/gc-dev.word32.json"
  else
    fail "cannot export the spec and core crates for $W32_TARGET (logs in $D32)"
  fi
fi

if want audit; then
  section "Escape hatches (TRUSTED.toml)"
  # Occurrences per file and kind, in code (comments stripped).
  found="$BUILD/hatches.txt"
  : > "$found"
  for f in "$HERE"/src/*.rs; do
    rel="src/$(basename "$f")"
    code="$(sed -e 's://.*$::' "$f")"
    # PATTERN@KIND; occurrences, not lines.
    for pat in 'external_body@external_body' 'external_fn_specification@external_fn_specification' \
               'assume_specification@assume_specification' 'verifier::external\b@external' \
               '\bassume\(@assume' '\badmit\(@admit' 'assume_new@assume_new' '\bunsafe\b@unsafe' \
               'global size_of@global_layout' 'verifier::truncate@truncate' 'inline_air@inline_air' \
               'assume_termination@assume_termination' 'exec_allows_no_decreases_clause@no_decreases'; do
      re="${pat%@*}"; kind="${pat##*@}"
      n=$(grep -oE "$re" <<< "$code" | wc -l)
      if [ "$n" -gt 0 ]; then echo "$rel $kind $n" >> "$found"; fi
    done
  done
  listed="$BUILD/listed.txt"
  # The crate's entries of the kinds scanned above, summed per file and
  # kind (the scan counts per file; a file may hold several items of a
  # kind, e.g. entry.rs's two derivation points).
  awk -F' = ' '/^crate/ {gsub(/"/, "", $2); c=$2} /^file/ {gsub(/"/, "", $2); f=$2} /^kind/ {gsub(/"/, "", $2); k=$2}
       /^count/ {if (c == "gc" && k != "plain_rust_item") n[f " " k] += $2}
       END {for (key in n) print key, n[key]}' \
    "$REPO/verified/TRUSTED.toml" > "$listed"
  if diff <(sort "$found") <(sort "$listed") > "$BUILD/hatches.diff"; then
    echo "escape hatches match verified/TRUSTED.toml ($(wc -l < "$found") entries)"
  else
    cat "$BUILD/hatches.diff"
    fail "escape hatches differ from verified/TRUSTED.toml (< found, > listed)"
  fi
  # Verus' own detector: each rejected location must be a listed file.
  if [ -n "$V64" ] && export_deps "$V64" "$D64" --target "$W64_TARGET"; then
    # shellcheck disable=SC2046
    (cd "$HERE" && "$V64" --crate-type=lib --target "$W64_TARGET" $(bridge_args "$D64") src/lib.rs --no-cheating --no-verify) > "$BUILD/nocheat.log" 2>&1
    bad=0
    while read -r loc; do
      file="${loc%%:*}"
      if ! awk '{print $1}' "$listed" | grep -qx "$file"; then echo "unlisted: $loc"; bad=1; fi
    done < <(grep -A1 -E 'not allowed with `--no-cheating`' "$BUILD/nocheat.log" | sed -n 's/^ *--> \(src\/[^ ]*\)$/\1/p')
    if [ "$bad" -ne 0 ]; then fail "verus --no-cheating rejects unlisted locations"; else
      echo "verus --no-cheating: $(grep -c 'not allowed with `--no-cheating`' "$BUILD/nocheat.log") rejected locations, all listed"
    fi
  fi
fi

if want test; then
  section "Tests (cargo test, 64-bit and $W32_TARGET)"
  for target in "" "$W32_TARGET"; do
    targs=()
    [ -n "$target" ] && targs=(--target "$target")
    if (cd "$HERE" && CARGO_TARGET_DIR="$REPO/build/gc-target" cargo test -q -j"$JOBS" --release "${targs[@]}") \
        > "$BUILD/test${target:+-$target}.log" 2>&1; then
      echo "${target:-host}: $(grep -E '^test result' "$BUILD/test${target:+-$target}.log" | awk '{s += $4} END {print s}') tests passed"
    else
      tail -30 "$BUILD/test${target:+-$target}.log"
      fail "cargo test ${target:-host}"
    fi
  done
fi

if want nopanic; then
  section "No panic paths (riscv32imac, thumbv7m; opt-level s)"
  FORBIDDEN='core::panicking|core::fmt|rust_begin_unwind|toit_gc_panic|panic_bounds_check|slice_index|slice_start_index|slice_end_index|unwrap_failed|expect_failed|handle_alloc_error|capacity_overflow'
  RVGCC="$(command -v riscv32-esp-elf-gcc || ls -d "$HOME"/.espressif/tools/riscv32-esp-elf/esp-1[0-9]*/riscv32-esp-elf/bin/riscv32-esp-elf-gcc 2>/dev/null | sort -V | tail -1)"
  for spec in "riscv32imac-unknown-none-elf:$RVGCC:-march=rv32imac_zicsr_zifencei -mabi=ilp32" \
              "thumbv7m-none-eabi:$(command -v arm-none-eabi-gcc):-mcpu=cortex-m3 -mthumb"; do
    target="${spec%%:*}"; rest="${spec#*:}"; gcc="${rest%%:*}"; flags="${rest#*:}"
    if [ -z "$gcc" ] || [ ! -x "$gcc" ]; then fail "$target: no C toolchain"; continue; fi
    prefix="$(basename "$gcc" | sed 's/-gcc$//')"
    nm="$(dirname "$gcc")/$prefix-nm"; size="$(dirname "$gcc")/$prefix-size"
    tdir="$REPO/build/gc-nopanic"
    if ! (cd "$HERE/nopanic" && CARGO_TARGET_DIR="$tdir" cargo build -q -j"$JOBS" --release --target "$target") > "$BUILD/nopanic-$target.log" 2>&1; then
      tail -20 "$BUILD/nopanic-$target.log"; fail "$target: build"; continue
    fi
    elf="$BUILD/nopanic-$target.elf"
    # shellcheck disable=SC2086
    if ! "$gcc" $flags -nostdlib -Os -ffunction-sections -Wl,--gc-sections -Wl,-e,toit_gc_collect -Wl,-u,toit_gc_collect \
        -o "$elf" "$HERE/nopanic/stubs.c" "$tdir/$target/release/libtoit_gc_nopanic.a" >> "$BUILD/nopanic-$target.log" 2>&1; then
      tail -20 "$BUILD/nopanic-$target.log"; fail "$target: link"; continue
    fi
    if "$nm" -C "$elf" | grep -E "$FORBIDDEN"; then
      fail "$target: panic machinery linked"
    else
      stubs=$("$nm" -S --defined-only "$elf" | awk '/ toit_gc_page_| toit_gc_panic/ {s += strtonum("0x" $2)} END {print s + 0}')
      text=$("$size" -A "$elf" | awk '$1 == ".text" {print $2}')
      echo "$target: no panic paths; collector .text $((text - stubs)) bytes"
    fi
    felf="$BUILD/nopanic-finish-$target.elf"
    # shellcheck disable=SC2086
    if "$gcc" $flags -nostdlib -Os -ffunction-sections -Wl,--gc-sections -Wl,-e,toit_gc_inplace -Wl,-u,toit_gc_inplace \
        -o "$felf" "$HERE/nopanic/stubs.c" "$tdir/$target/release/libtoit_gc_nopanic.a" >> "$BUILD/nopanic-$target.log" 2>&1; then
      if "$nm" -C "$felf" | grep -E "$FORBIDDEN"; then
        fail "$target: panic machinery linked (in-place)"
      else
        stubs=$("$nm" -S --defined-only "$felf" | awk '/ toit_gc_page_| toit_gc_panic/ {s += strtonum("0x" $2)} END {print s + 0}')
        text=$("$size" -A "$felf" | awk '$1 == ".text" {print $2}')
        echo "$target: no panic paths; in-place collector (mark, places, update, slide, nodes) .text $((text - stubs)) bytes"
      fi
    else
      fail "$target: link (in-place)"
    fi
    # The sweeping collection through its real C entry (entry.rs, crate
    # feature `sweep`; SWEEP.md S1): check, trace, sweep, live words. A
    # separate build, so that the sizes above are a library's without it.
    selfp="$BUILD/nopanic-sweep-$target.elf"
    sdir="$REPO/build/gc-nopanic-sweep"
    # shellcheck disable=SC2086
    if (cd "$HERE/nopanic" && CARGO_TARGET_DIR="$sdir" cargo build -q -j"$JOBS" --release --target "$target" --features sweep) \
        >> "$BUILD/nopanic-$target.log" 2>&1 \
       && "$gcc" $flags -nostdlib -Os -ffunction-sections -Wl,--gc-sections -Wl,-e,toit_gc_collect_sweep -Wl,-u,toit_gc_collect_sweep \
        -o "$selfp" "$HERE/nopanic/stubs.c" "$sdir/$target/release/libtoit_gc_nopanic.a" >> "$BUILD/nopanic-$target.log" 2>&1; then
      if "$nm" -C "$selfp" | grep -E "$FORBIDDEN"; then
        fail "$target: panic machinery linked (sweep)"
      else
        stubs=$("$nm" -S --defined-only "$selfp" | awk '/ toit_gc_page_| toit_gc_panic/ {s += strtonum("0x" $2)} END {print s + 0}')
        text=$("$size" -A "$selfp" | awk '$1 == ".text" {print $2}')
        echo "$target: no panic paths; sweeping collection (entry, trace, sweep, nodes) .text $((text - stubs)) bytes"
      fi
    else
      fail "$target: link (sweep)"
    fi
    # The evacuating collection through its C entry (entry.rs, crate
    # feature `evacuate`; EVACUATE.md E4): check, trace, sweep with live
    # words, copy, update, seal. A third build, for the same reason.
    eelf="$BUILD/nopanic-evacuate-$target.elf"
    edir="$REPO/build/gc-nopanic-evacuate"
    # shellcheck disable=SC2086
    if (cd "$HERE/nopanic" && CARGO_TARGET_DIR="$edir" cargo build -q -j"$JOBS" --release --target "$target" --features evacuate) \
        >> "$BUILD/nopanic-$target.log" 2>&1 \
       && "$gcc" $flags -nostdlib -Os -ffunction-sections -Wl,--gc-sections -Wl,-e,toit_gc_collect_evacuate -Wl,-u,toit_gc_collect_evacuate \
        -o "$eelf" "$HERE/nopanic/stubs.c" "$edir/$target/release/libtoit_gc_nopanic.a" >> "$BUILD/nopanic-$target.log" 2>&1; then
      if "$nm" -C "$eelf" | grep -E "$FORBIDDEN"; then
        fail "$target: panic machinery linked (evacuate)"
      else
        stubs=$("$nm" -S --defined-only "$eelf" | awk '/ toit_gc_page_| toit_gc_panic/ {s += strtonum("0x" $2)} END {print s + 0}')
        text=$("$size" -A "$eelf" | awk '$1 == ".text" {print $2}')
        echo "$target: no panic paths; evacuating collection (entry, trace, sweep, copy, update, seal) .text $((text - stubs)) bytes"
      fi
    else
      fail "$target: link (evacuate)"
    fi
    melf="$BUILD/nopanic-mark-$target.elf"
    # shellcheck disable=SC2086
    if ! "$gcc" $flags -nostdlib -Os -ffunction-sections -Wl,--gc-sections -Wl,-e,toit_gc_mark -Wl,-u,toit_gc_mark \
        -o "$melf" "$HERE/nopanic/stubs.c" "$tdir/$target/release/libtoit_gc_nopanic.a" >> "$BUILD/nopanic-$target.log" 2>&1; then
      tail -20 "$BUILD/nopanic-$target.log"; fail "$target: link (mark)"; continue
    fi
    if "$nm" -C "$melf" | grep -E "$FORBIDDEN"; then
      fail "$target: panic machinery linked (mark)"
    else
      stubs=$("$nm" -S --defined-only "$melf" | awk '/ toit_gc_page_| toit_gc_panic/ {s += strtonum("0x" $2)} END {print s + 0}')
      text=$("$size" -A "$melf" | awk '$1 == ".text" {print $2}')
      echo "$target: no panic paths; mark phase .text $((text - stubs)) bytes"
    fi
    pelf="$BUILD/nopanic-places-$target.elf"
    # shellcheck disable=SC2086
    if ! "$gcc" $flags -nostdlib -Os -ffunction-sections -Wl,--gc-sections -Wl,-e,toit_gc_places -Wl,-u,toit_gc_places \
        -o "$pelf" "$HERE/nopanic/stubs.c" "$tdir/$target/release/libtoit_gc_nopanic.a" >> "$BUILD/nopanic-$target.log" 2>&1; then
      tail -20 "$BUILD/nopanic-$target.log"; fail "$target: link (places)"; continue
    fi
    if "$nm" -C "$pelf" | grep -E "$FORBIDDEN"; then
      fail "$target: panic machinery linked (places)"
    else
      stubs=$("$nm" -S --defined-only "$pelf" | awk '/ toit_gc_page_| toit_gc_panic/ {s += strtonum("0x" $2)} END {print s + 0}')
      text=$("$size" -A "$pelf" | awk '$1 == ".text" {print $2}')
      echo "$target: no panic paths; mark + places .text $((text - stubs)) bytes"
    fi
  done
fi

echo
if [ "$FAILED" -ne 0 ]; then echo "verified/gc/check.sh: FAILED"; exit 1; fi
echo "verified/gc/check.sh: all checks passed"
