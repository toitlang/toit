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

# The primitives that the system process runs for others mark a failed
# allocation as recoverable before they allocate anything (docs/sandbox-policy.md,
# the table of requests): the mark
# (ObjectHeap::set_allocation_failure_recoverable, or a file's
# RECOVERABLE_ALLOCATION_FAILURE) is the first statement of each primitive
# listed in recoverable-marks.txt (after PRIVILEGED; ARGS may copy a
# C string with malloc), and no other statement of src/ sets it. The counting
# rule is the one of the model-checker harness gc-pages-esp32-grant
# (MARKS_MISSING, MARKS_UNLISTED; reserve_grant_counts of
# verified/cxx/annotated/run.sh on branch mc/ml-shared-tables), which is not
# on this line. Comments don't count.
#
# Usage: recoverable_marks_check.sh [ROOT]
#        recoverable_marks_check.sh --self-test
# Exit 0 when every listed primitive marks first and no other mark exists,
# 1 with the missing and unlisted marks named.

set -u
export LC_ALL=C
TOOLS="$(cd "$(dirname "$0")" && pwd)"
LIST="$TOOLS/recoverable-marks.txt"

# check SRC LIST: the counts over the .cc, .h and .inc files under SRC.
check() {
  local src=$1 list=$2 marked
  marked=$(grep -v '^#' "$list" | grep -v '^ *$')
  (
    cd "$src" || exit 2
    find -L . \( -name '*.cc' -o -name '*.h' -o -name '*.inc' \) -print0 | sort -z |
      xargs -0 awk -v marked="$marked" '
        BEGIN { listed = split(marked, names, /[ \n]+/); for (i in names) wanted["./" names[i]] = 1 }
        FNR == 1 { primitive = "" }
        { line = $0; sub(/\/\/.*/, "", line); mark = 0 }
        /^PRIMITIVE\([a-z_0-9]+\) *\{/ { primitive = $0; sub(/^PRIMITIVE\(/, "", primitive); sub(/\).*/, "", primitive); first = 1; next }
        line ~ /^#define RECOVERABLE_ALLOCATION_FAILURE process->object_heap\(\)->set_allocation_failure_recoverable\(\)$/ { next }
        line ~ /RECOVERABLE_ALLOCATION_FAILURE/ { mark = 1 }
        line ~ /set_allocation_failure_recoverable\(/ && line !~ /^  void set_allocation_failure_recoverable\(\) \{/ { mark = 1 }
        mark {
          key = FILENAME ":" primitive
          if (first && (key in wanted)) { delete wanted[key]; found++ }
          else { unlisted++; printf "FAIL  recoverable marks: %s:%d: a mark that is not the first statement of a listed primitive\n", substr(FILENAME, 3), FNR }
        }
        line !~ /^ *$/ && line !~ /^  PRIVILEGED;$/ { first = 0 }
        END {
          for (k in wanted) printf "FAIL  recoverable marks: %s: listed, but its first statement is not the mark\n", substr(k, 3)
          missing = listed - found
          if (missing == 0 && unlisted == 0) {
            printf "ok    recoverable marks: the %d listed primitives mark a failed allocation as recoverable first; no other mark\n", listed
            exit 0
          }
          exit 1
        }' || exit 1
  )
}

self_test() {
  local d failures=0
  d=$(mktemp -d)
  mkdir -p "$d/src/resources"
  printf 'a.cc:one\nresources/b.cc:two\n' > "$d/list"
  # expect NAME STATUS: run the check on $d/src and compare its exit status.
  expect() {
    local name=$1 want=$2 out status
    out=$(check "$d/src" "$d/list" 2>&1); status=$?
    if [ "$status" = "$want" ]; then echo "ok    self-test $name"
    else echo "FAIL  self-test $name: exit $status, expected $want"; echo "$out"; failures=$((failures + 1)); fi
  }
  good_a='PRIMITIVE(one) {
  PRIVILEGED;
  RECOVERABLE_ALLOCATION_FAILURE;
  ARGS(cstring, name);
  return process->null_object();
}'
  good_b='#define RECOVERABLE_ALLOCATION_FAILURE process->object_heap()->set_allocation_failure_recoverable()
PRIMITIVE(two) {
  process->object_heap()->set_allocation_failure_recoverable();  // the mark
  ARGS(cstring, name);
  return process->null_object();
}'
  printf '%s\n' "$good_a" > "$d/src/a.cc"; printf '%s\n' "$good_b" > "$d/src/resources/b.cc"
  expect clean 0
  # The mark after ARGS (a copy of a C string may fail unmarked).
  printf '%s\n' "$good_a" | awk 'NR == 3 { held = $0; next } { print } NR == 4 { print held }' > "$d/src/a.cc"
  expect late 1
  # No mark at all.
  printf '%s\n' "$good_a" | grep -v RECOVERABLE > "$d/src/a.cc"
  expect missing 1
  # A commented-out mark does not count.
  printf '%s\n' "$good_a" | sed 's|^  RECOVERABLE|  // RECOVERABLE|' > "$d/src/a.cc"
  expect commented 1
  printf '%s\n' "$good_a" > "$d/src/a.cc"
  # A mark in a primitive that is not listed.
  printf 'PRIMITIVE(three) {\n  RECOVERABLE_ALLOCATION_FAILURE;\n}\n' > "$d/src/c.cc"
  expect unlisted 1
  rm -f "$d/src/c.cc"
  expect clean-again 0
  rm -rf "$d"
  [ $failures = 0 ] && echo "recoverable_marks_check self-test: all passed"
  return $failures
}

case "${1:-}" in
  --self-test) self_test; exit $? ;;
  *) ROOT=${1:-"$(cd "$TOOLS/../.." && pwd)"}; check "$ROOT/src" "$LIST"; exit $? ;;
esac
