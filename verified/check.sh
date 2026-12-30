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

# The gate for verified/: run before every merge. See verified/README.md.
#
#   0. The tools whose versions the repository records (Verus and CaDiCaL
#      through their pins, ESBMC, CBMC, VeriFast) are there at those
#      versions (verified/tools/pinned_tools_check.sh); when not, no other
#      section runs.
#   1. Verus on verified/core and verified/spec: 0 errors required, for
#      64-bit words (the host) and for 32-bit words (i686 target); the core
#      in both configurations of its run loop (whole, and split with the
#      `split-loop` feature); the core once more as Cargo builds it
#      (`cargo verus verify`); the collector (verified/gc) for both widths.
#      Every invocation proves against the same vstd (verus_target.sh).
#      Then the resource margin: no verified function above the threshold
#      share of its rlimit in any invocation (verified/RLIMIT.toml).
#   2. Escape-hatch audit against verified/TRUSTED.toml (and a cross-check
#      with `verus --no-cheating`); writes verified/THEOREMS.txt. The leaf
#      contracts of verified/CONTRACTS.toml against both of their sides.
#      The verifier's primitive table is the generator's output for
#      src/primitive.h (verified/tools/prim_arity_check.sh).
#      The items of the core that could change the heap view (view.rs) or
#      write memory outside Verus' permissions (the crate) are exactly the
#      ones verified/core/heap-writers.txt lists, with their kinds, and
#      `Heap`'s fields are private to view.rs
#      (verified/tools/heap_writers_check.sh; verified/gc/REFINE.md 8.11).
#      The contracts verified/core/TRUSTED.md quotes are the code's
#      (whitespace-normalised), but for the differences
#      verified/core/TRUSTED-PENDING.txt lists with the proposal that clears
#      each, and the trusted bodies of the quoted and required functions
#      are the ones verified/core/TRUSTED-BODIES.txt pins, and the C++ the
#      Allocator frame rests on the bodies TRUSTED-CXX-BODIES.txt pins
#      (verified/tools/trusted_quotes_check.sh).
#      No Python in the repository (verified/tools/no_python_check.sh). No
#      stale name in the in-force texts (verified/tools/stale_name_check.sh). The
#      recorded verification epoch is the one of the sources
#      (verified/verification-epoch.cmake).
#   3. With --tests: the self-tests of the audit, the resource-margin
#      check, the heap-writers and trusted-quotes checks, the trusted
#      stores' memory frame executed (verified/core/tests/store_frame.rs, 64
#      and 32 bits), the Verus and CaDiCaL pins (verified/tools/verus_pinned.sh,
#      cadical_pinned.sh) and the pinned-tools check, the primitive table
#      check, the no-Python check, the hot flash list check of the classic
#      ESP32 (toolchains/idf/components/toit/hot_flash_check.sh), the check
#      that a device firmware is what its configuration's name promises
#      (verified/tools/firmware_config_check.sh), the
#      verification-epoch gate and the model-checker mutants' verdict
#      (verified/cxx/annotated/mc-verdict-self-test.sh), the jobs' defence
#      against lost bodies (reached-undefined.sh) and run.sh's job
#      spawner (verified/cxx/annotated/spawner-self-test.sh) and its
#      model-checker memory pool (verified/cxx/annotated/pool-self-test.sh),
#      layout check, the VeriFast proofs of the residual C++
#      (verified/cxx/annotated) and their device-configuration check, the
#      check that no model-checker job calls a function that lost its body
#      (mc-callee-check.sh) and that no model-checker row is gone
#      (mc-rows-check.sh), spec
#      differential tests, the device
#      library's no-panic check, the Xtensa code-generation check, sandbox
#      ctests (also on the 32-bit host build with the proved collectors, with
#      32 kB pages and with the devices' 4 kB pages), the VM without sandboxes
#      (built and tested next to the main build), and (optional, when a
#      second build exists) the red-team batteries. The residual C++ matrix
#      runs its fast tier.
#   4. With --slow (implies --tests): also the slow tier of the residual
#      C++ matrix (verified/cxx/annotated/run.sh --slow: the long
#      model-checker jobs; hours, memory-capped).
#   5. Only with --only (never selected by the flags, not part of the
#      gate): `rust-gc-all`, the whole host ctest suite with the proved
#      in-place collector for every process (TOIT_SANDBOX_GC=rust-inplace-all)
#      on a build configured with TOIT_SANDBOX_RUST_GC (--build DIR);
#      `proof-stress`, the proofs under other Z3 seeds and crate names
#      (verified/tools/proof_stress.sh; before the integration branch
#      advances over core or collector proof changes, and weekly).
#
# The checks are named sections, run in order. `--list` prints the names
# of the sections the given flags select; `--only NAME[,NAME...]` runs just
# those (verified/gate.sh runs the sections in parallel this way, each in
# its own process). Sections exchange files through the log directory: the
# audit reads the `verus --no-cheating` logs of section `verus`, so with
# `--only audit` give `--logs DIR` of a run that did `verus`; likewise
# rlimit-margin reads the JSON output of sections verus, verus32,
# verus-cargo and verus-gc.
#
# Usage: verified/check.sh [--tests] [--slow] [--update-allowlist] [--build DIR]
#                          [--list] [--only NAME[,NAME...]] [--logs DIR]
#        verified/check.sh --rust-gc-cmake-options
# (the last prints the CMake options that link the proved collectors, as
# sections sandbox32 and sandbox-4k need them, and exits).
# Exit code is non-zero on any failure. With --only, it is 3 when no
# section failed but one was skipped (a tool or build it needs is missing).

set -u -o pipefail

VERIFIED="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$VERIFIED/.." && pwd)"
BUILD_DIR="$REPO/build/host"
RUN_TESTS=0
RUN_SLOW=0
AUDIT_ARGS=()
LIST=0
ONLY=""
LOGS=""
# The CMake options that link every proved collector of the hosts
# (verified/CMakeLists.txt; each selected per run with TOIT_SANDBOX_GC):
# sections sandbox32 and sandbox-4k run the sandbox ctests with them.
RUST_GC_CMAKE_OPTIONS=(-DTOIT_SANDBOX_RUST_GC=ON -DTOIT_SANDBOX_RUST_GC_GEN=ON
                       -DTOIT_SANDBOX_RUST_GC_SWEEP=ON)

while [ $# -gt 0 ]; do
  case "$1" in
    --tests) RUN_TESTS=1 ;;
    --slow) RUN_TESTS=1; RUN_SLOW=1 ;;
    --update-allowlist) AUDIT_ARGS+=(--update-allowlist) ;;
    --build) shift; BUILD_DIR="$(cd "$1" && pwd)" ;;
    --list) LIST=1 ;;
    --only) shift; ONLY="$1" ;;
    --logs) shift; mkdir -p "$1" && LOGS="$(cd "$1" && pwd)" ;;
    --rust-gc-cmake-options) echo "${RUST_GC_CMAKE_OPTIONS[*]}"; exit 0 ;;
    -h|--help) sed -n '/^# The gate/,/^# section failed/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

# The sections, in the order they run. Those after TEST_SECTIONS need
# --tests, `cxx-slow` needs --slow.
BASE_SECTIONS=(pinned-tools verus verus32 verus-cargo verus-gc rlimit-margin audit heap-writers contracts trusted-quotes layout-table prim-arity no-python stale-names recoverable-marks counter-access size-writers epoch)
TEST_SECTIONS=(ieee audit-test heap-writers-self-test trusted-quotes-self-test core-store-test rlimit-margin-self-test proof-stress-self-test verus-pin-self-test cadical-pin-self-test pinned-tools-self-test prim-arity-self-test no-python-self-test stale-names-self-test recoverable-marks-self-test counter-access-self-test size-writers-self-test contract-sweep-self-test mc-verdict-self-test reached-undefined-self-test spawner-self-test pool-self-test hot-flash-self-test firmware-config-self-test ctest-accept-self-test epoch-self-test layout-check layout-device cxx cxx-device cxx-mc-callee cxx-mc-rows cxx-slow spec-tests vmverify
               nopanic ec618-nopanic ec618-codegen xtensa-codegen
               sandbox-ctests sandbox32 sandbox-4k sandbox-off
               redteam3-heap redteam3-asm
               redteam4-A redteam4-A-cert redteam4-B redteam4-C redteam4-D redteam4-E redteam4-F
               redteam5-T redteam6-L)
# Sections that run only when named with --only.
OPT_IN_SECTIONS=(rust-gc-all proof-stress)
selected_sections() {
  printf '%s\n' "${BASE_SECTIONS[@]}"
  if [ "$RUN_TESTS" = 1 ]; then
    local s
    for s in "${TEST_SECTIONS[@]}"; do
      [ "$s" = cxx-slow ] && [ "$RUN_SLOW" != 1 ] && continue
      echo "$s"
    done
  fi
}
all_sections() {
  printf '%s\n' "${BASE_SECTIONS[@]}" "${TEST_SECTIONS[@]}" "${OPT_IN_SECTIONS[@]}"
}

if [ "$LIST" = 1 ]; then
  selected_sections
  exit 0
fi

SECTIONS=()
if [ -n "$ONLY" ]; then
  IFS=, read -r -a wanted <<< "$ONLY"
  for w in "${wanted[@]}"; do
    if ! all_sections | grep -qxF -- "$w"; then
      echo "Unknown section: $w (verified/check.sh --list --slow lists them)" >&2
      exit 2
    fi
  done
  # In the order of the table, whatever the order of the arguments.
  while read -r s; do
    for w in "${wanted[@]}"; do
      [ "$w" = "$s" ] && { SECTIONS+=("$s"); break; }
    done
  done < <(all_sections)
else
  mapfile -t SECTIONS < <(selected_sections)
fi

if [ -z "$LOGS" ]; then
  LOGS="$(mktemp -d "${TMPDIR:-/tmp}/verified-check.XXXXXX")"
  trap 'rm -rf "$LOGS"' EXIT
fi

FAILURES=()
SKIPPED=()
RESULTS=()
SECTION_SKIPPED=0
fail() {
  FAILURES+=("$1")
  echo "FAIL: $1"
}
# A check that could not run here (a tool or build it needs is missing).
skip() {
  echo "SKIP: $1"
  SECTION_SKIPPED=1
}

section() {
  echo
  echo "=== $1"
}

# Commands that write into the build directory (ninja, cmake) take this
# lock, so that sections running at the same time (verified/gate.sh) and
# the gate's own build steps do not run two of them there at once.
build_locked() {
  flock "$BUILD_DIR/.check-build.lock" "$@"
}

# The Verus invocations of the gate. What "proved" means here is that each
# of them reports 0 errors (docs/sandbox-guarantee.md section 2.1):
#   verus        spec, core, core-split; 64-bit words
#   verus32      spec, core, core-split; 32-bit words (i686)
#   verus-cargo  vstd, spec, core as Cargo builds them (`cargo verus verify`
#                on verified/core, its default features)
#   verus-gc     the collector (verified/gc) with the spec and core
#                imported; both widths
# and section rlimit-margin finds every verified function of the
# repository's crates within its resource margin in each of them.
#
# All of them prove against one vstd: the crates.io sources the crates'
# Cargo.lock pins, with the features Cargo resolves for the core (`alloc`),
# verified by the same Verus executable and Z3: the release verified/VERUS-PIN
# pins, located by verified/tools/verus_pinned.sh (never another `verus`
# on the PATH; use_pinned_verus puts its directory first on the PATH of
# this process, so `verus`, `cargo verus` and its Z3 are the pinned ones;
# verified/tools/verus_target.sh builds that vstd for the direct invocations, one Verus
# installation per word width in build/verus-TARGET; cargo builds and
# verifies it for verus-cargo).
W64_TARGET=x86_64-unknown-linux-gnu
WORD32_TARGET=i686-unknown-linux-gnu
# The pinned Verus first on the PATH (once per process); VERUS_PINNED_DIR
# and VERUS_PINNED_VERSION. Returns non-zero (the reason on stderr) when it
# cannot be located. Call it directly, not in a command substitution.
VERUS_PINNED_DIR=""
VERUS_PINNED_VERSION="(not located)"
use_pinned_verus() {
  [ -n "$VERUS_PINNED_DIR" ] && return 0
  local dir
  dir="$("$VERIFIED/tools/verus_pinned.sh")" || return 1
  VERUS_PINNED_DIR="$dir"
  VERUS_PINNED_VERSION="$("$VERIFIED/tools/verus_pinned.sh" --version)"
  PATH="$dir:$PATH"
  # Verus takes its solver from VERUS_Z3_PATH when that is set: the
  # release's own.
  VERUS_Z3_PATH="$dir/z3"
  export PATH VERUS_Z3_PATH
}

