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

# No model-checker job calls a function that lost its body (README, "Known
# model-checker pitfalls"). ESBMC gives the call of a function without a body
# an arbitrary result and no effects, with a warning in the job's log only. A
# harness that extracts functions of src/ depends on the names they call: a
# function split or renamed there leaves the new callee without a body here,
# and the job passes without the code it is about. An input that does not
# compile fails too (run.sh --list does not compile it).
#
# For every model-checker entry (run.sh --list; jobs, findings and mutants)
# the input is compiled with Clang as the entry gives it (its harness, -I,
# -D and word width), and the functions and objects are listed that main or
# a static initializer reaches in the call graph and that have no
# definition. Each must be in mc-no-body.txt, for its harness, with the
# reason why the harness leaves it out; an entry no input uses is stale and
# fails too. An OBJECT the harness itself (or a harness it includes) declares
# `extern` (an arbitrary object, on purpose) needs no entry; a function
# always does.
#
# Limits: names are compared without parameters (an overload that lost its
# body beside one listed is not seen); a virtual function counts as reached
# with its class's table; what a stub leaves out is not judged.
#
# Usage: mc-callee-check.sh [--list FILE] [--work DIR] [--jobs N] [--partial]
#                           [--print] [--self-test]
#   --list FILE  a run.sh --list output (default: list anew).
#   --partial    the listing is not the whole one: stale entries are ignored.
#   --print      print "KIND NAME HARNESS" (KIND f, a function, or o, an
#                object) for everything without a body, and stop.
# Exit status: 0 when every name is listed; 1 otherwise.

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
WORK="$ACXX_WORK/mc-callee"
LISTING=""
NJOBS="${DEVICE_MC_JOBS:-8}"
PARTIAL=0
PRINT=0
SELF_TEST=0
TABLE="${MC_NO_BODY_TABLE:-$ANNOTATED_DIR/mc-no-body.txt}"
while [ $# -gt 0 ]; do
  case "$1" in
    --list) shift; LISTING="$1" ;;
    --work) shift; WORK="$1" ;;
    --jobs) shift; NJOBS="$1" ;;
    --partial) PARTIAL=1 ;;
    --print) PRINT=1 ;;
    --self-test) SELF_TEST=1 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
CLANG="${CLANG:-clang}"
mkdir -p "$WORK" && WORK=$(cd "$WORK" && pwd)
start=$(date +%s)
if [ -z "$LISTING" ]; then
  # The listing's inputs (the extractions, the mutants' copies of src/) in a
  # work directory of this check's own, WORK/work/list: the check compiles
  # them after the listing, while another check of the gate may list anew
  # (run.sh --list empties ACXX_WORK/list first).
  LISTING="$WORK/jobs.tsv"
  ACXX_WORK="$WORK/work" "$ANNOTATED_DIR/run.sh" --list > "$LISTING" 2> "$WORK/list.log" || { echo "FAIL  run.sh --list (see $WORK/list.log)"; exit 1; }
fi
# ESBMC's intrinsics as declarations, for compiling the harnesses with Clang.
cat > "$WORK/esbmc_intrinsics.h" <<'EOF'
#ifdef __cplusplus
extern "C" {
void __ESBMC_assert(bool c, const char* msg);
void __ESBMC_assume(bool c);
bool __ESBMC_same_object(const void* a, const void* b);
}
#else
void __ESBMC_assert(_Bool c, const char* msg);
void __ESBMC_assume(_Bool c);
_Bool __ESBMC_same_object(const void* a, const void* b);
#endif
EOF

