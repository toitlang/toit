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

# Checks that the verification tools whose versions the repository records
# are present and report those versions, before any check uses them
# (verified/check.sh section pinned-tools, which verified/gate.sh runs
# before every other part): a gate in a changed environment fails in
# seconds, naming the tool, instead of after hours on its last part.
#
#   verus     verified/tools/verus_pinned.sh locates the release
#             verified/VERUS-PIN pins (and its Rust toolchain);
#   cadical   verified/tools/cadical_pinned.sh locates (or builds once) the
#             CaDiCaL verified/CADICAL-PIN pins;
#   esbmc     $ESBMC (verified/cxx/env.sh) reports ESBMC_VERSION of
#             verified/cxx/install-tools.sh;
#   cbmc      $CBMC_BIN/cbmc reports CBMC_VERSION of install-tools.sh;
#   verifast  $VERIFAST (verified/cxx/annotated/env.sh) reports the
#             VERIFAST_VERSION that env.sh sets by default.
# Every tool is checked (the output has one line per tool, `ok` or
# `FAIL`); the exit status is 1 when one failed.
#
# Usage: verified/tools/pinned_tools_check.sh [--self-test]
# Environment: as the locators and env.sh (TOIT_VERUS_DIR, TOIT_CADICAL_DIR,
# CXXV_HOME, ACXX_HOME, ...); PINNED_TOOLS_INSTALL, another
# install-tools.sh to read the versions from (the self-test's).

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERIFIED="$(cd "$HERE/.." && pwd)"
SELF="$HERE/pinned_tools_check.sh"

# KEY of the shell assignments `KEY=VALUE` or `KEY="${KEY:-VALUE}"` in FILE.
recorded() {  # FILE KEY
  sed -n -e "s/^$2=\"\${$2:-\\([^}]*\\)}\"\$/\\1/p" -e "s/^$2=\\([^\$\"]*\\)\$/\\1/p" "$1" | head -1
}

check() {
  local failed=0 dir out v want
  ok() { printf 'ok    %-9s %s\n' "$1" "$2"; }
  bad() { printf 'FAIL  %-9s %s\n' "$1" "$2"; failed=1; }

  if dir="$("$HERE/verus_pinned.sh" 2> "$TMP/verus.err")"; then
    ok verus "$("$HERE/verus_pinned.sh" --version) in $dir"
  else
    bad verus "verified/tools/verus_pinned.sh: $(tr '\n' ' ' < "$TMP/verus.err")"
  fi

  if dir="$("$HERE/cadical_pinned.sh" 2> "$TMP/cadical.err")"; then
    ok cadical "$("$HERE/cadical_pinned.sh" --version) in $dir"
  else
    bad cadical "verified/tools/cadical_pinned.sh: $(tr '\n' ' ' < "$TMP/cadical.err")"
  fi

  # The model checkers and VeriFast of the tools directory.
  # shellcheck disable=SC1091
  source "$VERIFIED/cxx/env.sh"
  local install="${PINNED_TOOLS_INSTALL:-$VERIFIED/cxx/install-tools.sh}"
  want="$(recorded "$install" ESBMC_VERSION)"
  want="${want#v}"
  out="$({ "$ESBMC" --version 2> /dev/null || true; } | head -1)"
  if [ -z "$want" ]; then
    bad esbmc "no ESBMC_VERSION in $install"
  elif [[ "$out" =~ ^ESBMC\ version\ ([0-9.]+) ]] && { v="${BASH_REMATCH[1]}"; [ "$v" = "$want" ] || [ "$v" = "$want.0" ]; }; then
    ok esbmc "$v ($ESBMC)"
  else
    bad esbmc "$ESBMC reports '${out:-nothing}', $install records $want (verified/cxx/install-tools.sh esbmc)"
  fi
  want="$(recorded "$install" CBMC_VERSION)"
  out="$({ "$CBMC_BIN/cbmc" --version 2> /dev/null || true; } | head -1)"
  if [ -z "$want" ]; then
    bad cbmc "no CBMC_VERSION in $install"
  elif [ "${out%% *}" = "$want" ]; then
    ok cbmc "$want ($CBMC_BIN/cbmc)"
  else
    bad cbmc "$CBMC_BIN/cbmc reports '${out:-nothing}', $install records $want (verified/cxx/install-tools.sh cbmc)"
  fi

  # shellcheck disable=SC1091
  ACXX_WORK="$TMP" source "$VERIFIED/cxx/annotated/env.sh"
  want="$(recorded "$VERIFIED/cxx/annotated/env.sh" VERIFAST_VERSION)"
  # (Without arguments VeriFast prints its banner, on stderr.)
  out="$({ "$VERIFAST" 2>&1 || true; } | head -1)"
  if [ -z "$want" ]; then
    bad verifast "no VERIFAST_VERSION default in verified/cxx/annotated/env.sh"
  elif [[ "$out" == "VeriFast $want "* ]]; then
    ok verifast "$want ($VERIFAST)"
  else
    bad verifast "$VERIFAST reports '${out:-nothing}', verified/cxx/annotated/env.sh records $want (verified/cxx/annotated/install-tools.sh verifast)"
  fi

  if [ "$failed" = 0 ]; then
    echo "pinned tools: all present at their recorded versions"
  else
    echo "pinned tools: FAILED (see the FAIL lines)"
  fi
  return "$failed"
}

# --- Self-test ------------------------------------------------------------------

