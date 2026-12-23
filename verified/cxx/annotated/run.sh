#!/usr/bin/env bash
# Copyright (C) 2026 Toit contributors.
#
# The VeriFast matrix of the residual C++ (verified/cxx/annotated/README.md):
#   1. the renderings are what the current sources and sidecars give
#      (render.sh --check: drift fails here);
#   2. every constant they use has the value of the C++ headers, 64- and
#      32-bit (constants-check.sh);
#   3. VeriFast on every rendering, LP64 and ILP32, with its expected
#      verdict;
#   4. the reverted-bug self-tests (mutant.sh): each must fail where the
#      bug is;
#   5. the Rust raw-memory layer (VeriFast's Rust front end);
#   6. the model-checker jobs (ESBMC, CBMC; Frama-C/WP for three loops);
#   7. Z3 on the EC618 instruction-level SMT models (heap/smt-models.sh).
#
# Usage: run.sh [--quick] [--slow | --slow-mutants] [--list] [FILTER]
#   FILTER: only the entries whose name contains it. --quick: no mutants.
#   Without --slow: the fast tier, everything except the model-checker jobs
#   listed by `slow` in model-check-jobs.sh (the gate runs this). --slow: only those
#   long model-checker jobs (see "Model-checker jobs" below and the README's
#   slow-tier table).
#   --slow-mutants: only the slow tier's mutant pass, the mutants of the
#   area files that set MUTANT_PASS=slow-mutants (--slow runs them too;
#   README, "Mutation coverage": before the integration branch advances over
#   collector-glue or allocator changes, and at least weekly).
#   --list: runs nothing; prints every model-checker job of both tiers as
#   it would run, one line each: NAME/ABI, its tier (fast, slow,
#   known-noverdict), its kind (job, mutant, finding) and its command line
#   (shell-quoted words). The jobs' inputs that run.sh prepares (the
#   extractions from src/) go to a separate work directory ($ACXX_WORK/list),
#   so a listing does not disturb a run of the matrix in the same checkout.
#   device-mc-check.sh reads it. The listing also goes to listing.tsv there,
#   with mutants.tsv (each model-checker mutant's harness, file, property and
#   change) and verifast.tsv (the VeriFast entries and mutants) beside it:
#   mutation-check.sh reads them.
# Exit status: 0 when every entry has its expected verdict; 1 when one has
# not (a FAIL line); 4 when none failed but a model-checker job gave no
# verdict (a NOVERDICT line: out of time or memory). Exit status 3 (and a
# SKIP line) when VeriFast is not installed (install-tools.sh), or when
# none failed and none lacks a verdict but a check printed a SKIP line (a
# tool it needs is missing: it was not checked).

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
QUICK=0
TIER=fast
LIST=0
while [ $# -gt 0 ]; do
  case "$1" in
    --quick) QUICK=1 ;;
    --slow) TIER=slow ;;
    --slow-mutants) TIER=slow-mutants ;;
    --list) LIST=1 ;;
    -*) echo "Unknown option: $1" >&2; exit 2 ;;
    *) break ;;
  esac
  shift
done
filter="${1:-}"
if [ $LIST = 1 ]; then
  ACXX_WORK="$ACXX_WORK/list"
  rm -rf "$ACXX_WORK"
  mkdir -p "$ACXX_WORK/logs"
  LIST_OUT="$ACXX_WORK/jobs.tsv"
  : > "$LIST_OUT"
fi
# The slow tier renders nothing and writes only its own jobs' files, so it
# has its own lock: the fast tier can run in this checkout meanwhile.
if [ $LIST = 1 ]; then acxx_lock list; elif [ "$TIER" != fast ]; then acxx_lock slow; else acxx_lock; fi
cd "$ANNOTATED_DIR"

if [ $LIST = 0 ] && [ ! -x "$VERIFAST" ]; then
  echo "SKIP: VeriFast $VERIFAST_VERSION is not installed at $VERIFAST_DIR (verified/cxx/annotated/install-tools.sh)"
  exit 3
fi
mkdir -p "$ACXX_WORK/logs"

failures=0
note() { if [ "$1" -ne 0 ]; then failures=$((failures + 1)); fi; }

# The options every C file is verified with: -fno-strict-aliasing (the
# object words are typed by the chunks, not by C's effective types),
# -assume_left_to_right_evaluation (a call inside an expression, as the
# C++ writes it).
OPTS=(-fno-strict-aliasing -assume_left_to_right_evaluation)

# Every check runs as a parallel job (at most one per core running, see
# spawn: a job waiting for model-checker memory does not count); the output is
# printed in order at the end. A job's exit status is its failure count.
# Two phases: render.sh --check rewrites the 32-bit renderings (under
# $GEN32; the committed 64-bit ones it only compares), so it runs together
# with the LP64 proofs, and the ILP32 proofs and the mutants (which copy
# the 32-bit model) start when it is done.
JOBS="$ACXX_WORK/logs/run-jobs"
[ "$TIER" != fast ] && JOBS="$ACXX_WORK/logs/run-jobs-$TIER"
rm -rf "$JOBS"
mkdir -p "$JOBS"
MAXJOBS="${RUN_JOBS:-$(nproc)}"
# The jobs report waiting for memory on run.sh's stderr (their own output
# goes to their logs, printed at the end).
exec 7>&2
njobs=0
pids=()
# Interrupted: stop the jobs (each stops its model checker, mc_run).
trap 'trap - TERM INT HUP; kill -TERM $(jobs -p) 2> /dev/null; wait; exit 143' TERM INT HUP
# A model-checker job that waits for its memory (mem_acquire; a file in
# $JOBS/waiting while it waits) holds no core: it does not count against
# MAXJOBS, so the VeriFast jobs behind it start meanwhile. At most MAXJOBS
# jobs wait at once (this run's share of the machine-wide memory queue).
mkdir -p "$JOBS/waiting"
# spawn COMMAND..., job_expect NAME, spawn_collect: spawner.sh. Each job
# writes a record of how it ended; the results come from the records, not
# from `wait` (README, "The job spawner").
source "$ANNOTATED_DIR/spawner.sh"
# The second phase's jobs, in order, each as a quoted command line.
deferred=()
defer() {
  deferred+=("$(printf '%q ' "$@")")
}

# 6. Model-checker jobs. Every ESBMC and CBMC run (cpp_equivalence,
# ec618_cbmc, array_allocation) goes through mc_select and mc_run: it runs
# under a memory cap (ulimit -v) and a timeout, and holds its cap from a
# memory budget shared by every checkout on the machine while it runs, so
# memory, not the core count, limits how many run at once. Its line is
#   ok         the job has its expected verdict (the properties hold, or the
#              expected violation was found);
#   FAIL       a property is violated ("property violated"), or another
#              failure ("error");
#   NOVERDICT  it ran out of time or memory, or died of a signal: nothing
#              was proved or refuted.
# The fast tier runs every job not listed by `slow` in model-check-jobs.sh, the slow tier
# (--slow) only those. Settings (environment; memory in GB):
#   RUN_MEM_BUDGET    the memory of all model-checker jobs at once (40)
#   RUN_SLOW_BUDGET   of which slow-tier jobs hold at most (the budget less 16)
#   RUN_SLOW_FLOOR    of which slow-tier jobs get even while fast jobs wait
#                     (12, at most the slow budget; mem-pool.sh)
#   RUN_FAST_MEM      a fast job's cap (4)    RUN_FAST_TIMEOUT  (600 s)
#   RUN_SLOW_MEM      a slow job's cap when its entry gives none (16)
#   RUN_SLOW_TIMEOUT  a slow job's timeout when its entry gives none (7200 s)
#   RUN_MEM_SCALE, RUN_TIME_SCALE  multiply every cap, every timeout (1)
#   RUN_KNOWN_NOVERDICT=1  also run the jobs known to give no verdict
#   RUN_MC=0          skip the model-checker jobs (VeriFast iterations)
#   RUN_MC_JOBS=N     at most N of this run's model-checker jobs at once
#   RUN_RETRY=0       no second run of a CPU timeout on a loaded machine (mc_run)
#   RUN_RETRY_LOAD    the load from which a CPU timeout runs once more (the
#                     physical cores), RUN_RETRY_SCALE times the CPU time (2)
#   RUN_RECHECKS      at most that many rechecks of a mutant whose first
#                     violation is another harness assertion (3; mc-verdict.sh)
# Each job's verdict, time and peak memory (resident and virtual, of its
# whole process tree, sampled every second) are appended to
# $ACXX_WORK/logs/model-check-TIER.tsv.
gb_to_mb() { awk -v g="$1" -v s="${2:-1}" 'BEGIN {printf "%d", g * s * 1024}'; }
MC_BUDGET_MB=$(gb_to_mb "${RUN_MEM_BUDGET:-40}")
# The machine's physical cores (mc_run: above that load, CPU time inflates).
MC_CORES=$(lscpu -p=core,socket 2> /dev/null | grep -v '^#' | sort -u | wc -l)
[ "$MC_CORES" -gt 0 ] || MC_CORES=$(nproc)
MC_STATS="$ACXX_WORK/logs/model-check-$TIER.tsv"
[ -f "$MC_STATS" ] || printf 'job\ttier\tverdict\tseconds\tpeak_rss_mb\tpeak_vm_mb\tcap_mb\ttimeout_s\tdate\tdetail\n' > "$MC_STATS"
MC_MEMFILE="$ACXX_HOME/work/model-check-memory"
declare -A SLOW_MEM=() SLOW_TIME=() KNOWN_NOVERDICT=() FAST_MEM=()
# slow NAME/ABI [CAP-GB [TIMEOUT-S]]: a job of the slow tier.
slow() {
  SLOW_MEM[$1]="${2:-${RUN_SLOW_MEM:-16}}"
  SLOW_TIME[$1]="${3:-${RUN_SLOW_TIMEOUT:-7200}}"
}
# known_noverdict NAME/ABI REASON: a slow job that is known not to finish;
# the slow tier reports it as NOVERDICT without running it.
known_noverdict() {
  slow "$1" 40 14400
  KNOWN_NOVERDICT[$1]="$2"
}
# fast_cap NAME/ABI CAP-GB: a fast job that needs more than RUN_FAST_MEM.
fast_cap() { FAST_MEM[$1]="$2"; }
# device_pages NAME: the family NAME (a cpp_equivalence job) also runs, after
# its ILP32 job, as NAME/ILP32-4k with the devices' 4 KB pages.
# RUN_DEVICE_PAGES_EXTRA (environment): more such families, for one run.
declare -A DEVICE_PAGES=()
device_pages() { DEVICE_PAGES[$1]=1; }
# device_abi NAME: the family NAME (a cpp_equivalence job) also runs, after
# its ILP32 job, as NAME/ILP32-abi in the devices' data layout and char
# (DEVICE_ABI_FLAGS; README, "The device ABI").
# RUN_DEVICE_ABI_EXTRA (environment): more such families, for one run.
declare -A DEVICE_ABI=()
device_abi() { DEVICE_ABI[$1]=1; }
# device_esp32 NAME: the family NAME (a cpp_equivalence job) also runs, after
# its ILP32 job, as NAME/ILP32-esp32 in the ESP32 configuration (ESP32_CONFIG
# below: the firmware's platform macros, Kconfig values and heap_caps; the
# harness includes device_esp32.h under CXXV_ESP32_CONFIG and calls
# cxxv_esp32_setup). RUN_DEVICE_ESP32_EXTRA (environment): more, for one run.
declare -A DEVICE_ESP32=()
device_esp32() { DEVICE_ESP32[$1]=1; }
# The devices' ABI for a 32-bit ESBMC job: int64, uint64 and double 8-aligned
# in structs (Clang's -malign-double, passed to its preprocessor-and-front-end
# invocation by -Wp: ESBMC 8.6 forwards -W options; its own memory model
# already lays them out 8-aligned, so sizeof, offsetof and alignof now agree
# with it), plain char unsigned (-funsigned-char: as one word; ESBMC 8.6's
# --funsigned-char does not reach Clang), and the devices' 4 KB pages.
DEVICE_ABI_FLAGS=(-Wp,-malign-double -funsigned-char -DTOIT_HOST_SMALL_PAGES)
source "$ANNOTATED_DIR/model-check-jobs.sh"
for f in ${RUN_DEVICE_PAGES_EXTRA:-}; do DEVICE_PAGES[$f]=1; done
for f in ${RUN_DEVICE_ABI_EXTRA:-}; do DEVICE_ABI[$f]=1; done
for f in ${RUN_DEVICE_ESP32_EXTRA:-}; do DEVICE_ESP32[$f]=1; done

# mc_select NAME: whether this run runs the model-checker job NAME (filter,
# tier); sets its cap MC_CAP_MB and timeout MC_TIMEOUT.
# A job spawned while MUTANT_PASS is slow-mutants (the area files of
# mc-mutants/ that set it, run.sh's loop below) is a job of the slow tier's
# mutant pass: run.sh --slow and run.sh --slow-mutants run it, with the cap
# and timeout of its `slow` entry if it has one, else the fast tier's.
# MC_PASS: the tier of the job mc_select selected (fast, slow,
# slow-mutants).
mc_select() {
  local name="$1"
  [[ -n "$filter" && "$name" != *"$filter"* ]] && return 1
  if [ $LIST = 1 ]; then
    MC_LIST_TIER=fast
    [ -n "${SLOW_MEM[$name]+x}" ] && MC_LIST_TIER=slow
    [ "${MUTANT_PASS:-}" = slow-mutants ] && MC_LIST_TIER=slow-mutants
    [ -n "${KNOWN_NOVERDICT[$name]+x}" ] && MC_LIST_TIER=known-noverdict
    MC_PASS="$MC_LIST_TIER"
    return 0
  fi
  [ "${RUN_MC:-1}" = 0 ] && return 1
  if [ "${MUTANT_PASS:-}" = slow-mutants ]; then
    [ "$TIER" = slow ] || [ "$TIER" = slow-mutants ] || return 1
    MC_PASS=slow-mutants
    if [ -n "${SLOW_MEM[$name]+x}" ]; then
      MC_CAP_MB=$(gb_to_mb "${SLOW_MEM[$name]}" "${RUN_MEM_SCALE:-1}")
      MC_TIMEOUT=$(awk -v t="${SLOW_TIME[$name]}" -v s="${RUN_TIME_SCALE:-1}" 'BEGIN {printf "%d", t * s}')
    else
      MC_CAP_MB=$(gb_to_mb "${FAST_MEM[$name]:-${RUN_FAST_MEM:-4}}" "${RUN_MEM_SCALE:-1}")
      MC_TIMEOUT=$(awk -v t="${RUN_FAST_TIMEOUT:-600}" -v s="${RUN_TIME_SCALE:-1}" 'BEGIN {printf "%d", t * s}')
    fi
    job_expect "$name"
    return 0
  fi
  if [ -n "${SLOW_MEM[$name]+x}" ]; then
    MC_PASS=slow
    [ "$TIER" = slow ] || return 1
    if [ -n "${KNOWN_NOVERDICT[$name]+x}" ] && [ "${RUN_KNOWN_NOVERDICT:-0}" != 1 ]; then
      job_expect "$name"
      printf 'NOVERDICT %-36s known: %s (not run; RUN_KNOWN_NOVERDICT=1 runs it)\n' "$name" "${KNOWN_NOVERDICT[$name]}"
      printf '%s\t%s\t%s\t\t\t\t\t\t%s\t%s\n' "$name" "$TIER" known-noverdict "$(date -Is)" "${KNOWN_NOVERDICT[$name]}" >> "$MC_STATS"
      return 1
    fi
    MC_CAP_MB=$(gb_to_mb "${SLOW_MEM[$name]}" "${RUN_MEM_SCALE:-1}")
    MC_TIMEOUT=$(awk -v t="${SLOW_TIME[$name]}" -v s="${RUN_TIME_SCALE:-1}" 'BEGIN {printf "%d", t * s}')
  else
    [ "$TIER" = fast ] || return 1
    MC_PASS=fast
    MC_CAP_MB=$(gb_to_mb "${FAST_MEM[$name]:-${RUN_FAST_MEM:-4}}" "${RUN_MEM_SCALE:-1}")
    MC_TIMEOUT=$(awk -v t="${RUN_FAST_TIMEOUT:-600}" -v s="${RUN_TIME_SCALE:-1}" 'BEGIN {printf "%d", t * s}')
  fi
  # (A selected job must print its verdict line: spawner.sh.)
  job_expect "$name"
  return 0
}

# The machine-wide memory pool: mem_acquire, mem_release (mem-pool.sh).
source "$ANNOTATED_DIR/mem-pool.sh"

# mc_slot_acquire: with RUN_MC_JOBS=N, at most N of this run's
# model-checker jobs run at once (a machine shared with others: the memory
# budget above is machine-wide, this bounds one run's share of the cores).
# A job holds slot file I locked on fd 5 until mc_run closes it; a job that
# waits for a slot does not count as running (spawn).
# RUN_MC_SLOT_DIR (environment): the directory of the slot files, for runs
# that share one bound (several filtered runs at once, each with its own
# ACXX_WORK); default this run's own.
mc_slot_acquire() {
  [ -n "${RUN_MC_JOBS:-}" ] || return 0
  local i slots="${RUN_MC_SLOT_DIR:-$JOBS}"
  mkdir -p "$slots"
  while :; do
    for ((i = 1; i <= RUN_MC_JOBS; i++)); do
      exec 5>> "$slots/mc-slot-$i"
      if flock -n 5; then
        rm -f "$JOBS/waiting/$BASHPID"
        return 0
      fi
      exec 5>&-
    done
    : > "$JOBS/waiting/$BASHPID"
    sleep 3
  done
}

# mc_sample PID FILE: writes the peak resident and virtual size (kB) of
# PID's process tree to FILE, every second, while PID runs.
mc_sample() {
  local root="$1" out="$2" rss=0 vm=0 all frontier kids r v p load peak_load=0 l
  while [ -e "/proc/$root" ]; do
    # The machine's load (1-minute average, in hundredths): its peak.
    read -r load _ < /proc/loadavg
    l=${load/./}
    l=$((10#$l))
    (( l > peak_load )) && peak_load=$l
    all="$root"
    frontier="$root"
    while kids=$(pgrep -d, -P "$frontier" 2> /dev/null) && [ -n "$kids" ]; do
      all="$all,$kids"
      frontier="$kids"
    done
    read -r r v < <(for p in ${all//,/ }; do cat "/proc/$p/status" 2> /dev/null; done |
      awk '/^VmHWM:/ {r += $2} /^VmPeak:/ {v += $2} END {print r + 0, v + 0}')
    (( r > rss )) && rss=$r
    (( v > vm )) && vm=$v
    echo "$rss $vm $peak_load" > "$out"
    sleep 1
  done
  # The sampler's own CPU time (it and its children), which mc_run's
  # measurement of the job leaves out.
  times > "$out.cpu"
}

# The CPU time (user + system, seconds) of a shell and its waited-for
# children in the output of `times`.
shell_cpu() {
  awk '{ split($1, u, "m"); split($2, s, "m"); t += u[1] * 60 + u[2] + s[1] * 60 + s[2] } END { printf "%.1f", t }' "$1"
}

# The CPU time (user + system, seconds) of the waited-for children in the
# output of `times` (written to a file by the shell itself: a command
# substitution would run it in a fresh subshell, which has no children).
children_cpu() {
  awk 'NR == 2 { split($1, u, "m"); split($2, s, "m"); printf "%.1f", u[1] * 60 + u[2] + s[1] * 60 + s[2] }' "$1"
}

# mc_run_once NAME LOG COMMAND...: runs COMMAND (output to LOG) under the cap
# and the CPU-time timeout mc_select set, and classifies it: MC_VERDICT pass,
# fail or noverdict, MC_REASON, and MC_USAGE (time and peak memory);
# MC_CPU_OUT is 1 when it ran out of CPU time, and MC_LOAD_PEAK the peak
# load (hundredths of the 1-minute average: at the start or sampled while
# it ran). mc_run (below) runs it.
mc_run_once() {
  local name="$1" log="$2"
  shift 2
  local cap_kb=$((MC_CAP_MB * 1024)) peak="$log.peak" start end status pid sampler rss vm
  mc_slot_acquire
  mem_acquire "$MC_CAP_MB" "$name"
  start=$(date +%s%N)
  echo "0 0 0" > "$peak"
  rm -f "$peak.cpu"
  # The timeout is CPU time (ulimit -t: the model checkers are single
  # threaded), so that a loaded machine makes the run slower, mostly; the
  # wall clock only bounds a job that does not get the CPU at all
  # (RUN_WALL_FACTOR times the timeout, 4). Load still inflates CPU time on
  # this machine (two hardware threads per core, lower clocks, shared caches
  # and memory bandwidth): from a job's fastest run, about 1.1 times at a
  # load below 16 (its cores), 1.4 at 16 to 24, 1.6 above 24, and 3 to 4
  # times at worst (README, "Load and the CPU-time cap"); mc_run retries a
  # CPU timeout on a loaded machine once.
  # (The soft CPU limit first: a hard limit below the soft one, unlimited
  # until then, is refused, and the hard limit was never set before
  # 2026-12-10.)
  local wall_limit=$((MC_TIMEOUT * ${RUN_WALL_FACTOR:-4})) load
  load=$(cut -d" " -f1 /proc/loadavg)
  local cpu0 cpu
  times > "$log.times"
  cpu0=$(children_cpu "$log.times")
  ( ulimit -v "$cap_kb"; ulimit -S -t "$MC_TIMEOUT"; ulimit -H -t "$((MC_TIMEOUT + 30))"; exec timeout -k 30 "$wall_limit" "$@" ) > "$log" 2>&1 &
  pid=$!
  # Stopped (run.sh interrupted or killed with TERM): stop the model
  # checker too; it holds memory that would no longer be reserved.
  trap 'kill -TERM "$pid" 2> /dev/null; wait "$pid"; mem_release; exit 143' TERM INT HUP
  mc_sample "$pid" "$peak" &
  sampler=$!
  wait "$pid"
  status=$?
  trap - TERM INT HUP
  wait "$sampler"
  end=$(date +%s%N)
  times > "$log.times"
  # (The sampler, a waited-for child too, left out.)
  cpu=$(awk -v a="$cpu0" -v b="$(children_cpu "$log.times")" -v s="$(shell_cpu "$peak.cpu" 2> /dev/null)" 'BEGIN { printf "%.1f", b - a - s }')
  mem_release
  exec 5>&-
  local peak_load
  read -r rss vm peak_load < "$peak"
  MC_LOAD_PEAK=$((10#${load/./}))
  (( ${peak_load:-0} > MC_LOAD_PEAK )) && MC_LOAD_PEAK=$peak_load
  local peak_text
  peak_text=$(awk -v p="$MC_LOAD_PEAK" 'BEGIN { printf "%.2f", p / 100 }')
  MC_CPU_OUT=0
  local tenths=$(((end - start) / 100000000))
  local secs="$((tenths / 10)).$((tenths % 10))"
  MC_USAGE=$(awk -v s="$secs" -v r="$rss" -v v="$vm" -v c="$MC_CAP_MB" \
    'BEGIN {printf "%s s, peak %.2f GB (virtual %.2f of %.1f GB)", s, r / 1048576, v / 1048576, c / 1024}')
  # MC_CHECK (a command line, split on spaces): when set, the job's own
  # verdict, run after the job (outside the cap and the measurement) with
  # LOG and the exit status appended; its exit status replaces the job's,
  # unless the job timed out. Its output goes to LOG.
  if [ -n "${MC_CHECK:-}" ] && [ $status -ne 124 ] && [ $status -ne 152 ] && ! { [ $status -eq 137 ] && awk -v c="$cpu" -v t="$MC_TIMEOUT" 'BEGIN { exit !(c >= t) }'; } && ! { [ $status -eq 137 ] && (( tenths >= wall_limit * 10 )); }; then
    # shellcheck disable=SC2086
    $MC_CHECK "$log" "$status" >> "$log" 2>&1
    status=$?
  fi
  MC_VERDICT=fail
  if [ $status -eq 0 ]; then
    MC_VERDICT=pass
    MC_REASON=""
  elif [ $status -eq 152 ] || { [ $status -eq 137 ] && awk -v c="$cpu" -v t="$MC_TIMEOUT" 'BEGIN { exit !(c >= t) }'; }; then
    MC_VERDICT=noverdict
    MC_REASON="out of CPU time ($MC_TIMEOUT s, load $load at the start, peak $peak_text)"
    MC_CPU_OUT=1
  elif [ $status -eq 124 ] || { [ $status -eq 137 ] && (( tenths >= wall_limit * 10 )); }; then
    MC_VERDICT=noverdict
    MC_REASON="wall-clock timeout after $wall_limit s (load $load at the start)"
  elif grep -q 'VERIFICATION FAILED' "$log"; then
    MC_REASON="property violated"
  elif (( vm * 100 >= cap_kb * 85 )) || grep -qE 'bad_alloc|[Oo]ut of memory|Memory exhausted|Cannot allocate memory' "$log"; then
    MC_VERDICT=noverdict
    MC_REASON="out of memory (exit $status)"
  elif [ $status -ge 128 ]; then
    MC_VERDICT=noverdict
    MC_REASON="killed by signal $((status - 128))"
  else
    MC_REASON="error (exit $status)"
  fi
  printf '%s\t%s\t%s\t%s\t%d\t%d\t%d\t%d\t%s\t%s\n' "$name" "$TIER" "$MC_VERDICT" "$secs" $((rss / 1024)) $((vm / 1024)) \
    "$MC_CAP_MB" "$MC_TIMEOUT" "$(date -Is)" "load=$load peakload=$peak_text cpu=$cpu${MC_REASON:+; $MC_REASON}" >> "$MC_STATS"
}

# mc_config_row NAME COMMAND...: the job's row of model-check-config.tsv
# (MC_VERDICT its verdict): the configuration the job ran in, from its
# command line (the evidence counts them; device-mc-check.sh requires the
# device runs): word width, page size (src/top.h: 4 KB with 32-bit words and
# TOIT_FREERTOS, or with TOIT_HOST_SMALL_PAGES), platform branches (esp32:
# the firmware's platform macros; freertos: TOIT_FREERTOS alone; ec618: the
# EC618 CBMC jobs, preprocessed by its GCC; host), and the devices' data
# layout and char (abi: the ILP32-abi variants' -Wp,-malign-double).
mc_config_row() {
  local name="$1"
  shift
  local w words=64 pages=32k platform=host abi=
  for w in "$@"; do
    case "$w" in
      --32) words=32 ;;
      -DTOIT_HOST_SMALL_PAGES) pages=4k ;;
      -DTOIT_FREERTOS|-D__FREERTOS__) [ "$platform" = esp32 ] || platform=freertos ;;
      -DESP_PLATFORM) platform=esp32 ;;
      -Wp,-malign-double) abi=_abi ;;
    esac
  done
  # A job whose inputs were preprocessed for a device before the model
  # checker's call (ec618_cbmc) names its platform (MC_PLATFORM).
  [ -n "${MC_PLATFORM:-}" ] && platform="$MC_PLATFORM"
  [ $words = 32 ] && [ $platform != host ] && pages=4k
  printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$MC_VERDICT" "$words" "$pages" "$platform$abi" >> "$JOBS/model-check-config.tsv"
}

# mc_run NAME LOG COMMAND...: mc_run_once; when it ran out of CPU time and
# the machine's load (at the start or while it ran) was at least
# RUN_RETRY_LOAD (default MC_CORES, the physical cores), once more with
# RUN_RETRY_SCALE (2) times the CPU time, with a RETRY line in the output;
# the verdict line of the second run says so, and the first run's log is
# kept as LOG.first. Load inflates CPU time (mc_run_once: up to four times
# for one input), so a CPU timeout on a loaded machine says little about
# the job; a second timeout is a NOVERDICT as before. RUN_RETRY=0: no
# retry.
# Then the job's row of model-check-config.tsv (none for a recheck,
# mc-verdict.sh: no job of its own).
mc_run() {
  local name="$1" log="$2" first
  mc_run_once "$@"
  if [ "$MC_VERDICT" = noverdict ] && [ "$MC_CPU_OUT" = 1 ] && [ "${RUN_RETRY:-1}" != 0 ] &&
      (( MC_LOAD_PEAK >= ${RUN_RETRY_LOAD:-$MC_CORES} * 100 )); then
    first="$MC_REASON ($MC_USAGE)"
    mv "$log" "$log.first"
    local MC_TIMEOUT=$((MC_TIMEOUT * ${RUN_RETRY_SCALE:-2}))
    printf 'RETRY %-40s %s; once more with %d s of CPU time (the first run: %s)\n' "$name" "$first" "$MC_TIMEOUT" "$log.first"
    mc_run_once "$@"
    MC_USAGE="$MC_USAGE; after a RETRY: $first"
  fi
  [ -n "${MC_RECHECK:-}" ] || mc_config_row "$name" "${@:3}"
  # The job's VCC count (ESBMC's "Generated N VCC(s)"), compared at the end
  # of the run with the last run's (vcc_count_notes).
  if [ -z "${MC_RECHECK:-}" ]; then
    local vccs
    vccs=$(sed -n 's/^Generated \([0-9]*\) VCC(s).*/\1/p' "$log" | head -n 1)
    [ -n "$vccs" ] && printf '%s\t%s\n' "$name" "$vccs" >> "$JOBS/vcc-counts.tsv"
  fi
}

# mc_report NAME DETAIL LOG: prints the line for the last mc_run; returns 1
# for a FAIL (the job's failure count), 0 otherwise (a NOVERDICT is counted
# from its line).
mc_report() {
  local name="$1" detail="$2" log="$3"
  case "$MC_VERDICT" in
    pass) printf 'ok    %-40s %s (%s)\n' "$name" "$detail" "$MC_USAGE" ;;
    noverdict) printf 'NOVERDICT %-36s %s (%s), see %s\n' "$name" "$MC_REASON" "$MC_USAGE" "$log" ;;
    *) printf 'FAIL  %-40s %s (%s), see %s\n' "$name" "$MC_REASON" "$MC_USAGE" "$log"; return 1 ;;
  esac
  return 0
}

# mc_expected_violation: how a mutant or a finding decides that ESBMC showed
# its property violated (a first violation of another harness assertion is
# rechecked without it).
source "$ANNOTATED_DIR/mc-verdict.sh"

# --list: a model-checker job records its command line instead of running;
# every other check is skipped, and the functions that start jobs run one
# after the other in this shell's children (their inputs are prepared as
# for a run).
if [ $LIST = 1 ]; then
  mc_run() {
    local name="$1"
    shift 2
    { printf '%s\t%s\t' "$name" "$MC_LIST_TIER"; printf '%q ' "$@"; echo; } >> "$LIST_OUT"
    MC_VERDICT=pass MC_REASON="" MC_USAGE=listed
  }
  # The VeriFast side (for mutation-check.sh): every entry, device entry and
  # mutant of mutant.sh, one line each in $ACXX_WORK/verifast.tsv:
  #   entry TARGET NAME EXPECT FILE
  #   mutant NAME SIDECAR SOURCE PATTERN DEVICE(0|1) FROM TO [FROM TO]...
  # (fields tab-separated; a tab or newline inside a field as \t, \n).
  VF_LIST="$ACXX_WORK/verifast.tsv"
  MC_MUTANT_LIST="$ACXX_WORK/mutants.tsv"
  : > "$VF_LIST"
  : > "$MC_MUTANT_LIST"
  list_fields() {
    local f out=() v
    for f in "$@"; do v="${f//\\/\\\\}"; v="${v//$'\t'/\\t}"; out+=("${v//$'\n'/\\n}"); done
    (IFS=$'\t'; echo "${out[*]}")
  }
  list_record() { list_fields "$@" >> "$VF_LIST"; }
  list_record_mc() { list_fields "$@" >> "$MC_MUTANT_LIST"; }
  list_verifast() {
    case "$1" in
      entry_run) list_record entry "$2" "$3" "$4" "$6" ;;
      ./mutant.sh) shift; list_record mutant "$1" "$2" "$3" "$4" 0 "${@:6}" ;;
      env)
        [ "$2" = MUTANT_DEVICE=1 ] && [ "$3" = ./mutant.sh ] || return 0
        shift 3; list_record mutant "$1" "$2" "$3" "$4" 1 "${@:6}" ;;
      device_entries)
        shift 2
        local prev=-- w args=()
        for w in "$@" --; do
          if [ "$w" = -- ]; then
            [ ${#args[@]} -ge 3 ] && list_record entry ILP32-device "${args[0]}" "${args[1]}" "${args[2]}"
            args=()
          elif [[ "$w" != --* ]]; then
            args+=("$w")
          fi
        done ;;
    esac
  }
  spawn() {
    pids+=("") njobs=$((njobs + 1))
    list_verifast "$@"
    [ "$(type -t "$1")" = function ] || return 0
    case "$1" in render_check|entry_run|finalizer_unlink_code|device_entries|checked_by_jobs) return 0 ;; esac
    ("$@") > /dev/null 2>&1
  }
fi

# 1, 2.
render_check() {
  local f=0
  if ./render.sh --check > "$ACXX_WORK/logs/render.log" 2>&1; then
    printf 'ok    %-40s %s\n' render "$(grep -c '^ok' "$ACXX_WORK/logs/render.log") sidecars match the sources"
    # Its AST dumps (about 1.6 GB) are not read again: nothing else uses
    # render.sh's scratch (the next run dumps anew).
    [ "${RUN_KEEP_SCRATCH:-0}" = 1 ] || rm -rf "$ACXX_WORK/scratch"
  else
    printf 'FAIL  %-40s\n' render
    grep -v '^ok' "$ACXX_WORK/logs/render.log" | head -20
    f=1
  fi
  ./constants-check.sh || f=$((f + 1))
  return $f
}
render_pid=""
if [ -z "$filter" ] && [ "$TIER" = fast ]; then
  spawn render_check
  render_pid="${pids[-1]}" render_job=$((njobs - 1))
fi

# entry NAME EXPECT(pass|fail) EXPECTED-ERROR-REGEX FILE [EXTRA OPTIONS...]
# A generated FILE (*.gen.c) is verified for ILP32 in its 32-bit rendering.
# LP64 now, ILP32 in the second phase.
entry() {
  [ "$TIER" = fast ] || return 0
  [ "$2" = fail ] && echo "$1" >> "$JOBS/negative-names"
  spawn entry_run LP64 "$@"
  defer entry_run ILP32 "$@"
}
entry_run() {
  [ "$TIER" = fast ] || return 0
  local failures=0
  local only="$1"; shift
  local name="$1" expect="$2" pattern="$3" file="$4"; shift 4
  for target in "$only"; do
    local full="$name/$target"
    [[ -n "$filter" && "$full" != *"$filter"* ]] && continue
    job_expect "$full"
    local dir="$ANNOTATED_DIR"
    [[ "$target" = ILP32 && "$file" = *.gen.c ]] && dir="$GEN32"
    local out status start end
    start=$(date +%s%N)
    out=$(cd "$dir" && "$VERIFAST" -c -target "$target" "${OPTS[@]}" "$@" "$file" 2>&1)
    status=$?
    end=$(date +%s%N)
    local verdict=pass
    [ $status -ne 0 ] && verdict=fail
    local first
    first=$(echo "$out" | grep -m1 -E "error|errors found" || true)
    local t
    t=$(printf '%d.%02d s' $(((end - start) / 1000000000)) $((((end - start) / 10000000) % 100)))
    if [ "$verdict" = "$expect" ] && { [ "$expect" = pass ] || echo "$first" | grep -qE "$pattern"; }; then
      printf 'ok    %-40s %s %s: %s\n' "$full" "$verdict" "$t" "$first"
    else
      printf 'FAIL  %-40s %s (expected %s %s): %s\n' "$full" "$verdict" "$expect" "$pattern" "$first"
      failures=$((failures + 1))
    fi
  done
  return $failures
}

# device_entry NAME EXPECT EXPECTED-ERROR-REGEX FILE [EXTRA OPTIONS...]: the
# rendering of a `@device` sidecar (a 32-bit firmware configuration's AST,
# README "The device configuration"), verified for ILP32 only.
device_entry() {
  [ "$TIER" = fast ] || return 0
  [ "$2" = fail ] && echo "$1" >> "$JOBS/negative-names"
  defer entry_run ILP32 "$@"
}

# mutant NAME SIDECAR SOURCE PATTERN "VERIFAST OPTIONS" FROM TO [FROM TO]...
mutant() {
  [ "$QUICK" = 1 ] && return
  [ "$TIER" = fast ] || return
  [[ -n "$filter" && "$1" != *"$filter"* ]] && return
  # The evidence summary (below) counts its verdicts.
  echo "$1" >> "$JOBS/mutant-names"
  defer ./mutant.sh "$@"
}
# device_mutant: as mutant, and the 32-bit verdict also in the device
# configuration (mutant.sh with MUTANT_DEVICE=1; the renderings device_entries
# verifies with the devices' constants and types).
device_mutant() {
  [ "$QUICK" = 1 ] && return
  [ "$TIER" = fast ] || return
  [[ -n "$filter" && "$1" != *"$filter"* ]] && return
  echo "$1" >> "$JOBS/mutant-names"
  defer env MUTANT_DEVICE=1 ./mutant.sh "$@"
}

# The correspondence check's self-tests: a rendered function changed in the
# source only (an off-by-one in a bound; a strict comparison made non-strict) must
# fail as drift.
mutant drift-encoder encoder/message_encoder.render src/messaging.cc DRIFT "" \
  "to > object->length()) return false;" "to > object->length() + 1) return false;"
mutant drift-utf8 utf8/utf_8_to_16.render src/utils.cc DRIFT "" \
  "    if (c < 0x10000) {" "    if (c <= 0x10000) {"

# 3. The renderings.
entry translator-rules      pass "" tests/rules.gen.c -allow_dead_code
# The closure rules' checks (a captured reference is rendered as a copy of
# the value): each change makes the copy differ from the reference and must
# stop the translator. The lambda writes its capture; the enclosing
# function takes a captured variable's address; the statement that creates
# the lambda assigns a captured variable; the template instance keeps a
# copy of the closure.
RULES_CC=verified/cxx/annotated/tests/rules.cc
mutant closure-lambda-writes tests/rules.render $RULES_CC "RENDER:the lambda .* uses the captured base" "" \
  "{ return base; });" "{ return base = 0; });"
mutant closure-address-taken tests/rules.render $RULES_CC "RENDER:the enclosing function uses the captured base" "" \
  "  base = first;\n" "  word* alias = &base;\n  *alias = first;\n"
mutant closure-statement-assigns tests/rules.render $RULES_CC "RENDER:the statement creating .* uses the captured b" "" \
  "word first = retry_once(1, [&]() -> word" "word first = retry_once(b = 1, [&]() -> word"
mutant closure-escapes tests/rules.render $RULES_CC "RENDER:closure parameter produce is used other than called" "" \
  "static word retry_once(word n, F produce) {\n  word result = produce();" \
  "static word retry_once(word n, F produce) {\n  F copy = produce;\n  word result = copy();" \
  "SIDECAR::use_lambdas#1@@  word result = produce();" "  F copy = produce;\n  word result = copy();" \
  "SIDECAR::use_lambdas#2@@  word result = produce();" "  F copy = produce;\n  word result = copy();"
# The modular shift by a run-time count (wave 9) leaves the count to
# VeriFast: a count one too large must be rejected.
mutant shift-bits-count tests/rules.render $RULES_CC "Shifting by an amount" "-allow_dead_code" \
  "static_cast<uint64>(x) << bits);" "static_cast<uint64>(x) << (bits + 1));"
entry model                 pass "" model/objects.gen.c
mutant program-class-id-slot model/objects.render src/program.h "Cannot prove" "" \
  "return _builtin_class_ids[index];" "return _builtin_class_ids[0];"
mutant program-heap-end model/objects.render src/process.h "Cannot prove" "" \
  "address - start < program_heap_size_" "address - start <= program_heap_size_"
mutant program-heap-before-start model/objects.render src/process.h "underflow|Cannot prove" "" \
  "address >= start && address - start" "address - start"
mutant program-heap-pages model/objects.render src/flash_allocation.h "Cannot prove" "" \
  "size_in_pages_ << FLASH_PAGE_SIZE_LOG2" "size_in_pages_ * 2048"
mutant program-heap-empty model/objects.render src/process.cc "Cannot prove" "" \
  "program ? program->size_no_assets() : 0" "program ? program->size_no_assets() : 1"
mutant byte-array-external-length model/objects.render src/objects.h "Cannot prove.*o_len" "" \
  "return -1 - static_cast<word>(UINTPTR_MAX - bits);" "return -static_cast<word>(UINTPTR_MAX - bits);"
entry gc-mark-roots         pass "" heap/mark_roots.gen.c
mutant gc-mark-roots-capacity heap/mark_roots.render src/third_party/dartino/mark_sweep.h 'Cannot prove|No matching' "" \
  'if (next_ < limit_)' 'if (next_ <= limit_)'
mutant gc-mark-roots-first-visit heap/mark_roots.render src/third_party/dartino/mark_sweep.h 'Cannot prove|No matching' "" \
  'if (!GcMetadata::mark_grey_if_not_marked(heap_object))' 'if (GcMetadata::mark_grey_if_not_marked(heap_object))'
mutant gc-mark-roots-stack-start heap/mark_roots.render src/objects.cc 'Cannot prove|No matching' "" \
  'Object** roots = slots + top;' 'Object** roots = slots;'
mutant gc-mark-roots-bytecode-end heap/mark_roots.render src/objects.cc 'Cannot prove|No matching' "" \
  'if (value >= bytecodes_from && value < bytecodes_to) continue;' 'if (value >= bytecodes_from && value <= bytecodes_to) continue;'
mutant gc-mark-roots-object-size heap/mark_roots.render src/third_party/dartino/object_memory_mark_sweep.cc 'Cannot prove|No matching' "" \
  'GcMetadata::mark_all(object, object->size(program_));' 'GcMetadata::mark_all(object, WORD_SIZE);'
mutant gc-mark-roots-overflow heap/mark_roots.render src/third_party/dartino/mark_sweep.h 'Cannot prove|No matching' "" \
  'overflowed_ = true;' 'overflowed_ = false;'

entry gc-scavenge-chunk pass "" heap/scavenge_chunk.gen.c
mutant gc-scavenge-chunk-position heap/scavenge_chunk.render src/third_party/dartino/object_memory_copying.cc 'Cannot prove|cursor' "" \
  "chunk->set_scavenge_pointer(current);" "chunk->set_scavenge_pointer(start);"
mutant gc-scavenge-chunk-size heap/scavenge_chunk.render src/third_party/dartino/object_memory_copying.cc 'No matching|Cannot prove|overflow' "" \
  "current += object->size(program);" "current += WORD_SIZE;"
entry gc-scavenge-drain pass "" heap/scavenge_drain.gen.c
mutant gc-scavenge-drain-young heap/scavenge_drain.render src/third_party/dartino/two_space_heap.h 'Cannot prove|invariant' "" \
  "bool young_work = to_.complete_scavenge(this);" "bool young_work = false;"
mutant gc-scavenge-drain-last-chunk heap/scavenge_drain.render src/third_party/dartino/object_memory_copying.cc 'Cannot prove|invariant' "" \
  "if (scan_copied_chunk(program_, visitor, chunk)) found_work = true;" "found_work = scan_copied_chunk(program_, visitor, chunk);"
mutant gc-scavenge-drain-dummy-card heap/scavenge_drain.render src/third_party/dartino/object_memory_copying.cc 'record_|Cannot prove' "" \
  "visitor->set_record_to_dummy_address();" ""
mutant gc-scavenge-drain-old heap/scavenge_drain.render src/third_party/dartino/two_space_heap.h 'Cannot prove|invariant' "" \
  "work_found = young_work || old_work;" "work_found = young_work;"
mutant gc-scavenge-drain-detach heap/scavenge_drain.render src/third_party/dartino/object_memory_mark_sweep.cc 'tracking|promoted_track_|Cannot prove head.* == null_pointer' "" \
  "bool OldSpace::complete_scavenge(@@  promoted_track_ = null;" ""
mutant gc-scavenge-drain-card heap/scavenge_drain.render src/third_party/dartino/object_memory_mark_sweep.cc 'record_|card' "" \
  "static bool scan_promoted_track(@@    visitor->set_record_new_space_pointers(GcMetadata::remembered_set_for(object));" ""
mutant gc-scavenge-drain-links heap/scavenge_drain.render src/third_party/dartino/object_memory_mark_sweep.cc 'tracks|decreases|Cannot prove' "" \
  "bool OldSpace::complete_scavenge(@@    promoted = promoted->next();" "    promoted = null;"
entry gc-scavenge-roots pass "" heap/scavenge_roots.gen.c
mutant gc-scavenge-roots-allocate-charge heap/scavenge_roots.render src/third_party/dartino/object_memory.cc 'charged_bytes' "" \
  "allocated_ += size;" ""
mutant gc-scavenge-roots-allocate-refund heap/scavenge_roots.render src/third_party/dartino/object_memory.cc 'released_pages' "" \
  "OS::free_pages(memory, size);" ""
mutant gc-scavenge-roots-allocate-map heap/scavenge_roots.render src/third_party/dartino/object_memory.cc 'chunk_tables' "" \
  "GcMetadata::map_metadata_for_chunk(chunk);" ""
mutant gc-scavenge-roots-free-charge heap/scavenge_roots.render src/third_party/dartino/object_memory.cc 'debited_bytes' "" \
  "allocated_ -= chunk->size();" ""
mutant gc-scavenge-roots-free-order heap/scavenge_roots.render src/third_party/dartino/object_memory.cc 'debited_bytes' "" \
  "allocated_ -= chunk->size();\n  delete chunk;" "delete chunk;\n  allocated_ -= chunk->size();"
mutant gc-scavenge-roots-teardown-unlink heap/scavenge_roots.render src/third_party/dartino/object_memory.cc 'detached_chunk_links' "" \
  "chunk_list_.unlink(it);" ""
mutant gc-scavenge-roots-teardown-release heap/scavenge_roots.render src/third_party/dartino/object_memory.cc 'Cannot prove|leak' "" \
  "ObjectMemory::free_chunk(it);" ""
mutant gc-scavenge-roots-teardown-window heap/scavenge_roots.render src/third_party/dartino/object_memory.cc 'SemiSpace_limit_' "" \
  "void Space::free_all_chunks()@@  top_ = limit_ = 0;" "  top_ = 0;"
mutant gc-scavenge-roots-retire-type heap/scavenge_roots.render src/third_party/dartino/object_memory.cc 'Cannot prove|No matching' "" \
  "GcMetadata::mark_pages_for_chunk(this, UNKNOWN_SPACE_PAGE);" "GcMetadata::mark_pages_for_chunk(this, NEW_SPACE_PAGE);"
mutant gc-scavenge-roots-retire-size heap/scavenge_roots.render src/third_party/dartino/object_memory.cc 'reserved_pages|Cannot prove' "" \
  "OS::free_pages(reinterpret_cast<void*>(start_), size());" "OS::free_pages(reinterpret_cast<void*>(start_), 0);"
mutant gc-scavenge-roots-chunk-cursor heap/scavenge_roots.render src/third_party/dartino/object_memory.cc 'Cannot prove' "" \
  "scavenge_pointer_(start_)" "scavenge_pointer_(end_)"
mutant gc-scavenge-roots-chunk-range heap/scavenge_roots.render src/third_party/dartino/object_memory.cc 'invalid_chunk_abort|Cannot prove' "" \
  "if (!GcMetadata::contains_chunk(reinterpret_cast<void*>(start), size))" "if (GcMetadata::contains_chunk(reinterpret_cast<void*>(start), size))"
# The hosts' check of the start alone (before branch proofs/review-mainline):
# a run that ends past the metadata range would be admitted.
mutant gc-scavenge-roots-chunk-start-only heap/scavenge_roots.render src/third_party/dartino/object_memory.cc 'invalid_chunk_abort|Cannot prove' "" \
  "if (!GcMetadata::contains_chunk(reinterpret_cast<void*>(start), size))" "if (!GcMetadata::in_metadata_range(start))"
mutant gc-scavenge-roots-used heap/scavenge_roots.render src/third_party/dartino/object_memory_copying.cc 'Cannot prove' "" \
  "return (top() - chunk_list_.last()->start());" "return top();"
mutant gc-scavenge-roots-remove-owner heap/scavenge_roots.render src/third_party/dartino/object_memory.h 'owner_|classified_pages|Cannot prove' "" \
  "if (chunk) chunk->set_owner(nullptr);" ""
mutant gc-scavenge-roots-survivor-owner heap/scavenge_roots.render src/third_party/dartino/object_memory.h 'Cannot prove' "" \
  "chunk->owner_ = this;" "chunk->owner_ = &source;"
mutant gc-scavenge-roots-survivor-window heap/scavenge_roots.render src/third_party/dartino/object_memory.h 'Cannot prove' "" \
  "top_ = source.top_;" "top_ = source.limit_;"
mutant gc-scavenge-roots-chunk-link heap/scavenge_roots.render src/third_party/dartino/object_memory_copying.cc 'No matching.*single_chunk' "" \
  "void SemiSpace::append(@@  chunk_list_.append(chunk);" ""
mutant gc-scavenge-roots-space-type heap/scavenge_roots.render src/third_party/dartino/object_memory_copying.cc 'Cannot prove' "" \
  "page_type_(page_type)" "page_type_(UNKNOWN_SPACE_PAGE)"
mutant gc-scavenge-roots-mark-extent heap/scavenge_roots.render src/third_party/dartino/gc_metadata.h 'Cannot prove|No matching' "" \
  "uword size = chunk->size() >> MARK_BITS_SHIFT;" "uword size = chunk->size() >> (MARK_BITS_SHIFT + 1);"
mutant gc-scavenge-roots-page-index heap/scavenge_roots.render src/third_party/dartino/gc_metadata.h 'Cannot prove|No matching|overflow' "" \
  "page_type_bytes_ + (index >> TOIT_PAGE_SIZE_LOG2)" "page_type_bytes_ + (size >> TOIT_PAGE_SIZE_LOG2)"
mutant gc-scavenge-roots-overflow-scale heap/scavenge_roots.render src/third_party/dartino/gc_metadata.h 'Cannot prove' "" \
  "((address >> CARD_SIZE_IN_BITS_LOG_2) +" "((address >> CARD_SIZE_LOG_2) +"
mutant gc-scavenge-roots-owner-store heap/scavenge_roots.render src/third_party/dartino/object_memory.cc 'Cannot prove|No matching' "" \
  "owner_ = value;" "owner_ = null;"
mutant gc-scavenge-roots-overflow-init heap/scavenge_roots.render src/third_party/dartino/object_memory.cc 'Cannot prove' "" \
  "GcMetadata::initialize_overflow_bits_for_chunk(this);" ""
mutant gc-scavenge-roots-remembered-value heap/scavenge_roots.render src/third_party/dartino/gc_metadata.h 'Cannot prove' "" \
  "memset(from, GcMetadata::NO_NEW_SPACE_POINTERS, to - from);" "memset(from, GcMetadata::NEW_SPACE_POINTERS, to - from);"
mutant gc-scavenge-roots-remembered-live heap/scavenge_roots.render src/third_party/dartino/gc_metadata.h 'remembered_slice|No matching|Cannot prove' "" \
  'static void initialize_remembered_set_for_chunk@@start = only_above;' 'start = chunk->start();'
mutant gc-scavenge-roots-source-size heap/scavenge_roots.render src/third_party/dartino/two_space_heap.h 'Cannot prove.*size|Cannot prove.*(fe|fs)' "" \
  "from_size_(heap->new_space()->single_chunk_size())" "from_size_(to_chunk->size())"
mutant gc-scavenge-roots-window-start heap/scavenge_roots.render src/third_party/dartino/object_memory_copying.cc 'Cannot prove|No matching' "" \
  "update_base_and_limit(chunk, chunk->start());" "update_base_and_limit(chunk, chunk->end());"
mutant gc-scavenge-roots-stale-promotion heap/scavenge_roots.render src/third_party/dartino/two_space_heap.cc 'No matching.*copied_header\(original' "" \
  "*p = moved_object;" "*p = old_object;"
mutant gc-scavenge-roots-source-tag heap/scavenge_roots.render src/third_party/dartino/two_space_heap.h 'Cannot prove' "" \
  "if (is_smi(object)) return false;" ""
mutant gc-scavenge-roots-end heap/scavenge_roots.render src/third_party/dartino/two_space_heap.h 'Cannot prove' "" \
  " - to_start_ < to_size_;" " - to_start_ <= to_size_;"
mutant gc-scavenge-roots-skip heap/scavenge_roots.render src/third_party/dartino/two_space_heap.cc 'Cannot prove|No matching' "" \
  "scavenge_root(p);" ""
mutant gc-scavenge-roots-header-tag heap/scavenge_roots.render src/objects.h 'Cannot prove' "" \
  "return is_heap_object(_at(HEADER_OFFSET));" "return !is_heap_object(_at(HEADER_OFFSET));"
mutant gc-scavenge-roots-forwarded-card heap/scavenge_roots.render src/third_party/dartino/two_space_heap.cc 'Cannot prove' "" \
  "if (in_to_space(destination)) *record_" "if (!in_to_space(destination)) *record_"
mutant gc-scavenge-roots-promotion-request heap/scavenge_roots.render src/third_party/dartino/two_space_heap.cc 'Cannot prove' "" \
  "trigger_old_space_gc_ = true;" "trigger_old_space_gc_ = false;"
entry gc-scavenge-clone pass "" heap/scavenge_clone.gen.c
mutant gc-scavenge-clone-short heap/scavenge_clone.render src/third_party/dartino/two_space_heap.cc 'Cannot prove.*(object_size|result).*1' "" \
  "SOURCE::reinterpret_cast<void*>(original->_raw()), object_size);" "reinterpret_cast<void*>(original->_raw()), object_size - 1);" \
  "SIDECAR::type=HeapObject*(Program*,HeapObject*,toit::OldSpace*)@@reinterpret_cast<void*>(original->_raw()), object_size);" "reinterpret_cast<void*>(original->_raw()), object_size - 1);" \
  "SIDECAR::type=HeapObject*(Program*,HeapObject*,toit::SemiSpace*)@@reinterpret_cast<void*>(original->_raw()), object_size);" "reinterpret_cast<void*>(original->_raw()), object_size - 1);"
mutant gc-scavenge-clone-request heap/scavenge_clone.render src/third_party/dartino/two_space_heap.cc 'Cannot prove|No matching' "" \
  "SOURCE::to->allocate(object_size);" "to->allocate(object_size - WORD_SIZE);" \
  "SIDECAR::type=HeapObject*(Program*,HeapObject*,toit::OldSpace*)@@to->allocate(object_size);" "to->allocate(object_size - WORD_SIZE);" \
  "SIDECAR::type=HeapObject*(Program*,HeapObject*,toit::SemiSpace*)@@to->allocate(object_size);" "to->allocate(object_size - WORD_SIZE);"
mutant gc-scavenge-clone-forward heap/scavenge_clone.render src/third_party/dartino/two_space_heap.cc 'Cannot prove original == target' "" \
  "SOURCE::original->set_forwarding_address(target);" "original->set_forwarding_address(original);" \
  "SIDECAR::type=HeapObject*(Program*,HeapObject*,toit::OldSpace*)@@original->set_forwarding_address(target);" "original->set_forwarding_address(original);" \
  "SIDECAR::type=HeapObject*(Program*,HeapObject*,toit::SemiSpace*)@@original->set_forwarding_address(target);" "original->set_forwarding_address(original);"
entry scheduler-ready-dispatch pass "" heap/scheduler_ready.gen.c
mutant scheduler-ready-dispatch-count heap/scheduler_ready.render src/scheduler.cc 'Cannot prove.*length' "" \
  "Process* process = ready_queue_[i].remove_first();\n    ready_count_--;" "Process* process = ready_queue_[i].remove_first();\n    ready_count_ -= 0;"
entry scheduler-gc-workers pass "" heap/scheduler_workers.gen.c
mutant scheduler-gc-workers-count heap/scheduler_workers.render src/scheduler.cc 'Cannot prove.*count' "" \
  "running_process->signal(Process::PREEMPT);\n      count++;" "running_process->signal(Process::PREEMPT);\n      count--;"
mutant scheduler-gc-workers-wrong-ack heap/scheduler_workers.render src/scheduler.cc 'Cannot prove|No matching heap chunks: notifications' "" \
  "if (worker->take_gc_preemption_request() && gc_waiting_for_preemption_ > 0)" "if (!worker->take_gc_preemption_request() && gc_waiting_for_preemption_ > 0)"
# The calling thread's own process is asked to stop (#3460 missing).
mutant scheduler-gc-workers-self heap/scheduler_workers.render src/scheduler.h 'Cannot prove' "" \
  "running != requester && this != current;" "running != requester;"
entry scheduler-gc-targets pass "" heap/scheduler_targets.gen.c
mutant scheduler-gc-targets-scan heap/scheduler_targets.render src/scheduler.cc 'No matching heap chunks: scans' "" \
  "scan_gc_target(target, try_hard);" "scan_gc_target(target, !try_hard);"
mutant scheduler-gc-targets-resume heap/scheduler_targets.render src/scheduler.cc 'Cannot prove|No matching heap chunks: calls' "" \
  "if (target->state() != Process::SUSPENDED_AWAITING_GC)" "if (target->state() == Process::SUSPENDED_AWAITING_GC)"
mutant scheduler-gc-targets-invert-claim heap/scheduler_targets.render src/scheduler.cc 'Cannot prove append.*selected|No matching heap chunks: detached' "" \
  "if (claim_gc_target(locker, target, cross_owner))" "if (!claim_gc_target(locker, target, cross_owner))"
mutant scheduler-gc-targets-owner heap/scheduler_targets.render src/scheduler.cc 'No matching heap chunks: checks' "" \
  "if (claim_gc_target(locker, target, cross_owner))" "if (claim_gc_target(locker, target, !cross_owner))"
entry gc-process-root-lists pass "" heap/process_roots.gen.c
mutant gc-process-root-lists-count heap/process_roots.render src/heap.cc 'No matching heap chunks: visits' "" \
  "callback->do_roots(root->slot(), 1);" "callback->do_roots(root->slot(), 0);"
mutant gc-process-root-lists-slot heap/process_roots.render src/heap.cc 'No matching heap chunks: visits' "" \
  "callback->do_roots(global_variables_, program()->global_variables.length());" "callback->do_roots(reinterpret_cast<Object**>(&task_), program()->global_variables.length());"
entry gc-mark-process       pass "" heap/mark_process.gen.c
mutant gc-mark-process-deferred heap/mark_process.render src/third_party/dartino/object_memory_mark_sweep.cc 'Cannot prove|No matching' "" \
  'while (!is_empty() || is_overflowed())' 'while (!is_empty())'
mutant gc-mark-process-old-space heap/mark_process.render src/third_party/dartino/object_memory_mark_sweep.cc 'Cannot prove|No matching' "" \
  'old_space->iterate_overflowed_objects(visitor, this);' 'new_space->iterate_overflowed_objects(visitor, this);'
mutant gc-mark-process-no-clear heap/mark_process.render src/third_party/dartino/object_memory_mark_sweep.cc 'Cannot prove|No matching|decreases' "" \
  '      clear_overflow();' ''
entry gc-overflow-card      pass "" heap/overflow_card.gen.c
mutant gc-overflow-card-ignore-grey heap/overflow_card.render src/third_party/dartino/object_memory.cc 'Cannot prove|No matching' "" \
  'if (GcMetadata::is_grey(object)) {' 'if (!GcMetadata::is_grey(object)) {'
mutant gc-overflow-card-mark-size heap/overflow_card.render src/third_party/dartino/object_memory.cc 'Cannot prove|No matching' "" \
  'GcMetadata::mark_all(object, object->size(program));' 'GcMetadata::mark_all(object, WORD_SIZE);'
entry gc-compaction-object-move pass "" heap/object_move.gen.c -prover z3v4.5
mutant gc-compaction-object-move-header heap/object_move.render src/third_party/dartino/object_memory_mark_sweep.cc 'Cannot prove|No matching' "-prover z3v4.5" \
  '*reinterpret_cast<uword*>(dest) = t0;' '*reinterpret_cast<uword*>(dest) = 0;'
mutant gc-compaction-object-move-tail heap/object_move.render src/third_party/dartino/object_memory_mark_sweep.cc 'Cannot prove|No matching' "-prover z3v4.5" \
  '*reinterpret_cast<uword*>(dest) = *reinterpret_cast<uword*>(source);' '*reinterpret_cast<uword*>(dest) = t0;'
entry gc-compaction-root-walk pass "" heap/fix_roots.gen.c
mutant gc-compaction-root-walk-store heap/fix_roots.render src/third_party/dartino/object_memory_mark_sweep.cc 'Cannot prove|No matching' "" \
  '*current = HeapObject::from_address(destination);' '*current = object;'
entry gc-stack-relocate     pass "" heap/stack_relocate.gen.c
# Its mutants (mutation-check.sh): the bytecode range's end included (a
# bytecode pointer handed to the copying visitor), the walk started at the
# stack's bottom instead of its top.
mutant gc-stack-relocate-bytecode-end heap/stack_relocate.render src/objects.cc 'Cannot prove|No matching' "" \
  'if (value >= bytecodes_from && value < bytecodes_to) continue;' 'if (value >= bytecodes_from && value <= bytecodes_to) continue;'
mutant gc-stack-relocate-stack-start heap/stack_relocate.render src/objects.cc 'Cannot prove|No matching' "" \
  'Object** roots = slots + top;' 'Object** roots = slots;'
entry gc-stack-fill         pass "" heap/stack_fill.gen.c
mutant gc-stack-fill-header heap/stack_fill.render src/utils.h 'Cannot prove|No matching' "" \
  'data[i] = value;' 'data[i] = 0;'
entry gc-bitmap-fill        pass "" heap/mark_bits.gen.c
mutant gc-bitmap-fill-value heap/mark_bits.render src/utils.h 'Cannot prove|No matching' "" \
  'data[i] = value;' 'data[i] = 0;'
entry free-list-search      pass "" heap/free_list.gen.c
mutant free-list-search-clear heap/free_list.render src/third_party/dartino/object_memory.h 'Cannot prove|No matching' "" \
  'void clear()@@for (int i = 0; i < NUMBER_OF_BUCKETS; i++)' 'for (int i = 0; i < NUMBER_OF_BUCKETS - 1; i++)'
mutant free-list-search-highest heap/free_list.render src/third_party/dartino/object_memory.h 'Cannot prove|No matching' "" \
  'int i = NUMBER_OF_BUCKETS - 1; i >= smallest_bucket' 'int i = NUMBER_OF_BUCKETS - 2; i >= smallest_bucket'
mutant free-list-search-flush-trim heap/free_list.render src/third_party/dartino/object_memory_mark_sweep.cc 'track_end|Cannot prove|No matching' "" \
  "void OldSpace::flush(@@      promoted_track_->set_end(top_);" "      promoted_track_->set_end(limit_);"
mutant free-list-search-unlink heap/free_list.render src/third_party/dartino/object_memory.h 'Cannot prove|No matching' "" \
  'previous->set_next_region(current->next_region());' 'previous->set_next_region(null);'
mutant free-list-search-track-size heap/free_list.render src/third_party/dartino/object_memory_mark_sweep.cc 'Cannot prove|No matching' "" \
  'tracking_allocations_ ? size + PromotedTrack::header_size() : size' 'size'
mutant free-list-search-flush-charge heap/free_list.render src/third_party/dartino/object_memory_mark_sweep.cc 'Cannot prove' "" \
  'used_ -= free_size;' 'used_ -= 0;'
mutant free-list-search-insert heap/free_list.render src/third_party/dartino/object_memory.h 'Cannot prove|No matching' "" \
  'result->set_next_region(buckets_[bucket]);' 'result->set_next_region(null);'

entry semispace             pass "" heap/semispace.gen.c -prover z3v4.5
entry card-barrier pass "" heap/remembered_card.gen.c -prover z3v4.5
mutant card-barrier-mark heap/remembered_card.render src/third_party/dartino/gc_metadata.h 'Cannot prove|No matching' "-prover z3v4.5" \
  '*reinterpret_cast<uint8*>(mark_byte) = NEW_SPACE_POINTERS;' '*reinterpret_cast<uint8*>(mark_byte) = NO_NEW_SPACE_POINTERS;'
mutant card-barrier-read heap/remembered_card.render src/third_party/dartino/gc_metadata.h 'Cannot prove' "-prover z3v4.5" \
  'return *reinterpret_cast<uint8*>(address) != NO_NEW_SPACE_POINTERS;' 'return *reinterpret_cast<uint8*>(address) == NO_NEW_SPACE_POINTERS;'
entry young-allocation      pass "" heap/young_allocation.gen.c -prover z3v4.5
mutant young-allocation-size heap/young_allocation.render src/heap.h 'No matching heap chunks|Cannot prove' "-prover z3v4.5" \
  'return two_space_heap_.allocate(byte_size);' 'return two_space_heap_.allocate(WORD_SIZE);'
mutant young-allocation-retry-charge heap/young_allocation.render src/third_party/dartino/two_space_heap.cc 'No matching heap chunks: record_request' "-prover z3v4.5" \
  'record_direct_old_allocation(result, size);' 'record_direct_old_allocation(result, WORD_SIZE);'
mutant young-allocation-retry-no-mark heap/young_allocation.render src/third_party/dartino/two_space_heap.cc 'No matching|Cannot prove' "-prover z3v4.5" \
  'GcMetadata::insert_into_remembered_set(address);' ''
mutant young-allocation-retry-no-charge heap/young_allocation.render src/third_party/dartino/two_space_heap.cc 'charged' "-prover z3v4.5" \
  'total_bytes_allocated_.fetch_add(size, std::memory_order_relaxed);' ''
mutant young-allocation-retry-order heap/young_allocation.render src/third_party/dartino/two_space_heap.cc 'RENDER:unsupported atomic fetch_add' "" \
  'total_bytes_allocated_.fetch_add(size, std::memory_order_relaxed);' 'total_bytes_allocated_.fetch_add(size, std::memory_order_release);'
mutant semispace-starts-bias heap/semispace.render src/third_party/dartino/gc_metadata.h 'No matching heap chunks' "-prover z3v4.5" \
  "singleton_.starts_bias_);" "singleton_.remembered_set_bias_);"
mutant semispace-range-end heap/semispace.render src/third_party/dartino/gc_metadata.h 'Cannot prove' "-prover z3v4.5" \
  "address <= lowest + singleton_.heap_extent_" "address < lowest + singleton_.heap_extent_"
mutant semispace-old-chunk-order heap/semispace.render src/third_party/dartino/object_memory_mark_sweep.cc 'promotion_metadata|No matching heap chunks' "-prover z3v4.5" \
  'append(chunk);\n    use_whole_chunk(chunk);' 'use_whole_chunk(chunk);\n    append(chunk);'
mutant semispace-free-region-request heap/semispace.render src/third_party/dartino/object_memory_mark_sweep.cc 'No matching heap chunks|Cannot prove' "-prover z3v4.5" \
  'return allocate_in_free_region(region, size);' 'return allocate_in_free_region(region, WORD_SIZE);'
mutant semispace-free-region-charge heap/semispace.render src/third_party/dartino/object_memory_mark_sweep.cc 'Cannot prove|No matching' "-prover z3v4.5" \
  'used_ += region->size();' 'used_ += size;'
mutant semispace-free-region-limit heap/semispace.render src/third_party/dartino/object_memory_mark_sweep.cc 'Cannot prove|No matching' "-prover z3v4.5" \
  'limit_ = top_ + region->size();' 'limit_ = top_ + size;'
mutant semispace-old-exact-fit heap/semispace.render src/third_party/dartino/object_memory_mark_sweep.cc 'old_sources|Cannot prove|No matching' "-prover z3v4.5" \
    'if (limit_ - top_ >= static_cast<uword>(size))' 'if (limit_ - top_ > static_cast<uword>(size))'
mutant semispace-old-start-byte heap/semispace.render src/third_party/dartino/gc_metadata.h 'Cannot prove' "-prover z3v4.5" \
    'static_cast<uint8>(address % 256)' 'static_cast<uint8>(address % 128)'
mutant semispace-sentinel-room heap/semispace.render src/third_party/dartino/object_memory.h "overflow|Cannot prove|No matching" "-prover z3v4.5" \
  "if (limit_ - top_ <= size)" "if (limit_ - top_ < size)"
mutant boxed-integer-value model/objects.render src/objects.h "Cannot prove|No matching heap chunks" "" \
  "_int64_at_put(VALUE_OFFSET, value);" "_int64_at_put(VALUE_OFFSET, 0);"
mutant semispace-failure-sentinel heap/semispace.render src/third_party/dartino/object_memory_copying.cc "No matching heap chunks|Cannot prove" "-prover z3v4.5" \
  "uword SemiSpace::allocate(uword size)@@    flush();" ""
mutant semispace-card-count heap/semispace.render src/third_party/dartino/gc_metadata.h "No matching heap chunks|Cannot prove|overflow" "-prover z3v4.5" \
  "memset(from, NO_OBJECT_START, cards);" "memset(from, NO_OBJECT_START, cards + 1);"
mutant semispace-install-sentinel heap/semispace.render src/third_party/dartino/object_memory_copying.cc "Cannot prove|No matching heap chunks" "-prover z3v4.5" \
  "void SemiSpace::update_base_and_limit(Chunk* chunk, uword top)@@  write_sentinel_at(top_);" ""
mutant semispace-old-chunk-limit heap/semispace.render src/third_party/dartino/object_memory_mark_sweep.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "limit_ = top_ + chunk->size() - WORD_SIZE;" "limit_ = top_ + chunk->size();"
mutant semispace-old-chunk-track heap/semispace.render src/third_party/dartino/object_memory_mark_sweep.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "void OldSpace::use_whole_chunk(Chunk* chunk)@@    top_ += PromotedTrack::header_size();" ""
# Check the shared arithmetic definitions against each target's imported
# contracts, then compare the deployed C++ functions with those definitions.
spawn entry_run LP64 smi-contract pass "" model/smi.c -I "$ANNOTATED_DIR/model" -prover z3v4.5
defer entry_run ILP32 smi-contract pass "" model/smi.c -I "$GEN32/model" -prover z3v4.5
# abi_tag ABI BITS: the part of a job's work and log names that tells its
# variants apart: BITS, and an ABI's variant suffix (ILP32-4k: 32-4k).
abi_tag() {
  if [[ "$1" == *-* ]]; then echo "$2-${1#*-}"; else echo "$2"; fi
}
# The ESP32 configuration of a model-checker job (the variants ILP32-esp32;
# ../harness/device_esp32.h): the firmware's platform macros (src/top.h:
# TOIT_ESP32, TOIT_FREERTOS, 32-bit words, 4 KB pages), the firmware
# configuration's Kconfig values and ESP-IDF headers of ../harness/esp32
# (device-check.sh checks them against each device configuration), and the
# capability bits as ESP-IDF defines them. The other variants: ILP32-4k
# (-DTOIT_HOST_SMALL_PAGES: the devices' word width and page size, the
# hosts' branches), ILP32 and LP64 (the hosts').
ESP32_INC="$ACXX_WORK/esp32-config"
mkdir -p "$ESP32_INC"
awk '/^#define MALLOC_CAP_[A-Z0-9_]+ / { print; n++ } END { if (n < 4) exit 1 }' \
  "$REPO_ROOT/third_party/esp-idf/components/heap/include/esp_heap_caps.h" > "$ESP32_INC/heap_caps_bits.inc.$$" &&
  mv "$ESP32_INC/heap_caps_bits.inc.$$" "$ESP32_INC/heap_caps_bits.inc"
awk '/^#define ESP_(OK|FAIL|ERR_[A-Z0-9_]+) +(-?[0-9]+|0x[0-9a-fA-F]+)/ { print $1, $2, $3; n++ } END { if (n < 2) exit 1 }' \
  "$REPO_ROOT/third_party/esp-idf/components/esp_common/include/esp_err.h" > "$ESP32_INC/esp_err_codes.inc.$$" &&
  mv "$ESP32_INC/esp_err_codes.inc.$$" "$ESP32_INC/esp_err_codes.inc"
ESP32_CONFIG=(-DESP_PLATFORM -DESP32 -D__FREERTOS__ -DCXXV_ESP32_CONFIG "-I$ANNOTATED_DIR/../harness/esp32" "-I$ESP32_INC")
# filtered_out JOB ABI: whether FILTER excludes the job JOB/ABI and, for a
# device_pages family's ILP32 job, its ILP32-4k variant too (for the
# wrappers that prepare a job's inputs before cpp_equivalence).
filtered_out() {
  [ -z "$filter" ] && return 1
  [[ "$1/$2" == *"$filter"* ]] && return 1
  [[ "$2" = ILP32 && -n "${DEVICE_PAGES[$1]+x}" && "$1/ILP32-4k" == *"$filter"* ]] && return 1
  [[ "$2" = ILP32 && -n "${DEVICE_ABI[$1]+x}" && "$1/ILP32-abi" == *"$filter"* ]] && return 1
  [[ "$2" = ILP32 && -n "${DEVICE_ESP32[$1]+x}" && "$1/ILP32-esp32" == *"$filter"* ]] && return 1
  return 0
}
cpp_equivalence() {
  local job="$1" abi="$2" name="$1/$2" bits="$3" harness="$4" status=0
  shift 4
  if mc_select "$name"; then
    source ../env.sh
    if [ ! -x "$ESBMC" ]; then
      echo "FAIL  $name requires ESBMC (verified/cxx/install-tools.sh esbmc)"
      return 1
    fi
    local log="$ACXX_WORK/logs/$job-$(abi_tag "$abi" "$bits").log"
    mc_run "$name" "$log" "$ESBMC" "../harness/$harness.cc" "${CXXV_FLAGS[@]}" --std c++11 -DTOIT_VERIFIED_CORE \
      "--$bits" "-DCXXV_WORD_BITS=$bits" --overflow-check "$@"
    mc_report "$name" "$(grep 'properties failed' "$log")" "$log" || status=1
  fi
  # A family declared by `device_pages` (model-check-jobs.sh): its ILP32 job
  # once more with the devices' 4 KB pages (ILP32-4k: -DTOIT_HOST_SMALL_PAGES,
  # src/top_small_pages.h), right after it.
  if [ "$abi" = ILP32 ] && [ -n "${DEVICE_PAGES[$job]+x}" ]; then
    cpp_equivalence "$job" ILP32-4k 32 "$harness" "$@" -DTOIT_HOST_SMALL_PAGES || status=1
  fi
  # A family declared by `device_abi`: once more in the devices' ABI
  # (ILP32-abi: DEVICE_ABI_FLAGS).
  if [ "$abi" = ILP32 ] && [ -n "${DEVICE_ABI[$job]+x}" ]; then
    cpp_equivalence "$job" ILP32-abi 32 "$harness" "$@" "${DEVICE_ABI_FLAGS[@]}" || status=1
  fi
  # A family declared by `device_esp32`: once more in the ESP32 configuration
  # (ILP32-esp32: ESP32_CONFIG).
  if [ "$abi" = ILP32 ] && [ -n "${DEVICE_ESP32[$job]+x}" ]; then
    cpp_equivalence "$job" ILP32-esp32 32 "$harness" "$@" "${ESP32_CONFIG[@]}" || status=1
  fi
  return $status
}
# cpp_violation NAME ABI BITS HARNESS FILE PROPERTY FROM TO [ESBMC OPTIONS...]:
# a mutant of a model-checker job. Runs HARNESS on a copy of src/ (links,
# under $ACXX_WORK/mutant-src) in which FILE (relative to src/) has its one
# occurrence of FROM replaced by TO (literal text), and is
# `ok` when ESBMC reports a violation of the property whose message is
# PROPERTY; a verification that succeeds, or another violation, is a FAIL.
# (Its row in the .tsv file records what ESBMC found: fail, property violated.)
cpp_violation() {
  local job="$1" name="$1/$2" bits="$3" harness="$4" file="$5" property="$6" from="$7" to="$8"
  mc_select "$name" || return 0
  echo "$job" >> "$JOBS/mutant-names"
  local tag
  tag=$(abi_tag "$2" "$bits")
  shift 8
  # --list: what the mutant changes, the property it must violate and its
  # options (mutation-check.sh): NAME/ABI HARNESS FILE PROPERTY FROM TO
  # OPTIONS.
  [ $LIST = 1 ] && list_record_mc "$name" "$harness" "$file" "$property" "$from" "$to" "$(mutant_options "$@")"
  local src="$ACXX_WORK/mutant-src/$job-$tag"
  rm -rf "$src"
  mkdir -p "$src" && cp -rs "$REPO_ROOT/src" "$src/src" && rm "$src/src/$file" || return 1
  FROM="$from" TO="$to" perl -0pe '$n = s/\Q$ENV{FROM}\E/$ENV{TO}/g; END { exit($n == 1 ? 0 : 1) }' \
    "$REPO_ROOT/src/$file" > "$src/src/$file" || { echo "FAIL  $name: the mutation does not apply once to src/$file"; return 1; }
  # MUTANT_PREPARE: a command (words; {SRC} stands for the mutated copy of
  # src/) that makes the job's other inputs from the mutated sources.
  if [ -n "${MUTANT_PREPARE:-}" ]; then
    local word prepare=()
    for word in $MUTANT_PREPARE; do prepare+=("${word//\{SRC\}/$src/src}"); done
    "${prepare[@]}" || { echo "FAIL  $name: $MUTANT_PREPARE failed"; return 1; }
  fi
  local CXXV_SRC="$src/src"
  source ../env.sh
  local log="$ACXX_WORK/logs/$job-$tag.log"
  local command=("$ESBMC" "../harness/$harness.cc" "${CXXV_FLAGS[@]}" --std c++11 -DTOIT_VERIFIED_CORE
    "--$bits" "-DCXXV_WORD_BITS=$bits" --overflow-check "$@")
  mc_run "$name" "$log" "${command[@]}"
  local detail=""
  if [ "$MC_VERDICT" = pass ]; then
    MC_VERDICT=fail MC_REASON="the mutant verifies (expected a violation of: $property)"
  elif [ "$MC_VERDICT" = fail ] && [ "$MC_REASON" = "property violated" ]; then
    # The first violation, or a recheck's when it is another harness
    # assertion (mc-verdict.sh).
    if mc_expected_violation "$name" "$log" "$property" "${command[@]}"; then
      MC_VERDICT=pass
      detail="violates: $property$MC_RECHECK_NOTE"
    fi
  fi
  mutant_record "$name" "$harness" "$property" "$from" "$to" "$@"
  mc_report "$name" "$detail" "$log"
}
# mutant_options OPTIONS...: a mutant's options as its ledger hash and
# mutants.tsv record them: the words other than -I (directories differ per
# checkout and run), separated by blanks.
mutant_options() {
  local w out=()
  for w in "$@"; do [[ "$w" == -I* ]] || out+=("$w"); done
  echo "${out[*]}"
}
# mutant_hash HARNESS PROPERTY FROM TO OPTIONS...: the hash of a mutant's
# current text: the harness and the files of ../harness it includes
# (`#include "F"` lines, transitively; each as its name, a newline and its
# bytes, in name order), then the property, the two texts of the mutation
# and the options (mutant_options), each followed by a newline; the first
# 16 hex digits of its SHA-256. verified/tools/mutation_coverage.toit
# computes the same.
mutant_hash() {
  local harness="$1" property="$2" from="$3" to="$4" dir="$ANNOTATED_DIR/../harness" f inc
  shift 4
  local -A seen=()
  local todo=("$harness.cc")
  [ -f "$dir/$harness.cc" ] || todo=("$harness.c")
  while [ ${#todo[@]} -gt 0 ]; do
    f="${todo[-1]}"
    unset 'todo[-1]'
    [ -n "${seen[$f]:-}" ] && continue
    [ -f "$dir/$f" ] || continue
    seen[$f]=1
    while IFS= read -r inc; do todo+=("$inc"); done < <(sed -n 's/^[[:space:]]*#include "\([^"]*\)".*/\1/p' "$dir/$f")
  done
  {
    for f in $(printf '%s\n' "${!seen[@]}" | LC_ALL=C sort); do printf '%s\n' "$f"; cat "$dir/$f"; done
    printf '%s\n' "$property" "$from" "$to" "$(mutant_options "$@")"
  } | sha256sum | cut -c1-16
}
# mutant_record NAME/ABI HARNESS PROPERTY FROM TO OPTIONS...: appends the
# verdict of the model-checker mutant mc_run and its caller judged
# (MC_VERDICT pass: killed) to the run's ledger,
# $ACXX_WORK/logs/mutant-ledger.tsv (NAME/ABI, tier, hash, date, result);
# mutation-check.sh requires a killed run of every mutant's current text
# (this ledger, or the committed mutant-ledger.tsv: mutation-check.sh
# --record copies the kills there).
mutant_record() {
  [ $LIST = 1 ] && return 0
  local name="$1" result
  shift
  case "$MC_VERDICT" in pass) result=killed ;; noverdict) result=noverdict ;; *) result=survived-or-failed ;; esac
  printf '%s\t%s\t%s\t%s\t%s\n' "$name" "${MC_PASS:-$TIER}" "$(mutant_hash "$@")" "$(date -Is)" "$result" >> "$ACXX_WORK/logs/mutant-ledger.tsv"
}
# cpp_variant NAME ABI BITS HARNESS FILE FROM TO [ESBMC OPTIONS...]: a job
# on a copy of src/ in which FILE has its one occurrence of FROM replaced by
# TO, whose properties must hold (as cpp_equivalence's): a configuration
# value the job's compile options cannot select, such as a device constant
# behind TOIT_FREERTOS in a file the hosts' job compiles (device-coverage.txt
# names such a job `covered-by`).
cpp_variant() {
  local job="$1" name="$1/$2" bits="$3" harness="$4" file="$5" from="$6" to="$7"
  mc_select "$name" || return 0
  local tag
  tag=$(abi_tag "$2" "$bits")
  shift 7
  local src="$ACXX_WORK/variant-src/$job-$tag"
  rm -rf "$src"
  mkdir -p "$src" && cp -rs "$REPO_ROOT/src" "$src/src" && rm "$src/src/$file" || return 1
  FROM="$from" TO="$to" perl -0pe '$n = s/\Q$ENV{FROM}\E/$ENV{TO}/g; END { exit($n == 1 ? 0 : 1) }' \
    "$REPO_ROOT/src/$file" > "$src/src/$file" || { echo "FAIL  $name: the substitution does not apply once to src/$file"; return 1; }
  local CXXV_SRC="$src/src"
  source ../env.sh
  local log="$ACXX_WORK/logs/$job-$tag.log"
  mc_run "$name" "$log" "$ESBMC" "../harness/$harness.cc" "${CXXV_FLAGS[@]}" --std c++11 -DTOIT_VERIFIED_CORE \
    "--$bits" "-DCXXV_WORD_BITS=$bits" --overflow-check "$@"
  mc_report "$name" "$(grep 'properties failed' "$log")" "$log"
}
# cpp_finding NAME ABI BITS HARNESS PROPERTY [ESBMC OPTIONS...]: a job that
# records a known violation of the unmodified sources (a finding not yet
# fixed, docs/sandbox-guarantee.md section 7): `ok` when ESBMC reports a
# violation of the property whose message is PROPERTY. When the fix lands
# the job verifies and FAILs here: then the finding's hypothesis is dropped
# from the jobs that assume it and this entry removed.
cpp_finding() {
  local job="$1" name="$1/$2" bits="$3" harness="$4" property="$5"
  mc_select "$name" || return 0
  echo "$job" >> "$JOBS/negative-names"
  local tag
  tag=$(abi_tag "$2" "$bits")
  shift 5
  source ../env.sh
  local log="$ACXX_WORK/logs/$job-$tag.log"
  local command=("$ESBMC" "../harness/$harness.cc" "${CXXV_FLAGS[@]}" --std c++11 -DTOIT_VERIFIED_CORE
    "--$bits" "-DCXXV_WORD_BITS=$bits" --overflow-check "$@")
  mc_run "$name" "$log" "${command[@]}"
  if [ "$MC_VERDICT" = pass ]; then
    MC_VERDICT=fail MC_REASON="the finding no longer reproduces (expected a violation of: $property)"
    mc_report "$name" "" "$log"
  elif [ "$MC_VERDICT" = fail ] && [ "$MC_REASON" = "property violated" ] &&
      mc_expected_violation "$name" "$log" "$property" "${command[@]}"; then
    MC_VERDICT=pass
    mc_report "$name" "finding: $property$MC_RECHECK_NOTE" "$log"
  else
    mc_report "$name" "" "$log"
  fi
}
finalizer_unlink_code() {
  local name="finalizer-unlink-code/$1"
  [ "$TIER" = fast ] || return 0
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local options=()
  (( QUICK )) || options+=(--mutant)
  ./prims/check-finalizer-unlink.sh "$1" "${options[@]}" || { echo "FAIL  $name"; return 1; }
}
spawn finalizer_unlink_code LP64
defer finalizer_unlink_code ILP32
spawn cpp_equivalence finalizer-prepend LP64 64 finalizer_prepend
spawn cpp_equivalence finalizer-prepend ILP32 32 finalizer_prepend
spawn cpp_equivalence finalizer-queue LP64 64 finalizer_queue --unwind 4
spawn cpp_equivalence finalizer-queue ILP32 32 finalizer_queue --unwind 4
spawn cpp_equivalence gc-callable-finalizer LP64 64 gc_callable_finalizer --unwind 3
spawn cpp_equivalence gc-callable-finalizer ILP32 32 gc_callable_finalizer --unwind 3
for kind in RAW STRING_BUFFER NULL_BUFFER MAPPED; do
  spawn cpp_equivalence "gc-external-finalizer-${kind,,}" LP64 64 gc_external_finalizer "-DCXXV_STORAGE_KIND=$kind" --unwind 2 --memory-leak-check
  spawn cpp_equivalence "gc-external-finalizer-${kind,,}" ILP32 32 gc_external_finalizer "-DCXXV_STORAGE_KIND=$kind" --unwind 2 --memory-leak-check
done
spawn cpp_equivalence finalizer-header LP64 64 finalizer_header
spawn cpp_equivalence finalizer-header ILP32 32 finalizer_header
spawn cpp_equivalence spawn-method-views LP64 64 spawn_method_views
spawn cpp_equivalence spawn-method-views ILP32 32 spawn_method_views
spawn cpp_equivalence v2-table-bounds LP64 64 v2_table_bounds
spawn cpp_equivalence v2-table-bounds ILP32 32 v2_table_bounds
spawn cpp_equivalence v2-table-install LP64 64 v2_table_install --memory-leak-check
spawn cpp_equivalence v2-table-install ILP32 32 v2_table_install --memory-leak-check
# The verdict binding (V2MethodTable::runs_verified, exact match since
# 2026-11-26): the earlier rule, under which a verdict of the untrusted rules
# also admitted a trusted process, and a rule that takes any verdict for any
# process must both violate the harness's property.
for abi in LP64 ILP32; do
  bits=64
  [[ "$abi" == ILP32 ]] && bits=32
  spawn cpp_violation v2-table-install-untrusted-verdict-trusted "$abi" "$bits" v2_table_install interpreter_v2.h \
    "a verdict admits only a process of the policy it was computed for" \
    "return verified_ == (untrusted ? 1u : 2u);" "return verified_ == 1 || (verified_ == 2 && !untrusted);" \
    --memory-leak-check
  spawn cpp_violation v2-table-install-any-verdict "$abi" "$bits" v2_table_install interpreter_v2.h \
    "a verdict admits only a process of the policy it was computed for" \
    "return verified_ == (untrusted ? 1u : 2u);" "return verified_ != 0;" \
    --memory-leak-check
done
spawn cpp_equivalence v2-table-compute LP64 64 v2_table_compute
spawn cpp_equivalence v2-table-compute ILP32 32 v2_table_compute
# The tag rule of format 3 (note 23): the previous version's tag accepted, and
# the format-3 tag counted as stale, must both violate the harness.
for abi in LP64 ILP32; do
  bits=64
  [[ "$abi" == ILP32 ]] && bits=32
  spawn cpp_violation v2-table-compute-old-tag "$abi" "$bits" v2_table_compute program.h \
    "the format-3 tag rule" \
    "bytecodes.data()[2] == 'C' && bytecodes.data()[3] == '3';" "bytecodes.data()[2] == 'C' && bytecodes.data()[3] == '2';"
  spawn cpp_violation v2-table-compute-stale-current "$abi" "$bits" v2_table_compute program.h \
    "another TBC digit is a stale tag (the format error)" \
    "'0' <= tag[3] && tag[3] <= '9' && tag[3] != '3';" "'0' <= tag[3] && tag[3] <= '9';"
done
spawn cpp_equivalence event-notifiers LP64 64 event_notifiers
spawn cpp_equivalence event-notifiers ILP32 32 event_notifiers
spawn cpp_equivalence event-read-state LP64 64 event_read_state
spawn cpp_equivalence event-read-state ILP32 32 event_read_state
# The read-only clause's mutant (CONTRACTS.toml [prim_readonly], the events
# family): read_state writes its first argument, an internal byte array
# (which a program image can hold), before the type check.
spawn cpp_violation ro-kept-events-read-state LP64 64 event_read_state primitive_events.cc \
  "ro_kept: an argument that can be a program-heap object is unchanged" \
  $'PRIMITIVE(read_state) {\n' \
  $'PRIMITIVE(read_state) {\n  if (is_byte_array(__args[0]) && !ByteArray::cast(__args[0])->has_external_address()) ByteArray::cast(__args[0])->clear_external_address();\n'
# The retry rule's class (a), the events family (read_state,
# unregister_monitor_notifier): read_state's check failing with MALLOC_FAILED.
spawn cpp_violation not-oom-events-read-state LP64 64 event_read_state primitive_events.cc \
  "not_oom: the result is no out-of-memory error" \
  $'  if (source == null) FAIL(WRONG_OBJECT_TYPE);\n  return Smi::from(source->read_state(resource));' \
  $'  if (source == null) FAIL(MALLOC_FAILED);\n  return Smi::from(source->read_state(resource));'
# timer_arm_inputs INC: the timer queue's code for the timer-arm harness.
timer_arm_inputs() {
  local inc="$1"
  mkdir -p "$inc" || return 1
  # ESBMC crashes instantiating Resource::as<Timer*> in this callback.
  # Expand only the checked single-cast definition from resource.h.
  grep -Fxq '  T as() { return static_cast<T>(this); }' "$REPO_ROOT/src/resource.h" || return 1
  awk '/^void TimerEventSource::arm\(/ { active=1; arm++ }
       /^void TimerEventSource::on_unregister_resource\(/ { active=1; unregister++ }
       active { casts += sub(/r->as<Timer\*>\(\)/, "static_cast<Timer*>(r)"); print }
       active && /^}$/ { active=0 }
       END { if (casts != 1 || arm != 1 || unregister != 1 || active) exit 1 }' "$REPO_ROOT/src/event_sources/timer.cc" > "$inc/timer_queue.inc" || return 1
}
timer_arm() {
  local abi="$1" bits="$2" inc="$ACXX_WORK/timer-arm-$2"
  filtered_out timer-arm "$abi" && return 0
  timer_arm_inputs "$inc" || return 1
  cpp_equivalence timer-arm "$abi" "$bits" timer_arm "-I$inc" --unwind 4 --unwindsetname __memcpy_impl:0:9
}
spawn timer_arm LP64 64
spawn timer_arm ILP32 32
# Its variant with the deadline's words compared too (-DCXXV_DEADLINE_SNAPSHOT,
# the read-only clause; LP64 in the slow tier, model-check-jobs.sh).
timer_arm_deadline() {
  local abi="$1" bits="$2" inc="$ACXX_WORK/timer-arm-deadline-$2"
  filtered_out timer-arm-deadline "$abi" && return 0
  timer_arm_inputs "$inc" || return 1
  cpp_equivalence timer-arm-deadline "$abi" "$bits" timer_arm "-I$inc" -DCXXV_DEADLINE_SNAPSHOT --unwind 4 --unwindsetname __memcpy_impl:0:9
}
spawn timer_arm_deadline LP64 64
spawn timer_arm_deadline ILP32 32
timer_dispatch() {
  local abi="$1" bits="$2" inc="$ACXX_WORK/timer-dispatch-$2"
  filtered_out timer-dispatch "$abi" && return 0
  mkdir -p "$inc" || return 1
  awk '/^void TimerEventSource::entry\(/ { active=1; entry++ }
       /^void EventSource::dispatch\(const Locker/ { active=1; dispatch++ }
       /^void EventSource::try_notify\(/ { active=1; notify++ }
       active { observed += sub(/dispatch\(locker, next, 0\)/, "checked_dispatch(locker, next, 0)");
                round += sub(/while \(!stop_\)/, "while (!stop_ ? begin_timer_round() : false)"); print }
       active && /^}$/ { active=0 }
       END { if (entry != 1 || dispatch != 1 || notify != 1 || observed != 1 || round != 1 || active) exit 1 }' \
      "$REPO_ROOT/src/event_sources/timer.cc" "$REPO_ROOT/src/resource.cc" > "$inc/timer_dispatch.inc" || return 1
  cpp_equivalence timer-dispatch "$abi" "$bits" timer_dispatch "-I$inc" --unwind 3
}
spawn timer_dispatch LP64 64
spawn timer_dispatch ILP32 32
freertos_wait() {
  local abi="$1" bits="$2" inc="$ACXX_WORK/freertos-wait-$2"
  filtered_out freertos-wait "$abi" && return 0
  mkdir -p "$inc" || return 1
  awk '/^  bool wait_us\(int64 us\)/ { active=1; found++ }
       active { print }
       active && /^  }$/ { active=0 }
       END { if (found != 1 || active) exit 1 }' "$REPO_ROOT/src/os_freertos.h" > "$inc/freertos_wait.inc" || return 1
  cpp_equivalence freertos-wait "$abi" "$bits" freertos_wait "-I$inc"
}
spawn freertos_wait ILP32 32
freertos_chunk_admission() {
  local inc="$ACXX_WORK/freertos-chunk"
  [[ -n "$filter" && "freertos-chunk-admission/ILP32" != *"$filter"* ]] && return 0
  mkdir -p "$inc" || return 1
  awk '/^Chunk\* ObjectMemory::allocate_chunk\(/ { active=1; found++ }
       active { print }
       active && /^}$/ { active=0 }
       END { if (found != 1 || active) exit 1 }' "$REPO_ROOT/src/third_party/dartino/object_memory.cc" > "$inc/chunk_admission.inc" || return 1
  cpp_equivalence freertos-chunk-admission ILP32 32 freertos_chunk_admission "-I$inc" -DTOIT_FREERTOS --unwind 51
}
spawn freertos_chunk_admission
# Utils::popcount as the Xtensa devices compile it (a byte loop over
# Utils::popcount_table; ../harness/popcount_xtensa.cc), 32-bit words only.
# Boolector (2026-12-02: 63 s CPU; Bitwuzla, the default, and Z3 gave no
# verdict in 600 and 300 s).
# Its mutant: an entry of the table wrong (the row macro L1, which gives
# 0x08 to 0x0f and the rows like it, with 0x09 counted as one bit).
popcount_table_inc() {
  local src="$1" inc="$2"
  mkdir -p "$inc" || return 1
  awk '/^#define L[0-5] / { print; rows++ }
       /^const uint8 Utils::popcount_table\[256\] = \{$/ { active=1; found++ }
       active { print }
       active && /^};$/ { active=0 }
       END { if (rows != 6 || found != 1 || active) exit 1 }' "$src/utils.cc" > "$inc/popcount_table.inc"
}
popcount_xtensa() {
  local name=popcount-xtensa/ILP32 inc="$ACXX_WORK/popcount-xtensa"
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  popcount_table_inc "$REPO_ROOT/src" "$inc" || { echo "FAIL  $name: the table is not found once in src/utils.cc"; return 1; }
  cpp_equivalence popcount-xtensa ILP32 32 popcount_xtensa "-I$inc" --unwind 9 --boolector
}
spawn popcount_xtensa
popcount_xtensa_mutant() {
  local inc="$ACXX_WORK/popcount-xtensa-row"
  [[ -n "$filter" && "popcount-xtensa-row/ILP32" != *"$filter"* ]] && return 0
  rm -rf "$inc"
  MUTANT_PREPARE="popcount_table_inc {SRC} $inc" cpp_violation popcount-xtensa-row ILP32 32 popcount_xtensa utils.cc \
    "count the set bits of each type the VM instantiates it with" "#define L1 1, 2, 2, 3, 2, 3, 3, 4," "#define L1 1, 1, 2, 3, 2, 3, 3, 4," "-I$inc" --unwind 9 --boolector
}
spawn popcount_xtensa_mutant
device_page_backend() {
  local platform="$1" name="gc-pages-$1" inc="$ACXX_WORK/gc-pages-$1"
  [[ -n "$filter" && "$name/ILP32" != *"$filter"* ]] && return 0
  mkdir -p "$inc" || return 1
  local flags=()
  if [[ "$platform" == esp32 ]]; then
    flags+=(-DCXXV_ESP32)
    awk '/^#define MALLOC_CAP_(8BIT|DMA|SPIRAM|INTERNAL) / { print; n++ }
         /^#define MALLOC_OPTION_THREAD_TAG / { if (tag && tag != $3) exit 1; if (!tag) print; tag=$3 }
         END { if (n != 4 || !tag) exit 1 }' "$REPO_ROOT/third_party/esp-idf/components/heap/include/esp_heap_caps.h" > "$inc/capabilities.inc" || return 1
  fi
  awk -v esp="$platform" '
    /^bool OS::use_spiram_for_(heap|metadata)_ =|^static const int (EXTERNAL_CAPS|INTERNAL_CAPS) =/ { print; constants++ }
    /^#ifdef CONFIG_TOIT_SYSTEM_HEAP_RESERVE$/ { reserve_block=1; reserve++ }
    reserve_block { print }
    reserve_block && /^#endif$/ { reserve_block=0 }
    /^(void\*|void|bool|int) OS::(allocate_pages|free_pages|grab_virtual_memory|ungrab_virtual_memory|use_virtual_memory|unuse_virtual_memory|toit_heap_caps_flags_for_heap|toit_heap_caps_flags_for_metadata)\(/ { active=1; n++ }
    /^(void|word) OS::(get_heap_tag|set_heap_tag)\(.*\) \{$/ { active=1; tags++ }
    active { print }
    active && (/^}/ || /^void OS::unuse_virtual_memory.*{}$/) { active=0 }
    END { if (active || reserve_block || tags != 2 || n != (esp == "esp32" ? 8 : 6) || constants != (esp == "esp32" ? 4 : 0) || reserve != (esp == "esp32" ? 1 : 0)) exit 1 }
  ' "$REPO_ROOT/src/os_$platform.cc" > "$inc/page_backend.inc" || return 1
  cpp_equivalence "$name" ILP32 32 device_page_backend "-I$inc" -DTOIT_FREERTOS "${flags[@]}"
}
spawn device_page_backend esp32
spawn device_page_backend ec618
ec618_heap_range() {
  local name=gc-heap-range-ec618 inc="$ACXX_WORK/gc-heap-range-ec618"
  [[ -n "$filter" && "$name/ILP32" != *"$filter"* ]] && return 0
  mkdir -p "$inc" || return 1
  awk '/^OS::HeapMemoryRange OS::get_heap_memory_range\(/ { active=1; n++ }
       active { print }
       active && /^}$/ { active=0 }
       END { if (n != 1 || active) exit 1 }' "$REPO_ROOT/src/os_ec618.cc" > "$inc/heap_range.inc" || return 1
  awk '/^(static int ensure_heap_initialized|size_t xPortGetTotalHeapSize)\(/ { active=1; n++ }
       active { print }
       active && /^}$/ { active=0 }
       END { if (n != 2 || active) exit 1 }' "$REPO_ROOT/toolchains/ec618/project/src/heap_7.c" > "$inc/port_init.inc" || return 1
  awk '/^(void \*(pvPortMallocEC|pvPortReallocEC|pvPortMemalign)|void vPortFree)\(/ { active=1; n++ }
       active { print }
       active && /^}$/ { active=0 }
       END { if (n != 4 || active) exit 1 }' "$REPO_ROOT/toolchains/ec618/project/src/heap_7.c" > "$inc/port_alloc.inc" || return 1
  awk '/^void vPortGetHeapStats\(/ { active=1; n++ }
       active { print }
       active && /^}$/ { active=0 }
       END { if (n != 1 || active) exit 1 }' "$REPO_ROOT/toolchains/ec618/project/src/heap_7.c" > "$inc/port_stats.inc" || return 1
  awk '/^typedef struct \{/ { body=$0; next }
       body { body=body "\n" $0 }
       /^}/ { if (/^} heap_stats_t;/ && body) { print body; n++ } body="" }
       END { if (n != 1) exit 1 }' "$REPO_ROOT/third_party/luatos-soc-ec618/PLAT/os/freertos/inc/portable.h" > "$inc/stats_type.inc" || return 1
  cpp_equivalence "$name" ILP32 32 ec618_heap_range "-I$inc" -DTOIT_FREERTOS \
    "-I$REPO_ROOT/toolchains/ec618/project/src/cmpctmalloc"
}
spawn ec618_heap_range
ec618_thread_map_source() {
  local inc="$1"
  awk '/^#define CONFIG_TOIT_EC618_MAX_THREADS / {print; n++}
       END {if (n != 1) exit 1}' "$REPO_ROOT/toolchains/ec618/ec618_config.h" > "$inc/thread_map.inc" || return 1
  awk '/^class InterruptMaskGuard \{|^struct ThreadMapEntry \{|^static (Thread\* get_current_thread|void (set|clear)_current_thread)\(/ {active=1; n++}
       /^static (ThreadMapEntry thread_map|ThreadMapEntry\* cached_thread_entry)/ {print; globals++}
       active {print}
       active && /^};?$/ {active=0}
       END {if (active || n != 5 || globals != 2) exit 1}' "$REPO_ROOT/src/os_ec618.cc" >> "$inc/thread_map.inc" || return 1
}
ec618_thread_spawn() {
  local name=ec618-thread-spawn inc="$ACXX_WORK/ec618-thread-spawn"
  [[ -n "$filter" && "$name/ILP32" != *"$filter"* ]] && return 0
  mkdir -p "$inc" || return 1
  awk '/^const int DEFAULT_STACK_SIZE =/ {print; constants++}
       /^struct ThreadData \{|^Thread::Thread\(|^bool Thread::spawn\(|^void\* thread_start\(|^static void ec618_thread_start\(|^void Thread::(_boot|run|join)\(|^Thread\* Thread::current\(/ {active=1; n++}
       active {print}
       active && (/^};?$/ || /locker_\(null\) \{\}$/) {active=0}
       END {if (active || n != 9 || constants != 1) exit 1}' "$REPO_ROOT/src/os_ec618.cc" > "$inc/thread_spawn.inc" || return 1
  ec618_thread_map_source "$inc" || return 1
  cpp_equivalence "$name" ILP32 32 ec618_thread_spawn "-I$inc" -DTOIT_FREERTOS --memory-leak-check
}
spawn ec618_thread_spawn
event_worker_start() {
  local name=ec618-event-worker-start inc="$ACXX_WORK/ec618-event-worker-start"
  [[ -n "$filter" && "$name/ILP32" != *"$filter"* ]] && return 0
  mkdir -p "$inc" || return 1
  awk '/^  static Ec618EventSource\* instance\(\)/ {print; n++} END {if (n != 1) exit 1}' \
      "$REPO_ROOT/src/event_sources/uart_ec618.h" > "$inc/event_worker_instance.inc" || return 1
  awk '/^TimerEventSource::TimerEventSource\(|^Ec618EventSource::(~?Ec618EventSource)\(|^void Ec618EventSource::(entry|send_event|send_event_from_isr)\(/ {active=1; n++}
       active {print} active && /^}$/ {active=0}
       END {if (active || n != 6) exit 1}' "$REPO_ROOT/src/event_sources/timer.cc" \
       "$REPO_ROOT/src/event_sources/uart_ec618.cc" > "$inc/event_worker_start.inc" || return 1
  cpp_equivalence "$name" ILP32 32 event_worker_start "-I$inc" --unwind 35
}
spawn event_worker_start
spawn cpp_equivalence ec618-mailbox ILP32 32 ec618_mailbox --unwind 11
spawn cpp_equivalence ec618-mailbox-race ILP32 32 ec618_mailbox_race
ec618_thread_map() {
  local name=ec618-thread-map inc="$ACXX_WORK/ec618-thread-map"
  [[ -n "$filter" && "$name/ILP32" != *"$filter"* ]] && return 0
  mkdir -p "$inc" || return 1
  ec618_thread_map_source "$inc" || return 1
  cpp_equivalence "$name" ILP32 32 ec618_thread_map "-I$inc" --unwind 17
}
spawn ec618_thread_map
ec618_arena_types() {
  local source="$1" inc="$2"
  awk '/^#define (ROUND_UP\(|ROUND_DOWN\(|HEAP_ALLOC_VIRTUAL_BITS |NUMBER_OF_BUCKETS |PAGE_SIZE_SHIFT |PAGE_SIZE )/ {print; macros++}
       /^typedef struct (header_struct|free_struct|Page|arena_struct) \{|^struct multi_heap_info \{/ {active=1; structs++}
       active {print}
       active && /^}/ {active=0}
       END {if (active || macros != 6 || structs != 5) exit 1}' "$source" > "$inc/arena_types.inc" || return 1
}

ec618_arena_layout() {
  local name=gc-ec618-arena-layout inc="$ACXX_WORK/gc-ec618-arena-layout"
  [[ -n "$filter" && "$name/ILP32" != *"$filter"* ]] && return 0
  local source="$REPO_ROOT/toolchains/ec618/project/src/cmpctmalloc/cmpctmalloc.c"
  mkdir -p "$inc" || return 1
  ec618_arena_types "$source" "$inc" || return 1
  awk '/^cmpct_heap_t \*cmpct_register_impl\(/ {signature=1; next}
       signature && /^\{/ {active=1; signature=0; next}
       active && /^    cmpct_heap_t \*page_heap =/ {active=0; n++}
       active {print}
       END {if (active || signature || n != 1) exit 1}' "$source" > "$inc/arena_layout.inc" || return 1
  awk '/^static const size_t arena_overhead =/ {print; constants++}
       /^    cmpct_init\(page_heap\);/ {active=1; next}
       active && /^    return page_heap;/ {active=0; n++}
       active {print}
       END {if (active || constants != 1 || n != 1) exit 1}' "$source" > "$inc/arena_remainders.inc" || return 1
  cpp_equivalence "$name" ILP32 32 ec618_arena_layout "-I$inc" -DTOIT_FREERTOS \
    "-I$REPO_ROOT/toolchains/ec618/project/src/cmpctmalloc"
}
spawn ec618_arena_layout
# The EC618 instruction-level SMT models (heap/smt-models.sh): every
# heap/ec618_*.smt2 and every model listed there, with Z3. Their self-tests
# (not with --quick): an off-by-one in the page-classification bound and in
# the survivor-space capacity test must change a verdict.
if [ "$TIER" = fast ]; then
  for smt_name in $( (ls heap/ec618_*.smt2 | sed 's|^heap/||; s|\.smt2$||'; heap/smt-models.sh --list) | sort -u); do
    if [[ "ec618-smt/${smt_name#ec618_}" == *"$filter"* ]]; then spawn ./heap/smt-models.sh "$smt_name"; fi
  done
  if [ "$QUICK" = 0 ] && [[ "ec618-smt-mutant/page-classify-bound" == *"$filter"* ]]; then
    spawn ./heap/smt-models.sh --mutant page-classify-bound ec618_page_classify \
      "(define-fun writes () Bool (< r3 extent))" "(define-fun writes () Bool (<= r3 extent))"
  fi
  if [ "$QUICK" = 0 ] && [[ "ec618-smt-mutant/scavenge-copy-capacity" == *"$filter"* ]]; then
    spawn ./heap/smt-models.sh --mutant scavenge-copy-capacity ec618_scavenge_copy \
      "(define-fun fits () Bool (> (word (- limit dst)) n))" "(define-fun fits () Bool (>= (word (- limit dst)) n))"
  fi
fi
ec618_arena_init() {
  local name=gc-ec618-arena-init inc="$ACXX_WORK/gc-ec618-arena-init"
  [[ -n "$filter" && "$name/ILP32" != *"$filter"* ]] && return 0
  local source="$REPO_ROOT/toolchains/ec618/project/src/cmpctmalloc/cmpctmalloc.c"
  mkdir -p "$inc" || return 1
  ec618_arena_types "$source" "$inc" || return 1
  awk '/^void cmpct_init\(cmpct_heap_t \*heap\)$/ {active=1; n++}
       active {print}
       active && /^}/ {active=0}
       END {if (n != 1 || active) exit 1}' "$source" > "$inc/cmpct_init.inc" || return 1
  awk '/^    cmpct_heap_t \*page_heap =/ {active=1; n++}
       active {print}
       /^    cmpct_init\(page_heap\);/ {active=0}
       END {if (active || n != 1) exit 1}' "$source" > "$inc/arena_init.inc" || return 1
  cpp_equivalence "$name" ILP32 32 ec618_arena_init "-I$inc" -DTOIT_FREERTOS \
    "-I$REPO_ROOT/toolchains/ec618/project/src/cmpctmalloc"
}
spawn ec618_arena_init
ec618_page_table() {
  local name=gc-ec618-page-table inc="$ACXX_WORK/gc-ec618-page-table"
  [[ -n "$filter" && "$name/ILP32" != *"$filter"* ]] && return 0
  mkdir -p "$inc" || return 1
  local source="$REPO_ROOT/toolchains/ec618/project/src/cmpctmalloc/cmpctmalloc.c"
  # Verify the board's enum, struct, predicates and function in one C translation unit.
  awk 'BEGIN { print "#include <stdint.h>"; print "#include <stddef.h>" }
       /^#define PAGE_SIZE(_SHIFT)? / {print; constants++}
       /^typedef enum \{/ { enum_text=$0; next }
       enum_text { enum_text=enum_text "\n" $0 }
       /^} page_use_t;/ && enum_text { print enum_text; enum_text=""; active=1; n++; next }
       /^}/ { enum_text="" }
       active && /^\/\/ Allocation arenas are linked/ { active=0 }
       active { print }
       active && /^static (void (page_statistics|fill_page_statuses)|size_t (page_allocation_bytes|free_page_prefix|first_free_page_run|page_growth_start|release_page_run))\(/ { scans++ }
       /^    initialize_page_table\(page_heap->pages, pages\);/ { calls++ }
       END { if (active || n != 1 || calls != 1 || constants != 2 || scans != 7) exit 1 }' "$source" > "$inc/page_table.c" || return 1
  cat "$ANNOTATED_DIR/heap/ec618_page_accounting.c" "$ANNOTATED_DIR/heap/ec618_page_extents.c" \
      "$ANNOTATED_DIR/heap/ec618_page_resize.c" >> "$inc/page_table.c" || return 1
  entry_run ILP32 "$name" pass "" "$inc/page_table.c" -prover z3v4.5
}
spawn ec618_page_table
ec618_clear_pages() {
  local name=gc-ec618-clear-pages inc="$ACXX_WORK/gc-ec618-clear-pages"
  [[ -n "$filter" && "$name/ILP32" != *"$filter"* ]] && return 0
  mkdir -p "$inc" || return 1
  awk 'BEGIN {print "#include <stddef.h>"}
       /^predicate cleared_words/ {print "/*@"; active=1; n++}
       active {print}
       active && /^}/ {active=0}
       END {if (active || n != 1) exit 1}' "$REPO_ROOT/toolchains/ec618/project/src/cmpctmalloc/cmpctmalloc.c" > "$inc/clear_pages.c" || return 1
  entry_run ILP32 "$name" pass "" "$inc/clear_pages.c" -prover z3v4.5
}
spawn ec618_clear_pages
# The harnesses CBMC proves with the SAT solver CaDiCaL (--external-sat-solver
# cadical; --slice-formula too): its built-in solver needs several times
# the CPU time on them (verified/cxx/annotated/README.md, "The EC618
# families' solver").
ec618_solver_harness() {
  [[ "$1" == ec618_page_realloc_commit || "$1" == ec618_thread_tags ]]
}
# ec618_solver NAME: the PATH for CBMC's run of the check NAME: the
# directory of the CaDiCaL pinned by verified/CADICAL-PIN
# (verified/tools/cadical_pinned.sh) first. When it cannot be located, a
# FAIL line for NAME and status 1: the check never runs with another
# solver. (A --list run only records the command line: the PATH as it is.)
ec618_solver() {
  local dir err
  if [ $LIST = 1 ]; then echo "$PATH"; return 0; fi
  # (The checkout's script: a mutant's REPO_ROOT is its mutated tree.)
  err="$(mktemp "${TMPDIR:-/tmp}/cadical-pinned.XXXXXX")" || return 1
  if ! dir="$("$CHECKOUT_ROOT/verified/tools/cadical_pinned.sh" 2> "$err")"; then
    # (The job's stderr is its log: spawner.sh.)
    cat "$err" >&2
    printf 'FAIL  %-40s the pinned SAT solver CaDiCaL cannot be located (verified/tools/cadical_pinned.sh: %s)\n' "$1" \
      "$(tail -1 "$err")" >&2
    rm -f "$err"
    return 1
  fi
  rm -f "$err"
  echo "$dir:$PATH"
}
ec618_cbmc() {
  local name="$1" inc="$2" harness="$3" unwind="$4"
  mc_select "$name/ILP32" || return 0
  source ../env.sh
  local log="$ACXX_WORK/logs/$name-32.log"
  arm-none-eabi-gcc -std=c11 -E -mcpu=cortex-m3 -mthumb "-I$inc" \
    "-I$REPO_ROOT/toolchains/ec618/project/src/cmpctmalloc" "../harness/$harness.c" \
    -o "$inc/$harness.i" || return 1
  local -a solver_options=()
  local solver_tmp="${TMPDIR:-/tmp}" solver_path="$PATH"
  if ec618_solver_harness "$harness"; then
    # The pinned CaDiCaL (ec618_solver); no fallback to CBMC's own solver.
    solver_options+=(--slice-formula --external-sat-solver cadical)
    solver_tmp="$inc"
    solver_path="$(ec618_solver "$name/ILP32")" || return 1
  fi
  # Its configuration (mc_run's record): the EC618's, the harness
  # preprocessed by its GCC for the Cortex-M3 before CBMC sees it (cbmc gets
  # only --32), the allocator's 4 KB pages.
  MC_PLATFORM=ec618 TMPDIR="$solver_tmp" PATH="$solver_path" mc_run "$name/ILP32" "$log" \
    "$CBMC_BIN/cbmc" "$inc/$harness.i" --32 --unwinding-assertions --unwind "$unwind" "${solver_options[@]}"
  mc_report "$name/ILP32" "$(grep 'of .* failed' "$log")" "$log"
}
ec618_thread_tags() {
  local name=gc-ec618-thread-tags inc="$ACXX_WORK/gc-ec618-thread-tags"
  [[ -n "$filter" && "$name/ILP32" != *"$filter"* ]] && return 0
  local source="$REPO_ROOT/toolchains/ec618/project/src/cmpctmalloc/cmpctmalloc.c"
  mkdir -p "$inc" || return 1
  ec618_arena_types "$source" "$inc" || return 1
  awk '/^#define MAX_TAG_ENTRIES |^static struct .* tag_map\[MAX_TAG_ENTRIES\];/ {print; declarations++}
       /^static inline void multi_heap_(un)?lock\(|^static void (\*get_thread_tag|set_thread_tag)\(|^void (cmpct_set_option|\*cmpct_get_option)\(.*\)$/ {active=1; functions++}
       active {print}
       active && /^}/ {active=0}
       END {if (active || declarations != 2 || functions != 6) exit 1}' "$source" > "$inc/thread_tags.inc" || return 1
  awk '/^void (vPortSetHeapTag|\*vPortGetHeapTag)\(/ {active=1; n++}
       active {print}
       active && /^}/ {active=0}
       END {if (active || n != 2) exit 1}' "${source%/cmpctmalloc/*}/heap_7.c" >> "$inc/thread_tags.inc" || return 1
  ec618_cbmc "$name" "$inc" ec618_thread_tags 17
}
spawn ec618_thread_tags
ec618_buckets() {
  local name="gc-ec618-$1" inc="$ACXX_WORK/gc-ec618-$1"
  [[ -n "$filter" && "$name/ILP32" != *"$filter"* ]] && return 0
  local source="$REPO_ROOT/toolchains/ec618/project/src/cmpctmalloc/cmpctmalloc.c"
  mkdir -p "$inc" || return 1
  ec618_arena_types "$source" "$inc" || return 1
  awk '/^#define NATURAL_ALIGNMENT / { print; defines++ }
       /^IRAM_ATTR (inline )?static (int size_to_index_(helper|allocating|freeing)|void (set|clear)_free_list_bit|int find_nonempty_bucket)\(/ {active=1; n++}
       active {print}
       active && /^}/ {active=0}
       END {if (active || n != 6 || defines != 1) exit 1}' "$source" > "$inc/buckets.inc" || return 1
  awk '/^#define OBFUSCATE\(/ {print; defines++}
       /^static INLINE (size_t get_size|void set_sizes)\(|^IRAM_ATTR inline static size_t (tag_as_free|untag)\(|^IRAM_ATTR static void (create_free_area|unlink_free)\(|^IRAM_ATTR static void \*create_allocation_header\(/ {active=1; n++}
       active {print}
       active && /^}/ {active=0}
       END {if (active || n != 7 || defines != 1) exit 1}' "$source" > "$inc/bucket_links.inc" || return 1
  if [[ "$1" == stats || "$1" == stats_report ]]; then
    awk '/^typedef enum \{/ {body=$0; next}
         body {body=body "\n" $0}
         /^} page_use_t;/ && body {print body; n++}
         /^}/ {body=""}
         /^static void page_statistics\(/ {print "#ifndef EC618_PAGE_STATISTICS_CONTRACT"; scan=1; active=1; n++}
         /^void cmpct_get_info_impl\(/ {active=1; n++}
         active {print}
         active && /^}/ {active=0}
         scan && /^}/ {print "#endif"; scan=0}
         END {if (active || scan || n != 3) exit 1}' "$source" > "$inc/stats.inc" || return 1
    ec618_cbmc "$name" "$inc" "ec618_$1" 73
    return
  fi
  if [[ "$1" == realloc_dispatch ]]; then
    awk '/^#define MIN\(/ {print; defines++}
         /^IRAM_ATTR static void set_tag\(|^IRAM_ATTR void \*cmpct_realloc_impl\(/ {active=1; n++}
         active {print}
         active && /^}/ {active=0}
         END {if (active || n != 2 || defines != 1) exit 1}' "$source" > "$inc/realloc_dispatch.inc" || return 1
  fi
  if [[ "$1" == allocation_size ]]; then
    awk '/^static size_t page_allocation_bytes\(/ {active=1; n++}
         active {print}
         active && /^}/ {active=0}
         END {if (active || n != 1) exit 1}' "$source" > "$inc/allocation_span.inc" || return 1
    awk '/^typedef enum \{/ {body=$0; next}
         body {body=body "\n" $0}
         /^} page_use_t;/ && body {print body; n++}
         /^}/ {body=""}
         /^IRAM_ATTR static (size_t (allocation_size|page_number)|bool is_page_allocated)\(|^IRAM_ATTR size_t cmpct_get_allocated_size_impl\(/ {active=1; n++}
         active {print}
         active && /^}/ {active=0}
         END {if (active || n != 5) exit 1}' "$source" > "$inc/allocation_query.inc" || return 1
  fi
  if [[ "$1" == fragments ]]; then
    awk '/^static const size_t arena_overhead =/ {print; constants++}
         /^IRAM_ATTR static void add_to_heap\(|^void cmpct_init\(/ {active=1; n++}
         active {print}
         active && /^}/ {active=0}
         END {if (active || n != 2 || constants != 1) exit 1}' "$source" > "$inc/fragments.inc" || return 1
  fi
  if [[ "$1" == coalesce ]]; then
    awk '/^static INLINE (size_t get_left_size|void set_left_size)\(|^IRAM_ATTR inline static (bool is_tagged_as_free|header_t \*(left|right)_header)\(|^IRAM_ATTR void cmpct_free(_optionally_locked)?\(|^INLINE void cmpct_free_already_locked\(/ {active=1; n++}
         active {print}
         active && /^}/ {active=0}
         END {if (active || n != 8) exit 1}' "$source" > "$inc/coalesce.inc" || return 1
  fi
  if [[ "$1" == reclaim ]]; then
    awk '/^#define IS_PAGE_ALIGNED\(/ {print; defines++}
         /^static INLINE (size_t get_left_size|void set_left_size)\(|^IRAM_ATTR inline static header_t \*(left|right)_header\(|^IRAM_ATTR static (bool is_(start|end)_of_page_allocation|void (free_to_page_allocator|fix_left_size|unlink_free_unknown_bucket|free_memory))\(/ {active=1; n++}
         active {print}
         active && /^}/ {active=0}
         END {if (active || n != 10 || defines != 1) exit 1}' "$source" > "$inc/reclaim.inc" || return 1
  fi
  if [[ "$1" == split ]]; then
    awk '/^static INLINE (size_t get_left_size|void set_left_size)\(|^IRAM_ATTR inline static header_t \*right_header\(|^IRAM_ATTR static void fix_left_size\(|^IRAM_ATTR static void \*allocation_tail\(.*\)$/ {active=1; n++}
         active {print}
         active && /^}/ {active=0}
         END {if (active || n != 5) exit 1}' "$source" > "$inc/split.inc" || return 1
  fi
  if [[ "$1" == growth ]]; then
    awk '/^static const size_t arena_overhead =|^#define SMALL_ALLOCATION_LIMIT / {print; constants++}
         /^static inline size_t pages_for_bytes\(|^IRAM_ATTR static (int get_bucket_for_size|void add_to_heap|ssize_t heap_grow)\(|^IRAM_ATTR void \*(cmpct_alloc|cmpct_malloc_impl)\(/ {active=1; n++}
         active {print}
         active && /^}/ {active=0}
         END {if (active || n != 6 || constants != 2) exit 1}' "$source" > "$inc/growth.inc" || return 1
  fi
  if [[ "$1" == aligned ]]; then
    awk '/^static size_t aligned_prefix\(/ {active=1; n++}
         active {print}
         active && /^}/ {active=0}
         END {if (active || n != 1) exit 1}' "$source" > "$inc/aligned_prefix.inc" || return 1
    awk '/^static INLINE (size_t get_left_size|void set_left_size)\(|^IRAM_ATTR inline static header_t \*right_header\(|^IRAM_ATTR static void fix_left_size\(|^static inline size_t pages_for_bytes\(|^IRAM_ATTR void \*cmpct_aligned_alloc_impl\(/ {active=1; n++}
         active {print}
         active && /^}/ {active=0}
         END {if (active || n != 6) exit 1}' "$source" > "$inc/aligned.inc" || return 1
  fi
  ec618_cbmc "$name" "$inc" "ec618_$1" 5
}
spawn ec618_buckets buckets
spawn ec618_buckets reclaim
spawn ec618_buckets stats
spawn ec618_buckets stats_report
spawn ec618_buckets realloc_dispatch
spawn ec618_buckets allocation_size
spawn ec618_buckets fragments
spawn ec618_buckets coalesce
spawn ec618_buckets split
spawn ec618_buckets growth
spawn ec618_buckets aligned
ec618_page_operation() {
  local operation="$1" name="gc-ec618-page-$1" inc="$ACXX_WORK/gc-ec618-page-$1"
  [[ -n "$filter" && "$name/ILP32" != *"$filter"* ]] && return 0
  local source="$REPO_ROOT/toolchains/ec618/project/src/cmpctmalloc/cmpctmalloc.c"
  mkdir -p "$inc" || return 1
  ec618_arena_types "$source" "$inc" || return 1
  awk -v op="$operation" -v expected="$2" '/^typedef enum \{/ {body=$0; next}
       body {body=body "\n" $0}
       /^} page_use_t;/ && body {print body; n++}
       /^}/ {body=""}
       (op == "alloc" || op == "realloc") && /^static void fill_page_statuses\(/ {active=1; n++}
       op == "realloc" && /^static size_t (free_page_prefix|page_growth_start)\(/ {active=1; n++}
       op == "realloc" && /^IRAM_ATTR static size_t page_number\(/ {active=1; n++}
       (op == "realloc" || op == "realloc_commit") && (/^static inline size_t pages_for_bytes\(/ || /^IRAM_ATTR static void \*(page_grow_allocation|realloc_page_allocation)\(/) {active=1; n++}
       op == "alloc" && /^static size_t (free_page_prefix|first_free_page_run)\(/ {active=1; n++}
       (op == "alloc" || op == "alloc_commit") && /^IRAM_ATTR static void \*page_alloc\(/ {active=1; n++}
       op == "free" && /^IRAM_ATTR static (size_t page_number|bool is_page_allocated|void page_free)\(/ {active=1; n++}
       op == "free_commit" && /^IRAM_ATTR static (size_t page_number|void page_free)\(/ {active=1; n++}
       op == "free" && /^static size_t release_page_run\(/ {active=1; n++}
       op == "free" && /^IRAM_ATTR void cmpct_free_impl\(/ {active=1; n++}
       active {print}
       active && /^}/ {active=0}
       END {if (active || n != expected) exit 1}' "$source" > "$inc/page_$operation.inc" || return 1
  ec618_cbmc "$name" "$inc" "ec618_page_$operation" 6
}
spawn ec618_page_operation alloc 5
spawn ec618_page_operation alloc_commit 2
spawn ec618_page_operation free 6
spawn ec618_page_operation free_commit 3
spawn ec618_page_operation realloc 8
spawn ec618_page_operation realloc_commit 4
esp32_heap_aggregation() {
  local name=gc-esp32-heap-aggregation inc="$ACXX_WORK/gc-esp32-heap-aggregation"
  [[ -n "$filter" && "$name/ILP32" != *"$filter"* ]] && return 0
  local sdk="$REPO_ROOT/third_party/esp-idf/components/heap"
  mkdir -p "$inc" || return 1
  awk '/^#define SOC_MEMORY_TYPE_NO_PRIOS / {print; n++}
       END {if (n != 1) exit 1}' "$sdk/include/heap_memory_layout.h" > "$inc/sdk_heap.inc" || return 1
  awk '/^typedef struct heap_t_ \{/ {node=1; n++}
       node {print}
       /^} heap_t;/ {node=0}
       /^FORCE_INLINE_ATTR uint32_t get_all_caps\(|^bool heap_caps_match\(.*\)$/ || /^void heap_caps_get_info\(/ {active=1; n++}
       active {print}
       active && /^}/ {active=0}
       END {if (active || node || n != 4) exit 1}' "$sdk/heap_private.h" "$sdk/heap_caps.c" >> "$inc/sdk_heap.inc" || return 1
  cpp_equivalence "$name" ILP32 32 esp32_heap_aggregation "-I$inc" "-I$sdk/include" -DTOIT_FREERTOS --unwind 4
}
spawn esp32_heap_aggregation
esp32_heap_range() {
  local target="$1" mode="$2" name="gc-heap-range-$1-$2"
  local inc="$ACXX_WORK/$name" sdk="$REPO_ROOT/third_party/esp-idf/components"
  [[ -n "$filter" && "$name/ILP32" != *"$filter"* ]] && return 0
  mkdir -p "$inc" || return 1
  local flags=("-DCONFIG_IDF_TARGET_${target^^}=1")
  local external=0 revision=0 p4=0
  if [[ "$mode" != internal ]]; then
    external=1
    flags+=(-DCONFIG_TOIT_SPIRAM_HEAP)
    if [[ "$mode" == workaround ]]; then
      flags+=(-DCONFIG_SPIRAM_CACHE_WORKAROUND)
    elif [[ "$target" == esp32 ]]; then
      revision=1
    fi
  fi
  [[ "$target" == esp32p4 ]] && p4=1
  awk '/^#define MALLOC_CAP_(8BIT|DMA|SPIRAM|INTERNAL) / { print; n++ }
       /^#define SOC_DRAM_(LOW|HIGH) / { print; n++ }
       END { if (n != 6) exit 1 }' "$sdk/heap/include/esp_heap_caps.h" \
       "$sdk/soc/$target/include/soc/soc.h" > "$inc/range_constants.inc" || return 1
  awk '/^bool OS::use_spiram_for_(heap|metadata)_ =|^static const int (EXTERNAL_CAPS|INTERNAL_CAPS) =/ { print; constants++ }
       /^int OS::toit_heap_caps_flags_for_heap\(|^OS::HeapMemoryRange OS::get_heap_memory_range\(/ { active=1; n++ }
       active { print }
       active && /^}/ { active=0 }
       END { if (active || n != 2 || constants != 4) exit 1 }' "$REPO_ROOT/src/os_esp32.cc" > "$inc/heap_range.inc" || return 1
  cpp_equivalence "$name" ILP32 32 esp32_heap_range "-I$inc" "-I$sdk/heap/include" -DTOIT_FREERTOS \
    "${flags[@]}" "-DCXXV_ALLOW_EXTERNAL=$external" "-DCXXV_CHECK_REVISION=$revision" "-DCXXV_P4=$p4"
}
for target in esp32 esp32c3 esp32c6 esp32p4 esp32s2 esp32s3; do
  spawn esp32_heap_range "$target" internal
  spawn esp32_heap_range "$target" spiram
done
spawn esp32_heap_range esp32 workaround
spawn cpp_equivalence timer-delete LP64 64 timer_delete
spawn cpp_equivalence timer-delete ILP32 32 timer_delete
spawn cpp_equivalence timer-init LP64 64 timer_init
spawn cpp_equivalence timer-init ILP32 32 timer_init
# The reach of the snapshots behind oom_clean and ro_kept (oom_clean.h):
# every member written is seen, at both widths and in the devices' ABI.
spawn cpp_equivalence snapshot-reach LP64 64 snapshot_reach
spawn cpp_equivalence snapshot-reach ILP32 32 snapshot_reach
spawn cpp_equivalence timer-create LP64 64 timer_create
spawn cpp_equivalence timer-create ILP32 32 timer_create
# The read-only clause's mutant (CONTRACTS.toml [prim_readonly], the timer
# family): delete closes its first argument before the type check, an
# internal byte array (which a program image can hold) included. At ILP32:
# timer-delete/LP64 is a slow-tier job.
spawn cpp_violation ro-kept-timer-delete ILP32 32 timer_delete resources/timer.cc \
  "ro_kept: an argument that can be a program-heap object is unchanged" \
  $'PRIMITIVE(delete) {\n' \
  $'PRIMITIVE(delete) {\n  if (is_byte_array(__args[0]) && !ByteArray::cast(__args[0])->has_external_address()) ByteArray::cast(__args[0])->clear_external_address();\n'
# The retry rule's class (a) (CONTRACTS.toml [prim_retry] a_esbmc), the timer
# family (timer.arm, timer.delete): delete's group check failing with
# MALLOC_FAILED instead of WRONG_OBJECT_TYPE must violate the not_oom
# property stated right after the call. -DCXXV_HEAP_NULL: the null object
# a heap reference (the harness chooses the arbitrary word or a heap
# reference, and a trace with the word may violate the result's other
# check first).
spawn cpp_violation not-oom-timer-delete ILP32 32 timer_delete resources/timer.cc \
  "not_oom: the result is no out-of-memory error" \
  "  if (timer->resource_group() != resource_group) FAIL(WRONG_OBJECT_TYPE);" \
  "  if (timer->resource_group() != resource_group) FAIL(MALLOC_FAILED);" -DCXXV_HEAP_NULL
# The retry rule's mutants (CONTRACTS.toml [prim_retry], evidence esbmc): a
# state change before an out-of-memory return. timer.init: timer.create's
# undo copied into init, giving back a quota slot it never took;
# timer.create: the quota slot not given back when the timer's allocation
# fails.
spawn cpp_violation timer-init-oom-gives-back LP64 64 timer_init resources/timer.cc \
  "oom_clean: the caller process and the timer source are unchanged" \
  "  if (!resource_group) FAIL(MALLOC_FAILED);" $'  if (!resource_group) {\n    process->remove_timer();\n    FAIL(MALLOC_FAILED);\n  }'
# The snapshots' reach (branch audit/device-abi-layout, README "The device
# ABI", "Findings"): a write before the out-of-memory return to a bool of
# the caller (Process::heap_stats_requested_; ESBMC 8.6 read the word over
# it from the object's first bytes, so the word-pointer snapshot missed it),
# and to its last member (Process::current_bcp_; sizeof(Process) bytes
# stopped short of it in ESBMC's layout, at every width). Neither was seen
# before cxxv::Snapshot read bytes over ESBMC's extent of the object.
for abi in LP64:64 ILP32:32 ILP32-abi:32; do
  a="${abi%:*}" b="${abi#*:}" flags=()
  [ "$a" = ILP32-abi ] && flags=("${DEVICE_ABI_FLAGS[@]}")
  spawn cpp_violation timer-init-oom-heap-stats "$a" "$b" timer_init resources/timer.cc \
    "oom_clean: the caller process and the timer source are unchanged" \
    "  if (!resource_group) FAIL(MALLOC_FAILED);" $'  if (!resource_group) {\n    process->request_heap_stats();\n    FAIL(MALLOC_FAILED);\n  }' \
    "${flags[@]}"
  spawn cpp_violation timer-init-oom-tail "$a" "$b" timer_init resources/timer.cc \
    "oom_clean: the caller process and the timer source are unchanged" \
    "  if (!resource_group) FAIL(MALLOC_FAILED);" $'  if (!resource_group) {\n    process->set_current_bcp(reinterpret_cast<uint8*>(process));\n    FAIL(MALLOC_FAILED);\n  }' \
    "${flags[@]}"
done
spawn cpp_violation timer-create-oom-keeps-slot LP64 64 timer_create resources/timer.cc \
  "oom_clean: the caller process is unchanged" \
  $'    process->remove_timer();\n    FAIL(MALLOC_FAILED);' "    FAIL(MALLOC_FAILED);"
spawn cpp_equivalence encoder-buffer LP64 64 encoder_buffer --memory-leak-check
spawn cpp_equivalence encoder-buffer ILP32 32 encoder_buffer --memory-leak-check
spawn cpp_equivalence encoder-byte-array LP64 64 encoder_byte_array --unwind 41
spawn cpp_equivalence encoder-byte-array ILP32 32 encoder_byte_array --unwind 41
spawn cpp_equivalence encoder-numbers LP64 64 encoder_numbers --unwind 9 --fp2bv
spawn cpp_equivalence encoder-numbers ILP32 32 encoder_numbers --unwind 9 --fp2bv
spawn cpp_equivalence encoder-collections LP64 64 encoder_collections --unwind 11
spawn cpp_equivalence encoder-collections ILP32 32 encoder_collections --unwind 11
spawn cpp_equivalence visitor-dispatch LP64 64 visitor_dispatch
spawn cpp_equivalence visitor-dispatch ILP32 32 visitor_dispatch
spawn cpp_equivalence encoder-scalar LP64 64 encoder_scalar --fp2bv --unwind 9
spawn cpp_equivalence encoder-scalar ILP32 32 encoder_scalar --fp2bv --unwind 9
spawn cpp_equivalence encode-error-body LP64 64 encode_error -DRAW --memory-leak-check
spawn cpp_equivalence encode-error-body ILP32 32 encode_error -DRAW --memory-leak-check
# The devices' native buffer (STACK_ENCODING_BUFFER_SIZE 2 KB under
# TOIT_FREERTOS, 16 KB on the hosts; the ESP32 configuration does not
# compile primitive_core.cc without ESP-IDF and FreeRTOS): the same job with
# the device value in the hosts' branch, in the devices' ABI (ILP32-abi).
spawn cpp_variant encode-error-body-device-buffer ILP32-abi 32 encode_error primitive_core.cc \
  "#define STACK_ENCODING_BUFFER_SIZE (16*1024)" "#define STACK_ENCODING_BUFFER_SIZE (2*1024)" \
  -DRAW --memory-leak-check "${DEVICE_ABI_FLAGS[@]}"
# The retry rule's mutant: a task switch (the core's epoch advanced) before
# the out-of-memory return of the result's allocation.
spawn cpp_violation encode-error-oom-switches LP64 64 encode_error primitive_core.cc \
  "oom_clean: the caller process is unchanged" \
  "  bool success = encoder.encode_error(type, message, process->task()->stack());
  process->scheduler_thread()->interpreter()->load_stack();
  if (!success) FAIL(OUT_OF_BOUNDS);
  ByteArray* result = process->allocate_byte_array(buffer.size());
  if (result == null) FAIL(ALLOCATION_FAILED);" \
  "  bool success = encoder.encode_error(type, message, process->task()->stack());
  process->scheduler_thread()->interpreter()->load_stack();
  if (!success) FAIL(OUT_OF_BOUNDS);
  ByteArray* result = process->allocate_byte_array(buffer.size());
  if (result == null) { process->object_heap()->set_task(process->task()); FAIL(ALLOCATION_FAILED); }" -DRAW --memory-leak-check
# The read-only clause's mutant (CONTRACTS.toml [prim_readonly]): the
# message argument marked with a finalizer (a program-heap string would be
# written); CXXV_RO_MUTANT makes the message the harness's program-heap
# object.
spawn cpp_violation ro-kept-encode-error LP64 64 encode_error primitive_core.cc \
  "ro_kept: a program-heap argument is unchanged" \
  $'  ARGS(Object, type, Object, message);\n  MallocedBuffer buffer(STACK_ENCODING_BUFFER_SIZE);' \
  $'  ARGS(Object, type, Object, message);\n  if (is_heap_object(message)) HeapObject::cast(message)->set_has_active_finalizer();\n  MallocedBuffer buffer(STACK_ENCODING_BUFFER_SIZE);' \
  -DRAW --memory-leak-check -DCXXV_RO_MUTANT
# encode_error's trace encoder writes no heap object and no program data
# (../harness/encode_trace_readonly.cc: one job per function, the recursion
# through accept by induction; the encode-error-body job stubs the trace
# with this property). STACK unwinds the walk's loop for the model's 3
# frame records (FRAME_STEP covers its body for any number). Mutant:
# visit_instance writes the instance it encodes.
spawn cpp_equivalence encode-trace-accept LP64 64 encode_trace_readonly -DCXXV_TRACE_ACCEPT
spawn cpp_equivalence encode-trace-accept ILP32 32 encode_trace_readonly -DCXXV_TRACE_ACCEPT
spawn cpp_equivalence encode-trace-scalar LP64 64 encode_trace_readonly -DCXXV_TRACE_SCALAR --unwind 9
spawn cpp_equivalence encode-trace-scalar ILP32 32 encode_trace_readonly -DCXXV_TRACE_SCALAR --unwind 9
spawn cpp_equivalence encode-trace-string LP64 64 encode_trace_readonly -DCXXV_TRACE_STRING --unwind 257
spawn cpp_equivalence encode-trace-string ILP32 32 encode_trace_readonly -DCXXV_TRACE_STRING --unwind 257
spawn cpp_equivalence encode-trace-byte-array LP64 64 encode_trace_readonly -DCXXV_TRACE_BYTE_ARRAY --unwind 41
spawn cpp_equivalence encode-trace-byte-array ILP32 32 encode_trace_readonly -DCXXV_TRACE_BYTE_ARRAY --unwind 41
spawn cpp_equivalence encode-trace-array LP64 64 encode_trace_readonly -DCXXV_TRACE_ARRAY --unwind 11
spawn cpp_equivalence encode-trace-array ILP32 32 encode_trace_readonly -DCXXV_TRACE_ARRAY --unwind 11
spawn cpp_equivalence encode-trace-instance LP64 64 encode_trace_readonly -DCXXV_TRACE_INSTANCE --unwind 11
spawn cpp_equivalence encode-trace-instance ILP32 32 encode_trace_readonly -DCXXV_TRACE_INSTANCE --unwind 11
spawn cpp_equivalence encode-trace-task LP64 64 encode_trace_readonly -DCXXV_TRACE_TASK --unwind 9
spawn cpp_equivalence encode-trace-task ILP32 32 encode_trace_readonly -DCXXV_TRACE_TASK --unwind 9
spawn cpp_equivalence encode-trace-stack LP64 64 encode_trace_readonly -DCXXV_TRACE_STACK --unwind 9 --unwindsetname N@toit@S@Stack@v2_frames_do:0:4
spawn cpp_equivalence encode-trace-stack ILP32 32 encode_trace_readonly -DCXXV_TRACE_STACK --unwind 9 --unwindsetname N@toit@S@Stack@v2_frames_do:0:4
spawn cpp_equivalence encode-trace-frame-step LP64 64 encode_trace_readonly -DCXXV_TRACE_FRAME_STEP --unwind 9
spawn cpp_equivalence encode-trace-frame-step ILP32 32 encode_trace_readonly -DCXXV_TRACE_FRAME_STEP --unwind 9
spawn cpp_equivalence encode-trace-format1 LP64 64 encode_trace_readonly -DCXXV_TRACE_FORMAT1 --unwind 9
spawn cpp_equivalence encode-trace-format1 ILP32 32 encode_trace_readonly -DCXXV_TRACE_FORMAT1 --unwind 9
spawn cpp_equivalence encode-trace-error-body LP64 64 encode_trace_readonly -DCXXV_TRACE_ERROR_BODY --unwind 17
spawn cpp_equivalence encode-trace-error-body ILP32 32 encode_trace_readonly -DCXXV_TRACE_ERROR_BODY --unwind 17
spawn cpp_violation encode-trace-writes-instance LP64 64 encode_trace_readonly encoder_visitor.h \
  "trace_readonly: the array and the instance are unchanged" \
  "    encoder_->write_header(1, 'I');" \
  "    Instance::cast(object)->at_put(0, object->class_id());
    encoder_->write_header(1, 'I');" -DCXXV_TRACE_INSTANCE --unwind 11
spawn cpp_violation encode-trace-writes-instance ILP32 32 encode_trace_readonly encoder_visitor.h \
  "trace_readonly: the array and the instance are unchanged" \
  "    encoder_->write_header(1, 'I');" \
  "    Instance::cast(object)->at_put(0, object->class_id());
    encoder_->write_header(1, 'I');" -DCXXV_TRACE_INSTANCE --unwind 11
spawn cpp_violation encode-trace-writes-instance ILP32-esp32 32 encode_trace_readonly encoder_visitor.h \
  "trace_readonly: the array and the instance are unchanged" \
  "    encoder_->write_header(1, 'I');" \
  "    Instance::cast(object)->at_put(0, object->class_id());
    encoder_->write_header(1, 'I');" -DCXXV_TRACE_INSTANCE --unwind 11 "${ESP32_CONFIG[@]}"
spawn cpp_equivalence encoder-frames LP64 64 encoder_frames --unwind 9
spawn cpp_equivalence encoder-frames ILP32 32 encoder_frames --unwind 9
spawn cpp_equivalence encoder-frames-freertos ILP32 32 encoder_frames --unwind 9 -DCXXV_FREERTOS_TRACE
spawn cpp_equivalence v2-frame-walk LP64 64 v2_frame_walk
spawn cpp_equivalence v2-frame-walk ILP32 32 v2_frame_walk
# The frame top is the whole try-top word since format 3, step 3: the walk
# with the old packed decoding (frame top in the upper half) miscounts.
spawn cpp_violation v2-frame-walk-packed-top LP64 64 v2_frame_walk objects.h \
  "count-only walk needs no bytecodes or callback" \
  "word v2_frame_top() const { return v2_frame_top_word(); }" "word v2_frame_top() const { return v2_frame_top_word() >> 16; }"
spawn cpp_violation v2-frame-walk-packed-top ILP32 32 v2_frame_walk objects.h \
  "count-only walk needs no bytecodes or callback" \
  "word v2_frame_top() const { return v2_frame_top_word(); }" "word v2_frame_top() const { return v2_frame_top_word() >> 16; }"
spawn cpp_equivalence stack-records LP64 64 stack_records
spawn cpp_equivalence stack-records ILP32 32 stack_records
spawn cpp_equivalence task-stack-init LP64 64 task_stack_init
spawn cpp_equivalence task-stack-init ILP32 32 task_stack_init
spawn cpp_equivalence prepare-process-v2 LP64 64 prepare_process_v2
spawn cpp_equivalence prepare-process-v2 ILP32 32 prepare_process_v2
spawn cpp_equivalence initial-task-capacity LP64 64 initial_task_capacity
spawn cpp_equivalence initial-task-capacity ILP32 32 initial_task_capacity
spawn cpp_equivalence initial-task-capacity-freertos ILP32 32 initial_task_capacity -DTOIT_FREERTOS
instance_allocation() {
  local label="$1" abi="$2" bits="$3" harness="$4" name="$1/$2"
  shift 4
  filtered_out "$label" "$abi" && return 0
  local inc="$ACXX_WORK/$label-$bits"
  mkdir -p "$inc" || return 1
  awk '{ replaced += sub(/Utils::fill_words<Object\*>\(fields,/, "apply_field_fill(fields,"); print }
       END { if (replaced != 1) exit 1 }' "$REPO_ROOT/src/heap.cc" > "$inc/instance_heap.inc" || return 1
  if [[ "$harness" == allocate_task ]]; then
    # Retain the native constructor and bump/refusal decision. The fixture
    # asserts that neither slow-path provider is reached under pending GC.
    awk '/^OldSpace::OldSpace\(/ { ctor=1; ctors++ }
         /^uword OldSpace::allocate\(/ { alloc=1; allocs++ }
         ctor || alloc { print }
         ctor && /\{\}$/ { ctor=0 }
         alloc && /^}/ { alloc=0 }
         END { if (ctors != 1 || allocs != 1 || ctor || alloc) exit 1 }' \
      "$REPO_ROOT/src/third_party/dartino/object_memory_mark_sweep.cc" > "$inc/task_old_bump.inc" || return 1
  fi
  cpp_equivalence "$label" "$abi" "$bits" "$harness" "-I$inc" "$@"
}
spawn cpp_equivalence fresh-stack LP64 64 fresh_stack --unwind 10
spawn cpp_equivalence fresh-stack ILP32 32 fresh_stack --unwind 10
# With the previous version's tag a format-2 reservation is not recognized
# (format note 23) and its slots stay uninitialized: the harness must bite.
spawn cpp_violation fresh-stack-old-tag LP64 64 fresh_stack program.h \
  "initialize all slots on every successful format-2 reservation" \
  "bytecodes.data()[2] == 'C' && bytecodes.data()[3] == '3';" "bytecodes.data()[2] == 'C' && bytecodes.data()[3] == '2';" \
  --unwind 10
spawn cpp_violation fresh-stack-old-tag ILP32 32 fresh_stack program.h \
  "initialize all slots on every successful format-2 reservation" \
  "bytecodes.data()[2] == 'C' && bytecodes.data()[3] == '3';" "bytecodes.data()[2] == 'C' && bytecodes.data()[3] == '2';" \
  --unwind 10
spawn instance_allocation instance-allocation LP64 64 instance_allocation
spawn instance_allocation instance-allocation ILP32 32 instance_allocation
spawn instance_allocation task-all-fields LP64 64 allocate_task -DCXXV_SYMBOLIC_FIELDS --unwind 10
spawn instance_allocation task-all-fields ILP32 32 allocate_task -DCXXV_SYMBOLIC_FIELDS --unwind 10
spawn instance_allocation task-retry-fields LP64 64 allocate_task -DCXXV_SYMBOLIC_FIELDS -DCXXV_TASK_RETRY --unwind 10
spawn instance_allocation task-retry-fields ILP32 32 allocate_task -DCXXV_SYMBOLIC_FIELDS -DCXXV_TASK_RETRY --unwind 10
spawn instance_allocation allocate-task LP64 64 allocate_task --unwind 10
spawn instance_allocation allocate-task ILP32 32 allocate_task --unwind 10
spawn cpp_equivalence task-start LP64 64 task_start
spawn cpp_equivalence task-start ILP32 32 task_start
spawn cpp_equivalence task-transfer LP64 64 task_transfer -DRAW
spawn cpp_equivalence task-transfer ILP32 32 task_transfer -DRAW
spawn cpp_equivalence mailbox-room LP64 64 mailbox_room
spawn cpp_equivalence mailbox-room ILP32 32 mailbox_room
spawn cpp_equivalence mailbox-delivery LP64 64 mailbox_delivery --unwind 4
spawn cpp_equivalence mailbox-delivery ILP32 32 mailbox_delivery --unwind 4
# In the ESP32 configuration (ESP32_CONFIG, above): the floor test of a
# queued message is the device's (the free system heap the VM reads, at
# least the floor), no simulated system heap; its mutant admits whatever the
# read.
spawn cpp_equivalence mailbox-delivery ILP32-esp32 32 mailbox_delivery "${ESP32_CONFIG[@]}" --unwind 4
spawn cpp_violation mailbox-delivery-esp32-floor ILP32-esp32 32 mailbox_delivery process.cc \
  "admit exactly when mailbox and requested reply grant permit, retaining ownership on rejection" \
  "bool allowed = system_free_bytes() >= floor;" "bool allowed = system_free_bytes() >= 0;" \
  "${ESP32_CONFIG[@]}" --unwind 4
spawn cpp_equivalence mailbox-removal LP64 64 mailbox_removal
spawn cpp_equivalence mailbox-removal ILP32 32 mailbox_removal
# The mailbox quotas over every sequence of operations (docs/sandbox-
# guarantee.md, "Messages: bounded mailbox"): the inductive step of the
# invariant (mailbox_quota.h) for the three public operations, the
# refused reply's error reply under its hypothesis (CXXV_REPLY_NOTICE),
# and the first three operations of a new process (the base case).
spawn cpp_equivalence mailbox-quota-step LP64 64 mailbox_quota_step --unwind 4
spawn cpp_equivalence mailbox-quota-step ILP32 32 mailbox_quota_step --unwind 4
spawn cpp_equivalence mailbox-quota-notice LP64 64 mailbox_quota_step -DCXXV_REPLY_NOTICE --unwind 4
spawn cpp_equivalence mailbox-quota-notice ILP32 32 mailbox_quota_step -DCXXV_REPLY_NOTICE --unwind 4
spawn cpp_equivalence mailbox-quota-run LP64 64 mailbox_quota_run --unwind 5
spawn cpp_equivalence mailbox-quota-run ILP32 32 mailbox_quota_run --unwind 5
# Mutants: a restricted sender admitted one message beyond its quota, and
# a removal that does not refund the restricted bytes.
spawn cpp_violation mailbox-quota-restricted-room LP64 64 mailbox_quota_step process.cc \
  "the restricted senders' messages stay within the restricted quotas" \
  "mailbox_has_room(restricted_count_, 1," "mailbox_has_room(restricted_count_, 0," --unwind 4
spawn cpp_violation mailbox-quota-restricted-room ILP32 32 mailbox_quota_step process.cc \
  "the restricted senders' messages stay within the restricted quotas" \
  "mailbox_has_room(restricted_count_, 1," "mailbox_has_room(restricted_count_, 0," --unwind 4
spawn cpp_violation mailbox-quota-refund LP64 64 mailbox_quota_step process.cc \
  "the counters are the charges of the queued messages" \
  "restricted_bytes_ -= size;" "restricted_bytes_ -= 0;" --unwind 4
spawn cpp_violation mailbox-quota-refund ILP32 32 mailbox_quota_step process.cc \
  "the counters are the charges of the queued messages" \
  "restricted_bytes_ -= size;" "restricted_bytes_ -= 0;" --unwind 4
# In the ESP32 configuration (device_esp32 in model-check-jobs.sh): the
# refund mutant for the step and the base case, and the error replies'
# count allowance taken out for the notice.
spawn cpp_violation mailbox-quota-refund ILP32-esp32 32 mailbox_quota_step process.cc \
  "the counters are the charges of the queued messages" \
  "restricted_bytes_ -= size;" "restricted_bytes_ -= 0;" "${ESP32_CONFIG[@]}" --unwind 4
spawn cpp_violation mailbox-quota-run-refund ILP32-esp32 32 mailbox_quota_run process.cc \
  "the counters are the charges of the queued messages" \
  "restricted_bytes_ -= size;" "restricted_bytes_ -= 0;" "${ESP32_CONFIG[@]}" --unwind 5
spawn cpp_violation mailbox-quota-notice-allowance ILP32-esp32 32 mailbox_quota_step process.cc \
  "the mailbox stays within the receiver's quotas and the error replies' allowance" \
  "mailbox_count_ >= count_quota * factor + REPLY_NOTICE_ALLOWANCE) {" "false) {" \
  "${ESP32_CONFIG[@]}" -DCXXV_REPLY_NOTICE --unwind 4
# The heap accounting invariant of a process with a heap quota (docs/
# sandbox-guarantee.md, "Heap: the accounting invariant"; harness
# heap_quota.h): the inductive step for each entry point that changes a
# counter (heap_quota_step: GROW, EXTERNAL, REFUND, LIMIT with the collector
# by its contract, RECEIVE with the receipt's admission: since branch
# fix/receive-quota no hypothesis H-RECV), the base case (heap_quota_run: a
# new process and two operations), the floor at the two allocation sites
# that check it (CXXV_HEAP_FLOOR) and the slack's witness (CXXV_NO_SLACK).
# heap_quota_inc SRC INC extracts
# the functions under test that live in files whose other functions the
# harness replaces by contracts (the collector, the bump allocators).
heap_quota_inc() {
  local src="$1" inc="$2"
  mkdir -p "$inc" || return 1
  {
    awk '/^TwoSpaceHeap::TwoSpaceHeap\(|^word TwoSpaceHeap::max_external_allocation\(|^Process\* TwoSpaceHeap::process\(|^HeapObject\* TwoSpaceHeap::allocate\(|^HeapObject\* TwoSpaceHeap::new_space_allocation_failure\(|^void TwoSpaceHeap::record_direct_old_allocation\(/ { active=1; found++ }
         /^static const uword MINIMUM_POST_GC_SPACE = TOIT_PAGE_SIZE >> 1;$/ { print; found++ }
         active { print }
         active && /^}$/ { active=0 }
         END { if (found != 7 || active) exit 1 }' "$src/third_party/dartino/two_space_heap.cc" &&
    awk '/^OldSpace::OldSpace\(/ { ctor=1; found++ }
         ctor { print; if (/\{\}$/) ctor=0; next }
         /^static uword promotion_chunk_size\(|^uword OldSpace::allocate_in_new_chunk\(/ { active=1; found++ }
         active { print }
         active && /^}$/ { active=0 }
         /^uword OldSpace::used\(\) const \{.*}$/ { print; found++ }
         END { if (found != 4 || active || ctor) exit 1 }' "$src/third_party/dartino/object_memory_mark_sweep.cc" &&
    awk '/^uint8\* ByteArray::neuter\(/ { active=1; found++ }
         active { print }
         active && /^}$/ { active=0 }
         END { if (found != 1 || active) exit 1 }' "$src/objects_runtime.cc" &&
    awk '/^#ifndef TOIT_SANDBOX_RUST_GC$/ { guard=1 }
         guard && /^void VmFinalizerNode::free_external_memory\(\) \{$/ { active=1; found++; print "#ifndef TOIT_SANDBOX_RUST_GC" }
         active { print }
         active && /^}$/ { active=0; guard=0; print "#endif" }
         /^#else/ { guard=0 }
         END { if (found != 1 || active) exit 1 }' "$src/heap_roots.cc" &&
    awk '/^void CallableFinalizerNode::charge\(ObjectHeap\* heap\) \{$|^CallableFinalizerNode::~CallableFinalizerNode\(\) \{$/ { active=1; found++ }
         active { print }
         active && /^}$/ { active=0 }
         END { if (found != 2 || active) exit 1 }' "$src/heap_roots.cc" &&
    awk '/^ExternalAdmission MessageDecoder::register_external_allocations\(\) \{$/ { active=1; found++ }
         active { print }
         active && /^}$/ { active=0 }
         END { if (found != 1 || active) exit 1 }' "$src/messaging.cc"
  } > "$inc/heap_quota.inc" &&
  # The proved collector's configuration (TOIT_SANDBOX_RUST_GC: the copying
  # mode of src/sandbox_gc.cc; heap_quota.h "THE COPYING MODE"): the copying
  # space's growth, its allocation window, the limit of trusted heaps, and
  # the variant of the external refund that the glue splits.
  awk '/^void TwoSpaceHeap::copying_cut_window\(\) \{$|^uword TwoSpaceHeap::copying_allocate_slow\(uword size\) \{$|^word TwoSpaceHeap::rust_gc_adjust_limit\(/ { active=1; found++ }
       active { print }
       active && /^}$/ { active=0 }
       END { if (found != 3 || active) exit 1 }' "$src/sandbox_gc.cc" > "$inc/heap_quota_copying.inc" &&
  awk '/^#ifndef TOIT_SANDBOX_RUST_GC$/ { guard=1 }
       guard && /^#else$/ { variant=1; guard=0; next }
       variant && /^#endif/ { variant=0 }
       variant && /^void VmFinalizerNode::(free_external_memory|external_memory)\(/ { active=1; found++ }
       active { print }
       active && /^}$/ { active=0 }
       END { if (found != 3 || active) exit 1 }' "$src/heap_roots.cc" > "$inc/heap_quota_rust.inc"
}
# heap_quota KIND JOB ABI BITS HARNESS [ARGS...]: KIND equivalence (the
# properties hold) or finding (PROPERTY first in ARGS: the violation is
# found); the extraction from src/ (or CXXV_SRC) into the job's own
# directory first.
heap_quota() {
  local kind="$1" job="$2" abi="$3" bits="$4" harness="$5" name="$2/$3"
  shift 5
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/$job-$(abi_tag "$abi" "$bits")"
  rm -rf "$inc"
  heap_quota_inc "${CXXV_SRC:-$REPO_ROOT/src}" "$inc" || { echo "FAIL  $name: the functions under test are not found once each"; return 1; }
  if [ "$kind" = finding ]; then
    local property="$1"
    shift
    cpp_finding "$job" "$abi" "$bits" "$harness" "$property" "-I$inc" "$@"
  else
    cpp_equivalence "$job" "$abi" "$bits" "$harness" "-I$inc" "$@"
  fi
}
# heap_quota_mutant JOB ABI BITS HARNESS FILE PROPERTY FROM TO [OPTIONS...].
heap_quota_mutant() {
  local job="$1" abi="$2" bits="$3" harness="$4" file="$5" property="$6" from="$7" to="$8"
  shift 8
  # Not selected (filter, tier): leave the inputs of a run that selects it.
  mc_select "$job/$abi" || return 0
  local inc="$ACXX_WORK/$job-$(abi_tag "$abi" "$bits")"
  rm -rf "$inc"
  MUTANT_PREPARE="heap_quota_inc {SRC} $inc" cpp_violation "$job" "$abi" "$bits" "$harness" "$file" \
    "$property" "$from" "$to" "-I$inc" "$@"
}
# The widths: LP64 and ILP32 with the hosts' 32 KB pages, and ILP32-4k
# (branch fix/receive-quota-ilp32) with the devices' 4 KB pages: the 32-bit
# host build with TOIT_HOST_SMALL_PAGES (src/top_small_pages.h), the same
# word width and page size as the devices; the devices' TOIT_FREERTOS
# branches of these files (the floor's Kconfig values and free-heap count,
# no simulated system heap) are not compiled. Before, every heap-quota job
# had 32 KB pages, ILP32 too.
for abi in LP64:64 ILP32:32 ILP32-4k:32; do
  a="${abi%:*}" b="${abi#*:}"
  pages=()
  if [ "$a" = ILP32-4k ]; then pages=(-DTOIT_HOST_SMALL_PAGES); fi
  HEAP_GROW=("${pages[@]}" -DCXXV_HEAP_OPS=1 --unwind 3)
  HEAP_EXTERNAL=("${pages[@]}" -DCXXV_HEAP_OPS=2 --unwind 3)
  HEAP_REFUND=("${pages[@]}" -DCXXV_HEAP_OPS=4 --unwind 3)
  HEAP_LIMIT=("${pages[@]}" -DCXXV_HEAP_OPS=8 --unwind 3)
  HEAP_RECEIVE=("${pages[@]}" -DCXXV_HEAP_OPS=16 --unwind 9)
  HEAP_RUN=("${pages[@]}" --unwind 4)
  HEAP_NODE=("${pages[@]}" -DCXXV_HEAP_OPS=32 --unwind 3)
  spawn heap_quota equivalence heap-quota-grow "$a" "$b" heap_quota_step "${HEAP_GROW[@]}"
  spawn heap_quota equivalence heap-quota-external "$a" "$b" heap_quota_step "${HEAP_EXTERNAL[@]}"
  spawn heap_quota equivalence heap-quota-refund "$a" "$b" heap_quota_step "${HEAP_REFUND[@]}"
  spawn heap_quota equivalence heap-quota-limit "$a" "$b" heap_quota_step "${HEAP_LIMIT[@]}"
  spawn heap_quota equivalence heap-quota-receive-admitted "$a" "$b" heap_quota_step "${HEAP_RECEIVE[@]}"
  spawn heap_quota equivalence heap-quota-run "$a" "$b" heap_quota_run "${HEAP_RUN[@]}"
  spawn heap_quota equivalence heap-quota-floor-grow "$a" "$b" heap_quota_step -DCXXV_HEAP_FLOOR "${HEAP_GROW[@]}"
  spawn heap_quota equivalence heap-quota-floor-external "$a" "$b" heap_quota_step -DCXXV_HEAP_FLOOR "${HEAP_EXTERNAL[@]}"
  # The callable finalizer nodes (branch proofs/uncharged-memory): charged
  # while they exist, admitted against the quota and the floor; the mutants
  # take the admission, the refund and the floor check out.
  spawn heap_quota equivalence heap-quota-node "$a" "$b" heap_quota_step "${HEAP_NODE[@]}"
  spawn heap_quota equivalence heap-quota-floor-node "$a" "$b" heap_quota_step -DCXXV_HEAP_FLOOR "${HEAP_NODE[@]}"
  spawn heap_quota_mutant heap-quota-node-unadmitted "$a" "$b" heap_quota_step heap.cc \
    "the heap stays within its quota" \
    "if (!admit_callable_finalizer_node()) return false;" "" \
    "${HEAP_NODE[@]}"
  spawn heap_quota_mutant heap-quota-node-refund-lost "$a" "$b" heap_quota_step heap_roots.cc \
    "the external counter is the sum of the live registrations" \
    "heap_->unregister_external_allocation(CALLABLE_FINALIZER_NODE_BYTES);" "" \
    "${HEAP_NODE[@]}"
  spawn heap_quota_mutant heap-quota-floor-node-skipped "$a" "$b" heap_quota_step heap.cc \
    "a sandbox's heap growth leaves the floor and the growth headroom free" \
    "!process->sandbox_floor_allows(CALLABLE_FINALIZER_NODE_BYTES)" "false" \
    -DCXXV_HEAP_FLOOR "${HEAP_NODE[@]}"
  # The slack (the initial page of a heap whose quota is below one page)
  # is needed: with the bound M itself a new heap exceeds it.
  spawn heap_quota finding heap-quota-slack "$a" "$b" heap_quota_run "the heap stays within its quota" \
    -DCXXV_NO_SLACK "${HEAP_RUN[@]}"
  # Mutants: one allocation admitted a page past the limit (where the room
  # plus a page is a word: since the limit is at most M, branch
  # fix/receive-quota, ESBMC otherwise found the overflow of the mutant's
  # addition first on ILP32); a refund that
  # forgets the external counter; a pending limit not capped by the quota;
  # a new process without the quota's pending limit; the floor skipped at
  # each of the two allocation sites.
  spawn heap_quota_mutant heap-quota-past-limit "$a" "$b" heap_quota_step heap.cc \
    "the heap stays within its quota" \
    "return limit_ - static_cast<word>(total);" "return limit_ - static_cast<word>(total) + (limit_ - static_cast<word>(total) <= INTPTR_MAX - TOIT_PAGE_SIZE ? TOIT_PAGE_SIZE : 0);" \
    "${HEAP_GROW[@]}"
  spawn heap_quota_mutant heap-quota-external-past-limit "$a" "$b" heap_quota_step process.h \
    "the heap stays within its quota" \
    "bool result = size >= 0 && size <= max;" "bool result = size >= 0 && size - 1 <= max;" \
    "${HEAP_EXTERNAL[@]}"
  spawn heap_quota_mutant heap-quota-refund-lost "$a" "$b" heap_quota_step heap.cc \
    "the external counter is the sum of the live registrations" \
    "uword before = external_memory_.fetch_sub(released);" "uword before = external_memory_.fetch_sub(0);" \
    "${HEAP_REFUND[@]}"
  spawn heap_quota_mutant heap-quota-pending-cap "$a" "$b" heap_quota_step heap.cc \
    "the limits stay within the quota" \
    "if (next > max_heap_size_) next = max_heap_size_;" "" \
    "${HEAP_LIMIT[@]}"
  spawn heap_quota_mutant heap-quota-run-pending "$a" "$b" heap_quota_run process.cc \
    "the first pending limit is the quota or four pages" \
    "    object_heap_.update_pending_limit();" "" "${HEAP_RUN[@]}"
  # The first limit left at the ObjectHeap constructor's two pages (section 7
  # item 15 of docs/sandbox-guarantee.md, before branch fix/receive-quota).
  spawn heap_quota_mutant heap-quota-run-first-limit "$a" "$b" heap_quota_run process.cc \
    "the first limit is the pending limit, computed after the quota is installed" \
    "object_heap_.limit_ = object_heap_.pending_limit_;" "" "${HEAP_RUN[@]}"
  spawn heap_quota_mutant heap-quota-floor-grow-skipped "$a" "$b" heap_quota_step third_party/dartino/two_space_heap.cc \
    "a sandbox's heap growth leaves the floor and the growth headroom free" \
    "return (room >= 0 && room < result) ? room : result;" "return result;" \
    -DCXXV_HEAP_FLOOR "${HEAP_GROW[@]}"
  spawn heap_quota_mutant heap-quota-floor-external-skipped "$a" "$b" heap_quota_step process.h \
    "a sandbox's heap growth leaves the floor and the growth headroom free" \
    "!process_->sandbox_floor_allows(length)" "false" \
    -DCXXV_HEAP_FLOOR "${HEAP_EXTERNAL[@]}"
  # The receipt's admission (branch fix/receive-quota): taken out, a
  # message's blocks exceed the quota (the finding heap-quota-receive was
  # this, before the fix); a message refused for good one page early,
  # although it could fit.
  spawn heap_quota_mutant heap-quota-receive-unchecked "$a" "$b" heap_quota_step process.cc \
    "the heap stays within its quota" \
    "if (!should_allow_external_allocation(total)) return EXTERNALS_NO_ROOM;" "" \
    "${HEAP_RECEIVE[@]}"
  spawn heap_quota_mutant heap-quota-receive-never-fit-early "$a" "$b" heap_quota_step process.cc \
    "a message refused for good could never fit: its blocks exceed the quota less the heap's page" \
    "total > max - TOIT_PAGE_SIZE) return EXTERNALS_NEVER_FIT;" "total > max - 2 * TOIT_PAGE_SIZE) return EXTERNALS_NEVER_FIT;" \
    "${HEAP_RECEIVE[@]}"
  # The page size (ILP32-4k only: with 32 KB pages this mutant is the
  # original text's meaning): the never-fit bound with the hosts' 32 KB page
  # instead of the heap's own, which on a device would drop a message whose
  # blocks fit (between the quota less 32 KB and the quota less 4 KB).
  if [ "$a" = ILP32-4k ]; then
    spawn heap_quota_mutant heap-quota-receive-never-fit-host-page "$a" "$b" heap_quota_step process.cc \
      "a message refused for good could never fit: its blocks exceed the quota less the heap's page" \
      "total > max - TOIT_PAGE_SIZE) return EXTERNALS_NEVER_FIT;" "total > max - TOIT_PAGE_SIZE_64) return EXTERNALS_NEVER_FIT;" \
      "${HEAP_RECEIVE[@]}"
  fi
done
# The floor in the ESP32 configuration (ILP32-esp32, branch
# audit/device-config-coverage; ../harness/device_esp32.h): the firmware's
# platform macros, so that process.cc compiles its TOIT_ESP32 branches (the
# floor, the growth headroom and the start reserve from Kconfig, every value
# of their ranges; the free system heap from heap_caps_get_free_size, any
# value at each call; no simulated system heap), 32-bit words and 4 KB
# pages. The jobs above have the hosts' floor (the -X flags and the
# simulated system heap). The property is per step (heap_quota.h S9): each
# page and each external buffer leaves the floor plus the growth headroom
# free in the free system heap the VM read for it. The invariant jobs need
# no such variant: there the floor only refuses growth, and the hosts'
# symbolic floor settings give the room every value the device's can.
spawn heap_quota equivalence heap-quota-floor-grow ILP32-esp32 32 heap_quota_step -DCXXV_HEAP_FLOOR "${ESP32_CONFIG[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
spawn heap_quota equivalence heap-quota-floor-external ILP32-esp32 32 heap_quota_step -DCXXV_HEAP_FLOOR "${ESP32_CONFIG[@]}" -DCXXV_HEAP_OPS=2 --unwind 3
spawn heap_quota equivalence heap-quota-floor-node ILP32-esp32 32 heap_quota_step -DCXXV_HEAP_FLOOR "${ESP32_CONFIG[@]}" -DCXXV_HEAP_OPS=32 --unwind 3
# The hosts' floor mutants, here too; and the device branches': the floor
# setting taken as bytes instead of KB, the growth headroom dropped.
spawn heap_quota_mutant heap-quota-floor-grow-skipped ILP32-esp32 32 heap_quota_step third_party/dartino/two_space_heap.cc \
  "a sandbox's heap growth leaves the floor and the growth headroom free" \
  "return (room >= 0 && room < result) ? room : result;" "return result;" \
  -DCXXV_HEAP_FLOOR "${ESP32_CONFIG[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
spawn heap_quota_mutant heap-quota-floor-external-skipped ILP32-esp32 32 heap_quota_step process.h \
  "a sandbox's heap growth leaves the floor and the growth headroom free" \
  "!process_->sandbox_floor_allows(length)" "false" \
  -DCXXV_HEAP_FLOOR "${ESP32_CONFIG[@]}" -DCXXV_HEAP_OPS=2 --unwind 3
spawn heap_quota_mutant heap-quota-floor-node-skipped ILP32-esp32 32 heap_quota_step heap.cc \
  "a sandbox's heap growth leaves the floor and the growth headroom free" \
  "!process->sandbox_floor_allows(CALLABLE_FINALIZER_NODE_BYTES)" "false" \
  -DCXXV_HEAP_FLOOR "${ESP32_CONFIG[@]}" -DCXXV_HEAP_OPS=32 --unwind 3
spawn heap_quota_mutant heap-quota-floor-esp32-kconfig-unit ILP32-esp32 32 heap_quota_step process.cc \
  "a sandbox's heap growth leaves the floor and the growth headroom free" \
  "return static_cast<word>(CONFIG_TOIT_SANDBOX_HEAP_FLOOR_KB) * KB;" "return static_cast<word>(CONFIG_TOIT_SANDBOX_HEAP_FLOOR_KB);" \
  -DCXXV_HEAP_FLOOR "${ESP32_CONFIG[@]}" -DCXXV_HEAP_OPS=2 --unwind 3
spawn heap_quota_mutant heap-quota-floor-esp32-no-headroom ILP32-esp32 32 heap_quota_step process.cc \
  "a sandbox's heap growth leaves the floor and the growth headroom free" \
  "return static_cast<word>(CONFIG_TOIT_SANDBOX_GROWTH_HEADROOM_KB) * KB;" "return 0;" \
  -DCXXV_HEAP_FLOOR "${ESP32_CONFIG[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
# The invariant jobs whose code under test has the floor's device branches
# (sandbox_heap_room on the Kconfig floor and heap_caps's free size: GROW,
# EXTERNAL, the base case), in the ESP32 configuration too (branch
# proofs/audit-leftovers; device-coverage.txt had them "reviewed": the floor
# only refuses), with a mutant each.
spawn heap_quota equivalence heap-quota-grow ILP32-esp32 32 heap_quota_step "${ESP32_CONFIG[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
spawn heap_quota equivalence heap-quota-external ILP32-esp32 32 heap_quota_step "${ESP32_CONFIG[@]}" -DCXXV_HEAP_OPS=2 --unwind 3
spawn heap_quota equivalence heap-quota-node ILP32-esp32 32 heap_quota_step "${ESP32_CONFIG[@]}" -DCXXV_HEAP_OPS=32 --unwind 3
spawn heap_quota equivalence heap-quota-run ILP32-esp32 32 heap_quota_run "${ESP32_CONFIG[@]}" --unwind 4
spawn heap_quota_mutant heap-quota-past-limit ILP32-esp32 32 heap_quota_step heap.cc \
  "the heap stays within its quota" \
  "return limit_ - static_cast<word>(total);" "return limit_ - static_cast<word>(total) + (limit_ - static_cast<word>(total) <= INTPTR_MAX - TOIT_PAGE_SIZE ? TOIT_PAGE_SIZE : 0);" \
  "${ESP32_CONFIG[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
spawn heap_quota_mutant heap-quota-external-past-limit ILP32-esp32 32 heap_quota_step process.h \
  "the heap stays within its quota" \
  "bool result = size >= 0 && size <= max;" "bool result = size >= 0 && size - 1 <= max;" \
  "${ESP32_CONFIG[@]}" -DCXXV_HEAP_OPS=2 --unwind 3
spawn heap_quota_mutant heap-quota-run-pending ILP32-esp32 32 heap_quota_run process.cc \
  "the first pending limit is the quota or four pages" \
  "    object_heap_.update_pending_limit();" "" "${ESP32_CONFIG[@]}" --unwind 4
# The allocators' out-of-memory clause (branch proofs/heap-bound; the core's
# ffi::Allocator, whose heap view carries the counters): an external
# allocation that fails keeps its charge.
spawn heap_quota_mutant heap-quota-failed-external-charge ILP32 32 heap_quota_step process.h \
  "a failed allocation leaves the counters as they were" \
  "process_->unregister_external_allocation(size_);" "process_->unregister_external_allocation(0);" \
  -DCXXV_HEAP_OPS=2 --unwind 3
# The heap accounting in the proved collector's configuration (branch
# proofs/heap-bound; harness heap_quota_rust): TOIT_SANDBOX_RUST_GC with
# TOIT_SANDBOX_COPYING_HEAP, as CMake and Kconfig define them together. The
# copying mode's growth (copying_allocate_slow), its external allocation
# (the header from the copying space), the glue's refund and the limit with
# the collection by its contract H-GC-R (a hypothesis: a job of the glue,
# SandboxRustCollector::collect, ran out of memory in the finalizer lists'
# surgery). RECEIVE is heap_quota_step's: its code under test has no branch
# on these options and reaches no allocation.
RUST_GC_CONFIG=(-DTOIT_SANDBOX_COPYING_HEAP -DTOIT_SANDBOX_RUST_GC)
for abi in LP64:64 ILP32:32 ILP32-4k:32 ILP32-esp32:32; do
  a="${abi%:*}" b="${abi#*:}"
  cfg=("${RUST_GC_CONFIG[@]}")
  if [ "$a" = ILP32-4k ]; then cfg+=(-DTOIT_HOST_SMALL_PAGES); fi
  if [ "$a" = ILP32-esp32 ]; then cfg+=("${ESP32_CONFIG[@]}"); fi
  spawn heap_quota equivalence heap-quota-rust-grow "$a" "$b" heap_quota_rust "${cfg[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
  spawn heap_quota equivalence heap-quota-rust-external "$a" "$b" heap_quota_rust "${cfg[@]}" -DCXXV_HEAP_OPS=2 --unwind 3
  spawn heap_quota equivalence heap-quota-rust-step "$a" "$b" heap_quota_rust "${cfg[@]}" -DCXXV_HEAP_OPS=12 --unwind 3
  # Mutants: a page taken whatever the room; a page taken but not added to
  # the space; a failed external allocation that keeps its charge; the
  # allocation of the copying mode sent to the generational heap (the old
  # space grows); the glue's refund of a string one byte short; the limit
  # of a trusted heap not capped by the quota.
  spawn heap_quota_mutant heap-quota-rust-room "$a" "$b" heap_quota_rust sandbox_gc.cc \
    "the heap stays within its quota" \
    "  word room = max_external_allocation();" "  word room = max_external_allocation() < 0 ? 0 : TOIT_PAGE_SIZE;" \
    "${cfg[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
  # The finding of branch proofs/heap-bound, put back: the size guard of
  # copying_allocate_slow written as a sum that wraps (a size within
  # SENTINEL_SIZE of the word's top took a page, then failed in it).
  spawn heap_quota_mutant heap-quota-rust-size-wrap "$a" "$b" heap_quota_rust sandbox_gc.cc \
    "a failed allocation leaves the counters as they were" \
    "if (size >= static_cast<uword>(TOIT_PAGE_SIZE) - SENTINEL_SIZE) return 0;" \
    "if (size + SENTINEL_SIZE >= static_cast<uword>(TOIT_PAGE_SIZE)) return 0;" \
    "${cfg[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
  spawn heap_quota_mutant heap-quota-rust-page-unlisted "$a" "$b" heap_quota_rust sandbox_gc.cc \
    "a page the copying space takes is added to it" \
    "  semi_space_.chunk_list_.append(chunk);" "" \
    "${cfg[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
  spawn heap_quota_mutant heap-quota-rust-failed-external-charge "$a" "$b" heap_quota_rust process.h \
    "a failed allocation leaves the counters as they were" \
    "process_->unregister_external_allocation(size_);" "process_->unregister_external_allocation(0);" \
    "${cfg[@]}" -DCXXV_HEAP_OPS=2 --unwind 3
  spawn heap_quota_mutant heap-quota-rust-old-space "$a" "$b" heap_quota_rust heap.h \
    "the copying heap keeps no old space and at least one page" \
    "if (two_space_heap_.is_copying()) return two_space_heap_.copying_allocate(byte_size);" "" \
    "${cfg[@]}" -DCXXV_HEAP_OPS=2 --unwind 3
  spawn heap_quota_mutant heap-quota-rust-refund-short "$a" "$b" heap_quota_rust heap_roots.cc \
    "the external counter is the sum of the live registrations" \
    "*accounting_size = string->length() + 1;" "*accounting_size = string->length();" \
    "${cfg[@]}" -DCXXV_HEAP_OPS=12 --unwind 3
  spawn heap_quota_mutant heap-quota-rust-trusted-limit "$a" "$b" heap_quota_rust sandbox_gc.cc \
    "the limits stay within the quota" \
    "if (max > 0 && wanted > max) wanted = max;" "" \
    "${cfg[@]}" -DCXXV_HEAP_OPS=12 --unwind 3
done
# The generations' build (CMake TOIT_SANDBOX_RUST_GC_GEN; in-force T1's E6
# and T2, verified/gc/GENERATIONAL.md 15.6 and 16.2): GROW with the
# generational branches of copying_allocate_slow compiled in (without
# TOIT_SANDBOX_RUST_GC_EXPERIMENT), from any generational state under
# H-GEN-FRESH (heap_quota_rust.cc: the window closed at the last old page's
# top, or open over its reopened tail with the full collection owed, the
# latter not modelled; reviewed): the invariant (A) to (E), the tail of the
# last old page reopened when the fresh page is refused (by the system heap
# or the pool; DEVICE-GEN.md section 28, a defect of hosts and devices until
# gc/gen-consolidated-3) or its tables are (gc/consolidated-fixes, review
# F1), the full collection owed after every placement in an old page's
# tail (E6), a refused page as its reason (F4: it compacts) and the closed
# bytes put back (F8). Mutants: the reopening at a refused page removed;
# the reopening at refused tables removed; the flag not set by either; the
# flag not set by the reopening at the heap's limit; the flag cleared by a
# refused young page; the reason not set by either reopening; the closed
# bytes not put back.
RUST_GC_GEN_CONFIG=("${RUST_GC_CONFIG[@]}" -DTOIT_SANDBOX_RUST_GC_GEN)
for abi in LP64:64 ILP32:32 ILP32-4k:32 ILP32-esp32:32; do
  a="${abi%:*}" b="${abi#*:}"
  cfg=("${RUST_GC_GEN_CONFIG[@]}")
  if [ "$a" = ILP32-4k ]; then cfg+=(-DTOIT_HOST_SMALL_PAGES); fi
  if [ "$a" = ILP32-esp32 ]; then cfg+=("${ESP32_CONFIG[@]}"); fi
  spawn heap_quota equivalence heap-quota-rust-gen-grow "$a" "$b" heap_quota_rust "${cfg[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
  spawn heap_quota_mutant heap-quota-rust-gen-no-reopen "$a" "$b" heap_quota_rust sandbox_gc.cc \
    "a refused fresh page reopens the last old page's tail when the object fits it" \
    $'    if (old_tail_fits) {\n      copying_closed_used_ -=' \
    $'    if (false) {\n      copying_closed_used_ -=' \
    "${cfg[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
  # gc/consolidated-fixes (review F1): the tables for a page more refused
  # return before the tail is tried (the code before the fix).
  spawn heap_quota_mutant heap-quota-rust-gen-tables-no-reopen "$a" "$b" heap_quota_rust sandbox_gc.cc \
    "a refused table growth reopens the last old page's tail when the object fits it" \
    $'        if (old_tail_fits) {\n          // No page without its tables' \
    $'        if (false) {\n          // No page without its tables' \
    "${cfg[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
  spawn heap_quota_mutant heap-quota-rust-gen-tables-not-owed "$a" "$b" heap_quota_rust sandbox_gc.cc \
    "an object placed in an old page's tail makes the next collection a full one" \
    "          rust_gen_full_next_ = true;  // E6, as below." "" \
    "${cfg[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
  # Review F4: the reopenings leave the reason of the full collection owed
  # unset (the code before the fix: it may sweep or evacuate).
  spawn heap_quota_mutant heap-quota-rust-gen-refused-why "$a" "$b" heap_quota_rust sandbox_gc.cc \
    "a refused page or table growth makes the next full collection one at a bound" \
    $'      rust_gen_tails_++;\n      rust_gc_why_ = WHY_NOPAGE;' "      rust_gen_tails_++;" \
    "${cfg[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
  spawn heap_quota_mutant heap-quota-rust-gen-tables-why "$a" "$b" heap_quota_rust sandbox_gc.cc \
    "a refused page or table growth makes the next full collection one at a bound" \
    "          rust_gc_why_ = WHY_NOPAGE;  // A refused page: the reason of the full collection owed (rust_sweep_decide)." "" \
    "${cfg[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
  # Review F8: the bytes closed before the page request not put back.
  spawn heap_quota_mutant heap-quota-rust-gen-closed-kept "$a" "$b" heap_quota_rust sandbox_gc.cc \
    "a reopened tail adds exactly the object to the used bytes" \
    "      copying_closed_used_ -= semi_space_.top_ - copying_current_chunk()->start();" "" \
    "${cfg[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
  spawn heap_quota_mutant heap-quota-rust-gen-refused-not-owed "$a" "$b" heap_quota_rust sandbox_gc.cc \
    "an object placed in an old page's tail makes the next collection a full one" \
    "      rust_gen_full_next_ = true;  // E6: the reopened tail's objects are not all old." "" \
    "${cfg[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
  spawn heap_quota_mutant heap-quota-rust-gen-limit-not-owed "$a" "$b" heap_quota_rust sandbox_gc.cc \
    "an object placed in an old page's tail makes the next collection a full one" \
    $'    rust_gen_full_next_ = true;\n    rust_gen_next_why_ = RUST_GEN_WHY_PAGE;\n    rust_gen_tails_++;' \
    $'    rust_gen_next_why_ = RUST_GEN_WHY_PAGE;\n    rust_gen_tails_++;' \
    "${cfg[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
  spawn heap_quota_mutant heap-quota-rust-gen-page-clears "$a" "$b" heap_quota_rust sandbox_gc.cc \
    "an allocation never clears the full collection owed" \
    "    rust_gen_full_next_ = true;  // No page: the next collection is a full one." \
    "    rust_gen_full_next_ = false;  // No page: the next collection is a full one." \
    "${cfg[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
done
# The hosts' evacuating build (CMake TOIT_SANDBOX_RUST_GC_EVACUATE with the
# sweep's; in force, verified/gc/EVACUATE.md 9.8): the collection by the
# evacuation variant of H-GC-R (heap_quota_rust.cc's stub: the pages kept
# at most those before, or with the external memory before the collection
# within the quota), which mc-mutants/gc-rebuild.sh's evacuation jobs check
# on the glue ("quota: ..."). Only the LIMIT step reaches the collection
# (REFUND as in heap-quota-rust-step); the hosts' widths only (no device has
# the build). The finding: the variant weakened by a page breaks the bound,
# so its quota disjunct is what keeps it.
RUST_GC_EVAC_CONFIG=("${RUST_GC_CONFIG[@]}" -DTOIT_SANDBOX_RUST_GC_SWEEP -DTOIT_SANDBOX_RUST_GC_EVACUATE)
for abi in LP64:64 ILP32:32 ILP32-4k:32; do
  a="${abi%:*}" b="${abi#*:}"
  cfg=("${RUST_GC_EVAC_CONFIG[@]}")
  if [ "$a" = ILP32-4k ]; then cfg+=(-DTOIT_HOST_SMALL_PAGES); fi
  spawn heap_quota equivalence heap-quota-rust-evac-step "$a" "$b" heap_quota_rust "${cfg[@]}" -DCXXV_HEAP_OPS=12 --unwind 3
  spawn heap_quota finding heap-quota-rust-evac-slack "$a" "$b" heap_quota_rust "the heap stays within its quota" \
    "${cfg[@]}" -DCXXV_HGCR_EV_SLACK=TOIT_PAGE_SIZE -DCXXV_HEAP_OPS=8 --unwind 3
  # The step's mutant in this configuration (as heap-quota-rust-trusted-limit).
  spawn heap_quota_mutant heap-quota-rust-evac-trusted-limit "$a" "$b" heap_quota_rust sandbox_gc.cc \
    "the limits stay within the quota" \
    "if (max > 0 && wanted > max) wanted = max;" "" \
    "${cfg[@]}" -DCXXV_HEAP_OPS=12 --unwind 3
done
# The start mark (branch proofs/audit-leftovers; harness sandbox_start.cc):
# Process::sandbox_start_check allows a sandboxed start exactly when there is
# no floor, or the program waits for no restart and the free system heap it
# read is at least floor + growth headroom + start bytes (mathematical sum);
# it changes no state and reads the free heap once. The hosts' -X flags and
# simulated system heap at every width and in the devices' page size and ABI;
# the firmware's Kconfig values and heap_caps count (ILP32-esp32).
SANDBOX_START_CONFIGS=("LP64 64" "ILP32 32" "ILP32-4k 32 -DTOIT_HOST_SMALL_PAGES"
  "ILP32-abi 32 ${DEVICE_ABI_FLAGS[*]}" "ILP32-esp32 32 ${ESP32_CONFIG[*]}")
for config in "${SANDBOX_START_CONFIGS[@]}"; do
  read -r -a words <<< "$config"
  spawn cpp_equivalence sandbox-start "${words[@]:0:2}" sandbox_start "${words[@]:2}"
  # Mutants in every configuration: the start bytes not counted (the start
  # mark is the growth mark), the growth headroom not counted.
  spawn cpp_violation sandbox-start-no-start-bytes "${words[@]:0:2}" sandbox_start process.cc \
    "a sandbox starts exactly when the free system heap keeps the floor, the growth headroom and the start bytes" \
    "} else if (free < mark || free - mark < start) {" "} else if (free < mark) {" "${words[@]:2}"
  spawn cpp_violation sandbox-start-no-headroom "${words[@]:0:2}" sandbox_start process.cc \
    "a sandbox starts exactly when the free system heap keeps the floor, the growth headroom and the start bytes" \
    "const int64 mark = static_cast<int64>(floor) + sandbox_growth_headroom();" "const int64 mark = floor;" "${words[@]:2}"
done
# The restart damper ignored; the mark in a word again (the overflow of two
# -X flags on a 32-bit host, fixed on this branch: docs/sandbox-guarantee.md
# section 7 item 15); the device's start setting taken as bytes, not KB.
spawn cpp_violation sandbox-start-no-damper LP64 64 sandbox_start process.cc \
  "a start is delayed exactly while its program waits for its restart" \
  "  if (delay_us > 0) {" "  if (false) {"
spawn cpp_violation sandbox-start-mark-overflow ILP32 32 sandbox_start process.cc \
  "arithmetic overflow on add" \
  "const int64 mark = static_cast<int64>(floor) + sandbox_growth_headroom();" "const word mark = floor + sandbox_growth_headroom();"
spawn cpp_violation sandbox-start-esp32-kconfig-unit ILP32-esp32 32 sandbox_start process.cc \
  "a sandbox starts exactly when the free system heap keeps the floor, the growth headroom and the start bytes" \
  "return static_cast<word>(CONFIG_TOIT_SANDBOX_START_KB) * KB;" "return static_cast<word>(CONFIG_TOIT_SANDBOX_START_KB);" \
  "${ESP32_CONFIG[@]}"
encoder_handoff() {
  local label="$1" harness="$2" abi="$3" bits="$4" name="$1/$3"
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/$label-$bits"
  mkdir -p "$inc" || return 1
  awk '/^uint8\* ByteArray::neuter\(/ { active=1; found++ }
       active { print }
       active && /^}$/ { active=0 }
       END { if (found != 1 || active) exit 1 }' "$REPO_ROOT/src/objects_runtime.cc" > "$inc/byte_array_neuter.inc" || return 1
  if [[ "$harness" == encoder_handoff ]]; then
    # The concrete flag operation is checked by byte-array-neuter. Observe
    # the exact receiver and order at this call site in the table proof.
    awk '/^uint8\* MessageEncoder::take_buffer\(/ { taking=1 }
         taking && /array->clear_has_active_finalizer\(\);/ { sub(/array->clear_has_active_finalizer\(\);/, "observe_finalizer_clear(array);"); calls++ }
         taking && /^}$/ { taking=0 }
         { print }
         END { if (calls != 1) exit 1 }' "$REPO_ROOT/src/messaging.cc" > "$inc/encoder_tables.inc" || return 1
  fi
  shift 4
  cpp_equivalence "$label" "$abi" "$bits" "$harness" "-I$inc" "$@"
}
spawn encoder_handoff encoder-handoff encoder_handoff LP64 64 --unwind 10
spawn encoder_handoff encoder-handoff encoder_handoff ILP32 32 --unwind 10
spawn encoder_handoff byte-array-neuter byte_array_neuter LP64 64
spawn encoder_handoff byte-array-neuter byte_array_neuter ILP32 32
# One transfer, no copies: the tag in the encoding, the table entry
# (copies of a pointer and a uint32, at most eight bytes), the header and
# a disposal of one block. Unwinding assertions remain on.
ipc_array_bounds=(--unwind 2 --unwindsetname __memcpy_impl:0:9,N@toit@S@MessageEncoder@write_cardinal:0:5,N@toit@S@MessageDecoder@read_cardinal_64:0:5)
spawn encoder_handoff ipc-transferred-array ipc_transferred_array LP64 64 "${ipc_array_bounds[@]}"
spawn encoder_handoff ipc-transferred-array ipc_transferred_array ILP32 32 "${ipc_array_bounds[@]}"
ipc_byte_array_visit() {
  local abi="$1" bits="$2" name="ipc-byte-array-visit/$1"
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/ipc-byte-array-visit-$bits"
  mkdir -p "$inc" || return 1
  awk '/^bool MessageEncoder::encode_(copy|byte_array)\(/ { active=1 }
       active && /write_uint8\(/ { sub(/write_uint8\(/, "visit_tag(this, "); tags++ }
       active && /write_cardinal\(/ { sub(/write_cardinal\(/, "visit_cardinal(this, "); lengths++ }
       active && /write_bytes\(/ { sub(/write_bytes\(/, "visit_bytes(this, "); contents++ }
       active && /write_block\(/ { sub(/write_block\(/, "visit_block(this, "); blocks++ }
       active && /data = malloc\(/ { sub(/malloc\(/, "allocate_copy("); allocations++ }
       active && /memcpy\(/ { sub(/memcpy\(/, "copy_payload("); copies++ }
       active && /^}$/ { active=0 }
       { print }
       END { if (allocations != 1 || copies != 1 || tags != 1 || lengths != 1 || contents != 1 || blocks != 2) exit 1 }' "$REPO_ROOT/src/messaging.cc" > "$inc/ipc_byte_array_visit.inc" || return 1
  cpp_equivalence ipc-byte-array-visit "$abi" "$bits" ipc_byte_array_visit "-I$inc" --unwind 9
}
spawn cpp_equivalence ipc-array-fields LP64 64 ipc_array_fields --unwind 9 --unwindsetname N@toit@S@MessageEncoder@write_cardinal:0:5,N@toit@S@MessageDecoder@read_cardinal_64:0:5
spawn cpp_equivalence ipc-array-fields ILP32 32 ipc_array_fields --unwind 9 --unwindsetname N@toit@S@MessageEncoder@write_cardinal:0:5,N@toit@S@MessageDecoder@read_cardinal_64:0:5
spawn ipc_byte_array_visit LP64 64
spawn ipc_byte_array_visit ILP32 32
ipc_scalar_leaf() {
  local suite="$1" harness="$2" abi="$3" bits="$4" name="$1/$3"
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/$suite-$bits"
  mkdir -p "$inc" || return 1
  # Assert that the scalar leaf never enters a compound value or blob path
  # (the disposal frees the table's blocks: it reads no encoding).
  awk '/^bool MessageEncoder::encode_(array|list_slice|list|map|byte_array|copy)\(/ { print; print "  CXXV_ASSERT(false, \"scalar encoding never enters a compound value\"); return false;"; enc++; next }
       /^Object\* MessageDecoder::decode_(array|map|string|byte_array)\(/ { print; print "  CXXV_ASSERT(false, \"scalar decoding never enters a compound value\"); return nullptr;"; dec++; next }
       { print }
       END { if (enc != 6 || dec != 4) exit 1 }' "$REPO_ROOT/src/messaging.cc" > "$inc/ipc_scalar_messaging.inc" || return 1
  local cardinal_iterations=2
  [[ "$suite" == ipc-smi ]] && cardinal_iterations=10
  cpp_equivalence "$suite" "$abi" "$bits" "$harness" "-I$inc" --unwind 2 \
      --unwindsetname "__memcpy_impl:0:9,N@toit@S@MessageEncoder@write_cardinal:0:$cardinal_iterations,N@toit@S@MessageDecoder@read_cardinal_64:0:$cardinal_iterations"
}
spawn cpp_equivalence ipc-cardinal-wire LP64 64 ipc_cardinal --unwind 10
spawn cpp_equivalence ipc-cardinal-wire ILP32 32 ipc_cardinal --unwind 5
spawn ipc_scalar_leaf ipc-smi ipc_smi LP64 64
spawn ipc_scalar_leaf ipc-smi ipc_smi ILP32 32
spawn ipc_scalar_leaf ipc-fixed-scalar ipc_fixed_scalar LP64 64
spawn ipc_scalar_leaf ipc-fixed-scalar ipc_fixed_scalar ILP32 32
# process_send_model SRC INC: the inputs of the process-send-body harness
# from the sources SRC (a copy of src/ of links, src/ or a mutant's) into
# INC. ESBMC 8.6 does not run a destructor defined outside its class at the
# end of a local's scope (CXX-VERIFICATION-PILOT.md, T4: the encoder's buffer
# would never be released), so SRC/messaging.h becomes a file whose
# ~MessageEncoder is defined in the class, with the body of
# src/messaging.cc's definition (the harness counts what it frees). Its
# loop over the copied blocks (none: copied_count_ stays 0, which ESBMC's
# symbolic execution does not see without a bound) is unwound once; the
# unwinding assertion checks that once is enough.
PROCESS_SEND_UNWIND='N@toit@S@MessageEncoder@~MessageEncoder:0:1'
process_send_model() {
  local src="$1" inc="$2"
  mkdir -p "$inc" || return 1
  awk '/^PRIMITIVE\(process_send\) \{/ { active=1; found++ }
       active { print }
       active && /^}$/ { active=0 }
       END { if (found != 1 || active) exit 1 }' "$src/primitive_core.cc" > "$inc/process_send.inc" || return 1
  # The encoder's constructor and finish (to the closing brace of the
  # function), and the SystemMessage constructor (a one-line body).
  awk '/^MessageEncoder::MessageEncoder\(Process\*/ || /^bool MessageEncoder::finish\(\)/ { active=1; block=1; found++ }
       /^SystemMessage::SystemMessage\(.*MessageEncoder\*/ { active=1; block=0; found++ }
       active { print }
       active && ((block && /^}$/) || (!block && /}[[:space:]]*$/)) { active=0 }
       END { if (found != 3 || active) exit 1 }' "$src/messaging.cc" > "$inc/process_send_constructors.inc" || return 1
  awk '/^MessageEncoder::~MessageEncoder\(\) \{$/ { active=1; found++; next }
       active && /^}$/ { active=0 }
       active { print }
       END { if (found != 1 || active) exit 1 }' "$src/messaging.cc" > "$inc/process_send_destructor.inc" || return 1
  local header
  header="$(FROM='  ~MessageEncoder();' TO='  ~MessageEncoder() {
#define free cxxv_release_buffer
#include "process_send_destructor.inc"
#undef free
  }' perl -0pe '$n = s/\Q$ENV{FROM}\E/$ENV{TO}/g; END { exit($n == 1 ? 0 : 1) }' "$src/messaging.h")" || {
    echo "FAIL  process-send-body: no one declaration of ~MessageEncoder in src/messaging.h"; return 1; }
  rm -f "$src/messaging.h" && printf '%s\n' "$header" > "$src/messaging.h"
}
process_send_body() {
  local abi="$1" bits="$2" name="process-send-body/$1"
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/process-send-body-$bits"
  rm -rf "$inc" && mkdir -p "$inc" && cp -rs "$REPO_ROOT/src" "$inc/src" || return 1
  process_send_model "$inc/src" "$inc" || return 1
  local CXXV_SRC="$inc/src"
  cpp_equivalence process-send-body "$abi" "$bits" process_send "-I$inc" --unwindsetname "$PROCESS_SEND_UNWIND"
}
spawn process_send_body LP64 64
spawn process_send_body ILP32 32
# Its mutant: the message published (the transferred byte arrays neutered)
# before the out-of-memory return of a failed SystemMessage allocation.
process_send_oom_mutant() {
  local inc="$ACXX_WORK/process-send-oom-publishes-$2"
  rm -rf "$inc"
  MUTANT_PREPARE="process_send_model {SRC} $inc" cpp_violation process-send-oom-publishes "$1" "$2" process_send primitive_core.cc \
    "oom_clean: no message published or delivered, no byte array neutered" \
    "  if (message == null) FAIL(MALLOC_FAILED);" "  if (message == null) { encoder.take_buffer(); FAIL(MALLOC_FAILED); }" "-I$inc" --unwindsetname "$PROCESS_SEND_UNWIND"
}
spawn process_send_oom_mutant LP64 64
# In the ESP32 configuration too (device_esp32 process-send-body).
process_send_oom_mutant_esp32() {
  local inc="$ACXX_WORK/process-send-oom-publishes-32-esp32"
  rm -rf "$inc"
  MUTANT_PREPARE="process_send_model {SRC} $inc" cpp_violation process-send-oom-publishes ILP32-esp32 32 process_send primitive_core.cc \
    "oom_clean: no message published or delivered, no byte array neutered" \
    "  if (message == null) FAIL(MALLOC_FAILED);" "  if (message == null) { encoder.take_buffer(); FAIL(MALLOC_FAILED); }" "-I$inc" --unwindsetname "$PROCESS_SEND_UNWIND" \
    "${ESP32_CONFIG[@]}"
}
spawn process_send_oom_mutant_esp32
# The life-cycle notices sent (upstream #3398 missing): a process makes the
# system process see a TERMINATED or SPAWNED notice it did not send.
process_send_lifecycle_mutant() {
  local inc="$ACXX_WORK/process-send-lifecycle-$2"
  rm -rf "$inc"
  MUTANT_PREPARE="process_send_model {SRC} $inc" cpp_violation process-send-lifecycle "$1" "$2" process_send primitive_core.cc \
    "publish no life-cycle notice (TERMINATED, SPAWNED) from a sender" \
    "  if (type == SystemMessage::TERMINATED || type == SystemMessage::SPAWNED) {" "  if (false) {" "-I$inc" --unwindsetname "$PROCESS_SEND_UNWIND"
}
spawn process_send_lifecycle_mutant LP64 64
# The read-only clause's mutant (CONTRACTS.toml [prim_readonly]): the pid
# argument marked with a finalizer before it is decoded (a program-heap
# large integer would be written).
process_send_ro_mutant() {
  local inc="$ACXX_WORK/ro-kept-process-send-$2"
  rm -rf "$inc"
  MUTANT_PREPARE="process_send_model {SRC} $inc" cpp_violation ro-kept-process-send "$1" "$2" process_send primitive_core.cc \
    "ro_kept: the pid and type arguments are unchanged" \
    $'PRIMITIVE(process_send) {\n' $'PRIMITIVE(process_send) {\n  if (is_heap_object(__args[0])) HeapObject::cast(__args[0])->set_has_active_finalizer();\n' "-I$inc" --unwindsetname "$PROCESS_SEND_UNWIND"
}
spawn process_send_ro_mutant LP64 64
# The bytes (CONTRACTS.toml [prim_readonly] byte_mutants): byte 0 of the
# pid argument's content written when it is an internal byte array, before
# it is decoded (a program-heap byte array would be written).
process_send_ro_bytes_mutant() {
  local inc="$ACXX_WORK/ro-bytes-process-send-$2"
  rm -rf "$inc"
  MUTANT_PREPARE="process_send_model {SRC} $inc" cpp_violation ro-bytes-process-send "$1" "$2" process_send primitive_core.cc \
    "ro_kept: the pid and type arguments are unchanged" \
    $'PRIMITIVE(process_send) {\n' $'PRIMITIVE(process_send) {\n  if (is_byte_array(__args[0]) && !ByteArray::cast(__args[0])->has_external_address()) { ByteArray::Bytes bytes(ByteArray::cast(__args[0])); if (bytes.length() > 0) bytes.address()[0] ^= 1; }\n' "-I$inc" --unwindsetname "$PROCESS_SEND_UNWIND"
}
spawn process_send_ro_bytes_mutant LP64 64
# Check the production routing bodies with observers for lookup, wakeup and
# shutdown. Each C++ delete of the incoming message invokes the
# ownership observer (ESBMC cannot dispatch its virtual destructor).
# The other definitions in scheduler.cc implement those
# same operations, so including the entire translation unit would clash.
event_monitor_lifetime() {
  local abi="$1" bits="$2" inc="$ACXX_WORK/event-monitor-lifetime-$2"
  filtered_out event-monitor-lifetime "$abi" && return 0
  mkdir -p "$inc" || return 1
  awk '/^bool EventSource::update_resource_monitor\(/ { active=1; reg++ }
       /^void EventSource::delete_resource_monitor\(/ { active=1; unreg++ }
       /^ObjectNotifier::ObjectNotifier\(/ { active=1; ctor++ }
       /^ObjectNotifier::~ObjectNotifier\(/ { active=1; dtor++ }
       /^void ObjectNotifier::roots_do\(/ { active=1; slot++ }
       /^PRIMITIVE\(task_receive_message\)/ { active=1; receive++ }
       active { root_alloc += sub(/_new ObjectNotifier\(process, monitor\)/, "allocate_root(process, monitor)");
                msg_alloc += sub(/_new ObjectNotifyMessage\(notifier\)/, "allocate_message(notifier)");
                release += sub(/delete notifier;/, "destroy_root(notifier);"); print }
       active && /^}$/ { active=0 }
       END { if (slot != 1 || receive != 1 || release != 2 || root_alloc != 1 || msg_alloc != 1 || reg != 1 || unreg != 1 || ctor != 1 || dtor != 1 || active) exit 1 }' \
       "$REPO_ROOT/src/resource.cc" "$REPO_ROOT/src/heap.cc" "$REPO_ROOT/src/primitive_core.cc" > "$inc/monitor_lifetime.inc" || return 1
  cpp_equivalence event-monitor-lifetime "$abi" "$bits" event_monitor_lifetime "-I$inc" --unwind 3 --memory-leak-check
}
spawn event_monitor_lifetime LP64 64
spawn event_monitor_lifetime ILP32 32
# The retry rule of register_monitor_notifier (CONTRACTS.toml [prim_retry]):
# the primitive with the real registration, either allocation failing
# (harness/monitor_notifier_oom.cc). monitor_notifier_oom_inc SRC INC
# [DELETES]: SRC is src/ or a mutant's copy, DELETES the number of
# `delete notifier;` it has (each is replaced, 2 in src/).
monitor_notifier_oom_inc() {
  local src="$1" inc="$2" deletes="${3:-2}"
  mkdir -p "$inc" || return 1
  awk -v deletes="$deletes" '/^bool EventSource::update_resource_monitor\(/ { active=1; reg++ }
       /^void EventSource::delete_resource_monitor\(/ { active=1; unreg++ }
       /^ObjectNotifier::ObjectNotifier\(/ { active=1; ctor++ }
       /^ObjectNotifier::~ObjectNotifier\(/ { active=1; dtor++ }
       active { root_alloc += sub(/_new ObjectNotifier\(process, monitor\)/, "allocate_root(process, monitor)");
                msg_alloc += sub(/_new ObjectNotifyMessage\(notifier\)/, "allocate_message(notifier)");
                release += sub(/delete notifier;/, "destroy_root(notifier);"); print }
       active && /^}$/ { active=0 }
       END { if (release != deletes || root_alloc != 1 || msg_alloc != 1 || reg != 1 || unreg != 1 || ctor != 1 || dtor != 1 || active) exit 1 }' \
       "$src/resource.cc" "$src/heap.cc" > "$inc/monitor_notifier_oom.inc"
}
monitor_notifier_oom() {
  local abi="$1" bits="$2" inc="$ACXX_WORK/monitor-notifier-oom-$2"
  filtered_out monitor-notifier-oom "$abi" && return 0
  monitor_notifier_oom_inc "$REPO_ROOT/src" "$inc" || return 1
  cpp_equivalence monitor-notifier-oom "$abi" "$bits" monitor_notifier_oom "-I$inc" --unwind 3 --memory-leak-check
}
spawn monitor_notifier_oom LP64 64
spawn monitor_notifier_oom ILP32 32
# Its mutant: the notifier the failed message allocation leaves registered
# on the process (its deletion dropped).
monitor_notifier_oom_mutant() {
  local inc="$ACXX_WORK/monitor-notifier-oom-keeps-$2"
  rm -rf "$inc"
  MUTANT_PREPARE="monitor_notifier_oom_inc {SRC} $inc 1" cpp_violation monitor-notifier-oom-keeps "$1" "$2" monitor_notifier_oom resource.cc \
    "oom_clean: the caller's notifiers and mailbox are unchanged" \
    $'    if (message == null) {\n      delete notifier;\n      return false;\n    }' $'    if (message == null) {\n      return false;\n    }' \
    "-I$inc" --unwind 3
}
spawn monitor_notifier_oom_mutant LP64 64
monitor_scavenge() {
  local abi="$1" bits="$2" mode="$3" name="monitor-scavenge-${3,,}" inc="$ACXX_WORK/monitor-scavenge-${3,,}-$2"
  [[ -n "$filter" && "$name/$abi" != *"$filter"* ]] && return 0
  mkdir -p "$inc" || return 1
  awk '/^void ObjectNotifier::roots_do\(/ { active=1; slot++ }
       /^word HeapObject::size\(/ { active=1; size++ }
       active { print }
       active && /^}$/ { active=0 }
       END { if (slot != 1 || size != 1 || active) exit 1 }' "$REPO_ROOT/src/heap.cc" "$REPO_ROOT/src/objects.cc" > "$inc/monitor_root.inc" || return 1
  cpp_equivalence "$name" "$abi" "$bits" monitor_scavenge "-I$inc" "-DCXXV_MONITOR_MODE=$mode" --unwind 3 --unwindsetname __memcpy_impl:0:17 --boolector
}
for mode in YOUNG PROMOTED PROMOTION_FAILED; do
  spawn monitor_scavenge LP64 64 "$mode"
  spawn monitor_scavenge ILP32 32 "$mode"
done
# ready_queue_restated HEADER: Scheduler::ready_queue is the function that
# the harness restates (cxxv_ready_queue), the whole body compared.
ready_queue_restated() {
  [ "$(awk '/ProcessListFromScheduler& ready_queue\(uint8 priority\) \{$/ { on=1 } on { print } on && /^  }$/ { exit }' "$1")" = \
"  ProcessListFromScheduler& ready_queue(uint8 priority) {
    return ready_queue_[compute_ready_queue_index(priority)];
  }" ]
}
scheduler_notify() {
  local abi="$1" bits="$2" inc="$ACXX_WORK/scheduler-notify-$2"
  filtered_out scheduler-notify "$abi" && return 0
  mkdir -p "$inc" || return 1
  awk '/^void Scheduler::send_notify_message\(/ { active=1; notify++ }
       /^void Scheduler::process_ready\(Locker&/ { active=1; ready++ }
       active { print }
       active && /^}$/ { active=0 }
       END { if (notify != 1 || ready != 1 || active) exit 1 }' "$REPO_ROOT/src/scheduler.cc" > "$inc/scheduler_notify.raw" || return 1
  # The ready queue at a constant index in each of the harness's runs
  # (cxxv_ready_queue, scheduler_notify.cc).
  ready_queue_restated "$REPO_ROOT/src/scheduler.h" || return 1
  # The check refuses a statement or an early return before it.
  local plant
  for plant in 'priority = 0;' 'if (priority == 0) return ready_queue_[0];'; do
    PLANT="$plant" perl -pe 'print "    $ENV{PLANT}\n" if $_ eq "    return ready_queue_[compute_ready_queue_index(priority)];\n"' \
      "$REPO_ROOT/src/scheduler.h" > "$inc/scheduler_plant.h" || return 1
    [ "$(grep -cxF "    $plant" "$inc/scheduler_plant.h")" = 1 ] || return 1
    ! ready_queue_restated "$inc/scheduler_plant.h" || return 1
  done
  [ "$(grep -o 'ready_queue(' "$inc/scheduler_notify.raw" | wc -l)" = 1 ] || return 1
  sed 's/ready_queue(/cxxv_ready_queue(this, /' "$inc/scheduler_notify.raw" > "$inc/scheduler_notify.inc" || return 1
  cpp_equivalence scheduler-notify "$abi" "$bits" scheduler_notify "-I$inc" --unwind 3
}
spawn scheduler_notify LP64 64
spawn scheduler_notify ILP32 32
scheduler_delivery() {
  local abi="$1" bits="$2" name="scheduler-delivery/$1"
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/scheduler-delivery-$bits"
  mkdir -p "$inc" || return 1
  awk '/^message_err_t Scheduler::send_message_from\(/ { active=1; direct++ }
       /^message_err_t Scheduler::send_system_message\(Locker&/ { active=1; system_route++ }
       active { gsub(/delete message;/, "cxxv_destroy(message);"); print }
       active && /^}$/ { active=0 }
       END { if (direct != 1 || system_route != 1 || active) exit 1 }' "$REPO_ROOT/src/scheduler.cc" > "$inc/send_message_from.inc" || return 1
  cpp_equivalence scheduler-delivery "$abi" "$bits" scheduler_delivery "-I$inc" --unwind 4
}
scheduler_gc_scan() {
  local abi="$1" bits="$2" name="scheduler-gc-scan/$1"
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/scheduler-gc-scan-$bits"
  mkdir -p "$inc" || return 1
  awk '/^bool Scheduler::gc\(/ { active=1; gc++ }
       /^void Scheduler::acknowledge_gc_preemption\(/ { active=1; ack++ }
       /^int Scheduler::request_gc_preemption\(/ { active=1; request++ }
       /^void Scheduler::select_gc_targets\(/ { active=1; select_count++ }
       /^void Scheduler::scan_gc_target\(/ { active=1; one++ }
       /^size_t Scheduler::scan_gc_targets\(/ { active=1; scan++ }
       /^void Scheduler::resume_gc_targets\(/ { active=1; drain++ }
       /^bool Scheduler::claim_gc_target\(/ { active=1; claim++ }
       /^void Scheduler::gc_suspend_process\(/ { active=1; suspend++ }
       /^void Scheduler::gc_resume_process\(/ { active=1; resume++ }
       /^void Scheduler::process_ready\(Locker&/ { active=1; ready++ }
       active { buckets += gsub(/ready_queue\(/, "selected_ready_queue("); print }
       active && /^}$/ { active=0 }
       END { if (gc != 1 || request != 1 || ack != 1 || select_count != 1 || one != 1 || scan != 1 || drain != 1 || claim != 1 || suspend != 1 || resume != 1 || ready != 1 || buckets != 2 || active) exit 1 }' "$REPO_ROOT/src/scheduler.cc" > "$inc/scheduler_gc_scan.inc" || return 1
  cpp_equivalence scheduler-gc-scan "$abi" "$bits" scheduler_gc_scan "-I$inc" --unwind 2
}
scheduler_worker_handoff() {
  local abi="$1" bits="$2" name="scheduler-worker-handoff/$1"
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/scheduler-worker-handoff-$bits"
  mkdir -p "$inc" || return 1
  awk '/^void Scheduler::run\(SchedulerThread\*/ { active=1; loop++ }
       /^Process\* Scheduler::dequeue_ready_process\(/ { active=1; dequeue++ }
       /^void Scheduler::run_process\(/ { active=1; run++ }
       /^void Scheduler::wait_for_any_gc_to_complete\(/ { active=1; barrier++ }
       /^void Scheduler::acknowledge_gc_preemption\(/ { active=1; ack++ }
       /^int Scheduler::request_gc_preemption\(/ { active=1; request++ }
       /^bool Scheduler::gc\(/ { active=1; gc++ }
       /^void Scheduler::select_gc_targets\(/ { active=1; select_count++ }
       /^void Scheduler::scan_gc_target\(/ { active=1; one++ }
       /^size_t Scheduler::scan_gc_targets\(/ { active=1; scan++ }
       /^void Scheduler::resume_gc_targets\(/ { active=1; drain++ }
       /^bool Scheduler::claim_gc_target\(/ { active=1; claim++ }
       /^void Interpreter::activate\(/ { active=1; bind++ }
       /^void Interpreter::deactivate\(/ { active=1; unbind++ }
       active { header_read += sub(/interpreter->preemption_method_header_bcp\(\)/, "read_preemption_header(interpreter)");
                completed += sub(/run_process\(locker, process, scheduler_thread\);/, "run_process(locker, process, scheduler_thread); handoff_finished();");
                published += sub(/process->publish_heap_stats\(\);/, "publish_heap_stats(process);"); print }
       active && /^}$/ { active=0 }
       END { if (gc != 1 || select_count != 1 || one != 1 || scan != 1 || drain != 1 || claim != 1 || loop != 1 || dequeue != 1 || header_read != 1 || completed != 1 || published != 1 || run != 1 || barrier != 1 || request != 1 || ack != 1 || bind != 1 || unbind != 1 || active) exit 1 }' \
      "$REPO_ROOT/src/scheduler.cc" "$REPO_ROOT/src/interpreter.cc" > "$inc/scheduler_worker_handoff.inc" || return 1
  cpp_equivalence scheduler-worker-handoff "$abi" "$bits" scheduler_worker_handoff "-I$inc" --unwind 2 \
      --unwindsetname N@toit@S@Scheduler@request_gc_preemption:0:3,N@toit@S@Scheduler@run_process:0:3
}
# The collections handed to a scheduler thread (gc_on_scheduler_thread,
# serve_gc_request, the scheduler loop's branch; harness/
# scheduler_gc_handoff.cc). The inputs: Scheduler::run cut into one turn of
# its loop (the loop's head becomes a one-turn for, so that `continue` ends
# the turn; the tail after the loop runs only once an exit reason is set),
# the hand-off's steps start_gc_hand_off and continue_gc_hand_off,
# serve_gc_request and terminate_execution as they are, and the loop once
# more as InnerScheduler::run (the turns the other threads take during a
# serve; its idle wait renamed cxxv_idle_wait). gc_on_scheduler_thread's
# glue (the wait around the steps, which the harness models: a requester's
# start, its wakes, its result) must be the text below: a change of it
# fails here, for review and the harness's update.
SCHEDULER_GC_HANDOFF_GLUE='bool Scheduler::gc_on_scheduler_thread() {
  Thread* current = Thread::current();
  { Locker locker(mutex_);
    GcHandOff hand_off;
    int64 wait_us = 0;
    GcHandOffStep step = start_gc_hand_off(current, &hand_off, &wait_us);
    while (step == GC_HAND_OFF_WAIT) {
      OS::wait_us(gc_condition_, wait_us);
      step = continue_gc_hand_off(&hand_off, &wait_us);
    }
    if (step != GC_HAND_OFF_IN_PLACE) return step == GC_HAND_OFF_COLLECTED;
  }
  gc(null, /* malloc_failed = */ true, /* try_hard = */ true);
  return true;
}'
# scheduler_gc_handoff_inc SRC INC: the inputs from SRC/scheduler.cc into
# INC/scheduler_gc_handoff.inc.
scheduler_gc_handoff_inc() {
  local src="$1" inc="$2" glue
  glue=$(awk '/^bool Scheduler::gc_on_scheduler_thread\(\) \{$/ { active=1 }
              active { print }
              active && /^}$/ { exit }' "$src/scheduler.cc")
  if [ "$glue" != "$SCHEDULER_GC_HANDOFF_GLUE" ]; then
    echo "scheduler-gc-handoff: gc_on_scheduler_thread is not the glue the harness models (run.sh, SCHEDULER_GC_HANDOFF_GLUE)" >&2
    return 1
  fi
  awk '/^void Scheduler::run\(SchedulerThread\* scheduler_thread\) \{$/ { in_run=1; run++ }
       in_run {
         line = $0
         if (line == "  while (!has_exit_reason()) {") {
           line = "  if (!has_exit_reason()) for (int cxxv_turn = 0; cxxv_turn < 1; cxxv_turn++) {"
           turns++; in_loop=1
         } else if (in_loop && line == "  }") {
           body[n++] = line
           line = "  if (!has_exit_reason()) return;"
           closes++; in_loop=0
         }
         body[n++] = line
         if ($0 ~ /^}$/) in_run=0
         next
       }
       /^Scheduler::GcHandOffStep Scheduler::start_gc_hand_off\(/ { active=1; start++ }
       /^Scheduler::GcHandOffStep Scheduler::continue_gc_hand_off\(/ { active=1; cont++ }
       /^void Scheduler::serve_gc_request\(Locker& locker\) \{$/ { active=1; serve++ }
       /^void Scheduler::terminate_execution\(Locker& locker, ExitState exit\) \{$/ { active=1; term++ }
       active { print }
       active && /^}$/ { active=0 }
       END {
         for (i = 0; i < n; i++) print body[i]
         for (i = 0; i < n; i++) {
           line = body[i]
           if (i == 0) heads += sub(/^void Scheduler::run\(/, "void InnerScheduler::run(", line)
           idles += gsub(/OS::wait\(has_processes_\)/, "cxxv_idle_wait(has_processes_)", line)
           print line
         }
         if (run != 1 || start != 1 || cont != 1 || serve != 1 || term != 1 || turns != 1 || closes != 1 ||
             heads != 1 || idles != 1 || active || in_run || in_loop) exit 1
       }' "$src/scheduler.cc" > "$inc/scheduler_gc_handoff.inc"
}
# scheduler_gc_handoff JOB ABI BITS OPTIONS...: a job of the harness (its
# shape in OPTIONS: SCHEDULER_GC_HANDOFF_* below).
scheduler_gc_handoff() {
  local job="$1" abi="$2" bits="$3" name="$1/$2"
  shift 3
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/$job-$bits"
  mkdir -p "$inc" || return 1
  scheduler_gc_handoff_inc "$REPO_ROOT/src" "$inc" || return 1
  cpp_equivalence "$job" "$abi" "$bits" scheduler_gc_handoff "-I$inc" "$@"
}
# The shapes (the harness's head comment): scheduler-gc-handoff, a serve
# with steps before and after it and steps during its collection and its
# wait for the barrier, two scheduler threads; scheduler-gc-handoff-steps,
# no serve, longer runs, up to two scheduler threads (none: hosts before
# the first one starts).
SCHEDULER_GC_HANDOFF_SERVE=(-DCXXV_HANDOFF_THREADS=2 -DCXXV_HANDOFF_SERVES=1 -DCXXV_HANDOFF_STEPS=2 -DCXXV_HANDOFF_INNER=2 --unwind 4)
SCHEDULER_GC_HANDOFF_STEPS=(-DCXXV_HANDOFF_THREADS=2 -DCXXV_HANDOFF_ANY_COUNT -DCXXV_HANDOFF_SERVES=0 -DCXXV_HANDOFF_STEPS=8 --unwind 9)
# scheduler-gc-handoff-second: one scheduler thread (the ESP32-C6), two
# serves: a request posted during the first serve (while its collection
# has not taken the barrier yet, or after it released it) is served by the
# second. (Two threads: no verdict in 11 minutes.)
SCHEDULER_GC_HANDOFF_SECOND=(-DCXXV_HANDOFF_THREADS=1 -DCXXV_HANDOFF_SERVES=2 -DCXXV_HANDOFF_STEPS=1 -DCXXV_HANDOFF_INNER=2 --unwind 4)
# Larger bounds (the slow tier, model-check-jobs.sh): three steps around a
# serve and three during each of its waits; two serves.
SCHEDULER_GC_HANDOFF_LONG=(-DCXXV_HANDOFF_THREADS=2 -DCXXV_HANDOFF_SERVES=1 -DCXXV_HANDOFF_STEPS=3 -DCXXV_HANDOFF_INNER=3 --unwind 4)
SCHEDULER_GC_HANDOFF_TWO=(-DCXXV_HANDOFF_THREADS=2 -DCXXV_HANDOFF_SERVES=2 -DCXXV_HANDOFF_STEPS=2 -DCXXV_HANDOFF_INNER=2 --unwind 4)
scheduler_gc_ownership() {
  local abi="$1" bits="$2" name="scheduler-gc-ownership/$1"
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/scheduler-gc-ownership-$bits"
  mkdir -p "$inc" || return 1
  awk '/^void Scheduler::update_priority\(/ { active=1; priority++ }
       /^bool Scheduler::claim_gc_target\(/ { active=1; claim++ }
       /^void Scheduler::gc_suspend_process\(/ { active=1; suspend++ }
       /^void Scheduler::gc_resume_process\(/ { active=1; resume++ }
       /^void Scheduler::resume_gc_targets\(/ { active=1; drain++ }
       /^void Scheduler::process_ready\(Locker&/ { active=1; ready++ }
       active { buckets += gsub(/ready_queue\(/, "selected_ready_queue("); print }
       active && /^}$/ { active=0 }
       END { if (priority != 1 || claim != 1 || suspend != 1 || resume != 1 || drain != 1 || ready != 1 || buckets != 3 || active) exit 1 }' "$REPO_ROOT/src/scheduler.cc" > "$inc/scheduler_gc_ownership.inc" || return 1
  cpp_equivalence scheduler-gc-ownership "$abi" "$bits" scheduler_gc_ownership "-I$inc" --unwind 3
}
scheduler_gc_barrier() {
  local abi="$1" bits="$2" name="scheduler-gc-barrier/$1"
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/scheduler-gc-barrier-$bits"
  mkdir -p "$inc" || return 1
  awk '/^bool Scheduler::claim_gc_target\(/ { active=1; claim++ }
       /^void Scheduler::gc_suspend_process\(/ { active=1; suspend++ }
       /^void Scheduler::wait_for_any_gc_to_complete\(/ { active=1; barrier++ }
       active { buckets += gsub(/ready_queue\(/, "selected_ready_queue("); print }
       active && /^}$/ { active=0 }
       END { if (claim != 1 || suspend != 1 || barrier != 1 || buckets != 1 || active) exit 1 }' "$REPO_ROOT/src/scheduler.cc" > "$inc/scheduler_gc_barrier.inc" || return 1
  cpp_equivalence scheduler-gc-barrier "$abi" "$bits" scheduler_gc_barrier "-I$inc" --unwind 4
}
scheduler_teardown() {
  local abi="$1" bits="$2" name="scheduler-teardown/$1"
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/scheduler-teardown-$bits"
  mkdir -p "$inc" || return 1
  awk '/^void Scheduler::terminate_process\(/ { active=1; found++ }
       /^void Scheduler::wait_for_any_gc_to_complete\(/ { active=1; barrier++ }
       active { sub(/delete process;/,"observe_destroy(process);");
                sub(/delete message;/,"observe_destroy(message);"); sub(/delete group;/,"observe_destroy(group);"); print }
       active && /^}$/ { active=0 }
       END { if (found != 1 || barrier != 1 || active) exit 1 }' "$REPO_ROOT/src/scheduler.cc" > "$inc/terminate_process.inc" || return 1
  cpp_equivalence scheduler-teardown "$abi" "$bits" scheduler_teardown "-I$inc" --unwind 4
}
scheduler_spawn() {
  local abi="$1" bits="$2" name="scheduler-spawn/$1"
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/scheduler-spawn-$bits"
  mkdir -p "$inc" || return 1
  awk '/^int Scheduler::spawn\(/ { active=1; found++ }
       active { allocations += sub(/_new Process\(/,"construct_process(");
                sub(/delete termination;/,"destroy_notice(termination);");
                spawned_releases += gsub(/delete spawned;/,"destroy_notice(spawned);");
                teardowns += sub(/delete process;/,"destroy_child(process);"); print }
       active && /^}$/ { active=0 }
       END { if (found != 1 || allocations != 1 || spawned_releases != 2 || teardowns != 1 || active) exit 1 }' "$REPO_ROOT/src/scheduler.cc" > "$inc/scheduler_spawn.inc" || return 1
  cpp_equivalence scheduler-spawn "$abi" "$bits" scheduler_spawn "-I$inc" --unwind 9
}
spawn scheduler_spawn LP64 64
spawn scheduler_worker_handoff LP64 64
spawn scheduler_worker_handoff ILP32 32
spawn scheduler_gc_ownership LP64 64
spawn scheduler_gc_ownership ILP32 32
spawn scheduler_gc_barrier LP64 64
spawn scheduler_gc_barrier ILP32 32
spawn cpp_equivalence scheduler-target-queue LP64 64 scheduler_target_queue --unwind 2
spawn cpp_equivalence scheduler-target-queue ILP32 32 scheduler_target_queue --unwind 2
spawn scheduler_gc_scan LP64 64
spawn scheduler_gc_scan ILP32 32
spawn scheduler_spawn ILP32 32
spawn scheduler_teardown LP64 64
spawn scheduler_teardown ILP32 32
spawn scheduler_delivery LP64 64
spawn scheduler_delivery ILP32 32
spawn scheduler_gc_handoff scheduler-gc-handoff LP64 64 "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
spawn scheduler_gc_handoff scheduler-gc-handoff ILP32 32 "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
spawn scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64 "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
spawn scheduler_gc_handoff scheduler-gc-handoff-steps ILP32 32 "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
spawn scheduler_gc_handoff scheduler-gc-handoff-second LP64 64 "${SCHEDULER_GC_HANDOFF_SECOND[@]}"
spawn scheduler_gc_handoff scheduler-gc-handoff-long LP64 64 "${SCHEDULER_GC_HANDOFF_LONG[@]}"
spawn scheduler_gc_handoff scheduler-gc-handoff-two LP64 64 "${SCHEDULER_GC_HANDOFF_TWO[@]}"
spawn cpp_equivalence task-id-exhaustion LP64 64 task_id_exhaustion --unwind 2
spawn cpp_equivalence task-id-exhaustion ILP32 32 task_id_exhaustion --unwind 2
spawn cpp_equivalence task-new LP64 64 task_new -DRAW
spawn cpp_equivalence task-new ILP32 32 task_new -DRAW
# The retry rule's mutant: the new (null) task installed before the
# out-of-memory return of its allocation.
spawn cpp_violation task-new-oom-installs LP64 64 task_new primitive_core.cc \
  "oom_clean: the caller process is unchanged" \
  "  if (task == null) FAIL(ALLOCATION_FAILED);" \
  "  if (task == null) { process->object_heap()->set_task(task); FAIL(ALLOCATION_FAILED); }" -DRAW
# The read-only clause's mutant (CONTRACTS.toml [prim_readonly], the task
# family: task_new, task_transfer): the code argument marked with a
# finalizer after the task's allocation succeeded (a program-heap lambda
# would be written).
spawn cpp_violation ro-kept-task-new LP64 64 task_new primitive_core.cc \
  "ro_kept: the code argument is unchanged" \
  "  if (task == null) FAIL(ALLOCATION_FAILED);" \
  $'  if (task == null) FAIL(ALLOCATION_FAILED);\n  code->set_has_active_finalizer();' -DRAW
# The retry rule's class (a), the task family (task_transfer): the dead-task
# check failing with CROSS_PROCESS_GC.
spawn cpp_violation not-oom-task-transfer ILP32 32 task_transfer primitive_core.cc \
  "not_oom: the result is no out-of-memory error (an immediate other error or the marked task)" \
  "    if (!to->has_stack()) FAIL(ERROR);" "    if (!to->has_stack()) FAIL(CROSS_PROCESS_GC);" -DRAW
for target in LP64 ILP32; do
  if [ "$TIER" = fast ] && [[ "v2-table-loop/$target" == *"$filter"* ]]; then spawn ./loader/wp.sh "$target"; fi
  if [ "$TIER" = fast ] && [[ "gc-page-scan-wp/$target" == *"$filter"* ]]; then spawn ./heap/page-scan-wp.sh "$target"; fi
done
spawn cpp_equivalence smi-cpp LP64 64 smi
spawn cpp_equivalence smi-cpp ILP32 32 smi
spawn cpp_equivalence error-roots-cpp LP64 64 error_roots
spawn cpp_equivalence error-roots-cpp ILP32 32 error_roots
spawn cpp_equivalence program-heap-native LP64 64 program_heap
spawn cpp_equivalence program-heap-native ILP32 32 program_heap
spawn cpp_equivalence program-class-ids-native LP64 64 program_class_ids
spawn cpp_equivalence program-class-ids-native ILP32 32 program_class_ids
# The install-time check of a program image's builtin classes, native
# (wave 12, ../harness/install_image_checks.cc): builtin_classes_error
# reads the class bits only at checked ids. No ESBMC mutant: the range
# check taken out or one too weak gave no verdict in 600 s (the VeriFast
# mutants builtin-classes-* cover the check). The layout check of the
# image (formerly image_layout_error, install-image-layout, no LP64
# verdict) is the proven toit_spec::v2::image::x_layout (format note 24).
spawn cpp_equivalence install-image-classes LP64 64 install_image_checks --boolector
spawn cpp_equivalence install-image-classes ILP32 32 install_image_checks --boolector
spawn cpp_equivalence blit-pixel LP64 64 blit_pixel
spawn cpp_equivalence blit-pixel ILP32 32 blit_pixel
spawn cpp_equivalence chunk-iterator LP64 64 chunk_iterator
spawn cpp_equivalence chunk-iterator ILP32 32 chunk_iterator
old_chunk_expansion() {
  local abi="$1" bits="$2" name="old-chunk-expansion/$1"
  filtered_out old-chunk-expansion "$abi" && return 0
  local inc="$ACXX_WORK/old-chunk-expansion-$bits"
  mkdir -p "$inc" || return 1
  # Keep the quota path native. Substitute the verified installer and bump
  # allocator so admission can range over every representable page count.
  awk '/^OldSpace::OldSpace\(/ { ctor=1; found++ }
       ctor { print; if (/\{\}$/) ctor=0; next }
       /^static uword promotion_chunk_size\(|^uword OldSpace::allocate_in_new_chunk\(/ { active=1; found++ }
       active { print }
       active && /^}$/ { active=0 }
       /^uword OldSpace::used\(\) const \{.*}$/ { print; found++ }
       END { if (found != 4 || active || ctor) exit 1 }' \
    "${CXXV_SRC:-$REPO_ROOT/src}/third_party/dartino/object_memory_mark_sweep.cc" > "$inc/old_chunk_expansion.inc" || return 1
  cpp_equivalence old-chunk-expansion "$abi" "$bits" old_chunk_expansion "-I$inc"
}
spawn old_chunk_expansion LP64 64
spawn old_chunk_expansion ILP32 32
spawn cpp_equivalence old-chunk-install LP64 64 old_chunk_install --unwind 3
spawn cpp_equivalence old-chunk-install ILP32 32 old_chunk_install --unwind 3
spawn cpp_equivalence gc-chunk-insert LP64 64 gc_chunk_insert --unwind 4
spawn cpp_equivalence gc-chunk-insert ILP32 32 gc_chunk_insert --unwind 4
gc_chunk_with_destructor() {
  local name="$1" abi="$2" bits="$3" harness="$4" inc="$ACXX_WORK/$1-$2"
  shift 4
  [[ -n "$filter" && "$name/$abi" != *"$filter"* ]] && return 0
  local dir="${CXXV_SRC:-$REPO_ROOT/src}/third_party/dartino"
  mkdir -p "$inc" || return 1
  # ESBMC drops the Chunk destructor at a delete expression. Spell out its
  # two operations for this non-null, exact-type descriptor.
  awk '/^  delete chunk;$/ {print "  chunk->~Chunk();"; print "  ::operator delete(chunk);"; n++; next}
       {print}
       END {if (n != 1) exit 1}' "$dir/object_memory.cc" > "$inc/object_memory.inc" || return 1
  cpp_equivalence "$name" "$abi" "$bits" "$harness" "-I$inc" "-I$dir" --memory-leak-check "$@"
}
spawn gc_chunk_with_destructor gc-chunk-lifecycle LP64 64 gc_chunk_lifecycle
spawn gc_chunk_with_destructor gc-chunk-lifecycle ILP32 32 gc_chunk_lifecycle
spawn gc_chunk_with_destructor gc-chunk-lifecycle-freertos ILP32 32 gc_chunk_lifecycle -DTOIT_FREERTOS --unwind 3
spawn gc_chunk_with_destructor gc-spare-selection ILP32 32 gc_spare_selection -DTOIT_FREERTOS --unwind 3
spawn cpp_equivalence gc-spare-lifecycle LP64 64 gc_spare_lifecycle --memory-leak-check
spawn cpp_equivalence gc-spare-lifecycle ILP32 32 gc_spare_lifecycle --memory-leak-check
spawn cpp_equivalence gc-spare-exchange LP64 64 gc_spare_exchange --unwind 3
spawn cpp_equivalence gc-spare-exchange ILP32 32 gc_spare_exchange --unwind 3
spawn cpp_equivalence gc-scavenge-start LP64 64 gc_scavenge_start --unwind 2
spawn cpp_equivalence gc-scavenge-start ILP32 32 gc_scavenge_start --unwind 2
spawn cpp_equivalence gc-scavenge-phases LP64 64 gc_scavenge_phases --unwind 4
spawn cpp_equivalence gc-scavenge-phases ILP32 32 gc_scavenge_phases --unwind 4
spawn cpp_equivalence gc-host-pages LP64 64 gc_host_pages --unwind 65
spawn cpp_equivalence gc-host-pages ILP32 32 gc_host_pages --unwind 65
# The harness stores the filler words by fill_unmarked_words' contract (WP:
# gc-page-scan-wp); Boolector, not Bitwuzla: Bitwuzla ran out of memory.
sweep_chunk_limits=(--boolector --unwind 2 --unwindsetname object_memory_mark_sweep.cc@N@toit@S@OldSpace@sweep:2:3,sweep_empty_cards.h@N@toit@sweep_empty_cards:0:4,gc_sweep_chunk.cc@fill_by_contract:0:33,N@toit@S@FreeList@clear:0:13,__memset_impl:0:13)
for abi in LP64 ILP32; do
  bits=64
  [[ "$abi" == ILP32 ]] && bits=32
  spawn cpp_equivalence gc-sweep-chunk "$abi" "$bits" gc_sweep_chunk "${sweep_chunk_limits[@]}"
  # Broken sweeps the fixture must reject: a marked line left out of the
  # count, the chunk-end sentinel not repaired.
  spawn cpp_violation gc-sweep-chunk-uncounted "$abi" "$bits" gc_sweep_chunk third_party/dartino/object_memory_mark_sweep.cc \
    "count exactly the marked payload bytes" \
    "      used += Utils::popcount(bits);
      unsigned free_words_at_start" "      unsigned free_words_at_start" \
    "${sweep_chunk_limits[@]}"
  spawn cpp_violation gc-sweep-chunk-no-sentinel "$abi" "$bits" gc_sweep_chunk third_party/dartino/object_memory_mark_sweep.cc \
    "restore the sentinel and clear the consumed mark table" \
    "    *reinterpret_cast<Object**>(end - WORD_SIZE) = chunk_end_sentinel();
" "" \
    "${sweep_chunk_limits[@]}"
done
spawn cpp_equivalence gc-sweep-free-region LP64 64 gc_sweep_free_region
spawn cpp_equivalence gc-sweep-free-region ILP32 32 gc_sweep_free_region
spawn cpp_equivalence gc-page-fragmentation LP64 64 gc_page_fragmentation --unwind 65
spawn cpp_equivalence gc-page-fragmentation ILP32 32 gc_page_fragmentation --unwind 65
spawn cpp_equivalence gc-page-update LP64 64 gc_page_update
spawn cpp_equivalence gc-page-update ILP32 32 gc_page_update
spawn cpp_equivalence gc-page-protection LP64 64 gc_page_protection
spawn cpp_equivalence gc-page-protection ILP32 32 gc_page_protection
spawn cpp_equivalence gc-page-reservation LP64 64 gc_page_reservation
spawn cpp_equivalence gc-page-reservation ILP32 32 gc_page_reservation
spawn cpp_equivalence gc-heap-reservation LP64 64 gc_heap_reservation
spawn cpp_equivalence gc-heap-reservation ILP32 32 gc_heap_reservation
spawn cpp_equivalence external-accounting LP64 64 external_accounting
spawn cpp_equivalence external-accounting ILP32 32 external_accounting
# The two-thread harness explores scheduling choices as well as symbolic sizes.
if [ "$QUICK" != 1 ]; then
  spawn cpp_equivalence external-accounting-threads LP64 64 external_accounting_threads
  spawn cpp_equivalence external-accounting-threads ILP32 32 external_accounting_threads
fi
spawn cpp_equivalence boxed-allocation LP64 64 boxed_allocation
spawn cpp_equivalence boxed-allocation ILP32 32 boxed_allocation
spawn cpp_equivalence gc-mark-all LP64 64 gc_mark_all
spawn cpp_equivalence gc-mark-all ILP32 32 gc_mark_all
spawn cpp_equivalence gc-mark-all-aligned LP64 64 gc_mark_all -DCXXV_ALIGNED_MARK
spawn cpp_equivalence gc-mark-all-aligned ILP32 32 gc_mark_all -DCXXV_ALIGNED_MARK
# Three-word copies exercise the ESBMC libc byte loop, including its exit.
spawn cpp_equivalence gc-scavenge-alias LP64 64 gc_scavenge_alias --unwind 25 --boolector
spawn cpp_equivalence gc-scavenge-alias ILP32 32 gc_scavenge_alias --unwind 25
spawn cpp_equivalence gc-scavenge-graph LP64 64 gc_scavenge_graph --unwind 3 --boolector
spawn cpp_equivalence gc-scavenge-graph ILP32 32 gc_scavenge_graph --unwind 3 --boolector
spawn cpp_equivalence gc-promotion-capacity LP64 64 gc_promotion_capacity
spawn cpp_equivalence gc-promotion-capacity ILP32 32 gc_promotion_capacity
spawn cpp_equivalence gc-promoted-track LP64 64 gc_promoted_track --unwind 4
spawn cpp_equivalence gc-promoted-track ILP32 32 gc_promoted_track --unwind 4
spawn cpp_equivalence gc-process-epoch LP64 64 gc_process_epoch
spawn cpp_equivalence gc-process-epoch ILP32 32 gc_process_epoch
# In the ESP32 configuration (device_esp32): a collection that does not
# advance the heap's epoch.
spawn cpp_violation gc-process-epoch-no-tick ILP32-esp32 32 gc_process_epoch heap.h \
  "publish epoch and retry state before releasing the lock" \
  "void advance_v2_epoch() { v2_epoch_ = v2_epoch_ + 1; }" "void advance_v2_epoch() { }" "${ESP32_CONFIG[@]}"
for abi in LP64 ILP32; do
  bits=64
  [[ "$abi" == ILP32 ]] && bits=32
  spawn cpp_equivalence core-entry "$abi" "$bits" core_entry --unwind 3
  spawn cpp_equivalence core-entry-checked "$abi" "$bits" core_entry --unwind 3 -DTOIT_VERIFIED_CORE_CHECKED_LOOP
  # Broken hand-offs the entry harness must reject: a copy of the epoch
  # instead of the live word, the verified loop for a table accepted only
  # under the trusted rules, no load record, no exit barrier.
  spawn cpp_violation core-entry-stale-epoch "$abi" "$bits" core_entry interpreter_v2.cc \
    "the core observes this process's epoch and allocation window in place" \
    "context.epoch = process_->object_heap()->v2_epoch_address();" \
    "static uword stale_epoch; stale_epoch = *process_->object_heap()->v2_epoch_address(); context.epoch = &stale_epoch;" \
    --unwind 3
  spawn cpp_violation core-entry-trusted-table "$abi" "$bits" core_entry interpreter_v2.cc \
    "untrusted execution uses only the admitted verified or checked loop" \
    "bool accepted = table->runs_verified(untrusted);" "bool accepted = table->runs_verified(false);" \
    --unwind 3
  spawn cpp_violation core-entry-checked-trusted-table "$abi" "$bits" core_entry interpreter_v2.cc \
    "untrusted execution uses only the admitted verified or checked loop" \
    "bool accepted = table->runs_verified(untrusted);" "bool accepted = table->runs_verified(false);" \
    --unwind 3 -DTOIT_VERIFIED_CORE_CHECKED_LOOP
  spawn cpp_violation core-entry-no-load-record "$abi" "$bits" core_entry interpreter_v2.cc \
    "hand over the group's load record, the program the core loaded for the group" \
    "context.load_record = table->load_record();" "context.load_record = null;" \
    --unwind 3
  spawn cpp_violation core-entry-no-exit-barrier "$abi" "$bits" core_entry interpreter_v2.cc \
    "remember the stack of the task running when the core returns" \
    "  GcMetadata::insert_into_remembered_set(process_->task()->stack());
  Object** watermark" "  Object** watermark" \
    --unwind 3
done
spawn cpp_equivalence gc-stack-barrier LP64 64 gc_stack_barrier
spawn cpp_equivalence gc-stack-barrier ILP32 32 gc_stack_barrier
gc_stack_scan_entry() {
  local abi="$1" bits="$2" name="gc-stack-scan-entry/$1"
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/gc-stack-scan-entry-$bits"
  mkdir -p "$inc" || return 1
  awk '/^void Stack::roots_do\(Program\* program, RootCallback\* cb\) \{$/ { active=1; found++ }
       active { print }
       active && /^}$/ { active=0 }
       END { if (found != 1 || active) exit 1 }' \
    "${CXXV_SRC:-$REPO_ROOT/src}/objects.cc" > "$inc/stack_roots_do.inc" || return 1
  cpp_equivalence gc-stack-scan-entry "$abi" "$bits" gc_stack_scan_entry "-I$inc" --unwind 9
}
spawn cpp_equivalence snapshot-bytecode-slice LP64 64 snapshot_bytecode_slice --unwind 5
spawn cpp_equivalence snapshot-bytecode-slice ILP32 32 snapshot_bytecode_slice --unwind 5
spawn cpp_equivalence image-backing-debug LP64 64 image_backing -DCXXV_IMAGE_DEBUG
spawn cpp_equivalence image-backing-debug ILP32 32 image_backing -DCXXV_IMAGE_DEBUG
spawn cpp_equivalence process-group-lifetime LP64 64 process_group_lifetime --unwind 4
spawn cpp_equivalence process-group-lifetime ILP32 32 process_group_lifetime --unwind 4
spawn cpp_equivalence image-backing LP64 64 image_backing
spawn cpp_equivalence image-backing ILP32 32 image_backing
spawn cpp_equivalence snapshot-image-layout LP64 64 snapshot_image_layout
spawn cpp_equivalence snapshot-image-layout ILP32 32 snapshot_image_layout
spawn gc_stack_scan_entry LP64 64
spawn gc_stack_scan_entry ILP32 32
# The format-3 tag: with the previous version's tag the image is not a
# format-2 program for roots_do, which then skips the format-2 shrinking and
# scan of the live slice (format note 23).
gc_stack_scan_entry_old_tag() {
  local abi="$1" bits="$2"
  filtered_out gc-stack-scan-entry-old-tag "$abi" && return 0
  local inc="$ACXX_WORK/gc-stack-scan-entry-old-tag-$bits"
  mkdir -p "$inc" || return 1
  awk '/^void Stack::roots_do\(Program\* program, RootCallback\* cb\) \{$/ { active=1; found++ }
       active { print }
       active && /^}$/ { active=0 }
       END { if (found != 1 || active) exit 1 }' \
    "$REPO_ROOT/src/objects.cc" > "$inc/stack_roots_do.inc" || return 1
  cpp_violation gc-stack-scan-entry-old-tag "$abi" "$bits" gc_stack_scan_entry program.h \
    "scan precisely the relocated live slice after shrinking" \
    "bytecodes.data()[2] == 'C' && bytecodes.data()[3] == '3';" "bytecodes.data()[2] == 'C' && bytecodes.data()[3] == '2';" \
    "-I$inc" --unwind 9
}
spawn gc_stack_scan_entry_old_tag LP64 64
spawn gc_stack_scan_entry_old_tag ILP32 32
spawn cpp_equivalence gc-stack-shrink LP64 64 gc_stack_shrink --unwind 2
spawn cpp_equivalence gc-stack-shrink ILP32 32 gc_stack_shrink --unwind 2
spawn cpp_equivalence gc-root-iterator LP64 64 gc_root_iterator
spawn cpp_equivalence gc-root-iterator ILP32 32 gc_root_iterator
spawn cpp_equivalence gc-process-roots LP64 64 gc_process_roots --unwind 3
spawn cpp_equivalence gc-process-roots ILP32 32 gc_process_roots --unwind 3
spawn cpp_equivalence gc-current-task LP64 64 gc_current_task --unwind 3
spawn cpp_equivalence gc-current-task ILP32 32 gc_current_task --unwind 3
spawn cpp_equivalence gc-collection-phases LP64 64 gc_collection_phases --unwind 10
spawn cpp_equivalence gc-collection-phases ILP32 32 gc_collection_phases --unwind 10
spawn cpp_equivalence gc-overflow-registration LP64 64 gc_overflow_registration --unwind 9
spawn cpp_equivalence gc-overflow-registration ILP32 32 gc_overflow_registration --unwind 9
spawn cpp_equivalence gc-object-size LP64 64 gc_object_size --unwind 2
spawn cpp_equivalence gc-object-size ILP32 32 gc_object_size --unwind 2
spawn cpp_equivalence gc-object-roots LP64 64 gc_object_roots --unwind 2
spawn cpp_equivalence gc-object-roots ILP32 32 gc_object_roots --unwind 2
spawn cpp_equivalence gc-mark-range LP64 64 gc_mark_range
spawn cpp_equivalence gc-mark-range ILP32 32 gc_mark_range
spawn cpp_equivalence gc-overflow-byte LP64 64 gc_overflow_byte --unwind 9
spawn cpp_equivalence gc-overflow-byte ILP32 32 gc_overflow_byte --unwind 9
spawn cpp_equivalence gc-mark-queue LP64 64 gc_mark_queue
spawn cpp_equivalence gc-mark-queue ILP32 32 gc_mark_queue
spawn cpp_equivalence gc-page-type LP64 64 gc_page_type
spawn cpp_equivalence gc-page-type ILP32 32 gc_page_type
spawn cpp_equivalence gc-metadata-commit LP64 64 gc_metadata_commit
spawn cpp_equivalence gc-metadata-commit ILP32 32 gc_metadata_commit
spawn cpp_equivalence gc-metadata-layout LP64 64 gc_metadata_layout
spawn cpp_equivalence gc-metadata-layout ILP32 32 gc_metadata_layout
spawn cpp_equivalence gc-metadata-layout-ec618 ILP32 32 gc_metadata_layout --multi-property -DTOIT_FREERTOS
spawn cpp_equivalence gc-metadata-layout-esp32 ILP32 32 gc_metadata_layout --multi-property -DTOIT_FREERTOS -DCXXV_ESP32
spawn cpp_equivalence gc-remembered-card LP64 64 gc_remembered_card
spawn cpp_equivalence gc-remembered-card ILP32 32 gc_remembered_card
spawn cpp_equivalence gc-compacted-chunk-tails LP64 64 gc_compacted_chunk_tails --unwind 3
spawn cpp_equivalence gc-compacted-chunk-tails ILP32 32 gc_compacted_chunk_tails --unwind 3
spawn cpp_equivalence gc-compaction-destinations LP64 64 gc_compaction_destinations --unwind 3
spawn cpp_equivalence gc-compaction-destinations ILP32 32 gc_compaction_destinations --unwind 3
spawn cpp_equivalence gc-compaction-dead-visit LP64 64 gc_compaction_dead_visit --unwind 5
spawn cpp_equivalence gc-compaction-dead-visit ILP32 32 gc_compaction_dead_visit --unwind 5
spawn cpp_equivalence gc-compaction-live-visit LP64 64 gc_compaction_live_visit --unwind 4
spawn cpp_equivalence gc-compaction-live-visit ILP32 32 gc_compaction_live_visit --unwind 4
spawn cpp_equivalence gc-compaction-visit-switch LP64 64 gc_compaction_live_visit -DCXXV_SWITCH --unwind 4
spawn cpp_equivalence gc-compaction-visit-switch ILP32 32 gc_compaction_live_visit -DCXXV_SWITCH --unwind 4
spawn cpp_equivalence gc-compaction-fix-roots LP64 64 gc_compaction_fix_roots --unwind 33
spawn cpp_equivalence gc-compaction-fix-roots ILP32 32 gc_compaction_fix_roots --unwind 33
spawn cpp_equivalence gc-compaction-card-rank LP64 64 gc_compaction_card_rank
spawn cpp_equivalence gc-compaction-card-rank ILP32 32 gc_compaction_card_rank
spawn cpp_equivalence gc-compaction-sentinel LP64 64 gc_compaction_sentinel
spawn cpp_equivalence gc-compaction-sentinel ILP32 32 gc_compaction_sentinel
compaction_scan() {
  local abi="$1" bits="$2" inc="$ACXX_WORK/compaction-scan-$2"
  filtered_out gc-compaction-scan "$abi" && return 0
  mkdir -p "$inc" || return 1
  awk '/^GcMetadata::Destination GcMetadata::calculate_object_destinations[(]/ { planner=1 }
       planner && /^    while [(]dest.address <= dest.limit[)] [{]$/ { active=1; loops++ }
       active && /^        return dest;$/ { print "        reason = SOURCE_END;"; exits++ }
       active && /^    }$/ { print "      reason = ADVANCED; return dest;"; active=0; edges++; print; next }
       active { print }
       /^}/ { planner=0 }
       END { if (loops != 1 || exits != 1 || edges != 1 || active) exit 1 }' \
      "$REPO_ROOT/src/third_party/dartino/gc_metadata.cc" > "$inc/compaction_scan.inc" || return 1
  cpp_equivalence gc-compaction-scan "$abi" "$bits" gc_compaction_scan "-I$inc" --unwind 33
}
spawn compaction_scan LP64 64
spawn compaction_scan ILP32 32
compaction_switch() {
  local abi="$1" bits="$2" inc="$ACXX_WORK/compaction-switch-$2"
  filtered_out gc-compaction-switch "$abi" && return 0
  mkdir -p "$inc" || return 1
  awk '/^GcMetadata::Destination GcMetadata::calculate_object_destinations[(]/ { planner=1 }
       planner && /if [(]src == src_start[)] [{]/ { block++; active=1; next }
       active { print; if ($0 ~ /^[[:space:]]*goto restart;/) { active=0; jumps++ } }
       /^}/ { planner=0 }
       END { if (block != 1 || jumps != 1 || active) exit 1 }' \
      "$REPO_ROOT/src/third_party/dartino/gc_metadata.cc" > "$inc/compaction_switch.inc" || return 1
  awk '/^GcMetadata::Destination GcMetadata::calculate_object_destinations[(]/ { planner=1 }
       planner && /^    int overhang =/ { active=1; differences++ }
       active && /^    src_start = src;/ { active=0; ends++ }
       active { print }
       /^}/ { planner=0 }
       END { if (differences != 1 || ends != 1 || active) exit 1 }' \
      "$REPO_ROOT/src/third_party/dartino/gc_metadata.cc" > "$inc/compaction_overhang.inc" || return 1
  cpp_equivalence gc-compaction-switch "$abi" "$bits" gc_compaction_switch "-I$inc"
}
spawn compaction_switch LP64 64
spawn compaction_switch ILP32 32
# Three source cards, one retry at the same source line, and at most one
# object per backtracking walk. Unwinding assertions remain enabled.
metadata_class=N@toit@S@GcMetadata@
planner=${metadata_class}calculate_object_destinations
overhang_limits=(--unwind 4 --unwindsetname "$planner:1:2,$planner:3:2,${metadata_class}end_of_destination_of_last_live_object_starting_before:0:2,${metadata_class}last_line_that_fits:1:2")
spawn cpp_equivalence gc-compaction-overhang LP64 64 gc_compaction_overhang "${overhang_limits[@]}"
spawn cpp_equivalence gc-compaction-overhang ILP32 32 gc_compaction_overhang "${overhang_limits[@]}"
compaction_last_fit() {
  local abi="$1" bits="$2" inc="$ACXX_WORK/compaction-last-fit-$2"
  filtered_out gc-compaction-last-fit "$abi" && return 0
  mkdir -p "$inc" || return 1
  awk '/^uword GcMetadata::last_line_that_fits[(]/ { active=1; bodies++; sub(/GcMetadata::/, "CheckedPlanner::") }
       active {
         sizes += gsub(/object->size[(]program[)]/, "checked_size(object, program)")
         marks += gsub(/is_marked[(]object[)]/, "header_at(object->_raw())->marked")
         dests += gsub(/get_destination[(]object[)]/, "header_at(object->_raw())->destination")
         sentinels += gsub(/has_sentinel_at[(]object->_raw[(][)][)]/, "header_at(object->_raw())->sentinel")
         print
       }
       /^}/ { active=0 }
       END { if (bodies != 1 || sizes != 2 || marks != 1 || dests != 2 || sentinels != 3 || active) exit 1 }' \
      "$REPO_ROOT/src/third_party/dartino/gc_metadata.cc" > "$inc/compaction_last_fit.inc" || return 1
  cpp_equivalence gc-compaction-last-fit "$abi" "$bits" gc_compaction_last_fit "-I$inc" --reserve-first-page --unwind 5
}
spawn compaction_last_fit LP64 64
spawn compaction_last_fit ILP32 32
spawn cpp_equivalence gc-compaction-object-ends LP64 64 gc_compaction_object_ends --unwind 3
spawn cpp_equivalence gc-compaction-object-ends ILP32 32 gc_compaction_object_ends --unwind 3
spawn cpp_equivalence gc-metadata-access LP64 64 gc_metadata_access
spawn cpp_equivalence gc-metadata-access ILP32 32 gc_metadata_access
spawn cpp_equivalence gc-internal-ram-range ILP32 32 gc_internal_ram_range
spawn cpp_equivalence promotion-header LP64 64 promotion_header
spawn cpp_equivalence promotion-header ILP32 32 promotion_header
spawn cpp_equivalence free-list-bucket LP64 64 free_list_bucket --unwind 12
spawn cpp_equivalence free-list-bucket ILP32 32 free_list_bucket --unwind 12
spawn cpp_equivalence free-list-region LP64 64 free_list_region --unwind 4
spawn cpp_equivalence free-list-region ILP32 32 free_list_region --unwind 4
spawn cpp_equivalence free-list-selection LP64 64 free_list_selection --unwind 13
spawn cpp_equivalence free-list-selection ILP32 32 free_list_selection --unwind 13
spawn cpp_equivalence old-space-retry LP64 64 old_space_retry
spawn cpp_equivalence old-space-retry ILP32 32 old_space_retry
# array_allocation_verdict MODE LOG STATUS: process-array-allocation's MC_CHECK.
array_allocation_verdict() {
  "$ACXX_TOIT" run "$REPO_ROOT/verified/tools/array_allocation.toit" -- verdict "$@"
}
array_allocation() {
  local name="process-array-allocation/$1" bits="$2"
  mc_select "$name" || return 0
  source ../env.sh
  local modes=(proof) mode log inc
  (( QUICK )) || modes+=(young-filler old-filler unmarked-old)
  # verified/tools/array_allocation.toit writes the includes (heap.cc with
  # the initializer's postcondition, the two-space heap, mutated per mode)
  # and judges ESBMC's output: the proof must hold, each mutant mode must
  # fail with its own violated property.
  for mode in "${modes[@]}"; do
    log="$ACXX_WORK/logs/process-array-allocation-$bits-$mode.log"
    inc=$(mktemp -d "$ACXX_WORK/array-allocation.XXXXXXXX")
    if ! "$ACXX_TOIT" run "$REPO_ROOT/verified/tools/array_allocation.toit" -- \
        prepare "$mode" "$CXXV_SRC" "$inc" > "$log" 2>&1; then
      printf 'FAIL  %-40s the includes cannot be written, see %s\n' "$name:$mode" "$log"
      rm -rf "$inc"
      return 1
    fi
    MC_CHECK="array_allocation_verdict $mode" \
      mc_run "$name:$mode" "$log" "$ESBMC" ../harness/process_array_allocation.cc "-I$inc" \
        "${CXXV_FLAGS[@]}" -DTOIT_VERIFIED_CORE "-I$CXXV_SRC/third_party/dartino" \
        --std c++11 "--$bits" "-DCXXV_WORD_BITS=$bits" --overflow-check
    # (A listing keeps the includes: device-mc-check.sh and poly-view-check.sh
    # parse the harness with them; the next listing removes them.)
    [ $LIST = 1 ] || rm -rf "$inc"
    mc_report "$name:$mode" "" "$log" || return 1
  done
}
spawn array_allocation LP64 64
spawn array_allocation ILP32 32
spawn cpp_equivalence internal-string-allocation LP64 64 internal_string_allocation
spawn cpp_equivalence internal-string-allocation ILP32 32 internal_string_allocation
spawn cpp_equivalence external-blob-allocation LP64 64 external_blob_allocation
spawn cpp_equivalence external-blob-allocation ILP32 32 external_blob_allocation
spawn cpp_equivalence process-blob-allocation LP64 64 process_blob_allocation --memory-leak-check
spawn cpp_equivalence process-blob-allocation ILP32 32 process_blob_allocation --memory-leak-check
# The ESP32 configuration (device_esp32): the floor's refusal is part of the
# property there; with Process::sandbox_floor_allows always true, a
# sandbox's buffer is admitted whatever the free system heap read for it.
spawn cpp_violation process-blob-allocation-floor-ignored ILP32-esp32 32 process_blob_allocation process.h \
  "select exactly the valid allocation path" \
  "return room < 0 || size <= room;" "return true;" --memory-leak-check "${ESP32_CONFIG[@]}"
spawn cpp_equivalence byte-array-initialization LP64 64 byte_array_initialization
spawn cpp_equivalence byte-array-initialization ILP32 32 byte_array_initialization
entry encoder               pass "" encoder/message_encoder.gen.c
# The contracts of the encoder's size and width checks that no other mutant
# changes (mutation-check.sh's inventory): an encoding one byte over the
# limit not refused; fits() refusing a full buffer; a cardinal's 7-bit
# groups shifted by 6 (more bytes than the bound); a uint32 written as 8
# bytes.
mutant encoder-too-large-bound encoder/message_encoder.render src/messaging.h "Cannot prove" "" \
  "if (total_size() > MESSAGING_ENCODING_MAX_SIZE) too_large_ = true;" "if (total_size() > MESSAGING_ENCODING_MAX_SIZE + 1) too_large_ = true;"
mutant encoder-fits-full encoder/message_encoder.render src/messaging.h "Cannot prove" "" \
  "return cursor_ <= capacity_;" "return cursor_ < capacity_;"
mutant encoder-cardinal-shift encoder/message_encoder.render src/messaging.cc "Cannot prove|invariant" "" \
  "    value >>= 7;" "    value >>= 6;"
mutant encoder-uint32-width encoder/message_encoder.render src/messaging.cc "Cannot prove|No matching" "" \
  "write_bytes(&value, sizeof(uint32));" "write_bytes(&value, sizeof(uint64));"
entry ipc-map-traversal       pass "" encoder/ipc_map.gen.c
mutant ipc-map-traversal-value encoder/ipc_map.render src/messaging.cc 'map_prefix|failed_pair' "" \
    'Object* value = array->at(i + 1);' 'Object* value = array->at(i);'
mutant ipc-map-traversal-tombstone encoder/ipc_map.render src/messaging.cc 'map_prefix|failed_pair' "" \
    'if (is_smi(key) || HeapObject::cast(key)->class_id() != program_->tombstone_class_id())' 'if (true)'
mutant ipc-map-traversal-short encoder/ipc_map.render src/messaging.cc 'length|size|count' "" \
    'return count == size;' 'return true;'
entry ipc-array-traversal     pass "" encoder/ipc_array.gen.c
mutant ipc-array-traversal-list-range encoder/ipc_array.render src/messaging.cc 'readable_slice|trace|Cannot prove' "" \
    'if (!is_smi(size) || to > Smi::value(size)) return false;' 'if (!is_smi(size)) return false;'
mutant ipc-array-traversal-list-start encoder/ipc_array.render src/messaging.cc 'trace|Cannot prove' "" \
    'return encode_array(array, from, to);' 'return encode_array(array, 0, to);'
mutant ipc-array-traversal-slice-start encoder/ipc_array.render src/messaging.cc 'trace|Cannot prove' "" \
    'return encode_list(backing, from, to);' 'return encode_list(backing, 0, to);'
mutant ipc-array-traversal-repeat encoder/ipc_array.render src/messaging.cc 'nth' "" \
    'if (!encode_any(object->at(i))) return false;' 'if (!encode_any(object->at(from))) return false;'
# The bound of write_cardinal's bytes (encoder/cardinal.h), with Z3.
entry cardinal              pass "" encoder/cardinal.c -prover z3v4.5

# 4. Reverted bugs. f708ad5d (message encoder bounds):
# - encode_array with only the release-dropped ASSERT(from <= to): the
#   negative element count of a slice with to < from;
mutant f708ad5d-count encoder/message_encoder.render src/messaging.cc "underflow" "" \
  "if (from < 0 || from > to || to > object->length()) return false;" "ASSERT(from <= to);"
# - without the length check: the read past the backing array (the loop
#   cannot keep `to <= length`);
mutant f708ad5d-read encoder/message_encoder.render src/messaging.cc "to <= o_len|index < o_len" "" \
  "if (from < 0 || from > to || to > object->length()) return false;" "if (from < 0 || from > to) return false;"
# - encode_map without the bound on the backing: the read past it.
mutant f708ad5d-map encoder/message_encoder.render src/messaging.cc "i < o_len" "" \
  "count < size && i + 1 < limit; i += 2)" "count < size; i += 2)"
# The 32-bit size fix (README, "Findings"): a blob checked against twice
# what is left: the sizes leave the bound (on ILP32 they overflowed).
mutant encoder-copy-size encoder/message_encoder.render src/messaging.cc "1073741823 \+ 32|overflow" "" \
  "if (length > MESSAGING_ENCODING_MAX_SIZE - total_size()) {" \
  "if (length > MESSAGING_ENCODING_MAX_SIZE + MESSAGING_ENCODING_MAX_SIZE - total_size()) {"
# ... and the same for a transferred byte array.
mutant encoder-transfer-size encoder/message_encoder.render src/messaging.cc "1073741823 \+ 32|overflow" "" \
  "if (bytes.length() > MESSAGING_ENCODING_MAX_SIZE - total_size()) {" \
  "if (bytes.length() > MESSAGING_ENCODING_MAX_SIZE + MESSAGING_ENCODING_MAX_SIZE - total_size()) {"
# The external tables: one reservation too many writes past copied_ or
# transferred_.
mutant encoder-externals-bound encoder/message_encoder.render src/messaging.cc "<= 8" "" \
  "if (externals_count_ >= MESSAGING_ENCODING_MAX_EXTERNALS) {" "if (externals_count_ > MESSAGING_ENCODING_MAX_EXTERNALS) {"
# The string copy's terminator read from the content (README, "Findings"):
# one byte past the blob.
mutant encoder-copy-terminator encoder/message_encoder.render src/messaging.cc "No matching heap chunks: \[_\]chars" "" \
  "memcpy(data, source, length);" "memcpy(data, source, length + extra);"
# The writers' room (branch ipc/prove-assumptions: they replaced the
# assumption two_pass_room): a byte, a copy past the room; a table entry
# past the table; a header and table that do not fit the buffer; the header
# written without a table (no room for it).
mutant encoder-byte-room encoder/message_encoder.render src/messaging.h "No matching|uchars|Cannot prove" "" \
  "if (cursor_ < capacity_) buffer_[cursor_] = value;" "if (cursor_ <= capacity_) buffer_[cursor_] = value;"
mutant encoder-bytes-room encoder/message_encoder.render src/messaging.cc "No matching|uchars|Cannot prove" "" \
  "if (0 < length && length <= capacity_ - cursor_) {" "if (0 < length && length <= capacity_ - cursor_ + 1) {"
mutant encoder-table-room encoder/message_encoder.render src/messaging.cc "No matching|chars|Cannot prove" "" \
  "if (index < table_size_) {" "if (index <= table_size_) {"
mutant encoder-header-room encoder/message_encoder.render src/messaging.cc "No matching|uchars|Cannot prove" "" \
  "if (externals <= MESSAGING_ENCODING_MAX_EXTERNALS && messaging_encoding_offset(externals) <= size) {" "if (externals <= MESSAGING_ENCODING_MAX_EXTERNALS) {"
mutant encoder-finish-room encoder/message_encoder.render src/messaging.cc "No matching|chars|Cannot prove" "" \
  "if (buffer_ == null || cursor_ > capacity_ || blocks_ != table_size_)" "if (cursor_ > capacity_ || blocks_ != table_size_)"

# The message decoder (TISON from untrusted bytes; IPC from any message:
# the header and the table bound every read and every block).
# `-allow_dead_code`: the `return null` after decode_any's switch (every
# case returns).
DEC_OPTS="-allow_dead_code -prover z3v4.5"
mutant finalizer-delivery-keep decoder/message_decoder.render src/heap.cc "Cannot prove|No matching" "$DEC_OPTS" \
  "if (node->keep_after_callback())" "if (!node->keep_after_callback())"
mutant finalizer-delivery-detach decoder/message_decoder.render verified/cxx/annotated/model/finalizer_fifo.h "Cannot prove|No matching" "$DEC_OPTS" \
  "SOURCE::  *head = *next;\n  *next = 0;" "  *head = *next;"
mutant finalizer-ready-queue decoder/message_decoder.render src/heap.h "No matching|Cannot prove" "$DEC_OPTS" \
  "return !runnable_finalizers_.is_empty();" "return !registered_callback_finalizers_.is_empty();"
mutant finalizer-ready-inverted decoder/message_decoder.render src/heap.h "Cannot prove" "$DEC_OPTS" \
  "return !runnable_finalizers_.is_empty();" "return runnable_finalizers_.is_empty();"
mutant task-has-messages-pressure decoder/message_decoder.render src/primitive_core.cc "Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(task_has_messages)@@heap->max_external_allocation() < 0" "heap->max_external_allocation() <= 0"
mutant task-has-messages-mailbox decoder/message_decoder.render src/primitive_core.cc "Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(task_has_messages)@@return BOOL(message != null);" "return BOOL(message == null);"
mutant decoder-clear-main-arguments decoder/message_decoder.render src/process.h "No matching|Cannot prove" "$DEC_OPTS" \
  "void clear_main_arguments()@@main_arguments_ = null;" "spawn_arguments_ = null;"
entry decoder               pass "" decoder/message_decoder.gen.c -allow_dead_code -prover z3v4.5
# The contracts of the decoder's fixed-width readers that no other mutant
# changes (mutation-check.sh's inventory): read_uint32's room check one
# byte too large (a read past the input); decode_double without its
# overflow check (a success past the input's end).
mutant decoder-read-uint32-room decoder/message_decoder.render src/messaging.cc "Cannot prove|No matching" "$DEC_OPTS" \
  "uint32 MessageDecoder::read_uint32()@@  if (next <= size_) {" "  if (next <= size_ + 1) {"
mutant decoder-double-overflow decoder/message_decoder.render src/messaging.cc "Cannot prove" "$DEC_OPTS" \
  "Object* MessageDecoder::decode_double()@@  if (value == 0 && overflown()) return mark_malformed();" ""
# The bound of read_cardinal's digits (decoder/radix.h), with Z3.
# `-allow_dead_code`: on ILP32 the cases of the shifts above 28.
entry radix                 pass "" decoder/radix.c -allow_dead_code -prover z3v4.5
# The length checks before the inline copies: the copy leaves the input.
mutant decoder-string-length decoder/message_decoder.render src/messaging.cc "result (63|31)\)\) cap" "$DEC_OPTS" \
  "MessageDecoder::decode_string(bool inlined)@@if (length < 0 || length > remaining()) return mark_malformed();" "if (length < 0) return mark_malformed();"
mutant decoder-byte-array-length decoder/message_decoder.render src/messaging.cc "1073741823|div 18446744073709551615 4|div 4294967295 4" "$DEC_OPTS" \
  "MessageDecoder::decode_byte_array(bool inlined)@@if (length < 0 || length > remaining()) return mark_malformed();" "if (length < 0) return mark_malformed();"
# The length checks before the array and map allocations: an allocation
# larger than the input left.
mutant decoder-array-length decoder/message_decoder.render src/messaging.cc "result (63|31)\) \(- cap" "$DEC_OPTS" \
  "if (length < 0 || length > remaining() || length > Array::max_length_in_process()) {" "if (length < 0 || length > Array::max_length_in_process()) {"
mutant decoder-map-length decoder/message_decoder.render src/messaging.cc "\(\* 2 \(truncate_signed result (63|31)\)\) \(- cap" "$DEC_OPTS" \
  "if (size < 0 || size > remaining() / 2 || size > Array::max_length_in_process() / 2) {" "if (size < 0 || size > Array::max_length_in_process() / 2) {"
# The nesting limit (#3362) taken out: the recursion is unbounded.
mutant decoder-nesting decoder/message_decoder.render src/messaging.cc "n 1\) 64" "$DEC_OPTS" \
  "  if (nesting_ > MESSAGING_DECODING_MAX_NESTING) return mark_malformed();\n" ""
# The fixed-size readers' bound: a read past the input.
mutant decoder-uint64-bound decoder/message_decoder.render src/messaging.cc "8 \(- cap c\)" "$DEC_OPTS" \
  "MessageDecoder::read_uint64()@@if (next <= size_) {" "if (next <= size_ + 1) {"
# read_uint8, in the header (mutant.sh copies the changed header into the
# mutant's src/): the byte at the end of the input is read.
mutant decoder-uint8-bound decoder/message_decoder.render src/messaging.h "No matching|uchars|cap" "$DEC_OPTS" \
  "return (cursor < size_) ? buffer_[cursor] : 0;" "return (cursor <= size_) ? buffer_[cursor] : 0;"
# read_cardinal_64: without the size check (#3362) the shift is
# undefined; without the digit check (wave 3) the sum wraps.
mutant decoder-cardinal-shift decoder/message_decoder.render src/messaging.cc "shift|7 \* k|digit|overflow" "$DEC_OPTS" \
  "if (shift >= 64 || digit > (UINT64_MAX >> shift)) {" "if (digit > (UINT64_MAX >> shift)) {"
mutant decoder-cardinal-digit decoder/message_decoder.render src/messaging.cc "18446744073709551615|overflow|digit" "$DEC_OPTS" \
  "if (shift >= 64 || digit > (UINT64_MAX >> shift)) {" "if (shift >= 64) {"
# read_cardinal: a 64-bit cardinal is not a word on ILP32 (on LP64 the
# check is dead): without the check the conversion to uword overflows.
mutant decoder-cardinal-word decoder/message_decoder.render src/messaging.cc "ILP32:overflow|truncat|uword" "$DEC_OPTS" \
  "  if (result > UINTPTR_MAX) {\n    mark_malformed();\n    return 0;\n  }\n  return static_cast<uword>(result);" "  return static_cast<uword>(result);"
# Finding 3 (wave 4): the smi tags' magnitude above INT64_MAX (the
# conversion to int64 overflows); without the smi range check in
# decode_integer a value in the smi range is allocated as a large integer
# (not canonical: decode_integer's postcondition, a smi for a value in the
# smi range, fails; until wave 6 the allocator's `canonical` clause did).
mutant decoder-smi-magnitude decoder/message_decoder.render src/messaging.cc "overflow|int64|9223372036854775807" "$DEC_OPTS" \
  "case TAG_POSITIVE_SMI: {\n      uint64 value = read_cardinal_64();\n      if (value > static_cast<uint64>(INT64_MAX)) return mark_malformed();\n" "case TAG_POSITIVE_SMI: {\n      uint64 value = read_cardinal_64();\n"
mutant decoder-negative-smi-magnitude decoder/message_decoder.render src/messaging.cc "overflow|int64|9223372036854775807" "$DEC_OPTS" \
  "case TAG_NEGATIVE_SMI: {\n      uint64 value = read_cardinal_64();\n      if (value > static_cast<uint64>(INT64_MAX)) return mark_malformed();\n" "case TAG_NEGATIVE_SMI: {\n      uint64 value = read_cardinal_64();\n"
mutant decoder-integer-canonical decoder/message_decoder.render src/messaging.cc "smi_range|smi_val|is_smi_w" "$DEC_OPTS" \
  "  if (Smi::is_valid(value)) return Smi::from(static_cast<word>(value));\n" ""
# decode_external_data (the external message handlers, wave 4): without
# the inline length check the int conversion and the copy's length are
# unbounded (a negative int was a huge memcpy).
mutant decoder-external-inline-length decoder/message_decoder.render src/messaging.cc "pow_nat|truncate|<= 0 n|overflow|underflow" "$DEC_OPTS" \
  "    // As in decode_byte_array: the inline content is in the message.\n    word cardinal = read_cardinal();\n    if (cardinal < 0 || cardinal > remaining()) {\n      mark_malformed();\n      return false;\n    }\n" "    // As in decode_byte_array: the inline content is in the message.\n    word cardinal = read_cardinal();\n"
mutant decoder-external-string-length decoder/message_decoder.render src/messaging.cc "pow_nat|truncate|<= 0 n|overflow|underflow" "$DEC_OPTS" \
  "  } else if (tag == TAG_STRING_INLINE) {\n    word cardinal = read_cardinal();\n    if (cardinal < 0 || cardinal > remaining()) {\n      mark_malformed();\n      return false;\n    }\n" "  } else if (tag == TAG_STRING_INLINE) {\n    word cardinal = read_cardinal();\n"
# The externals table: one entry too many is written past it.
mutant decoder-externals-bound decoder/message_decoder.render src/messaging.cc "pointers|intptrs|No matching|<= 8|index" "$DEC_OPTS" \
  "if (index >= ARRAY_SIZE(externals_)) {" "if (index > ARRAY_SIZE(externals_)) {"
# The ownership of a message's out-of-line blocks (wave 5). The malformed
# message delivered as decoded (the fix of 05159afd taken out): the blocks
# after the error stay with nobody (dec_finish needs a success).
mutant receive-malformed-delivered decoder/message_decoder.render src/primitive_core.cc "MALFORMED|st != 2|2 != st|Cannot prove" "$DEC_OPTS" \
  "PRIMITIVE(task_receive_message)@@if (decoder.malformed_input()) {" "if (false && decoder.malformed_input()) {"
mutant arguments-malformed-delivered decoder/message_decoder.render src/primitive_core.cc "MALFORMED|st != 2|2 != st|Cannot prove" "$DEC_OPTS" \
  "PRIMITIVE(main_arguments)@@if (decoder.malformed_input()) {" "if (false && decoder.malformed_input()) {"
# A failed decode that keeps the objects' finalizers: the lent blocks are
# not the message's again (a double free when the message is retried or
# deleted).
mutant receive-no-give-back decoder/message_decoder.render src/primitive_core.cc "dec_back|No matching" "$DEC_OPTS" \
  "PRIMITIVE(task_receive_message)@@decoder.remove_disposing_finalizers();" "decoder.success();"
# The retry rule's process part: a failure for want of memory that drops
# the message, or the arguments, is rejected.
mutant receive-oom-drops-message decoder/message_decoder.render src/primitive_core.cc "Cannot prove.*oom_error" "$DEC_OPTS" \
  "PRIMITIVE(task_receive_message)@@      FAIL(ALLOCATION_FAILED);" \
  "      //@ open queued(message);\n      //@ close dying(message);\n      process->remove_first_message();\n      FAIL(ALLOCATION_FAILED);"
mutant arguments-oom-drops-slot decoder/message_decoder.render src/primitive_core.cc "Cannot prove.*oom_error" "$DEC_OPTS" \
  "PRIMITIVE(main_arguments)@@    FAIL(ALLOCATION_FAILED);" \
  "    process->clear_main_arguments();\n    MessageDecoder::deallocate(arguments);\n    FAIL(ALLOCATION_FAILED);"
mutant spawn-arguments-oom-drops-slot decoder/message_decoder.render src/primitive_core.cc "Cannot prove.*oom_error" "$DEC_OPTS" \
  "PRIMITIVE(spawn_arguments)@@    FAIL(ALLOCATION_FAILED);" \
  "    process->clear_spawn_arguments();\n    MessageDecoder::deallocate(arguments);\n    FAIL(ALLOCATION_FAILED);"
# The receipt's admission to the heap quota (branch fix/receive-quota): a
# refusal (no room now) that keeps the objects' finalizers (the lent
# blocks are not the message's again), or that drops the message (the
# retry rule: an out-of-memory result leaves the mailbox); a message that
# never fits dropped with an out-of-memory error (it would be retried
# with the message gone).
mutant receive-admission-no-give-back decoder/message_decoder.render src/primitive_core.cc "dec_back|No matching" "$DEC_OPTS" \
  "own live data leaves no room@@decoder.remove_disposing_finalizers();" "decoder.success();"
mutant receive-admission-drops-message decoder/message_decoder.render src/primitive_core.cc "Cannot prove.*oom_error" "$DEC_OPTS" \
  "own live data leaves no room@@      FAIL(ALLOCATION_FAILED);" \
  "      //@ open queued(message);\n      //@ close dying(message);\n      process->remove_first_message();\n      FAIL(ALLOCATION_FAILED);"
mutant receive-never-fit-oom decoder/message_decoder.render src/primitive_core.cc "Cannot prove.*oom_error" "$DEC_OPTS" \
  "it would block the mailbox for good@@      return process->null_object();" "      FAIL(ALLOCATION_FAILED);"
# The retry rule's heap part (branch proofs/receive-retry): the decoder
# writes only the objects it allocates (every decode function ensures
# `forall(objs, (same_obj)(H, H2))`, which the three receive primitives'
# `oom_clean` rests on). A decoder that writes an object it did not
# allocate (the decoded element, for all the decoder knows an object of
# the heap before the call) instead of its new array is rejected where the
# write is not one of its own objects' (same_write's premise).
mutant decoder-writes-decoded decoder/message_decoder.render src/messaging.cc "Cannot prove.*put_field.*fupdate" "$DEC_OPTS" \
  "MessageDecoder::decode_array()@@    result->at_put(i, inner);" \
  "    if (is_array(inner) && Array::cast(inner)->length() > 0) Array::cast(inner)->at_put(0, result); else result->at_put(i, inner);"
# One finalizer bit left set: its block is still lent.
mutant receive-give-back-bound decoder/message_decoder.render src/messaging.cc "lent|finalized|invariant|Cannot prove|No matching" "$DEC_OPTS" \
  "MessageDecoder::remove_disposing_finalizers()@@for (unsigned i = 0; i < externals_count(); i++)" "for (unsigned i = 0; i + 1 < externals_count(); i++)"
# A dropped message freed without its blocks (a leak): the message is
# whole again (msg_whole), which free does not take.
mutant arguments-drop-leak decoder/message_decoder.render src/primitive_core.cc "leak|msg_blocks|malloc_block" "$DEC_OPTS" \
  "PRIMITIVE(main_arguments)@@MessageDecoder::deallocate(arguments);" "free(arguments);"
# A decoded message freed with its blocks: the objects own them (a double
# free when their finalizers run).
mutant receive-success-free-all decoder/message_decoder.render src/primitive_core.cc "msg_whole|No matching" "$DEC_OPTS" \
  "system_message->free_data_but_keep_externals();" "system_message->free_data_and_externals();"
# A block lent to an object that is not in the externals table: nobody can
# give it back.
mutant decoder-unregistered-block decoder/message_decoder.render src/messaging.cc "dec_pend|leak|Cannot prove|No matching" "$DEC_OPTS" \
  "    if (result) register_external(result, length);\n" ""
# The deallocation (the table of the header): a block freed twice, the last
# block not freed.
mutant deallocate-double-free decoder/message_decoder.render src/messaging.cc "malloc_block|No matching" "$DEC_OPTS" \
  "    free(blocks[i]);" "    free(blocks[i]);\n    free(blocks[i]);"
mutant deallocate-leak decoder/message_decoder.render src/messaging.cc "leak|msg_blocks|malloc_block|Cannot prove|No matching" "$DEC_OPTS" \
  "for (uint32 i = 0; i < count; i++)" "for (uint32 i = 0; i + 1 < count; i++)"
# The message format (branch ipc/prove-assumptions): the checks that
# replaced the assumptions ipc_room, ipc_pointer, ipc_external, ipc_end,
# ipc_begin and ipc_length. A block read past the table; a block length not
# checked (the allocation over it needs a content length); a header with
# more blocks than the externals table holds, or an encoding above the
# size limit (ILP32: its length is not a word); a success with a block
# left over (nobody frees it); the external decoders without their block
# count checks (a block left over after the data is handed out).
mutant decoder-block-table-bound decoder/message_decoder.render src/messaging.cc "No matching|intptrs|pointers|Cannot prove" "$DEC_OPTS" \
  "if (blocks_read_ >= block_count_)" "if (blocks_read_ > block_count_)"
mutant decoder-block-length decoder/message_decoder.render src/messaging.cc "Cannot prove" "$DEC_OPTS" \
  "if (block_length >= MESSAGING_ENCODING_MAX_SIZE)" "if (false)"
mutant decoder-header-count decoder/message_decoder.render src/messaging.cc "Cannot prove|overflow" "$DEC_OPTS" \
  "if (count > MESSAGING_ENCODING_MAX_EXTERNALS || size > MESSAGING_ENCODING_MAX_SIZE) {" "if (size > MESSAGING_ENCODING_MAX_SIZE) {"
mutant decoder-header-size decoder/message_decoder.render src/messaging.cc "Cannot prove|overflow" "$DEC_OPTS" \
  "if (count > MESSAGING_ENCODING_MAX_EXTERNALS || size > MESSAGING_ENCODING_MAX_SIZE) {" "if (count > MESSAGING_ENCODING_MAX_EXTERNALS) {"
mutant decoder-blocks-left decoder/message_decoder.render src/messaging.cc "Cannot prove" "$DEC_OPTS" \
  "if (blocks_read_ != block_count_)" "if (false)"
mutant decoder-external-only-block decoder/message_decoder.render src/messaging.cc "Cannot prove" "$DEC_OPTS" \
  "if (block_count_ != 1)" "if (false)"
mutant decoder-external-inline-no-block decoder/message_decoder.render src/messaging.cc "Cannot prove" "$DEC_OPTS" \
  "if (block_count_ != 0)" "if (false)"

mutant finalizer-roots-weak-closure prims/finalizers.render src/heap_roots.cc "Cannot prove" "-prover z3v4.5" \
  "void WeakMapFinalizerNode::roots_do@@  cb->do_root(reinterpret_cast<Object**>(&lambda_));" ""
mutant finalizer-roots-ordinary-duplicate prims/finalizers.render src/heap_roots.cc "Cannot prove" "-prover z3v4.5" \
  "void ToitFinalizerNode::roots_do@@  cb->do_root(reinterpret_cast<Object**>(&lambda_));" "  cb->do_root(reinterpret_cast<Object**>(&key_));"
entry byte-array-ownership pass "" model/byte_array_ownership.gen.c -prover z3v4.5
mutant byte-array-ownership-borrowed model/byte_array_ownership.render src/objects.h "Cannot prove" "-prover z3v4.5" \
  'return has_active_finalizer();' 'return true;'
entry finalizer-primitives pass "" prims/finalizers.gen.c -prover z3v4.5
mutant finalizer-primitives-unlink-tail prims/finalizers.render src/heap.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "SIDECAR::      if (next == 0) queue->tail_ = prev;" ""
mutant finalizer-primitives-unlink-key prims/finalizers.render src/heap.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "SIDECAR::bool discard = (uword)current->key_ == (uword)key;" "bool discard = (uword)current->key_ != (uword)key;"
mutant finalizer-primitives-lost-tail prims/finalizers.render verified/cxx/annotated/model/finalizer_nodes.h "Cannot prove|No matching" "-prover z3v4.5" \
  "SOURCE::  callback_prepend_links((void **)&q->anchor_.next_, (void **)&q->tail_, (void **)&n->next_, n);" \
  "  callback_prepend_links((void **)&q->anchor_.next_, (void **)&q->tail_, (void **)&n->next_, n);\n  q->tail_ = n;"
mutant finalizer-primitives-readonly prims/finalizers.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "if (object->on_program_heap(process)) return BOOL(false);" "if (false) return BOOL(false);"
mutant finalizer-primitives-instance prims/finalizers.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "PRIMITIVE(remove_finalizer)@@  if (!is_instance(object)) return BOOL(false);" ""
mutant finalizer-primitives-weak prims/finalizers.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "PRIMITIVE(add_finalizer)@@    make_weak = true;" "    make_weak = false;"
mutant finalizer-primitives-duplicate prims/finalizers.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "if (already_active) FAIL(ALREADY_EXISTS);" "if (!already_active) FAIL(ALREADY_EXISTS);"
mutant finalizer-primitives-allocation prims/finalizers.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "finalizer, make_weak)) FAIL(MALLOC_FAILED);" "finalizer, make_weak)) FAIL(ALREADY_EXISTS);"
# The retry obligation (CONTRACTS.toml [prim_retry], `oom_clean`): an
# out-of-memory error after the finalizer is registered and the header
# flag set (the call after the GC would find it registered).
mutant finalizer-primitives-oom-after-effect prims/finalizers.render src/primitive_core.cc "oom_clean" "-prover z3v4.5" \
  "PRIMITIVE(add_finalizer)@@  return process->null_object();" "  FAIL(MALLOC_FAILED);"
mutant finalizer-primitives-header model/byte_array_ownership.render src/objects.h "Cannot prove" "-prover z3v4.5" \
  "if (has_forwarding_address()) {\n      target = forwarding_address();" "if (false) {\n      target = forwarding_address();"
mutant finalizer-primitives-node-kind prims/finalizers.render src/heap.cc "Cannot prove" "-prover z3v4.5" \
  "auto weak_node = _new WeakMapFinalizerNode" "auto weak_node = _new ToitFinalizerNode"
mutant finalizer-primitives-node-callback prims/finalizers.render src/heap_roots.h "Cannot prove" "-prover z3v4.5" \
  "FinalizerNode(key, heap), lambda_(lambda)" "FinalizerNode(key, heap), lambda_(key)"
mutant finalizer-primitives-missing-set prims/finalizers.render src/heap.cc "No matching|Cannot prove" "-prover z3v4.5" \
  "bool ObjectHeap::add_callable_finalizer@@  key->set_has_active_finalizer();" ""
mutant finalizer-primitives-missing-clear prims/finalizers.render src/heap.cc "No matching|Cannot prove" "-prover z3v4.5" \
  "void ObjectHeap::remove_callable_finalizer@@  key->clear_has_active_finalizer();" ""
mutant finalizer-primitives-set-mask prims/finalizers.render src/objects.h "Cannot prove" "-prover z3v4.5" \
  "header_word |= 1 << HeapObject::FINALIZER_BIT_OFFSET;" "header_word |= 2 << HeapObject::FINALIZER_BIT_OFFSET;"
entry byte-content          pass "" blob/byte_content.gen.c
mutant byte-content-finalizer-map blob/byte_content.render src/objects.cc "Cannot prove" "" \
  "if (is_instance(this) && class_id() == program->map_class_id())" "if (is_instance(this) && class_id() != program->map_class_id())"
mutant byte-content-finalizer-view blob/byte_content.render src/objects.cc "Cannot prove" "" \
  "    // the header, and it's also for VM finalizers, that free external memory.\n    return false;" "    return true;"
mutant byte-content-slice-length blob/byte_content.render src/objects.cc "decoded_length" "" \
  "*length = to_value - from_value;" "*length = 0;"
# 357d1127 (#3373, byte_content nesting) reverted: without the depth limit
# the recursive call's precondition (depth + 1 <= MAX) fails.
mutant byte-content-357d1127 blob/byte_content.render src/objects.cc "depth" "" \
  "    if (depth >= MAX_BYTE_CONTENT_DEPTH) return false;" ""
# A slice's `to` not checked against the content: the pointer leaves the blob.
mutant byte-content-slice-to blob/byte_content.render src/objects.cc "pointer_within_limits|blob_in" "" \
  "from_value <= to_value && to_value <= *length) {" "from_value <= to_value) {"

entry utf8-validator        pass "" utf8/validator.gen.c
# Its mutant (mutation-check.sh): the validator asked about the buffer from
# its second byte on (one byte past its end).
mutant utf8-validator-start utf8/validator.render src/utils.cc 'Cannot prove|No matching' "" \
  'return utf8_is_valid(buffer, length);' 'return utf8_is_valid(buffer + 1, length);'
for target in LP64 ILP32; do
  if [ "$TIER" = fast ] && [[ "utf8-wp/$target" == *"$filter"* ]]; then spawn ./utf8/wp.sh "$target"; fi
done
entry utf16-to-8            pass "" utf8/utf_16_to_8.gen.c -prover z3v4.5
mutant utf16-to-8-byte-order utf8/utf_16_to_8.render src/utils.cc "Cannot prove" "-prover z3v4.5" \
  "return input[offset] + (input[offset + 1] << 8);" "return input[offset + 1] + (input[offset] << 8);"
mutant utf16-to-8-write-count prims/blob_validation.render src/primitive_core.cc "Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "return written == output.length();" "return written >= 0;"
mutant utf16-to-8-byte utf8/utf_16_to_8.render src/utils.cc "Cannot prove" "-prover z3v4.5" \
  "output[size]     = 0xf0 + (c >> 18);" "output[size]     = 0xe0 + (c >> 18);"
mutant utf16-to-8-unpaired utf8/utf_16_to_8.render src/utils.cc "Cannot prove" "-prover z3v4.5" \
  "int decoded = 0xfffd;" "int decoded = 0xfffc;"
mutant utf16-to-8-capacity utf8/utf_16_to_8.render src/utils.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "if (size + 2 >= output_length) return -1;" "if (size + 2 > output_length) return -1;"
entry utf8                  pass "" utf8/utf_8_to_16.gen.c -prover z3v4.5
mutant utf8-sizing-error utf8/utf_8_to_16.render src/utils.cc "Cannot prove" "-prover z3v4.5" \
  "word Utils::utf_8_to_16@@  return size;" "  return output ? size : -1;"
mutant utf8-surrogate-count utf8/utf_8_to_16.render src/utils.cc "utf16_units" "-prover z3v4.5" \
  "word Utils::utf_8_to_16@@      size += 2;" "      size += 1;"
mutant utf8-surrogate-write utf8/utf_8_to_16.render src/utils.cc "initialized_units" "-prover z3v4.5" \
  "        output[size + 1] = 0xdc00 + (c & 0x3ff);" ""
# 07c24665 (UTF-8 decoding read past the input) reverted: the first byte
# announcing 1 or more than 4 bytes reaches payload_from_prefix (the UB
# shift `1 << (7 - 8)` the first pilot's tools found)...
mutant utf8-07c24665 utf8/utf_8_to_16.render src/utils.cc "utf8_count" "-prover z3v4.5" \
  "if (prefix > Utils::MAX_ASCII && (count < 2 || count > 4 || count > length - i)) {\n      c = 0xfffd;\n      count = 1;\n    } else if (prefix > Utils::MAX_ASCII) {" \
  "if (prefix > Utils::MAX_ASCII) {"
# ... and with only its length check taken out, the continuation bytes
# cannot be shown to fit in the remaining input.
mutant utf8-overread utf8/utf_8_to_16.render src/utils.cc "Cannot prove \(<= count[0-9]* \(- length[0-9]* i" "-prover z3v4.5" \
  "count > 4 || count > length - i)" "count > 4)"

# The Rust/C++ boundary of src/interpreter_v2.cc (wave 6; stack growth
# since wave 1): the leaf contracts of CONTRACTS.toml. `-allow_dead_code`:
# the trace of Flags::primitives, a constant false in release builds.
FFI_OPTS="-allow_dead_code -prover z3v4.5"
entry ffi                   pass "" ffi/interpreter_v2.gen.c -allow_dead_code -prover z3v4.5
entry array-init            pass "" ffi/array_init.gen.c -prover z3v4.5
mutant array-init-skip-slot ffi/array_init.render src/objects.h "invariant|Cannot prove condition|No matching heap chunks" "-prover z3v4.5" \
  "void _initialize_no_write_barrier(word length, Object* filler)@@index < length;" "index + 1 < length;"
mutant ffi-gc-dispatch-barrier ffi/interpreter_v2.render src/interpreter_v2.cc "remembered_stack" "$FFI_OPTS" \
  "static void v2_gc(Process* process@@  GcMetadata::insert_into_remembered_set(process->task()->stack());" ""
mutant ffi-gc-dispatch-mode ffi/interpreter_v2.render src/interpreter_v2.cc "gc_returned" "$FFI_OPTS" \
  "scheduler()->gc(process, malloc_failed, attempts > 1 || force_cross_process);" "scheduler()->gc(process, malloc_failed, attempts > 1);"
mutant ffi-gc-dispatch-report ffi/interpreter_v2.render src/interpreter_v2.cc "gc_returned|gc_action|allocation_reported" "$FFI_OPTS" \
  "static void v2_gc(Process* process@@if (attempts == 3)" "if (attempts == 2)"
mutant ffi-array-filler ffi/interpreter_v2.render src/interpreter_v2.cc "all_eq" "$FFI_OPTS" \
  "length, static_cast<Object*>(filler)));" "length, static_cast<Object*>(nullptr)));"
mutant ffi-error-tag ffi/interpreter_v2.render src/primitive.h "is_marked|Cannot prove condition" "$FFI_OPTS" \
  "== Object::MARKED_TAG;" "!= Object::MARKED_TAG;"
# An immediate error must name an existing root even when no primitive
# promises which marked word it returned. The first unused index matters.
mutant ffi-error-root-bound ffi/interpreter_v2.render src/primitive.cc "Cannot prove.*shiftright.*35" "$FFI_OPTS" \
  "if (index >= Program::ROOT_COUNT)" "if (index > Program::ROOT_COUNT)"
mutant ffi-slot-position ffi/interpreter_v2.render src/objects.h "Cannot prove.*result|Cannot prove.*slot" "$FFI_OPTS" \
  "_array_address(length() - 1 - position)" "_array_address(length() - position)"
mutant ffi-stack-top-offset ffi/interpreter_v2.render src/objects.h "Cannot prove.*result top" "$FFI_OPTS" \
  "word top() const@@return _word_at(TOP_OFFSET);" "return _word_at(LENGTH_OFFSET);"
# The frame top word (format 3: a plain value, no record top packed with
# it): read from the bci word, stored clamped.
mutant ffi-frame-top-word ffi/interpreter_v2.render src/objects.h "No matching heap chunks|Cannot prove.*result" "$FFI_OPTS" \
  "uword v2_frame_top_word() const@@return _word_at(TRY_TOP_OFFSET);" "return _word_at(PENDING_STACK_CHECK_METHOD_OFFSET);"
mutant ffi-store-frame-top ffi/interpreter_v2.render src/objects.h "Cannot prove.*frame_top.*truncate_signed" "$FFI_OPTS" \
  "void v2_set_records(word frame_top, word bci)@@_word_at_put(TRY_TOP_OFFSET, frame_top);" \
  "_word_at_put(TRY_TOP_OFFSET, frame_top < 0 ? static_cast<word>(0) : frame_top);"
mutant ffi-store-bci ffi/interpreter_v2.render src/objects.h "Cannot prove.*bci.*truncate_signed" "$FFI_OPTS" \
  "void v2_set_records(word frame_top, word bci)@@_word_at_put(PENDING_STACK_CHECK_METHOD_OFFSET, bci);" \
  "_word_at_put(PENDING_STACK_CHECK_METHOD_OFFSET, bci < 0 ? static_cast<word>(0) : bci);"
mutant ffi-epoch-wrap ffi/interpreter_v2.render src/heap.h "Cannot prove.*epoch_word" "$FFI_OPTS" \
  "v2_epoch_ = v2_epoch_ + 1;" "v2_epoch_ = v2_epoch_ == UINTPTR_MAX ? v2_epoch_ : v2_epoch_ + 1;"
mutant ffi-epoch-publication ffi/interpreter_v2.render src/heap.h "Cannot prove n ==" "$FFI_OPTS" \
  "task_ = task; advance_v2_epoch();" "task_ = task;"
mutant ffi-task-read-field ffi/interpreter_v2.render src/objects.h "No matching.*pointer" "$FFI_OPTS" \
  "return Stack::cast(at(STACK_INDEX));" "return Stack::cast(at(STACK_INDEX + 1));"
mutant ffi-task-write-barrier ffi/interpreter_v2.render src/objects_inline.h "No matching.*remembered_instance" "$FFI_OPTS" \
  "inline void Instance::at_put(word index, Object* value)@@  GcMetadata::insert_into_remembered_set(this);" ""
mutant ffi-task-late-barrier ffi/interpreter_v2.render src/objects_inline.h "No matching.*remembered_instance" "$FFI_OPTS" \
  "inline void Instance::at_put(word index, Object* value)@@  GcMetadata::insert_into_remembered_set(this);" "" \
  "inline void Instance::at_put(word index, Object* value)@@  _at_put(_offset_from(index), value);" \
  "  _at_put(_offset_from(index), value);\n  GcMetadata::insert_into_remembered_set(this);"
mutant grow-stack-stale-task ffi/interpreter_v2.render src/interpreter_v2.cc "Cannot prove.*= saved_task" "$FFI_OPTS" \
  "uword toit_v2_grow_stack(void* raw_process, uword needed)@@  Stack* stack = process->task()->stack();" \
  "  Task* saved_task = process->task();\n  Stack* stack = saved_task->stack();" \
  "uword toit_v2_grow_stack(void* raw_process, uword needed)@@  stack = process->task()->stack();" \
  "  stack = saved_task->stack();"
mutant grow-stack-missing-slots ffi/interpreter_v2.render src/objects_runtime.cc "Cannot prove.*same_abstraction" "$FFI_OPTS" \
  "void Stack::v2_copy_to(Stack* other)@@  memcpy(other->_array_address(top() + displacement), _array_address(top()), used * WORD_SIZE);" ""
# The bound on `needed` (core/trusted-integration) taken out again: the
# cast to word overflows; with only the cast made exact by a precondition,
# the sum.
mutant grow-stack-unbounded ffi/interpreter_v2.render src/interpreter_v2.cc "overflow|underflow" "$FFI_OPTS" \
  "  if (needed > static_cast<uword>(Stack::max_length())) return TOIT_V2_STACK_OVERFLOW;\n" ""
mutant grow-stack-word-range ffi/interpreter_v2.render src/interpreter_v2.cc "overflow" "$FFI_OPTS" \
  "  if (needed > static_cast<uword>(Stack::max_length())) return TOIT_V2_STACK_OVERFLOW;\n" "" \
  "uword toit_v2_grow_stack(void* raw_process, uword needed)@@//@ requires vm((Process *)raw_process, ?a, ?n);" \
  "//@ requires vm((Process *)raw_process, ?a, ?n) &*& needed <= UINTPTR_MAX / 2;"
# The primitive call without its arity check: a primitive of another arity
# reads arguments outside the frame (its precondition fails).
mutant ffi-primitive-arity ffi/interpreter_v2.render src/interpreter_v2.cc "prim_arity" "$FFI_OPTS" \
  "if (primitive == null || static_cast<uword>(primitive->arity) != arity) return TOIT_V2_PRIMITIVE_ABSENT;" \
  "if (primitive == null) return TOIT_V2_PRIMITIVE_ABSENT;"
# The retry after a GC with the stack read before the GC (moved or
# shrunk: the arguments' address is not the current stack's).
mutant ffi-primitive-stale-stack ffi/interpreter_v2.render src/interpreter_v2.cc "v_s|stack_array|remembered_stack" "$FFI_OPTS" \
  "SOURCE::    v2_gc(process, malloc_failed" "    Stack* stack = process->task()->stack();\n    v2_gc(process, malloc_failed" \
  "SOURCE::    Stack* stack = process->task()->stack();\n    // A moving collection" "    // A moving collection" \
  "SIDECAR::    v2_gc(process, malloc_failed" "    //@ open vm(process, bc, nc);\n    Stack* stack = process->task()->stack();\n    //@ close vm(process, bc, nc);\n    v2_gc(process, malloc_failed" \
  "SIDECAR::    //@ same_frames_facts(a, bg);\n    Stack* stack = process->task()->stack();" "    //@ same_frames_facts(a, bg);"
mutant ffi-gc-dispatch-retry-barrier ffi/interpreter_v2.render src/interpreter_v2.cc "remembered_stack" "$FFI_OPTS" \
  "static __attribute__((noinline)) V2_HOT uword v2_primitive_failed(@@    GcMetadata::insert_into_remembered_set(stack);" ""
# The primitive retry loop one attempt longer: more collections than the
# epoch accounting allows (an unchanged epoch word would no longer mean
# that nothing moved).
mutant ffi-primitive-retries ffi/interpreter_v2.render src/interpreter_v2.cc "attempts|<= 4|invariant|Cannot prove" "$FFI_OPTS" \
  "    if (attempts > 3) {" "    if (attempts > 4) {"
# The plain-failure path of toit_v2_primitive (rpc-task-speed-3) without
# its allocation_failed comparison: an allocation failure, which asks for
# a GC and a retry, completed as an ordinary failure.
mutant ffi-primitive-plain-failure ffi/interpreter_v2.render src/interpreter_v2.cc "Cannot prove" "$FFI_OPTS" \
  "    if (error != program->malloc_failed() && error != program->allocation_failed() &&" \
  "    if (error != program->malloc_failed() &&"
# The allocation retry loop without its bound (both instances of the
# template): unbounded collections, the epoch could wrap.
mutant ffi-allocate-retries ffi/interpreter_v2.render src/interpreter_v2.cc "attempts|<= 4|n \+ 3|invariant|Cannot prove" "$FFI_OPTS" \
  "SOURCE::  for (int attempts = 1; result == null && attempts < 4; attempts++) {" \
  "  for (int attempts = 1; result == null; attempts++) {" \
  "SIDECAR::lambda=toit_v2_allocate_instance@@  for (int attempts = 1; result == null && attempts < 4; attempts++)" \
  "  for (int attempts = 1; result == null; attempts++)" \
  "SIDECAR::lambda=toit_v2_allocate_double@@  for (int attempts = 1; result == null && attempts < 4; attempts++)" \
  "  for (int attempts = 1; result == null; attempts++)"
# The core's string allocation with wave 6's check (lengths up to
# INTPTR_MAX, at which Process::allocate_string's `length + 1` overflowed):
# the check's own conversion fails first (a length above INTPTR_MAX as a
# word: implementation-defined).
mutant ffi-allocate-string-bound ffi/interpreter_v2.render src/interpreter_v2.cc "MAX_BLOB|4611686018427387903|1073741823|Cannot prove" "$FFI_OPTS" \
  "SOURCE::  if (length > V2_MAX_BLOB_LENGTH) return 0;\n  return reinterpret_cast<uword>(v2_process(raw_process)->allocate_string(length));" \
  "  if (static_cast<word>(length) < 0) return 0;\n  return reinterpret_cast<uword>(v2_process(raw_process)->allocate_string(length));" \
  "SIDECAR::  if (length > V2_MAX_BLOB_LENGTH)\n  //@ close allocated" \
  "  if (static_cast<word>(length) < 0)\n  //@ close allocated"
# The same bound without the conversion (lengths up to INTPTR_MAX): the
# allocator's blob bound (MAX_BLOB, the heap models') fails.
mutant ffi-allocate-string-unbounded ffi/interpreter_v2.render src/interpreter_v2.cc "div 18446744073709551615 4|div 4294967295 4|4611686018427387903|1073741823" "$FFI_OPTS" \
  "SOURCE::  if (length > V2_MAX_BLOB_LENGTH) return 0;\n  return reinterpret_cast<uword>(v2_process(raw_process)->allocate_string(length));" \
  "  if (length > 2 * V2_MAX_BLOB_LENGTH + 1) return 0;\n  return reinterpret_cast<uword>(v2_process(raw_process)->allocate_string(length));" \
  "SIDECAR::  if (length > V2_MAX_BLOB_LENGTH)\n  //@ close allocated" \
  "  if (length > 2 * V2_MAX_BLOB_LENGTH + 1)\n  //@ close allocated"
# The same for the core's byte arrays (mutation-check.sh's inventory: no
# mutant changed toit_v2_try_allocate_byte_array before).
mutant ffi-allocate-byte-array-unbounded ffi/interpreter_v2.render src/interpreter_v2.cc "div 18446744073709551615 4|div 4294967295 4|4611686018427387903|1073741823|Cannot prove" "$FFI_OPTS" \
  "  if (length > V2_MAX_BLOB_LENGTH) return 0;\n  return reinterpret_cast<uword>(v2_process(raw_process)->allocate_byte_array(length));" \
  "  if (length > 2 * V2_MAX_BLOB_LENGTH + 1) return 0;\n  return reinterpret_cast<uword>(v2_process(raw_process)->allocate_byte_array(length));"

# The sender side of the external message handlers (wave 6): the ownership
# of the encoded buffer and of the caller's data on every path.
SEND_OPTS="-allow_dead_code -prover z3v4.5"
entry sender                pass "" sender/external_send.gen.c -allow_dead_code -prover z3v4.5
# The fix of the encoder's one-argument constructor reverted (README,
# "Findings", wave 6; since branch ipc/prove-assumptions the write-pass
# constructor): the encoder does not own its buffer, and send_'s failure
# path (the message not allocated) leaks it.
mutant sender-encoder-owns-buffer sender/external_send.render src/messaging.h "take_ownership|leak|Cannot prove" "$SEND_OPTS" \
  "MessageEncoder(process, buffer, size, externals, MESSAGE_FORMAT_IPC, true)" \
  "MessageEncoder(process, buffer, size, externals, MESSAGE_FORMAT_IPC, false)"
# The data's length not checked: the table holds content lengths (a uint32
# below the size limit).
mutant sender-block-length sender/external_send.render src/messaging.cc "Cannot prove|overflow" "$SEND_OPTS" \
  "if (length < 0 || length >= MESSAGING_ENCODING_MAX_SIZE) return false;" "if (length < 0) return false;"
# The data freed on a failure without free_on_failure: the caller still
# owns it (a double free when it frees it).
mutant sender-free-callers-data sender/external_send.render src/messaging.cc "block|No matching|Cannot prove" "$SEND_OPTS" \
  "ExternalSystemMessageHandler::send_(int pid, int type, void* data, word length, bool free_on_failure)@@    if (free_on_failure) free(data);" \
  "    free(data);" \
  "SIDECAR::    if (free_on_failure) /*@ open block(data); @*/ free(data);" "    /*@ open block(data); @*/ free(data);"
# A failed send without free_on_failure deletes the message with its
# buffer: the deletion frees the data the caller still owns.
mutant sender-delete-with-buffer sender/external_send.render src/messaging.cc "sys_msg|No matching|Cannot prove" "$SEND_OPTS" \
  "    system_message->free_data_but_keep_externals();\n    delete system_message;" "    delete system_message;"
# The contracts of the encoder's writers that no mutant above changes
# (mutation-check.sh's inventory): the room check of write_bytes one byte
# too large (a copy past the buffer); the externals' limit admitting one
# more; finish accepting a table with blocks missing; write_block's table
# index one past the table.
mutant sender-write-bytes-room sender/external_send.render src/messaging.cc "Cannot prove|No matching|bounds" "$SEND_OPTS" \
  "if (0 < length && length <= capacity_ - cursor_) {" "if (0 < length && length <= capacity_ - cursor_ + 1) {"
mutant sender-reserve-external-limit sender/external_send.render src/messaging.cc "Cannot prove" "$SEND_OPTS" \
  "if (externals_count_ >= MESSAGING_ENCODING_MAX_EXTERNALS) {" "if (externals_count_ > MESSAGING_ENCODING_MAX_EXTERNALS) {"
mutant sender-finish-table sender/external_send.render src/messaging.cc "Cannot prove" "$SEND_OPTS" \
  "blocks_ != table_size_)" "blocks_ > table_size_)"
mutant sender-block-table-index sender/external_send.render src/messaging.cc "Cannot prove|No matching|bounds" "$SEND_OPTS" \
  "if (index < table_size_) {" "if (index <= table_size_) {"

entry string-write          pass "" prims/string_write.gen.c -prover z3v4.5
# af4ba7ab (memcpy for a copy within one byte array) reverted: no proof...
mutant string-write-af4ba7ab prims/string_write.render src/primitive_core.cc "No matching heap chunks: uchars_" "-prover z3v4.5" \
  "  memmove(&dest.address()[dest_index]" "  memcpy(&dest.address()[dest_index]"
# ... and with the two ranges assumed to be in different byte arrays
# (separate chunks for memcpy), the same memcpy verifies: the failure is
# the overlap.
mutant string-write-af4ba7ab-disjoint prims/string_write.render src/primitive_core.cc PASS "-allow_assume -allow_dead_code -prover z3v4.5" \
  "  memmove(&dest.address()[dest_index]" "  memcpy(&dest.address()[dest_index]" \
  "  //@ if (bs != bd) blob_take(bs);" "  //@ assume(bs != bd);\n  //@ blob_take(bs);" \
  "    assert [?g]uchars(s, to - from, ?cs);\n    close mm_pre(mm_two(g, cs), d, s, to - from);\n" "" \
  "    open mm_post(_, _, _, _);\n    uchars_join(s);" "    uchars_join(s);"
# The retry rule (oom_unchanged): an out-of-memory error after the
# destination's copy-on-write copy is installed is rejected.
mutant string-write-oom-after-copy prims/string_write.render src/primitive_core.cc "Cannot prove.*oom" "-prover z3v4.5" \
  "dest.length() - dest_index) FAIL(OUT_OF_BOUNDS);" "dest.length() - dest_index) FAIL(ALLOCATION_FAILED);"

entry blob-args             pass "" prims/blob_args.gen.c
# Its mutant (mutation-check.sh): the empty blob with a length of one.
mutant blob-args-empty-length prims/blob_args.render src/objects.h 'Cannot prove|No matching' "" \
  'inline Blob() : address_(null), length_(0)' 'inline Blob() : address_(null), length_(1)'
entry primitive-integer     pass "" prims/integer.gen.c -prover z3v4.5
mutant primitive-integer-range prims/integer.render src/primitive.h "smi_range|Cannot prove|overflow" "-prover z3v4.5" \
  "if (Smi::is_valid(value)) return Smi::from((word) value);" "if (Smi::is_valid(0)) return Smi::from((word) value);"
entry primitive-random      pass "" prims/random.gen.c -prover z3v4.5
mutant primitive-random-seed-length prims/random.render src/process.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "size -= sizeof(random_state0_);" ""
mutant primitive-random-seed-failure prims/random.render src/process.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "#else\n  if (!EntropyMixer::instance()->get_entropy(seed, sizeof(seed))) {@@    memset(seed, 0x42, sizeof(seed));" ""
mutant primitive-random-state prims/random.render src/process.cc "Cannot prove" "-prover z3v4.5" \
  "random_state1_ = s1;" "random_state1_ = s0;"
mutant primitive-random-mask prims/random.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "return Smi::from(process->random() & 0xfffffff);" "return Smi::from(process->random() & 0x7ffffff);"
entry primitive-time        pass "" prims/time.gen.c -prover z3v4.5
mutant primitive-time-rtc-field prims/time.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "result->at_put(1, tv_nsec);" "result->at_put(1, tv_sec);"
mutant primitive-time-rtc-error prims/time.render src/primitive_core.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "if (Primitive::is_error(tv_nsec)) return tv_nsec;" ""
spawn entry_run LP64 format-integer pass "" prims/format_integer.gen.c -prover z3v4.5
# ARGS(int) has an unreachable narrowing failure on ILP32.
defer entry_run ILP32 format-integer pass "" prims/format_integer.gen.c -allow_dead_code -prover z3v4.5
mutant format-integer-radix prims/format_integer.render src/primitive_core.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "PRIMITIVE(printf_style_int64_to_string)@@base != 2 && base != 8 && base != 16" "base != 2 && base != 8 && base != 10 && base != 16"
mutant format-integer-unsigned prims/format_integer.render src/primitive_core.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "return format_integer(process, value, 10, true);" "return format_integer(process, value, 10, false);"
mutant format-integer-capacity prims/format_integer.render src/primitive_core.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "uint8 buffer[65];" "uint8 buffer[64];"
mutant format-integer-letter prims/format_integer.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "'a' + (digit - 10)" "'b' + (digit - 10)"
mutant format-integer-sign prims/format_integer.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "buffer[start] = '-';" "buffer[start] = '+';"
mutant format-integer-quotient prims/format_integer.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "case 16: return value / 16;" "case 16: return value / 8;"
entry shortest-decimal pass "" prims/shortest_decimal.gen.c -prover z3v4.5
mutant shortest-decimal-significand prims/shortest_decimal.render src/dtoa.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "significand >= 100000000000000000ULL" "significand > 100000000000000000ULL"
mutant shortest-decimal-terminator prims/shortest_decimal.render src/dtoa.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "buffer[pos] = '\0';" "buffer[pos] = '0';"
mutant float-format-shortest-zero prims/float_format.render src/primitive_core.cc "Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "classification == FP_ZERO" "classification == FP_NAN"
# On LP64 every int fits the Smi used as a VM string length.
spawn entry_run LP64 float-format pass "" prims/float_format.gen.c -allow_dead_code -prover z3v4.5
defer entry_run ILP32 float-format pass "" prims/float_format.gen.c -prover z3v4.5
mutant float-format-suffix-room prims/float_format.render src/primitive_core.cc "No matching|bounds|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "capacity - written >= 3" "capacity - written >= 2"
mutant float-format-retry-overflow prims/float_format.render src/primitive_core.cc "overflow|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "written > INT_MAX - 3" "written > INT_MAX - 1"
spawn entry_run LP64 float-parse pass "" prims/float_parse.gen.c -prover z3v4.5
defer entry_run ILP32 float-parse pass "" prims/float_parse.gen.c -allow_dead_code -prover z3v4.5
mutant float-parse-embedded-nul prims/float_parse.render src/primitive_core.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "return end == start + length;" "return end <= start + length;"
mutant float-parse-terminator prims/float_parse.render src/primitive_core.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "copy[length] = 0;" "copy[length] = 1;"
mutant float-parse-free prims/float_parse.render src/primitive_core.cc "leak" "-prover z3v4.5" \
  "PRIMITIVE(float_parse)@@free(copy);" "(void)copy;"
mutant float-parse-length prims/float_parse.render src/primitive_core.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "PRIMITIVE(float_parse)@@0 <= from && from < to && to <= input.length()" "0 <= from && from < to"
entry float-round-boxing pass "" prims/boxed_double.gen.c -prover z3v4.5
# Its mutant (mutation-check.sh): the allocation failure returned as the
# error root itself, not marked as an error (the retry rule's result).
mutant float-round-boxing-unmarked prims/boxed_double.render src/primitive.cc 'Cannot prove|No matching' "-prover z3v4.5" \
  'Object* Primitive::allocate_double(@@  return mark_as_error(process->program()->allocation_failed());' '  return process->program()->allocation_failed();'
spawn entry_run LP64 float-round pass "" prims/float_round.gen.c -prover z3v4.5
# On ILP32 a Smi converted to int cannot take the narrowing error branch.
defer entry_run ILP32 float-round pass "" prims/float_round.gen.c -allow_dead_code -prover z3v4.5
mutant float-round-scale prims/float_round.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "factor *= 10;" "factor *= 9;"
mutant float-round-precision prims/float_round.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "if (factor == 0) FAIL(INVALID_ARGUMENT);" "if (factor < 0) FAIL(INVALID_ARGUMENT);"
spawn entry_run LP64 array-new-allocation pass "" prims/array_allocation.gen.c -prover z3v4.5
defer entry_run ILP32 array-new-allocation pass "" prims/array_allocation.gen.c -prover z3v4.5
# Its mutant (mutation-check.sh): the length bound off by one (an array of
# the largest admitted length refused).
device_mutant array-new-allocation-limit prims/array_allocation.render src/primitive.cc 'Cannot prove|No matching' "-prover z3v4.5" \
  'if (length < 0 || length > Array::max_length_in_process()) FAIL(OUT_OF_RANGE);' 'if (length < 0 || length >= Array::max_length_in_process()) FAIL(OUT_OF_RANGE);'
spawn entry_run LP64 array-new pass "" prims/array_new.gen.c -prover z3v4.5
# An ILP32 smi always fits the int decoded by ARGS.
defer entry_run ILP32 array-new pass "" prims/array_new.gen.c -allow_dead_code -prover z3v4.5
mutant array-new-length prims/array_new.render src/primitive_core.cc "Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(array_new)@@return Primitive::allocate_array(length, filler, process);" "return Primitive::allocate_array(length - 1, filler, process);"
entry integer-division pass "" prims/integer_division.gen.c -prover z3v4.5
mutant integer-division-boxed-zero prims/integer_division.render src/primitive_core.cc "zero|Cannot prove" "-prover z3v4.5" \
  "PRIMITIVE(smi_divide)@@int64 other = LargeInteger::cast(arg)->value();\n  if (other == 0) return Primitive::mark_as_error(process->program()->division_by_zero());" "int64 other = LargeInteger::cast(arg)->value();"
mutant integer-division-quotient prims/integer_division.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "return value == INT64_MIN ? value : -value;" "return value == INT64_MIN ? value : value;"
spawn entry_run LP64 int-parse pass "" prims/int_parse.gen.c -prover z3v4.5
# The ARGS(int) narrowing check is unreachable when word and int have equal width.
defer entry_run ILP32 int-parse pass "" prims/int_parse.gen.c -allow_dead_code -prover z3v4.5
mutant int-parse-input-bound prims/int_parse.render src/primitive_core.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "PRIMITIVE(int_parse)@@0 <= from && from < to && to <= input.length()" "0 <= from && from < to"
mutant int-parse-length prims/int_parse.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "if (to - from > 18) FAIL(OUT_OF_RANGE);" "if (to - from > 19) FAIL(OUT_OF_RANGE);"
mutant int-parse-digit prims/int_parse.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "magnitude * 10 + (c - '0')" "magnitude * 9 + (c - '0')"
mutant int-parse-separator prims/int_parse.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "if (index == first || index == length - 1) return false;" "if (index == first) return false;"
mutant int-parse-boxed-value prims/int_parse.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "Object* parsed = Primitive::integer(value, process);" "Object* parsed = Primitive::integer(0, process);"
entry crc                   pass "" prims/crc.gen.c -prover z3v4.5
mutant crc-table-length prims/crc.render src/primitive_core.cc "Cannot prove|o_len" "-prover z3v4.5" \
  "if (table->length() != 0x100) FAIL(INVALID_ARGUMENT);" "if (table->length() != 0xff) FAIL(INVALID_ARGUMENT);"
mutant crc-shift-count prims/crc.render src/primitive_core.cc "shift|Cannot prove" "-prover z3v4.5" \
  "if ((width != 0 && width < 8) || width > 64)" "if ((width != 0 && width < 8) || width > 80)"
# A modular uint64 left shift still requires a valid literal count.
mutant crc-literal-shift prims/crc.render src/primitive_core.cc "Shifting by an amount" "-prover z3v4.5" \
  "big_endian ? checksum << 8 : checksum >> 8" "big_endian ? checksum << 64 : checksum >> 8"
entry argument-error        pass "" prims/argument_error.gen.c
mutant argument-error-type prims/argument_error.render src/primitive.cc "Cannot prove condition" "" \
  "Primitive::return_not_a_smi(Process* process, Object* value)@@FAIL(OUT_OF_RANGE);" "FAIL(WRONG_OBJECT_TYPE);"
entry blob-validation       pass "" prims/blob_validation.gen.c -allow_dead_code -prover z3v4.5
mutant blob-validation-end prims/blob_validation.render src/primitive_core.cc "uchars_split|Cannot prove condition" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(byte_array_is_valid_string_content)@@end <= bytes.length()" "true"
mutant blob-validation-convert-utf8 prims/blob_validation.render src/primitive_core.cc "Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(byte_array_convert_to_string)@@  if (!valid) FAIL(ILLEGAL_UTF_8);" ""
mutant blob-validation-convert-length prims/blob_validation.render src/primitive_core.cc "Cannot prove|No matching" "-allow_dead_code -prover z3v4.5" \
  "char_cast(bytes.address()) + start, end - start);" "char_cast(bytes.address()) + start, end);"
mutant blob-validation-utf16-capacity prims/blob_validation.render src/primitive_core.cc "No matching heap chunks: ushorts_" "-allow_dead_code -prover z3v4.5" \
  "output->length() / static_cast<word>(sizeof(uint16))" "output->length()"
mutant blob-validation-utf16-short-write prims/blob_validation.render src/primitive_core.cc "Cannot prove .*written .*blob_len" "-allow_dead_code -prover z3v4.5" \
  "  if (written != utf_16_length) FAIL(INVALID_ARGUMENT);" ""
mutant blob-validation-utf16-alignment prims/blob_validation.render src/primitive_core.cc "Cannot prove .*mod .*dst" "-allow_dead_code -prover z3v4.5" \
  "  if (reinterpret_cast<uword>(output->address()) % sizeof(uint16) != 0) return -1;" ""
mutant blob-validation-to-string-length prims/blob_validation.render src/primitive_core.cc "ILP32:Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "  if (utf_8_length > Smi::MAX_SMI_VALUE) FAIL(OUT_OF_BOUNDS);" ""
mutant blob-validation-to-string-write prims/blob_validation.render src/primitive_core.cc "Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "  if (!filled) FAIL(INVALID_ARGUMENT);" ""
entry platform-names        pass "" prims/platform.gen.c -prover z3v4.5
mutant platform-names-provider prims/platform.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "const char* platform_name = OS::get_platform();" "const char* platform_name = OS::get_architecture();"
mutant platform-names-alloc-error model/objects.render src/process.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "if (result == null) return Error::from(program()->allocation_failed());" "if (result == null) return result;"
mutant platform-names-copy model/objects.render src/process.cc "Cannot prove|No matching" "" \
  "String* Process::allocate_string(const char* content, word length)@@  bytes._initialize(content);" ""
# The devices' OS layer and primitives (`@device` sidecars, README "The
# device configuration"): 32-bit words only.
device_entry platform-names-esp32 pass "" prims/platform_esp32.gen.c -prover z3v4.5
mutant platform-names-esp32-provider prims/platform_esp32.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "const char* platform_name = OS::get_platform();" "const char* platform_name = OS::get_architecture();"
mutant platform-names-esp32-name prims/platform_esp32.render src/os_esp32.cc "Cannot prove" "-prover z3v4.5" \
  "  return \"esp32\";" "  return \"esp\";"
device_entry platform-names-esp32c6 pass "" prims/platform_esp32c6.gen.c -prover z3v4.5
mutant platform-names-esp32c6-name prims/platform_esp32c6.render src/os_esp32.cc "Cannot prove" "-prover z3v4.5" \
  "  return \"esp32c6\";" "  return \"esp32\";"
device_entry platform-names-esp32s3 pass "" prims/platform_esp32s3.gen.c -prover z3v4.5
mutant platform-names-esp32s3-name prims/platform_esp32s3.render src/os_esp32.cc "Cannot prove" "-prover z3v4.5" \
  "  return \"FreeRTOS\";" "  return \"FreeRTOS \";"
entry heap-limits           pass "" heap/limits.gen.c -prover z3v4.5
mutant heap-limits-mutable-range heap/limits.render src/third_party/dartino/object_memory.cc "RENDER:the linked-list range is not a variable or member" "" \
  "uword Space::size() const@@for (auto chunk : chunk_list_)" "for (auto chunk : const_cast<Space*>(this)->chunk_list_)"
mutant heap-limits-chunk-size heap/limits.render src/third_party/dartino/object_memory.cc "Cannot prove" "-prover z3v4.5" \
  "result += chunk->size();" "result += chunk->size() / 2;"
mutant heap-limits-spaces heap/limits.render src/third_party/dartino/two_space_heap.h "Cannot prove" "-prover z3v4.5" \
  "old_space_.size() + new_space()->size()" "old_space_.size() + old_space_.size()"
mutant heap-limits-sum heap/limits.render src/heap.cc "Potential arithmetic overflow" "-prover z3v4.5" \
  "if (external > UINTPTR_MAX - internal) return UINTPTR_MAX;" ""
mutant heap-limits-double heap/limits.render src/heap.cc "Potential arithmetic overflow" "-prover z3v4.5" \
  "if (bytes > INTPTR_MAX / 2) return INTPTR_MAX;" ""
mutant heap-limits-cap heap/limits.render src/heap.cc "Cannot prove .*growth_limit" "-prover z3v4.5" \
  "if (next > max_heap_size_) next = max_heap_size_;" ""
mutant heap-limits-tight heap/limits.render src/heap.cc "Cannot prove .*allocation_room" "-prover z3v4.5" \
  "total > static_cast<uword>(limit_)" "total >= static_cast<uword>(limit_)"
mutant heap-limits-promote heap/limits.render src/heap.cc "Cannot prove true == .*failed" "-prover z3v4.5" \
  "total > static_cast<uword>(pending_limit_)" "total >= static_cast<uword>(pending_limit_)"
mutant heap-limits-negative heap/limits.render src/process.h "Cannot prove .*allocation_room" "-prover z3v4.5" \
  "size >= 0 && size <= max" "size <= max"
mutant heap-limits-status heap/limits.render src/process.h "Cannot prove 1 ==" "-prover z3v4.5" \
  "result ? ObjectHeap::ALLOCATION_SUCCESS : ObjectHeap::ALLOCATION_HIT_LIMIT" "result ? ObjectHeap::ALLOCATION_HIT_LIMIT : ObjectHeap::ALLOCATION_SUCCESS"
entry gc-count              pass "" prims/gc_count.gen.c -allow_dead_code -prover z3v4.5
mutant gc-count-wrap prims/gc_count.render src/heap.cc "Cannot prove|No matching|overflow" "-allow_dead_code -prover z3v4.5" \
  "  if (count == limit) return 0;" ""
mutant gc-count-full prims/gc_count.render src/heap.cc "Cannot prove|No matching|overflow" "-allow_dead_code -prover z3v4.5" \
  "if (type != NEW_SPACE_GC) full_gc_count_" "if (type == FULL_GC) full_gc_count_"
mutant gc-count-select prims/gc_count.render src/primitive_core.cc "Cannot prove|No matching|overflow" "-allow_dead_code -prover z3v4.5" \
  "return Smi::from(process->gc_count(NEW_SPACE_GC));" "return Smi::from(process->gc_count(FULL_GC));"
entry process-ids           pass "" prims/process_ids.gen.c -prover z3v4.5
mutant process-ids-exhausted prims/process_ids.render src/scheduler.cc "Cannot prove|No matching|overflow" "-prover z3v4.5" \
  "if (id == INVALID_PROCESS_ID) return id;" ""
mutant process-ids-limit prims/process_ids.render src/scheduler.cc "Cannot prove|No matching|overflow" "-prover z3v4.5" \
  "next <= INT32_MAX && Smi::is_valid(next)" "next <= INT32_MAX || Smi::is_valid(next)"
mutant process-ids-current prims/process_ids.render src/primitive_core.cc "Cannot prove|No matching|overflow" "-prover z3v4.5" \
  "return Smi::from(process->id());" "return Smi::from(0);"
mutant process-ids-boot prims/process_ids.render src/scheduler.cc "Cannot prove|No matching|overflow" "-prover z3v4.5" \
  "return boot_process_ ? boot_process_->id() : INVALID_PROCESS_ID;" "return boot_process_ ? boot_process_->id() : 0;"
entry spawn-method pass "" prims/spawn_method.gen.c -prover z3v4.5
mutant spawn-method-search prims/spawn_method.render src/v2_method_table.cc "Cannot prove|decreases" "-prover z3v4.5" \
  "word V2MethodTable::index_of_entry@@      low = mid + 1;" "      low = mid;"
mutant spawn-method-missing prims/spawn_method.render src/v2_method_table.cc "Cannot prove" "-prover z3v4.5" \
  "word V2MethodTable::index_of_entry@@  return -1;" "  return 0;"
mutant spawn-method-tag prims/spawn_method.render src/program.h "Cannot prove" "-prover z3v4.5" \
  "bytecodes.data()[3] == '3'" "bytecodes.data()[3] == '2'"
mutant spawn-method-legacy prims/spawn_method.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "PRIMITIVE(spawn_method)@@      : -1;" "      : 0;"
# The method table's record decoder, whose contract no mutant above
# changes (mutation-check.sh's inventory): the entry read without the
# record's shift (its low bits taken for the entry).
mutant spawn-method-entry-shift prims/spawn_method.render src/interpreter_v2.h "Cannot prove" "-prover z3v4.5" \
  "return records_[index] >> V2_RECORD_ENTRY_SHIFT;" "return records_[index];"
# The loader's check of the error roots (the `program` predicate's
# error_roots_ok): the comparison with the next root left out; the heap
# check taken out.
entry error-roots           pass "" loader/error_roots.gen.c
mutant error-roots-skip-neighbour loader/error_roots.render src/program.cc "Cannot prove" "" \
  "j > i; j--" "j > i + 1; j--"
mutant error-roots-heap-check loader/error_roots.render src/program.cc "Cannot prove" "" \
  "!is_heap_object(roots_[i]) ||" "false ||"
# The install-time check of the builtin classes (wave 12: what the model's
# prog_ok rests on): the field check made vacuous; the header bound left
# out (an id up to the class count, a word); the list class checked with
# another tag; the range check one too weak (a read past the class bits).
entry builtin-classes         pass "" loader/builtin_classes.gen.c
mutant builtin-classes-fields loader/builtin_classes.render src/verifier_v2.cc "Cannot prove" "" \
  "instance_size_from_class_bits(bits)) < fields)" "instance_size_from_class_bits(bits)) < 0)"
mutant builtin-classes-header loader/builtin_classes.render src/verifier_v2.cc "Cannot prove" "" \
  "  if (id > (Smi::MAX_SMI32_VALUE >> HeapObject::CLASS_ID_OFFSET)) return \"builtin class: an id too large for a header\";\n" ""
mutant builtin-classes-tag loader/builtin_classes.render src/verifier_v2.cc "Cannot prove" "" \
  "program->list_class_id(), INSTANCE_TAG," "program->list_class_id(), ODDBALL_TAG,"
mutant builtin-classes-range loader/builtin_classes.render src/verifier_v2.cc "Cannot prove" "" \
  "id >= program->class_bits.length()" "id > program->class_bits.length()"
# The class bits' decoders, whose contracts no mutant above changes
# (mutation-check.sh's inventory): the instance size in words instead of
# bytes; the field count without the header taken off.
mutant builtin-classes-size-unit loader/builtin_classes.render src/program.h "Cannot prove" "" \
  "& INSTANCE_SIZE_MASK) * WORD_SIZE;" "& INSTANCE_SIZE_MASK);"
mutant builtin-classes-fields-header loader/builtin_classes.render src/objects.h "Cannot prove" "" \
  "return (instance_size - HEADER_SIZE) / WORD_SIZE;" "return instance_size / WORD_SIZE;"
# The unsigned integer readers (`-allow_dead_code`: the int argument's
# round trip is dead on ILP32): the end check left out (a read past the
# blob); the little-endian loop started one byte too high.
entry read-bytes            pass "" prims/read_bytes.gen.c -allow_dead_code -prover z3v4.5
mutant read-bytes-end-check prims/read_bytes.render src/primitive_core.cc "No matching|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(read_uint_big_endian)@@ || unsigned_offset + unsigned_width > length) {" ") {"
mutant read-bytes-little-start prims/read_bytes.render src/primitive_core.cc "No matching|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(read_uint_little_endian)@@for (word i = width - 1;" "for (word i = width;"
# The signed readers (wave 9): the old `width - 1` in int before the check
# put back (overflows for INT_MIN: LP64 only, on ILP32 an int argument is
# a smi); the big-endian loop one byte too long; the little-endian sign
# byte one too high.
mutant read-int-width-overflow prims/read_bytes.render src/primitive_core.cc "LP64:underflow|overflow" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(read_int_big_endian)@@  unsigned unsigned_width = width;" "  unsigned original_width_minus_1 = width - 1;\n  unsigned unsigned_width = width;"
mutant read-int-big-loop prims/read_bytes.render src/primitive_core.cc "No matching|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(read_int_big_endian)@@i <= width_minus_1;" "i <= unsigned_width;"
mutant read-int-little-sign prims/read_bytes.render src/primitive_core.cc "No matching|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(read_int_little_endian)@@[offset + width_minus_1]" "[offset + unsigned_width]"
# The byte-array writers (wave 9; `-allow_dead_code`: the int argument's
# round trip is dead on ILP32): put_uint_little_endian's old `width - 1`
# before the check (LP64 only, as the readers'); put_uint_big_endian's end
# check left out; byte_array_replace's destination check without the
# length; byte_array_replace reporting an out-of-memory error after the
# copy (the retry rule); the 32-bit float writer's end check one byte too
# weak (+ 2: the C++ is one byte stricter than needed, + 3 still fits);
# the 64-bit float writer's offset check left out (a negative offset
# wraps around).
entry put-bytes             pass "" prims/put_bytes.gen.c -allow_dead_code -prover z3v4.5
mutant put-uint-width-overflow prims/put_bytes.render src/primitive_core.cc "LP64:underflow|overflow" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(put_uint_little_endian)@@  unsigned unsigned_width = width;" "  unsigned original_width_minus_1 = width - 1;\n  unsigned unsigned_width = width;"
mutant put-uint-big-end-check prims/put_bytes.render src/primitive_core.cc "No matching|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(put_uint_big_endian)@@ || unsigned_offset + unsigned_width > length) {" ") {"
mutant byte-array-replace-length prims/put_bytes.render src/primitive_core.cc "No matching|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "index + length > receiver.length()" "index > receiver.length()"
mutant byte-array-replace-oom-after-copy prims/put_bytes.render src/primitive_core.cc "Cannot prove.*oom_unchanged" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(byte_array_replace)@@  const uint8* source = source_object.address() + from;" "  const uint8* source = source_object.address() + from;\n  if (length == 1) FAIL(MALLOC_FAILED);"
# byte_array_at_put and byte_array_is_raw_bytes (wave 9): the program-heap
# check left out (the write must go outside it); the index checked only
# against zero.
entry byte-array-access     pass "" prims/byte_array_access.gen.c -allow_dead_code -prover z3v4.5
mutant byte-array-at-put-program-heap prims/byte_array_access.render src/primitive_core.cc "Assertion might not hold|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(byte_array_at_put)@@  if (receiver->on_program_heap(process)) FAIL(PERMISSION_DENIED);\n" ""
mutant byte-array-at-put-index prims/byte_array_access.render src/primitive_core.cc "Cannot prove|No matching" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(byte_array_at_put)@@if (!bytes.is_valid_index(index)) FAIL(OUT_OF_BOUNDS);" "if (index < 0) FAIL(OUT_OF_BOUNDS);"
entry put-float             pass "" prims/put_float.gen.c -allow_dead_code -prover z3v4.5
mutant put-float-32-end prims/put_float.render src/primitive_core.cc "No matching|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "unsigned_offset + 4 > length" "unsigned_offset + 3 > length"
mutant put-float-64-offset prims/put_float.render src/primitive_core.cc "No matching|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "if (unsigned_offset > length || unsigned_offset + 8 > length) {" "if (unsigned_offset + 8 > length) {"
# string_at (wave 10, its C++ runs for a string that is not valid UTF-8):
# the fix reverted (continuation bytes read as far as the lead byte
# announces, past the string); only the end check taken out; only the
# sequence-length check taken out (payload_from_prefix's shift).
entry string-at             pass "" prims/string_at.gen.c -allow_dead_code -prover z3v4.5
mutant string-at-past-end prims/string_at.render src/primitive_core.cc "No matching|Cannot prove|out of bounds" "-allow_dead_code -prover z3v4.5" \
  "  if (n_byte_sequence > 4 || n_byte_sequence > receiver.length() - index) return process->null_object();\n" ""
mutant string-at-end-check prims/string_at.render src/primitive_core.cc "No matching|Cannot prove|out of bounds" "-allow_dead_code -prover z3v4.5" \
  "if (n_byte_sequence > 4 || n_byte_sequence > receiver.length() - index)" "if (n_byte_sequence > 4)"
mutant string-at-sequence-length prims/string_at.render src/primitive_core.cc "No matching|Cannot prove|out of bounds" "-allow_dead_code -prover z3v4.5" \
  "if (n_byte_sequence > 4 || n_byte_sequence > receiver.length() - index)" "if (n_byte_sequence > receiver.length() - index)"
# The allocating primitives behind the Rust ports (wave 10: their C++ runs
# when the port's allocation does not fit): byte_array_new's memset one
# byte late (it ends past the array); array_expand without the check of
# old_length against the old array's length (the copy reads past it), and copying one word more
# than min(length, old_length).
entry allocating            pass "" prims/allocating.gen.c -allow_dead_code -prover z3v4.5
mutant byte-array-new-memset prims/allocating.render src/primitive_core.cc "No matching|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "memset(bytes.address(), filler, length);" "memset(bytes.address() + 1, filler, length);"
entry array-expand          pass "" prims/array_expand.gen.c -allow_dead_code -prover z3v4.5
mutant array-expand-old-length prims/array_expand.render src/primitive_core.cc "No matching|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "if (old_length < 0 || old_length > old->length()) FAIL(OUT_OF_RANGE);" "if (old_length < 0) FAIL(OUT_OF_RANGE);"
mutant array-expand-copy-long prims/array_expand.render src/primitive_core.cc "No matching|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "new_array->copy_from(old, Utils::min(length, old_length));" "new_array->copy_from(old, Utils::min(length, old_length + 1));"
# The string primitives behind the Rust ports (wave 10): a concatenation
# one byte longer than MAX_CONCATENATION_LENGTH (the bound wave 10 fixed:
# a string above the heap model's MAX_BLOB) in concat_strings and in
# string_add; concat_strings using a part whose decoding failed (the other
# wave-10 fix reverted); string_slice copying one byte more.
entry strings               pass "" prims/strings.gen.c -allow_dead_code -prover z3v4.5
mutant concat-strings-bound prims/strings.render src/primitive_core.cc "No matching|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "if (blob.length() > MAX_CONCATENATION_LENGTH - length) FAIL(OUT_OF_RANGE);" "if (blob.length() > MAX_CONCATENATION_LENGTH + 1 - length) FAIL(OUT_OF_RANGE);"
mutant string-add-bound prims/strings.render src/primitive_core.cc "No matching|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "other_blob.length() > MAX_CONCATENATION_LENGTH - receiver_blob.length()) {" "other_blob.length() > MAX_CONCATENATION_LENGTH + 1 - receiver_blob.length()) {"
mutant concat-strings-failed-part prims/strings.render src/primitive_core.cc "No matching|Cannot prove|overflow" "-allow_dead_code -prover z3v4.5" \
  "    if (!HeapObject::cast(array->at(index))->byte_content(program, &blob, STRINGS_ONLY)) FAIL(WRONG_OBJECT_TYPE);" "    HeapObject::cast(array->at(index))->byte_content(program, &blob, STRINGS_ONLY);"
mutant string-slice-copy-long prims/strings.render src/primitive_core.cc "No matching|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "result_bytes._initialize(0, receiver, from, to - from);" "result_bytes._initialize(0, receiver, from, to - from + 1);"
# The boxed-double float primitives and the integer primitives behind the
# Rust ports (wave 10): float_add returning its receiver instead of the
# new double (the result must be new); smi_shift_left without its check
# of the count against 64 and large_integer_unsigned_shift_right without
# its check against LARGE_INT_BIT_SIZE (a shift by 64 or more).
entry float-ops             pass "" prims/float_ops.gen.c -allow_dead_code -prover z3v4.5
mutant float-add-returns-receiver prims/float_ops.render src/primitive_core.cc "Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "  return Primitive::allocate_double(receiver + arg, process);" "  Primitive::allocate_double(receiver + arg, process);\n  return _raw_receiver;"
entry int-ops               pass "" prims/int_ops.gen.c -allow_dead_code -prover z3v4.5
mutant smi-shift-left-count prims/int_ops.render src/primitive_core.cc "Cannot prove|overflow" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(smi_shift_left)@@  if (number_of_bits >= 64) return Smi::zero();\n" ""
mutant large-integer-unsigned-shift-count prims/int_ops.render src/primitive_core.cc "Cannot prove|overflow|shift" "-allow_dead_code -prover z3v4.5" \
  "  if (bits_to_shift >= LARGE_INT_BIT_SIZE) return Smi::from(0);\n" ""
# The bitwise operators, smi_subtract and large_integer_shift_right (wave
# 12): large_integer_shift_right without its check of the count against
# LARGE_INT_BIT_SIZE (asr_int64's count); smi_xor storing the result of the
# large path in a smi (not a smi; on ILP32 not even a word).
entry int-bits              pass "" prims/int_bits.gen.c -allow_dead_code -prover z3v4.5
mutant int-bits-shift-count prims/int_bits.render src/primitive_core.cc "Cannot prove|overflow|shift" "-allow_dead_code -prover z3v4.5" \
  "  if (bits_to_shift >= LARGE_INT_BIT_SIZE) return Primitive::integer(receiver->value() < 0 ? -1 : 0, process);\n" ""
mutant int-bits-xor-smi prims/int_bits.render src/primitive_core.cc "Cannot prove|overflow" "-allow_dead_code -prover z3v4.5" \
  "return Primitive::integer(((int64) receiver) ^ LargeInteger::cast(arg)->value() , process);" \
  "return Smi::from(((int64) receiver) ^ LargeInteger::cast(arg)->value());"
# The last two contract-only fallbacks (prims/checked_conversions.render):
# VeriFast proves number_to_integer and smi_multiply given the contracts of
# their conversions (`checked-by`), the model checker proves those contracts
# (and the conversions' functional specifications) against their bodies
# for every input, both widths. Mutants: smi_multiply returning the
# conversion's product without its verdict (unset on overflow);
# number_to_integer boxing twice (an out-of-memory result after the heap
# grew: oom_clean); the conversions' range check one too weak (the cast
# overflows) and the product's tag lost.
entry checked-conversions   pass "" prims/checked_conversions.gen.c -prover z3v4.5
mutant checked-conversions-smi-verdict prims/checked_conversions.render src/primitive_core.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "    if (smi_product(receiver, arg, &r)) return r;" "    if (smi_product(receiver, arg, &r) || true) return r;"
mutant checked-conversions-box-twice prims/checked_conversions.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "    return Primitive::integer(truncated, process);" "    Primitive::integer(truncated, process);\n    return Primitive::integer(truncated, process);"
spawn cpp_equivalence double-to-int64 LP64 64 double_to_int64
spawn cpp_equivalence double-to-int64 ILP32 32 double_to_int64
spawn cpp_violation double-to-int64-range LP64 64 double_to_int64 primitive_core.cc \
  "floating-point conversion out of range of signedbv on typecast" \
  "value < (double) INT64_MAX))" "value <= (double) INT64_MAX))"
spawn cpp_equivalence smi-product LP64 64 smi_product
spawn cpp_equivalence smi-product ILP32 32 smi_product
spawn cpp_violation smi-product-tag LP64 64 smi_product primitive_core.cc \
  "P3: the result is tagged as a smi" \
  "*product = reinterpret_cast<Smi*>(result);" "*product = reinterpret_cast<Smi*>(result | 1);"
# Every `checked-by=JOB` of a sidecar names a model-checker job of this
# file (both widths): a contract VeriFast uses without a body proof is
# proved by that job.
checked_by_jobs() {
  [ "$TIER" = fast ] || return 0
  [ -z "$filter" ] || return 0
  local failures=0 n=0 sidecar job abi
  while IFS=: read -r sidecar job; do
    job="${job#checked-by=}"
    n=$((n + 1))
    for abi in LP64 ILP32; do
      # Or a heap quota job spawned inside the widths loop (LP64, ILP32,
      # ILP32-4k): its spawn line between the loop's header and its `done`.
      if awk -v job="$job" '
           $0 == "for abi in LP64:64 ILP32:32 ILP32-4k:32; do" { inloop = 1; next }
           inloop && $0 == "done" { inloop = 0 }
           inloop && index($0, "  spawn heap_quota equivalence " job " \"$a\" \"$b\" ") == 1 { found = 1 }
           END { exit found ? 0 : 1 }' run.sh; then
        continue
      fi
      if ! grep -qE "^spawn cpp_equivalence $job $abi " run.sh; then
        printf 'FAIL  %-40s %s: no model-checker job %s/%s in run.sh\n' checked-by "$sidecar" "$job" "$abi"
        failures=$((failures + 1))
      fi
    done
  done < <(grep -oE 'checked-by=[a-z0-9-]+' */*.render)
  [ $failures -eq 0 ] && printf 'ok    %-40s %d contracts proved by model-checker jobs of both widths\n' checked-by "$n"
  return $failures
}
spawn checked_by_jobs
# The raw float conversions (wave 12): raw32_to_float without its 32-bit
# check (its uint32 conversion lossy); raw_to_float returning its
# argument's raw word after the allocation.
entry float-raw             pass "" prims/float_raw.gen.c -allow_dead_code -prover z3v4.5
mutant float-raw32-range prims/float_raw.render src/primitive_core.cc "Cannot prove|overflow" "-allow_dead_code -prover z3v4.5" \
  "  if ((static_cast<uint64>(raw) >> 32) != 0) FAIL(OUT_OF_RANGE);\n" ""
mutant float-raw-returns-argument prims/float_raw.render src/primitive_core.cc "Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "  double value = bit_cast<double>(raw);\n  return Primitive::allocate_double(value, process);" \
  "  double value = bit_cast<double>(raw);\n  Primitive::allocate_double(value, process);\n  return _raw_raw;"
# Blob primitives behind the ports (wave 12): json_skip_whitespace's loop
# one byte past the end.
entry blob-helpers          pass "" prims/blob_helpers.gen.c -allow_dead_code -prover z3v4.5
mutant blob-helpers-json-end prims/blob_helpers.render src/primitive_core.cc "Cannot prove|No matching" "-allow_dead_code -prover z3v4.5" \
  "for ( ; i < bytes.length(); i++)" "for ( ; i <= bytes.length(); i++)"
# The hashing blob primitives (wave 12): hash_simple_json_string hashing
# one byte past the closing quote.
entry blob-hash             pass "" prims/blob_hash.gen.c -allow_dead_code -prover z3v4.5
mutant blob-hash-json-past-quote prims/blob_hash.render src/primitive_core.cc "Cannot prove|No matching" "-allow_dead_code -prover z3v4.5" \
  "                                                i - offset);" "                                                i - offset + 1);"
# string_from_rune (wave 12): the four-byte branch allocating one byte
# more than its buffer holds.
entry string-from-rune      pass "" prims/string_from_rune.gen.c -allow_dead_code -prover z3v4.5
mutant string-from-rune-length prims/string_from_rune.render src/primitive_core.cc "No matching|Cannot prove" "-allow_dead_code -prover z3v4.5" \
  "result = process->allocate_string(buffer, 4);" "result = process->allocate_string(buffer, 5);"
entry word-size             pass "" prims/word_size.gen.c
mutant word-size-bits prims/word_size.render src/primitive_core.cc "smi_val|Cannot prove condition" "" \
  "return Smi::from(WORD_SIZE);" "return Smi::from(WORD_SIZE * 8);"

# The retry obligation's class (a) (CONTRACTS.toml [prim_retry] `a`, branch
# proofs/never-oom): the primitives that never fail for want of memory
# state `not_oom(result)` (or `not_oom_in(objs, result)`, a result that may
# be an object of the heap; model/objects.render) in their contracts, first
# among the pure facts. One mutant per rendering: an out-of-memory failure
# (MALLOC_FAILED, ALLOCATION_FAILED or CROSS_PROCESS_GC) on some path of a
# primitive must fail that clause (the change also proves the error word, error_word,
# or, in the renderings without the lemma, writes FAIL's word out, so the
# failure is the clause, not an unknown word).
# contract_check.toit requires one for every rendering that proves the
# clause.
mutant not-oom-word-size prims/word_size.render src/primitive_core.cc "not_oom" "" \
  "return Smi::from(WORD_SIZE);" "return reinterpret_cast<Object*>(static_cast<uword>(Program::MALLOC_FAILED_INDEX) * 4 + 3);"
mutant not-oom-gc-count prims/gc_count.render src/primitive_core.cc "not_oom" "-allow_dead_code -prover z3v4.5" \
  "return Smi::from(process->gc_count(NEW_SPACE_GC));" \
  "if (process->gc_count(NEW_SPACE_GC) == 0) return reinterpret_cast<Object*>(static_cast<uword>(Program::ALLOCATION_FAILED_INDEX) * 4 + 3);\n  return Smi::from(process->gc_count(NEW_SPACE_GC));"
mutant not-oom-process-ids prims/process_ids.render src/primitive_core.cc "not_oom" "-prover z3v4.5" \
  "return Smi::from(process->id());" "if (process->id() == 0) return reinterpret_cast<Object*>(static_cast<uword>(Program::MALLOC_FAILED_INDEX) * 4 + 3);\n  return Smi::from(process->id());"
mutant not-oom-random prims/random.render src/primitive_core.cc "not_oom" "-prover z3v4.5" \
  "return Smi::from(process->random() & 0xfffffff);" \
  "word r = process->random() & 0xfffffff;\n  //@ error_word(Program_MALLOC_FAILED_INDEX);\n  if (r == 0) FAIL(MALLOC_FAILED);\n  return Smi::from(r);"
mutant not-oom-spawn-method prims/spawn_method.render src/primitive_core.cc "not_oom" "-prover z3v4.5" \
  "    if (!method.is_valid()) return Smi::from(-1);" "    //@ error_word(Program_CROSS_PROCESS_GC_INDEX);\n    if (!method.is_valid()) FAIL(CROSS_PROCESS_GC);"
mutant not-oom-blob-hash prims/blob_hash.render src/primitive_core.cc "not_oom" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(blob_hash_code)@@  return Smi::from(hash);" "  //@ error_word(Program_MALLOC_FAILED_INDEX);\n  if (hash == 0) FAIL(MALLOC_FAILED);\n  return Smi::from(hash);"
mutant not-oom-blob-helpers prims/blob_helpers.render src/primitive_core.cc "not_oom" "-allow_dead_code -prover z3v4.5" \
  "  return Smi::from(receiver.length());" "  //@ error_word(Program_ALLOCATION_FAILED_INDEX);\n  if (receiver.length() == 0) FAIL(ALLOCATION_FAILED);\n  return Smi::from(receiver.length());"
mutant not-oom-blob-validation prims/blob_validation.render src/primitive_core.cc "not_oom" "-allow_dead_code -prover z3v4.5" \
  "  return BOOL(valid);" "  //@ error_word(Program_MALLOC_FAILED_INDEX);\n  if (!valid) FAIL(MALLOC_FAILED);\n  return BOOL(valid);"
mutant not-oom-string-at prims/string_at.render src/primitive_core.cc "not_oom" "-allow_dead_code -prover z3v4.5" \
  "  if (!Utils::is_utf_8_prefix(c)) return process->null_object();" "  //@ error_word(Program_ALLOCATION_FAILED_INDEX);\n  if (!Utils::is_utf_8_prefix(c)) FAIL(ALLOCATION_FAILED);"
mutant not-oom-finalizers prims/finalizers.render src/primitive_core.cc "not_oom" "-prover z3v4.5" \
  "  if (!is_instance(object)) return BOOL(false);" "  //@ error_word(Program_MALLOC_FAILED_INDEX);\n  if (!is_instance(object)) FAIL(MALLOC_FAILED);"
mutant not-oom-byte-array-access prims/byte_array_access.render src/primitive_core.cc "not_oom" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(byte_array_is_raw_bytes)@@  return BOOL(result);" "  //@ error_word(Program_MALLOC_FAILED_INDEX);\n  if (!result) FAIL(MALLOC_FAILED);\n  return BOOL(result);"
# Controls: the same changes with an error that is not an out-of-memory one
# verify (the clause tells the three roots from the others).
mutant not-oom-control-blob-hash prims/blob_hash.render src/primitive_core.cc PASS "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(blob_hash_code)@@  return Smi::from(hash);" "  //@ error_word(Program_OUT_OF_BOUNDS_INDEX);\n  if (hash == 0) FAIL(OUT_OF_BOUNDS);\n  return Smi::from(hash);"
mutant not-oom-control-string-at prims/string_at.render src/primitive_core.cc PASS "-allow_dead_code -prover z3v4.5" \
  "  if (!Utils::is_utf_8_prefix(c)) return process->null_object();" "  if (!Utils::is_utf_8_prefix(c)) FAIL(OUT_OF_BOUNDS);"

# bitmap byte_zap. `-allow_dead_code`: on ILP32 the int argument's round
# trip check is dead (int is a word).
entry blit-pixel-memory pass "" prims/blit_pixel.gen.c -prover z3v4.5
mutant blit-pixel-memory-wide prims/blit_pixel.render src/primitive_bitmap.cc "Cannot prove|No matching|overflow|array chunk" "-prover z3v4.5" \
  "dest[dest_index + 1] = value / 256;" "dest[dest_index + 2] = value / 256;"
mutant blit-entry-lookup prims/blit.render src/primitive_bitmap.cc "Cannot prove|No matching" "-allow_dead_code -prover redux" \
  "blob.length() < 0x100" "blob.length() < 0xff"
mutant blit-entry-cpu-budget prims/blit.render src/primitive_policy.h "Cannot prove" "-allow_dead_code -prover redux" \
  "return max_run_time_us > 0 || cpu_budget_us > 0;" "return max_run_time_us > 0;"
spawn entry_run LP64 blit-rows pass "" prims/blit.gen.c -prover redux
# Every nonnegative ILP32 length fits the fast quota calculation.
defer entry_run ILP32 blit-rows pass "" prims/blit.gen.c -allow_dead_code -prover redux
mutant blit-quota-width prims/blit.render src/primitive_bitmap.cc "ILP32:overflow" "-prover redux" \
  "static_cast<int64>(src_length) + dest_length" "src_length + dest_length"
mutant blit-quota-check prims/blit.render src/primitive_bitmap.cc "Cannot prove|No matching" "-prover redux" \
  "lines) * pixels <= budget" "lines) * pixels < budget"
mutant blit-large-budget prims/blit.render src/primitive_bitmap.cc "LP64:Cannot prove" "-allow_dead_code -prover redux" \
  "remaining_lines <= remainder_budget / pixels;" "remaining_lines < remainder_budget / pixels;"
mutant blit-wide-bound prims/blit.render src/primitive_bitmap.cc "Cannot prove|No matching" "-prover redux" \
  "word extra = operation == ADD_16_LE ? 1 : 0;" "word extra = 0;"
mutant blit-row-index prims/blit.render src/primitive_bitmap.cc "Cannot prove|overflow|No matching" "-prover redux" \
  "row * src_line_stride;" "(row + 1) * src_line_stride;"
entry byte-zap              pass "" prims/byte_zap.gen.c -allow_dead_code -prover z3v4.5
# One byte past the destination: the memset fails.
mutant byte-zap-past-end prims/byte_zap.render src/primitive_bitmap.cc "uchars|No matching" "-allow_dead_code -prover z3v4.5" \
  "  memset(bytes.address(), value, bytes.length());" "  memset(bytes.address(), value, bytes.length() + 1);"
# The retry rule: an out-of-memory error after the copy-on-write copy.
mutant byte-zap-oom-after-copy prims/byte_zap.render src/primitive_bitmap.cc "Cannot prove.*oom" "-allow_dead_code -prover z3v4.5" \
  "ARGS(MutableBlob, bytes, int, value);" "ARGS(MutableBlob, bytes, int, value);\n  if (value == 1) FAIL(MALLOC_FAILED);"
mutant blit-oom-after-copy prims/blit.render src/primitive_bitmap.cc "Cannot prove.*oom" "-allow_dead_code -prover redux" \
  "if (!fits) FAIL(OUT_OF_RANGE);" "if (!fits) FAIL(MALLOC_FAILED);"

# time_info and its calendar (red-team round 4). `-allow_dead_code`: the
# time_t round trip check of os_localtime is dead on LP64; UNREACHABLE.
TI_OPTS="-allow_dead_code -prover z3v4.5"
entry local-epoch pass "" prims/local_epoch.gen.c -prover z3v4.5
device_mutant local-epoch-sentinel prims/local_epoch.render src/primitive_core.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "result == -1 && decomposed.tm_wday == -1" "result == -1"
mutant local-epoch-year prims/local_epoch.render src/primitive_core.cc "overflow|underflow|Cannot prove|No matching" "-prover z3v4.5" \
  "tm_year += 0x100000000LL" "tm_year += 0xffffffffLL"
mutant local-epoch-dst prims/local_epoch.render src/primitive_core.cc "Cannot prove|No matching" "-prover z3v4.5" \
  "decomposed.tm_isdst = -1;" "decomposed.tm_isdst = 1;"
mutant local-epoch-weekday prims/local_epoch.render src/primitive_core.cc "Cannot prove" "-prover z3v4.5" \
  "decomposed.tm_wday = -1;" "decomposed.tm_wday = 0;"
entry time-info             pass "" prims/time_info.gen.c -allow_dead_code -prover z3v4.5
# The fix reverted: `days * SECONDS_PER_DAY` overflows near INT64_MIN.
device_mutant time-info-seconds-of-day prims/time_info.render src/primitive_core.cc "overflow|underflow" "$TI_OPTS" \
  "int seconds_of_day = static_cast<int>(floor_mod(timestamp, SECONDS_PER_DAY));" "int seconds_of_day = static_cast<int>(timestamp - days * SECONDS_PER_DAY);"
# local_fields without its year check: the shift into the equivalent year
# overflows (the year is unbounded).
mutant time-info-local-year prims/time_info.render src/primitive_core.cc "overflow|underflow|1000000000000000" "$TI_OPTS" \
  "  if (!Smi::is_valid32(utc.year)) return false;\n" "" \
  "  if (!Smi::is_valid32(utc.year)) /*@ open tm_fields(&tm); @*/ return false;\n" ""
# The primitive without its year check: the year is not a smi (on ILP32
# not even a word: the conversion fails first).
mutant time-info-year-smi prims/time_info.render src/primitive_core.cc "smi_range|overflow|underflow" "$TI_OPTS" \
  "  if (!Smi::is_valid32(fields.year)) FAIL(OUT_OF_RANGE);\n" ""

# The MutableBlob decoding. `-allow_dead_code`: the check `content == null`
# (README, "Findings") is dead, VeriFast proves it.
entry mutable-byte-content  pass "" blob/mutable_byte_content.gen.c -allow_dead_code -prover z3v4.5
# 357d1127 reverted in mutable_byte_content: the recursive call fails.
mutant mutable-byte-content-357d1127 blob/mutable_byte_content.render src/objects_runtime.cc "depth" "-allow_dead_code -prover z3v4.5" \
  "  if (depth >= MAX_BYTE_CONTENT_DEPTH) return false;\n" ""
# The retry rule: an out-of-memory error after the copy is installed.
mutant mutable-byte-content-oom-after-copy blob/mutable_byte_content.render src/objects_runtime.cc "Cannot prove.*oom_error" "-allow_dead_code -prover z3v4.5" \
  "    return new_backing->mutable_byte_content(process, content, length, error);" \
  "    bool ok = new_backing->mutable_byte_content(process, content, length, error);\n    if (!ok) *error = Error::from(program->allocation_failed());\n    return ok;"
# Without the program-heap check a read-only object is written.
mutant mutable-byte-content-program-heap blob/mutable_byte_content.render src/objects_runtime.cc "in_program_heap|mutable_result" "-allow_dead_code -prover z3v4.5" \
  "  if (is_heap_object(this) && HeapObject::cast(this)->on_program_heap(process)) {" "  if (false) {"
# Without the external tag check a proxy's struct is handed out as bytes
# (both decoders).
mutant mutable-byte-content-external-tag blob/mutable_byte_content.render src/objects_runtime.cc "blob_ok|mutable_result|external_bytes|uchars" "-allow_dead_code -prover z3v4.5" \
  "    if (byte_array->has_external_address() && byte_array->external_tag() != RawByteTag) return false;\n    ByteArray::Bytes bytes" "    ByteArray::Bytes bytes"
mutant byte-content-external-tag blob/byte_content.render src/objects.cc "blob_ok|blob_result|external_bytes|uchars" "" \
  "    if (byte_array->has_external_address() && byte_array->external_tag() != RawByteTag) return false;\n    ByteArray::ConstBytes bytes" "    ByteArray::ConstBytes bytes"
# The read-only clause of the primitive heap contract (model/objects.render
# `ro_kept`; CONTRACTS.toml [prim_readonly], whose checker requires one of
# these for every rendering that proves the clause for a primitive): each
# primitive writes field 0 of an existing object, the process's null
# object if it is an array (a program-heap object; VeriFast knows only
# that it is one of the heap's), right before its last return; after the
# last allocation that can fail (the "box" ones: only when that allocation
# succeeded), so that the retry rule (`oom_clean`) does not see it, and
# `grows` keeps holding (a field write keeps header, length and auxiliary
# words): the read-only clause must be what fails, and VeriFast reports it
# first (it stands right after the heap chunk in every primitive's ensures).
mutant ro-kept-finalizers prims/finalizers.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(add_finalizer) {@@  return process->null_object();" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return process->null_object();" \
  "SIDECAR::PRIMITIVE(add_finalizer)\n@@  return process->null_object();" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return process->null_object();"
mutant ro-kept-array-expand prims/array_expand.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(array_expand) {@@  return new_array;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return new_array;" \
  "SIDECAR::PRIMITIVE(array_expand)\n@@  return new_array;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return new_array;"
mutant ro-kept-array-new prims/array_new.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(array_new) {@@  return Primitive::allocate_array(length, filler, process);" \
  "  Object* mutant_result = Primitive::allocate_array(length, filler, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(array_new)\n@@  return Primitive::allocate_array(length, filler, process);" \
  "  Object* mutant_result = Primitive::allocate_array(length, filler, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-byte-array-access prims/byte_array_access.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(byte_array_at_put) {@@    return Smi::from((uint8) value);" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n    return Smi::from((uint8) value);" \
  "SIDECAR::PRIMITIVE(byte_array_at_put)\n@@    return Smi::from((uint8) value);" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n    return Smi::from((uint8) value);"
mutant ro-kept-blob-validation prims/blob_validation.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(string_to_utf_16) {@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return result;" \
  "SIDECAR::PRIMITIVE(string_to_utf_16)\n@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return result;"
mutant ro-kept-allocating prims/allocating.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(byte_array_new) {@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return result;" \
  "SIDECAR::PRIMITIVE(byte_array_new)\n@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return result;"
mutant ro-kept-put-bytes prims/put_bytes.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(byte_array_replace) {@@  return process->null_object();" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return process->null_object();" \
  "SIDECAR::PRIMITIVE(byte_array_replace)\n@@  return process->null_object();" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return process->null_object();"
mutant ro-kept-strings prims/strings.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(string_add) {@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return result;" \
  "SIDECAR::PRIMITIVE(string_add)\n@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return result;"
mutant ro-kept-float-ops prims/float_ops.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(float_add) {@@  return Primitive::allocate_double(receiver + arg, process);" \
  "  Object* mutant_result = Primitive::allocate_double(receiver + arg, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(float_add)\n@@  return Primitive::allocate_double(receiver + arg, process);" \
  "  Object* mutant_result = Primitive::allocate_double(receiver + arg, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-float-round prims/float_round.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(float_round) {@@  return Primitive::allocate_double(round(receiver * factor) / factor, process);" \
  "  Object* mutant_result = Primitive::allocate_double(round(receiver * factor) / factor, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(float_round)\n@@  return Primitive::allocate_double(round(receiver * factor) / factor, process);" \
  "  Object* mutant_result = Primitive::allocate_double(round(receiver * factor) / factor, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-float-parse prims/float_parse.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(float_parse) {@@  return Primitive::allocate_double(result, process);" \
  "  Object* mutant_result = Primitive::allocate_double(result, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(float_parse)\n@@  return Primitive::allocate_double(result, process);" \
  "  Object* mutant_result = Primitive::allocate_double(result, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-float-format prims/float_format.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(float_to_string) {@@  return fixed_double_to_string(process, static_cast<int>(prec), receiver);" \
  "  Object* mutant_result = fixed_double_to_string(process, static_cast<int>(prec), receiver);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(float_to_string)\n@@  return fixed_double_to_string(process, static_cast<int>(prec), receiver);" \
  "  Object* mutant_result = fixed_double_to_string(process, static_cast<int>(prec), receiver);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-float-raw prims/float_raw.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(float_to_raw) {@@  return Primitive::integer(raw, process);" \
  "  Object* mutant_result = Primitive::integer(raw, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(float_to_raw)\n@@  return Primitive::integer(raw, process);" \
  "  Object* mutant_result = Primitive::integer(raw, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-format-integer prims/format_integer.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(int64_to_string) {@@  return format_integer(process, value, base, false);" \
  "  Object* mutant_result = format_integer(process, value, base, false);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(int64_to_string)\n@@  return format_integer(process, value, base, false);" \
  "  Object* mutant_result = format_integer(process, value, base, false);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-int-ops prims/int_ops.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(large_integer_add) {@@  return Primitive::integer(result, process);" \
  "  Object* mutant_result = Primitive::integer(result, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(large_integer_add)\n@@  return Primitive::integer(result, process);" \
  "  Object* mutant_result = Primitive::integer(result, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-int-bits prims/int_bits.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(smi_and) {@@  return Primitive::integer(((int64) receiver) & LargeInteger::cast(arg)->value() , process);" \
  "  Object* mutant_result = Primitive::integer(((int64) receiver) & LargeInteger::cast(arg)->value() , process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(smi_and)\n@@  return Primitive::integer(((int64) receiver) & LargeInteger::cast(arg)->value() , process);" \
  "  Object* mutant_result = Primitive::integer(((int64) receiver) & LargeInteger::cast(arg)->value() , process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-integer-division prims/integer_division.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(smi_divide) {@@  return Primitive::integer((int64) receiver / other, process);" \
  "  Object* mutant_result = Primitive::integer((int64) receiver / other, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(smi_divide)\n@@  return Primitive::integer((int64) receiver / other, process);" \
  "  Object* mutant_result = Primitive::integer((int64) receiver / other, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-checked-conversions prims/checked_conversions.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(number_to_integer) {@@    return Primitive::integer(truncated, process);" \
  "  Object* mutant_result = Primitive::integer(truncated, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(number_to_integer)\n@@    return Primitive::integer(truncated, process);" \
  "  Object* mutant_result = Primitive::integer(truncated, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-string-write prims/string_write.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(string_write_to_byte_array) {@@  return _raw_dest;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return _raw_dest;" \
  "SIDECAR::PRIMITIVE(string_write_to_byte_array)\n@@  return _raw_dest;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return _raw_dest;"
mutant ro-kept-message-decoder decoder/message_decoder.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(task_receive_message) {@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return result;" \
  "SIDECAR::PRIMITIVE(task_receive_message)\n@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return result;"
mutant ro-kept-time prims/time.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(time) {@@  return Primitive::integer(timestamp, process);" \
  "  Object* mutant_result = Primitive::integer(timestamp, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(time)\n@@  return Primitive::integer(timestamp, process);" \
  "  Object* mutant_result = Primitive::integer(timestamp, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-int-parse prims/int_parse.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(int_parse) {@@  return parsed;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return parsed;" \
  "SIDECAR::PRIMITIVE(int_parse)\n@@  return parsed;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return parsed;"
mutant ro-kept-read-bytes prims/read_bytes.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(read_int_big_endian) {@@  return Primitive::integer(value, process);" \
  "  Object* mutant_result = Primitive::integer(value, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(read_int_big_endian)\n@@  return Primitive::integer(value, process);" \
  "  Object* mutant_result = Primitive::integer(value, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-put-float prims/put_float.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(put_float_64_little_endian) {@@  return process->null_object();" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return process->null_object();" \
  "SIDECAR::PRIMITIVE(put_float_64_little_endian)\n@@  return process->null_object();" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return process->null_object();"
mutant ro-kept-time-info prims/time_info.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(time_info) {@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return result;" \
  "SIDECAR::PRIMITIVE(time_info)\n@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return result;"
mutant ro-kept-local-epoch prims/local_epoch.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(seconds_since_epoch_local) {@@  return Primitive::integer(result, process);" \
  "  Object* mutant_result = Primitive::integer(result, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(seconds_since_epoch_local)\n@@  return Primitive::integer(result, process);" \
  "  Object* mutant_result = Primitive::integer(result, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-string-from-rune prims/string_from_rune.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(string_from_rune) {@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return result;" \
  "SIDECAR::PRIMITIVE(string_from_rune)\n@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return result;"
mutant ro-kept-crc prims/crc.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(crc) {@@  return Primitive::integer(static_cast<int64>(checksum), process);" \
  "  Object* mutant_result = Primitive::integer(static_cast<int64>(checksum), process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(crc)\n@@  return Primitive::integer(static_cast<int64>(checksum), process);" \
  "  Object* mutant_result = Primitive::integer(static_cast<int64>(checksum), process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-platform prims/platform.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(platform) {@@  return process->allocate_string_or_error(platform_name, strlen(platform_name));" \
  "  Object* mutant_result = process->allocate_string_or_error(platform_name, strlen(platform_name));\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(platform)\n@@  return process->allocate_string_or_error(platform_name, strlen(platform_name));" \
  "  Object* mutant_result = process->allocate_string_or_error(platform_name, strlen(platform_name));\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-platform-esp32 prims/platform_esp32.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(platform) {@@  return process->allocate_string_or_error(platform_name, strlen(platform_name));" \
  "  Object* mutant_result = process->allocate_string_or_error(platform_name, strlen(platform_name));\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(platform)\n@@  return process->allocate_string_or_error(platform_name, strlen(platform_name));" \
  "  Object* mutant_result = process->allocate_string_or_error(platform_name, strlen(platform_name));\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-platform-esp32c6 prims/platform_esp32c6.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(platform) {@@  return process->allocate_string_or_error(platform_name, strlen(platform_name));" \
  "  Object* mutant_result = process->allocate_string_or_error(platform_name, strlen(platform_name));\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(platform)\n@@  return process->allocate_string_or_error(platform_name, strlen(platform_name));" \
  "  Object* mutant_result = process->allocate_string_or_error(platform_name, strlen(platform_name));\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-platform-esp32s3 prims/platform_esp32s3.render src/primitive_core.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(platform) {@@  return process->allocate_string_or_error(platform_name, strlen(platform_name));" \
  "  Object* mutant_result = process->allocate_string_or_error(platform_name, strlen(platform_name));\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(platform)\n@@  return process->allocate_string_or_error(platform_name, strlen(platform_name));" \
  "  Object* mutant_result = process->allocate_string_or_error(platform_name, strlen(platform_name));\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return mutant_result;"
mutant ro-kept-blit prims/blit.render src/primitive_bitmap.cc "ro_kept" "-allow_dead_code -prover redux" \
  "SOURCE::PRIMITIVE(blit) {@@  return blit_with_destination(process, __args - 1, &dest);" \
  "  Object* mutant_result = blit_with_destination(process, __args - 1, &dest);\n  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::from(0)); }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(blit)\n@@  return blit_with_destination(process, __args - 1, &dest);" \
  "  Object* mutant_result = blit_with_destination(process, __args - 1, &dest);\n  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::from(0)); }\n  return mutant_result;"
mutant ro-kept-byte-zap prims/byte_zap.render src/primitive_bitmap.cc "ro_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(byte_zap) {@@  return Smi::from(bytes.length());" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return Smi::from(bytes.length());" \
  "SIDECAR::PRIMITIVE(byte_zap)\n@@  return Smi::from(bytes.length());" \
  "  { Object* mutant_object = process->null_object(); if (is_array(mutant_object) && Array::cast(mutant_object)->length() > 0) Array::cast(mutant_object)->at_put(0, Smi::zero()); }\n  return Smi::from(bytes.length());"

# The card clause (model/objects.render `refs_kept`, `carded`, `marks_kept`;
# model/card_table.h; CONTRACTS.toml [prim_cards], whose checker requires a
# mutant per family; README "The card clause"). The writers' family: the
# copy-on-write instance's barrier taken out of Instance::at_put, the card
# of the next card marked instead, the barrier's card granularity halved.
mutant card-at-put-no-barrier blob/mutable_byte_content.render src/objects_inline.h "Cannot prove value[0-9]* == 1" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::inline void Instance::at_put(word index, Object* value) {@@  GcMetadata::insert_into_remembered_set(this);" \
  "  if (index < 0) GcMetadata::insert_into_remembered_set(this);" \
  "SIDECAR::inline void Instance::at_put(word index, Object* value)@@  GcMetadata::insert_into_remembered_set(this);" \
  "  if (index < 0) GcMetadata::insert_into_remembered_set(this);"
mutant card-at-put-wrong-card blob/mutable_byte_content.render src/objects_inline.h "No matching heap chunks: uchar_\(\(table_address \(card" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::inline void Instance::at_put(word index, Object* value) {@@  GcMetadata::insert_into_remembered_set(this);" \
  "  GcMetadata::insert_into_remembered_set(reinterpret_cast<Instance*>(reinterpret_cast<uword>(this) + GcMetadata::CARD_SIZE));" \
  "SIDECAR::inline void Instance::at_put(word index, Object* value)@@  GcMetadata::insert_into_remembered_set(this);" \
  "  GcMetadata::insert_into_remembered_set(reinterpret_cast<Instance*>(reinterpret_cast<uword>(this) + GcMetadata::CARD_SIZE));"
mutant card-barrier-granularity blob/mutable_byte_content.render src/third_party/dartino/gc_metadata.h "No matching heap chunks: uchar_\(\(pointer_ctor null_pointer_provenance \(truncate_unsigned" "-allow_dead_code -prover z3v4.5" \
  "    uword mark_byte = reinterpret_cast<uword>(address) >> CARD_SIZE_LOG_2;" \
  "    uword mark_byte = reinterpret_cast<uword>(address) >> (CARD_SIZE_LOG_2 - 1);"
# The families that write no reference: a reference stored into an existing
# array outside the program heap (the first argument, before its type
# check; the read-only clause still holds, its lemma given), which only
# refs_kept rejects.
mutant refs-kept-integers prims/int_ops.render src/primitive_core.cc "refs_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(large_integer_not) {@@  ARGS(LargeInteger, receiver);" \
  "  { Object* mutant_object = __args[0]; if (is_array(mutant_object) && !HeapObject::cast(mutant_object)->on_program_heap(process) && Array::cast(mutant_object)->length() > 0) { Array::cast(mutant_object)->at_put(0, mutant_object);\n  //@ ro_kept_write(process, objs, H, H, put_field(H, mutant_object, 0, mutant_object), mutant_object);\n  } }\n  ARGS(LargeInteger, receiver);" \
  "SIDECAR::PRIMITIVE(large_integer_not)\n@@  ARGS(LargeInteger, receiver);" \
  "  { Object* mutant_object = __args[0]; if (is_array(mutant_object) && !HeapObject::cast(mutant_object)->on_program_heap(process) && Array::cast(mutant_object)->length() > 0) { Array::cast(mutant_object)->at_put(0, mutant_object);\n  //@ ro_kept_write(process, objs, H, H, put_field(H, mutant_object, 0, mutant_object), mutant_object);\n  } }\n  ARGS(LargeInteger, receiver);"
mutant refs-kept-floats prims/float_ops.render src/primitive_core.cc "refs_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(float_unary_minus) {@@  ARGS(double, receiver);" \
  "  { Object* mutant_object = __args[0]; if (is_array(mutant_object) && !HeapObject::cast(mutant_object)->on_program_heap(process) && Array::cast(mutant_object)->length() > 0) { Array::cast(mutant_object)->at_put(0, mutant_object);\n  //@ ro_kept_write(process, objs, H, H, put_field(H, mutant_object, 0, mutant_object), mutant_object);\n  } }\n  ARGS(double, receiver);" \
  "SIDECAR::PRIMITIVE(float_unary_minus)\n@@  ARGS(double, receiver);" \
  "  { Object* mutant_object = __args[0]; if (is_array(mutant_object) && !HeapObject::cast(mutant_object)->on_program_heap(process) && Array::cast(mutant_object)->length() > 0) { Array::cast(mutant_object)->at_put(0, mutant_object);\n  //@ ro_kept_write(process, objs, H, H, put_field(H, mutant_object, 0, mutant_object), mutant_object);\n  } }\n  ARGS(double, receiver);"
mutant refs-kept-blobs prims/strings.render src/primitive_core.cc "refs_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(string_slice) {@@  ARGS(String, receiver, word, from, word, to);" \
  "  { Object* mutant_object = __args[0]; if (is_array(mutant_object) && !HeapObject::cast(mutant_object)->on_program_heap(process) && Array::cast(mutant_object)->length() > 0) { Array::cast(mutant_object)->at_put(0, mutant_object);\n  //@ ro_kept_write(process, objs, H, H, put_field(H, mutant_object, 0, mutant_object), mutant_object);\n  } }\n  ARGS(String, receiver, word, from, word, to);" \
  "SIDECAR::PRIMITIVE(string_slice)\n@@  ARGS(String, receiver, word, from, word, to);" \
  "  { Object* mutant_object = __args[0]; if (is_array(mutant_object) && !HeapObject::cast(mutant_object)->on_program_heap(process) && Array::cast(mutant_object)->length() > 0) { Array::cast(mutant_object)->at_put(0, mutant_object);\n  //@ ro_kept_write(process, objs, H, H, put_field(H, mutant_object, 0, mutant_object), mutant_object);\n  } }\n  ARGS(String, receiver, word, from, word, to);"
mutant refs-kept-arrays prims/array_new.render src/primitive_core.cc "refs_kept" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(array_new) {@@  ARGS(int, length, Object, filler);" \
  "  { Object* mutant_object = __args[0]; if (is_array(mutant_object) && !HeapObject::cast(mutant_object)->on_program_heap(process) && Array::cast(mutant_object)->length() > 0) { Array::cast(mutant_object)->at_put(0, mutant_object);\n  //@ ro_kept_write(process, objs, H, H, put_field(H, mutant_object, 0, mutant_object), mutant_object);\n  } }\n  ARGS(int, length, Object, filler);" \
  "SIDECAR::PRIMITIVE(array_new)\n@@  ARGS(int, length, Object, filler);" \
  "  { Object* mutant_object = __args[0]; if (is_array(mutant_object) && !HeapObject::cast(mutant_object)->on_program_heap(process) && Array::cast(mutant_object)->length() > 0) { Array::cast(mutant_object)->at_put(0, mutant_object);\n  //@ ro_kept_write(process, objs, H, H, put_field(H, mutant_object, 0, mutant_object), mutant_object);\n  } }\n  ARGS(int, length, Object, filler);"
mutant refs-kept-system prims/local_epoch.render src/primitive_core.cc "refs_kept" "-prover z3v4.5" \
  "SOURCE::PRIMITIVE(seconds_since_epoch_local) {@@  ARGS(int32, year," \
  "  { Object* mutant_object = __args[0]; if (is_array(mutant_object) && !HeapObject::cast(mutant_object)->on_program_heap(process) && Array::cast(mutant_object)->length() > 0) { Array::cast(mutant_object)->at_put(0, mutant_object);\n  //@ ro_kept_write(process, objs, H, H, put_field(H, mutant_object, 0, mutant_object), mutant_object);\n  } }\n  ARGS(int32, year," \
  "SIDECAR::PRIMITIVE(seconds_since_epoch_local)\n@@  ARGS(int32, year," \
  "  { Object* mutant_object = __args[0]; if (is_array(mutant_object) && !HeapObject::cast(mutant_object)->on_program_heap(process) && Array::cast(mutant_object)->length() > 0) { Array::cast(mutant_object)->at_put(0, mutant_object);\n  //@ ro_kept_write(process, objs, H, H, put_field(H, mutant_object, 0, mutant_object), mutant_object);\n  } }\n  ARGS(int32, year,"
mutant refs-kept-finalizers prims/finalizers.render src/primitive_core.cc "refs_kept" "-prover z3v4.5" \
  "SOURCE::PRIMITIVE(add_finalizer) {@@      FAIL(WRONG_OBJECT_TYPE);" \
  "      if (is_array(object) && !object->on_program_heap(process) && Array::cast(object)->length() > 0) { Array::cast(object)->at_put(0, object);\n      //@ ro_kept_write(process, objs, H, H, put_field(H, object, 0, object), object);\n      }\n      FAIL(WRONG_OBJECT_TYPE);" \
  "SIDECAR::PRIMITIVE(add_finalizer)\n@@      FAIL(WRONG_OBJECT_TYPE);" \
  "      if (is_array(object) && !object->on_program_heap(process) && Array::cast(object)->length() > 0) { Array::cast(object)->at_put(0, object);\n      //@ ro_kept_write(process, objs, H, H, put_field(H, object, 0, object), object);\n      }\n      FAIL(WRONG_OBJECT_TYPE);"

# The bytes of the read-only clause (model/objects.render `body_share`: the
# heap holds the body of a program-heap string or byte array at half;
# CONTRACTS.toml [prim_readonly], whose checker requires the model to say
# so): each primitive writes byte 0 of the process's null object if it is
# an internal byte array (a program-heap object; VeriFast knows only that
# it is one of the heap's), at the place of its ro-kept mutant (after its
# last allocation that can fail), taking the content out of the heap as a
# writer does (heap_holes_open, blob_take): the write must fail for want of
# full permission. ro-bytes-control is the same write after the program-heap
# check (on_program_heap, ro_obj_process): it verifies, so the write fails
# only for the program heap. ro-bytes-full-chunk: byte_array_at_put without
# its program-heap check (and the assertion behind it) cannot hand
# Bytes::at_put the full content chunk it requires.
mutant ro-bytes-finalizers prims/finalizers.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(add_finalizer) {@@  return process->null_object();" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return process->null_object();" \
  "SIDECAR::PRIMITIVE(add_finalizer)\n@@  return process->null_object();" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return process->null_object();"
mutant ro-bytes-array-expand prims/array_expand.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(array_expand) {@@  return new_array;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return new_array;" \
  "SIDECAR::PRIMITIVE(array_expand)\n@@  return new_array;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return new_array;"
mutant ro-bytes-array-new prims/array_new.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(array_new) {@@  return Primitive::allocate_array(length, filler, process);" \
  "  Object* mutant_result = Primitive::allocate_array(length, filler, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(array_new)\n@@  return Primitive::allocate_array(length, filler, process);" \
  "  Object* mutant_result = Primitive::allocate_array(length, filler, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-byte-array-access prims/byte_array_access.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(byte_array_at_put) {@@    return Smi::from((uint8) value);" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n    return Smi::from((uint8) value);" \
  "SIDECAR::PRIMITIVE(byte_array_at_put)\n@@    return Smi::from((uint8) value);" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n    return Smi::from((uint8) value);"
mutant ro-bytes-blob-validation prims/blob_validation.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(string_to_utf_16) {@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return result;" \
  "SIDECAR::PRIMITIVE(string_to_utf_16)\n@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return result;"
mutant ro-bytes-allocating prims/allocating.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(byte_array_new) {@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return result;" \
  "SIDECAR::PRIMITIVE(byte_array_new)\n@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return result;"
mutant ro-bytes-put-bytes prims/put_bytes.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(byte_array_replace) {@@  return process->null_object();" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return process->null_object();" \
  "SIDECAR::PRIMITIVE(byte_array_replace)\n@@  return process->null_object();" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return process->null_object();"
mutant ro-bytes-strings prims/strings.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(string_add) {@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return result;" \
  "SIDECAR::PRIMITIVE(string_add)\n@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return result;"
mutant ro-bytes-float-ops prims/float_ops.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(float_add) {@@  return Primitive::allocate_double(receiver + arg, process);" \
  "  Object* mutant_result = Primitive::allocate_double(receiver + arg, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(float_add)\n@@  return Primitive::allocate_double(receiver + arg, process);" \
  "  Object* mutant_result = Primitive::allocate_double(receiver + arg, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-float-round prims/float_round.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(float_round) {@@  return Primitive::allocate_double(round(receiver * factor) / factor, process);" \
  "  Object* mutant_result = Primitive::allocate_double(round(receiver * factor) / factor, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(float_round)\n@@  return Primitive::allocate_double(round(receiver * factor) / factor, process);" \
  "  Object* mutant_result = Primitive::allocate_double(round(receiver * factor) / factor, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-float-parse prims/float_parse.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(float_parse) {@@  return Primitive::allocate_double(result, process);" \
  "  Object* mutant_result = Primitive::allocate_double(result, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(float_parse)\n@@  return Primitive::allocate_double(result, process);" \
  "  Object* mutant_result = Primitive::allocate_double(result, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-float-format prims/float_format.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(float_to_string) {@@  return fixed_double_to_string(process, static_cast<int>(prec), receiver);" \
  "  Object* mutant_result = fixed_double_to_string(process, static_cast<int>(prec), receiver);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(float_to_string)\n@@  return fixed_double_to_string(process, static_cast<int>(prec), receiver);" \
  "  Object* mutant_result = fixed_double_to_string(process, static_cast<int>(prec), receiver);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-float-raw prims/float_raw.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(float_to_raw) {@@  return Primitive::integer(raw, process);" \
  "  Object* mutant_result = Primitive::integer(raw, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(float_to_raw)\n@@  return Primitive::integer(raw, process);" \
  "  Object* mutant_result = Primitive::integer(raw, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-format-integer prims/format_integer.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(int64_to_string) {@@  return format_integer(process, value, base, false);" \
  "  Object* mutant_result = format_integer(process, value, base, false);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(int64_to_string)\n@@  return format_integer(process, value, base, false);" \
  "  Object* mutant_result = format_integer(process, value, base, false);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-int-ops prims/int_ops.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(large_integer_add) {@@  return Primitive::integer(result, process);" \
  "  Object* mutant_result = Primitive::integer(result, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(large_integer_add)\n@@  return Primitive::integer(result, process);" \
  "  Object* mutant_result = Primitive::integer(result, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-int-bits prims/int_bits.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(smi_and) {@@  return Primitive::integer(((int64) receiver) & LargeInteger::cast(arg)->value() , process);" \
  "  Object* mutant_result = Primitive::integer(((int64) receiver) & LargeInteger::cast(arg)->value() , process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(smi_and)\n@@  return Primitive::integer(((int64) receiver) & LargeInteger::cast(arg)->value() , process);" \
  "  Object* mutant_result = Primitive::integer(((int64) receiver) & LargeInteger::cast(arg)->value() , process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-integer-division prims/integer_division.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(smi_divide) {@@  return Primitive::integer((int64) receiver / other, process);" \
  "  Object* mutant_result = Primitive::integer((int64) receiver / other, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(smi_divide)\n@@  return Primitive::integer((int64) receiver / other, process);" \
  "  Object* mutant_result = Primitive::integer((int64) receiver / other, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-checked-conversions prims/checked_conversions.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(number_to_integer) {@@    return Primitive::integer(truncated, process);" \
  "  Object* mutant_result = Primitive::integer(truncated, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(number_to_integer)\n@@    return Primitive::integer(truncated, process);" \
  "  Object* mutant_result = Primitive::integer(truncated, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-string-write prims/string_write.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(string_write_to_byte_array) {@@  return _raw_dest;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return _raw_dest;" \
  "SIDECAR::PRIMITIVE(string_write_to_byte_array)\n@@  return _raw_dest;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return _raw_dest;"
mutant ro-bytes-message-decoder decoder/message_decoder.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(task_receive_message) {@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return result;" \
  "SIDECAR::PRIMITIVE(task_receive_message)\n@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return result;"
mutant ro-bytes-time prims/time.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(time) {@@  return Primitive::integer(timestamp, process);" \
  "  Object* mutant_result = Primitive::integer(timestamp, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(time)\n@@  return Primitive::integer(timestamp, process);" \
  "  Object* mutant_result = Primitive::integer(timestamp, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-int-parse prims/int_parse.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(int_parse) {@@  return parsed;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return parsed;" \
  "SIDECAR::PRIMITIVE(int_parse)\n@@  return parsed;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return parsed;"
mutant ro-bytes-read-bytes prims/read_bytes.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(read_int_big_endian) {@@  return Primitive::integer(value, process);" \
  "  Object* mutant_result = Primitive::integer(value, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(read_int_big_endian)\n@@  return Primitive::integer(value, process);" \
  "  Object* mutant_result = Primitive::integer(value, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-put-float prims/put_float.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(put_float_64_little_endian) {@@  return process->null_object();" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return process->null_object();" \
  "SIDECAR::PRIMITIVE(put_float_64_little_endian)\n@@  return process->null_object();" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return process->null_object();"
mutant ro-bytes-time-info prims/time_info.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(time_info) {@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return result;" \
  "SIDECAR::PRIMITIVE(time_info)\n@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return result;"
mutant ro-bytes-local-epoch prims/local_epoch.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(seconds_since_epoch_local) {@@  return Primitive::integer(result, process);" \
  "  Object* mutant_result = Primitive::integer(result, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(seconds_since_epoch_local)\n@@  return Primitive::integer(result, process);" \
  "  Object* mutant_result = Primitive::integer(result, process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-string-from-rune prims/string_from_rune.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(string_from_rune) {@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return result;" \
  "SIDECAR::PRIMITIVE(string_from_rune)\n@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return result;"
mutant ro-bytes-crc prims/crc.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(crc) {@@  return Primitive::integer(static_cast<int64>(checksum), process);" \
  "  Object* mutant_result = Primitive::integer(static_cast<int64>(checksum), process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(crc)\n@@  return Primitive::integer(static_cast<int64>(checksum), process);" \
  "  Object* mutant_result = Primitive::integer(static_cast<int64>(checksum), process);\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-platform prims/platform.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(platform) {@@  return process->allocate_string_or_error(platform_name, strlen(platform_name));" \
  "  Object* mutant_result = process->allocate_string_or_error(platform_name, strlen(platform_name));\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(platform)\n@@  return process->allocate_string_or_error(platform_name, strlen(platform_name));" \
  "  Object* mutant_result = process->allocate_string_or_error(platform_name, strlen(platform_name));\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-platform-esp32 prims/platform_esp32.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(platform) {@@  return process->allocate_string_or_error(platform_name, strlen(platform_name));" \
  "  Object* mutant_result = process->allocate_string_or_error(platform_name, strlen(platform_name));\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(platform)\n@@  return process->allocate_string_or_error(platform_name, strlen(platform_name));" \
  "  Object* mutant_result = process->allocate_string_or_error(platform_name, strlen(platform_name));\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-platform-esp32c6 prims/platform_esp32c6.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(platform) {@@  return process->allocate_string_or_error(platform_name, strlen(platform_name));" \
  "  Object* mutant_result = process->allocate_string_or_error(platform_name, strlen(platform_name));\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(platform)\n@@  return process->allocate_string_or_error(platform_name, strlen(platform_name));" \
  "  Object* mutant_result = process->allocate_string_or_error(platform_name, strlen(platform_name));\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-platform-esp32s3 prims/platform_esp32s3.render src/primitive_core.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(platform) {@@  return process->allocate_string_or_error(platform_name, strlen(platform_name));" \
  "  Object* mutant_result = process->allocate_string_or_error(platform_name, strlen(platform_name));\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(platform)\n@@  return process->allocate_string_or_error(platform_name, strlen(platform_name));" \
  "  Object* mutant_result = process->allocate_string_or_error(platform_name, strlen(platform_name));\n  if (is_heap_object(mutant_result)) { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-blit prims/blit.render src/primitive_bitmap.cc "Assignment requires full permission" "-allow_dead_code -prover redux" \
  "SOURCE::PRIMITIVE(blit) {@@  return blit_with_destination(process, __args - 1, &dest);" \
  "  Object* mutant_result = blit_with_destination(process, __args - 1, &dest);\n  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return mutant_result;" \
  "SIDECAR::PRIMITIVE(blit)\n@@  return blit_with_destination(process, __args - 1, &dest);" \
  "  Object* mutant_result = blit_with_destination(process, __args - 1, &dest);\n  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return mutant_result;"
mutant ro-bytes-byte-zap prims/byte_zap.render src/primitive_bitmap.cc "Assignment requires full permission" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(byte_zap) {@@  return Smi::from(bytes.length());" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return Smi::from(bytes.length());" \
  "SIDECAR::PRIMITIVE(byte_zap)\n@@  return Smi::from(bytes.length());" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return Smi::from(bytes.length());"
mutant ro-bytes-control prims/allocating.render src/primitive_core.cc "PASS" "-allow_dead_code -prover z3v4.5" \
  "SOURCE::PRIMITIVE(byte_array_new) {@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !HeapObject::cast(mutant_object)->on_program_heap(process) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) { mutant_bytes.address()[0] = 0; } } }\n  return result;" \
  "SIDECAR::PRIMITIVE(byte_array_new)\n@@  return result;" \
  "  { Object* mutant_object = process->null_object(); if (is_byte_array(mutant_object) && !HeapObject::cast(mutant_object)->on_program_heap(process) && !ByteArray::cast(mutant_object)->has_external_address()) { ByteArray::Bytes mutant_bytes(ByteArray::cast(mutant_object)); if (mutant_bytes.length() > 0) {\n  //@ heap_holes_open();\n  //@ blob_take(mutant_object);\n  //@ ro_obj_process(process, mutant_object);\n  mutant_bytes.address()[0] = 0;\n  //@ blob_give(mutant_object);\n  //@ heap_holes_close();\n  } } }\n  return result;"
mutant ro-bytes-full-chunk prims/byte_array_access.render src/primitive_core.cc "No matching heap chunks: uchars" "-allow_dead_code -prover z3v4.5" \
  "PRIMITIVE(byte_array_at_put)@@  if (receiver->on_program_heap(process)) FAIL(PERMISSION_DENIED);\n" "" \
  "SIDECAR::PRIMITIVE(byte_array_at_put)\n@@    //@ assert in_program_heap(process, receiver) == false;\n" ""

# 5. The Rust side (VeriFast's Rust front end, host target only).

rust_entry_run() {
  local failures=0
  local name="$1" expect="$2" file="$3"
  [[ -n "$filter" && "$name" != *"$filter"* ]] && return
  if [ ! -d "$ACXX_HOME/tools/rustup" ]; then
    printf 'SKIP  %-40s no VeriFast Rust toolchain\n' "$name"
    return
  fi
  local out status verdict=pass
  out=$(RUSTUP_HOME="$ACXX_HOME/tools/rustup" CARGO_HOME="$ACXX_HOME/tools/cargo" "$VERIFAST" -allow_dead_code "$file" 2>&1)
  status=$?
  [ $status -ne 0 ] && verdict=fail
  local first
  first=$(echo "$out" | grep -m1 -E "error|errors found" || true)
  if [ "$verdict" = "$expect" ]; then
    printf 'ok    %-40s %s: %s\n' "$name" "$verdict" "$first"
  else
    printf 'FAIL  %-40s %s (expected %s): %s\n' "$name" "$verdict" "$expect" "$first"
    failures=$((failures + 1))
  fi
  return $failures
}
# (One job: the Rust front end builds in one cargo directory.)
rust_entries() {
  local f=0
  rust_entry_run rust-view pass rust/view_accessors.rs || f=$((f + $?))
  sed 's|internal_string(obj, ?len) \&\*\& i < len;|internal_string(obj, ?len) \&*\& i <= len;|' \
    rust/view_accessors.rs > "$ACXX_WORK/logs/view_accessors_neg.rs"
  rust_entry_run rust-view-index-at-length fail "$ACXX_WORK/logs/view_accessors_neg.rs" || f=$((f + $?))
  # The like-for-like trial (README, "The Rust raw-memory layer"): of the
  # five accessors, class_id and class_tag stop VeriFast's Rust front end
  # ("Todo: BinOp::Shr"); the other three verify.
  sed '/pub unsafe fn class_id/,/^    }$/d' rust/view_trial.rs | sed '/pub unsafe fn class_tag/,/^    }$/d' \
    > "$ACXX_WORK/logs/view_trial_noshift.rs"
  rust_entry_run rust-trial-three pass "$ACXX_WORK/logs/view_trial_noshift.rs" || f=$((f + $?))
  return $f
}
# The same five in Verus, with vstd::raw_ptr permissions.
verus_trial() {
  [[ -n "$filter" && "verus-trial" != *"$filter"* ]] && return 0
  # The pinned Verus (verified/VERUS-PIN), never another version.
  local out
  if ! out=$("$ANNOTATED_DIR/../../tools/verus_pinned.sh" 2>&1); then
    printf 'SKIP  %-40s no pinned verus: %s\n' verus-trial "$(echo "$out" | tail -1)"
    return 0
  fi
  out=$(cd rust && "$ANNOTATED_DIR/../../tools/verus_pinned.sh" --run verus --crate-type=lib verus_pptr.rs 2>&1)
  if echo "$out" | grep -q "verification results:: [0-9]* verified, 0 errors"; then
    printf 'ok    %-40s pass: %s\n' verus-trial "$(echo "$out" | grep 'verification results')"
    return 0
  fi
  printf 'FAIL  %-40s %s\n' verus-trial "$(echo "$out" | grep -m1 -E 'error|verification results')"
  return 1
}
[ "$TIER" = fast ] && spawn verus_trial
[ "$TIER" = fast ] && spawn rust_entries

# The device configuration (README, "The device configuration"): the
# renderings whose constants or C library types are others on the devices
# (device-constants.txt; device-check.sh checks the values against each
# device's compile command) verified once more for 32-bit words with the
# devices' values, in a copy of the 32-bit renderings with those values
# (device-model.sh). Then the self-test: the ghost exponent left at the
# host's value while the page size is the device's must fail. One job per
# group, each in its own copy.
# device_entries GROUP NAME EXPECT FILE [OPTIONS...] [-- NAME EXPECT FILE ...]
device_entries() {
  [ "$TIER" = fast ] || return 0
  local d="$ACXX_WORK/gen/ilp32-device-$1" failures=0
  shift
  # A filtered run that selects none of the group's renderings: nothing
  # to do (the device model is made from the 32-bit renderings, which a
  # filtered run does not render).
  if [ -n "$filter" ]; then
    local w selected=0 prev=--
    for w in "$@"; do
      [ "$prev" = -- ] && [[ "$w" != -* && "$w" == *"$filter"* ]] && selected=1
      prev="$w"
    done
    [ $selected = 1 ] || return 0
  fi
  ./device-model.sh "$GEN32" "$d" || return 1
  # device_one NAME EXPECT FILE [OPTIONS...]
  device_one() {
    local name="$1" expect="$2" file="$3" out status verdict first
    shift 3
    [[ -n "$filter" && "$name" != *"$filter"* ]] && return 0
    out=$(cd "$d" && "$VERIFAST" -c -target ILP32 "${OPTS[@]}" "$@" "$file" 2>&1)
    status=$?
    verdict=pass
    [ $status -ne 0 ] && verdict=fail
    first=$(echo "$out" | grep -m1 -E "error|errors found" || true)
    if [ "$verdict" = "$expect" ]; then
      printf 'ok    %-40s %s: %s\n' "$name" "$verdict" "$first"
    else
      printf 'FAIL  %-40s %s (expected %s): %s\n' "$name" "$verdict" "$expect" "$first"
      failures=$((failures + 1))
    fi
  }
  local args=()
  while [ $# -gt 0 ]; do
    if [ "$1" = -- ]; then
      [ ${#args[@]} -gt 0 ] && device_one "${args[@]}"
      args=()
    elif [ "$1" = --ghost-mismatch ]; then
      sed -i 's/^#define TOIT_PAGE_SIZE_LOG2_NAT .*/#define TOIT_PAGE_SIZE_LOG2_NAT N15/' "$d/model/constants.h"
    else
      args+=("$1")
    fi
    shift
  done
  [ ${#args[@]} -gt 0 ] && device_one "${args[@]}"
  return $failures
}
# The page size: the four renderings whose own constants are the page size,
# and (branch audit/device-config-coverage) every rendering that uses a name
# whose definition depends on it, transitively (the model's
# PROCESS_ARRAY_LIMIT, ObjectHeap_max_allocation_size's and
# Array_max_length_in_process's contracts, MINIMUM_POST_GC_SPACE, the stack
# length bound of the boundary, ...): device-mc-check.sh computes that set
# and fails when a rendering of it is missing here.
defer device_entries pages \
  model/ILP32-device pass model/objects.gen.c -- \
  gc-scavenge-roots/ILP32-device pass heap/scavenge_roots.gen.c -- \
  gc-compaction-object-move/ILP32-device pass heap/object_move.gen.c -prover z3v4.5 -- \
  heap-limits/ILP32-device pass heap/limits.gen.c -prover z3v4.5 -- \
  gc-mark-roots/ILP32-device pass heap/mark_roots.gen.c -- \
  scheduler-gc-targets/ILP32-device pass heap/scheduler_targets.gen.c -- \
  gc-mark-process/ILP32-device pass heap/mark_process.gen.c -- \
  gc-overflow-card/ILP32-device pass heap/overflow_card.gen.c -- \
  young-allocation/ILP32-device pass heap/young_allocation.gen.c -prover z3v4.5 -- \
  encoder/ILP32-device pass encoder/message_encoder.gen.c -- \
  ipc-map-traversal/ILP32-device pass encoder/ipc_map.gen.c -- \
  ipc-array-traversal/ILP32-device pass encoder/ipc_array.gen.c -- \
  decoder/ILP32-device pass decoder/message_decoder.gen.c -allow_dead_code -prover z3v4.5 -- \
  ffi/ILP32-device pass ffi/interpreter_v2.gen.c -allow_dead_code -prover z3v4.5 -- \
  sender/ILP32-device pass sender/external_send.gen.c -allow_dead_code -prover z3v4.5 -- \
  array-new-allocation/ILP32-device pass prims/array_allocation.gen.c -prover z3v4.5 -- \
  array-new/ILP32-device pass prims/array_new.gen.c -allow_dead_code -prover z3v4.5 -- \
  process-ids/ILP32-device pass prims/process_ids.gen.c -prover z3v4.5 -- \
  --ghost-mismatch -- \
  device-ghost-exponent-mismatch fail heap/scavenge_roots.gen.c
# The local-time primitives with the devices' 64-bit time_t (newlib): the
# narrowing check of os_localtime is dead there, and mktime's result is an
# int64 as it is.
defer device_entries local-epoch local-epoch/ILP32-device pass prims/local_epoch.gen.c -prover z3v4.5
defer device_entries time-info time-info/ILP32-device pass prims/time_info.gen.c -allow_dead_code -prover z3v4.5

# The mutants of the model-checker families, one file per area
# (mc-mutants/*.sh, sourced here: every helper above is defined;
# mutation-check.sh requires a mutant of every family and property group).
# The tiers (README, "Mutation coverage"): the mutants of the collector
# glue (gc1, gc2) and of the devices' allocators (device) are the slow
# tier's mutant pass (MUTANT_PASS=slow-mutants: run.sh --slow-mutants, and
# --slow); alloc.sh sets it for its families outside the heap quota; the
# other areas' mutants (the families behind the sandbox's claims) are in
# the fast tier unless a `slow` entry says otherwise.
for mc_mutants in "$ANNOTATED_DIR"/mc-mutants/*.sh; do
  case "$(basename "$mc_mutants")" in
    gc1.sh|gc2.sh|device.sh) MUTANT_PASS=slow-mutants ;;
    *) MUTANT_PASS= ;;
  esac
  [ -f "$mc_mutants" ] && source "$mc_mutants"
done
MUTANT_PASS=

# The second phase.
# (Its result is in its record: spawn_collect.)
if [ -n "$render_pid" ]; then
  wait "$render_pid" 2> /dev/null
  job_settle "$render_job"
fi
for d in "${deferred[@]}"; do
  eval "spawn $d"
done
if [ $LIST = 1 ]; then
  # The kind of each job: a mutant (cpp_violation and the other mutants'
  # wrappers record their names), a finding (cpp_finding), else a job.
  awk -F'\t' -v mutants="$JOBS/mutant-names" -v negatives="$JOBS/negative-names" '
    BEGIN { while ((getline n < mutants) > 0) mut[n] = 1; while ((getline n < negatives) > 0) neg[n] = 1 }
    { base = $1; sub(/\/[^\/]*$/, "", base)
      kind = (base in mut) ? "mutant" : (base in neg) ? "finding" : "job"
      print $1 "\t" $2 "\t" kind "\t" $3 }' "$LIST_OUT" | tee "$ACXX_WORK/listing.tsv"
  exit 0
fi

# Every job's output in order, its result from its record (spawner.sh), and
# the closing line: every check the jobs selected has its verdict line.
spawn_collect
# The evidence of this run, machine-readable (verified/check.sh copies it
# into the gate's log directory as cxx-evidence.txt): the drift check, the
# constant checks, the entries, the mutants (each must be killed: an `ok`
# line is a killed mutant, a FAIL a surviving or broken one) and the
# model-checker jobs, counted from the verdict lines. A mutant that was
# started but printed no verdict line at all is a failure here.
EVIDENCE="$ACXX_WORK/logs/evidence-$TIER.txt"
cat "$JOBS"/[0-9]*.log 2> /dev/null | grep -E '^(ok|FAIL|NOVERDICT|SKIP) ' > "$JOBS/verdicts.txt"
sort -u "$JOBS/mutant-names" 2> /dev/null > "$JOBS/mutants.txt"
sort -u "$JOBS/negative-names" 2> /dev/null > "$JOBS/negatives.txt"
awk -v mutants="$JOBS/mutants.txt" -v negatives="$JOBS/negatives.txt" '
  BEGIN {
    while ((getline n < mutants) > 0) { mut[n] = 1; nmut++ }
    while ((getline n < negatives) > 0) neg[n] = 1
  }
  {
    verdict = $1; name = $2
    base = name; sub(/\/(LP64|ILP32|ILP32-device|ILP32-4k|ILP32-abi|ILP32-esp32)$/, "", base)
    if (name == "render") { render = verdict; render_detail = $3; next }
    if (name == "constants") { c[verdict]++; next }
    if (base in mut) { m[verdict]++; seen[base] = 1; if (base ~ /^drift-/) d[verdict]++; next }
    if (base in neg) { g[verdict]++; next }
    o[verdict]++
  }
  END {
    for (n in mut) if (!(n in seen)) { silent++; print "silent_mutant=" n }
    printf "render=%s\n", render == "" ? "not run" : (render == "ok" ? "ok (" render_detail " sidecars match the sources)" : "FAIL")
    printf "drift_selftests_detected=%d\ndrift_selftests_failed=%d\n", d["ok"], d["FAIL"]
    printf "constants_ok=%d\nconstants_failed=%d\n", c["ok"], c["FAIL"]
    printf "entries_ok=%d\nentries_failed=%d\nentries_noverdict=%d\nentries_skipped=%d\n", o["ok"], o["FAIL"], o["NOVERDICT"], o["SKIP"]
    printf "negative_entries_ok=%d\nnegative_entries_failed=%d\n", g["ok"], g["FAIL"]
    printf "mutants_started=%d\nmutant_lines_killed=%d\nmutant_lines_survived_or_failed=%d\nmutant_lines_noverdict=%d\nmutants_without_verdict=%d\n", nmut, m["ok"], m["FAIL"], m["NOVERDICT"], silent
  }' "$JOBS/verdicts.txt" > "$JOBS/evidence.body"
silent_mutants=$(grep -c '^silent_mutant=' "$JOBS/evidence.body")
if [ "$silent_mutants" -gt 0 ]; then
  grep '^silent_mutant=' "$JOBS/evidence.body" | sed 's/^silent_mutant=/FAIL  mutant without a verdict line: /'
  failures=$((failures + silent_mutants))
fi
# The VCC counts (mc_run: ESBMC's "Generated N VCC(s)" per job) against the
# last run of this work directory: NOTE lines, never a failure. A change
# that many jobs share by the same amount, in jobs that do not extract the
# changed code, is a header's doing (a global's dynamic initialization
# added five overflow claims to every harness that includes
# src/heap_roots.h at e188dc158, and the solver took 3 to 16 times longer:
# README, "Load and the CPU-time cap"). The counts of the jobs this run did
# not run are kept.
VCC_COUNTS="$ACXX_WORK/logs/vcc-counts-$TIER.tsv"
vcc_changes=0
if [ -s "$JOBS/vcc-counts.tsv" ]; then
  if [ -s "$VCC_COUNTS" ]; then
    awk -F'\t' -v count="$JOBS/vcc-changes" -v since="$(cat "$VCC_COUNTS.commit" 2> /dev/null)" '
      NR == FNR { old[$1] = $2; next }
      ($1 in old) {
        compared++
        if (old[$1] == $2) next
        d = $2 - old[$1]; n++; delta[d]++
        if (n <= 10) examples = examples sprintf("NOTE  %-40s VCCs %d -> %d\n", $1, old[$1], $2)
      }
      END {
        print n + 0 > count
        if (n == 0) exit
        by = ""
        for (d in delta) by = by sprintf("%s%+d in %d", by == "" ? "" : ", ", d, delta[d])
        printf "NOTE  VCC counts changed since the last run of this work directory (%s): %d of %d jobs (%s); a change shared by jobs that do not extract the changed code comes from a header (README, \"Load and the CPU-time cap\")\n", since == "" ? "commit unknown" : since, n, compared, by
        printf "%s", examples
        if (n > 10) printf "NOTE  ... and %d more (%s, %s)\n", n - 10, FILENAME, ARGV[1]
      }' "$VCC_COUNTS" "$JOBS/vcc-counts.tsv" > "$JOBS/vcc-notes.txt"
    vcc_changes=$(cat "$JOBS/vcc-changes" 2> /dev/null || echo 0)
    cat "$JOBS/vcc-notes.txt"
  fi
  cat "$VCC_COUNTS" "$JOBS/vcc-counts.tsv" 2> /dev/null |
    awk -F'\t' '{ v[$1] = $2 } END { for (k in v) print k "\t" v[k] }' | LC_ALL=C sort > "$VCC_COUNTS.new"
  mv "$VCC_COUNTS.new" "$VCC_COUNTS"
  git -C "$REPO_ROOT" rev-parse --short HEAD > "$VCC_COUNTS.commit" 2> /dev/null
fi
# The mutation coverage (mutation-check.sh, with its self-tests): every
# model-checker family, its configuration classes, every property group of
# a harness and every rendering has a mutant, or mutation-coverage.txt says
# why not. The fast tier with its mutants, unfiltered (or a filter that
# names it); its summary and the groups per family go into the evidence.
MUTATION_EVIDENCE=""
if [ "$TIER" = fast ] && [ "$QUICK" = 0 ] && { [ -z "$filter" ] || [[ mutation-coverage == *"$filter"* ]]; }; then
  MUTATION_EVIDENCE="$JOBS/mutation-evidence.txt"
  ./mutation-check.sh --self-test --verdicts "$JOBS/verdicts.txt" --evidence "$MUTATION_EVIDENCE" \
    --report "$ACXX_WORK/logs/mutation-coverage-report.tsv" > "$JOBS/mutation-check.log" 2>&1 || failures=$((failures + 1))
  cat "$JOBS/mutation-check.log"
fi
{
  echo "# The residual C++ matrix's evidence (verified/cxx/annotated/run.sh)."
  echo "commit=$(git -C "$REPO_ROOT" rev-parse HEAD 2> /dev/null)$( [ -n "$(git -C "$REPO_ROOT" status --porcelain --untracked-files=no 2> /dev/null)" ] && echo '+changes')"
  echo "date=$(date -Is)"
  echo "tier=$TIER"
  echo "filter=$filter"
  echo "quick=$QUICK"
  echo "mutant_definitions_in_run_sh=$(grep -cE '^(device_)?mutant ' "$ANNOTATED_DIR/run.sh")"
  cat "$JOBS/evidence.body"
  # The jobs and their records, the checks they selected and the verdict
  # lines of those (spawn_collect).
  printf '%s\n' "$SPAWN_SUMMARY"
  echo "lines_ok=$(grep -c '^ok ' "$JOBS/verdicts.txt")"
  echo "lines_failed=$(grep -c '^FAIL ' "$JOBS/verdicts.txt")"
  echo "lines_noverdict=$(grep -c '^NOVERDICT ' "$JOBS/verdicts.txt")"
  echo "lines_skipped=$(grep -c '^SKIP ' "$JOBS/verdicts.txt")"
  # The CPU timeouts on a loaded machine run once more (mc_run), and the
  # mutants killed by a recheck (mc-verdict.sh).
  echo "lines_retry=$(cat "$JOBS"/[0-9]*.log 2> /dev/null | grep -c '^RETRY ')"
  echo "lines_killed_by_recheck=$(grep -c '^ok .*(recheck [0-9]' "$JOBS/verdicts.txt")"
  echo "vcc_count_changes=$vcc_changes"
  # The model-checker jobs by the configuration they ran in (mc_run; the
  # list itself is model-check-config.tsv in the run's log directory).
  if [ -f "$JOBS/model-check-config.tsv" ]; then
    awk -F'\t' '{ n[$3 "bit_" $4 "_" $5]++ } END { for (c in n) printf "mc_config_%s=%d\n", c, n[c] }' "$JOBS/model-check-config.tsv" | sort
    cp "$JOBS/model-check-config.tsv" "$ACXX_WORK/logs/model-check-config-$TIER.tsv"
  fi
  # The mutation coverage: the totals, then per family its harness's
  # property groups and how many have a mutant.
  if [ -n "$MUTATION_EVIDENCE" ] && [ -f "$MUTATION_EVIDENCE" ]; then
    echo "mutation_check=$(grep -q '^ok    mutation-coverage:' "$JOBS/mutation-check.log" && ! grep -q 'self-test FAIL' "$JOBS/mutation-check.log" && echo passed || echo FAILED)"
    cat "$MUTATION_EVIDENCE"
  fi
} > "$EVIDENCE"
noverdicts=$(cat "$JOBS"/*.log 2> /dev/null | grep -c '^NOVERDICT')
slow_jobs=0
for name in "${!SLOW_MEM[@]}"; do
  [[ -z "$filter" || "$name" == *"$filter"* ]] && slow_jobs=$((slow_jobs + 1))
done
if [ "$TIER" = fast ]; then
  echo "failures: $failures, no verdict: $noverdicts ($slow_jobs model-checker jobs of the slow tier not run: run.sh --slow)"
else
  echo "failures: $failures, no verdict: $noverdicts (slow tier: $slow_jobs jobs; times and peaks in $MC_STATS)"
fi
# A check that printed a SKIP line (a tool it needs is missing: the
# VeriFast Rust toolchain, the pinned Verus) was not checked: the run is
# skipped (exit 3, as without VeriFast), never passed.
skipped=$(grep -c '^SKIP ' "$JOBS/verdicts.txt")
if [ "$failures" -gt 0 ]; then result=FAILED; elif [ "$noverdicts" -gt 0 ]; then result=NOVERDICT
elif [ "$skipped" -gt 0 ]; then result=SKIPPED; else result=passed; fi
echo "failures=$failures" >> "$EVIDENCE"
echo "result=$result" >> "$EVIDENCE"
if [ "$failures" -gt 0 ]; then exit 1; fi
if [ "$noverdicts" -gt 0 ]; then exit 4; fi
if [ "$skipped" -gt 0 ]; then
  echo "skipped: $skipped checks printed a SKIP line (above): not checked"
  exit 3
fi
# A successful fast-tier run leaves its logs (and the 32-bit renderings,
# gen/, which a later filtered run's ILP32 proofs use), not its scratch:
# render.sh's Clang AST dumps (about 1.6 GB, made anew by every run) and
# what is left of the mutants' trees (mutant.sh removes each). Kept with
# RUN_KEEP_SCRATCH=1.
if [ "$TIER" = fast ] && [ "${RUN_KEEP_SCRATCH:-0}" != 1 ]; then
  rm -rf "$ACXX_WORK/scratch" "$ACXX_WORK/mutants"
fi
exit 0
