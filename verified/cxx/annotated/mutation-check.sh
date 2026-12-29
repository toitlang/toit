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

# The mutation coverage (README, "Mutation coverage"): every model-checker
# family has a mutant in each configuration class it runs in, every
# property group of a harness and every VeriFast rendering has one, or
# mutation-coverage.txt says why not (verified/tools/mutation_coverage.toit;
# a missing entry fails, a stale one too). The jobs, mutants and entries are
# what `run.sh --list` lists. Run by run.sh's fast tier, which adds the
# summary to its evidence.
# Every model-checker mutant also needs a recorded killed run of its current
# text (run.sh's mutant_hash: the harness with the files it includes, the
# property, the change, the options), in this checkout's ledger
# ($ACXX_WORK/logs/mutant-ledger.tsv, which run.sh appends to) or the
# committed one (mutant-ledger.tsv); the evidence lists every mutant's tier,
# last run and result. The fast tier's mutants are recorded by the run that
# checks them; the slow tier's and the slow mutant pass's must be recorded:
# run them (run.sh --slow, run.sh --slow-mutants), then --record.
#
# Usage: mutation-check.sh [--self-test] [--list-dir DIR] [--verdicts FILE]
#                          [--evidence FILE] [--report FILE]
#        mutation-check.sh --record
#   --record    copies the kills of this checkout's ledger into the committed
#               ledger (one line per mutant: its latest killed run), and stops.
#   --list-dir  a run.sh --list work directory to use instead of listing anew.
#   --verdicts  a run's verdict lines (run.sh: verdicts.txt): the ensures
#               conjuncts the killed VeriFast mutants' first errors point at.
#   --self-test also: a family's only mutant removed fails; a rendering's
#               mutants removed fail; a stale entry fails; a missing group
#               entry fails; a mutant whose options match no job fails; no
#               ledger fails; run.sh --list fails for a model-checker mutant
#               whose text does not apply once;
#               a model-checker mutant that changes nothing its job
#               compiles fails.
# Exit status: 0 when the coverage is complete (and the self-tests detect
# what they must); 1 otherwise.

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
LISTDIR=""
VERDICTS=""
EVIDENCE_OUT=""
REPORT=""
SELF_TEST=0
RECORD=0
while [ $# -gt 0 ]; do
  case "$1" in
    --self-test) SELF_TEST=1 ;;
    --record) RECORD=1 ;;
    --list-dir) shift; LISTDIR="$1" ;;
    --verdicts) shift; VERDICTS="$1" ;;
    --evidence) shift; EVIDENCE_OUT="$1" ;;
    --report) shift; REPORT="$1" ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
LEDGER="$ANNOTATED_DIR/mutant-ledger.tsv"
RUN_LEDGER="$ACXX_WORK/logs/mutant-ledger.tsv"
if [ $RECORD = 1 ]; then
  # Per mutant its latest killed run, of both ledgers.
  { [ -f "$LEDGER" ] && grep -v '^#' "$LEDGER"; [ -f "$RUN_LEDGER" ] && cat "$RUN_LEDGER"; } |
    awk -F'\t' '$5 == "killed" && (!($1 in best) || $4 > date[$1]) { best[$1] = $0; date[$1] = $4 }
                END { for (n in best) print best[n] }' | LC_ALL=C sort > "$LEDGER.new"
  {
    echo "# Copyright (C) 2026 Toit contributors."
    echo "#"
    echo "# The latest killed run of each model-checker mutant (mutation-check.sh"
    echo "# --record; run.sh mutant_record): NAME/ABI, tier, hash of its text"
    echo "# (run.sh mutant_hash), date, result. mutation-check.sh requires a killed"
    echo "# run of every mutant's current text, here or in the checkout's ledger."
    cat "$LEDGER.new"
  } > "$LEDGER.tmp" && mv "$LEDGER.tmp" "$LEDGER"
  rm -f "$LEDGER.new"
  echo "recorded: $(grep -vc '^#' "$LEDGER") mutants with a killed run in $LEDGER"
  exit 0
fi
WORK="$ACXX_WORK/mutation-check"
rm -rf "$WORK"
mkdir -p "$WORK"
COVERAGE="$ANNOTATED_DIR/mutation-coverage.txt"
TOOL="$REPO_ROOT/verified/tools/mutation_coverage.toit"
[ -n "$REPORT" ] || REPORT="$WORK/report.tsv"
[ -n "$EVIDENCE_OUT" ] || EVIDENCE_OUT="$WORK/evidence.txt"

