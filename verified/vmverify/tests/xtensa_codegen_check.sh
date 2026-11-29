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

# Checks the Xtensa (classic ESP32, ESP32-S3) builds of the device library
# for the code patterns of the known wrong-code bugs of the esp-rs
# toolchain (verified/XTENSA-RUST-FIXES.md). The Toit toolchain fixes them
# (docs/xtensa-rust-toolchain.md); the check stays as a guard for other
# toolchains and for regressions. Builds the library as the firmware does
# (`cargo +toit-esp` from verified/vmverify/staticlib, profile `device`,
# -Zbuild-std, the rustflags of verified/vmverify/.cargo/config.toml, the
# firmware's opt-levels for the core and for the verifier) with -C
# save-temps, and fails if
#
#   toolchain            the toolchain does not report the release the
#                        firmware build pins (TOIT_XTENSA_RUST_RELEASE in
#                        toolchains/idf/components/toit/CMakeLists.txt):
#                        a toolchain without our four fixes (the esp-rs
#                        release, say) is refused before any scan;
#   llvm#139 / rust#283  a part of a global's address is computed (IR: an
#                        `and`, `trunc`, shift or division of a `ptrtoint`
#                        of a global, or a `ptrtoint` instruction of one),
#                        the code the bug miscompiles;
#   llvm#140 / rust#284  a stack object is aligned above 16 bytes (IR), or
#                        any instruction but entry/movsp writes a1 (asm);
#   llvm#142 / rust#286  a function has a frame pointer or a variable-size
#                        alloca (IR), or SP moves at a call: any movsp (asm);
#   rust#278             a call across the language boundary passes more
#                        than six argument words with a sub-word integer or
#                        a byval object on the stack (IR signatures);
#   llvm#139 (differential, with XTENSA_LLC_STOCK and XTENSA_LLC_FIXED: two
#                        llc builds of the fork's LLVM without and with the
#                        #139 fix) the fixed llc compiles the library's
#                        bitcode differently from the stock one other than
#                        by commuting the operands of an add.
#
# Usage:
#   xtensa_codegen_check.sh [OPT-LEVEL]
#       the classic ESP32 with the core at OPT-LEVEL (default 3) and the
#       verifier at its Cargo.toml level (z);
#   xtensa_codegen_check.sh --config CHIP:CORE-OPT:VERIFIER-OPT[:FEATURES]
#       CHIP esp32 or esp32s3; VERIFIER-OPT empty for Cargo.toml's level;
#       FEATURES extra core features joined with `+` (e.g. split-loop);
#   xtensa_codegen_check.sh --firmware
#       every configuration the firmware links by default: for each Xtensa
#       chip the Kconfig defaults (toolchains/idf/components/toit/Kconfig,
#       overridden by toolchains/CHIP/sdkconfig) of
#       TOIT_VERIFIED_CORE_OPT_LEVEL and TOIT_VERIFIED_CORE_VERIFIER_OPT_LEVEL,
#       and the classic ESP32 once more with its split run loop (Kconfig
#       TOIT_VERIFIED_CORE_SPLIT_LOOP, the option for its small IRAM);
#   xtensa_codegen_check.sh --self-test
#       the scanners and the toolchain check against saved code that has
#       each pattern (tests/xtensa-codegen/: the reproductions of the four
#       bugs, as the stock llc compiles them), and against code that has
#       none: every rule must fire where its bug is and nowhere else. No
#       toolchain needed but llvm-dis.
# Needs the rustup toolchain XTENSA_RUST_TOOLCHAIN (default toit-esp),
# ESP-IDF's xtensa-esp-elf GCC (objdump; on the PATH or in ~/.espressif)
# and llvm-dis (LLVM_DIS).

set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VMVERIFY="$(cd "$HERE/.." && pwd)"
REPO="$(cd "$VMVERIFY/../.." && pwd)"
FIXTURES="$HERE/xtensa-codegen"
TOOLCHAIN="${XTENSA_RUST_TOOLCHAIN:-toit-esp}"
LLVM_DIS="${LLVM_DIS:-$(command -v llvm-dis || true)}"

# --- The scanners. -------------------------------------------------------------
# Each prints one line per finding, starting with the rule's name, and
# returns non-zero when it found something.

