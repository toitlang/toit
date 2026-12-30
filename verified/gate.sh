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

# The whole gate of this checkout, builds included, as a dependency graph
# run in parallel:
#
#   part                                       needs
#   pinned-tools                               - (every other part needs it)
#   host-sdk, asan-build, verus, verus32,      -
#     verus-cargo, verus-gc,
#     rlimit-margin-self-test, proof-stress-self-test,
#     verus-pin-self-test, cadical-pin-self-test,
#     pinned-tools-self-test,
#     hot-flash-self-test,
#     firmware-config-self-test,
#     ieee, no-python, no-python-self-test,
#     stale-names, stale-names-self-test,
#     recoverable-marks, recoverable-marks-self-test,
#     heap-writers, heap-writers-self-test,
#     trusted-quotes, trusted-quotes-self-test,
#     core-store-test,
#     counter-access, counter-access-self-test,
#     size-writers, size-writers-self-test,
#     contract-sweep-self-test,
#     mc-verdict-self-test, reached-undefined-self-test, spawner-self-test,
#     pool-self-test,
#     ctest-accept-self-test,
#     epoch, epoch-self-test,
#     nopanic, ec618-nopanic, ec618-codegen,
#     xtensa-codegen
#   host-tests-build, host32-build             host-sdk
#   cxx, cxx-device, cxx-mc-callee,            host-sdk
#     cxx-mc-rows,
#     spec-tests, vmverify,
#     contracts, prim-arity, prim-arity-self-test,
#     layout-table, audit-test
#   audit                                      host-sdk, verus
#   rlimit-margin                              (after) verus, verus32,
#                                              verus-cargo, verus-gc
#   layout-check, sandbox-ctests,              host-tests-build
#     redteam4-A-cert (its load-record case
#     runs a ctest binary)
#   layout-device                              - (configures its own
#                                              device builds)
#   sandbox-off                                host-sdk (builds its own
#                                              VM without sandboxes)
#   redteam3-heap, redteam3-asm,               host-sdk, asan-build
#     redteam4-{A,B,D,E,F}, redteam5-T,
#     redteam6-L
#   redteam4-C                                 host-sdk, host32-build
#   sandbox32                                  host32-build, host-tests-build
#   sandbox-4k (builds build/host32-4k)        host-sdk, host-tests-build
#   ctest-host                                 host-tests-build, layout-check,
#                                              sandbox-ctests
#
# (The table DEPS below is what runs.) The critical path is host-sdk, then
# cxx (the residual C++ matrix: tens of minutes, bounded by the machine-wide
# model-checker memory budget and its longest VeriFast proofs).
#
# The builds are those of the serial flow (`make sdk`; `make
# download-packages`; `ninja -C build/host`; `ninja -C build/host
# build_test_assets`; the ASan build's `build_tools`; `make TARGET=host32
# sdk` configured with `check.sh --rust-gc-cmake-options`, and its
# `build_test_assets`), the checks are the sections of `verified/check.sh
# --tests`, each run as `check.sh --only NAME` (check.sh stays the one
# place that says what is checked: a section it lists that has no place in
# the graph here stops the gate before anything runs), and `ctest` of the
# host build.
#
# Each part logs to LOGS/NAME.log. The summary lists every part with its
# result (passed, FAILED, skipped, not run: a part it depends on did not
# pass) and wall time; the exit status is 0 only when every part passed.
# An interrupted run (INT, TERM, HUP) stops every part: each runs in its
# own session, and every process of that session is signalled (run.sh's
# jobs release their model-checker memory on TERM).
#
# Usage: verified/gate.sh [--logs DIR] [--slow] [--allow-skip]
#   --logs DIR    where the logs go (default build/gate/<date-time>)
#   --slow        also the slow tier of the residual C++ matrix (hours)
#   --allow-skip  exit 0 although a check was skipped (a tool missing)
# Environment: GATE_CTEST_JOBS (12), GATE_CTEST_KNOWN_FAILURES (ctest
# names, space-separated, that may fail without failing the gate; default
# the multicast test the sandboxed host cannot run). A failed or timed-out
# test with the ctest label `flaky` (it needs the internet) is run again,
# alone, up to 3 times and accepted only if a rerun passes; the log says
# "RERUN" (verified/tools/ctest_accept.sh). To gate a commit in a
# separate worktree: tools/gate-commit.sh.