# undefined.awk FILE.ll: what main and the static initializers reach and the
# unit only declares.
cat > "$WORK/undefined.awk" <<'EOA'
function refs(line, from,   m) {
  while (match(line, /@("[^"]+"|[-A-Za-z$._0-9]+)/, m)) { edge[from] = edge[from] SUBSEP m[1]; line = substr(line, RSTART + RLENGTH) }
}
/^define / { match($0, /@("[^"]+"|[-A-Za-z$._0-9]+)\(/, m); cur = m[1]; defined[cur] = infn = 1; next }
infn { refs($0, cur); if ($0 ~ /^}/) infn = 0; next }
/^declare / { match($0, /@("[^"]+"|[-A-Za-z$._0-9]+)\(/, m); und[m[1]] = "f"; next }
/^@/ { match($0, /^@("[^"]+"|[-A-Za-z$._0-9]+)/, m); g = m[1]; if (substr($0, RLENGTH + 1) ~ /^ = ([a-z_]+(\([^)]*\))? )*(external|extern_weak) /) und[g] = "o"; else refs(substr($0, RLENGTH + 1), g) }
END {
  queue[0] = "main"; queue[1] = "llvm.global_ctors"; n = 2; seen["main"] = seen["llvm.global_ctors"] = 1
  for (i = 0; i < n; i++) { k = split(edge[queue[i]], e, SUBSEP); for (j = 2; j <= k; j++) if (!(e[j] in seen)) { seen[e[j]] = 1; queue[n++] = e[j] } }
  if (!("main" in defined)) exit 3
  for (i = 0; i < n; i++) if ((queue[i] in und) && queue[i] !~ /^"?llvm\./) print und[queue[i]], queue[i]
}
EOA

# The words of an entry that make its input, and an entry that has it.
units() {
  awk -F'\t' '$3 ~ /^(job|finding|mutant)$/ {
    n = split($4, w, " "); key = ""
    for (i = 2; i <= n; i++) if (w[i] ~ /^(-I|-D|-U|-W|-f|--32$|--64$)/ || w[i] ~ /\.(cc|c|i)$/) key = key " " w[i]
    if (!(key in seen)) { seen[key] = 1; print $1 "\t" $4 } }' "$1"
}

# names NAME COMMAND OUT: OUT gets "KIND NAME HARNESS ENTRY" lines, or
# "error ENTRY" (Clang's output of both attempts kept in OUT.err).
names() {
  local name="$1" cmdline="$2" out="$3" w words=() args=() input="" harness lang=c++ std=-std=c++11 target=x86_64-linux-gnu pre ok=0
  [[ "$name" == */ILP32* ]] && target=i686-linux-gnu
  eval "words=($cmdline)"
  for w in "${words[@]:1}"; do
    case "$w" in
      -I*|-D*|-U*|-Wp,*|-funsigned-char) args+=("$w") ;;
      --32) target=i686-linux-gnu ;;
      --64) target=x86_64-linux-gnu ;;
      *.cc|*.c|*.i) [ -z "$input" ] && input="$w" ;;
    esac
  done
  harness=$(basename "$input")
  [[ "$input" == *.c ]] && { lang=c; std=-std=gnu11; }
  [[ "$input" == *.i ]] && { lang=cpp-output; std=-std=gnu11; }
  # (As mc-pitfall-check.sh: stdlib.h first for a harness that renames malloc
  # or free by a macro. CBMC takes its own functions undeclared.)
  : > "$out.err"
  for pre in "" stdlib.h; do
    local includes=(-include "$WORK/esbmc_intrinsics.h")
    [ -n "$pre" ] && includes=(-include "$pre" "${includes[@]}")
    [ "$lang" = cpp-output ] && includes=()
    echo "--- $CLANG${pre:+ -include $pre} $input" >> "$out.err"
    if (cd "$ANNOTATED_DIR" && "$CLANG" -x "$lang" "$std" --target="$target" -O0 -S -emit-llvm -Xclang -disable-llvm-passes -w \
          -Wno-error=implicit-function-declaration -Wno-error=incompatible-pointer-types -Wno-error=int-conversion \
          -fno-exceptions -fno-threadsafe-statics "${includes[@]}" "${args[@]}" "$input" -o "$out.ll") 2>> "$out.err"; then
      awk -f "$WORK/undefined.awk" "$out.ll" > "$out.raw" && { ok=1; break; }
      echo "undefined.awk: exit status $? (3: the unit defines no main)" >> "$out.err"
    fi
  done
  rm -f "$out.ll"
  [ $ok = 1 ] || { echo "error $name $out.err" > "$out"; return 0; }
  # The demangled name without parameters, blanks as "_".
  local path="$input"
  [[ "$input" == /* ]] || path="$ANNOTATED_DIR/$input"
  paste -d' ' <(cut -d' ' -f1 "$out.raw") <(cut -d' ' -f2- "$out.raw" | tr -d '"' | c++filt) |
    sed -E 's/\(anonymous namespace\)/{anonymous}/g; s/operator\(\)/operator{}/; s/\(.*$//; s/ /\t/; s/ /_/g; s/\t/ /' | sort -u |
    awk -v h="$harness" -v e="$name" -v src="$path" '
      # (The harness, and a harness it includes: heap_quota_rust_page_minor.cc.)
      # Of an `extern` line the declared names only: without its comment, of
      # each declarator the last word.
      function externs(file,   l, k, i, x, m, d) {
        d = file; sub(/[^\/]*$/, "", d)
        while ((getline l < file) > 0) {
          if (match(l, /^#include "([^"\/]*\.(cc|c))"/, m)) externs(d m[1])
          else if (l ~ /^[ \t]*extern[ \t]/ && l !~ /\(/) {
            sub(/\/\/.*/, "", l); gsub(/\/\*[^*]*\*\/|\[[^\]]*\]/, " ", l); gsub(/[;*&]/, " ", l)
            k = split(l, x, ","); for (i = 1; i <= k; i++) if (match(x[i], /[A-Za-z_][A-Za-z_0-9]*[ \t]*$/)) { m[0] = substr(x[i], RSTART); sub(/[ \t]*$/, "", m[0]); ext[m[0]] = 1 }
          }
        }
        close(file)
      }
      BEGIN { externs(src) }
      # (A qualified name only in the namespace toit: C::n is a class member,
      # which no `extern` line declares.)
      { base = $2; sub(/^toit::/, "", base); if ($1 == "o" && (base in ext)) next; print $1, $2, h, e }' > "$out"
  rm -f "$out.raw" "$out.err"
}
export -f names
export WORK ANNOTATED_DIR CLANG

