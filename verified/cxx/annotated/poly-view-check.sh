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

# No byte-level view of a polymorphic object in the model-checker harnesses
# but through the snapshot helper (README, "The device ABI"). ESBMC 8.6 lays
# out a class with virtual functions otherwise than Clang (the Itanium ABI):
# the members of Process from ObjectHeap::two_space_heap_ on sit at other
# offsets in ESBMC's memory model than Clang's offsetof says, at LP64 and
# ILP32 (branch audit/device-abi-layout), and sizeof is Clang's. A harness
# that reads such an object through its bytes, or bounds a copy or a
# comparison of it by sizeof, can miss members or read the wrong ones; the
# snapshot helper (harness/oom_clean.h, cxxv::Snapshot) covers ESBMC's own
# extent of the object (object + 1, asserted at most twice sizeof).
#
# For every model-checker job of kind `job` (run.sh --list), the harness is
# parsed as the job compiles it (its -I and -D options; i686 for a 32-bit
# job, x86_64 for a 64-bit one) and clang-query finds, in code located in
# verified/cxx/harness/ (a POLY class: one whose objects hold a vtable
# pointer: it or a base declares a virtual function, or a member or member
# array is POLY, nested up to six deep; Process is POLY through ObjectHeap,
# TwoSpaceHeap and OldSpace, three deep):
#   sizeof   sizeof of a POLY type or of an expression of one;
#   cast     an explicit cast (C style, static_cast, reinterpret_cast) of a
#            pointer to POLY to a pointer to a built-in type other than void
#            (char, the integer types: a byte or word view);
#   memfn    a call of memcpy, memcmp, memset or memmove (or their
#            builtins) with a pointer to POLY as an argument;
#   launder  a call of a function with a pointer to POLY converted (either
#            way) to a void pointer as an argument, where that function's
#            body casts a void pointer to a pointer to a built-in type other
#            than void or calls one of the mem functions (a byte view of the
#            argument inside the callee, one call deep).
# Allowed: everything inside the snapshot helper's own code (the class
# templates cxxv::Snapshot, cxxv::Words, cxxv::Bytes, cxxv::IsWordScalar and
# the functions of namespace cxxv), a sizeof written as the template
# argument of cxxv::Snapshot (Snapshot<sizeof(T)>: the helper takes ESBMC's
# extent) or as the size argument of malloc, calloc or realloc (the
# object's own storage: ESBMC's pointer checks flag a construction beyond
# it), the snapshot's constructor (a construction, not a call), and a line
# that carries a "poly-view: REASON" comment (listed in the output). Not
# views: a cast of the pointer to an integer or to void* (its address, for
# identity). Not detected: a view through an address that is cast back to a
# pointer after arithmetic, a byte view more than one call deep, and the
# VM's own code (not a harness's view: the proofs check its accesses by
# name).
#
# Usage: poly-view-check.sh [--list FILE] [--work DIR] [--jobs N] [--self-test]
#   --list FILE  a run.sh --list output (default: list anew).
# Exit status: 0 when no harness has such a view; 1 otherwise.

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
WORK="$ACXX_WORK/poly-view"
LISTING=""
NJOBS="${DEVICE_MC_JOBS:-8}"
SELF_TEST=0
while [ $# -gt 0 ]; do
  case "$1" in
    --list) shift; LISTING="$1" ;;
    --work) shift; WORK="$1" ;;
    --jobs) shift; NJOBS="$1" ;;
    --self-test) SELF_TEST=1 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
CLANG_QUERY="${CLANG_QUERY:-clang-query}"
command -v "$CLANG_QUERY" > /dev/null || { echo "FAIL  poly-view: $CLANG_QUERY is not installed (clang-tools)"; exit 1; }
mkdir -p "$WORK" && WORK=$(cd "$WORK" && pwd)
start=$(date +%s)
if [ -z "$LISTING" ]; then
  LISTING="$WORK/jobs.tsv"
  "$ANNOTATED_DIR/run.sh" --list > "$LISTING" 2> "$WORK/list.log" || { echo "FAIL  run.sh --list (see $WORK/list.log)"; exit 1; }
fi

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