if [ -z "$LISTDIR" ]; then
  # run.sh --list writes its listing and the side files to $ACXX_WORK/list.
  if ! "$ANNOTATED_DIR/run.sh" --list > "$WORK/listing.out" 2> "$WORK/list.log"; then
    echo "FAIL  mutation-coverage: run.sh --list failed (see $WORK/list.log)"
    exit 1
  fi
  LISTDIR="$ACXX_WORK/list"
fi

# coverage_tool COVERAGE LISTDIR REPORT EVIDENCE [OPTIONS...]
coverage_tool() {
  local coverage="$1" listdir="$2" report="$3" evidence="$4"
  shift 4
  local verdicts=() ledgers=()
  [ -n "$VERDICTS" ] && [ -f "$VERDICTS" ] && verdicts=(--verdicts "$VERDICTS")
  for l in ${LEDGERS-"$LEDGER" "$RUN_LEDGER"}; do ledgers+=(--ledger "$l"); done
  acxx_toit run "$TOOL" -- --list-dir "$listdir" --harness "$ANNOTATED_DIR/../harness" \
    --annotated "$ANNOTATED_DIR" --coverage "$coverage" --report "$report" \
    --evidence "$evidence" "${verdicts[@]}" "${ledgers[@]}" "$@"
}

coverage_tool "$COVERAGE" "$LISTDIR" "$REPORT" "$EVIDENCE_OUT" > "$WORK/check.log" 2>&1
status=$?
cat "$WORK/check.log"
[ $status -eq 0 ] || status=1
[ $SELF_TEST = 1 ] || exit $status

# The self-tests: each changes one input and requires the problem it must
# cause.
self_failures=0
self_test() {
  local name="$1" expect="$2"
  shift 2
  local out="$WORK/self-$name"
  coverage_tool "$1" "$2" "$out.report" "$out.evidence" "${@:3}" > "$out.log" 2>&1
  local s=$?
  if [ $s -ne 0 ] && grep -qE "$expect" "$out.log"; then
    echo "self-test ok    mutation-coverage: $name"
  else
    echo "self-test FAIL  mutation-coverage: $name (expected a failure matching: $expect; see $out.log)"
    self_failures=$((self_failures + 1))
  fi
}
# A family with mutants of one name only, in every configuration it has.
one=$(awk -F'\t' '$1 == "family" && $5 != "" && $5 !~ /,/ { print $2 "\t" $5; exit }' "$REPORT")
if [ -n "$one" ]; then
  self_test drop-family-mutant "family ${one%%$'\t'*} has no mutant" "$COVERAGE" "$LISTDIR" --drop-mutant "${one#*$'\t'}"
else
  echo "self-test FAIL  mutation-coverage: drop-family-mutant (no family with a single mutant)"
  self_failures=$((self_failures + 1))
fi
# A rendering's proof mutants all removed.
rendering=$(awk -F'\t' '$1 == "rendering" && $3 != "mutants=0" { print; exit }' "$REPORT")
if [ -n "$rendering" ]; then
  file=$(echo "$rendering" | cut -f2)
  drops=()
  for m in $(echo "$rendering" | tr '\t' '\n' | sed -n 's/^mutant_names=//p' | tr ',' ' '); do drops+=(--drop-vf-mutant "$m"); done
  self_test drop-rendering-mutants "rendering $file has no proof mutant" "$COVERAGE" "$LISTDIR" "${drops[@]}"
fi
# A stale entry: a family that has mutants listed as one without.
guarded=$(awk -F'\t' '$1 == "family" && $5 != "" { print $2; exit }' "$REPORT")
cp "$COVERAGE" "$WORK/stale.txt"
echo "family $guarded self-test entry" >> "$WORK/stale.txt"
self_test stale-entry "family $guarded has mutants now" "$WORK/stale.txt" "$LISTDIR"
# An entry that names nothing.
cp "$COVERAGE" "$WORK/nothing.txt"
echo "family no-such-family self-test entry" >> "$WORK/nothing.txt"
self_test entry-names-nothing "no-such-family.* is no gap" "$WORK/nothing.txt" "$LISTDIR"
# A listed group without its entry.
group_line=$(grep -m1 -n '^group ' "$COVERAGE" | cut -d: -f1)
if [ -n "$group_line" ]; then
  sed "${group_line}d" "$COVERAGE" > "$WORK/missing-group.txt"
  self_test missing-group-entry "property group .* has no mutant" "$WORK/missing-group.txt" "$LISTDIR"
