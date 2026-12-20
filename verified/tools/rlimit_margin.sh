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

# The resource margin of the proofs: how close each verified function of
# the repository's crates came to its resource limit (rlimit) in each Verus
# invocation of the gate.
#
# Verus gives every function's SMT query a resource limit: 3,000,000 Z3
# resource units per rlimit "second", 10 by default, N with
# `#[verifier::rlimit(N)]`. A proof that needs most of its limit fails
# after an unrelated change (a new lemma in the context, another vstd, the
# other word width): twice in one day a function went past its limit in
# only one of the gate's invocations. This check reads the per-function
# units of the invocations' `--output-json --time-expanded` output (no
# second verification) and fails when a function used more than the
# threshold percentage of its limit in any invocation, unless the
# allow-list admits it.
#
# The threshold and the allow-list are in CONFIG (default
# verified/RLIMIT.toml):
#   threshold_percent = P
#   [[allow]]
#   function = "crate::module::name"   (the name Verus reports)
#   max_percent = Q                     (P < Q < 100: the most it may use)
#   reason = "..."                      (why, and what would remove it)
# An entry fails when its function uses more than Q, and when it is stale:
# the function is not reported by any invocation, or stays at or under P
# in all of them.
#
# The limit of a function: the `#[verifier::rlimit(N)]` before its `fn` in
# the crate's sources (the module path from the file's path), else 10.
# Every such attribute must match a reported function (else the mapping
# from source to Verus' names is broken and the check fails).
#
# Only the functions of the crates given with --crate are checked (vstd's
# own, verified by section verus-cargo, are not ours to change). An
# invocation without per-function data for a crate it should cover fails
# (a Verus that no longer reports it must not make the check pass).
#
# Usage:
#   rlimit_margin.sh [--config FILE] [--crate NAME=SRC-DIR]... [--top N]
#                    [--tsv FILE] [--evidence FILE]
#                    INVOCATION=JSON[:CRATE,CRATE...]...
#     JSON is Verus' --output-json output (several objects for cargo);
#     the CRATEs it must report (default: every --crate).
#     Defaults for --crate: toit_spec, toit_verified_core and the
#     collector of the repository (`lib`: verified/gc/check.sh verifies it
#     under the default crate name).
#   rlimit_margin.sh --self-test   (needs Verus)
# Prints the top N (default 10) functions by share of their limit, the
# rlimit overrides with their use, and every failure. Exit status 0 when
# within the margin, 1 otherwise, 2 on usage errors.

set -u -o pipefail
export LC_ALL=C

VERIFIED="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SELF="$VERIFIED/tools/rlimit_margin.sh"
# Z3 resource units per rlimit "second" (Verus' rlimit attribute and
# --rlimit), and Verus' default limit.
UNITS=3000000
DEFAULT_RLIMIT=10

CONFIG="$VERIFIED/RLIMIT.toml"
CRATES=()
TOP=10
TSV=""
EVIDENCE=""
INVOCATIONS=()
SELF_TEST=0

usage() { sed -n '/^# Usage:/,/^# within the margin/p' "$SELF" | sed 's/^# \{0,1\}//' >&2; exit 2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --config) shift; CONFIG="$1" ;;
    --crate) shift; CRATES+=("$1") ;;
    --top) shift; TOP="$1" ;;
    --tsv) shift; TSV="$1" ;;
    --evidence) shift; EVIDENCE="$1" ;;
    --self-test) SELF_TEST=1 ;;
    -h|--help) usage ;;
    -*) echo "rlimit_margin.sh: unknown option $1" >&2; usage ;;
    *=*) INVOCATIONS+=("$1") ;;
    *) echo "rlimit_margin.sh: not INVOCATION=JSON: $1" >&2; usage ;;
  esac
  shift
done

# --- The check -------------------------------------------------------------------

