#!/usr/bin/env bash
# Copyright (C) 2026 Toit contributors.
#
# The self-test of run.sh's job spawner (spawner.sh; README, "The job
# spawner"): planted jobs through spawn and spawn_collect as run.sh calls
# them, no model checker. Each job selects its checks (job_expect, as
# mc_select and entry_run do) and prints verdict lines, or does not:
#   normal          one check, its ok line;
#   reaped          the same, but the test reaps the job with `wait` before
#                   spawn_collect does (bash 5.3 keeps the status for a
#                   second `wait`: only a recycled PID, case recycled below,
#                   or a PID that is not a child makes it fail);
#   not-a-child     the job's PID replaced by PID 1 (not a child): `wait`
#                   fails with 127 ("not a child of this shell"), the job
#                   counts by its record;
#   silent          prints nothing and selects nothing (a job of the other
#                   tier, or filtered out), reaped too: nothing to report;
#   parts           one check with two NAME:PART lines (array_allocation);
#   killed          selects a check and is killed (SIGKILL) before its
#                   verdict: no record, a FAIL line naming the check;
#   killed-plain    killed without selecting a check: a FAIL line naming
#                   its function;
#   no-line         selects a check, exits 0 without its line: FAIL;
#   early-exit      selects a check, exits 2 before its verdict: FAIL with
#                   the check's name, 2 failures (its exit status);
#   fail            its FAIL verdict line and exit status 1: no extra line;
#   twice           two jobs print the same check's line: FAIL.
# Scenario good (normal, reaped, not-a-child, silent, parts) must end with
# 0 failures and "4 jobs expected, 4 verdicts; 5 jobs spawned, 5 records";
# scenario bad (all of them) with the failures and lines above. Then,
# where an unprivileged PID namespace with its own pid_max is available
# (Linux 6.14 and later), the case of the weekly run of 2026-12-15:
#   recycled        the job's PID is given to a new child of the spawner's
#                   shell after the job ended (bash then forgets the job's
#                   status): `wait` fails with 127, the record counts.
# Exit status 0 when every case has its result, 1 otherwise.
set -uo pipefail
ANNOTATED_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/spawner-self-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
source "$ANNOTATED_DIR/spawner.sh"
MAXJOBS=4
errors=0

# The planted jobs.
job_normal() { job_expect "$1"; printf 'ok    %-40s planted\n' "$1"; }
job_silent() { :; }
job_parts() { job_expect "$1"; printf 'ok    %-40s\n' "$1:proof" "$1:mutant"; }
job_killed() { job_expect "$1"; echo "preparing $1"; kill -KILL "$BASHPID"; }
job_killed_plain() { kill -KILL "$BASHPID"; }
job_no_line() { job_expect "$1"; echo "nothing to say"; }
job_early_exit() { job_expect "$1"; echo "the harness is missing"; return 2; }
job_fail() { job_expect "$1"; printf 'FAIL  %-40s property violated\n' "$1"; return 1; }