# Disassembly (objdump -d --no-show-raw-insn): SP writes and SP moves.
scan_dis() {
  awk '
    /^Disassembly of section / { lit = ($4 ~ /^\.literal/); next }
    lit { next }
    /^[0-9a-f]+ <.*>:$/ { fn = $2; next }
    {
      line = $0; sub(/^ *[0-9a-f]+:\t/, "", line); split(line, p, "\t"); m = p[1]; ops = p[2]
      gsub(/ /, "", ops); n = split(ops, o, ",")
    }
    m == "movsp" { print "llvm#142: SP moved with movsp in " fn ": " line; bad++; next }
    n >= 1 && o[1] == "a1" && m !~ /^(entry|retw|retw\.n|s32i|s32i\.n|s16i|s8i|s32e|ssi|ssip|beqz|bnez|beqz\.n|bnez\.n|bltz|bgez|beq|bne|blt|bge|bltu|bgeu|bany|bnone|ball|bnall|bbc|bbs|bbci|bbsi|beqi|bnei|blti|bgei|bltui|bgeui|wsr.*|wur.*|wfr|s32c1i)$/ {
      print "llvm#140: a1 written in " fn ": " line; bad++
    }
    END { exit (bad > 0) }
  ' "$1"
}

# LLVM IR (llvm-dis): alignment, frame pointers, dynamic allocas, parts of
# a global's address, FFI signatures.
scan_ll() {
  local f="$1" bad=0
  if grep -n -E 'alloca [^,]+, align (32|64|128|256|512|[0-9]{4,})' "$f" | sed 's/^/llvm#140: stack object aligned above 16 bytes: /'; then bad=1; fi
  if grep -n -E '= alloca [^,]+, i(32|64) %' "$f" | sed 's/^/llvm#142: variable-size alloca: /'; then bad=1; fi
  if grep -n -E '"frame-pointer"="(all|non-leaf|reserved)"' "$f" | sed 's/^/llvm#142: frame pointers enabled: /'; then bad=1; fi
  # #139: DAGCombine narrows the literal load of a global's address when
  # only part of it is used (low byte, upper half, top byte compared). In
  # optimized IR the address is a `ptrtoint` constant expression folded
  # into the instruction that takes the part, or a `ptrtoint` instruction
  # of the global; a full-width use (a phi, a store, an add) is not
  # narrowed.
  if grep -n -E '= (and|trunc|lshr|ashr|udiv|urem|sdiv|srem|shl|icmp)( [a-z]+)* i[0-9]+ ptrtoint \(ptr @|= (and|lshr|ashr|udiv|urem|sdiv|srem|shl)( [a-z]+)* i[0-9]+ [^,]+, ptrtoint \(ptr @|= ptrtoint ptr @' "$f" \
      | sed 's/^/llvm#139: part of a global'"'"'s address: /'; then bad=1; fi
  # #278: language-boundary functions: declarations, and definitions that
  # are neither internal nor Rust-mangled.
  grep -E '^(declare|define) ' "$f" | grep -v -E '@llvm\.' \
    | grep -v -E '^define (internal|private|hidden internal|linkonce|weak)' \
    | awk '
      {
        name = $0; sub(/^[^@]*@/, "", name); sub(/\(.*/, "", name)
        if (name ~ /^_R/ || name ~ /^_ZN/) next
        args = $0; sub(/^[^(]*\(/, "", args); sub(/\)[^)]*$/, "", args)
        depth = 0; cur = ""; n = 0; delete a
        for (i = 1; i <= length(args); i++) {
          c = substr(args, i, 1)
          if (c ~ /[({[<]/) depth++
          if (c ~ /[)}\]>]/) depth--
          if (c == "," && depth == 0) { a[++n] = cur; cur = ""; continue }
          cur = cur c
        }
        if (cur != "") a[++n] = cur
        w = 0
        for (j = 1; j <= n; j++) {
          t = a[j]; sub(/^ +/, "", t)
          if (t == "...") continue
          ww = (t ~ /^(i64|double)/) ? 2 : ((t ~ /^i128/) ? 4 : 1)
          if (ww == 2 && w % 2 == 1) w++
          if (w + ww > 6 && (t ~ /^i(8|16)( |$)/ || t ~ /byval/)) { print "rust#278: stack argument " j " of " name ": " t; bad++ }
          w += ww
        }
      }
      END { exit (bad > 0) }' || bad=1
  return $bad
}

# The release the firmware build pins, and the check of a `rustc -V` line.
pinned_release() {
  sed -n 's/^set(TOIT_XTENSA_RUST_RELEASE "\([^"]*\)".*/\1/p' "$REPO/toolchains/idf/components/toit/CMakeLists.txt"
}
check_version() {
  local version="$1" release="$2"
  if [ -z "$release" ]; then
    echo "toolchain: no TOIT_XTENSA_RUST_RELEASE in toolchains/idf/components/toit/CMakeLists.txt"
    return 1
  fi
  case "$version" in
    *"($release)") return 0 ;;
  esac
  echo "toolchain: '$version' is not the pinned release $release (a toolchain without the fixes of docs/xtensa-rust-toolchain.md)"
  return 1
}