set -u -o pipefail

VERIFIED="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$VERIFIED/.." && pwd)"
SELF="$VERIFIED/gate.sh"
LOGS=""
SLOW=0
ALLOW_SKIP=0
RUN_PART=""

while [ $# -gt 0 ]; do
  case "$1" in
    --logs) shift; LOGS="$1" ;;
    --slow) SLOW=1 ;;
    --allow-skip) ALLOW_SKIP=1 ;;
    --run-part) shift; RUN_PART="$1" ;;
    -h|--help) sed -n '/^# The whole gate/,/^# separate worktree/p' "$SELF" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

[ -n "$LOGS" ] || LOGS="$REPO/build/gate/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$LOGS"
LOGS="$(cd "$LOGS" && pwd)"
cd "$REPO" || exit 2

# Worktrees: the environment tools/worktree-setup.sh wrote.
# shellcheck disable=SC1091
[ -f "$REPO/build/worktree-env.sh" ] && source "$REPO/build/worktree-env.sh"
# Scratch files of the checks (solver temporaries, check.sh's own log
# directory when none is given) stay in the checkout, not in /tmp.
export TMPDIR="$REPO/build/tmp"
mkdir -p "$TMPDIR"

HOST="$REPO/build/host"
CHECK_LOGS="$LOGS/check"
CTEST_JOBS="${GATE_CTEST_JOBS:-12}"
CTEST_KNOWN_FAILURES="${GATE_CTEST_KNOWN_FAILURES-tests/udp-reuse-port-test.toit}"

# --- The graph ------------------------------------------------------------------