fi
# A mutant that matches no job (its harness renamed).
mkdir -p "$WORK/listdir"
cp "$LISTDIR"/*.tsv "$WORK/listdir/"
victim=$(awk -F'\t' '$3 == "mutant" && $1 ~ /\/LP64$/ { print $1; exit }' "$LISTDIR/listing.tsv")
awk -F'\t' -v OFS='\t' -v v="$victim" '$1 == v { sub(/\.\.\/harness\/[a-z_0-9]+/, "&_self_test", $4) } { print }' \
  "$LISTDIR/listing.tsv" > "$WORK/listdir/listing.tsv"
self_test unattributed-mutant "mutant $victim matches no model-checker job" "$COVERAGE" "$WORK/listdir"
# No ledger: no mutant has a recorded killed run.
: > "$WORK/empty-ledger.tsv"
LEDGERS="$WORK/empty-ledger.tsv" self_test no-ledger "has no recorded killed run of its current text" "$COVERAGE" "$LISTDIR"
# A mutant whose text does not apply once must fail the listing by name (it
# was dropped with exit status 0 once: two mutants of the collector glue whose
# text had come to occur twice). Planted in a tree of links; one whose text
# occurs once is listed. Its src/ is a real directory: cpp_violation removes
# a file in its copy, which must never be a link to this checkout's src/.
planted="$WORK/list-tree"
mkdir -p "$planted/src" "$planted/verified/cxx"
for e in "$REPO_ROOT"/* "$REPO_ROOT"/verified/* "$REPO_ROOT"/verified/cxx/*; do
  r="${e#"$REPO_ROOT"/}"
  case "$r" in src|build|verified|verified/cxx|verified/cxx/annotated) ;; *) ln -s "$e" "$planted/$r" ;; esac
done
cp -Rs "$REPO_ROOT/src/." "$planted/src/"
cp -R "$ANNOTATED_DIR" "$planted/verified/cxx/annotated"
list_self_test() {  # NAME FROM EXPECTED-STATUS EXPECTED-TEXT
  local name="$1" s
  printf 'spawn cpp_violation list-self-test LP64 64 fresh_stack program.h "planted" %q "" --unwind 1\n' "$2" \
    > "$planted/verified/cxx/annotated/mc-mutants/zz-list-self-test.sh"
  ACXX_WORK="$WORK/list-$name" "$planted/verified/cxx/annotated/run.sh" --list list-self-test > "$WORK/self-$name.log" 2>&1
  s=$?
  if [ $s -eq "$3" ] && grep -qE "$4" "$WORK/self-$name.log"; then
    echo "self-test ok    mutation-coverage: $name"
  else
    echo "self-test FAIL  mutation-coverage: $name (exit status $s, expected $3 and: $4; see $WORK/self-$name.log)"
    self_failures=$((self_failures + 1))
  fi
}
list_self_test list-applies '#include "entry_points.h"' 0 "^list-self-test/LP64"$'\t'"fast"$'\t'"mutant"
list_self_test list-dropped '#include "' 1 "^FAIL  run.sh --list: selected but not listed: list-self-test/LP64$"
rm -rf "$planted"
# A mutant that changes nothing that its job compiles (a comment's text) must
# fail before the checker runs (run.sh's mutant_changes; RUN_PLANTED_MUTANT
# plants it, RUN_MUTANT_INPUTS=1 makes the listing compare and record the
# answer). It is then not listed: the listing drops what a job prints, the
# refusal's FAIL line too (a run prints it). A real mutant of the same job
# changes its input and is listed.
noop_self_test() {  # NAME FILTER EXPECTED-ANSWER LISTED(0|1)
  ACXX_WORK="$WORK/noop-$1" RUN_PLANTED_MUTANT=1 RUN_MUTANT_INPUTS=1 "$ANNOTATED_DIR/run.sh" --list "$2" > "$WORK/self-$1.log" 2>&1
  local listed=0
  grep -qP "^\Q$2\E\t" "$WORK/self-$1.log" && listed=1
  if grep -qxF "$2"$'\t'"$3" "$WORK/noop-$1/list/mutant-inputs.tsv" && [ $listed = "$4" ]; then
    echo "self-test ok    mutation-coverage: $1"
  else
    echo "self-test FAIL  mutation-coverage: $1 (expected $2 $3, listed: $4; see $WORK/self-$1.log)"
    self_failures=$((self_failures + 1))
  fi
}
noop_self_test noop-refused planted-mutant-changes-nothing/LP64 unchanged 0
noop_self_test noop-compared fresh-stack-old-tag/LP64 changed 1
# The same for a device mutant (mc-mutants/device.sh: a family function on a
# mutated tree of the repository).
noop_self_test noop-device-refused planted-device-mutant-changes-nothing/ILP32 unchanged 0
noop_self_test noop-device-compared gc-pages-esp32-no-reserve/ILP32 changed 1
[ $self_failures -eq 0 ] || status=1
exit $status