self_test() {
  local failed=0 t="$TMP/self"
  ok() { echo "ok    $1"; }
  bad() { echo "FAIL  $1"; failed=1; }
  mkdir -p "$t"
  # Fake tools: SCRIPT DIR NAME OUTPUT-LINE
  fake() {
    mkdir -p "$1"
    printf '#!/bin/sh\necho "%s"\n' "$3" > "$1/$2"
    chmod +x "$1/$2"
  }
  # A Verus release directory (verus_pinned.sh's checks: --version and its
  # files) of the pinned version.
  local vv f
  vv="$("$HERE/verus_pinned.sh" --version)"
  mkdir -p "$t/verus"
  printf '#!/bin/sh\nprintf "Verus\\n  Version: %s\\n"\n' "$vv" > "$t/verus/verus"
  chmod +x "$t/verus/verus"
  for f in rust_verify cargo-verus z3 version.json libverus_builtin_macros.so libverus_state_machines_macros.so; do
    : > "$t/verus/$f"
  done
  fake "$t/cadical" cadical "$("$HERE/cadical_pinned.sh" --version)"
  fake "$t/cadical-old" cadical "1.0.0"
  # The tools directories env.sh points at (CXXV_HOME, ACXX_HOME).
  printf 'ESBMC_VERSION=v8.6\nCBMC_VERSION=6.11.0\n' > "$t/install-tools.sh"
  local vf
  vf="$(recorded "$VERIFIED/cxx/annotated/env.sh" VERIFAST_VERSION)"
  good_env() {  # DIR: fakes of the recorded versions
    fake "$1/cxxv/tools/esbmc/release/bin" esbmc "ESBMC version 8.6.0 64-bit x86_64 linux"
    fake "$1/cxxv/tools/cbmc/usr/bin" cbmc "6.11.0 (cbmc-6.11.0)"
    fake "$1/acxx/tools/verifast-$vf/bin" verifast "VeriFast $vf (released) for C and Java"
  }
  run() {  # DIR CADICAL-DIR: the check in the fake environment
    env -u VERIFAST_VERSION TOIT_VERUS_DIR="$t/verus" TOIT_CADICAL_DIR="$2" CXXV_HOME="$1/cxxv" ACXX_HOME="$1/acxx" \
      PINNED_TOOLS_INSTALL="$t/install-tools.sh" "$SELF"
  }

  # 1. Everything at its recorded version: passes, one ok line per tool.
  good_env "$t/1"
  if run "$t/1" "$t/cadical" > "$t/1.out" 2>&1 && [ "$(grep -c '^ok ' "$t/1.out")" = 5 ]; then
    ok "every tool at its recorded version passes"
  else
    bad "every tool at its recorded version: $(tr '\n' ' ' < "$t/1.out")"
  fi

  # 2. Another ESBMC, a missing CBMC, another VeriFast, another CaDiCaL:
  #    fails, each named, the others still checked.
  good_env "$t/2"
  fake "$t/2/cxxv/tools/esbmc/release/bin" esbmc "ESBMC version 8.7.0 64-bit x86_64 linux"
  rm "$t/2/cxxv/tools/cbmc/usr/bin/cbmc"
  fake "$t/2/acxx/tools/verifast-$vf/bin" verifast "VeriFast 99.1 (released) for C and Java"
  if run "$t/2" "$t/cadical-old" > "$t/2.out" 2>&1; then
    bad "other versions passed: $(tr '\n' ' ' < "$t/2.out")"
  elif grep -q "^FAIL  esbmc .*reports 'ESBMC version 8.7.0.*records 8.6" "$t/2.out" \
      && grep -q "^FAIL  cbmc .*reports 'nothing'.*records 6.11.0" "$t/2.out" \
      && grep -q "^FAIL  verifast .*reports 'VeriFast 99.1.*records $vf" "$t/2.out" \
      && grep -q "^FAIL  cadical .*cadical_pinned.sh: .*reports version '1.0.0', the pin" "$t/2.out" \
      && grep -q '^ok    verus ' "$t/2.out" && grep -q '^pinned tools: FAILED' "$t/2.out"; then
    ok "another ESBMC, VeriFast and CaDiCaL and a missing CBMC fail, each named"
  else
    bad "other versions: unexpected output: $(tr '\n' ' ' < "$t/2.out")"
  fi

  # 3. A Verus of another version: fails, naming the locator.
  good_env "$t/3"
  if env -u VERIFAST_VERSION TOIT_VERUS_DIR="$t/3/verus" TOIT_CADICAL_DIR="$t/cadical" CXXV_HOME="$t/3/cxxv" ACXX_HOME="$t/3/acxx" \
      PINNED_TOOLS_INSTALL="$t/install-tools.sh" "$SELF" > "$t/3.out" 2>&1; then
    bad "a missing Verus passed: $(tr '\n' ' ' < "$t/3.out")"
  elif grep -q "^FAIL  verus .*verus_pinned.sh: .*TOIT_VERUS_DIR=$t/3/verus" "$t/3.out"; then
    ok "a Verus other than the pinned one fails, naming verus_pinned.sh"
  else
    bad "another Verus: unexpected output: $(tr '\n' ' ' < "$t/3.out")"
  fi

  if [ "$failed" = 0 ]; then
    echo "pinned_tools_check.sh self-test passed"
  else
    echo "pinned_tools_check.sh self-test FAILED"
  fi
  return "$failed"
}

TMP="$(mktemp -d "${TMPDIR:-/tmp}/pinned-tools.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
case "${1:-}" in
  "") check ;;
  --self-test) self_test ;;
  -h|--help) sed -n '/^# Checks/,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' ;;
  *) echo "pinned_tools_check.sh: unknown argument: $1 (--help)" >&2; exit 2 ;;
esac