# Parts that are not check.sh sections, and the dependencies of every part:
# NAME, the part needs NAME to have passed (else it does not run); ~NAME,
# it only runs after NAME, whatever NAME's result (a failure there must not
# hide this part's result).
BUILD_PARTS=(host-sdk host-tests-build asan-build host32-build)
declare -A DEPS=(
  [host-sdk]=""
  [host-tests-build]="host-sdk"
  [asan-build]=""
  [host32-build]="host-sdk"
  # After the sections that write into build/host (ninja, cmake): ctest
  # reads its test lists at start.
  [ctest-host]="host-tests-build ~layout-check ~sandbox-ctests"
  # check.sh sections. pinned-tools: every other part waits for it, and
  # none runs when it fails (below).
  [pinned-tools]=""
  [verus]=""
  [verus32]=""
  [verus-cargo]=""
  [verus-gc]=""
  # Reads the JSON output of the four Verus sections (also when one of
  # them fails: it then reports what is missing).
  [rlimit-margin]="~verus ~verus32 ~verus-cargo ~verus-gc"
  [rlimit-margin-self-test]=""
  [proof-stress-self-test]=""
  # The Verus locator on fake releases and archives in temporary caches.
  [verus-pin-self-test]=""
  # The CaDiCaL locator, likewise; the pinned-tools check on fake tools.
  [cadical-pin-self-test]=""
  [pinned-tools-self-test]=""
  # The self-test of the post-link check of the hot flash list (shell and
  # awk on planted inputs; no build).
  [hot-flash-self-test]=""
  # The self-test of device_firmware.sh's check that a firmware is what its
  # configuration's name promises (planted symbol tables; no build).
  [firmware-config-self-test]=""
  # The audit reads the `verus --no-cheating` logs section verus writes
  # (also when a proof fails, as in a serial check.sh run).
  [audit]="~verus host-sdk"
  [contracts]="host-sdk"
  [layout-table]="host-sdk"
  # The generator of the primitive table (Toit, the build's SDK).
  [prim-arity]="host-sdk"
  [prim-arity-self-test]="host-sdk"
  [no-python]=""
  # Shell, git and awk over the in-force texts (stale_name_check.sh); no build.
  [stale-names]=""
  # Awk over src/ (recoverable_marks_check.sh); no build.
  [recoverable-marks]=""
  # Shell and awk over the core's sources and TRUSTED.md; no build.
  [heap-writers]=""
  [trusted-quotes]=""
  # clang-query over the VM's units (host and esp32 flags); no build.
  [counter-access]=""
  [epoch]=""
  [ieee]=""
  [audit-test]="host-sdk"
  [no-python-self-test]=""
  [stale-names-self-test]=""
  [recoverable-marks-self-test]=""
  [heap-writers-self-test]=""
  [trusted-quotes-self-test]=""
  # The core's store frame executed (cargo, in a directory of its own).
  [core-store-test]=""
  [counter-access-self-test]=""
  # As counter-access: clang-query over the VM's units; no build.
  [size-writers]=""
  [size-writers-self-test]=""
  # VeriFast on 24 small probes; no build.
  [contract-sweep-self-test]=""
  # ESBMC on a planted harness (verified/cxx/annotated/tests); no build.
  [mc-verdict-self-test]=""
  [reached-undefined-self-test]=""
  # Planted shell jobs through run.sh's spawner; no build.
  [spawner-self-test]=""
  # Planted shell jobs in a memory pool of their own; no build.
  [pool-self-test]=""
  [ctest-accept-self-test]=""
  [epoch-self-test]=""
  [layout-check]="host-tests-build"
  [layout-device]=""
  [cxx]="host-sdk"
  # After cxx, whatever its result: both tiers prepare the inputs of many
  # model-checker families before they select a family's jobs by tier, so
  # each rewrites, in the shared work directory, inputs the other's jobs
  # read (run.sh --slow; the fast and slow locks do not exclude each other).
  [cxx-slow]="host-sdk ~cxx"
  [cxx-device]="host-sdk"
  # Both list the jobs (run.sh --list, each into a work directory of its
  # own), which runs Toit tools.
  [cxx-mc-callee]="host-sdk"
  [cxx-mc-rows]="host-sdk"
  [spec-tests]="host-sdk"
  [vmverify]="host-sdk"
  [nopanic]=""
  [ec618-nopanic]=""
  [ec618-codegen]=""
  [xtensa-codegen]=""
  [sandbox-ctests]="host-tests-build"
  [sandbox-off]="host-sdk"
  [redteam3-heap]="host-sdk asan-build"
  [redteam3-asm]="host-sdk asan-build"
  [redteam4-A]="host-sdk asan-build"
  [redteam4-A-cert]="host-sdk host-tests-build"
  [redteam4-B]="host-sdk asan-build"
  [redteam4-C]="host-sdk host32-build"
  # The sandbox ctests on the 32-bit build (host32-build); its net tests
  # need the packages host-tests-build downloads.
  [sandbox32]="host32-build host-tests-build"
  # Builds build/host32-4k itself (tools/host-small-pages.sh compiles with
  # the host SDK).
  [sandbox-4k]="host-sdk host-tests-build"
  [redteam4-D]="host-sdk asan-build"
  [redteam4-E]="host-sdk asan-build"
  [redteam4-F]="host-sdk asan-build"
  [redteam5-T]="host-sdk asan-build"
  [redteam6-L]="host-sdk asan-build"
)
# Every part needs pinned-tools (the tools whose versions the repository
# records are there, at those versions): in a changed environment the gate
# stops after seconds, naming the tool, instead of failing hours later.
for p in "${!DEPS[@]}"; do
  [ "$p" = pinned-tools ] || DEPS[$p]="pinned-tools ${DEPS[$p]}"
done

# Writes into build/host take check.sh's lock of that directory (its
# layout check runs ninja there, its sandbox section cmake).
host_locked() {
  mkdir -p "$HOST"
  flock "$HOST/.check-build.lock" "$@"
}

