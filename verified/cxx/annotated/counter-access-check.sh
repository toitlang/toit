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

# The access check of the heap quota's counters (docs/sandbox-guarantee.md,
# 1.2, "heap jobs", hypothesis H-GC): which functions of the VM write the
# counters of the accounting invariant (verified/cxx/harness/heap_quota.h)
# and which functions call the functions that do. The counters are fields
# (`field` lines of the table, counter-access.txt): ObjectHeap's limit_,
# pending_limit_, max_heap_size_ and external_memory_, a space's chunk list
# Space::chunk_list_ (O and N are the sums of its chunks' sizes, Space::size)
# and a chunk's bounds Chunk::start_/end_ (const). From Clang's AST of every
# unit of the VM (the units src/CMakeLists.txt globs: src/, resources/,
# event_sources/, third_party/dartino/, ports/), with clang-query:
#   write FILE FUNCTION        a reference to a counter field that is not a
#                              read (a read: the value loaded, LValueToRValue;
#                              an atomic's load or conversion; a chunk list's
#                              begin, end, first, last, is_empty, is_linked;
#                              the range of a range-for): an assignment, a
#                              mutating member call (a chunk list's append,
#                              unlink (a const method that unlinks),
#                              remove_wherever, ...), an address taken, a
#                              reference bound;
#   lambda FILE FUNCTION       such a write inside a lambda (FUNCTION
#                              encloses it; a lambda could escape as a
#                              callback, so it is listed apart);
#   call CALLEE FILE FUNCTION  a call of a watched function (`watch` lines:
#                              the writers and the functions between them
#                              and the steps the heap jobs prove);
#   addr CALLEE FILE FUNCTION  a reference to a watched function that is not
#                              a direct call (its address taken);
#   link FILE FUNCTION         a call of a chunk's own list-link primitives
#                              (DoubleLinkedListElement<Chunk>: unlink,
#                              insert_after, insert_before, unlink_next,
#                              unlink_prev, operator=) outside linked.h's
#                              DoubleLinkedList and DoubleLinkedListElement.
# FUNCTION is the function as its definition spells it (Class::name; an
# in-class definition gets its class), PRIMITIVE(name) for a primitive. The
# found set must equal the table's `write`/`lambda`/`call`/`addr`/`link`
# lines (text after ` -- ` is the reason); a found line the table lacks and
# a table line not found both fail. A unit Clang can't compile fails.
# The same on the device configuration esp32 (env.sh device_cxx_flags: the
# firmware's defines, so the TOIT_FREERTOS/TOIT_ESP32 branches) for the
# units that name a counter field or a watched function; skipped with a
# note when ESP-IDF or its compiler is missing (--host-only skips it).
#
# What it does not see: writes not through the fields' names (a stray
# pointer, memcpy over an object: memory safety, the residual hypothesis of
# H-GC), calls through function pointers of functions it does not watch,
# and code compiled only in configurations it does not parse.
#
# Usage: counter-access-check.sh [--root DIR] [--table FILE] [--host-only]
#                                [--units "FILE..."] [--extra-unit FILE]
#        counter-access-check.sh --self-test
# Exit status 0 when the found set equals the table, 1 otherwise, 2 on usage.

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/env.sh"

ROOT="$REPO_ROOT"
TABLE="$HERE/counter-access.txt"
HOST_ONLY=0
UNITS=""
EXTRA=""