# check LISTING OUT: compile and compare; returns 1 if something is wrong.
check() {
  local listing="$1" out="$2" d="$2.units" status=0 n
  rm -rf "$d"
  mkdir -p "$d"
  units "$listing" > "$d/units.tsv"
  [ -s "$d/units.tsv" ] || { echo "FAIL  mc-callee: no model-checker entry in $listing"; return 1; }
  awk -F'\t' '{ print NR "\t" $1 "\t" $2 }' "$d/units.tsv" |
    xargs -d '\n' -P "$NJOBS" -I{} bash -c 'IFS=$'"'"'\t'"'"' read -r i n c <<< "$1"; names "$n" "$c" "'"$d"'/$i.txt"' _ {}
  n=$(find "$d" -name '*.txt' | wc -l)
  [ "$n" = "$(wc -l < "$d/units.tsv")" ] || { echo "FAIL  mc-callee: $n results for $(wc -l < "$d/units.tsv") inputs"; status=1; }
  find "$d" -name '*.txt' -exec cat {} + | sort > "$out"
  # An input that does not compile: Clang's output stays in its .err file, the
  # first lines of the first ten in the log.
  local errors
  errors=$(awk '$1 == "error"' "$out" | wc -l)
  if [ "$errors" -gt 0 ]; then
    status=1
    echo "FAIL  mc-callee: $errors of $(wc -l < "$d/units.tsv") inputs do not compile (Clang's output: $d/*.txt.err; of the first 10 below)"
    awk '$1 == "error" { print $2, $3 }' "$out" | {
      shown=0
      while read -r name err; do
        echo "FAIL  mc-callee: the input of $name does not compile"
        [ $shown -lt 10 ] || continue
        shown=$((shown + 1))
        echo "      clang: ($err)"
        grep -v -m4 '^--- ' "$err" | cut -c1-300 | sed 's/^/      clang: /'
      done
    }
  fi
  if [ $PRINT = 1 ]; then awk '$1 != "error" { print $1, $2, $3 }' "$out" | sort -u; return $status; fi
  # mc-no-body.txt: NAME HARNESS[,HARNESS...] KIND REASON; a "*" at the end of
  # a name, or as the harness, matches everything.
  awk -v table="$TABLE" -v partial="$PARTIAL" '
    function wrong(text) { print "FAIL  mc-callee: " text; bad = 1 }
    BEGIN {
      while ((getline l < table) > 0) if (l !~ /^#/ && l ~ /[^ ]/) {
        k = split(l, w, " ")
        if (w[3] !~ /^(library|any-result|no-effect|not-reached)$/ || k < 4) { wrong("mc-no-body.txt: " w[1] " has no kind (library, any-result, no-effect, not-reached) or no reason"); continue }
        m = split(w[2], h, ",")
        for (i = 1; i <= m; i++) {
          if ((w[1], h[i]) in entry) wrong("mc-no-body.txt: " w[1] " for " h[i] " is there twice")
          entry[w[1], h[i]] = 1
          if (w[1] ~ /\*$/) globs[substr(w[1], 1, length(w[1]) - 1), h[i]] = 1
        }
      }
    }
    function listed(name, harness,   g, p, r) {
      r = 0
      if ((name, harness) in entry) { used[name, harness] = 1; r = 1 }
      if ((name, "*") in entry) { used[name, "*"] = 1; r = 1 }
      for (g in globs) { split(g, p, SUBSEP); if (index(name, p[1]) == 1 && (p[2] == "*" || p[2] == harness)) { used[p[1] "*", p[2]] = 1; r = 1 } }
      return r
    }
    $1 == "error" { next }
    { key = $2 SUBSEP $3; if (key in seen) { if (key in miss) jobs[key]++; next }
      seen[key] = 1; pairs++
      if (!listed($2, $3)) { miss[key] = $4; jobs[key] = 1; order[++n] = key } }
    END {
      for (i = 1; i <= n; i++) { split(order[i], p, SUBSEP); wrong(p[1] " has no body in " p[2] " (" jobs[order[i]] " inputs, e.g. " miss[order[i]] "): extract it, stub it, or list it in mc-no-body.txt with a reason") }
      if (!partial) for (e in entry) if (!(e in used)) { split(e, p, SUBSEP); wrong("mc-no-body.txt: " p[1] " for " p[2] " matches nothing (stale: remove it)") }
      print "mc-callee: " pairs + 0 " names without a body by harness, " n + 0 " not listed"
      exit bad ? 1 : 0
    }' "$out" || status=1
  echo "mc-callee: $(wc -l < "$d/units.tsv") distinct inputs compiled"
  return $status
}