# An existing build directory is configured again first: the version the
# binaries carry (git describe, computed at configure time) must be the
# checkout's, as the one ctest's gold files get when check.sh's sandbox
# section reconfigures (a reused worktree at another commit otherwise
# tests binaries that carry the previous commit's version).
reconfigure() {
  [ -f "$1/CMakeCache.txt" ] || return 0
  cmake "$1" > /dev/null
}
part_host-sdk() {
  if [ -f "$HOST/CMakeCache.txt" ]; then
    host_locked cmake "$HOST" > /dev/null || return 1
  fi
  host_locked make sdk
}
part_host-tests-build() {
  host_locked make download-packages \
    && host_locked ninja -C "$HOST" \
    && host_locked ninja -C "$HOST" build_test_assets
}
part_asan-build() {
  local dir="$REPO/build/asan"
  if [ ! -f "$dir/build.ninja" ]; then
    cmake -S "$REPO" -B "$dir" -G Ninja -DCMAKE_BUILD_TYPE=asan \
      -DCMAKE_TOOLCHAIN_FILE="$REPO/toolchains/host.cmake" \
      "-DCMAKE_C_FLAGS=-fsanitize=address,undefined -fno-omit-frame-pointer -g" \
      "-DCMAKE_CXX_FLAGS=-fsanitize=address,undefined -fno-omit-frame-pointer -g" \
      "-DCMAKE_EXE_LINKER_FLAGS=-fsanitize=address,undefined" || return 1
  fi
  reconfigure "$dir" && ASAN_OPTIONS=detect_leaks=0 ninja -C "$dir" build_tools
}
# `make TARGET=host32 sdk` without its `host-tools` step (ninja build_tools
# in build/host: done by host-sdk, and it would run a second ninja there
# beside host-tests-build): configure, `tools-no-cmake`, `version-file`;
# configured with the four proved-collector options (check.sh's
# RUST_GC_CMAKE_OPTIONS: linked, selected per run with TOIT_SANDBOX_GC;
# without it the default collector runs, as redteam4-C needs) and with the
# test assets, for check.sh section sandbox32 (the sandbox ctests on it).
# The parts that read build/host32 (redteam4-C, sandbox32) write nothing
# there but sandbox32's `cmake .`, which leaves the binaries alone.
part_host32-build() {
  local dir="$REPO/build/host32" options
  if [ ! -f "$dir/CMakeCache.txt" ]; then
    make TARGET=host32 build/host32/CMakeCache.txt || return 1
  fi
  options="$("$VERIFIED/check.sh" --rust-gc-cmake-options)" || return 1
  # shellcheck disable=SC2086 # The options are words without spaces.
  cmake $options "$dir" > /dev/null \
    && ninja -C "$dir" build_tools && ninja -C "$dir" build_version_file \
    && ninja -C "$dir" build_test_assets
}
# The ctest verified_core_verify (`cargo verus verify` on verified/core) is
# left out: check.sh section verus-cargo runs the same command (with JSON
# output for the resource margin), so the gate runs it once.
CTEST_DUPLICATES='^verified_core_verify$'
part_ctest-host() {
  local out="$LOGS/ctest-host.out" rc
  (cd "$HOST" && ctest -j "$CTEST_JOBS" --timeout 600 -E "$CTEST_DUPLICATES") 2>&1 | tee "$out"
  rc=${PIPESTATUS[0]}
  [ "$rc" -eq 0 ] && return 0
  # Every failure must be a known environmental one, or a flaky test (the
  # ctest label; it needs the internet) that passes again when run alone;
  # "Not Run" never is. Unlabelled tests are never rerun.
  local flaky
  flaky=$(cd "$HOST" && ctest -N -L flaky | sed -nE 's/^ *Test +#[0-9]+: (.*)$/\1/p' | tr '\n' ' ')
  "$VERIFIED/tools/ctest_accept.sh" --out "$out" --known "$CTEST_KNOWN_FAILURES" \
    --flaky "$flaky" --host "$HOST"
}
part_check() {
  "$VERIFIED/check.sh" --only "$1" --logs "$CHECK_LOGS"
}

# Runs one part (in its own session, started by the scheduler below).
if [ -n "$RUN_PART" ]; then
  if declare -F "part_$RUN_PART" > /dev/null; then
    "part_$RUN_PART"
  else
    part_check "$RUN_PART"
  fi
  exit $?
fi