# The Verus installation for TARGET (verus_target.sh: the pinned Verus with
# vstd built for TARGET); its path on stdout.
pinned_verus() {
  # verus_target.sh builds into the checkout's build directory; one at a
  # time (sections running in parallel, two gate runs of one checkout).
  mkdir -p "$REPO/build"
  flock "$REPO/build/.verus-target.lock" "$VERIFIED/tools/verus_target.sh" "$1" "$REPO/build/verus-$1"
}

# Crate name, directory, extra Verus arguments. Keep in sync with CRATES in
# verified/tools/trust_audit.toit. Commands from verified/core/NOTES.md and
# verified/spec/DESIGN.md. The spec crate is verified first and exports its
# Verus metadata and an rlib; the core imports both (it is proven against
# the spec's definitions, verified/core/DESIGN.md section 9).
# The core is verified with its `checked-loop` and `layout-tables` features
# (the defaults; devices build without them, which only leaves code out:
# verified/core/Cargo.toml) and `preempt-a-lot` (debug VM builds only;
# section verus-cargo verifies the core without it).
# `core-split` is the core once more with `split-loop` (the run loop split
# into a hot part and `step_cold`, Kconfig TOIT_VERIFIED_CORE_SPLIT_LOOP):
# the two configurations of the loop compile different code.
CRATES=(spec core core-split)
# Verus arguments: MODE verify (the verifying run: the spec exports its
# metadata and rlib into OUT for the core) or check (the --no-cheating
# cross-check), NAME, OUT.
crate_args() {
  case "$2" in
    spec) echo "--crate-name toit_spec"
          [ "$1" = verify ] && echo "--export $3/toit_spec.vir --compile -o $3/libtoit_spec.rlib" ;;
    core) echo "--crate-name toit_verified_core $(core_cfgs) --extern toit_spec=$3/libtoit_spec.rlib --import toit_spec=$3/toit_spec.vir" ;;
    core-split) echo "$(crate_args "$1" core "$3") --cfg feature=\"split-loop\"" ;;
  esac | tr "\n" " "
}
core_cfgs() {
  echo "--cfg toit_vcore_hosted --cfg feature=\"checked-loop\" --cfg feature=\"layout-tables\" --cfg feature=\"preempt-a-lot\""
}
# The crate's directory (core-split: verified/core).
crate_dir() {
  echo "$VERIFIED/${1%-split}"
}

# Verus' JSON output (--output-json): the summary line of a log.
# JSON-FILE WALL-SECONDS; prints "VERIFIED ERRORS TOTAL-MS SMT-MS".
verus_json_counts() {
  jq -r -s '[.[] | select(.["verification-results"])] | last
            | "\(.["verification-results"].verified) \(.["verification-results"].errors) \(.["times-ms"].total) \(.["times-ms"].smt["smt-run"])"' \
    "$1" 2> /dev/null
}

# Runs Verus on one crate for one word width (64 or 32) with VERUS (the
# installation of that width): the JSON output (with the per-function
# resource use, for section rlimit-margin) in LOGS/NAME[.word32].json, the
# diagnostics in LOGS/NAME[.word32].log.
verify_crate() {  # WIDTH NAME
  local width="$1" name="$2" target suffix out note=""
  if [ "$width" = 64 ]; then
    target="$W64_TARGET"; suffix=""; out="$LOGS/w64"
  else
    target="$WORD32_TARGET"; suffix=".word32"; out="$LOGS/w32"; note=" (32-bit words)"
  fi
  mkdir -p "$out"
  local dir args
  dir="$(crate_dir "$name")"
  read -r -a args <<< "$(crate_args verify "$name" "$out")"
  local json="$LOGS/$name$suffix.json" log="$LOGS/$name$suffix.log"
  local start end rc
  start=$(date +%s.%N)
  (cd "$dir" && "$VERUS" --crate-type=lib --target "$target" "${args[@]}" src/lib.rs --output-json --time-expanded) > "$json" 2> "$log"
  rc=$?
  end=$(date +%s.%N)
  local verified errors total smt wall
  read -r verified errors total smt <<< "$(verus_json_counts "$json")"
  wall=$(awk -v s="$start" -v e="$end" 'BEGIN { printf "%.1f", e - s }')
  printf '%-10s %5s verified, %s errors; verus total %s ms (SMT %s ms), wall %s s%s\n' \
    "$name" "${verified:-?}" "${errors:-?}" "${total:-?}" "${smt:-?}" "$wall" "$note"
  if [ "$rc" -ne 0 ] || [ -z "$verified" ] || [ "${errors:-1}" != "0" ]; then
    grep -E '^(error|warning: unused)|^ *--> ' "$log" | head -40
    fail "$name$note: Verus did not report 0 errors (exit code $rc; full log follows)"
    cat "$log"
  fi
}

sec_verus() {
  use_pinned_verus
  section "Verus ($VERUS_PINNED_VERSION), 64-bit words ($W64_TARGET)"
  if ! command -v jq > /dev/null; then
    fail "Verus: jq is not installed (it reads Verus' JSON output)"
    return
  fi
  local c args
  if ! VERUS="$(pinned_verus "$W64_TARGET")"; then
    fail "64-bit words: cannot set up Verus for $W64_TARGET (verified/tools/verus_target.sh)"
    return
  fi
  for c in "${CRATES[@]}"; do
    verify_crate 64 "$c"
  done
  # Verus' own detector, for the audit's cross-check. Exits non-zero whenever
  # the crate has any escape hatch; only the reported locations matter.
  # The core imports the spec's metadata written above.
  for c in "${CRATES[@]}"; do
    read -r -a args <<< "$(crate_args check "$c" "$LOGS/w64")"
    (cd "$(crate_dir "$c")" && "$VERUS" --crate-type=lib --target "$W64_TARGET" "${args[@]}" src/lib.rs --no-cheating --no-verify) \
      > "$LOGS/$c.nocheat.log" 2>&1
    # Any other error means the run stopped early and reported too little.
    if grep -E '^error' "$LOGS/$c.nocheat.log" | grep -v -e '--no-cheating' -e 'aborting due to' | grep -q .; then
      grep -E '^error' "$LOGS/$c.nocheat.log" | head -10
      fail "$c: the verus --no-cheating run failed for another reason (log: $LOGS/$c.nocheat.log)"
    fi
  done
}

# The same crates for 32-bit words: Verus with `--target
# i686-unknown-linux-gnu` and its vstd built for that target, so that
# `usize` is 32 bits wide in every proof (the core's `global size_of usize`
# is per target_pointer_width; the crates' code is the same except for the
# cfg'd constants of layout.rs). This is the proof for the 32-bit host and
# the riscv32 devices.
sec_verus32() {
  use_pinned_verus
  section "Verus ($VERUS_PINNED_VERSION), 32-bit words ($WORD32_TARGET)"
  if ! command -v jq > /dev/null; then
    fail "Verus: jq is not installed (it reads Verus' JSON output)"
    return
  fi
  local c
  if VERUS="$(pinned_verus "$WORD32_TARGET")"; then
    for c in "${CRATES[@]}"; do
      verify_crate 32 "$c"
    done
  else
    fail "32-bit words: cannot set up Verus for $WORD32_TARGET (verified/tools/verus_target.sh; rustup target add $WORD32_TARGET)"
  fi
}

# The core as Cargo builds it: `cargo verus verify` on verified/core (the
# command of the ctest verified_core_verify, verified/CMakeLists.txt, which
# the gate's host ctest leaves out as this section's duplicate). It differs
# from section verus in what Cargo decides: the core's default features
# (`checked-loop`, `layout-tables`; no `preempt-a-lot`: the configuration
# of release host builds, verified only here), crate metadata and rustc
# flags, and vstd is Cargo's dependency, built from the crates.io sources
# with `alloc` and verified (once per target directory: vstd is pinned).
# The spec and the core are verified again in every run (their cached
# results are removed first), so that their JSON output is complete.
sec_verus_cargo() {
  section "Verus via Cargo (cargo verus verify on verified/core)"
  # The pinned release's cargo-verus (first on the PATH), never another.
  if ! use_pinned_verus; then
    fail "Verus via Cargo: the pinned Verus cannot be located (verified/tools/verus_pinned.sh, see above)"
    return
  fi
  if [ "$(command -v cargo-verus)" != "$VERUS_PINNED_DIR/cargo-verus" ]; then
    fail "Verus via Cargo: cargo-verus is $(command -v cargo-verus), not the pinned $VERUS_PINNED_DIR/cargo-verus"
    return
  fi
  echo "cargo-verus: $VERUS_PINNED_DIR/cargo-verus (Verus $VERUS_PINNED_VERSION)"
  if ! command -v jq > /dev/null; then
    fail "Verus: jq is not installed (it reads Verus' JSON output)"
    return
  fi
  local target_dir="$REPO/build/verus-cargo" json="$LOGS/cargo.json" log="$LOGS/cargo.log"
  mkdir -p "$REPO/build"
  local start end rc
  start=$(date +%s.%N)
  (
    flock 9
    cd "$VERIFIED/core" || exit 1
    # (Cargo cleans only a target directory it created.)
    if [ -f "$target_dir/CACHEDIR.TAG" ]; then
      cargo clean --manifest-path Cargo.toml --target-dir "$target_dir" -p toit_spec -p toit_verified_core || exit 1
    fi
    cargo verus verify --manifest-path Cargo.toml --target-dir "$target_dir" -- --output-json --time-expanded
  ) 9> "$target_dir.lock" > "$json" 2> "$log"
  rc=$?
  end=$(date +%s.%N)
  local wall crate line verified errors total smt
  wall=$(awk -v s="$start" -v e="$end" 'BEGIN { printf "%.1f", e - s }')
  # One JSON object per verified crate, in build order.
  jq -r 'select(.["verification-results"]) | "\(.["verification-results"].verified) \(.["verification-results"].errors) \(.["times-ms"].total) \(.["times-ms"].smt["smt-run"]) \([.["times-ms"].smt["smt-run-module-times"][]?["function-breakdown"][]?.function | split("::")[0]] | unique | join(","))"' \
    "$json" 2> /dev/null > "$LOGS/cargo.counts"
  while read -r verified errors total smt crate; do
    printf '%-18s %5s verified, %s errors; verus total %s ms (SMT %s ms)\n' "${crate:-?}" "$verified" "$errors" "$total" "$smt"
  done < "$LOGS/cargo.counts"
  echo "wall $wall s"
  local ok=1
  [ "$rc" -eq 0 ] || ok=0
  for crate in toit_spec toit_verified_core; do
    line=$(awk -v c="$crate" '$5 ~ "(^|,)" c "(,|$)"' "$LOGS/cargo.counts")
    if [ -z "$line" ] || [ "$(echo "$line" | awk '{print $2}')" != 0 ]; then ok=0; fi
  done
  awk '$2 != 0 {exit 1}' "$LOGS/cargo.counts" || ok=0
  if [ $ok != 1 ]; then
    grep -E '^(error|warning: unused)|^ *--> ' "$log" | head -40
    fail "Verus via Cargo: not every crate reported 0 errors (exit code $rc; full log follows)"
    cat "$log"
  fi
}

# The proved collector (verified/gc), both widths, with the spec and the
# core imported (verified/gc/check.sh sections verus, verus32; its JSON
# output here, for section rlimit-margin).
sec_verus_gc() {
  section "Verus on the collector (verified/gc/check.sh --only verus,verus32)"
  # (gc/check.sh locates the pinned Verus itself, through verus_target.sh.)
  if ! "$VERIFIED/gc/check.sh" --only verus,verus32 --json-dir "$LOGS" > "$LOGS/gc-verus.log" 2>&1; then
    cat "$LOGS/gc-verus.log"
    fail "Verus on the collector (verified/gc/check.sh)"
  else
    grep -E '^gc' "$LOGS/gc-verus.log"
  fi
}

