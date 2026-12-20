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

# The proofs under perturbation: re-verifies chosen functions under other
# Z3 random seeds and other crate names, and reports per function how
# often it verified and how much it used.
#
# Z3's search depends on things that do not change what is proved: its
# random seed, and the names of the symbols (it orders its matching and
# case splits by hashes that include the names; docs/sandbox-guarantee.md
# section 2.1, "Why a proof can depend on a name"). A proof that holds
# only for some of them is at the edge of what the solver finds and fails
# after an unrelated change. This check makes that a number. It is not
# part of the gate (a full run takes most of an hour): verified/check.sh
# section proof-stress (opt-in) runs it.
#
# Variants: every combination of a seed (Verus `--smt-option
# smt.random_seed=N`; 0 is Z3's default) and a crate name (`--crate-name`
# of the crate being verified: every symbol of that crate is renamed in
# the queries; `-` is the gate's name: toit_spec, toit_verified_core, and
# `lib` for the collector). Both are options of the verification only: the
# crate's text, the vstd and the imported crates are those of the gate.
# The variant (0, -) is the gate's own.
#
# Configurations: the gate's direct invocations (verified/check.sh
# sections verus, verus32, verus-gc): spec, core, core-split and the
# collector, for 64-bit and 32-bit words, on the installations of
# verified/tools/verus_target.sh. Each verifies, per variant, the modules
# that hold a chosen function (`--verify-module`: whole modules, so that
# the functions are verified in the order and solver process of the gate).
#
# Chosen functions: every top-level theorem of verified/THEOREMS.txt
# (crates spec, core, gc) and the TOP (default 20) functions closest to
# their resource limit in the margin check's table (--tsv: the rlimit.tsv
# of a verified/check.sh run; without it the script runs check.sh's Verus
# sections and rlimit-margin itself first). --functions FILE adds names
# (one per line, as Verus reports them).
#
# Usage: proof_stress.sh [--seeds 0,1,2] [--names -,stress_zz,stress_aa]
#                        [--configs spec-64,core-64,...] [--top N]
#                        [--tsv RLIMIT.TSV] [--functions FILE]
#                        [--out DIR] [--parallel P]
#        proof_stress.sh --self-test
#        proof_stress.sh --report OUT   (the table of an earlier run, again)
# Prints a table (function, runs, passes, pass rate, least and most units)
# and writes it to OUT/stress.tsv. Exit status 0 when every chosen
# function verified in every variant and configuration it was run in, 1
# otherwise, 2 on usage errors.

set -u -o pipefail
export LC_ALL=C

VERIFIED="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO="$(cd "$VERIFIED/.." && pwd)"
SELF="$VERIFIED/tools/proof_stress.sh"

SEEDS="0,1,2"
NAMES="-,stress_zz,stress_aa"
CONFIGS="spec-64,core-64,core-split-64,gc-64,spec-32,core-32,core-split-32,gc-32"
TOP=20
TSV=""
EXTRA=""
OUT=""
PARALLEL=2
SELF_TEST=0
REPORT=""

usage() { sed -n '/^# Usage:/,/^# otherwise, 2 on usage/p' "$SELF" | sed 's/^# \{0,1\}//' >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --seeds) shift; SEEDS="$1" ;;
    --names) shift; NAMES="$1" ;;
    --configs) shift; CONFIGS="$1" ;;
    --top) shift; TOP="$1" ;;
    --tsv) shift; TSV="$1" ;;
    --functions) shift; EXTRA="$1" ;;
    --out) shift; OUT="$1" ;;
    --parallel) shift; PARALLEL="$1" ;;
    --self-test) SELF_TEST=1 ;;
    --report) shift; REPORT="$1" ;;
    -h|--help) usage ;;
    *) echo "proof_stress.sh: unknown argument $1" >&2; usage ;;
  esac
  shift
done

CORE_CFGS=(--cfg toit_vcore_hosted --cfg 'feature="checked-loop"' --cfg 'feature="layout-tables"' --cfg 'feature="preempt-a-lot"')