usage() { sed -n '/^# Usage:/,/^# Exit status/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }

# The found lines of the units $3... (relative to root $1), configuration $2
# (host or a device target), on stdout; status 1 when a unit fails to compile.
scan() {
  local root="$1" config="$2" q out status=0 unit
  shift 2
  q="$WORK/query.txt"
  out="$WORK/out.$config"
  mkdir -p "$out"
  # One clang-query session per unit; the commands in a fixed order, each
  # closed by its "N matches." line.
  printf '%s\n' "${QUERY[@]}" > "$q"
  for unit in "$@"; do
    local flags=()
    if [ "$config" = host ]; then
      vm_cxx_flags "$root"
      flags=("${VM_CXX_FLAGS[@]}" -DTOIT_VERIFICATION_EPOCH=0)
    else
      device_cxx_flags "$root" "$config" "$unit" > /dev/null || { echo "SKIP: no device flags for $config"; return 3; }
      flags=("${DEVICE_CXX_FLAGS[@]}" -DTOIT_VERIFICATION_EPOCH=0)
    fi
    echo "$unit" "${flags[@]@Q}"
  done > "$WORK/units.$config"
  # In parallel (CXXV_JOBS, default 6).
  while read -r unit rest; do
    printf '%s\0' "cd $(printf %q "$root") && clang-query -f $(printf %q "$q") $(printf %q "$unit") -- $rest > $(printf %q "$out/$(echo "$unit" | tr / _)") 2>&1"
  done < "$WORK/units.$config" | xargs -0 -P "${CXXV_JOBS:-6}" -I{} bash -c '{}'
  for unit in "$@"; do
    local f="$out/$(echo "$unit" | tr / _)"
    if grep -q ' error: \|^Error\|Error while processing' "$f"; then
      echo "counter-access-check: $config: $unit does not compile:" >&2
      grep ' error: \|^Error\|Error while processing' "$f" | head -3 >&2
      status=1
    fi
  done
  [ "$status" = 0 ] || return 1
  # Records: command index, f location, c location (or -).
  LC_ALL=C awk -v root="$root" '
    function norm(p,   n, parts, i, out, k) {
      if (index(p, root "/") == 1) p = substr(p, length(root) + 2)
      n = split(p, parts, "/"); k = 0
      for (i = 1; i <= n; i++) {
        if (parts[i] == "." || parts[i] == "") continue
        if (parts[i] == ".." && k > 0 && out[k] != "..") { k--; continue }
        out[++k] = parts[i]
      }
      p = out[1]; for (i = 2; i <= k; i++) p = p "/" out[i]
      return p
    }
    function loc(s,   a) { sub(/: note: .*/, "", s); split(s, a, ":"); return norm(a[1]) ":" a[2] }
    FNR == 1 { cmd = 0 }
    /^Match #[0-9]+:$/ { c = "-"; f = "-" }
    /: note: "c" binds here$/ { c = loc($0) }
    /: note: "f" binds here$/ { f = loc($0) }
    /: note: "w" binds here$/ { print cmd, f, c }
    /^[0-9]+ match(es)?\.$/ { cmd++ }
  ' "$out"/* | sort -u | while read -r cmd f c; do
    echo "$cmd $(name_at "$root" "$f" "$c")"
  done | sort -u | LC_ALL=C awk -v callees="${CALLEES[*]}" '
    BEGIN { n = split(callees, callee, " ") }
    { k = $1; $1 = ""; sub(/^ /, "")
      if (k == 0) print "write " $0
      else if (k == 1) print "lambda " $0
      else if (k == 2) print "link " $0
      else if (k <= 2 + n) print "call " callee[k - 2] " " $0
      else print "addr " callee[k - 2 - n] " " $0 }'
}

# FILE FUNCTION of a definition at FILE:LINE, its class at CFILE:CLINE (or -).
declare -A NAME_CACHE
name_at() {
  local root="$1" floc="$2" cloc="$3" key="$2 $3"
  if [ -z "${NAME_CACHE[$key]+x}" ]; then
    local file="${floc%%:*}" line="${floc##*:}" name cls=""
    name=$(LC_ALL=C awk -v from="$line" 'NR >= from { t = $0; gsub(/__attribute__ *\(\([^()]*\)\)/, "", t); text = text " " t; if (index(t, "(")) { print text; exit } }' "$root/$file" |
      LC_ALL=C awk '{
        if (match($0, /[A-Z_]+\([a-z_0-9]+\)/) && $0 !~ /\(.*[A-Z_]+\(/) { m = substr($0, RSTART, RLENGTH); if (m ~ /^PRIMITIVE\(/) { print m; exit } }
        s = $0; gsub(/__attribute__ *\(\([^()]*\)\)/, "", s); sub(/\(.*/, "", s); n = split(s, w, /[ \t*&]+/); print w[n] }')
    if [ "$cloc" != - ] && [[ "$name" != *::* ]] && [[ "$name" != PRIMITIVE\(* ]]; then
      cls=$(LC_ALL=C awk -v from="${cloc##*:}" 'NR == from { if (match($0, /(class|struct) +[A-Za-z_][A-Za-z_0-9]*/)) { s = substr($0, RSTART, RLENGTH); sub(/^(class|struct) +/, "", s); print s } exit }' "$root/${cloc%%:*}")
      [ -n "$cls" ] && name="$cls::$name"
    fi
    NAME_CACHE[$key]="$file $name"
  fi
  echo "${NAME_CACHE[$key]}"
}

# The queries of table $1: sets QUERY and CALLEES.
make_queries() {
  local table="$1" fields watched=() w
  fields=$(awk '$1 == "field" { printf "%s\"%s\"", (n++ ? "," : ""), $2 }' "$table")
  mapfile -t watched < <(awk '$1 == "watch" { print $2 }' "$table")
  [ -n "$fields" ] && [ ${#watched[@]} -gt 0 ] || { echo "counter-access-check: no field or watch lines in $table" >&2; return 1; }
  local named='functionDecl(isDefinition(), unless(cxxMethodDecl(ofClass(cxxRecordDecl(isLambda())))), optionally(anyOf(hasParent(cxxRecordDecl(unless(isLambda())).bind("c")), hasParent(functionTemplateDecl(hasParent(cxxRecordDecl(unless(isLambda())).bind("c"))))))).bind("f")'
  local reader='cxxMethodDecl(anyOf(cxxConversionDecl(), hasAnyName("load", "is_empty", "first", "last", "begin", "end", "is_linked")))'
  # A read member call, also through at most two qualification or base casts.
  local kinds='anyOf(hasCastKind("CK_NoOp"), hasCastKind("CK_UncheckedDerivedToBase"), hasCastKind("CK_DerivedToBase"))'
  local call="hasParent(memberExpr(member($reader)))"
  local cast1="hasParent(implicitCastExpr($kinds, $call))"
  local cast2="hasParent(implicitCastExpr($kinds, $cast1))"
  local readctx="anyOf(hasParent(implicitCastExpr(hasCastKind(\"CK_LValueToRValue\"))), $call, $cast1, $cast2, hasParent(varDecl(hasParent(declStmt(hasParent(cxxForRangeStmt()))))))"
  local write="member(fieldDecl(hasAnyName($fields))), unless($readctx)"
  QUERY=(
    "set output diag"
    "set bind-root false"
    "match memberExpr($write, unless(hasAncestor(lambdaExpr())), hasAncestor($named)).bind(\"w\")"
    "match memberExpr($write, hasAncestor(lambdaExpr()), hasAncestor($named)).bind(\"w\")"
    "match cxxMemberCallExpr(callee(cxxMethodDecl(hasAnyName(\"unlink\", \"insert_after\", \"insert_before\", \"unlink_next\", \"unlink_prev\", \"operator=\"), ofClass(classTemplateSpecializationDecl(hasName(\"::DoubleLinkedListElement\"), hasTemplateArgument(0, refersToType(hasDeclaration(cxxRecordDecl(hasName(\"::toit::Chunk\"))))))))), unless(hasAncestor(classTemplateSpecializationDecl(hasAnyName(\"::DoubleLinkedList\", \"::DoubleLinkedListElement\")))), hasAncestor($named)).bind(\"w\")"
  )
  CALLEES=()
  for w in "${watched[@]}"; do
    QUERY+=("match expr(anyOf(memberExpr(member(functionDecl(hasName(\"$w\")))), declRefExpr(to(functionDecl(hasName(\"$w\"))))), hasAncestor($named)).bind(\"w\")")
    CALLEES+=("${w#::toit::}")
  done
  for w in "${watched[@]}"; do
    QUERY+=("match expr(anyOf(memberExpr(member(functionDecl(hasName(\"$w\"))), unless(hasParent(cxxMemberCallExpr()))), declRefExpr(to(functionDecl(hasName(\"$w\"))), unless(hasParent(implicitCastExpr(hasCastKind(\"CK_FunctionToPointerDecay\"), hasParent(callExpr())))))), hasAncestor($named)).bind(\"w\")")
  done
  # Words that preselect the device units (a unit that names none of them
  # can't reference a field or a watched function).
  WORDS=$(awk '$1 == "field" || $1 == "watch" { n = split($2, p, "::"); print p[n] }' "$table" | sort -u | paste -sd'|')
}

# The units of root $1 (as src/CMakeLists.txt globs them).
default_units() {
  (cd "$1" && ls src/*.cc src/resources/*.cc src/event_sources/*.cc src/third_party/dartino/*.cc src/ports/*.cc 2> /dev/null)
}

check() {
  local root="$1" table="$2" units=() status=0
  make_queries "$table" || return 2
  if [ -n "$UNITS" ]; then read -r -a units <<< "$UNITS"; else mapfile -t units < <(default_units "$root"); fi
  [ -n "$EXTRA" ] && units+=("$EXTRA")
  scan "$root" host "${units[@]}" > "$WORK/found" || return 1
  if [ "$HOST_ONLY" = 0 ]; then
    local dunits=()
    mapfile -t dunits < <(cd "$root" && grep -lE "\\b($WORDS)\\b" "${units[@]}" src/*.h src/third_party/dartino/*.h 2> /dev/null | grep '\.cc$')
    # Headers name them too: the units that include them are in the list
    # through their own mention or not at all (an inline function is checked
    # in every unit that includes its header, the host's included).
    local r
    scan "$root" esp32 "${dunits[@]}" > "$WORK/found.esp32"
    r=$?
    if [ "$r" = 3 ]; then
      echo "note: device configuration esp32 skipped (no ESP-IDF or device compiler)"
    elif [ "$r" != 0 ]; then
      return 1
    else
      sort -u "$WORK/found" "$WORK/found.esp32" -o "$WORK/found"
    fi
  fi
  sed 's/ -- .*//; s/[[:space:]]*$//' "$table" | awk '$1 ~ /^(write|lambda|call|addr|link)$/' | sort -u > "$WORK/expected"
  sort -u "$WORK/found" -o "$WORK/found"
  local extra missing
  extra=$(comm -23 "$WORK/found" "$WORK/expected")
  missing=$(comm -13 "$WORK/found" "$WORK/expected")
  if [ -n "$extra" ]; then
    echo "Counter accesses the table does not list (add them with a reason, or remove the access):"
    echo "$extra" | sed 's/^/  /'
    status=1
  fi
  if [ -n "$missing" ]; then
    echo "Table lines no unit has (stale):"
    echo "$missing" | sed 's/^/  /'
    status=1
  fi
  [ "$status" = 0 ] && echo "counter access: $(wc -l < "$WORK/found") accesses, all listed ($table)"
  return $status
}

self_test() {
  local tmp failures=0 got
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/counter-access-self-test.XXXXXX")
  # A small table over two units, and planted units: each must fail.
  local units="src/heap.cc src/third_party/dartino/two_space_heap.cc"
  local base="$tmp/table"
  grep -E '^(field|watch) ' "$TABLE" > "$base"
  (UNITS="$units"; HOST_ONLY=1; WORK="$tmp/w0"; mkdir -p "$WORK"; make_queries "$base" && scan "$ROOT" host $units) | sort -u > "$tmp/found0"
  sed 's/$/ -- self-test/' "$tmp/found0" >> "$base"
  run() {  # NAME EXPECTED-EXIT TABLE [EXTRA-UNIT [EXPECTED-LINE]]
    local name="$1" want="$2" table="$3" extra="${4:-}" line="${5:-}"
    (UNITS="$units"; HOST_ONLY=1; EXTRA="$extra"; WORK="$tmp/w-$name"; mkdir -p "$WORK"; check "$ROOT" "$table") > "$tmp/$name.out" 2>&1
    got=$?
    # A failure must report the planted access itself.
    if [ -n "$line" ] && ! grep -qxF "  $line" "$tmp/$name.out"; then
      got="$got (without the line \"$line\")"
    fi
    if [ "$got" = "$want" ]; then
      echo "ok    self-test $name (exit $got)"
    else
      echo "FAIL  self-test $name: exit $got, expected $want"; sed 's/^/      /' "$tmp/$name.out" | head -20
      failures=$((failures + 1))
    fi
  }
  # The planted units live in the repository's build directory (compiled
  # with its include paths; never tracked).
  local plant="$ROOT/build/tmp/counter-access-self-test"
  mkdir -p "$plant"
  local p
  p="build/tmp/counter-access-self-test/$(basename "$tmp")"
  mkdir -p "$ROOT/$p"
  cat > "$ROOT/$p/write.cc" <<'EOF'
#define private public
#include "heap.h"
namespace toit {
void planted_write(ObjectHeap* heap) { heap->limit_ = 0; }
}
EOF
  cat > "$ROOT/$p/atomic.cc" <<'EOF'
#define private public
#include "heap.h"
namespace toit {
void planted_atomic(ObjectHeap* heap) { heap->external_memory_.store(0); }
}
EOF
  cat > "$ROOT/$p/read.cc" <<'EOF'
#define private public
#define protected public
#include "heap.h"
namespace toit {
uword planted_read(ObjectHeap* heap, Space* space) {
  uword sum = 0;
  for (auto chunk : space->chunk_list_) sum += chunk->size();
  return sum + heap->limit_ + heap->external_memory_ + heap->external_memory_.load() + (space->chunk_list_.is_empty() ? 1 : 0);
}
}
EOF
  cat > "$ROOT/$p/unlink.cc" <<'EOF'
#define private public
#define protected public
#include "heap.h"
namespace toit {
void planted_unlink(Space* space) { space->chunk_list_.unlink(space->chunk_list_.first()); }
}
EOF
  cat > "$ROOT/$p/call.cc" <<'EOF'
#include "heap.h"
namespace toit {
void planted_call(ObjectHeap* heap) { heap->unregister_external_allocation(8); }
}
EOF
  cat > "$ROOT/$p/addr.cc" <<'EOF'
#include "heap.h"
namespace toit {
typedef void (ObjectHeap::*Unregister)(word);
Unregister planted_pointer() { return &ObjectHeap::unregister_external_allocation; }
}
EOF
  cat > "$ROOT/$p/lambda.cc" <<'EOF'
#define private public
#include "heap.h"
namespace toit {
void planted_lambda(ObjectHeap* heap) { auto f = [heap]() { heap->pending_limit_ = 1; }; f(); }
}
EOF
  cat > "$ROOT/$p/link.cc" <<'EOF'
#define private public
#define protected public
#include "heap.h"
namespace toit {
void planted_link(Chunk* chunk) { chunk->unlink(); }
}
EOF
  run clean 0 "$base"
  run read 0 "$base" "$p/read.cc"
  local n
  run write 1 "$base" "$p/write.cc" "write $p/write.cc planted_write"
  run atomic 1 "$base" "$p/atomic.cc" "write $p/atomic.cc planted_atomic"
  run unlink 1 "$base" "$p/unlink.cc" "write $p/unlink.cc planted_unlink"
  run call 1 "$base" "$p/call.cc" "call ObjectHeap::unregister_external_allocation $p/call.cc planted_call"
  run addr 1 "$base" "$p/addr.cc" "addr ObjectHeap::unregister_external_allocation $p/addr.cc planted_pointer"
  run lambda 1 "$base" "$p/lambda.cc" "lambda $p/lambda.cc planted_lambda"
  run link 1 "$base" "$p/link.cc" "link $p/link.cc planted_link"
  # A stale table line.
  { cat "$base"; echo "write src/heap.cc ObjectHeap::planted -- stale"; } > "$tmp/stale"
  run stale 1 "$tmp/stale" "" "write src/heap.cc ObjectHeap::planted"
  rm -rf "$tmp" "${ROOT:?}/$p"
  [ "$failures" = 0 ]
}

SELF_TEST=0
while [ $# -gt 0 ]; do
  case "$1" in
    --root) ROOT="$(cd "$2" && pwd)"; shift 2 ;;
    --table) TABLE="$2"; shift 2 ;;
    --host-only) HOST_ONLY=1; shift ;;
    --units) UNITS="$2"; shift 2 ;;
    --extra-unit) EXTRA="$2"; shift 2 ;;
    --self-test) SELF_TEST=1; shift ;;
    *) usage ;;
  esac
done
command -v clang-query > /dev/null || { echo "SKIP: clang-query not found"; exit 3; }
WORK=$(mktemp -d "${TMPDIR:-/tmp}/counter-access.XXXXXX")
[ -n "${COUNTER_ACCESS_KEEP:-}" ] && echo "work directory: $WORK" || trap 'rm -rf "$WORK"' EXIT
if [ "$SELF_TEST" = 1 ]; then self_test; exit $?; fi
check "$ROOT" "$TABLE"