# The resource margin of every proof (verified/tools/rlimit_margin.sh,
# verified/RLIMIT.toml): from the JSON output of the four Verus sections
# (no second verification), every verified function of the spec, the core
# and the collector must stay at or under the threshold share of its
# rlimit in each invocation, unless the allow-list admits it. Prints the
# top 10 (rlimit-evidence.txt in the log directory: the gate prints it).
sec_rlimit_margin() {
  section "Resource margin of the proofs (verified/tools/rlimit_margin.sh, verified/RLIMIT.toml)"
  local invs=() c f
  for c in "${CRATES[@]}"; do
    case "$c" in spec) f=toit_spec ;; *) f=toit_verified_core ;; esac
    invs+=("$c-64=$LOGS/$c.json:$f" "$c-32=$LOGS/$c.word32.json:$f")
  done
  invs+=("cargo=$LOGS/cargo.json:toit_spec,toit_verified_core" "gc-64=$LOGS/gc.json:lib" "gc-32=$LOGS/gc.word32.json:lib")
  # The collector's EXPERIMENTAL device configuration (verified/gc/check.sh's
  # DEVICE_FEATURES), when that section wrote it.
  [ -f "$LOGS/gc-dev.json" ] && invs+=("gc-dev-64=$LOGS/gc-dev.json:lib")
  [ -f "$LOGS/gc-dev.word32.json" ] && invs+=("gc-dev-32=$LOGS/gc-dev.word32.json:lib")
  if ! "$VERIFIED/tools/rlimit_margin.sh" --tsv "$LOGS/rlimit.tsv" --evidence "$LOGS/rlimit-evidence.txt" "${invs[@]}"; then
    fail "resource margin: a proof is too close to its rlimit, or the margin cannot be computed (see above)"
  fi
}

# The tools in verified/tools are Toit programs: they need a toit executable
# (the build's SDK, else one on the PATH) and the packages of the
# verified/tools project (installed by `make download-packages`, or here).
TOIT_BIN="$BUILD_DIR/sdk/bin/toit"
[ -x "$TOIT_BIN" ] || TOIT_BIN="$(command -v toit || true)"
tools_ready() {
  if [ -z "$TOIT_BIN" ]; then
    echo "no toit executable: run 'make sdk' or put toit on the PATH"
    return 1
  fi
  # One installation at a time (sections running in parallel).
  mkdir -p "$REPO/build"
  (
    flock 9
    if [ ! -f "$VERIFIED/tools/.packages/contents.json" ] \
        || [ "$VERIFIED/tools/package.lock" -nt "$VERIFIED/tools/.packages/contents.json" ]; then
      "$TOIT_BIN" pkg install --project-root "$VERIFIED/tools" || exit 1
    fi
  ) 9> "$REPO/build/.verified-tools.lock"
}

sec_audit() {
  section "Escape-hatch audit"
  # The cross-check with Verus' detector: the `verus --no-cheating` logs
  # section `verus` wrote (core-split's under the crate name `core` too).
  # Required whenever the pinned Verus is available here.
  local args=("${AUDIT_ARGS[@]}") c
  if use_pinned_verus; then
    for c in "${CRATES[@]}"; do
      if [ ! -f "$LOGS/$c.nocheat.log" ]; then
        fail "escape-hatch audit: no verus --no-cheating log of $c in $LOGS (run section verus first, with the same --logs)"
        return
      fi
      args+=(--verus-no-cheating-log "${c%-split}=$LOGS/$c.nocheat.log")
    done
  else
    echo "note: no pinned Verus here: no cross-check with verus --no-cheating"
  fi
  if ! tools_ready; then
    fail "escape-hatch audit: cannot run verified/tools/trust_audit.toit"
  elif ! "$TOIT_BIN" run "$VERIFIED/tools/trust_audit.toit" -- --root "$VERIFIED" "${args[@]}"; then
    fail "escape-hatch audit (see above)"
  fi
}

sec_contracts() {
  section "Leaf contracts, Verus and VeriFast (verified/CONTRACTS.toml)"
  if ! tools_ready; then
    fail "contract table: cannot run verified/tools/contract_check.toit"
  elif ! "$TOIT_BIN" run "$VERIFIED/tools/contract_check.toit" -- --root "$VERIFIED"; then
    fail "contract table: a Verus or VeriFast contract differs from verified/CONTRACTS.toml (see above)"
  fi
}

# The items that could change the heap view or write memory outside Verus'
# permissions (verified/gc/REFINE.md 8.11: `Heap`'s fields private to
# view.rs; view.rs's items with `mut`, `unsafe`, a by-value `Heap`, a
# `Heap { .. }` or an item macro, and the crate's escape hatches, exactly
# verified/core/heap-writers.txt with their kinds; the memory's types named
# nowhere else). Its self-test (each violation planted in a copy, the
# review's eight writers among them) runs with --tests.
sec_heap_writers() {
  section "Heap view writers (verified/tools/heap_writers_check.sh, verified/core/heap-writers.txt)"
  if ! "$VERIFIED/tools/heap_writers_check.sh" --root "$REPO"; then
    fail "heap writers: a function may write the heap view's memory that verified/core/heap-writers.txt does not list, or the list is stale (see above)"
  fi
}

sec_heap_writers_self_test() {
  section "Heap view writers check self-test (verified/tools/heap_writers_check.sh --self-test)"
  if ! "$VERIFIED/tools/heap_writers_check.sh" --self-test; then
    fail "heap writers check self-test"
  fi
}

# The contracts quoted in verified/core/TRUSTED.md (an in-force trusted
# text) against the code, whitespace-normalised; the required quotes of
# verified/core/trusted-quotes.txt; every difference listed, with the
# proposal that clears it, in verified/core/TRUSTED-PENDING.txt (printed),
# no stale entry. Its self-test (planted drifts, removed and stale entries)
# runs with --tests.
sec_trusted_quotes() {
  section "Contracts quoted in verified/core/TRUSTED.md (verified/tools/trusted_quotes_check.sh)"
  if ! "$VERIFIED/tools/trusted_quotes_check.sh" --root "$REPO"; then
    fail "trusted quotes: a contract quoted in verified/core/TRUSTED.md differs from the code and verified/core/TRUSTED-PENDING.txt does not list it, an entry there is stale, or a pinned Rust or C++ body changed (see above)"
  fi
}

# The trusted stores' memory frame, executed: verified/core/tests/store_frame.rs
# runs the bodies of `Heap::set_word` and `Heap::set_byte` (plain Rust, on
# a simulated heap, card table and external buffer) and checks that exactly
# the memory their trusted contracts name changes; 64-bit words (the host)
# and 32-bit words (i686). Then the heap-writers check against each build's
# dep-info (rustc's list of the files it read for the crate).
sec_core_store_test() {
  section "Trusted stores' memory frame, executed (verified/core/tests/store_frame.rs, 64 and 32 bits)"
  local t log
  for t in host "$WORD32_TARGET"; do
    log="$LOGS/core-store-test.$t.log"
    if (cd "$VERIFIED/core" && cargo test --offline --quiet --test store_frame \
          --target-dir "$REPO/build/core-store-test" ${t:+$( [ "$t" != host ] && echo --target "$t")} > "$log" 2>&1); then
      echo "$t: $(grep -E '^test result' "$log" | head -1)"
    else
      tail -40 "$log"
      fail "trusted stores' memory frame test ($t)"
    fi
    # The heap-writers check against rustc's dep-info of this build of the
    # core: every file the compiler read for the crate is one it scanned.
    local dir="$REPO/build/core-store-test/debug/deps" dep
    [ "$t" != host ] && dir="$REPO/build/core-store-test/$t/debug/deps"
    dep="$(ls -t "$dir"/toit_verified_core-*.d 2>/dev/null | head -1)"
    if [ -z "$dep" ]; then
      fail "heap-writers against the dep-info ($t): no toit_verified_core-*.d in $dir"
    elif ! "$VERIFIED/tools/heap_writers_check.sh" --root "$REPO" --dep-info "$dep" > "$LOGS/core-store-test.$t.dep-info.log" 2>&1; then
      grep -A20 '^FAIL' "$LOGS/core-store-test.$t.dep-info.log" | head -40
      fail "heap-writers against the dep-info ($t): see above"
    else
      echo "$t: $(grep '^ok (7): the ' "$LOGS/core-store-test.$t.dep-info.log")"
    fi
  done
}

sec_trusted_quotes_self_test() {
  section "Trusted quotes check self-test (verified/tools/trusted_quotes_check.sh --self-test)"
  if ! "$VERIFIED/tools/trusted_quotes_check.sh" --self-test; then
    fail "trusted quotes check self-test"
  fi
}

sec_layout_table() {
  section "Layout facts, Verus and VeriFast (verified/LAYOUT.toml)"
  # Against layout.rs here; against the C++ and the VeriFast model by the
  # generated static assertions, compiled in the VeriFast section.
  if ! tools_ready; then
    fail "layout table: cannot run verified/tools/layout_table.toit"
  elif ! "$TOIT_BIN" run "$VERIFIED/tools/layout_table.toit" -- --check --root "$VERIFIED"; then
    fail "layout table: verified/LAYOUT.toml differs from layout.rs or its generated checks (see above)"
  fi
}

# The tools whose versions the repository records are there and report
# those versions (verified/tools/pinned_tools_check.sh: Verus and CaDiCaL
# through their pins, ESBMC, CBMC and VeriFast of the tools directory). The
# first section: when it fails, check.sh runs no other (gate.sh: no other
# part starts), instead of failing hours later on the section that needs
# the tool.
sec_pinned_tools() {
  section "Pinned tools (verified/tools/pinned_tools_check.sh)"
  if ! "$VERIFIED/tools/pinned_tools_check.sh"; then
    fail "pinned tools: a tool is missing or reports another version than the recorded one (see the FAIL lines)"
  fi
}

# The verifier's primitive table (verified/spec/src/v2/prim_arity.rs) is
# the generator's output for src/primitive.h, byte for byte
# (verified/tools/prim_arity_check.sh; regenerate with
# verified/tools/gen_prim_arity.toit). Its self-test (a changed arity, a
# renamed primitive, an appended module, a hand edit) runs with --tests.
sec_prim_arity() {
  section "Primitive table up to date (verified/tools/prim_arity_check.sh)"
  if ! tools_ready; then
    fail "primitive table: cannot run verified/tools/gen_prim_arity.toit"
  elif ! TOIT="$TOIT_BIN" "$VERIFIED/tools/prim_arity_check.sh"; then
    fail "primitive table: verified/spec/src/v2/prim_arity.rs is stale (see above)"
  fi
}

sec_prim_arity_self_test() {
  section "Primitive table check self-test (verified/tools/prim_arity_check.sh --self-test)"
  if ! tools_ready; then
    fail "primitive table self-test: cannot run verified/tools/gen_prim_arity.toit"
  elif ! TOIT="$TOIT_BIN" "$VERIFIED/tools/prim_arity_check.sh" --self-test; then
    fail "primitive table check self-test"
  fi
}

sec_no_python() {
  section "No Python in the repository (verified/tools/no_python_check.sh)"
  # The tooling is Toit, shell, CMake, or Rust inside verified/. Its self-test
  # (a tracked .py or .pyc, scripts that call python) runs with --tests.
  if ! "$VERIFIED/tools/no_python_check.sh" "$REPO"; then
    fail "Python in the repository (see above)"
  fi
}

