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

# Proof mutants of the verified core's primitive contracts
# (verified/spec/src/v2/prim_core*.rs): small changes of a primitive's
# implementation that the functional contract must reject. Each mutant of
# MUTANTS (default verified/tools/prim_mutants.txt) is applied to a scratch
# copy of verified/core under OUT (default build/prim-mutants), Verus (the
# pinned release, verus_pinned.sh and verus_target.sh as in check.sh) runs
# on the mutant's module only, and the mutant is
#   killed    Verus reports at least one verification error,
#   SURVIVED  Verus reports 0 errors (the contract does not bite),
#   BROKEN    the mutant does not apply exactly once, or Verus did not get
#             to verification (a compile error: the mutant is malformed).
# The sources of the checkout are never written. The spec crate is
# exported once (without verifying it: the gate's section verus does that).
#
# MUTANTS has one mutant per line, five fields separated by tabs:
#   NAME  FILE (relative to verified/core)  MODULE (--verify-module)  OLD  NEW
# OLD must occur exactly once in FILE; it is replaced by NEW. In OLD and NEW
# `\n` stands for a newline and `\t` for a tab. Lines starting with `#` and
# empty lines are ignored.
#
# Usage: prim_mutants.sh [--width 64|32] [--only REGEX] [--list FILE] [--out DIR]
# Exit status 0 when every mutant is killed, 1 otherwise, 2 on usage errors.
# Each mutant's Verus log is OUT/NAME.log; the summary OUT/summary.txt.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERIFIED="$(cd "$HERE/.." && pwd)"
REPO="$(cd "$VERIFIED/.." && pwd)"
WIDTH=64
ONLY=""
LIST="$HERE/prim_mutants.txt"
OUT="$REPO/build/prim-mutants"

usage() { echo "usage: $0 [--width 64|32] [--only REGEX] [--list FILE] [--out DIR]" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --width) WIDTH="${2:-}"; shift 2 ;;
    --only) ONLY="${2:-}"; shift 2 ;;
    --list) LIST="${2:-}"; shift 2 ;;
    --out) OUT="${2:-}"; shift 2 ;;
    *) usage ;;
  esac
done
case "$WIDTH" in
  64) TARGET=x86_64-unknown-linux-gnu ;;
  32) TARGET=i686-unknown-linux-gnu ;;
  *) usage ;;
esac
[ -f "$LIST" ] || { echo "prim_mutants.sh: no mutant list $LIST" >&2; exit 2; }

mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
case "$OUT" in
  "$VERIFIED"|"$VERIFIED"/*) echo "prim_mutants.sh: OUT must not be inside verified/" >&2; exit 2 ;;
esac

DIR="$("$VERIFIED/tools/verus_pinned.sh")" || exit 2
PATH="$DIR:$PATH"
VERUS_Z3_PATH="$DIR/z3"
export PATH VERUS_Z3_PATH
mkdir -p "$REPO/build"
VERUS="$(flock "$REPO/build/.verus-target.lock" "$VERIFIED/tools/verus_target.sh" "$TARGET" "$REPO/build/verus-$TARGET")" || exit 2

# The spec crate's metadata and rlib, once per run.
SPEC_OUT="$OUT/spec-$WIDTH"
mkdir -p "$SPEC_OUT"
if ! (cd "$VERIFIED/spec" && "$VERUS" --crate-type=lib --target "$TARGET" --crate-name toit_spec \
        --export "$SPEC_OUT/toit_spec.vir" --compile -o "$SPEC_OUT/libtoit_spec.rlib" src/lib.rs --no-verify) \
      > "$OUT/spec-$WIDTH.log" 2>&1; then
  echo "prim_mutants.sh: exporting the spec failed ($OUT/spec-$WIDTH.log)" >&2
  exit 2
fi

# The scratch copy of the core: no symbolic links may lead out of it.
SCRATCH="$OUT/core"
unescape() { local s="${1//\\n/$'\n'}"; printf '%s' "${s//\\t/$'\t'}"; }

SUMMARY="$OUT/summary.txt"
: > "$SUMMARY"
failures=0
total=0
while IFS=$'\t' read -r name file module old new; do
  case "$name" in ''|'#'*) continue ;; esac
  if [ -n "$ONLY" ] && ! [[ "$name" =~ $ONLY ]]; then continue; fi
  total=$((total + 1))
  rm -rf "$SCRATCH"
  cp -a "$VERIFIED/core" "$SCRATCH"
  rm -rf "$SCRATCH/target"
  if [ -n "$(find "$SCRATCH" -type l)" ]; then
    echo "prim_mutants.sh: the core has symbolic links; not copying through them" >&2
    exit 2
  fi
  target_file="$SCRATCH/$file"
  o="$(unescape "$old")"
  n="$(unescape "$new")"
  verdict=""
  if [ ! -f "$target_file" ] || [ -z "$o" ]; then
    verdict="BROKEN (no such file or empty OLD)"
  else
    content="$(cat "$target_file"; printf x)"
    content="${content%x}"
    rest="${content//"$o"/}"
    count=$(( (${#content} - ${#rest}) / ${#o} ))
    if [ "$count" -ne 1 ]; then
      verdict="BROKEN (OLD occurs $count times)"
    else
      printf '%s' "${content/"$o"/"$n"}" > "$target_file"
    fi
  fi
  log="$OUT/$name.log"
  if [ -z "$verdict" ]; then
    (cd "$SCRATCH" && "$VERUS" --crate-type=lib --target "$TARGET" --crate-name toit_verified_core \
        --cfg toit_vcore_hosted --cfg 'feature="checked-loop"' --cfg 'feature="layout-tables"' \
        --cfg 'feature="preempt-a-lot"' --extern toit_spec="$SPEC_OUT/libtoit_spec.rlib" \
        --import toit_spec="$SPEC_OUT/toit_spec.vir" src/lib.rs --verify-module "$module") > "$log" 2>&1
    errors="$(sed -n 's/^verification results:: [0-9]* verified, \([0-9]*\) errors.*/\1/p' "$log" | tail -1)"
    if [ -z "$errors" ]; then
      verdict="BROKEN (no verification results; see $log)"
    elif [ "$errors" -gt 0 ]; then
      verdict="killed ($errors errors)"
    else
      verdict="SURVIVED"
    fi
  fi
  case "$verdict" in killed*) ;; *) failures=$((failures + 1)) ;; esac
  printf '%-40s %-14s %s\n' "$name" "$module" "$verdict" | tee -a "$SUMMARY"
done < "$LIST"
rm -rf "$SCRATCH"
echo "prim_mutants.sh: $total mutants, $failures not killed ($WIDTH-bit words)" | tee -a "$SUMMARY"
[ "$failures" -eq 0 ]
