#!/usr/bin/env bash
# Copyright (C) 2026 Toit contributors.
#
# The self-test of run.sh's machine-wide model-checker memory pool
# (mem-pool.sh; README, "The job spawner"): planted jobs (bash subshells
# that call mem_acquire, hold their memory until the test lets them go,
# and call mem_release) in a pool of their own (a temporary MC_MEMFILE),
# with the default budget of 40 GB, slow budget 24 GB and slow floor
# 12 GB. Cases:
#   floor          a slow job of 8 GB starts while a fast job waits (the
#                  rule before 2026-12-20 held it back); a second one, that
#                  would bring the slow jobs above the floor, waits for the
#                  fast queue, and says so; it reserves nothing, so the
#                  fast job starts when there is room, then it;
#   reserve        while a slow job within the floor waits for room, a fast
#                  job that would fit the budget but not the budget less
#                  the slow job's need waits, and says so;
#   large          a slow job above the floor (20 GB) starts alone while a
#                  fast job waits; one above the slow budget (26 GB) waits
#                  for the fast queue; a fast job starts when nothing holds
#                  memory: every job ends (no deadlock);
#   long-name      a job shell that is a script run through its shebang,
#                  its name longer than /proc/PID/comm's 15 characters,
#                  counts as live and its memory against the budget (until
#                  2026-12-20 a test by comm read it as dead);
#   stale          lines of a process that is no shell (a `sleep`, as a PID
#                  of the last boot that a new process got) and of a dead
#                  PID neither hold memory nor block a queue, and are
#                  dropped;
#   budget         the reservations never exceed the budget (sampled).
# Exit status 0 when every case has its result, 1 otherwise.
set -uo pipefail
ANNOTATED_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/pool-self-test.XXXXXX")
cleanup() {
  [ -n "${monitor:-}" ] && kill "$monitor" 2> /dev/null
  [ -n "${stranger:-}" ] && kill "$stranger" 2> /dev/null
  touch "$WORK"/go-all 2> /dev/null
  wait 2> /dev/null
  [ -n "${KEEP:-}" ] && cp "$WORK/messages" "$KEEP"; rm -rf "$WORK"
}
trap cleanup EXIT
gb_to_mb() { awk -v g="$1" -v s="${2:-1}" 'BEGIN {printf "%d", g * s * 1024}'; }
unset RUN_MEM_BUDGET RUN_SLOW_BUDGET RUN_SLOW_FLOOR
MC_BUDGET_MB=$(gb_to_mb 40)
MC_MEMFILE="$WORK/pool"
MC_POOL_POLL=0.1
JOBS="$WORK/jobs"
mkdir -p "$JOBS/waiting"
TIER=fast
exec 7> "$WORK/messages"
source "$ANNOTATED_DIR/mem-pool.sh"
EV="$WORK/events"
: > "$EV"
errors=0
G=1024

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
# job TIER NAME GB: a planted job in the background; it holds its memory
# until go-NAME (or go-all) exists.
job() {
  (
    TIER="$1"
    mem_acquire $(($3 * G)) "$2"
    echo "acquired $2" >> "$EV"
    until [ -e "$WORK/go-$2" ] || [ -e "$WORK/go-all" ]; do sleep 0.05; done
    mem_release
    echo "released $2" >> "$EV"
  ) &
}
go() { touch "$WORK/go-$1"; }
has() { grep -qx "$1" "$EV"; }
# within S EVENT: EVENT happens within S seconds.
within() {
  local n=0
  until has "$2"; do
    [ $n -ge $(($1 * 10)) ] && return 1
    sleep 0.1
    n=$((n + 1))
  done
}
# not_within S EVENT: EVENT does not happen for S seconds.
not_within() { ! within "$@"; }
said() { grep -q -- "$1" "$WORK/messages"; }

# The budget monitor: the most memory the pool file ever lists.
(
  max=0
  while :; do
    sum=$(awk '{s += $2} END {print s + 0}' "$MC_MEMFILE" 2> /dev/null)
    if [ "${sum:-0}" -gt "$max" ]; then max=$sum; echo "$max" > "$WORK/max"; fi
    sleep 0.02
  done
) &
monitor=$!

# floor
job fast f1 24
within 5 "acquired f1"
job fast f2 20
sleep 0.5
job slow s1 8
expect floor "a slow job within the floor starts while a fast job waits" within 5 "acquired s1"
expect floor "the fast job still waits" not_within 0 "acquired f2"
job slow s2 6
expect floor "a slow job above the floor waits for the waiting fast job" not_within 3 "acquired s2"
expect floor "it says so" said "s2 .*held back by the waiting fast jobs"
go f1
expect floor "the fast job starts when there is room (the waiting slow job, beyond the floor, reserves nothing: no circular wait)" within 5 "acquired f2"
expect floor "then the slow job above the floor" within 5 "acquired s2"
go f2; go s1; go s2
within 5 "released s2"; within 5 "released s1"; within 5 "released f2"