# The in-force texts (verified/tools/in-force-texts.txt) name no removed
# function, job, option, knob, mode or harness (verified/tools/stale-names.txt)
# except next to a marker that says it is gone or in a part marked
# historical, and claim no proof by an exec entry point of verified/gc that
# nothing calls; every such name removed since the recorded base
# (verified/tools/stale-names.base, advanced by the integrator when a round
# is accepted) is listed. If the base cannot be resolved (a shallow clone) or
# is not an ancestor of HEAD, the section fails; it never skips. The texts
# take a few seconds; the jobs come from run.sh --list on an export of the
# base and of HEAD, about two minutes each, cached per commit id
# (STALE_NAMES_CACHE, default ~/.cache/toit-stale-names). It sees names and
# words, not meanings: it does not replace the review of a "proved"
# sentence. Its self-test (the reviewers' defeats, the pending marks, the
# recorded base, an unlisted removal of each kind, ...) runs with --tests.
sec_stale_names() {
  section "Stale names in the in-force texts (verified/tools/stale_name_check.sh)"
  if ! "$VERIFIED/tools/stale_name_check.sh" "$REPO"; then
    fail "stale names or proof claims about uncalled code in the in-force texts (see above)"
  fi
  if ! "$VERIFIED/tools/stale_name_check.sh" --recorded "$REPO"; then
    fail "names removed since the recorded base (verified/tools/stale-names.base) are not in verified/tools/stale-names.txt, or the base cannot be used (see above)"
  fi
}

# The heap quota's counters are written only by the functions the table
# lists, and the functions between them and the heap jobs' steps are called
# only from the listed functions (Clang's AST of every VM unit, host and
# esp32; docs/sandbox-guarantee.md 1.2, H-GC). Its self-test (planted
# writes, calls, an address taken, a stale line) runs with --tests.
sec_counter_access() {
  section "Heap quota counter access (verified/cxx/annotated/counter-access-check.sh)"
  local r
  "$VERIFIED/cxx/annotated/counter-access-check.sh"
  r=$?
  if [ "$r" = 3 ]; then
    skip "counter access: clang-query not found"
  elif [ "$r" != 0 ]; then
    fail "counter access: a heap quota counter is accessed where verified/cxx/annotated/counter-access.txt does not list it (see above)"
  fi
}

sec_counter_access_self_test() {
  section "Counter access check self-test (verified/cxx/annotated/counter-access-check.sh --self-test)"
  local r
  "$VERIFIED/cxx/annotated/counter-access-check.sh" --self-test
  r=$?
  if [ "$r" = 3 ]; then
    skip "counter access self-test: clang-query not found"
  elif [ "$r" != 0 ]; then
    fail "counter access check self-test"
  fi
}

# The writers of the words an object's size depends on (header, array, byte
# array and string length, stack length and top, one-word fillers) are
# the functions the table lists, each with why it cannot change the size of
# an old object in place, or that it is the debug exception of T1's E6 (ii)
# (verified/gc/GENERATIONAL.md section 9; the engine of counter-access).
# Its self-test (planted writers of each kind, a stale line) runs with
# --tests.
sec_size_writers() {
  section "Writers of size words (verified/cxx/annotated/size-writer-check.sh)"
  local r
  "$VERIFIED/cxx/annotated/size-writer-check.sh"
  r=$?
  if [ "$r" = 3 ]; then
    skip "size writers: clang-query not found"
  elif [ "$r" != 0 ]; then
    fail "size writers: a header, length, top or filler word is written where verified/cxx/annotated/size-writers.txt does not list it (see above)"
  fi
}

sec_size_writers_self_test() {
  section "Size writer check self-test (verified/cxx/annotated/size-writer-check.sh --self-test)"
  local r
  "$VERIFIED/cxx/annotated/size-writer-check.sh" --self-test
  r=$?
  if [ "$r" = 3 ]; then
    skip "size writer self-test: clang-query not found"
  elif [ "$r" != 0 ]; then
    fail "size writer check self-test"
  fi
}

# The search for contradictory assumed contracts finds the two planted ones
# (the full sweep, about 25 minutes, is run by hand when an assumed contract
# changes: verified/cxx/annotated/README.md, "The contract sweep").
sec_contract_sweep_self_test() {
  section "Contract sweep self-test (verified/cxx/annotated/contract-sweep.sh --self-test)"
  if ! "$VERIFIED/cxx/annotated/contract-sweep.sh" --self-test; then
    fail "contract sweep self-test"
  fi
}

sec_mc_verdict_self_test() {
  section "Model-checker mutant verdict self-test (verified/cxx/annotated/mc-verdict-self-test.sh)"
  local r
  "$VERIFIED/cxx/annotated/mc-verdict-self-test.sh"
  r=$?
  if [ "$r" = 3 ]; then
    skip "mutant verdict self-test: ESBMC not installed (verified/cxx/install-tools.sh esbmc)"
  elif [ "$r" != 0 ]; then
    fail "mutant verdict self-test (a mutant's kill depends on which counterexample ESBMC prints first, or a recheck drops a check it must keep)"
  fi
}

sec_reached_undefined_self_test() {
  section "Lost-body defence self-test (verified/cxx/annotated/reached-undefined.sh --self-test)"
  # A job that calls reached_undefined fails when ESBMC reaches a function
  # without a body that it does not name: with a function under test planted
  # away, by a warning that names only its parameter's class.
  if ! bash -c 'source "$1/cxx/env.sh" && [ -x "$ESBMC" ]' _ "$VERIFIED"; then
    skip "lost-body defence self-test: ESBMC not installed (verified/cxx/install-tools.sh esbmc)"
  elif ! "$VERIFIED/cxx/annotated/reached-undefined.sh" --self-test; then
    fail "lost-body defence self-test (a job would accept a function under test that lost its body)"
  fi
}

sec_spawner_self_test() {
  section "Job spawner self-test (verified/cxx/annotated/spawner-self-test.sh)"
  # Planted jobs through run.sh's spawner: a job's result is its own
  # record, also when `wait` no longer knows its PID; a job without a
  # record or a selected check without a verdict line fails by name.
  if ! "$VERIFIED/cxx/annotated/spawner-self-test.sh"; then
    fail "job spawner self-test (a job's result taken from a forgotten PID, or a lost verdict not reported)"
  fi
}

sec_pool_self_test() {
  section "Model-checker memory pool self-test (verified/cxx/annotated/pool-self-test.sh)"
  # Planted jobs in a pool of their own: a slow job within the slow floor
  # starts while fast jobs wait, fast jobs leave it room, the budget holds,
  # no circular wait, stale lines do not count.
  if ! "$VERIFIED/cxx/annotated/pool-self-test.sh"; then
    fail "memory pool self-test (a slow job starved by waiting fast jobs, the budget exceeded, a deadlock, or a stale line counted)"
  fi
}

sec_epoch() {
  section "Verification epoch (verified/verification-epoch.cmake)"
  # The epoch of install-time verdicts is computed from the sources of the
  # checks; a change of it (every installed untrusted container then needs a
  # reinstall after the firmware update) must be recorded in the change that
  # causes it.
  if ! cmake -DMODE=check -P "$VERIFIED/verification-epoch.cmake"; then
    fail "verification epoch: an input of the install-time checks changed (see above)"
  fi
}

sec_ieee() {
  section "IEEE binary64 specification checks"
  # The Z3 of the pinned Verus release (the one its proofs use), else
  # VERUS_Z3_PATH or a z3 on the PATH.
  local z3_bin query result
  if use_pinned_verus; then
    z3_bin="$VERUS_PINNED_DIR/z3"
  else
    z3_bin="${VERUS_Z3_PATH:-$(command -v z3)}"
  fi
  echo "Z3: $z3_bin ($("$z3_bin" --version 2> /dev/null))"
  for query in "$VERIFIED"/spec/tests/binary64-*.smt2; do
    if result=$("$z3_bin" "$query") && [ "$result" = unsat ]; then
      echo "$(basename "$query") passed"
    else
      fail "IEEE check $query with Z3 ($z3_bin): $result"
    fi
  done
}

sec_audit_test() {
  section "Escape-hatch audit regression test (verified/tools/tests/trust_audit_test.sh)"
  if ! tools_ready || ! TOIT="$TOIT_BIN" "$VERIFIED/tools/tests/trust_audit_test.sh"; then
    fail "escape-hatch audit regression test"
  fi
}

sec_rlimit_margin_self_test() {
  section "Resource-margin check self-test (verified/tools/rlimit_margin.sh --self-test)"
  # A scratch crate with a deliberately expensive lemma at about 75 % of
  # its limit (it verifies; the check must fail on it, pass once it is
  # allowed), a lowered threshold, and synthetic outputs for the other
  # verdicts.
  if ! "$VERIFIED/tools/rlimit_margin.sh" --self-test; then
    fail "resource-margin check self-test"
  fi
}

# The locator of the pinned Verus (verified/tools/verus_pinned.sh): a verus
# of another version first on the PATH, a TOIT_VERUS_DIR of another
# version, an archive whose SHA-256 differs from the pin, an empty cache
# offline without an archive, a fake archive unpacked once by two
# concurrent runs (temporary caches; the shared cache is only read).
sec_verus_pin_self_test() {
  section "Verus pin self-test (verified/tools/verus_pinned.sh --self-test)"
  if ! "$VERIFIED/tools/verus_pinned.sh" --self-test; then
    fail "Verus pin self-test (another Verus than the pinned one would be used, or an archive used unchecked)"
  fi
}

# The locator of the pinned CaDiCaL (verified/tools/cadical_pinned.sh), as
# Verus' above: a cadical of another version first on the PATH or in
# TOIT_CADICAL_DIR, an archive whose SHA-256 differs from the pin, an empty
# cache offline, a fake source archive built once by two concurrent runs, a
# build that reports another version (temporary caches; the shared cache is
# only read).
sec_cadical_pin_self_test() {
  section "CaDiCaL pin self-test (verified/tools/cadical_pinned.sh --self-test)"
  if ! "$VERIFIED/tools/cadical_pinned.sh" --self-test; then
    fail "CaDiCaL pin self-test (another solver than the pinned one would be used, or an archive used unchecked)"
  fi
}

# The environment check on fake tools: every tool at its recorded version
# passes; another ESBMC, VeriFast, CaDiCaL or Verus and a missing CBMC fail,
# each named.
sec_pinned_tools_self_test() {
  section "Pinned tools check self-test (verified/tools/pinned_tools_check.sh --self-test)"
  if ! "$VERIFIED/tools/pinned_tools_check.sh" --self-test; then
    fail "pinned tools check self-test (a missing tool or another version would not stop the gate)"
  fi
}

sec_proof_stress_self_test() {
  section "Proof stress run self-test (verified/tools/proof_stress.sh --self-test)"
  # A scratch lemma given a limit between the least and the most it uses
  # under four seeds: the run must report it as failing in some variants.
  if ! "$VERIFIED/tools/proof_stress.sh" --self-test; then
    fail "proof stress run self-test"
  fi
}

# Opt-in (--only proof-stress; not part of the gate: most of an hour): the
# top-level theorems of THEOREMS.txt and the 20 functions closest to their
# rlimit, re-verified under Z3 seeds 0-2 and three crate names
# (verified/tools/proof_stress.sh; PROOF_STRESS_SEEDS, PROOF_STRESS_NAMES,
# PROOF_STRESS_PARALLEL override). With --logs of a run that did
# rlimit-margin its table chooses the 20; else the tool runs the Verus
# sections itself first. Run it before the integration branch advances over
# core or collector proof changes, and at least weekly.
sec_proof_stress() {
  section "The proofs under other seeds and crate names (verified/tools/proof_stress.sh)"
  local args=(--out "$LOGS/proof-stress")
  [ -f "$LOGS/rlimit.tsv" ] && args+=(--tsv "$LOGS/rlimit.tsv")
  [ -n "${PROOF_STRESS_SEEDS:-}" ] && args+=(--seeds "$PROOF_STRESS_SEEDS")
  [ -n "${PROOF_STRESS_NAMES:-}" ] && args+=(--names "$PROOF_STRESS_NAMES")
  [ -n "${PROOF_STRESS_PARALLEL:-}" ] && args+=(--parallel "$PROOF_STRESS_PARALLEL")
  if ! "$VERIFIED/tools/proof_stress.sh" "${args[@]}"; then
    fail "proof stress run: a chosen function failed under some seed or name (see above)"
  fi
}

sec_stale_names_self_test() {
  section "Stale-name check self-test (verified/tools/stale_name_check.sh --self-test)"
  if ! "$VERIFIED/tools/stale_name_check.sh" --self-test; then
    fail "stale-name check self-test"
  fi
}