# fresh: a new job directory and spawner state.
fresh() {
  JOBS="$WORK/$1"
  mkdir -p "$JOBS/waiting"
  njobs=0 pids=() failures=0 SPAWN_SUMMARY=""
}
# settled I: waits (at most 10 s) until job I has written its record or
# its process is gone.
settled() {
  local n=0
  while [ ! -f "$JOBS/$1.record" ] && [ -e "/proc/${pids[$1]}" ] && [ $n -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
}
# expect CASE CONDITION-DESCRIPTION COMMAND...: one check of the output.
expect() {
  local case="$1" what="$2"
  shift 2
  if "$@"; then
    echo "self-test ok    $case: $what"
  else
    echo "self-test FAIL  $case: $what"
    errors=$((errors + 1))
  fi
}
has_line() { grep -qE "$1" "$OUT"; }
no_line() { ! grep -qE "$1" "$OUT"; }

# The jobs of the good scenario: their PIDs gone from the shell's table
# (reaped, not a child) and silent jobs, as in the weekly run.
good_jobs() {
  spawn job_normal normal/LP64
  spawn job_normal reaped/LP64
  reaped=$((njobs - 1))
  spawn job_normal not-a-child/LP64
  local stranger=$((njobs - 1))
  spawn job_silent
  local silent=$((njobs - 1))
  spawn job_parts parts/LP64
  settled "$reaped"
  wait "${pids[$reaped]}"
  settled "$stranger"
  pids[$stranger]=1
  settled "$silent"
  wait "${pids[$silent]}"
}

fresh good
good_jobs
OUT="$WORK/good.out"
spawn_collect > "$OUT" 2> "$WORK/good.err"
expect good "no failure (failures=$failures)" test "$failures" -eq 0
expect good "closing line: 4 jobs expected, 4 verdicts; 5 jobs spawned, 5 records" \
  has_line '^jobs: 4 jobs expected, 4 verdicts; 5 jobs spawned, 5 records$'
expect good "no FAIL line" no_line '^FAIL'
expect good "every verdict line printed once" \
  test "$(grep -cE '^ok ' "$OUT")" -eq 5
expect reaped "its verdict line" has_line '^ok    reaped/LP64 '
wait 1 2> /dev/null
expect not-a-child "wait fails with 127 (status $?)" test $? -eq 127
expect good "evidence: jobs_without_verdict=0, jobs_without_record=0, jobs_duplicate_verdicts=0" \
  bash -c 'grep -qx jobs_without_verdict=0 <<< "$1" && grep -qx jobs_without_record=0 <<< "$1" && grep -qx jobs_duplicate_verdicts=0 <<< "$1"' _ "$SPAWN_SUMMARY"

fresh bad
OUT="$WORK/bad.out"
# (bash's "Killed" notices of the two killed jobs go to bad.err.)
{
  good_jobs
  spawn job_killed killed/ILP32
  spawn job_killed_plain esp32
  spawn job_no_line no-line/LP64
  spawn job_early_exit early-exit/LP64
  spawn job_fail fail/LP64
  spawn job_normal twice/LP64
  spawn job_normal twice/LP64
  spawn_collect > "$OUT"
} 2> "$WORK/bad.err"
# killed 1, killed-plain 1, no-line 1, early-exit 2, fail 1, twice 1.
expect bad "failures=7 (got $failures)" test "$failures" -eq 7
expect killed "FAIL line naming the check, no record" \
  has_line '^FAIL  killed/ILP32 +no verdict: its job ended without a record'
expect killed-plain "FAIL line naming its function" \
  has_line '^FAIL  job_killed_plain:esp32 +ended without a record'
expect no-line "FAIL line naming the check" \
  has_line '^FAIL  no-line/LP64 +no verdict line, its job exited with 0'
expect early-exit "FAIL line naming the check with its exit status" \
  has_line '^FAIL  early-exit/LP64 +exited with 2 before a verdict'
expect fail "its own FAIL line only" \
  test "$(grep -c 'fail/LP64' "$OUT")" -eq 1
expect twice "FAIL line for two verdict lines" \
  has_line '^FAIL  twice/LP64 +2 verdict lines'
expect bad "no line says \"job N\"" no_line '^FAIL  job [0-9]'
expect bad "closing line: 9 jobs expected, 6 verdicts; 12 jobs spawned, 10 records (FAILED: 3, 1, 2)" \
  has_line '^jobs: 9 jobs expected, 6 verdicts; 12 jobs spawned, 10 records \(FAILED: 3 checks without a verdict line, 1 with more than one, 2 jobs without a record\)$'

# The weekly run's case, with a real recycled PID: in a new PID namespace
# whose pid_max is 1000, the shell forks command substitutions (as spawn's
# throttle does) until one gets the ended job's PID.
cat > "$WORK/recycled.sh" << 'EOF'
source "$1"
JOBS="$2" MAXJOBS=4 njobs=0 pids=() failures=0
mkdir -p "$JOBS/waiting"
echo 1000 2> /dev/null > /proc/sys/kernel/pid_max || { echo "SKIP no pid_max of its own"; exit 0; }
job_normal() { job_expect "$1"; printf 'ok    %-40s planted\n' "$1"; }
# PIDs below 300 are not reused: start above.
while :; do q=$(echo $BASHPID); [ "$q" -gt 320 ] && break; done
spawn job_normal recycled/LP64
pid=${pids[0]}
while [ ! -f "$JOBS/0.record" ]; do sleep 0.1; done
sleep 0.2
n=0
while q=$(echo $BASHPID) && [ "$q" != "$pid" ] && [ $n -lt 5000 ]; do n=$((n + 1)); done
[ "$q" = "$pid" ] || { echo "SKIP the PID was not reused"; exit 0; }
spawn_collect > "$JOBS/out" 2> "$JOBS/err"
grep -q "pid $pid is not a child of this shell" <(wait "$pid" 2>&1) && echo "WAIT-127"
echo "failures=$failures"
cat "$JOBS/out"
EOF
if unshare -Urpf --mount-proc true 2> /dev/null; then
  r=$(unshare -Urpf --mount-proc bash "$WORK/recycled.sh" "$ANNOTATED_DIR/spawner.sh" "$WORK/recycled" 2>&1)
  if grep -q '^SKIP' <<< "$r"; then
    echo "self-test skip  recycled: $(grep '^SKIP' <<< "$r" | cut -c6-)"
  else
    expect recycled "wait fails with 127 on the recycled PID" grep -q '^WAIT-127$' <<< "$r"
    expect recycled "counted by its record (failures=0)" grep -q '^failures=0$' <<< "$r"
    expect recycled "its verdict line and 1 jobs expected, 1 verdicts" \
      bash -c 'grep -q "^ok    recycled/LP64" <<< "$1" && grep -q "^jobs: 1 jobs expected, 1 verdicts; 1 jobs spawned, 1 records$" <<< "$1"' _ "$r"
  fi
else
  echo "self-test skip  recycled: no unprivileged PID namespace"
fi

if [ $errors -ne 0 ]; then
  echo "spawner self-test: $errors check(s) failed (outputs: $WORK kept)"
  trap - EXIT
  exit 1
fi
echo "spawner self-test: every case has its result"
