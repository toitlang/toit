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

# Differential test of the Rust primitives (verified/core/src/prims)
# against the C++ ones.
#
# Runs tests/fuzz/primitive-diff.toit in format 2 for each seed twice: trusted
# without verification on the core's checked loop, which calls the C++
# primitives (TOIT_TRUSTED_CHECKED_LOOP=1: without it a trusted program runs
# on the verified loop and calls the Rust ports too,
# V2MethodTable::trusted_on_verified_loop), and untrusted (the verified loop,
# which runs the Rust ports), and compares the outputs (a checksum line per
# 10,000 calls). On a difference it reruns the first differing window with
# a trace and prints the first differing call.
#
# First it checks that the two runs take different implementations: it runs
# both sides of the first seed for MARKER_CALLS calls under gdb, with a
# breakpoint on the C++ function of every primitive the driver calls
# (`toit::primitive_<name>`, PORTED in the driver). The trusted run must
# enter each of them, the untrusted run none (the driver's primitives are
# all in `prims::never_falls_back`: their C++ never runs for an untrusted
# program). Without gdb the check is SKIPPED, loudly: a difference still
# fails (exit 1), an agreeing campaign exits 77 (SKIPPED, not passed);
# MARKER=0 skips the check on purpose (exit 0 on agreement).
#
# Usage: [BUILD=DIR] [MARKER=0|1] [MARKER_CALLS=N] [GDB=gdb] [NAN2=ignore]
#        prim_diff.sh [SEEDS [ITERATIONS [JOBS [FIRST-SEED]]]]
#   defaults: 10 seeds, 1,000,000 calls each, 8 jobs, first seed 1;
#   MARKER=1, MARKER_CALLS=2000.
# NAN2=ignore: a NaN result of float_add, float_subtract, float_multiply,
#   float_divide or float_mod with two NaN operands counts as the canonical
#   NaN, whatever its payload (the driver's --ignore-two-nan-payloads): the
#   ports choose another payload than the C++ on i686 (and xtensa, riscv32).

set -u

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
# BUILD=build/host32 runs the 32-bit VM.
RUN="${BUILD:-$REPO/build/host}/sdk/lib/toit/bin/toit.run"
DRIVER="$REPO/tests/fuzz/primitive-diff.toit"
SEEDS="${1:-10}"
ITERATIONS="${2:-1000000}"
JOBS="${3:-8}"
FIRST="${4:-1}"
MARKER="${MARKER:-1}"
MARKER_CALLS="${MARKER_CALLS:-2000}"
GDB="${GDB:-gdb}"  # The debugger of the implementation check.
FLAGS=""
if [ "${NAN2:-}" = ignore ]; then FLAGS="--ignore-two-nan-payloads"; fi
WRAP=""  # A command (gdb) that runs toit.run.
SKIPPED=0  # 1: the implementation check did not run (no gdb).
# A line on stdout and stderr, framed, so a log reader cannot miss it.
loud() { echo "******** $* ********"; echo "******** $* ********" >&2; }
OUT="$(mktemp -d "${TMPDIR:-/tmp}/prim-diff.XXXXXX")"
trap 'rm -rf "$OUT"' EXIT

run() {  # seed rust iterations [trace-from trace-to]
  local seed="$1" rust="$2"; shift 2
  if [ "$rust" = 1 ]; then
    # The system process prefixes every console line of a sandbox with
    # "[sandbox <id>] " (system/services.toit); without it the two outputs
    # compare line by line.
    (cd "$REPO" && env -u TOIT_BYTECODE_FORMAT -u TOIT_VERIFY -u TOIT_TRUSTED_CHECKED_LOOP \
        $WRAP "$RUN" --untrusted "$DRIVER" $FLAGS "$seed" "$@") | sed -u 's/^\[sandbox [0-9]*\] //'
    return "${PIPESTATUS[0]}"
  else
    (cd "$REPO" && env -u TOIT_VERIFY TOIT_BYTECODE_FORMAT=2 TOIT_TRUSTED_CHECKED_LOOP=1 \
        $WRAP "$RUN" "$DRIVER" $FLAGS "$seed" "$@")
  fi
}