# --- The self-test. ----------------------------------------------------------------
# FILE COUNT RULE...: the scanner of FILE's kind must report exactly the
# RULEs, in COUNT findings (0, no RULE: it must pass).
expect_rules() {
  local file="$1" count="$2"; shift 2
  local out status=0 got want n
  case "$file" in
    *.dis) out="$(scan_dis "$FIXTURES/$file")" || status=$? ;;
    *.ll)
      # Through bitcode and back: the fixture is valid IR, and the scanner
      # sees this llvm-dis's spelling of it (as for the library).
      "$LLVM_AS" "$FIXTURES/$file" -o "$SELF_TEST_DIR/${file%.ll}.bc" \
        || { echo "self-test FAIL: $file is not valid IR for $LLVM_AS"; return 1; }
      "$LLVM_DIS" "$SELF_TEST_DIR/${file%.ll}.bc" -o "$SELF_TEST_DIR/$file"
      out="$(scan_ll "$SELF_TEST_DIR/$file")" || status=$? ;;
  esac
  got="$(printf '%s\n' "$out" | sed -n 's/^\([a-z]*#[0-9]*\):.*/\1/p' | sort -u | tr '\n' ' ')"
  want="$(printf '%s\n' "$@" | sed '/^$/d' | sort -u | tr '\n' ' ')"
  if [ "$got" != "$want" ]; then
    echo "self-test FAIL: $file: reported '${got% }', expected '${want% }'"
    printf '%s\n' "$out"
    return 1
  fi
  n="$(printf '%s\n' "$out" | grep -c '^[a-z]*#[0-9]*:' || true)"
  if [ "$n" != "$count" ]; then
    echo "self-test FAIL: $file: $n findings, expected $count"
    printf '%s\n' "$out"
    return 1
  fi
  if [ $# -eq 0 ] && [ "$status" -ne 0 ]; then
    echo "self-test FAIL: $file: the scanner failed without a finding"; return 1
  fi
  if [ $# -gt 0 ] && [ "$status" -eq 0 ]; then
    echo "self-test FAIL: $file: findings but the scanner passed"; return 1
  fi
  echo "self-test ok: $file: ${want:-no finding} ($n)"
}

self_test() {
  local fails=0 release
  [ -n "$LLVM_DIS" ] || { echo "llvm-dis not found (set LLVM_DIS)"; return 1; }
  LLVM_AS="${LLVM_AS:-$(dirname "$LLVM_DIS")/llvm-as}"
  [ -x "$LLVM_AS" ] || { echo "llvm-as not found next to $LLVM_DIS (set LLVM_AS)"; return 1; }
  SELF_TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/xtensa-self-test.XXXXXX")"
  trap 'rm -rf "$SELF_TEST_DIR"; trap - RETURN' RETURN
  # The IR fixtures are the reproductions of the LLVM commits
  # (docs/xtensa-rust-toolchain.md), assembled to bitcode and disassembled
  # again with this llvm-dis, so the patterns are this LLVM's spelling.
  expect_rules r139-low-byte.ll 1 llvm#139 || fails=$((fails + 1))
  expect_rules r139-upper-half.ll 1 llvm#139 || fails=$((fails + 1))
  expect_rules r139-top-byte.ll 2 llvm#139 || fails=$((fails + 1))
  expect_rules r140-realign64.ll 1 llvm#140 || fails=$((fails + 1))
  expect_rules r142-frame-pointer.ll 1 llvm#142 || fails=$((fails + 1))
  expect_rules r142-vla.ll 1 llvm#142 || fails=$((fails + 1))
  expect_rules r278-byval-after-five.ll 1 rust#278 || fails=$((fails + 1))
  expect_rules r278-u16-stack.ll 1 rust#278 || fails=$((fails + 1))
  expect_rules clean.ll 0 || fails=$((fails + 1))
  # The assembly: what the stock llc made of the reproductions (#140: the
  # realignment with `add.n a1`; #142: SP moved with movsp around a call),
  # and the fixed llc's realignment (movsp: the check refuses every
  # realignment, fixed or not, because our code never needs one).
  expect_rules r140-stock.dis 1 llvm#140 || fails=$((fails + 1))
  expect_rules r142-stock.dis 2 llvm#142 || fails=$((fails + 1))
  expect_rules r140-fixed.dis 1 llvm#142 || fails=$((fails + 1))
  expect_rules clean.dis 0 || fails=$((fails + 1))
  release="$(pinned_release)"
  if check_version "rustc 1.99.0-nightly (ba718ce8f 2026-11-26) ($release)" "$release" > /dev/null; then
    echo "self-test ok: toolchain: the pinned release $release is accepted"
  else
    echo "self-test FAIL: toolchain: the pinned release $release is refused"; fails=$((fails + 1))
  fi
  if check_version "rustc 1.99.0-nightly (4e103d068 2026-10-28) (1.99.0.0)" "$release" > /dev/null; then
    echo "self-test FAIL: toolchain: the esp-rs release (without the fixes) is accepted"; fails=$((fails + 1))
  else
    echo "self-test ok: toolchain: the esp-rs release 1.99.0.0 is refused"
  fi
  if [ $fails -ne 0 ]; then echo "xtensa_codegen_check self-test: $fails failures"; return 1; fi
  echo "xtensa_codegen_check self-test: every rule fires where its bug is, none on clean code"
}

# --- One configuration. ---------------------------------------------------------------
# check_config CHIP CORE-OPT VERIFIER-OPT FEATURES
check_config() {
  local chip="$1" core_opt="$2" verifier_opt="$3" features="$4"
  local label="$chip core=$core_opt verifier=${verifier_opt:-Cargo.toml} features=device-runtime${features:++${features}}"
  local target mcpu
  case "$chip" in
    esp32) target=xtensa-esp32-none-elf; mcpu=esp32 ;;
    esp32s3) target=xtensa-esp32s3-none-elf; mcpu=esp32s3 ;;
    *) echo "unknown chip $chip (esp32, esp32s3)" >&2; return 2 ;;
  esac
  local out="${OUT:-$VMVERIFY/target/xtensa-check}/$chip-$core_opt-${verifier_opt:-toml}${features:+-${features//+/-}}"
  local gcc_bin objdump
  if command -v "xtensa-$chip-elf-objdump" > /dev/null; then
    gcc_bin="$(dirname "$(command -v "xtensa-$chip-elf-objdump")")"
  else
    gcc_bin="$(ls -d "$HOME"/.espressif/tools/xtensa-esp-elf/*/xtensa-esp-elf/bin | sort -V | tail -n 1)"
  fi
  objdump="$gcc_bin/xtensa-$chip-elf-objdump"
  # The firmware's cargo command (verified/CMakeLists.txt): the verifier's
  # level as its --config overrides, the core's as the profile's level.
  local args=(--profile device --lib --no-default-features --features "device-runtime${features:+,${features//+/,}}"
              -Zbuild-std=core,alloc --target "$target" --target-dir "$out/target")
  if [ -n "$verifier_opt" ]; then
    local level="$verifier_opt"
    [[ "$level" =~ ^[0-3]$ ]] || level="\"$level\""
    args+=(--config "profile.device.package.toit_vmverify.opt-level=$level"
           --config "profile.device.package.toit_spec.opt-level=$level")
  fi
  # -C save-temps keeps the bitcode. Given as a --config value, it is
  # appended to the [build] rustflags of ../.cargo/config.toml (RUSTFLAGS
  # would replace them, and the library would not be the firmware's).
  args+=(--config 'build.rustflags=["-C", "save-temps"]')
  mkdir -p "$out"
  local start status=0
  start=$(date +%s)
  echo "--- $label"
  (cd "$VMVERIFY/staticlib" && env -u RUSTFLAGS -u CARGO_ENCODED_RUSTFLAGS -u CARGO_BUILD_RUSTFLAGS \
      PATH="$gcc_bin:$PATH" CARGO_PROFILE_DEVICE_OPT_LEVEL="$core_opt" \
      cargo "+$TOOLCHAIN" build --verbose "${args[@]}") > "$out/cargo.log" 2>&1 \
    || { cat "$out/cargo.log"; echo "$label: the library did not build"; return 1; }
  # The library's rustc command (kept from the run that built it: cargo
  # rebuilds when the flags change) must have the rustflags of
  # ../.cargo/config.toml and save-temps.
  local cmd flag
  cmd="$(grep -E '^ *Running `.*rustc --crate-name toit_rust ' "$out/cargo.log" || true)"
  [ -n "$cmd" ] && printf '%s\n' "$cmd" > "$out/rustc-command.txt"
  if [ ! -s "$out/rustc-command.txt" ]; then
    echo "$label: no rustc command of toit_rust recorded (remove $out and run again)"; return 1
  fi
  while read -r flag; do
    if ! grep -qF -- "-C $flag" "$out/rustc-command.txt"; then
      echo "$label: the library was not built with -C $flag"; status=1
    fi
  done < <(sed -n '/^\[build\]/,/^\[/{s/^rustflags *= *\[\(.*\)\]/\1/p}' "$VMVERIFY/.cargo/config.toml" \
             | tr ',' '\n' | sed -n 's/^ *"\([^"]*\)" *$/\1/p' | grep -v '^-C$'; echo save-temps)
  [ $status -eq 0 ] || return 1
  local lib="$out/target/$target/device/libtoit_rust.a"
  rm -rf "$out/obj" "$out/bc"
  mkdir -p "$out/obj" "$out/bc"
  (cd "$out/obj" && "$gcc_bin/xtensa-$chip-elf-ar" x "$lib")
  # The bitcode of exactly the objects in the library.
  local o b f
  for o in "$out"/obj/*.o; do
    b="$(basename "$o" .o)"
    f="$(find "$out/target/$target" -name "$b.bc" -newermt "@$((start - 1))" | awk 'NR == 1')"
    [ -n "$f" ] || f="$(find "$out/target/$target" -name "$b.bc" | awk 'NR == 1')"
    if [ -n "$f" ]; then cp "$f" "$out/bc/"; else echo "$label: no bitcode for $b"; status=1; fi
  done

  for o in "$out"/obj/*.o; do "$objdump" -d --no-show-raw-insn "$o"; done > "$out/all.dis"
  scan_dis "$out/all.dis" || status=1
  for f in "$out"/bc/*.bc; do "$LLVM_DIS" "$f" -o -; done > "$out/all.ll"
  scan_ll "$out/all.ll" || status=1

  if [ -n "${XTENSA_LLC_STOCK:-}" ] && [ -n "${XTENSA_LLC_FIXED:-}" ]; then
    local ol v llc n
    for f in "$out"/bc/*.bc; do
      b="$(basename "$f" .bc)"
      case "$core_opt" in 3) ol=-O3 ;; *) ol=-O2 ;; esac
      case "$b" in toit_spec-*) ol=-O2 ;; esac
      for v in STOCK FIXED; do
        llc="XTENSA_LLC_$v"
        "${!llc}" "$ol" "-mcpu=$mcpu" -relocation-model=static -function-sections -data-sections \
          -filetype=obj "$f" -o "$out/$b.$v.o"
        "$objdump" -d --no-show-raw-insn "$out/$b.$v.o" | tail -n +4 > "$out/$b.$v.dis"
      done
      # A difference other than the commuted operands of an add (the fix
      # also changes how an aggregate constant's address is formed).
      # Counted, not grepped: `grep -q` would end the pipeline early.
      n="$(diff "$out/$b.STOCK.dis" "$out/$b.FIXED.dis" | grep '^[<>]' \
          | sed -E 's/add(\.n)?\t(a[0-9]+), (a[0-9]+), (a[0-9]+)/add \2 {\3 \4}/' \
          | awk '/^[<>].*add a[0-9]+ \{/ { split($0, x, /[{}]/); split(x[2], r, " "); k = (r[1] < r[2]) ? r[1] " " r[2] : r[2] " " r[1]; sub(/\{.*\}/, "{" k "}"); } { print substr($0, 3) }' \
          | sort | uniq -u | wc -l)" || true
      if [ "$n" -gt 0 ]; then
        echo "llvm#139: the fixed llc compiles $b differently ($n lines)"; status=1
      else
        echo "llvm#139 differential: $b compiles alike with and without the fix"
      fi
    done
  else
    echo "NOTE: llvm#139 differential not run (XTENSA_LLC_STOCK and XTENSA_LLC_FIXED unset); the IR rule covers the pattern"
  fi
  local secs=$(($(date +%s) - start))
  if [ $status -eq 0 ]; then
    echo "xtensa codegen ok: $label: none of the known wrong-code patterns ($(stat -c %s "$lib") bytes, $secs s)"
  else
    echo "xtensa codegen FAIL: $label ($secs s)"
  fi
  return $status
}

# The default of Kconfig symbol $1 for chip $2: toolchains/$2/sdkconfig if
# it sets it, else the first `default` of the Kconfig entry whose condition
# holds for the chip (conditions: none, IDF_TARGET_ARCH_XTENSA,
# IDF_TARGET_<CHIP>; any other stops the check).
kconfig_default() {
  local sym="$1" chip="$2" set
  set="$(sed -n "s/^CONFIG_$sym=\"\{0,1\}\([^\"]*\)\"\{0,1\}$/\1/p" "$REPO/toolchains/$chip/sdkconfig")"
  if grep -q "^CONFIG_$sym=" "$REPO/toolchains/$chip/sdkconfig"; then echo "$set"; return 0; fi
  awk -v sym="$sym" -v chip="${chip^^}" '
    $1 == "config" { inside = ($2 == sym); next }
    inside && $1 == "default" {
      v = $2; gsub(/"/, "", v)
      if (NF == 2) { print v; found = 1; exit }
      if ($3 != "if" || NF != 4) { print "unsupported: " $0 > "/dev/stderr"; exit 2 }
      c = $4
      if (c == "IDF_TARGET_ARCH_XTENSA" || c == "IDF_TARGET_" chip) { print v; found = 1; exit }
      if (c !~ /^IDF_TARGET_/) { print "unsupported condition: " $0 > "/dev/stderr"; exit 2 }
    }
    END { if (!found) exit 3 }' "$REPO/toolchains/idf/components/toit/Kconfig"
}

toolchain_check() {
  local version
  version="$(rustup run "$TOOLCHAIN" rustc -V 2>&1)" || { echo "toolchain: $TOOLCHAIN: $version"; return 1; }
  check_version "$version" "$(pinned_release)" || return 1
  echo "toolchain: $version"
}

case "${1:-}" in
  --self-test)
    self_test
    exit $?
    ;;
  --firmware)
    [ -n "$LLVM_DIS" ] || { echo "llvm-dis not found (set LLVM_DIS)"; exit 1; }
    toolchain_check || exit 1
    status=0
    configs=()
    for chip in esp32 esp32s3; do
      core="$(kconfig_default TOIT_VERIFIED_CORE_OPT_LEVEL "$chip")" || { echo "cannot read TOIT_VERIFIED_CORE_OPT_LEVEL for $chip"; exit 1; }
      verifier="$(kconfig_default TOIT_VERIFIED_CORE_VERIFIER_OPT_LEVEL "$chip")" || { echo "cannot read TOIT_VERIFIED_CORE_VERIFIER_OPT_LEVEL for $chip"; exit 1; }
      configs+=("$chip:$core:$verifier:")
      [ "$chip" = esp32 ] && configs+=("$chip:$core:$verifier:split-loop")
    done
    for c in "${configs[@]}"; do
      IFS=: read -r chip core verifier features <<< "$c"
      check_config "$chip" "$core" "$verifier" "$features" || status=1
    done
    exit $status
    ;;
  --config)
    [ -n "$LLVM_DIS" ] || { echo "llvm-dis not found (set LLVM_DIS)"; exit 1; }
    toolchain_check || exit 1
    IFS=: read -r chip core verifier features <<< "$2"
    check_config "$chip" "$core" "$verifier" "${features:-}"
    exit $?
    ;;
  *)
    [ -n "$LLVM_DIS" ] || { echo "llvm-dis not found (set LLVM_DIS)"; exit 1; }
    toolchain_check || exit 1
    check_config esp32 "${1:-3}" "" ""
    exit $?
    ;;
esac