# Prints `crate<TAB>module path<TAB>name<TAB>N<TAB>file:line` for every
# `#[verifier::rlimit(N)]` of the crate's sources, and
# `ERROR<TAB>message` for one that is not followed by a function.
scan_rlimits() {  # CRATE SRC-DIR
  local crate="$1" src="$2" f rel mod
  while IFS= read -r f; do
    rel="${f#"$src"/}"
    mod="${rel%.rs}"
    mod="${mod%/mod}"
    [ "$mod" = lib ] && mod=""
    mod="${mod//\//::}"
    awk -v crate="$crate" -v mod="$mod" -v file="$f" '
      function emit(line, name) { printf "%s\t%s\t%s\t%s\t%s:%d\n", crate, mod, name, pending, file, at; pending = "" }
      {
        line = $0
        if (match(line, /#\[verifier::rlimit\([^)]*\)\]/)) {
          if (pending != "") { printf "ERROR\t%s:%d: two rlimit attributes for one item\n", file, at }
          attr = substr(line, RSTART, RLENGTH)
          gsub(/^#\[verifier::rlimit\(|\)\]$/, "", attr)
          pending = attr; at = NR
          line = substr(line, RSTART + RLENGTH)
        }
        if (pending == "") next
        if (match(line, /(^|[^A-Za-z0-9_])fn +[A-Za-z0-9_]+/)) {
          name = substr(line, RSTART, RLENGTH); sub(/.*fn +/, "", name)
          emit(line, name); next
        }
        if (line ~ /^[ \t]*$/ || line ~ /^[ \t]*(#\[|\/\/)/ || line ~ /^[ \t]*(pub(\([a-z]+\))? +)?(proof|open|closed|spec|exec|broadcast|const|unsafe|extern|"C"| )*[ \t]*$/) next
        printf "ERROR\t%s:%d: rlimit attribute not followed by a function\n", file, at; pending = ""
      }
      END { if (pending != "") printf "ERROR\t%s:%d: rlimit attribute at the end of the file\n", file, at }
    ' "$f"
  done < <(find "$src" -name '*.rs' | sort)
}

# Reads CONFIG: prints `threshold<TAB>P` and `allow<TAB>function<TAB>Q<TAB>reason`,
# or `ERROR<TAB>message`.
read_config() {
  awk '
    function val(s) { sub(/^[^=]*=[ \t]*/, "", s); sub(/[ \t]+#.*$/, "", s); gsub(/^"|"$/, "", s); return s }
    function flush() {
      if (!inallow) return
      if (fn == "" || q == "" || reason == "") printf "ERROR\tallow-list entry ending at line %d: function, max_percent and reason are required\n", NR
      else printf "allow\t%s\t%s\t%s\n", fn, q, reason
      fn = ""; q = ""; reason = ""
    }
    /^[ \t]*(#|$)/ { next }
    /^\[\[allow\]\]/ { flush(); inallow = 1; next }
    /^threshold_percent[ \t]*=/ { printf "threshold\t%s\n", val($0); next }
    inallow && /^function[ \t]*=/ { fn = val($0); next }
    inallow && /^max_percent[ \t]*=/ { q = val($0); next }
    inallow && /^reason[ \t]*=/ { reason = val($0); next }
    { printf "ERROR\tline %d not understood: %s\n", NR, $0 }
    END { flush() }
  ' "$1"
}

run_check() {
  if ! command -v jq > /dev/null; then
    echo "FAIL: rlimit margin: jq is not installed"
    return 1
  fi
  if [ ${#CRATES[@]} -eq 0 ]; then
    CRATES=("toit_spec=$VERIFIED/spec/src" "toit_verified_core=$VERIFIED/core/src" "lib=$VERIFIED/gc/src")
  fi
  if [ ${#INVOCATIONS[@]} -eq 0 ]; then
    echo "rlimit_margin.sh: no invocations given" >&2
    return 2
  fi
  if [ ! -f "$CONFIG" ]; then
    echo "FAIL: rlimit margin: no configuration $CONFIG"
    return 1
  fi
  local work
  work="$(mktemp -d "${TMPDIR:-/tmp}/rlimit-margin.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -rf '$work'" RETURN
  local bad=0 c name src inv json want
  local crate_names=()
  for c in "${CRATES[@]}"; do crate_names+=("${c%%=*}"); done

  read_config "$CONFIG" > "$work/config"
  if grep -q '^ERROR' "$work/config"; then
    sed -n 's/^ERROR\t/FAIL: '"$(basename "$CONFIG")"': /p' "$work/config"
    bad=1
  fi
  local threshold
  threshold="$(awk -F'\t' '$1 == "threshold" {print $2}' "$work/config" | tail -1)"
  if ! [[ "$threshold" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    echo "FAIL: $(basename "$CONFIG"): no threshold_percent"
    return 1
  fi

  : > "$work/limits"
  for c in "${CRATES[@]}"; do
    name="${c%%=*}"; src="${c#*=}"
    scan_rlimits "$name" "$src" >> "$work/limits"
  done
  if grep -q '^ERROR' "$work/limits"; then
    sed -n 's/^ERROR\t/FAIL: /p' "$work/limits"
    bad=1
    grep -v '^ERROR' "$work/limits" > "$work/limits.ok"; mv "$work/limits.ok" "$work/limits"
  fi
  if awk -F'\t' '$4 !~ /^[0-9]+(\.[0-9]+)?$/' "$work/limits" | grep -q .; then
    awk -F'\t' '$4 !~ /^[0-9]+(\.[0-9]+)?$/ {printf "FAIL: %s: rlimit(%s) has no margin to check\n", $5, $4}' "$work/limits"
    bad=1
  fi

  # The rows: invocation, function, units, success (the largest units of a
  # function reported more than once).
  : > "$work/rows"
  for inv in "${INVOCATIONS[@]}"; do
    name="${inv%%=*}"; json="${inv#*=}"; want=""
    case "$json" in *:*) want="${json##*:}"; json="${json%:*}" ;; esac
    [ -n "$want" ] || want="$(IFS=,; echo "${crate_names[*]}")"
    if [ ! -s "$json" ]; then
      echo "FAIL: $name: no Verus JSON output ($json)"
      bad=1
      continue
    fi
    if ! jq -r --arg inv "$name" 'select(.["times-ms"]) | .["times-ms"].smt["smt-run-module-times"][]?
          | .["function-breakdown"][]? | [$inv, .function, .rlimit, .success] | @tsv' "$json" > "$work/inv" 2> "$work/jq.err"; then
      echo "FAIL: $name: cannot read $json: $(head -1 "$work/jq.err")"
      bad=1
      continue
    fi
    IFS=, read -r -a wanted <<< "$want"
    for c in "${wanted[@]}"; do
      if ! grep -q "^$name	$c::" "$work/inv"; then
        echo "FAIL: $name: no per-function resource units of crate $c in $json (Verus must run with --output-json --time-expanded)"
        bad=1
      fi
    done
    awk -F'\t' -v crates="$(IFS=,; echo "${crate_names[*]}")" '
      BEGIN { n = split(crates, cs, ","); for (i = 1; i <= n; i++) ours[cs[i]] = 1 }
      { split($2, p, "::"); if (!(p[1] in ours)) next
        k = $1 "\t" $2
        if (!(k in u) || $3 + 0 > u[k] + 0) { u[k] = $3; s[k] = $4 } else if ($4 != "true") s[k] = $4 }
      END { for (k in u) printf "%s\t%s\t%s\n", k, u[k], s[k] }
    ' "$work/inv" >> "$work/rows"
  done

  # Limits and shares: invocation, function, units, limit units, percent,
  # success, the attribute's location (or "-").
  awk -F'\t' -v units="$UNITS" -v deflt="$DEFAULT_RLIMIT" -v out="$work/matched" '
    FILENAME == ARGV[1] {
      na++; ac[na] = $1; am[na] = $2; an[na] = $3; al[na] = $4; aloc[na] = $5
      next
    }
    {
      n = split($2, p, "::"); lim = deflt; loc = "-"; hits = 0
      for (i = 1; i <= na; i++) {
        if (p[1] != ac[i] || p[n] != an[i]) continue
        k = (am[i] == "" ? 0 : split(am[i], m, "::"))
        if (n != k + 2 && n != k + 3) continue
        ok = 1
        for (j = 1; j <= k; j++) if (p[j + 1] != m[j]) { ok = 0; break }
        if (!ok) continue
        if (hits && al[i] != lim) { printf "AMBIGUOUS\t%s\t%s\t%s\n", $2, loc, aloc[i] }
        hits++; lim = al[i]; loc = aloc[i]; used[i] = 1
      }
      L = lim * units
      printf "%s\t%s\t%d\t%d\t%.6f\t%s\t%s\n", $1, $2, $3, L, 100 * $3 / L, $4, loc
    }
    END { for (i = 1; i <= na; i++) if (!(i in used)) printf "UNMATCHED\t%s\t%s::%s%s\n", aloc[i], ac[i], (am[i] == "" ? "" : am[i] "::"), an[i] > out }
  ' "$work/limits" "$work/rows" > "$work/table"
  touch "$work/matched"
  if grep -q '^AMBIGUOUS' "$work/table"; then
    awk -F'\t' '$1 == "AMBIGUOUS" {printf "FAIL: %s matches two rlimit attributes with different limits (%s, %s)\n", $2, $3, $4}' "$work/table" | sort -u
    bad=1
    grep -v '^AMBIGUOUS' "$work/table" > "$work/table.ok"; mv "$work/table.ok" "$work/table"
  fi
  if [ -s "$work/matched" ]; then
    awk -F'\t' '{printf "FAIL: %s: the rlimit attribute matches no function reported by Verus (looked for %s)\n", $2, $3}' "$work/matched"
    bad=1
  fi
  sort -t"$(printf '\t')" -k5,5gr -k1,1 -k2,2 "$work/table" > "$work/sorted"
  [ -n "$TSV" ] && { printf 'invocation\tfunction\tunits\tlimit\tpercent\tsuccess\trlimit_attribute\n'; cat "$work/sorted"; } > "$TSV"

  # Verdicts.
  awk -F'\t' -v threshold="$threshold" -v cfg="$(basename "$CONFIG")" '
    FILENAME == ARGV[1] { if ($1 == "allow") { if ($2 in q) dup[$2] = 1; q[$2] = $3; reason[$2] = $4 } next }
    {
      if ($6 != "true") { printf "FAIL: %s: %s did not verify (%s of %s units)\n", $1, $2, $3, $4; bad = 1 }
      if (!($2 in maxp) || $5 + 0 > maxp[$2] + 0) { maxp[$2] = $5; maxinv[$2] = $1 }
      if ($5 + 0 <= threshold + 0) next
      if ($2 in q) {
        if ($5 + 0 > q[$2] + 0) { printf "FAIL: %s: %s used %.1f %% of its limit, more than the %s %% %s allows\n", $1, $2, $5, q[$2], cfg; bad = 1 }
      } else {
        printf "FAIL: %s: %s used %.1f %% of its limit (%d of %d units), above the threshold of %s %%\n", $1, $2, $5, $3, $4, threshold; bad = 1
      }
    }
    END {
      for (f in dup) { printf "FAIL: %s lists %s twice\n", cfg, f; bad = 1 }
      for (f in q) {
        if (q[f] + 0 <= threshold + 0 || q[f] + 0 >= 100) { printf "FAIL: %s: max_percent %s of %s is not between the threshold and 100\n", cfg, q[f], f; bad = 1 }
        if (!(f in maxp)) { printf "FAIL: %s: %s is reported by no invocation (stale entry)\n", cfg, f; bad = 1 }
        else if (maxp[f] + 0 <= threshold + 0) { printf "FAIL: %s: %s is within the threshold everywhere (at most %.1f %%, %s): remove the entry\n", cfg, f, maxp[f], maxinv[f]; bad = 1 }
      }
      exit bad
    }
  ' "$work/config" "$work/sorted" > "$work/verdicts"
  local vstatus=$?
  [ $vstatus -ne 0 ] && bad=1

  # Report.
  local ninv nfun
  ninv=$(cut -f1 "$work/sorted" | sort -u | wc -l)
  nfun=$(cut -f2 "$work/sorted" | sort -u | wc -l)
  {
    echo "rlimit margin: threshold $threshold % of each function's limit ($(basename "$CONFIG")); $nfun functions, $ninv invocations"
    cut -f1 "$work/sorted" | sort | uniq -c | awk '{printf "  %-22s %5d functions\n", $2, $1}'
    echo "top $TOP (share of the limit, units / limit, invocation, function):"
    awk -F'\t' -v top="$TOP" 'NR <= top { printf "  %5.1f %%  %11d / %10d  %-14s %s%s\n", $5, $3, $4, $1, $2, ($6 == "true" ? "" : "  FAILED") }' "$work/sorted"
  } > "$work/report"
  cat "$work/report"
  echo "rlimit overrides (N, the most any invocation used, share, the N that would leave the function at half its limit):"
  awk -F'\t' -v units="$UNITS" '
    $7 != "-" { if (!($7 in m) || $3 + 0 > m[$7] + 0) { m[$7] = $3; lim[$7] = $4; fn[$7] = $2; inv[$7] = $1 } }
    END {
      for (l in m) {
        n = lim[l] / units; need = 2 * m[l] / units; r = int(need); if (r < need) r++; if (r < 1) r = 1
        printf "  rlimit(%g) %5.1f %%  %11d  %-14s %s (%s)  half-limit N %d%s\n", n, 100 * m[l] / lim[l], m[l], inv[l], fn[l], l, r, (r * 4 <= n ? "  <- could be lowered" : "")
      }
    }' "$work/sorted" | sort -k3,3gr
  cat "$work/verdicts"
  if [ $bad -eq 0 ]; then
    echo "rlimit margin: passed (no function above $threshold % of its limit outside $(basename "$CONFIG"))" | tee -a "$work/report"
  else
    echo "rlimit margin: FAILED" | tee -a "$work/report"
    cat "$work/verdicts" >> "$work/report"
  fi
  [ -n "$EVIDENCE" ] && cp "$work/report" "$EVIDENCE"
  return $bad
}

# --- Self-test -------------------------------------------------------------------

# A scratch crate verified with Verus: one cheap lemma and one deliberately
# expensive one, measured first and then given a limit it uses about 75 %
# of (it still verifies); the check must fail on it and pass once it is
# allowed. Then synthetic outputs for the other verdicts.
self_test() {
  # The pinned Verus (verified/VERUS-PIN), unless VERUS names one.
  local verus="${VERUS:-}" t n=0 failed=0 vdir
  if [ -z "$verus" ]; then
    if ! vdir="$("$VERIFIED/tools/verus_pinned.sh")"; then
      echo "FAIL  self-test: the pinned Verus cannot be located (verified/tools/verus_pinned.sh)"
      return 1
    fi
    verus="$vdir/verus"
    export VERUS_Z3_PATH="$vdir/z3"
  fi
  local tmp
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/rlimit-margin-self-test.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  expect() {  # NAME EXPECTED-STATUS GREP-PATTERN ARGS...
    local what="$1" want="$2" pat="$3" got; shift 3
    n=$((n + 1))
    "$SELF" "$@" > "$tmp/out" 2>&1
    got=$?
    if [ "$got" = "$want" ] && grep -qE -- "$pat" "$tmp/out"; then
      echo "ok    self-test $what (exit $got)"
    else
      echo "FAIL  self-test $what: exit $got (expected $want), output must match: $pat"
      sed 's/^/      /' "$tmp/out"
      failed=1
    fi
  }
  if ! command -v "$verus" > /dev/null; then
    echo "FAIL  self-test: no Verus ($verus)"
    return 1
  fi
  mkdir -p "$tmp/src/sub"
  local hard='
    #[verifier::nonlinear]
    proof fn expensive(a: int, b: int)
        requires 0 <= a <= 10, 0 <= b <= 10,
        ensures (a * b) % 7 == ((a % 7) * (b % 7)) % 7,
    {}'
  printf 'use vstd::prelude::*;\npub mod sub;\nverus! {\nproof fn cheap(x: int) ensures x + 0 == x {}\n}\n' > "$tmp/src/lib.rs"
  printf 'use vstd::prelude::*;\nverus! {\n#[verifier::rlimit(1)]%s\n}\n' "$hard" > "$tmp/src/sub.rs"
  (cd "$tmp" && "$verus" --crate-type=lib --crate-name scratch src/lib.rs --output-json --time-expanded) > "$tmp/m.json" 2> "$tmp/m.err"
  local units
  units="$(jq -r '.["times-ms"].smt["smt-run-module-times"][]?["function-breakdown"][]? | select(.function == "scratch::sub::expensive") | .rlimit' "$tmp/m.json" 2> /dev/null)"
  if ! [[ "$units" =~ ^[0-9]+$ ]] || [ "$units" -lt 100000 ]; then
    echo "FAIL  self-test: the expensive lemma did not verify with rlimit(1) or reported no units ($units)"
    cat "$tmp/m.err"
    return 1
  fi
  # A limit the lemma uses about 75 % of.
  local r
  r="$(awk -v u="$units" -v k="$UNITS" 'BEGIN { printf "%.6f", u / 0.75 / k }')"
  printf 'use vstd::prelude::*;\nverus! {\n#[verifier::rlimit(%s)]%s\n}\n' "$r" "$hard" > "$tmp/src/sub.rs"
  (cd "$tmp" && "$verus" --crate-type=lib --crate-name scratch src/lib.rs --output-json --time-expanded) > "$tmp/v.json" 2> "$tmp/v.err"
  if ! jq -e '.["verification-results"].errors == 0' "$tmp/v.json" > /dev/null 2>&1; then
    echo "FAIL  self-test: the expensive lemma failed with rlimit($r) (it used $units units with rlimit(1))"
    cat "$tmp/v.err"
    return 1
  fi
  echo "      the expensive lemma: $units units; verified with rlimit($r), about 75 % of it"
  printf 'threshold_percent = 50\n' > "$tmp/cfg-plain.toml"
  printf 'threshold_percent = 50\n\n[[allow]]\nfunction = "scratch::sub::expensive"\nmax_percent = 90\nreason = "self-test"\n' > "$tmp/cfg-allow.toml"
  printf 'threshold_percent = 50\n\n[[allow]]\nfunction = "scratch::sub::expensive"\nmax_percent = 60\nreason = "self-test"\n' > "$tmp/cfg-low.toml"
  printf 'threshold_percent = 50\n\n[[allow]]\nfunction = "scratch::cheap"\nmax_percent = 90\nreason = "self-test"\n' > "$tmp/cfg-stale.toml"
  printf 'threshold_percent = 0.0000001\n' > "$tmp/cfg-zero.toml"
  printf 'threshold_percent = 90\n' > "$tmp/cfg-high.toml"
  local c=(--crate "scratch=$tmp/src")
  expect "expensive lemma over the threshold" 1 'scratch::sub::expensive used 7[0-9]\.[0-9] % of its limit.*above the threshold of 50 %' \
    --config "$tmp/cfg-plain.toml" "${c[@]}" scratch="$tmp/v.json"
  expect "expensive lemma allowed" 0 'rlimit margin: passed' --config "$tmp/cfg-allow.toml" "${c[@]}" scratch="$tmp/v.json"
  expect "expensive lemma above its allowance" 1 'more than the 60 % cfg-low.toml allows' --config "$tmp/cfg-low.toml" "${c[@]}" scratch="$tmp/v.json"
  expect "stale allow-list entry" 1 'scratch::cheap is within the threshold everywhere' --config "$tmp/cfg-stale.toml" "${c[@]}" scratch="$tmp/v.json" scratch2="$tmp/v.json"
  expect "lowered threshold" 1 'scratch::cheap used .* above the threshold' --config "$tmp/cfg-zero.toml" "${c[@]}" scratch="$tmp/v.json"
  expect "within a high threshold, override reported" 0 'rlimit\(0\.[0-9]+\) +7[0-9]\.[0-9] %' --config "$tmp/cfg-high.toml" "${c[@]}" scratch="$tmp/v.json"
  # The first run: rlimit(1), well within.
  printf 'use vstd::prelude::*;\nverus! {\n#[verifier::rlimit(1)]%s\n}\n' "$hard" > "$tmp/src/sub.rs"
  expect "within the margin" 0 'rlimit margin: passed' --config "$tmp/cfg-plain.toml" "${c[@]}" scratch="$tmp/m.json"
  # Synthetic outputs.
  printf '{"times-ms":{"smt":{"smt-run-module-times":[{"function-breakdown":[{"function":"scratch::cheap","rlimit":10,"success":true},{"function":"scratch::sub::expensive","rlimit":3000000,"success":false}]}]}}}\n' > "$tmp/fail.json"
  expect "a function that did not verify" 1 'scratch::sub::expensive did not verify' --config "$tmp/cfg-allow.toml" "${c[@]}" scratch="$tmp/fail.json"
  printf '{"verification-results":{"verified":1,"errors":0}}\n' > "$tmp/nodata.json"
  expect "no per-function data" 1 'no per-function resource units of crate scratch' --config "$tmp/cfg-plain.toml" "${c[@]}" scratch="$tmp/nodata.json"
  expect "missing output" 1 'no Verus JSON output' --config "$tmp/cfg-plain.toml" "${c[@]}" scratch="$tmp/none.json"
  printf 'use vstd::prelude::*;\nverus! {\n#[verifier::rlimit(1)]\nproof fn renamed() {}\n}\n' > "$tmp/src/sub.rs"
  expect "rlimit attribute matching no function" 1 'the rlimit attribute matches no function' --config "$tmp/cfg-high.toml" "${c[@]}" scratch="$tmp/m.json"
  printf 'use vstd::prelude::*;\nverus! {\n#[verifier::rlimit(1)]\nstruct S {}\n}\n' > "$tmp/src/sub.rs"
  expect "rlimit attribute not on a function" 1 'rlimit attribute not followed by a function' --config "$tmp/cfg-high.toml" "${c[@]}" scratch="$tmp/m.json"
  printf 'threshold_percent = 50\n[[allow]]\nfunction = "scratch::cheap"\nmax_percent = 90\n' > "$tmp/cfg-noreason.toml"
  printf 'use vstd::prelude::*;\nverus! {\n#[verifier::rlimit(1)]%s\n}\n' "$hard" > "$tmp/src/sub.rs"
  expect "allow-list entry without a reason" 1 'function, max_percent and reason are required' --config "$tmp/cfg-noreason.toml" "${c[@]}" scratch="$tmp/m.json"
  if [ $failed -ne 0 ]; then
    echo "rlimit margin self-test: FAILED"
    return 1
  fi
  echo "rlimit margin self-test: $n cases passed"
}

if [ "$SELF_TEST" = 1 ]; then
  self_test
  exit $?
fi
run_check
exit $?