# Prints "<entered> <name>" for each primitive of the driver: 1 if a run of
# seed FIRST with MARKER_CALLS calls entered its C++ function, else 0. A
# temporary breakpoint per function: each stops the run at most once (gdb
# prints "Temporary breakpoint N, ... toit::primitive_<name> ..." for a stop).
cxx_entered() {  # rust
  local rust="$1" names
  names=$(sed -n '/^PORTED ::= {/,/^}/p' "$DRIVER" | grep -o '"core\.[a-z0-9_]*"' | tr -d '"' | sed 's/^core\.//')
  {
    echo "set pagination off"
    echo "set confirm off"
    echo "set breakpoint pending on"
    echo "handle SIGUSR1 SIGUSR2 SIGALRM SIGPROF SIGPIPE SIGCHLD nostop noprint pass"
    for name in $names; do
      echo "tbreak toit::primitive_$name"
    done
    echo "run"
    echo "while \$_isvoid(\$_exitcode)"
    echo "  continue"
    echo "end"
  } > "$OUT/marker.gdb"
  WRAP="$GDB -q -batch -x $OUT/marker.gdb --args" run "$FIRST" "$rust" "$MARKER_CALLS" \
      > "$OUT/marker.$rust" 2>&1
  if ! grep -q "^done $MARKER_CALLS " "$OUT/marker.$rust"; then
    echo "implementation check: the run (untrusted: $rust) under gdb did not complete:" >&2
    tail -5 "$OUT/marker.$rust" >&2
    return 1
  fi
  for name in $names; do
    if grep -q "Temporary breakpoint [0-9]*, .*toit::primitive_$name[ (]" "$OUT/marker.$rust"; then
      echo "1 $name"
    else
      echo "0 $name"
    fi
  done
}

marker() {
  if [ "$MARKER" = 0 ]; then
    echo "implementation check: SKIPPED (MARKER=0)"
    return 0
  fi
  if ! command -v "$GDB" > /dev/null; then
    # Not a pass: without the check both runs might take the same
    # implementation and agree trivially. The campaign still runs (a
    # difference still fails), but an agreeing campaign ends SKIPPED
    # (exit 77, ctest's SKIP_RETURN_CODE), loudly.
    loud "implementation check: SKIPPED: gdb not found (MARKER=0 skips it on purpose)"
    SKIPPED=1
    return 0
  fi
  cxx_entered 0 > "$OUT/marker.cxx.entered" || return 1
  cxx_entered 1 > "$OUT/marker.rust.entered" || return 1
  local total entered rust_entered
  total=$(wc -l < "$OUT/marker.cxx.entered")
  entered=$(grep -c '^1 ' "$OUT/marker.cxx.entered")
  rust_entered=$(grep -c '^1 ' "$OUT/marker.rust.entered")
  echo "implementation check (seed $FIRST, $MARKER_CALLS calls under gdb): the trusted run entered" \
       "$entered/$total C++ primitives, the untrusted run $rust_entered"
  if [ "$entered" != "$total" ]; then
    echo "implementation check FAILED: the trusted run did not enter the C++ primitive of:" \
         "$(sed -n 's/^0 //p' "$OUT/marker.cxx.entered" | tr '\n' ' ')" >&2
    return 1
  fi
  if [ "$rust_entered" != 0 ]; then
    echo "implementation check FAILED: the untrusted run entered the C++ primitive of:" \
         "$(sed -n 's/^1 //p' "$OUT/marker.rust.entered" | tr '\n' ' ')" >&2
    return 1
  fi
}

marker || exit 1

# Prints the iteration of the first "trace <iteration> <checksum>" line in
# which the two files differ, or nothing.
first_trace_diff() {  # file1 file2
  paste -d'|' "$1" "$2" | awk -F'|' '$1 != $2 { split($1 != "" ? $1 : $2, f, " "); print f[2]; exit }'
}