# The parts of this run: the builds, check.sh's sections, the host ctest.
CHECK_FLAGS=(--tests)
[ "$SLOW" = 1 ] && CHECK_FLAGS=(--slow)
mapfile -t SECTIONS < <("$VERIFIED/check.sh" --list "${CHECK_FLAGS[@]}")
if [ ${#SECTIONS[@]} -eq 0 ]; then
  echo "gate: verified/check.sh --list gave no sections" >&2
  exit 2
fi
PARTS=("${BUILD_PARTS[@]}" "${SECTIONS[@]}" ctest-host)
missing=()
for p in "${PARTS[@]}"; do
  [ -n "${DEPS[$p]+x}" ] || missing+=("$p")
done
if [ ${#missing[@]} -ne 0 ]; then
  echo "gate: check.sh sections without a place in the graph of verified/gate.sh: ${missing[*]}" >&2
  exit 2
fi
for p in "${PARTS[@]}"; do
  for d in ${DEPS[$p]}; do
    printf '%s\n' "${PARTS[@]}" | grep -qxF "${d#\~}" || { echo "gate: $p depends on ${d#\~}, which is not a part" >&2; exit 2; }
  done
done

# --- The scheduler ----------------------------------------------------------------

declare -A STATE=() PID=() START=() SECS=()
for p in "${PARTS[@]}"; do STATE[$p]=pending; done
RUN_START=$(date +%s)
ts() { date +%T; }

# Every process of the part's session.
signal_part() {
  local sig="$1" sid="$2"
  pkill "-$sig" -s "$sid" 2> /dev/null
}
stop_all() {
  trap - INT TERM HUP
  echo "$(ts) gate: interrupted, stopping the running parts" >&2
  local p n=0
  for p in "${PARTS[@]}"; do
    [ "${STATE[$p]}" = running ] && signal_part TERM "${PID[$p]}"
  done
  # Grace period for the jobs' own cleanup (memory reservations), then KILL.
  while (( n < 30 )); do
    local alive=0
    for p in "${PARTS[@]}"; do
      [ "${STATE[$p]}" = running ] && pgrep -s "${PID[$p]}" > /dev/null && alive=1
    done
    (( alive )) || break
    sleep 1
    n=$((n + 1))
  done
  for p in "${PARTS[@]}"; do
    [ "${STATE[$p]}" = running ] && signal_part KILL "${PID[$p]}"
  done
  wait 2> /dev/null
  for p in "${PARTS[@]}"; do
    if [ "${STATE[$p]}" = running ]; then
      STATE[$p]=interrupted
      SECS[$p]=$(($(date +%s) - START[$p]))
    fi
  done
  INTERRUPTED=1
}
INTERRUPTED=0
trap stop_all INT TERM HUP

start_part() {
  local p="$1"
  STATE[$p]=running
  START[$p]=$(date +%s)
  rm -f "$LOGS/$p.status"
  # setsid: the part is the leader of a new session (a background child of
  # this non-interactive shell is no group leader, so setsid does not fork:
  # $! is the session id). Its wrapper also stops the session when this
  # driver is gone without stopping it (killed with KILL): no part
  # outlives the gate. (It ignores TERM itself only after starting the
  # part, which keeps the default.)
  setsid bash -c '
    "$0" --run-part "$1" --logs "$2" &
    child=$!
    trap "" TERM
    while kill -0 "$child" 2> /dev/null; do
      if ! kill -0 "$3" 2> /dev/null; then
        pkill -TERM -s $$; sleep 30; pkill -KILL -s $$; exit 1
      fi
      sleep 2
    done
    wait "$child"
    echo $? > "$2/$1.status"' \
    "$SELF" "$p" "$LOGS" "$$" > "$LOGS/$p.log" 2>&1 < /dev/null &
  PID[$p]=$!
  echo "$(ts) start  $p"
}

finish_part() {
  local p="$1" rc
  wait "${PID[$p]}" 2> /dev/null
  rc=$(cat "$LOGS/$p.status" 2> /dev/null || echo 255)
  SECS[$p]=$(($(date +%s) - START[$p]))
  case "$rc" in
    0) STATE[$p]=passed ;;
    3) STATE[$p]=skipped ;;   # check.sh --only: nothing failed, something skipped
    *) STATE[$p]=FAILED ;;
  esac
  printf '%s %-6s %s (%d s)\n' "$(ts)" done "$p: ${STATE[$p]}" "${SECS[$p]}"
}

echo "gate: $(git -C "$REPO" rev-parse --short HEAD 2> /dev/null) in $REPO; logs in $LOGS"
echo "gate: load $(cut -d' ' -f1-3 /proc/loadavg) on $(nproc) cores at start"
while (( ! INTERRUPTED )); do
  progress=0
  running=0
  for p in "${PARTS[@]}"; do
    case "${STATE[$p]}" in
      running)
        if [ -f "$LOGS/$p.status" ] || ! kill -0 "${PID[$p]}" 2> /dev/null; then
          finish_part "$p"
          progress=1
        else
          running=$((running + 1))
        fi ;;
      pending)
        ready=1
        for d in ${DEPS[$p]}; do
          if [ "${d:0:1}" = "~" ]; then
            # Order only.
            case "${STATE[${d#\~}]}" in pending|running) ready=0 ;; esac
            continue
          fi
          case "${STATE[$d]}" in
            passed) ;;
            pending|running) ready=0 ;;
            *) ready=0; STATE[$p]="not run"; SECS[$p]=0
               echo "$(ts) skip   $p: not run ($d ${STATE[$d]})"; progress=1; break ;;
          esac
        done
        if [ "${STATE[$p]}" = pending ] && (( ready )); then
          start_part "$p"
          running=$((running + 1))
          progress=1
        fi ;;
    esac
  done
  (( running == 0 && ! progress )) && break
  (( progress )) || sleep 2