# The primitives the system process runs for others mark a failed allocation
# as recoverable first (verified/tools/recoverable_marks_check.sh,
# recoverable-marks.txt; docs/sandbox-policy.md, the table of requests).
# Awk over src/; no build. Its self-test (a late mark, a missing one, a
# commented one, an unlisted one) runs with --tests.
sec_recoverable_marks() {
  section "Recoverable marks of the system process's requests (verified/tools/recoverable_marks_check.sh)"
  if ! "$VERIFIED/tools/recoverable_marks_check.sh" "$REPO"; then
    fail "a listed primitive does not mark a failed allocation as recoverable first, or an unlisted mark (see above)"
  fi
}

sec_recoverable_marks_self_test() {
  section "Recoverable-marks check self-test (verified/tools/recoverable_marks_check.sh --self-test)"
  if ! "$VERIFIED/tools/recoverable_marks_check.sh" --self-test; then
    fail "recoverable-marks check self-test"
  fi
}

sec_no_python_self_test() {
  section "No-Python check self-test (verified/tools/no_python_check.sh --self-test)"
  if ! "$VERIFIED/tools/no_python_check.sh" --self-test; then
    fail "no-Python check self-test"
  fi
}

# The check that runs after every link of a classic-ESP32 firmware that pins
# its hot flash code (an entry of hot_flash_functions.txt that places
# nothing fails the build; unpinned callees are reported), on planted
# inputs, and the generator of its linker script and entry list (tags,
# optional entries).
sec_hot_flash_self_test() {
  section "Hot flash list check self-test (toolchains/idf/components/toit/hot_flash_check.sh --self-test)"
  if ! bash "$REPO/toolchains/idf/components/toit/hot_flash_check.sh" --self-test; then
    fail "hot flash list check self-test"
  fi
}

# The check device_firmware.sh runs after each firmware it builds (the
# requested sdkconfig lines survived the configuration step; the image has
# the code the configuration's name promises: verified core, verifier,
# collector), on planted symbol tables and configurations; no build.
sec_firmware_config_self_test() {
  section "Firmware configuration check self-test (verified/tools/firmware_config_check.sh --self-test)"
  if ! "$VERIFIED/tools/firmware_config_check.sh" --self-test; then
    fail "firmware configuration check self-test (a firmware that is not what its name promises would pass)"
  fi
}

sec_ctest_accept_self_test() {
  section "ctest accept self-test (verified/tools/ctest_accept.sh --self-test)"
  if ! "$VERIFIED/tools/ctest_accept.sh" --self-test; then
    fail "ctest accept self-test (the gate's decision on failed ctest tests is wrong)"
  fi
}

sec_epoch_self_test() {
  section "Verification-epoch gate self-test (verified/tools/verification-epoch-self-test.cmake)"
  # The include closure of the epoch's C++ inputs (the host build's flags,
  # as the renderings see the code), for the coverage audit.
  local closure="$LOGS/epoch-include-closure.txt" args=() f
  if command -v clang++ > /dev/null; then
    # shellcheck disable=SC1091
    source "$VERIFIED/cxx/annotated/env.sh" > /dev/null 2>&1
    vm_cxx_flags "$REPO"
    : > "$closure.raw"
    while read -r f; do
      clang++ -M -MT x "${VM_CXX_FLAGS[@]}" -DTOIT_VERIFICATION_EPOCH=0 "$REPO/$f" >> "$closure.raw" 2> "$LOGS/epoch-closure.err" \
        || { cat "$LOGS/epoch-closure.err"; fail "epoch coverage: clang++ -M $f"; }
    done < <(cmake -DMODE=print -P "$VERIFIED/verification-epoch.cmake" 2>&1 | sed -n 's/^  \(src\/.*\.cc\)$/\1/p')
    tr ' \\' '\n\n' < "$closure.raw" | grep -v '^$' | grep -v '^x:$' | while read -r f; do
      realpath -m --relative-to="$REPO" "$f"
    done | grep -E '^src/' | sort -u > "$closure"
    args=(-DINCLUDE_CLOSURE="$closure")
  fi
  cmake -DWORK="$LOGS/epoch-self-test" "${args[@]}" -P "$VERIFIED/tools/verification-epoch-self-test.cmake" \
    > "$LOGS/epoch-self-test.log" 2>&1
  local status=$?
  cat "$LOGS/epoch-self-test.log"
  if [ $status -ne 0 ]; then
    fail "verification-epoch gate self-test"
  elif grep -q '^SKIP' "$LOGS/epoch-self-test.log"; then
    skip "verification-epoch coverage audit: no clang++ for the include closure"
  fi
}

sec_layout_check() {
  section "Layout check"
  if [ -f "$BUILD_DIR/build.ninja" ]; then
    if build_locked ninja -C "$BUILD_DIR" toit_verified_core_layout_check > "$LOGS/layout.log" 2>&1 \
        && ctest --test-dir "$BUILD_DIR" -R '^verified_core_layout$' --output-on-failure; then
      echo "layout check passed"
    else
      tail -40 "$LOGS/layout.log"
      fail "layout check"
    fi
  else
    skip "no build in $BUILD_DIR (run tools/worktree-setup.sh or make sdk)"
  fi
}

# The layout check on the device configurations, without hardware
# (verified/tools/device_layout_check.sh): for the classic ESP32, the
# ESP32-S3 and the ESP32-C6, the core's table of constants, FFI struct
# layouts, opcodes and primitive arities as the device's Rust toolchain
# builds it against the C++ as the firmware's GCC and flags compile it
# (verified/layout_probe.cc), LAYOUT.toml's 32-bit values, and the
# static assertions of LAYOUT.toml (model/layout.gen.constants.cc).
sec_layout_device() {
  section "Layout check on the device configurations (device_layout_check.sh)"
  local check="$VERIFIED/tools/device_layout_check.sh"
  if ! "$check" --self-test > "$LOGS/layout-device-self-test.log" 2>&1; then
    cat "$LOGS/layout-device-self-test.log"
    fail "device layout check: self-test (the comparison misses a planted difference)"
  fi
  "$check" --out "$REPO/build/device-layout" > "$LOGS/layout-device.log" 2>&1
  local status=$?
  grep -E '^(ok|FAIL|SKIP|note|---|device layout)' "$LOGS/layout-device.log"
  case $status in
    0) ;;
    3) SECTION_SKIPPED=1 ;;
    *) fail "device layout check (see above and $LOGS/layout-device.log)" ;;
  esac
}

# The matrix run's evidence (run.sh writes it into its work directory):
# copied into the log directory (the gate's: tools/gate-commit.sh prints
# it) and its counts printed. TIER, DESTINATION.
cxx_evidence() {
  local work
  work="$(bash -c 'source "$1" > /dev/null 2>&1; echo "$ACXX_WORK"' _ "$VERIFIED/cxx/annotated/env.sh")"
  if [ -f "$work/logs/evidence-$1.txt" ] && [ "$work/logs/evidence-$1.txt" -nt "$LOGS/.cxx-$1-start" ]; then
    cp "$work/logs/evidence-$1.txt" "$2"
    grep -E "^(render|drift_|constants_|entries_|negative_|mutant|result)" "$2" | tr "\n" " " | fold -s -w 100
    echo
  else
    echo "no evidence file of this run ($work/logs/evidence-$1.txt)"
  fi
}

sec_cxx() {
  section "VeriFast proofs of the residual C++ (verified/cxx/annotated/run.sh)"
  # The renderings must match the sources (drift fails), the constants the
  # headers, and every proof and reverted-bug self-test its verdict. Skipped
  # (exit status 3) when VeriFast is not installed, or a check printed a
  # SKIP line (a tool it needs is missing).
  if ! tools_ready; then
    fail "VeriFast proofs: cannot run verified/tools/cxx_render.toit"
    return
  fi
  # run.sh's stderr stays on the terminal: a job that waits for
  # model-checker memory (or the run for another run of this checkout)
  # says so there while it waits.
  touch "$LOGS/.cxx-fast-start"
  TOIT="$TOIT_BIN" "$VERIFIED/cxx/annotated/run.sh" > "$LOGS/verifast.log"
  local vf_status=$?
  cxx_evidence fast "$LOGS/cxx-evidence.txt"
  if [ $vf_status -eq 3 ]; then
    grep '^SKIP' "$LOGS/verifast.log"
    SECTION_SKIPPED=1
  elif [ $vf_status -eq 4 ]; then
    grep '^NOVERDICT' "$LOGS/verifast.log" | head -40
    fail "VeriFast matrix of the residual C++: a model-checker job gave no verdict (out of time or memory)"
  elif [ $vf_status -ne 0 ]; then
    grep -v '^ok' "$LOGS/verifast.log" | head -40
    fail "VeriFast proofs of the residual C++ (a proof failed or a rendering drifted)"
  else
    echo "$(grep -c '^ok' "$LOGS/verifast.log") checks passed ($(tail -1 "$LOGS/verifast.log"))"
  fi
}

sec_cxx_device() {
  section "The proved C++ under the device configuration (verified/cxx/annotated/device-check.sh)"
  # Every rendered function's preprocessed tokens, host 32-bit against the
  # ESP32, ESP32-C6 and ESP32-S3 firmware configurations, the renderings'
  # constant checks and the ABI facts on the devices, against
  # device-differences.toml (an unlisted or a stale difference fails); the
  # model-checker jobs' device configuration and ABI on the ESP32, S3, C6
  # and EC618 (device-mc-check.sh, device-coverage.txt); the struct layouts
  # of the proved code in the proofs' i686 model, the ILP32-abi model and
  # on each device, and the rendered functions with unsigned char
  # (device-layout.txt); with its self-test. Skipped (exit status 3)
  # without ESP-IDF or its compilers.
  if ! tools_ready; then
    fail "device check: cannot run verified/tools/device_render_check.toit"
    return
  fi
  TOIT="$TOIT_BIN" "$VERIFIED/cxx/annotated/device-check.sh" --self-test > "$LOGS/cxx-device.log" 2>&1
  local status=$?
  if [ $status -eq 3 ]; then
    grep '^SKIP' "$LOGS/cxx-device.log"
    SECTION_SKIPPED=1
  elif [ $status -ne 0 ]; then
    grep -E '^(FAIL|self-test FAIL)' "$LOGS/cxx-device.log" | awk 'NR <= 40'
    fail "the proved C++ differs on a device from what device-differences.toml lists, or the check's self-test failed"
  else
    grep -E '^(ok|self-test ok)|^device check' "$LOGS/cxx-device.log"
  fi
}

sec_cxx_mc_callee() {
  section "No model-checker job calls a function that lost its body (verified/cxx/annotated/mc-callee-check.sh)"
  # The model checkers give a call of a function without a body an arbitrary
  # result, silently: every such function a job reaches must be in
  # mc-no-body.txt with its reason, and every job's input must compile; with
  # the self-test (a callee planted in an extracted function, a function the
  # harness only declares, a stale entry, ... fail).
  if ! tools_ready; then
    fail "lost-callee check: cannot list the jobs (no toit)"
    return
  fi
  TOIT="$TOIT_BIN" "$VERIFIED/cxx/annotated/mc-callee-check.sh" --self-test > "$LOGS/cxx-mc-callee.log" 2>&1
  if [ $? -ne 0 ]; then
    # (With the compiler's first lines of an input that does not compile; the
    # FAIL lines are sorted by name, so a count of all of them.)
    grep -E '^(FAIL|self-test FAIL|      clang: )' "$LOGS/cxx-mc-callee.log" | cut -c1-400 | awk 'NR <= 40'
    echo "($(grep -cE '^(FAIL|self-test FAIL)' "$LOGS/cxx-mc-callee.log") FAIL lines in all: $LOGS/cxx-mc-callee.log)"
    fail "a model-checker job reaches a function without a body that is not listed, or an input does not compile (or the check's self-test failed)"
  else
    grep -E '^ok' "$LOGS/cxx-mc-callee.log"
  fi
}