# The matchers, one clang-query command each (KIND first).
HARNESS_FILES='isExpansionInFileMatching("/harness/[^/]+$")'
cat > "$WORK/matchers.txt" <<EOF
let poly0 cxxRecordDecl(anyOf(hasMethod(isVirtual()), isDerivedFrom(cxxRecordDecl(hasMethod(isVirtual())))))
let poly1 cxxRecordDecl(anyOf(poly0, isDerivedFrom(poly0), has(fieldDecl(hasType(hasUnqualifiedDesugaredType(anyOf(recordType(hasDeclaration(poly0)), arrayType(hasElementType(hasUnqualifiedDesugaredType(recordType(hasDeclaration(poly0))))))))))))
let poly2 cxxRecordDecl(anyOf(poly1, isDerivedFrom(poly1), has(fieldDecl(hasType(hasUnqualifiedDesugaredType(anyOf(recordType(hasDeclaration(poly1)), arrayType(hasElementType(hasUnqualifiedDesugaredType(recordType(hasDeclaration(poly1))))))))))))
let poly3 cxxRecordDecl(anyOf(poly2, isDerivedFrom(poly2), has(fieldDecl(hasType(hasUnqualifiedDesugaredType(anyOf(recordType(hasDeclaration(poly2)), arrayType(hasElementType(hasUnqualifiedDesugaredType(recordType(hasDeclaration(poly2))))))))))))
let poly4 cxxRecordDecl(anyOf(poly3, isDerivedFrom(poly3), has(fieldDecl(hasType(hasUnqualifiedDesugaredType(anyOf(recordType(hasDeclaration(poly3)), arrayType(hasElementType(hasUnqualifiedDesugaredType(recordType(hasDeclaration(poly3))))))))))))
let poly5 cxxRecordDecl(anyOf(poly4, isDerivedFrom(poly4), has(fieldDecl(hasType(hasUnqualifiedDesugaredType(anyOf(recordType(hasDeclaration(poly4)), arrayType(hasElementType(hasUnqualifiedDesugaredType(recordType(hasDeclaration(poly4))))))))))))
let poly cxxRecordDecl(anyOf(poly5, isDerivedFrom(poly5), has(fieldDecl(hasType(hasUnqualifiedDesugaredType(anyOf(recordType(hasDeclaration(poly5)), arrayType(hasElementType(hasUnqualifiedDesugaredType(recordType(hasDeclaration(poly5))))))))))))
let polyty hasUnqualifiedDesugaredType(recordType(hasDeclaration(poly)))
let polyptr hasType(hasUnqualifiedDesugaredType(pointerType(pointee(polyty))))
let helper anyOf(hasAncestor(cxxRecordDecl(matchesName("^::cxxv::(Snapshot|Words|Bytes|IsWordScalar)$"))), hasAncestor(functionDecl(matchesName("^::cxxv::"))))
let scalarptr hasUnqualifiedDesugaredType(pointerType(pointee(hasUnqualifiedDesugaredType(allOf(builtinType(), unless(voidType()))))))
let voidptr hasType(hasUnqualifiedDesugaredType(pointerType(pointee(hasUnqualifiedDesugaredType(voidType())))))
let memfn functionDecl(matchesName("(^|::)(__builtin_)?mem(cpy|cmp|set|move)$"))
let allocation hasParent(callExpr(callee(functionDecl(hasAnyName("malloc", "calloc", "realloc")))))
set output diag
set bind-root false
match unaryExprOrTypeTraitExpr(ofKind("UETT_SizeOf"), anyOf(hasArgumentOfType(polyty), has(expr(hasType(polyty)))), $HARNESS_FILES, unless(helper), unless(allocation)).bind("sizeof")
match explicitCastExpr(hasSourceExpression(ignoringParenImpCasts(polyptr)), hasDestinationType(scalarptr), $HARNESS_FILES, unless(helper)).bind("cast")
match callExpr(callee(memfn), hasAnyArgument(ignoringParenImpCasts(polyptr)), $HARNESS_FILES, unless(helper)).bind("memfn")
match callExpr(callee(functionDecl(hasBody(hasDescendant(stmt(anyOf(explicitCastExpr(hasSourceExpression(ignoringParenImpCasts(voidptr)), hasDestinationType(scalarptr)), callExpr(callee(memfn)))))))), hasAnyArgument(ignoringParens(castExpr(hasSourceExpression(ignoringParenImpCasts(polyptr)), voidptr))), $HARNESS_FILES, unless(helper)).bind("launder")
EOF