# reserve
job fast f3 36
within 5 "acquired f3"
job slow s3 10
sleep 0.5
job fast f4 2
expect reserve "a fast job that fits the budget waits for the floor's reserve" not_within 3 "acquired f4"
expect reserve "it says so" said "f4 .*held back by the slow floor's reserve: 10240 MB"
expect reserve "the slow job waits for the budget" not_within 0 "acquired s3"
go f3
expect reserve "both start when the room is free" within 5 "acquired s3"
within 5 "acquired f4"
expect reserve "the fast job too" has "acquired f4"
go s3; go f4
within 5 "released s3"; within 5 "released f4"

# large
job fast f5 10
within 5 "acquired f5"
job fast f6 32
sleep 0.5
job slow s4 20
expect large "a slow job above the floor, alone, starts while a fast job waits" within 5 "acquired s4"
job slow s5 26
expect large "a slow job above the slow budget waits for the fast queue" not_within 3 "acquired s5"
go f5; go s4
expect large "the fast job starts" within 5 "acquired f6"
expect large "the large slow job still waits for it" not_within 1 "acquired s5"
go f6
expect large "the large slow job starts when the fast job ends" within 5 "acquired s5"
go s5
expect large "every job ended (no deadlock)" within 5 "released s5"

# long-name
# A job shell that is a script run through its shebang, its name longer than
# the 15 characters of /proc/PID/comm. (Its shebang names this shell's
# binary itself: through `env` the comm would be `bash`.)
LONG="$WORK/planted-job-with-a-long-name.sh"
{
  echo "#!$(readlink -f "/proc/$$/exe")"
  cat <<'SCRIPT'
# A planted job (pool-self-test.sh): mem_acquire MB NAME, then hold until
# $WORK/go-NAME exists.
gb_to_mb() { awk -v g="$1" -v s="${2:-1}" 'BEGIN {printf "%d", g * s * 1024}'; }
source "$ANNOTATED_DIR/mem-pool.sh"
exec 7>> "$WORK/messages"
mem_acquire "$1" "$2"
echo "acquired $2" >> "$WORK/events"
until [ -e "$WORK/go-$2" ] || [ -e "$WORK/go-all" ]; do sleep 0.05; done
mem_release
echo "released $2" >> "$WORK/events"
SCRIPT
} > "$LONG"
chmod +x "$LONG"
ANNOTATED_DIR="$ANNOTATED_DIR" WORK="$WORK" MC_BUDGET_MB="$MC_BUDGET_MB" MC_MEMFILE="$MC_MEMFILE" \
  MC_POOL_POLL="$MC_POOL_POLL" JOBS="$JOBS" TIER=fast "$LONG" $((30 * G)) l1 &
long=$!
within 5 "acquired l1"
expect long-name "its comm is cut ($(cat "/proc/$long/comm" 2> /dev/null)) and its line is kept" \
  bash -c '[ "$(cat "/proc/$1/comm")" = planted-job-wit ] && grep -q "^$1 " "$2"' _ "$long" "$MC_MEMFILE"
expect long-name "pool_live takes it for live" pool_live "$long"
job fast f9 16
expect long-name "its memory is held against the budget: a fast job waits" not_within 2 "acquired f9"
go l1
expect long-name "the fast job starts when it ends" within 5 "acquired f9"
go f9
within 5 "released f9"
wait "$long"

# budget (the cases above; the stale case plants lines that are no
# reservation)
kill "$monitor" 2> /dev/null
wait "$monitor" 2> /dev/null
monitor=
max=$(cat "$WORK/max" 2> /dev/null || echo 0)
expect budget "the reservations never exceeded the budget (at most $max of $MC_BUDGET_MB MB)" test "$max" -le "$MC_BUDGET_MB"
expect budget "the jobs held the budget at once (the monitor saw them: $max MB)" test "$max" -ge $((36 * G))

# stale
sleep 1000 &
stranger=$!
dead=$(bash -c 'echo $BASHPID')
printf '%s %s\n' "$stranger" $((40 * G)) "$dead" $((40 * G)) > "$MC_MEMFILE"
printf '%s\n' "$stranger" "$dead" > "$MC_MEMFILE.queue"
printf '%s\n' "$stranger" > "$MC_MEMFILE.slow-queue"
printf '%s\n' "$stranger" > "$MC_MEMFILE.slow"
job fast f8 30
job slow s8 8
expect stale "a fast job is not held back by a stale holder or queue line" within 5 "acquired f8"
expect stale "a slow job neither" within 5 "acquired s8"
expect stale "the stale lines are dropped" \
  bash -c '! grep -qE "^($1|$2)( |$)" "$3" "$3.queue" "$3.slow-queue" "$3.slow"' _ "$stranger" "$dead" "$MC_MEMFILE"
go f8; go s8
within 5 "released f8"; within 5 "released s8"
kill "$stranger" 2> /dev/null
stranger=

wait 2> /dev/null
expect budget "every job got its memory and gave it back" \
  test "$(grep -c '^acquired' "$EV")" -eq "$(grep -c '^released' "$EV")"
expect budget "the pool is empty at the end" test ! -s "$MC_MEMFILE"

if [ $errors -ne 0 ]; then
  echo "pool self-test: $errors FAILED"
  exit 1
fi
echo "pool self-test: all passed"