check "$LISTING" "$WORK/names.txt"
status=$?
[ $PRINT = 1 ] && exit $status
echo "mc-callee: $(( $(date +%s) - start )) s"
[ $status = 0 ] && echo "ok    mc-callee: every function without a body that a model-checker job reaches is listed with its reason"
[ $SELF_TEST = 1 ] || exit $status

# --- Self-test: a lost callee planted in the extracted text of a real job,
# and small inputs with one shape each.
selftest_failures=0
ST="$WORK/self-test"
rm -rf "$ST"
mkdir -p "$ST"
PARTIAL=1
# st LABEL LISTING EXPECT [TABLE]: EXPECT is a pattern the output must have, or
# "clean".
st() {
  local label="$1" listing="$2" expect="$3" out ok=0
  TABLE="${4:-$ST/table.txt}"
  out=$(check "$listing" "$ST/names.txt" 2>&1)
  if [ "$expect" = clean ]; then
    grep -q '^FAIL' <<< "$out" || ok=1
  else
    grep -qE "^FAIL .*$expect" <<< "$out" && ok=1
  fi
  if [ $ok = 1 ]; then echo "self-test ok    mc-callee: $label"; else
    echo "self-test FAIL  mc-callee: $label"; sed 's/^/    /' <<< "$out" | head -5; selftest_failures=$((selftest_failures + 1)); fi
}
# small LABEL-FILE TEXT: a harness of its own, and its listing.
small() {
  printf '%s\n' "$2" > "$ST/$1.cc"
  printf '%s/ILP32\tfast\tjob\tesbmc %s --32\n' "$1" "$ST/$1.cc" > "$ST/$1.tsv"
}
REAL_TABLE="$TABLE"
base=$(awk -F'\t' '$1 == "timer-arm/ILP32" { print $4 }' "$LISTING")
inc=$(grep -oE -- '-I *[^ ]*/timer-arm-32( |$)' <<< "$base" | sed 's/^-I *//; s/ $//' | head -1)
if [ -z "$inc" ] || [ ! -f "$inc/timer_queue.inc" ]; then
  echo "self-test FAIL  mc-callee: no extracted text of the job timer-arm/ILP32 in the listing"
  exit 1