# query NAME COMMAND OUT: the views of one job's harness, "KIND FILE:LINE:COL"
# lines (OUT), or "error" when clang-query fails.
query() {
  local name="$1" cmdline="$2" out="$3" w words=() jargs=() harness="" target=--target=i686-linux-gnu lang=c++ std=-std=c++11
  eval "words=($cmdline)"
  for w in "${words[@]:1}"; do
    case "$w" in
      -DMBEDTLS_CONFIG_FILE=*) ;;
      -I*|-D*) jargs+=("$w") ;;
      -Wp,*) jargs+=("$w") ;;
      -funsigned-char) jargs+=("$w") ;;
      --64) target=--target=x86_64-linux-gnu ;;
      ../harness/*) harness="$ANNOTATED_DIR/$w" ;;
    esac
  done
  [ -n "$harness" ] || { : > "$out"; return 0; }
  [[ "$harness" == *.c ]] && { : > "$out"; return 0; }  # C has no classes
  local mbed="-DMBEDTLS_CONFIG_FILE=\"$REPO_ROOT/mbedtls/include/toit_config.h\""
  # (As device-mc-check.sh compiles the harnesses: no exceptions, no RTTI.)
  # clang-query also answers for a unit with errors: an error is a failure.
  # A harness that renames malloc or free by a macro before it includes the
  # VM (image_backing.cc) needs the C library's declarations first: a second
  # attempt with stdlib.h included before it.
  local pre attempt=0
  for pre in "" stdlib.h; do
    attempt=$((attempt + 1))
    local preinclude=()
    [ -n "$pre" ] && preinclude=(-include "$pre")
    if (cd "$ANNOTATED_DIR" && "$CLANG_QUERY" -f "$WORK/matchers.txt" "$harness" -- \
          "${preinclude[@]}" -include "$WORK/esbmc_intrinsics.h" -x "$lang" "$std" -w -fno-exceptions -fno-rtti "$target" \
          "${jargs[@]}" "$mbed") > "$out.raw" 2> "$out.err" && ! grep -qE ' (fatal )?error: ' "$out.err"; then
      break
    fi
    if [ $attempt = 2 ]; then
      echo "error $name" > "$out"
      return 0
    fi
  done
  # A diagnostic "FILE:LINE:COL: note: "KIND" binds here".
  sed -n 's|^\(.*\):\([0-9]*\):\([0-9]*\): note: "\([a-z]*\)" binds here$|\4 \1:\2:\3|p' "$out.raw" | sort -u > "$out"
}
export -f query
export WORK ANNOTATED_DIR REPO_ROOT CLANG_QUERY

# check LISTING OUT: the views in the jobs of LISTING (distinct command lines
# but the model checker's own options), the allowed ones taken out: OUT has
# "KIND FILE:LINE:COL JOB" lines. Returns 1 if a job does not parse or a
# view remains.
check() {
  local listing="$1" out="$2" d="$WORK/jobs-$(basename "$2" .txt)" status=0
  rm -rf "$d"
  mkdir -p "$d"
  # The key of a configuration: the harness, the width and the -I, -D, -W, -f
  # words (the words query reads).
  awk -F'\t' '$3 == "job" { n = split($4, w, " "); key = ""
                            for (i = 2; i <= n; i++) if (w[i] ~ /^(-I|-D|-W|-f|--32$|--64$|\.\.\/harness\/)/) key = key " " w[i]
                            if (!(key in seen)) { seen[key] = 1; print $1 "\t" $4 } }' "$listing" > "$d/jobs.tsv"
  awk -F'\t' '{ print NR "\t" $1 "\t" $2 }' "$d/jobs.tsv" |
    xargs -d '\n' -P "$NJOBS" -I{} bash -c 'IFS=$'"'"'\t'"'"' read -r i n c <<< "$1"; query "$n" "$c" "'"$d"'/$i.txt"; sed -i "s|\$| $n|" "'"$d"'/$i.txt"' _ {}
  : > "$out"; rm -f "$out.justified"
  local f kind loc job file line col text
  for f in "$d"/*.txt; do
    [ "$(basename "$f")" = jobs.tsv ] && continue
    while read -r kind loc job; do
      [ -n "$kind" ] || continue
      if [ "$kind" = error ]; then
        echo "FAIL  poly-view: the harness of $loc does not parse for clang-query (see $f.err)"
        status=1
        continue
      fi
      file="${loc%:*:*}"; line="${loc%:*}"; line="${line##*:}"; col="${loc##*:}"
      text=$(sed -n "${line}p" "$file")
      # Snapshot<sizeof(T)>: the helper's template argument.
      if [ "$kind" = sizeof ] && [[ "${text:0:$((col - 1))}" =~ Snapshot\<[[:space:]]*$ ]]; then continue; fi
      file=$(realpath -m "$file")
      # A line with its justification ("poly-view: REASON").
      if [[ "$text" == *"poly-view:"* ]]; then
        echo "$kind ${file#"$REPO_ROOT"/}:$line ${text#*poly-view: }" >> "$out.justified"
        continue
      fi
      echo "$kind ${file#"$REPO_ROOT"/}:$line:$col $job" >> "$out"
    done < "$f"
  done
  sort -u -k1,2 "$out" -o "$out"
  touch "$out.justified"
  sort -u "$out.justified" -o "$out.justified"
  while read -r kind loc reason; do
    echo "note  poly-view: $kind at $loc, justified: $reason"
  done < "$out.justified"
  local views
  views=$(wc -l < "$out")
  if [ "$views" -gt 0 ]; then
    echo "FAIL  poly-view: a harness views a polymorphic object through its bytes or its sizeof, not through cxxv::Snapshot (ESBMC lays such classes out otherwise than Clang; README, \"The device ABI\"):"
    while read -r kind loc job; do
      echo "  $kind at $loc (job $job): $(awk -v l="$(cut -d: -f2 <<< "$loc")" 'NR == l { gsub(/^[ \t]+/, ""); print; exit }' "$REPO_ROOT/${loc%%:*}")"
    done < "$out"
    status=1
  fi
  echo "poly-view: $(wc -l < "$d/jobs.tsv") distinct job configurations parsed, $views views of a polymorphic object outside the snapshot helper"
  return $status
}

check "$LISTING" "$WORK/views.txt"
status=$?
echo "poly-view: $(( $(date +%s) - start )) s"
[ $status = 0 ] && echo "ok    poly-view: no harness takes a byte-level or sizeof-based view of a polymorphic object but through cxxv::Snapshot"
[ $SELF_TEST = 1 ] || exit $status

# --- Self-test: a harness with each kind of view must be reported; one with
# only snapshots of a polymorphic object must not. The harnesses are planted
# in verified/cxx/harness/ for the run (removed afterwards), with the flags of
# a job whose harness builds a Process (timer-init/ILP32).
selftest_failures=0
base=$(awk -F'\t' '$1 == "timer-init/ILP32" { print $4 }' "$LISTING")
[ -n "$base" ] || { echo "self-test FAIL  poly-view: no job timer-init/ILP32 in the listing"; exit 1; }
plant="$ANNOTATED_DIR/../harness/poly_view_selftest_$$.cc"
trap 'rm -f "$plant"' EXIT
st() {
  local label="$1" body="$2" expect="$3" out
  {
    echo '// Generated by poly-view-check.sh --self-test: removed after the run.'
    echo '#include "prelude.h"'
    echo '#include <stdlib.h>'
    echo '#include <string.h>'
    echo '#define private public'
    echo '#include "process.h"'
    echo '#undef private'
    echo '#include "oom_clean.h"'
    echo 'using namespace toit;'
    echo 'static void inspect(const void* x) { (void)*static_cast<const unsigned char*>(x); }'
    echo 'static void identity(const void* x) { (void)x; }'
    echo 'int main() {'
    echo '  Process* p = nullptr; Process* q = nullptr;'
    echo '  (void)p; (void)q;'
    printf '  %s\n' "$body"
    echo '}'
  } > "$plant"
  printf 'self-test/ILP32\tfast\tjob\t%s\n' "${base/..\/harness\/timer_init.cc/../harness/$(basename "$plant")}" > "$WORK/self-test-$label.list"
  out="$(check "$WORK/self-test-$label.list" "$WORK/self-test-$label.txt" 2>&1)"
  local result=$?
  if [ -z "$expect" ]; then
    if [ $result = 0 ]; then echo "self-test ok    poly-view-$label: not reported"; else
      echo "self-test FAIL  poly-view-$label: reported:"; printf '%s\n' "$out" | head -5; selftest_failures=$((selftest_failures + 1)); fi
  elif [ $result -ne 0 ] && grep -qE "$expect" <<< "$out"; then
    echo "self-test ok    poly-view-$label: $(grep -m1 -E "$expect" <<< "$out" | sed 's/^ *//' | cut -c1-140)"
  else
    echo "self-test FAIL  poly-view-$label: not reported (expected /$expect/):"; printf '%s\n' "$out" | head -5
    selftest_failures=$((selftest_failures + 1))
  fi
}
st sizeof 'unsigned long n = sizeof(Process); (void)n;' '^  sizeof at '
st sizeof-expr 'unsigned long n = sizeof(*p); (void)n;' '^  sizeof at '
st byte-cast 'const unsigned char* b = reinterpret_cast<const unsigned char*>(p); (void)b;' '^  cast at '
st word-cast 'const uword* w = (const uword*) p; (void)w;' '^  cast at '
st address 'uword a = reinterpret_cast<uword>(p); bool same = static_cast<void*>(p) == static_cast<void*>(q); identity(p); (void)a; (void)same;' ''
st memcmp 'int c = memcmp(p, q, 16); (void)c;' '^  memfn at '
st launder 'inspect(p);' '^  launder at '
st snapshot 'cxxv::Snapshot<sizeof(Process)> before(p); (void)before;' ''
st allocation 'void* m = malloc(sizeof(Process)); free(m);' ''
st justified 'unsigned long n = sizeof(Process); (void)n;  // poly-view: self-test' ''
if [ $selftest_failures -ne 0 ]; then
  echo "FAIL  poly-view self-test: $selftest_failures"
  exit 1
fi
exit $status
