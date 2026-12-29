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

# No model-checker row disappears without a word. mc-rows.txt has every row
# of run.sh --list (NAME/ABI and its kind: job, mutant, finding), one a line,
# sorted: git merges two branches' tables to the union of their rows. The
# check lists anew and fails on a row of the table that is not listed (a
# merge dropped it, a wrapper returned before it recorded it) and on a listed
# row that is not in the table. --list itself fails for a job that was
# selected and could not be prepared, but not if the job's wrapper prepares
# before it calls filtered_out or mc_select (ec618_heap_range,
# esp32_heap_range, ...): for those this table is the only net. A row that is
# removed on purpose is removed from the table in the same change.
#
# Usage: mc-rows-check.sh [--list FILE] [--update] [--self-test]
#   --list FILE  the listing.tsv of a run.sh --list that ended with 0
#                (default: list anew).
#   --update     writes the table from the listing; prints what changed.
#   --self-test  also checks that a lost row, a new row, another kind, and a
#                job whose preparation fails (its source text planted away)
#                are each found.
# Exit status: 0 when the table and the listing have the same rows.

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
TABLE="$ANNOTATED_DIR/mc-rows.txt"
WORK="$ACXX_WORK/mc-rows"
LISTING="" UPDATE=0 SELF_TEST=0
while [ $# -gt 0 ]; do
  case "$1" in
    --list) shift; LISTING="$1" ;;
    --update) UPDATE=1 ;;
    --self-test) SELF_TEST=1 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
mkdir -p "$WORK"
export LC_ALL=C
if [ -z "$LISTING" ]; then
  if ! ACXX_WORK="$WORK/work" "$ANNOTATED_DIR/run.sh" --list > "$WORK/list.out" 2> "$WORK/list.err"; then
    grep -h '^FAIL' "$WORK/list.out" "$WORK/list.err" | sort -u
    echo "FAIL  mc-rows: run.sh --list failed (see $WORK/list.err)"
    exit 1
  fi
  LISTING="$WORK/work/list/listing.tsv"
fi

rows() { awk -F'\t' '{ print $1, $3 }' "$1" | sort -u; }
# compare LISTING TABLE
compare() {
  local status=0 lost new
  rows "$1" > "$WORK/rows.txt"
  [ -s "$WORK/rows.txt" ] || { echo "FAIL  mc-rows: the listing $1 is empty"; return 1; }
  sed '/^#/d; /^$/d' "$2" | sort -u > "$WORK/table.txt"
  lost=$(comm -13 "$WORK/rows.txt" "$WORK/table.txt")
  new=$(comm -23 "$WORK/rows.txt" "$WORK/table.txt")
  [ -z "$lost" ] || { sed 's/^/FAIL  mc-rows: not listed any more: /' <<< "$lost"; status=1; }
  [ -z "$new" ] || { sed 's/^/FAIL  mc-rows: listed, but not in mc-rows.txt (--update): /' <<< "$new"; status=1; }
  return $status
}

if [ $UPDATE = 1 ]; then
  [ -f "$TABLE" ] && compare "$LISTING" "$TABLE"
  {
    echo "# Copyright (C) 2026 Toit contributors."
    echo "# Every row of run.sh --list, NAME/ABI and kind (mc-rows-check.sh; --update writes this file)."
    rows "$LISTING"
  } > "$WORK/new.txt"
  [ "$(wc -l < "$WORK/new.txt")" -gt 2 ] || { echo "FAIL  mc-rows: the listing is empty"; exit 1; }
  cp "$WORK/new.txt" "$TABLE"
  echo "mc-rows.txt: $(($(wc -l < "$TABLE") - 2)) rows"
  exit 0
fi
compare "$LISTING" "$TABLE" || exit 1
echo "ok    mc-rows: every one of the $(wc -l < "$WORK/rows.txt") rows is listed"
[ $SELF_TEST = 1 ] || exit 0

failures=0
# st LABEL PATTERN COMMAND...: COMMAND must fail and print PATTERN.
st() {
  local label="$1" pattern="$2" out status
  shift 2
  out=$("$@" 2>&1)
  status=$?
  if [ $status -ne 0 ] && grep -qE "^FAIL .*$pattern" <<< "$out"; then
    echo "self-test ok    mc-rows: $label"
  else
    echo "self-test FAIL  mc-rows: $label (status $status)"
    head -5 <<< "$out" | sed 's/^/    /'
    failures=$((failures + 1))
  fi
}
PLANT=timer-arm/LP64
grep -vP "^$PLANT\t" "$LISTING" > "$WORK/lost.tsv"
st "a row that is gone" "not listed any more: $PLANT job" compare "$WORK/lost.tsv" "$TABLE"
grep -v "^$PLANT " "$TABLE" > "$WORK/short.txt"
st "a row the table lacks" "not in mc-rows.txt .*: $PLANT job" compare "$LISTING" "$WORK/short.txt"
awk -F'\t' -v OFS='\t' -v p="$PLANT" '$1 == p { $3 = "finding" } { print }' "$LISTING" > "$WORK/kind.tsv"
st "a job that became a finding" "not listed any more: $PLANT job" compare "$WORK/kind.tsv" "$TABLE"
# A tree of links to the repository in which the text that the job's
# preparation extracts from src/event_sources/timer.cc (timer_arm_inputs:
# the one cast it rewrites) is gone. Its src/ and the directories in it are
# real directories (links to files only): the filter also selects mutants
# (ro-kept-timer-arm/LP64, of src/resources/timer.cc), and cpp_violation
# replaces the mutated file in its copy of src/, which must never be a link
# into this checkout's src/.
ROOT="$WORK/tree"
rm -rf "$ROOT"
mkdir -p "$ROOT/src"
for f in "$REPO_ROOT"/*; do [ "${f##*/}" = src ] || ln -s "$f" "$ROOT/"; done
cp -Rs "$REPO_ROOT/src/." "$ROOT/src/"
rm "$ROOT/src/event_sources/timer.cc"
sed '/^  Timer\* timer = r->as<Timer\*>();$/d' "$REPO_ROOT/src/event_sources/timer.cc" > "$ROOT/src/event_sources/timer.cc"
if cmp -s "$REPO_ROOT/src/event_sources/timer.cc" "$ROOT/src/event_sources/timer.cc"; then
  echo "self-test FAIL  mc-rows: the plant changes nothing in src/event_sources/timer.cc"
  failures=$((failures + 1))
fi
st "a job whose inputs cannot be prepared" "run.sh --list: selected but not listed: $PLANT\$" \
  env ACXX_WORK="$WORK/planted" "$ROOT/verified/cxx/annotated/run.sh" --list "$PLANT"
if [ $failures -ne 0 ]; then
  echo "FAIL  mc-rows: $failures self-test cases failed"
  exit 1
fi
echo "ok    mc-rows self-test"