done

# --- Summary ----------------------------------------------------------------------

total=$(($(date +%s) - RUN_START))
echo
echo "=== gate summary ($(git -C "$REPO" rev-parse --short HEAD 2> /dev/null), $((total / 60)) min $((total % 60)) s wall)"
echo "logs in $LOGS"
bad=0
for p in "${PARTS[@]}"; do
  s="${STATE[$p]}"
  printf '  %-20s %-12s %6s  %s\n' "$p" "$s" "${SECS[$p]:-0} s" "$p.log"
  case "$s" in
    passed) ;;
    skipped) (( ALLOW_SKIP )) || bad=1 ;;
    *) bad=1 ;;
  esac
done
{
  for p in "${PARTS[@]}"; do printf '%s\t%s\t%s\n' "$p" "${STATE[$p]}" "${SECS[$p]:-0}"; done
} > "$LOGS/summary.tsv"
# Flaky tests that failed in the parallel run and passed on a rerun alone.
if [ -f "$LOGS/ctest-host.log" ] && grep -q '^gate: RERUN:' "$LOGS/ctest-host.log"; then
  echo
  echo "=== rerun (flaky, needs the internet; failed in the parallel run, passed alone)"
  grep '^gate: RERUN:' "$LOGS/ctest-host.log" | sed 's/^gate: RERUN: /  /'
fi
# The residual C++ matrix's evidence (section cxx:run.sh's counts of the
# drift check, the constant checks, the entries and the mutants), next to
# the summary. A passed section whose evidence does not say "passed" with
# every mutant killed fails the gate (a second look at run.sh's own exit
# status).
for tier in "" slow-; do
  ev="$CHECK_LOGS/cxx-${tier}evidence.txt"
  [ -f "$ev" ] || continue
  cp "$ev" "$LOGS/cxx-${tier}evidence.txt"
  echo
  echo "=== residual C++ evidence (cxx-${tier}evidence.txt)"
  grep -v '^#' "$ev" | sed 's/^/  /'
  part=cxx; [ -n "$tier" ] && part=cxx-slow
  if [ "${STATE[$part]:-}" = passed ]; then
    if ! grep -qx 'result=passed' "$ev" || ! grep -qx 'mutant_lines_survived_or_failed=0' "$ev" \
        || ! grep -qx 'mutants_without_verdict=0' "$ev" \
        || ! grep -qx 'jobs_without_record=0' "$ev" || ! grep -qx 'jobs_without_verdict=0' "$ev" \
        || ! grep -qx 'jobs_duplicate_verdicts=0' "$ev"; then
      echo "gate: $part passed, but its evidence does not show every check passed and every mutant killed"
      bad=1
    fi
  fi
done
if [ -n "${STATE[cxx]+x}" ] && [ "${STATE[cxx]}" = passed ] && [ ! -f "$CHECK_LOGS/cxx-evidence.txt" ]; then
  echo "gate: cxx passed without an evidence file ($CHECK_LOGS/cxx-evidence.txt)"
  bad=1
fi
# The proofs' resource margin (section rlimit-margin): the threshold, the
# ten functions closest to their limit, the result.
ev="$CHECK_LOGS/rlimit-evidence.txt"
if [ -f "$ev" ]; then
  cp "$ev" "$LOGS/rlimit-evidence.txt"
  echo
  echo "=== resource margin of the proofs (rlimit-evidence.txt)"
  sed 's/^/  /' "$ev"
fi
if [ "${STATE[rlimit-margin]:-}" = passed ] && ! grep -q '^rlimit margin: passed' "$ev" 2> /dev/null; then
  echo "gate: rlimit-margin passed without evidence of it ($ev)"
  bad=1
fi
echo "gate: load $(cut -d' ' -f1-3 /proc/loadavg) at the end"
if (( bad )); then
  echo "gate: FAILED (a part failed, was skipped or did not run)"
  exit 1
fi
echo "gate: passed"