sec_cxx_mc_rows() {
  section "No model-checker row disappears (verified/cxx/annotated/mc-rows-check.sh, mc-rows.txt)"
  # Every row of the committed table must be listed, and every listed row must
  # be in the table; with the self-test (a lost row, a new one, a job whose
  # inputs cannot be prepared, ... are found).
  if ! tools_ready; then
    fail "row check: cannot list the jobs (no toit)"
    return
  fi
  TOIT="$TOIT_BIN" "$VERIFIED/cxx/annotated/mc-rows-check.sh" --self-test > "$LOGS/cxx-mc-rows.log" 2>&1
  if [ $? -ne 0 ]; then
    grep -E '^(FAIL|self-test FAIL)' "$LOGS/cxx-mc-rows.log" | cut -c1-400 | awk 'NR <= 40'
    fail "the model-checker rows are not those of mc-rows.txt, or a job cannot be prepared (or the check's self-test failed)"
  else
    grep -E '^ok' "$LOGS/cxx-mc-rows.log"
  fi
}

sec_cxx_slow() {
  section "The slow tier of the residual C++'s model-checker jobs (run.sh --slow)"
  # Hours; memory-capped jobs, see the README's slow-tier table.
  if ! tools_ready; then
    fail "slow tier: cannot run verified/tools/cxx_render.toit"
    return
  fi
  touch "$LOGS/.cxx-slow-start"
  TOIT="$TOIT_BIN" "$VERIFIED/cxx/annotated/run.sh" --slow > "$LOGS/slow.log"
  local slow_status=$?
  cxx_evidence slow "$LOGS/cxx-slow-evidence.txt"
  grep -v '^ok' "$LOGS/slow.log" | head -60
  if [ $slow_status -eq 4 ]; then
    fail "slow tier: no verdict for some jobs (out of time or memory; nothing refuted)"
  elif [ $slow_status -ne 0 ]; then
    fail "slow tier: a model-checker job failed"
  else
    echo "$(grep -c '^ok' "$LOGS/slow.log") slow-tier jobs passed"
  fi
}

sec_spec_tests() {
  section "Spec differential tests (verified/spec/tests/run_tests.sh)"
  if [ -x "$BUILD_DIR/sdk/bin/toit" ]; then
    if ! TOIT="$BUILD_DIR/sdk/bin/toit" "$VERIFIED/spec/tests/run_tests.sh"; then
      fail "verified/spec/tests/run_tests.sh"
    fi
  else
    skip "$BUILD_DIR/sdk/bin/toit missing (make sdk)"
  fi
}

sec_vmverify() {
  section "Verifier in the VM (verified/vmverify): unit tests, differential sample"
  if (cd "$VERIFIED/vmverify" && cargo test --release --quiet > "$LOGS/vmverify.log" 2>&1); then
    grep -E '^test result' "$LOGS/vmverify.log" | head -3
  else
    tail -40 "$LOGS/vmverify.log"
    fail "vmverify unit tests"
  fi
  if [ -x "$BUILD_DIR/sdk/bin/toit" ]; then
    # The full run (every suite program) is
    # `verified/tools/vmverify_differential.toit`; a sample keeps the gate
    # fast.
    if ! TOIT="$BUILD_DIR/sdk/bin/toit" "$BUILD_DIR/sdk/bin/toit" run \
        "$VERIFIED/tools/vmverify_differential.toit" -- \
        --filter tests/class-id-test --filter tests/lambda-test --filter tests/string-test.toit \
        --filter tests/exception-test --out "$LOGS/differential"; then
      fail "vmverify differential sample"
    fi
    # The fuzz reproducers: no verifier panic, rejections where required.
    if ! bash "$VERIFIED/vmverify/tests/findings.sh" "$BUILD_DIR/sdk/lib/toit/bin/toit.run" > "$LOGS/findings.log" 2>&1; then
      cat "$LOGS/findings.log"
      fail "vmverify fuzz findings"
    else
      tail -1 "$LOGS/findings.log"
    fi
  else
    skip "$BUILD_DIR/sdk/bin/toit missing (make sdk)"
  fi
}

sec_nopanic() {
  section "No panic paths in the device library (verified/vmverify/tests/nopanic_check.sh)"
  if command -v riscv32-esp-elf-gcc > /dev/null \
      || ls "$HOME"/.espressif/tools/riscv32-esp-elf/esp-1[0-9]*/riscv32-esp-elf/bin/riscv32-esp-elf-gcc > /dev/null 2>&1; then
    if ! "$VERIFIED/vmverify/tests/nopanic_check.sh" > "$LOGS/nopanic.log" 2>&1; then
      cat "$LOGS/nopanic.log"
      fail "device library links panic machinery (nopanic_check.sh)"
    else
      grep -E '^no panic paths' "$LOGS/nopanic.log"
    fi
  else
    skip "no riscv32-esp-elf-gcc (ESP-IDF toolchain)"
  fi
}