traces() {  # seed rust from to stride
  run "$1" "$2" "$4" "$3" "$4" "$5" 2>&1 | grep -a '^trace '
}

one() {  # seed
  local seed="$1"
  run "$seed" 0 "$ITERATIONS" > "$OUT/$seed.cxx" 2>&1; local rc1=$?
  run "$seed" 1 "$ITERATIONS" > "$OUT/$seed.rust" 2>&1; local rc2=$?
  if [ "$rc1" = 0 ] && [ "$rc2" = 0 ] && cmp -s "$OUT/$seed.cxx" "$OUT/$seed.rust"; then
    echo "seed $seed: identical ($ITERATIONS calls)"
    return
  fi
  echo "seed $seed: DIFFERENT (exit $rc1 vs $rc2)"
  # The last common checkpoint starts the window of 10,000 calls to narrow
  # down: the running checksum every 100 calls of the window, then every
  # call of the first differing block, then the first differing call in
  # full (the untrusted console budget does not allow more output).
  local window block call
  window=$(paste -d'|' "$OUT/$seed.cxx" "$OUT/$seed.rust" \
    | awk -F'|' '$1 != $2 { exit } $1 ~ /^checksum / { split($1, a, " "); w = a[2] } END { print w + 0 }')
  traces "$seed" 0 "$window" "$((window + 10000))" 100 > "$OUT/$seed.cxx.t100"
  traces "$seed" 1 "$window" "$((window + 10000))" 100 > "$OUT/$seed.rust.t100"
  block=$(first_trace_diff "$OUT/$seed.cxx.t100" "$OUT/$seed.rust.t100")
  if [ -z "$block" ]; then
    echo "  no differing call in calls $window..$((window + 9999)); the outputs end:"
    tail -n 2 "$OUT/$seed.cxx" | sed 's/^/  < /' | cut -c1-400
    tail -n 2 "$OUT/$seed.rust" | sed 's/^/  > /' | cut -c1-400
    return
  fi
  block=$((block - 99 < window ? window : block - 99))
  traces "$seed" 0 "$block" "$((block + 100))" 1 > "$OUT/$seed.cxx.t1"
  traces "$seed" 1 "$block" "$((block + 100))" 1 > "$OUT/$seed.rust.t1"
  call=$(first_trace_diff "$OUT/$seed.cxx.t1" "$OUT/$seed.rust.t1")
  call="${call:-$block}"
  echo "  first differing call: $call (< C++, > Rust)"
  run "$seed" 0 "$((call + 1))" "$call" "$((call + 1))" 2>&1 | grep -a "^$call: " | sed 's/^/  < /' | cut -c1-400
  run "$seed" 1 "$((call + 1))" "$call" "$((call + 1))" 2>&1 | grep -a "^$call: " | sed 's/^/  > /' | cut -c1-400
}

export -f run one traces first_trace_diff
export REPO RUN DRIVER ITERATIONS OUT WRAP FLAGS
# Each seed's report in its own file: the parallel reports do not interleave.
seq "$FIRST" "$((FIRST + SEEDS - 1))" | xargs -P "$JOBS" -I{} bash -c 'one {} > "$OUT/report.{}"'
for seed in $(seq "$FIRST" "$((FIRST + SEEDS - 1))"); do cat "$OUT/report.$seed"; done > "$OUT/summary"
cat "$OUT/summary"
failures=$(grep -c ': DIFFERENT' "$OUT/summary")
echo "$((SEEDS - failures))/$SEEDS seeds identical, $((SEEDS * ITERATIONS)) calls per run"
[ "$failures" = 0 ] || exit 1
if [ "$SKIPPED" = 1 ]; then
  loud "prim_diff.sh: SKIPPED (exit 77): the campaign agreed, but without gdb it is not known that the two runs took different implementations"
  exit 77
fi
