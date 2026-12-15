#!/usr/bin/env bash
# Copyright (C) 2026 Toit contributors.
#
# The self-test of how a model-checker mutant's verdict is decided
# (mc-verdict.sh, mc-recheck.sh; README, "Mutation coverage"): ESBMC on a
# planted harness with two properties (tests/mc_verdict_selftest.c) under
# five "mutations" (-D), each through mc_expected_violation as run.sh calls
# it, with a stand-in for run.sh's mc_run (no memory queue, a CPU cap of
# 120 s). Each must give its verdict:
#   expected-first   both properties fail, the expected one first: killed,
#                    no recheck;
#   other-first      both fail, the other one first: killed by the recheck;
#   only-other       only the other one fails: not killed (the recheck
#                    shows the expected property holds);
#   check-first      one of ESBMC's own checks (an overflow) fails before
#                    the expected property: not killed; its recheck is
#                    refused (mc-recheck.sh lists the claims and drops no
#                    check of ESBMC's), no solver run;
#   check-between    the other property fails first, then the recheck shows
#                    the overflow before the expected property: not killed
#                    (a recheck keeps ESBMC's checks; the second is refused).
#   two-others       two other properties fail first: killed by the second
#                    recheck (the dropped assertions accumulate);
#   model-first      an assertion outside the harness (a model's header)
#                    fails first: not killed, no recheck;
#   source-first     the same header as a mutated source (ACXX_WORK/
#                    mutant-src/): not killed, no recheck.
# Exit status 0 when every case has its verdict, 1 otherwise, 3 when ESBMC
# is not installed (verified/cxx/install-tools.sh esbmc).
set -uo pipefail
ANNOTATED_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ANNOTATED_DIR" || exit 1
source ../env.sh
if [ ! -x "$ESBMC" ]; then
  echo "SKIP: ESBMC is not installed ($ESBMC)"
  exit 3
fi
WORK=$(mktemp -d "${TMPDIR:-/tmp}/mc-verdict-self-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
# The planted harness lives in the work directory, as the inputs run.sh
# prepares do (mc-recheck.sh drops only harness assertions: ../harness/ or
# under ACXX_WORK).
ACXX_WORK="$WORK"
cp tests/mc_verdict_selftest.c "$WORK/"
source ./mc-verdict.sh
unset RUN_RECHECKS

# The stand-in for run.sh's mc_run NAME LOG COMMAND...: MC_VERDICT pass (exit
# 0), fail with MC_REASON "property violated" (ESBMC's VERIFICATION
# FAILED), else fail with "error"; every run's NAME goes to $WORK/runs.
mc_run() {
  local name="$1" log="$2" status
  shift 2
  ( ulimit -S -t 120; exec "$@" ) > "$log" 2>&1
  status=$?
  echo "$name" >> "$WORK/runs"
  MC_USAGE="self-test"
  if [ $status -eq 0 ]; then
    MC_VERDICT=pass MC_REASON=""
  elif grep -q 'VERIFICATION FAILED' "$log"; then
    MC_VERDICT=fail MC_REASON="property violated"
  else
    MC_VERDICT=fail MC_REASON="error (exit $status)"
  fi
}

EXPECTED="selftest: the expected property"
failures=0
# check CASE KILLED(yes|no) RECHECKS DEFINES...
check() {
  local case="$1" want="$2" rechecks="$3" killed=no runs
  shift 3
  local log="$WORK/$case.log"
  : > "$WORK/runs"
  local command=("$ESBMC" "$WORK/mc_verdict_selftest.c" --overflow-check "$@")
  mc_run "selftest-$case" "$log" "${command[@]}"
  if [ "$MC_VERDICT" = fail ] && [ "$MC_REASON" = "property violated" ] &&
      mc_expected_violation "selftest-$case" "$log" "$EXPECTED" "${command[@]}"; then
    killed=yes
  fi
  runs=$(($(wc -l < "$WORK/runs") - 1))
  if [ "$killed" = "$want" ] && [ "$runs" = "$rechecks" ]; then
    echo "self-test ok    $case: killed=$killed, rechecks=$runs${MC_RECHECK_NOTE:-}"
  else
    echo "self-test FAIL  $case: killed=$killed (expected $want), rechecks=$runs (expected $rechecks): ${MC_REASON:-} (first: $(mc_violation_line "$log" 2))"
    failures=$((failures + 1))
  fi
}
check expected-first yes 0 -DVIOLATE_OTHER -DVIOLATE_EXPECTED -DEXPECTED_FIRST
check other-first yes 1 -DVIOLATE_OTHER -DVIOLATE_EXPECTED
check only-other no 1 -DVIOLATE_OTHER
check check-first no 1 -DVIOLATE_EXPECTED -DOVERFLOW_FIRST
check check-between no 2 -DVIOLATE_OTHER -DVIOLATE_EXPECTED -DOVERFLOW_BETWEEN
check two-others yes 2 -DVIOLATE_OTHER -DSECOND_OTHER -DVIOLATE_EXPECTED
check model-first no 0 -DVIOLATE_EXPECTED -DOTHER_IN_MODEL "-I$ANNOTATED_DIR/tests"
mkdir -p "$WORK/mutant-src/src"
cp tests/mc_verdict_selftest_model.h "$WORK/mutant-src/src/"
check source-first no 0 -DVIOLATE_EXPECTED -DOTHER_IN_MODEL "-I$WORK/mutant-src/src"
if [ $failures -ne 0 ]; then
  echo "mc-verdict self-test: $failures case(s) with the wrong verdict"
  exit 1
fi
echo "mc-verdict self-test: all 8 cases have their verdict"