# EC618 (thumbv7m): the Rust target and the SDK-pinned GNU Arm GCC 2021.10
# (EC618_GCC_PATH, else xmake's gnu_rm 2021.10; as nopanic_check.sh and
# thumb_codegen_check.sh take it: never another arm-none-eabi-gcc).
ec618_tools() {
  rustup target list --installed 2> /dev/null | grep -q '^thumbv7m-none-eabi$' \
    && { [ -x "${EC618_GCC_PATH:-/nonexistent}/bin/arm-none-eabi-gcc" ] \
         || ls "$HOME"/.xmake/packages/g/gnu_rm/2021.10/*/bin/arm-none-eabi-gcc > /dev/null 2>&1; }
}

sec_ec618_nopanic() {
  section "EC618 (thumbv7m): no panic paths (nopanic_check.sh)"
  if ! ec618_tools; then
    skip "no thumbv7m-none-eabi Rust target or no GNU Arm GCC 2021.10 (EC618_GCC_PATH, ~/.xmake/packages/g/gnu_rm/2021.10)"
  elif ! NOPANIC_ARCH=arm "$VERIFIED/vmverify/tests/nopanic_check.sh" > "$LOGS/nopanic-arm.log" 2>&1; then
    cat "$LOGS/nopanic-arm.log"
    fail "device library links panic machinery on thumbv7m (nopanic_check.sh)"
  else
    grep -E '^no panic paths' "$LOGS/nopanic-arm.log"
  fi
}

sec_ec618_codegen() {
  section "EC618 (thumbv7m): code generation (thumb_codegen_check.sh)"
  if ! ec618_tools; then
    skip "no thumbv7m-none-eabi Rust target or no GNU Arm GCC 2021.10 (EC618_GCC_PATH, ~/.xmake/packages/g/gnu_rm/2021.10)"
  elif ! "$VERIFIED/vmverify/tests/thumb_codegen_check.sh" > "$LOGS/thumb-codegen.log" 2>&1; then
    cat "$LOGS/thumb-codegen.log"
    fail "thumbv7m code generation (thumb_codegen_check.sh)"
  else
    grep -E '^thumb codegen ok' "$LOGS/thumb-codegen.log"
  fi
}

# The Xtensa chips (classic ESP32, ESP32-S3): the device library as the
# firmware links it, built with the Toit Rust toolchain (rustup `toit-esp`,
# docs/xtensa-rust-toolchain.md) in every configuration the firmware builds
# by default, scanned for the code of the four wrong-code bugs that
# toolchain fixes (xtensa_codegen_check.sh --firmware), after the
# scanners' self-test against saved code with each bug. The llvm#139
# differential needs two llc builds (XTENSA_LLC_STOCK, XTENSA_LLC_FIXED;
# default: the fix round's, under the artifacts directory).
XTENSA_FIXES="${XTENSA_FIXES:-/home/flo/work/opentoit-sandbox-artifacts/xtensa-fixes}"
sec_xtensa_codegen() {
  section "Xtensa (ESP32, ESP32-S3): code generation (xtensa_codegen_check.sh)"
  local check="$VERIFIED/vmverify/tests/xtensa_codegen_check.sh"
  if ! command -v llvm-dis > /dev/null && [ -z "${LLVM_DIS:-}" ]; then
    skip "no llvm-dis (LLVM_DIS): neither the self-test nor the check can read bitcode"
    return
  fi
  if ! "$check" --self-test > "$LOGS/xtensa-self-test.log" 2>&1; then
    cat "$LOGS/xtensa-self-test.log"
    fail "Xtensa code-generation check: self-test (a rule misses its bug or fires on clean code)"
  else
    tail -1 "$LOGS/xtensa-self-test.log"
  fi
  if ! rustup run "${XTENSA_RUST_TOOLCHAIN:-toit-esp}" rustc -V > /dev/null 2>&1; then
    skip "no rustup toolchain ${XTENSA_RUST_TOOLCHAIN:-toit-esp} (docs/xtensa-rust-toolchain.md): the library was not checked"
    return
  fi
  if ! command -v xtensa-esp32-elf-objdump > /dev/null \
      && ! ls "$HOME"/.espressif/tools/xtensa-esp-elf/*/xtensa-esp-elf/bin/xtensa-esp32-elf-objdump > /dev/null 2>&1; then
    skip "no xtensa-esp-elf GCC (ESP-IDF toolchain): the library was not checked"
    return
  fi
  local stock="${XTENSA_LLC_STOCK:-$XTENSA_FIXES/llvm-build-stock/bin/llc}"
  local fixed="${XTENSA_LLC_FIXED:-$XTENSA_FIXES/llc-bin/fix-139/bin/llc}"
  local env=()
  if [ -x "$stock" ] && [ -x "$fixed" ]; then
    env=(XTENSA_LLC_STOCK="$stock" XTENSA_LLC_FIXED="$fixed")
  fi
  if ! env "${env[@]}" OUT="$REPO/build/xtensa-codegen-check" "$check" --firmware > "$LOGS/xtensa-codegen.log" 2>&1; then
    grep -v -E '^(warning|note|help| *[|=]| *-->| *[0-9]+ [|])' "$LOGS/xtensa-codegen.log" | grep -v '^ *$' | tail -60
    fail "Xtensa code generation (xtensa_codegen_check.sh --firmware)"
  else
    grep -E '^(toolchain|xtensa codegen ok|llvm#139 differential)' "$LOGS/xtensa-codegen.log"
  fi
  if [ ${#env[@]} -eq 0 ]; then
    skip "llvm#139 differential: no stock and fixed llc ($stock, $fixed; XTENSA_LLC_STOCK, XTENSA_LLC_FIXED); the IR rule for #139 ran"
  fi
}

sec_sandbox_ctests() {
  section "Sandbox ctests"
  if [ -f "$BUILD_DIR/CTestTestfile.cmake" ] && [ -x "$BUILD_DIR/sdk/bin/toit" ]; then
    # tests/sandbox/CMakeLists.txt finds the tests with file(GLOB) at
    # configure time: a test file added since the last configuration would
    # silently not run. Reconfigure, then require one registered test per
    # tests/sandbox/*-test.toit (none of them is in TOIT_SKIP_TESTS).
    if ! (cd "$BUILD_DIR" && build_locked cmake . > "$LOGS/sandbox-cmake.log" 2>&1); then
      tail -20 "$LOGS/sandbox-cmake.log"
      fail "sandbox ctests: reconfiguring $BUILD_DIR"
    fi
    local on_disk registered
    on_disk=$(ls "$REPO"/tests/sandbox/*-test.toit | wc -l)
    registered=$(ctest --test-dir "$BUILD_DIR" -N -R '^tests/sandbox/[^ /]*-test\.toit$' \
      | sed -n 's/^Total Tests: //p')
    if [ "$on_disk" != "$registered" ]; then
      fail "sandbox ctests: $registered registered, $on_disk tests/sandbox/*-test.toit files"
    fi
    if ! ctest --test-dir "$BUILD_DIR" -R '^tests/sandbox/' -j "$(nproc)" --output-on-failure; then
      fail "sandbox ctests"
    fi
  else
    skip "no configured build with an SDK in $BUILD_DIR"
  fi
}

# Opt-in (--only rust-gc-all; not part of the gate): the whole host ctest
# suite (the tests labelled flaky need the internet and are left out) with
# the proved in-place collector for the heap of every format-2 process
# (TOIT_SANDBOX_GC=rust-inplace-all: the system process, the test drivers
# and the trusted programs, not only sandboxes), in verify mode
# (TOIT_SANDBOX_GC_VERIFY=1: after every collection the kept pages must be
# tiled by objects up to their tops, and every root and every reference of
# the kept objects must be an object start on a kept page; nothing is
# poisoned since 2026-12-26). --build names a build configured with TOIT_SANDBOX_RUST_GC
# (for example build/host-rgc, or a 32-bit build with TOIT_HOST_SMALL_PAGES).
# Environment: RUST_GC_ALL_MODE (default rust-inplace-all; any mode
# TOIT_SANDBOX_GC accepts in that build), RUST_GC_ALL_VERIFY=0 (no verify
# mode), RUST_GC_ALL_STRESS=N
# (TOIT_SANDBOX_GC_STRESS=N: a collection after every N bytes allocated),
# RUST_GC_ALL_TIMEOUT (seconds per test, default 600), RUST_GC_ALL_JOBS
# (default nproc), RUST_GC_ALL_EXCLUDE (a ctest -E regex replacing the
# default below; the 32-bit build with 4 kB pages has failures of its own
# with either collector: /home/flo/work/opentoit-sandbox-artifacts/
# gc-all-processes/README.md lists them).
# Left out: tests/udp-reuse-port-test.toit (needs a network that allows
# SO_REUSEPORT; fails with either collector).
RUST_GC_ALL_EXCLUDE_DEFAULT='^tests/udp-reuse-port-test\.toit$'
sec_rust_gc_all() {
  local mode=${RUST_GC_ALL_MODE:-rust-inplace-all}
  section "Host ctests, the proved collector for every process (TOIT_SANDBOX_GC=$mode)"
  if ! [ -f "$BUILD_DIR/CTestTestfile.cmake" ] || ! [ -x "$BUILD_DIR/sdk/bin/toit" ]; then
    skip "no configured build with an SDK in $BUILD_DIR"
    return
  fi
  if ! grep -q '^TOIT_SANDBOX_RUST_GC_ENABLED:INTERNAL=ON' "$BUILD_DIR/CMakeCache.txt"; then
    skip "$BUILD_DIR is not configured with TOIT_SANDBOX_RUST_GC"
    return
  fi
  local verify=1
  [ "${RUST_GC_ALL_VERIFY:-1}" = 0 ] && verify=""
  if ! env TOIT_SANDBOX_GC="$mode" ${verify:+TOIT_SANDBOX_GC_VERIFY=1} \
         ${RUST_GC_ALL_STRESS:+TOIT_SANDBOX_GC_STRESS=$RUST_GC_ALL_STRESS} \
         ctest --test-dir "$BUILD_DIR" -LE flaky -E "${RUST_GC_ALL_EXCLUDE:-$RUST_GC_ALL_EXCLUDE_DEFAULT}" -j "${RUST_GC_ALL_JOBS:-$(nproc)}" \
         --timeout "${RUST_GC_ALL_TIMEOUT:-600}" --output-on-failure; then
    fail "host ctests with TOIT_SANDBOX_GC=$mode"
  fi
}

# Whether the build directory $1 links every proved collector of the hosts
# (RUST_GC_CMAKE_OPTIONS).
has_rust_gc_options() {
  local cache="$1/CMakeCache.txt" v
  for v in TOIT_SANDBOX_RUST_GC_ENABLED TOIT_SANDBOX_RUST_GC_GEN_ENABLED \
           TOIT_SANDBOX_RUST_GC_SWEEP_ENABLED; do
    grep -q "^$v:INTERNAL=ON" "$cache" 2> /dev/null || return 1
  done
}

# The sandbox ctests (tests/sandbox/) of the build directory $1, once per
# collector mode $4...: `default` (no TOIT_SANDBOX_GC: the generational
# collector for every heap; the rust-gc tests choose their own) or a
# TOIT_SANDBOX_GC value, run in the verify mode (TOIT_SANDBOX_GC_VERIFY=1).
# $2 names the section in messages and logs; $3 is a ctest -E regex of
# tests left out (empty: none). As section sandbox-ctests, it first requires
# one registered test per tests/sandbox/*-test.toit. Environment:
# SANDBOX32_JOBS (ctest, default nproc), SANDBOX32_TIMEOUT (seconds for the
# tests without their own, default 900).
sandbox_ctests_modes() {
  local dir="$1" name="$2" exclude="$3"
  shift 3
  local on_disk registered mode
  on_disk=$(ls "$REPO"/tests/sandbox/*-test.toit | wc -l)
  registered=$(ctest --test-dir "$dir" -N -R '^tests/sandbox/[^ /]*-test\.toit$' \
    | sed -n 's/^Total Tests: //p')
  if [ "$on_disk" != "$registered" ]; then
    fail "$name: $registered registered in $dir, $on_disk tests/sandbox/*-test.toit files"
  fi
  for mode in "$@"; do
    local env=() log="$LOGS/$name-$mode.log" start=$SECONDS
    [ "$mode" = default ] || env=(TOIT_SANDBOX_GC="$mode" TOIT_SANDBOX_GC_VERIFY=1)
    if env "${env[@]}" ctest --test-dir "$dir" -R '^tests/sandbox/' ${exclude:+-E "$exclude"} \
           -j "${SANDBOX32_JOBS:-$(nproc)}" --timeout "${SANDBOX32_TIMEOUT:-900}" --output-on-failure \
           > "$log" 2>&1; then
      echo "$name, mode $mode: $(grep -E 'tests passed' "$log") ($((SECONDS - start)) s)"
    else
      grep -E '^[0-9]+% tests passed|^[[:space:]]+[0-9]+ - ' "$log"
      fail "$name: sandbox ctests in $dir, mode $mode (log: $log)"
    fi
  done
}

# The sandbox ctests on the 32-bit host build (build/host32: the gate's
# 32-bit build, configured with RUST_GC_CMAKE_OPTIONS and built with its
# test assets by verified/gate.sh part host32-build; by hand: `make
# TARGET=host32 sdk`, `cmake $(verified/check.sh --rust-gc-cmake-options)
# build/host32`, `ninja -C build/host32 build_tools build_test_assets`), with
# the hosts' 32 kB pages: the word size of the devices, every test. Two
# collector modes, as on the 64-bit host build with these options: the
# default (the generational collector) and every collection of verified/gc
# for every process with the verify mode (rust-minor-sweep-all: the
# object-granular minor collection, proved memory-safe only
# [after gc/scavenger-fixes], and the FreeListRegion sweeping full
# collection and the compaction, proved to be spec collections;
# verified/CONTRACTS.toml gc_equiv_trans). The rust-gc tests and the other tests that set
# TOIT_SANDBOX_GC themselves keep theirs. Environment: SANDBOX32_BUILD,
# SANDBOX32_MODES (default "default rust-minor-sweep-all"), and those of
# sandbox_ctests_modes.
sec_sandbox32() {
  section "Sandbox ctests on the 32-bit host build with the proved collectors"
  local dir="${SANDBOX32_BUILD:-$REPO/build/host32}"
  if ! [ -f "$dir/CTestTestfile.cmake" ] || ! [ -x "$dir/sdk/bin/toit" ]; then
    skip "no configured 32-bit build with an SDK in $dir (make TARGET=host32 sdk)"
    return
  fi
  if ! has_rust_gc_options "$dir"; then
    skip "$dir does not link the proved collectors (cmake $(echo "${RUST_GC_CMAKE_OPTIONS[*]}") $dir; verified/gate.sh part host32-build)"
    return
  fi
  if ! grep -q '^CMAKE_TOOLCHAIN_FILE:.*host32\.cmake$' "$dir/CMakeCache.txt"; then
    fail "$dir is not a 32-bit build (toolchains/host32.cmake)"
    return
  fi
  # Registers tests added since the last configuration (file(GLOB)); the
  # binaries stay as they are (section redteam4-C may run them meanwhile).
  if ! (flock "$dir/.check-build.lock" cmake "$dir" > "$LOGS/sandbox32-cmake.log" 2>&1); then
    tail -20 "$LOGS/sandbox32-cmake.log"
    fail "sandbox32: reconfiguring $dir"
    return
  fi
  local modes
  read -r -a modes <<< "${SANDBOX32_MODES:-default rust-minor-sweep-all}"
  sandbox_ctests_modes "$dir" sandbox32 "" "${modes[@]}"
}

# The sandbox ctests on the 32-bit host build with the devices' 4 kB pages
# (TOIT_HOST_SMALL_PAGES, tools/host-small-pages.sh), the host build closest
# to a device: word width, page size, the largest heap object (byte arrays
# above about 4 KB are external, and a send transfers their buffer), stack
# growth. The build is SANDBOX_4K_BUILD (default build/host32-4k); this
# section configures it with RUST_GC_CMAKE_OPTIONS (also an existing one),
# builds it (needs the host SDK of $BUILD_DIR) and runs the tests in the
# devices' two collector modes: the default (the generational collector:
# Kconfig TOIT_SANDBOX_RUST_GC off) and the proved in-place collector for
# the sandboxed heaps (TOIT_SANDBOX_GC=rust-inplace: Kconfig
# TOIT_SANDBOX_RUST_GC on), with the verify mode. A stack in one 4 kB page
# holds about 140 frames of a simple recursion, as on a device: the tests
# that recurse deeper scale their depths here (tests/sandbox/CMakeLists.txt,
# SANDBOX_DEPTH_PERCENT), so no test is left out by default
# (SANDBOX_4K_EXCLUDE: a ctest -E regex of tests to leave out). Environment:
# SANDBOX_4K_JOBS (ninja, default nproc), SANDBOX_4K_MODES (default
# "default rust-inplace"), and those of sandbox_ctests_modes.
SANDBOX_4K_EXCLUDE_DEFAULT=''
sec_sandbox_4k() {
  section "Sandbox ctests on the 32-bit host build with 4 kB pages (TOIT_HOST_SMALL_PAGES)"
  local dir="${SANDBOX_4K_BUILD:-$REPO/build/host32-4k}"
  if [ -f "$dir/CMakeCache.txt" ] && ! grep -q '^TOIT_HOST_SMALL_PAGES:BOOL=ON' "$dir/CMakeCache.txt"; then
    fail "$dir is configured without TOIT_HOST_SMALL_PAGES"
    return
  fi
  if ! [ -x "$BUILD_DIR/sdk/bin/toit" ]; then
    skip "no host SDK in $BUILD_DIR (tools/host-small-pages.sh compiles with it)"
    return
  fi
  local jobs="${SANDBOX_4K_JOBS:-$(nproc)}" options=() o
  for o in "${RUST_GC_CMAKE_OPTIONS[@]}"; do options+=(--cmake-option "$o"); done
  mkdir -p "$dir"
  if ! BUILD_DIR="$dir" flock "$dir/.check-build.lock" "$REPO/tools/host-small-pages.sh" --build-only \
         --jobs "$jobs" "${options[@]}" > "$LOGS/sandbox-4k-build.log" 2>&1; then
    grep -E 'error|FAILED' "$LOGS/sandbox-4k-build.log" | head -20
    fail "sandbox-4k: building $dir"
    return
  fi
  if ! has_rust_gc_options "$dir"; then
    fail "sandbox-4k: $dir does not link the proved collectors after configuring"
    return
  fi
  local modes
  read -r -a modes <<< "${SANDBOX_4K_MODES:-default rust-inplace}"
  sandbox_ctests_modes "$dir" sandbox-4k "${SANDBOX_4K_EXCLUDE-$SANDBOX_4K_EXCLUDE_DEFAULT}" "${modes[@]}"
}

# The VM without sandboxes (CMake TOIT_SANDBOX=OFF: the configuration of a
# firmware without Kconfig TOIT_SANDBOX, docs/sandbox-policy.md, "Firmware
# without sandboxes"): built next to the main build ($BUILD_DIR-nosandbox,
# its build type and toolchain), with no verifier linked, and its tests
# (tests/sandbox-off: untrusted installs and launches are refused, trusted
# programs run). The proofs are those of the configuration with sandboxes:
# this one only leaves code out (no Rust feature differs).
sec_sandbox_off() {
  section "VM without sandboxes (TOIT_SANDBOX=OFF)"
  if ! [ -f "$BUILD_DIR/CMakeCache.txt" ] || ! [ -x "$BUILD_DIR/sdk/bin/toit" ]; then
    skip "no configured build with an SDK in $BUILD_DIR"
    return
  fi
  local dir="$BUILD_DIR-nosandbox"
  local type toolchain
  type=$(sed -n 's/^CMAKE_BUILD_TYPE:STRING=//p' "$BUILD_DIR/CMakeCache.txt")
  toolchain=$(sed -n 's/^CMAKE_TOOLCHAIN_FILE:FILEPATH=//p' "$BUILD_DIR/CMakeCache.txt")
  mkdir -p "$dir"
  if ! (cd "$dir" && flock "$dir/.check-build.lock" cmake "$REPO" -G Ninja -DHOST_TOIT="$BUILD_DIR/sdk/bin/toit" \
          -DCMAKE_BUILD_TYPE="${type:-Release}" ${toolchain:+-DCMAKE_TOOLCHAIN_FILE="$toolchain"} \
          -DTOIT_SANDBOX=OFF --no-warn-unused-cli) > "$LOGS/sandbox-off-cmake.log" 2>&1; then
    tail -20 "$LOGS/sandbox-off-cmake.log"
    fail "sandbox-off: configuring $dir"
    return
  fi
  if ! flock "$dir/.check-build.lock" ninja -C "$dir" sdk/lib/toit/bin/toit.run sdk/lib/toit/bin/toit.compile sdk/bin/toit \
          > "$LOGS/sandbox-off-build.log" 2>&1; then
    grep -E 'error|FAILED' "$LOGS/sandbox-off-build.log" | head -20
    fail "sandbox-off: building $dir"
    return
  fi
  if ! grep -q '^TOIT_VERIFIED_CORE_ENABLED:INTERNAL=ON' "$dir/CMakeCache.txt"; then
    skip "sandbox-off: $dir has no verified core (cargo missing?)"
    return
  fi
  # (The symbols must be readable: an nm that fails or prints nothing must
  # not pass as "no verifier"; `main` is always there.)
  local syms
  if ! syms="$(nm "$dir/sdk/lib/toit/bin/toit.run")" || ! grep -qE ' T main$' <<< "$syms"; then
    fail "sandbox-off: cannot read the symbols of $dir/sdk/lib/toit/bin/toit.run (nm)"
  elif grep -qE ' T toit_vmverify_(verify|certify)$' <<< "$syms"; then
    fail "sandbox-off: the verifier is linked into $dir/sdk/lib/toit/bin/toit.run"
  else
    echo "no verifier in toit.run ($(stat -c %s "$dir/sdk/lib/toit/bin/toit.run") bytes)"
  fi
  if ! ctest --test-dir "$dir" -R '^tests/sandbox-off/' --output-on-failure; then
    fail "sandbox-off ctests"
  fi
}

# A battery's log: a SKIP line in it (a battery that cannot run its line
# without a build) makes the section skipped, not passed.
battery_log_skips() {
  if grep -q '^SKIP' "$1"; then
    grep '^SKIP' "$1"
    SECTION_SKIPPED=1
  fi
}

# The red team's crafted heaps and assembled methods (round 3), on the
# normal build against each second build present: ASan/UBSan (build/asan)
# and Debug with assertions (build/dbg/host, `make BUILD=build/dbg
# BUILD_TYPE=Debug sdk`). Every case must be rejected or run with the
# recorded verdict (review/red-team/round3/repro) and no sanitizer report,
# assertion or crash message in its output. Optional: skipped when there is
# no second build. Since branch fix/redteam-exit-codes (dc27d74be) every
# battery records each run's own exit status (review/red-team/
# run-status.sh). What they flag: a status above 128 (a signal) in heap,
# asm, round 4's A and D (D: not 134 on the ASan build), round 5's T and
# round 6's L, a status other than the expected one in A-cert, a status
# difference in C, an ASan status of 128 or more but
# 134 in B; a timeout (124) in T, L, E and F (E and F do not flag a
# signal; B times only its verify path); heap, asm, A, A-cert, C and D
# have no timeout, so a hang there stalls the section instead of passing.
# An untrusted run's trace, which the system process prints undecoded
# (base64), is decoded by heap and T themselves, bounded
# (review/red-team/sandbox-trace.sh); a trace they cannot decode is a
# verdict of its own (TRACE-UNDECODABLE), never nothing.
redteam3() {
  local battery="$1"
  section "Red-team battery $battery (review/red-team/round3/battery-$battery.sh)"
  local rt3="$REPO/review/red-team/round3" seconds=() b tag
  for b in "$REPO/build/asan/sdk/lib/toit/bin/toit.run" "$REPO/build/dbg/host/sdk/lib/toit/bin/toit.run"; do
    [ -x "$b" ] && seconds+=("$b")
  done
  if [ ! -x "$rt3/battery-$battery.sh" ] || [ ! -x "$BUILD_DIR/sdk/lib/toit/bin/toit.run" ]; then
    skip "no batteries or no toit.run in $BUILD_DIR"
  elif [ ${#seconds[@]} -eq 0 ]; then
    skip "no second build (build/asan or build/dbg/host)"
  else
    for b in "${seconds[@]}"; do
      case "$b" in */build/asan/*) tag=asan ;; *) tag=debug ;; esac
      if HOSTRUN="$BUILD_DIR/sdk/lib/toit/bin/toit.run" ASANRUN="$b" WORK="$LOGS/rt3-$tag-$battery" \
          "$rt3/battery-$battery.sh" > "$LOGS/battery-$battery-$tag.log" 2>&1; then
        echo "$tag: $(tail -1 "$LOGS/battery-$battery-$tag.log")"
      else
        tail -20 "$LOGS/battery-$battery-$tag.log"
        fail "red-team battery $battery ($tag)"
      fi
    done
  fi
}
sec_redteam3_heap() { redteam3 heap; }
sec_redteam3_asm() { redteam3 asm; }

# Red-team round 4 (review/red-team/round4): trusted/untrusted confusion (A),
# install lifecycle (B), 32/64 differential (C), crafted collections (D),
# service layer (E), free hunting (F). Each battery self-checks (named
# verifier rule, certificate rejection, loader bound, 64==32, or no
# sanitizer or crash message in the ASan run's output; the exit statuses and
# timeouts each one checks: see round 3)
# and exits non-zero on a finding. A needs build/asan; C needs build/host32;
# D, E and F are skipped without build/asan (E and F would otherwise run
# on the normal build only).
redteam4() {
  local battery="$1"
  section "Red-team round-4 battery $battery (review/red-team/round4/battery-$battery.sh)"
  local rt4="$REPO/review/red-team/round4"
  local normal="$BUILD_DIR/sdk/lib/toit/bin/toit.run"
  local asan="$REPO/build/asan/sdk/lib/toit/bin/toit.run"
  local h32="$REPO/build/host32/sdk/lib/toit/bin/toit.run"
  local log="$LOGS/battery-rt4-$battery.log"
  if [ ! -x "$rt4/battery-$battery.sh" ] || [ ! -x "$normal" ]; then
    skip "no round-4 batteries or no toit.run in $BUILD_DIR"
    return
  fi
  case "$battery" in
    C) [ -x "$h32" ] || { skip "line C: no 32-bit build at $h32 (make TARGET=host32 sdk)"; return; } ;;
    D|E|F) [ -x "$asan" ] || { skip "line $battery: no ASan build at $asan"; return; } ;;
  esac
  if HOSTRUN="$normal" ASANRUN="$asan" HOST32="$h32" WORK="$LOGS/rt4-$battery" \
      "$rt4/battery-$battery.sh" > "$log" 2>&1; then
    echo "round4-$battery: $(tail -1 "$log")"
    battery_log_skips "$log"
  else
    tail -20 "$log"
    fail "red-team round-4 battery $battery"
  fi
}
sec_redteam4_A() { redteam4 A; }
sec_redteam4_A_cert() { redteam4 A-cert; }
sec_redteam4_B() { redteam4 B; }
sec_redteam4_C() { redteam4 C; }
sec_redteam4_D() { redteam4 D; }
sec_redteam4_E() { redteam4 E; }
sec_redteam4_F() { redteam4 F; }

# Red-team round 5 (review/red-team/round5): the try/finally of format 3,
# step 3 (T: forged, copied, overwritten and misplaced token words, jumps
# into and out of finally code), untrusted (every ill-typed case rejected,
# the well-typed ones with their output) and trusted on the checked loop
# (each of the 47 cases with the exit status and output that `trusted_want`
# expects), on the normal and the ASan build, every run with a timeout, a
# timeout or a signal flagged. Skipped without build/asan.
sec_redteam5_T() {
  section "Red-team round-5 battery T (review/red-team/round5/battery-T.sh)"
  local rt5="$REPO/review/red-team/round5"
  local normal="$BUILD_DIR/sdk/lib/toit/bin/toit.run"
  local asan="$REPO/build/asan/sdk/lib/toit/bin/toit.run"
  local log="$LOGS/battery-rt5-T.log"
  if [ ! -x "$rt5/battery-T.sh" ] || [ ! -x "$normal" ]; then
    skip "no round-5 battery or no toit.run in $BUILD_DIR"
    return
  fi
  [ -x "$asan" ] || { skip "line T: no ASan build at $asan"; return; }
  if HOSTRUN="$normal" ASANRUN="$asan" WORK="$LOGS/rt5-T" "$rt5/battery-T.sh" > "$log" 2>&1; then
    echo "round5-T: $(tail -1 "$log")"
  else
    tail -20 "$log"
    fail "red-team round-5 battery T"
  fi
}

# Red-team round 6 (review/red-team/round6): the loop steps LOOP_REPEAT and
# LOOP_ARRAY (L: loops whose body does not call, which the verifier rejects
# since branch fix/loop-preemption, and the compiled and hand-made shape
# with the block call, which runs), untrusted, on the normal and the ASan
# build. Skipped without build/asan.
sec_redteam6_L() {
  section "Red-team round-6 battery L (review/red-team/round6/battery-L.sh)"
  local rt6="$REPO/review/red-team/round6"
  local normal="$BUILD_DIR/sdk/lib/toit/bin/toit.run"
  local asan="$REPO/build/asan/sdk/lib/toit/bin/toit.run"
  local log="$LOGS/battery-rt6-L.log"
  if [ ! -x "$rt6/battery-L.sh" ] || [ ! -x "$normal" ]; then
    skip "no round-6 battery or no toit.run in $BUILD_DIR"
    return
  fi
  [ -x "$asan" ] || { skip "line L: no ASan build at $asan"; return; }
  if HOSTRUN="$normal" ASANRUN="$asan" WORK="$LOGS/rt6-L" "$rt6/battery-L.sh" > "$log" 2>&1; then
    echo "round6-L: $(tail -1 "$log")"
  else
    tail -20 "$log"
    fail "red-team round-6 battery L"
  fi
}

for s in "${SECTIONS[@]}"; do
  before=${#FAILURES[@]}
  SECTION_SKIPPED=0
  start=$(date +%s)
  "sec_${s//-/_}"
  secs=$(($(date +%s) - start))
  if [ ${#FAILURES[@]} -gt "$before" ]; then
    status=FAIL
  elif [ "$SECTION_SKIPPED" = 1 ]; then
    status=skipped
    SKIPPED+=("$s")
  else
    status=passed
  fi
  RESULTS+=("$(printf '%-22s %-8s %5d s' "$s" "$status" "$secs")")
  # Without the pinned tools the other sections would fail late, or check
  # with other tools: none runs.
  if [ "$s" = pinned-tools ] && [ "$status" = FAIL ] && [ "${#SECTIONS[@]}" -gt 1 ]; then
    fail "the other sections were not run (section pinned-tools failed)"
    break
  fi
done

section "Summary"
printf '  %s\n' "${RESULTS[@]}"
if [ ${#FAILURES[@]} -ne 0 ]; then
  echo "verified/check.sh FAILED:"
  for f in "${FAILURES[@]}"; do
    echo "  - $f"
  done
  exit 1
fi
if [ ${#SKIPPED[@]} -ne 0 ]; then
  echo "skipped: ${SKIPPED[*]}"
  if [ -n "$ONLY" ]; then
    echo "verified/check.sh: no failures, but sections were skipped."
    exit 3
  fi
fi
echo "verified/check.sh passed."