# The gate's crate name of a configuration's crate, and its sources.
crate_of() {  # CONFIG
  case "${1%-*}" in
    spec) echo toit_spec ;;
    core|core-split) echo toit_verified_core ;;
    gc) echo lib ;;
  esac
}
src_of() {  # CRATE
  case "$1" in
    toit_spec) echo "$VERIFIED/spec/src" ;;
    toit_verified_core) echo "$VERIFIED/core/src" ;;
    lib) echo "$VERIFIED/gc/src" ;;
  esac
}
target_of() {  # CONFIG
  case "$1" in *-64) echo x86_64-unknown-linux-gnu ;; *) echo i686-unknown-linux-gnu ;; esac
}

# The module of a function as Verus names it (CRATE::m1::m2::[Type::]f):
# the longest prefix that is a source file of the crate.
module_of() {  # FULL-NAME
  local name="$1" crate rest src mod
  crate="${name%%::*}"
  rest="${name#*::}"
  src="$(src_of "$crate")"
  [ -n "$src" ] || return 1
  mod="${rest%::*}"
  [ "$mod" = "$rest" ] && { echo ""; return 0; }
  while :; do
    local path="${mod//:://}"
    if [ -f "$src/$path.rs" ] || [ -f "$src/$path/mod.rs" ]; then
      echo "$mod"
      return 0
    fi
    case "$mod" in *::*) mod="${mod%::*}" ;; *) echo ""; return 0 ;; esac
  done
}

# Verus' exports of the spec (and for the collector the core) for WIDTH,
# without verification, as verified/gc/check.sh makes them.
export_deps() {  # VERUS TARGET DIR
  local verus="$1" target="$2" out="$3"
  [ -f "$out/done" ] && return 0
  mkdir -p "$out"
  (cd "$VERIFIED/spec" && "$verus" --crate-type=lib --target "$target" --crate-name toit_spec src/lib.rs --no-verify \
      --export "$out/toit_spec.vir" --compile -o "$out/libtoit_spec.rlib") > "$out/spec.log" 2>&1 || return 1
  (cd "$VERIFIED/core" && "$verus" --crate-type=lib --target "$target" --crate-name toit_verified_core "${CORE_CFGS[@]}" \
      --extern "toit_spec=$out/libtoit_spec.rlib" --import "toit_spec=$out/toit_spec.vir" src/lib.rs --no-verify \
      --export "$out/toit_verified_core.vir" --compile -o "$out/libtoit_verified_core.rlib") > "$out/core.log" 2>&1 || return 1
  touch "$out/done"
}

# One verification: CONFIG SEED NAME MODULES-FILE JSON.
run_one() {
  local config="$1" seed="$2" name="$3" mods="$4" json="$5"
  local target verus deps dir args=() m
  target="$(target_of "$config")"
  verus="$REPO/build/verus-$target/verus"
  deps="$OUT/deps/$target"
  case "${config%-*}" in
    spec) dir="$VERIFIED/spec"; args=(--crate-name toit_spec) ;;
    core) dir="$VERIFIED/core"; args=(--crate-name toit_verified_core "${CORE_CFGS[@]}") ;;
    core-split) dir="$VERIFIED/core"; args=(--crate-name toit_verified_core "${CORE_CFGS[@]}" --cfg 'feature="split-loop"') ;;
    gc) dir="$VERIFIED/gc"; args=(--cfg toit_gc_bridge
          --extern "toit_verified_core=$deps/libtoit_verified_core.rlib" --import "toit_verified_core=$deps/toit_verified_core.vir") ;;
  esac
  case "${config%-*}" in
    core|core-split|gc) args+=(--extern "toit_spec=$deps/libtoit_spec.rlib" --import "toit_spec=$deps/toit_spec.vir") ;;
  esac
  if [ "$name" != - ]; then
    # Replaces the crate name (the collector has none: Verus' default).
    local a=() skip=0
    for m in "${args[@]}"; do
      if [ $skip = 1 ]; then skip=0; continue; fi
      if [ "$m" = --crate-name ]; then skip=1; continue; fi
      a+=("$m")
    done
    args=("${a[@]}" --crate-name "$name")
  fi
  [ "$seed" != 0 ] && args+=(--smt-option "smt.random_seed=$seed")
  while read -r m; do
    if [ -z "$m" ]; then args+=(--verify-root); else args+=(--verify-module "$m"); fi
  done < "$mods"
  (cd "$dir" && "$verus" --crate-type=lib --target "$target" "${args[@]}" src/lib.rs --output-json --time-expanded) \
    > "$json" 2> "${json%.json}.err"
  return 0
}