fi
printf 'timer-arm/ILP32\tfast\tjob\t%s\n' "$base" > "$ST/real.tsv"
st "the real job is clean" "$ST/real.tsv" clean "$REAL_TABLE"
mkdir -p "$ST/inc"
awk '/^void TimerEventSource::on_unregister_resource\(Locker& locker, Resource\* r\) \{$/ { print "extern void mc_callee_selftest_lost();"; print; print "  mc_callee_selftest_lost();"; next } { print }' \
  "$inc/timer_queue.inc" > "$ST/inc/timer_queue.inc"
printf 'timer-arm/ILP32\tfast\tjob\t%s\n' "${base//"$inc"/"$ST/inc"}" > "$ST/lost.tsv"
st "a callee without a body in an extracted function" "$ST/lost.tsv" "mc_callee_selftest_lost has no body in timer_arm.cc" "$REAL_TABLE"
: > "$ST/table.txt"
small function 'extern int lost(int); int main() { return lost(1); }'
st "a function the harness itself declares extern" "$ST/function.tsv" "lost has no body in function.cc"
small object $'extern int subject;\nint main() { return subject; }'
st "an object the harness itself declares extern" "$ST/object.tsv" clean
small comment $'struct C { static int n; };\nextern int k; // n\nint main() { return C::n; }'
st "a class member whose name is only in an extern line's comment" "$ST/comment.tsv" "C::n has no body in comment.cc"
small named $'struct n {};\nextern n k;\nstruct C { static int n; };\nint main() { return C::n; }'
st "a class member whose name is the type of an extern object" "$ST/named.tsv" "C::n has no body in named.cc"
small several $'namespace toit {\nextern int one, *two, three[3];\n}\nint main() { return toit::one + *toit::two + toit::three[1]; }'
st "several objects of one extern line, in the namespace toit" "$ST/several.tsv" clean
printf 'extern int hidden;\n' > "$ST/hidden.h"
small included $'#include "hidden.h"\nint main() { return hidden; }'
st "an object only an included file declares" "$ST/included.tsv" "hidden has no body in included.cc"
small unreached 'extern int lost(int); int unused() { return lost(1); } int main() { return 0; }'
st "a function main does not reach" "$ST/unreached.tsv" clean
small static 'extern int lost(int); static int start = lost(1); int main() { return 0; }'
st "a function a static initializer calls" "$ST/static.tsv" "lost has no body in static.cc"
small member 'struct C { int once(); int run() { return once(); } }; int main() { C c; return c.run(); }'
st "a member function that is only declared" "$ST/member.tsv" "C::once has no body in member.cc"
small broken 'int main() { return missing(); }'
st "an input that does not compile" "$ST/broken.tsv" "the input of broken/ILP32 does not compile"
printf 'lost function.cc any-result Planted.\n' > "$ST/listed.txt"
st "a listed function" "$ST/function.tsv" clean "$ST/listed.txt"
st "a function listed for another harness" "$ST/static.tsv" "lost has no body in static.cc" "$ST/listed.txt"
printf 'lost function.cc Planted without a kind.\n' > "$ST/nokind.txt"
st "an entry without its kind" "$ST/function.tsv" "lost has no kind" "$ST/nokind.txt"
printf 'lost function.cc any-result Planted.\ngone function.cc any-result Planted.\n' > "$ST/stale.txt"
PARTIAL=0
st "a stale entry" "$ST/function.tsv" "gone for function.cc matches nothing" "$ST/stale.txt"
if [ $selftest_failures -ne 0 ]; then
  echo "FAIL  mc-callee: $selftest_failures self-test cases failed"
  exit 1
fi
echo "ok    mc-callee self-test"
exit $status