run_stress() {
  if ! command -v jq > /dev/null; then echo "proof_stress.sh: jq is not installed" >&2; return 2; fi
  [ -n "$OUT" ] || OUT="$REPO/build/proof-stress/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$OUT"
  OUT="$(cd "$OUT" && pwd)"
  export TMPDIR="${TMPDIR:-$REPO/build/tmp}"
  mkdir -p "$TMPDIR"
  local start
  start=$(date +%s)

  # The pinned Verus (verified/VERUS-PIN) first on the PATH, its Z3 the solver.
  local vdir
  if ! vdir="$("$VERIFIED/tools/verus_pinned.sh")"; then
    echo "FAIL: the pinned Verus cannot be located (verified/tools/verus_pinned.sh)"
    return 1
  fi
  export PATH="$vdir:$PATH" VERUS_Z3_PATH="$vdir/z3"

  # The installations and exports.
  local t
  for t in x86_64-unknown-linux-gnu i686-unknown-linux-gnu; do
    mkdir -p "$REPO/build"
    if ! flock "$REPO/build/.verus-target.lock" "$VERIFIED/tools/verus_target.sh" "$t" "$REPO/build/verus-$t" > /dev/null; then
      echo "FAIL: cannot set up Verus for $t (verified/tools/verus_target.sh)"
      return 1
    fi
    if ! export_deps "$REPO/build/verus-$t/verus" "$t" "$OUT/deps/$t"; then
      echo "FAIL: cannot export the spec and core for $t (logs in $OUT/deps/$t)"
      return 1
    fi
  done

  # The chosen functions: CRATE-NAME FULL-NAME (as the gate names them).
  : > "$OUT/chosen"
  awk '/^Top-level theorems: crate/ {crate = $4; top = 1; next} /^Verified exec entry/ {top = 0}
       top && /^--- / {
         name = $2; file = $3; gsub(/[()]/, "", file)
         if (crate == "spec") c = "toit_spec"; else if (crate == "core") c = "toit_verified_core"; else if (crate == "gc") c = "lib"; else next
         sub(/^[a-z]+\/src\//, "", file); sub(/\.rs$/, "", file); sub(/\/mod$/, "", file)
         mod = (file == "lib") ? "" : file; gsub(/\//, "::", mod)
         print c "::" (mod == "" ? "" : mod "::") name
       }' "$VERIFIED/THEOREMS.txt" | sed 's/^/theorem /' >> "$OUT/chosen"
  if [ "$TOP" -gt 0 ]; then
    if [ -z "$TSV" ]; then
      echo "proof-stress: no --tsv: running the gate's Verus sections and rlimit-margin first ($OUT/base)"
      "$VERIFIED/check.sh" --only verus,verus32,verus-cargo,verus-gc,rlimit-margin --logs "$OUT/base" > "$OUT/base.log" 2>&1
      TSV="$OUT/base/rlimit.tsv"
      [ -s "$TSV" ] || { echo "FAIL: no margin table ($OUT/base.log)"; return 1; }
    fi
    awk -F'\t' 'NR > 1 && $1 != "cargo" && !seen[$2]++ { print "top " $2 }' "$TSV" | head -n "$TOP" >> "$OUT/chosen"
  fi
  [ -n "$EXTRA" ] && sed 's/^/extra /' "$EXTRA" >> "$OUT/chosen"
  sort -u -k2,2 "$OUT/chosen" -o "$OUT/chosen"
  local why fn mod crate c
  : > "$OUT/modules"
  while read -r why fn; do
    if ! mod="$(module_of "$fn")"; then
      echo "FAIL: $fn: not a function of the spec, the core or the collector"
      return 1
    fi
    crate="${fn%%::*}"
    echo "$crate	$mod" >> "$OUT/modules"
  done < "$OUT/chosen"
  sort -u "$OUT/modules" -o "$OUT/modules"
  echo "proof-stress: $(wc -l < "$OUT/chosen") functions in $(wc -l < "$OUT/modules") modules; seeds $SEEDS; names $NAMES; configurations $CONFIGS"

  # The runs.
  local seeds names configs s n jobs=()
  IFS=, read -r -a seeds <<< "$SEEDS"
  IFS=, read -r -a names <<< "$NAMES"
  IFS=, read -r -a configs <<< "$CONFIGS"
  mkdir -p "$OUT/runs"
  : > "$OUT/jobs"
  for c in "${configs[@]}"; do
    crate="$(crate_of "$c")"
    [ -n "$crate" ] || { echo "proof_stress.sh: unknown configuration $c" >&2; return 2; }
    awk -F'\t' -v c="$crate" '$1 == c {print $2}' "$OUT/modules" > "$OUT/runs/$c.modules"
    [ -s "$OUT/runs/$c.modules" ] || continue
    for s in "${seeds[@]}"; do
      for n in "${names[@]}"; do
        echo "$c $s $n" >> "$OUT/jobs"
      done
    done
  done
  local running=0 line
  while read -r c s n; do
    run_one "$c" "$s" "$n" "$OUT/runs/$c.modules" "$OUT/runs/$c.seed$s.name${n/-/gate}.json" &
    running=$((running + 1))
    if [ "$running" -ge "$PARALLEL" ]; then wait -n; running=$((running - 1)); fi
  done < "$OUT/jobs"
  wait

  # Per run: the gate's names of its functions, with units and verdicts.
  : > "$OUT/results"
  while read -r c s n; do
    local json="$OUT/runs/$c.seed$s.name${n/-/gate}.json" canon
    canon="$(crate_of "$c")"
    if [ ! -s "$json" ] || ! jq -e 'select(.["verification-results"])' "$json" > /dev/null 2>&1; then
      echo "FAIL: $c seed $s name $n: no Verus output ($json; ${json%.json}.err)"
      head -5 "${json%.json}.err"
      echo "RUNFAILED	$c	$s	$n" >> "$OUT/results"
      continue
    fi
    jq -r --arg c "$c" --arg s "$s" --arg n "$n" 'select(.["times-ms"]) | .["times-ms"].smt["smt-run-module-times"][]?
        | .["function-breakdown"][]? | [$c, $s, $n, .function, .rlimit, .success] | @tsv' "$json" \
      | awk -F'\t' -v canon="$canon" -v OFS='\t' '{ sub(/^[A-Za-z0-9_]+::/, canon "::", $4); print }' >> "$OUT/results"
  done < "$OUT/jobs"

  # The table.
  aggregate
  local bad=$?
  local wall=$(( $(date +%s) - start ))
  echo "proof-stress: $(wc -l < "$OUT/jobs") runs, wall $((wall / 60)) min $((wall % 60)) s; table in $OUT/stress.tsv"
  if [ $bad = 0 ]; then
    echo "proof-stress: passed (every chosen function verified in every variant)"
  else
    echo "proof-stress: FAILED (a chosen function failed or was not run in some variant)"
  fi
  return $bad
}

# The table from OUT/chosen (WHY, FULL-NAME) and OUT/results (CONFIG,
# SEED, NAME, FULL-NAME, UNITS, SUCCESS; or RUNFAILED lines): OUT/stress.tsv
# and the printed table. Status 1 when a chosen function failed somewhere,
# was not run, or a run produced no output.
aggregate() {
  local bad=0
  if grep -q '^RUNFAILED' "$OUT/results"; then bad=1; fi
  awk -F'\t' -v OFS='\t' '
    FILENAME == ARGV[1] { split($0, a, " "); want[a[2]] = a[1]; next }
    $1 == "RUNFAILED" { next }
    ($4 in want) {
      f = $4; n[f]++; if ($6 == "true") ok[f]++
      if (!(f in lo) || $5 + 0 < lo[f] + 0) lo[f] = $5
      if ($5 + 0 > hi[f] + 0) hi[f] = $5
      if ($6 != "true") fails[f] = fails[f] " " $1 "/seed" $2 "/" $3
    }
    END {
      for (f in want) {
        if (!(f in n)) { print f, want[f], 0, 0, "-", 0, 0, "NOT RUN"; continue }
        printf "%s\t%s\t%d\t%d\t%.0f\t%d\t%d\t%s\n", f, want[f], n[f], ok[f] + 0, 100 * (ok[f] + 0) / n[f], lo[f], hi[f], fails[f]
      }
    }' "$OUT/chosen" "$OUT/results" | sort -t"$(printf '\t')" -k5,5n -k7,7nr > "$OUT/stress.body"
  { printf 'function\tchosen\truns\tpasses\tpass_percent\tmin_units\tmax_units\tfailed_in\n'; cat "$OUT/stress.body"; } > "$OUT/stress.tsv"
  echo "proof-stress: per function (runs = configurations x variants it was verified in):"
  printf '  %5s %4s/%-4s %11s %11s %6s  %s\n' "pass%" pass runs "min units" "max units" "max/min" function
  awk -F'\t' '{ r = ($6 > 0) ? sprintf("%.2f", $7 / $6) : "-"; printf "  %5s %4s/%-4s %11s %11s %6s  %s (%s)%s\n", $5, $4, $3, $6, $7, r, $1, $2, ($8 != "" ? "  FAILED:" $8 : "") }' "$OUT/stress.body"
  if awk -F'\t' '$4 != $3 || $3 == 0' "$OUT/stress.body" | grep -q .; then bad=1; fi
  # The other functions of the modules run (not chosen) that failed in a
  # variant: listed, and they fail the check too.
  awk -F'\t' '
    FILENAME == ARGV[1] { split($0, a, " "); want[a[2]] = 1; next }
    $1 == "RUNFAILED" || ($4 in want) { next }
    { n[$4]++; if ($6 != "true") { bad[$4]++; where[$4] = where[$4] " " $1 "/seed" $2 "/" $3 } }
    END { for (f in bad) printf "%s\t%d\t%d\t%s\n", f, n[f] - bad[f], n[f], where[f] }' "$OUT/chosen" "$OUT/results" \
    | sort > "$OUT/others-failed.tsv"
  if [ -s "$OUT/others-failed.tsv" ]; then
    echo "proof-stress: functions of the same modules (not chosen) that failed in some variant:"
    awk -F'\t' '{ printf "  %d/%d  %s  FAILED:%s\n", $2, $3, $1, $4 }' "$OUT/others-failed.tsv"
    bad=1
  fi
  return $bad
}

# --- Self-test -------------------------------------------------------------------

# A scratch crate: a lemma whose resource use depends on the seed (and the
# crate name), given a limit between the least and the most it uses under
# seeds 0..3, so that it verifies under some and not others; the check
# must report it with a pass rate under 100 % and fail, pass on a robust
# lemma, and see the renamed crate's functions under the gate's names.
self_test() {
  # The pinned Verus (verified/VERUS-PIN) first on the PATH.
  local tmp vdir
  if ! vdir="$("$VERIFIED/tools/verus_pinned.sh")"; then
    echo "FAIL  self-test: the pinned Verus cannot be located (verified/tools/verus_pinned.sh)"
    return 1
  fi
  export PATH="$vdir:$PATH" VERUS_Z3_PATH="$vdir/z3"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/proof-stress-self-test.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  local lemma='
    #[verifier::nonlinear]
    proof fn fragile(a: int, b: int)
        requires 0 <= a <= 10, 0 <= b <= 10,
        ensures (a * b) % 7 == ((a % 7) * (b % 7)) % 7,
    {}
    proof fn robust(x: int) ensures x + 0 == x {}'
  mkdir -p "$tmp/src"
  printf 'use vstd::prelude::*;\nverus! {\n#[verifier::rlimit(1)]%s\n}\n' "$lemma" > "$tmp/src/lib.rs"
  local s u units=()
  for s in 0 1 2 3; do
    (cd "$tmp" && verus --crate-type=lib --crate-name scratch src/lib.rs --smt-option "smt.random_seed=$s" --output-json --time-expanded) \
      > "$tmp/m$s.json" 2> /dev/null
    u="$(jq -r '.["times-ms"].smt["smt-run-module-times"][]?["function-breakdown"][]? | select(.function == "scratch::fragile") | .rlimit' "$tmp/m$s.json" 2> /dev/null)"
    [[ "$u" =~ ^[0-9]+$ ]] || { echo "FAIL  self-test: the lemma did not verify under seed $s with rlimit(1)"; return 1; }
    units+=("$u")
  done
  local lo hi
  lo="$(printf '%s\n' "${units[@]}" | sort -n | head -1)"
  hi="$(printf '%s\n' "${units[@]}" | sort -n | tail -1)"
  if [ "$lo" = "$hi" ]; then
    echo "FAIL  self-test: the seed changes nothing (units ${units[*]}): --smt-option smt.random_seed is not applied"
    return 1
  fi
  echo "      the lemma under seeds 0-3: ${units[*]} units"
  # A limit between the least and the most.
  local r
  r="$(awk -v a="$lo" -v b="$hi" 'BEGIN { printf "%.6f", (a + b) / 2 / 3000000 }')"
  printf 'use vstd::prelude::*;\nverus! {\n#[verifier::rlimit(%s)]%s\n}\n' "$r" "$lemma" > "$tmp/src/lib.rs"
  # The runs, as run_one makes them, through the aggregation.
  local n=0 failed=0 pass fails
  OUT="$tmp/out"; mkdir -p "$OUT/runs"
  printf 'theorem scratch::fragile\ntheorem scratch::robust\n' > "$OUT/chosen"
  : > "$OUT/results"
  for s in 0 1 2 3; do
    for nm in - renamed; do
      local args=(--crate-name scratch)
      [ "$nm" != - ] && args=(--crate-name "$nm")
      (cd "$tmp" && verus --crate-type=lib "${args[@]}" src/lib.rs --smt-option "smt.random_seed=$s" --output-json --time-expanded) \
        > "$OUT/runs/r$s$nm.json" 2> /dev/null
      jq -r --arg s "$s" --arg n "$nm" '.["times-ms"].smt["smt-run-module-times"][]? | .["function-breakdown"][]?
          | ["scratch-64", $s, $n, .function, .rlimit, .success] | @tsv' "$OUT/runs/r$s$nm.json" \
        | awk -F'\t' -v OFS='\t' '{ sub(/^[A-Za-z0-9_]+::/, "scratch::", $4); print }' >> "$OUT/results"
    done
  done
  pass="$(awk -F'\t' '$4 == "scratch::fragile" && $6 == "true"' "$OUT/results" | wc -l)"
  fails="$(awk -F'\t' '$4 == "scratch::fragile" && $6 != "true"' "$OUT/results" | wc -l)"
  n=$((n + 1))
  if [ "$pass" -ge 1 ] && [ "$fails" -ge 1 ]; then
    echo "ok    self-test the fragile lemma passes in $pass and fails in $fails of 8 variants"
  else
    echo "FAIL  self-test the fragile lemma: $pass passes, $fails failures (expected some of each)"; failed=1
  fi
  n=$((n + 1))
  if [ "$(awk -F'\t' '$4 == "scratch::robust" && $6 == "true"' "$OUT/results" | wc -l)" = 8 ]; then
    echo "ok    self-test the robust lemma passes in 8 of 8 variants, renamed crate included"
  else
    echo "FAIL  self-test the robust lemma is not seen as passing in all 8 variants"; failed=1
  fi
  # The table's verdict on these results (the run's own aggregation).
  n=$((n + 1))
  if aggregate > "$tmp/table" 2>&1; then
    echo "FAIL  self-test the table does not fail on the fragile lemma"; cat "$tmp/table"; failed=1
  elif grep -qE "^ +[0-9]+ +$pass/8 .*scratch::fragile .*FAILED:" "$tmp/table" && grep -qE "^ +100 +8/8 .*scratch::robust" "$tmp/table"; then
    echo "ok    self-test the table fails, the fragile lemma at $pass/8, the robust one at 8/8"
  else
    echo "FAIL  self-test the table's rows are wrong"; cat "$tmp/table"; failed=1
  fi
  # A chosen function that no run verified.
  n=$((n + 1))
  printf 'theorem scratch::missing\n' >> "$OUT/chosen"
  if ! aggregate > "$tmp/table2" 2>&1 && grep -q "NOT RUN" "$tmp/table2"; then
    echo "ok    self-test a chosen function no run verified fails the check"
  else
    echo "FAIL  self-test a missing function passes"; failed=1
  fi
  # module_of on the repository's crates.
  n=$((n + 1))
  if [ "$(module_of toit_spec::v2::image::verify_image)" = v2::image ] && [ "$(module_of toit_verified_core::view::Heap::byte)" = view ] \
      && [ "$(module_of lib::slide::slide)" = slide ]; then
    echo "ok    self-test modules of functions (v2::image, view for a method, slide)"
  else
    echo "FAIL  self-test module_of"; failed=1
  fi
  [ $failed = 0 ] && echo "proof-stress self-test: $n cases passed" || echo "proof-stress self-test: FAILED"
  return $failed
}

if [ "$SELF_TEST" = 1 ]; then
  self_test
  exit $?
fi
if [ -n "$REPORT" ]; then
  # The table of an earlier run's directory, again.
  OUT="$(cd "$REPORT" && pwd)"
  aggregate
  exit $?
fi
run_stress
exit $?
