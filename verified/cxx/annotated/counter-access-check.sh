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
# Other tables (size-writer-check.sh's size-writers.txt) also have `offset`
# lines: every use of such a constant in a function, but inside the
# arguments of a reading accessor of objects.h (_at, _word_at, ...), is a
# `write` (or `lambda`) line; a table may then have no `field` line. A
# watched NAME/N watches only the overloads of N parameters (CALLEE is
# written NAME/N).
# FUNCTION is the function as its definition spells it (Class::name; an
# in-class definition gets its class), PRIMITIVE(name) for a primitive. The
# found set must equal the table's `write`/`lambda`/`call`/`addr`/`link`
# lines (text after ` -- ` is the reason); a found line the table lacks and
# a table line not found both fail. A unit Clang can't compile fails.
# The found set is the union over the configurations:
#   host          the host flags (env.sh vm_cxx_flags), every unit;
#   host-rgc      the same with the proved collector (CMake
#                 TOIT_SANDBOX_RUST_GC: the definitions src/CMakeLists.txt
#                 gives toit_vm under TOIT_SANDBOX_RUST_GC_ENABLED, so
#                 src/sandbox_gc.cc's glue; TOIT_SANDBOX_GC=rust-inplace-all
#                 picks the same code at run time);
#   host-rgc-sweep  host-rgc with the sweeping collection's glue (CMake
#                 TOIT_SANDBOX_RUST_GC_SWEEP, hosts only: src/CMakeLists.txt's
#                 TOIT_SANDBOX_RUST_GC_SWEEP_ENABLED block; skipped for a root
#                 without that block);
#   host-rgc-evac  host-rgc-sweep with the evacuating collection's glue (CMake
#                 TOIT_SANDBOX_RUST_GC_EVACUATE, hosts only: src/CMakeLists.txt's
#                 TOIT_SANDBOX_RUST_GC_EVACUATE_ENABLED block; skipped for a
#                 root without that block);
#   host-rgcgen   host-rgc with the proved minor collection (CMake
#                 TOIT_SANDBOX_RUST_GC_GEN, hosts only: the definitions of
#                 the TOIT_SANDBOX_RUST_GC_GEN_ENABLED block too, so the
#                 rust_gen_* glue; reference configuration host-rgc);
#   host-rgc-all  host-rgc-evac with the minor collection too (all four
#                 CMake options, as build/host-all: the code under
#                 TOIT_SANDBOX_RUST_GC_GEN inside the sweep and evacuation
#                 glue, apply_sweep's generational block; reference
#                 configuration host-rgc-evac; skipped with it);
#   esp32         the device configuration (env.sh device_cxx_flags: the
#                 firmware's defines, so the TOIT_FREERTOS/TOIT_ESP32
#                 branches);
#   esp32-rgcall  the same with Kconfig TOIT_SANDBOX_RUST_GC and
#                 TOIT_SANDBOX_RUST_GC_ALL (device_config.sh's variant: the
#                 options' Kconfig defaults, TOIT_NO_VM_SPARE_CHUNK);
#   esp32-rgc     with TOIT_SANDBOX_RUST_GC only.
# The other configurations parse the units that name a counter field or a
# watched function (a header's inline function is parsed in every unit
# that includes it), and of those only the ones whose preprocessed text
# differs from the reference configuration's (host-rgc: host;
# host-rgc-sweep: host-rgc; host-rgc-evac: host-rgc-sweep; host-rgc-all:
# host-rgc-evac; host-rgcgen:
# host-rgc; esp32-rgcall:
# esp32; esp32-rgc: esp32-rgcall): the same tokens give the same accesses,
# already found there. The other Kconfig options of the collector only
# select constants. The device configurations are skipped with a note when
# ESP-IDF or its compiler is missing (--host-only skips them).
#
# What it does not see: writes not through the fields' names (a stray
# pointer, memcpy over an object: memory safety, the residual hypothesis of
# H-GC), calls through function pointers of functions it does not watch,
# and code compiled only in configurations it does not parse (the hosts'
# measurement prototypes, CMake TOIT_SANDBOX_GC_PROTOTYPES, with the
# tail-nursery prototype, src/sandbox_gc_tail.cc: never in a device or
# default build, unproved, outside the claim).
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

# The definitions src/CMakeLists.txt gives toit_vm with the proved collector
# (its `if (TOIT_SANDBOX_RUST_GC_ENABLED)` block), as -D flags, of root $1.
rust_gc_defines() {
  local defs
  defs=$(awk '/^if \(TOIT_SANDBOX_RUST_GC_ENABLED\)/ { on = 1; next }
              on && /^endif/ { exit }
              on && /target_compile_definitions\(toit_vm/ { sub(/.*(PUBLIC|PRIVATE) */, ""); sub(/\).*/, ""); print }' "$1/src/CMakeLists.txt")
  [ -n "$defs" ] || { echo "counter-access-check: no TOIT_SANDBOX_RUST_GC definitions in $1/src/CMakeLists.txt" >&2; return 1; }
  printf -- '-D%s\n' $defs
}

# The definitions of the sweeping collection's glue (src/CMakeLists.txt's
# `if (TOIT_SANDBOX_RUST_GC_SWEEP_ENABLED)` block; hosts, on top of the proved
# collector's), as -D flags, of root $1; nothing when the root has no such
# block (then host-rgc-sweep is skipped).
rust_gc_sweep_defines() {
  local defs
  defs=$(awk '/^if \(TOIT_SANDBOX_RUST_GC_SWEEP_ENABLED\)/ { on = 1; next }
              on && /^endif/ { exit }
              on && /target_compile_definitions\(toit_vm/ { sub(/.*(PUBLIC|PRIVATE) */, ""); sub(/\).*/, ""); print }' "$1/src/CMakeLists.txt")
  [ -n "$defs" ] && printf -- '-D%s\n' $defs
  return 0
}

# The same for the evacuating collection's glue (the
# `if (TOIT_SANDBOX_RUST_GC_EVACUATE_ENABLED)` block, on top of the sweep's;
# then host-rgc-evac is skipped when the root has no such block).
rust_gc_evac_defines() {
  local defs
  defs=$(awk '/^if \(TOIT_SANDBOX_RUST_GC_EVACUATE_ENABLED\)/ { on = 1; next }
              on && /^endif/ { exit }
              on && /target_compile_definitions\(toit_vm/ { sub(/.*(PUBLIC|PRIVATE) */, ""); sub(/\).*/, ""); print }' "$1/src/CMakeLists.txt")
  [ -n "$defs" ] && printf -- '-D%s\n' $defs
  return 0
}

# The definitions of the proved minor collection (its `if
# (TOIT_SANDBOX_RUST_GC_GEN_ENABLED)` block; hosts only), as -D flags, of
# root $1.
rust_gc_gen_defines() {
  local defs
  defs=$(awk '/^if \(TOIT_SANDBOX_RUST_GC_GEN_ENABLED\)/ { on = 1; next }
              on && /^endif/ { exit }
              on && /target_compile_definitions\(toit_vm/ { sub(/.*(PUBLIC|PRIVATE) */, ""); sub(/\).*/, ""); print }' "$1/src/CMakeLists.txt")
  [ -n "$defs" ] || { echo "counter-access-check: no TOIT_SANDBOX_RUST_GC_GEN definitions in $1/src/CMakeLists.txt" >&2; return 1; }
  printf -- '-D%s\n' $defs
}

# The compiler flags of the units $3... of root $1 in configuration $2
# (host, host-rgc, host-rgc-sweep, host-rgc-evac, host-rgc-all, host-rgcgen or a device
# target), one line per unit
# ("UNIT FLAGS", the flags quoted), into $WORK/flags.CONFIG; status 3 when
# the device configuration is missing.
unit_flags() {
  local root="$1" config="$2" unit flags=() extra=() sweep=() evac=()
  shift 2
  if [ "$config" = host-rgc ] || [ "$config" = host-rgc-sweep ] || [ "$config" = host-rgc-evac ] || [ "$config" = host-rgcgen ] || [ "$config" = host-rgc-all ]; then
    mapfile -t extra < <(rust_gc_defines "$root") && [ ${#extra[@]} -gt 0 ] || return 1
  fi
  if [ "$config" = host-rgc-sweep ] || [ "$config" = host-rgc-evac ] || [ "$config" = host-rgc-all ]; then
    mapfile -t sweep < <(rust_gc_sweep_defines "$root")
    [ ${#sweep[@]} -gt 0 ] || return 3
    extra+=("${sweep[@]}")
  fi
  if [ "$config" = host-rgc-evac ] || [ "$config" = host-rgc-all ]; then
    mapfile -t evac < <(rust_gc_evac_defines "$root")
    [ ${#evac[@]} -gt 0 ] || return 3
    extra+=("${evac[@]}")
  fi
  if [ "$config" = host-rgcgen ] || [ "$config" = host-rgc-all ]; then
    local gen=()
    mapfile -t gen < <(rust_gc_gen_defines "$root") && [ ${#gen[@]} -gt 0 ] || return 1
    extra+=("${gen[@]}")
  fi
  if [ "$config" = host ] || [ "$config" = host-rgc ] || [ "$config" = host-rgc-sweep ] || [ "$config" = host-rgc-evac ] || [ "$config" = host-rgcgen ] || [ "$config" = host-rgc-all ]; then
    vm_cxx_flags "$root"
    flags=("${VM_CXX_FLAGS[@]}" "${extra[@]}" -DTOIT_VERIFICATION_EPOCH=0)
    for unit in "$@"; do
      echo "$unit" "${flags[@]@Q}"
    done > "$WORK/flags.$config"
    return 0
  fi
  # A device: the first unit alone (it configures the build directory),
  # the others in parallel (CXXV_JOBS), each into its own file.
  local dir="$WORK/flags.$config.d" i=0
  rm -rf "$dir"
  mkdir -p "$dir"
  for unit in "$@"; do
    (device_cxx_flags "$root" "$config" "$unit" > /dev/null || exit 3
     echo "$unit" "${DEVICE_CXX_FLAGS[@]@Q}" "-DTOIT_VERIFICATION_EPOCH=0") > "$dir/$i" &
    if [ $i = 0 ]; then
      wait $! || { echo "SKIP: no device flags for $config"; return 3; }
    fi
    while [ "$(jobs -rp | wc -l)" -ge "${CXXV_JOBS:-6}" ]; do wait -n; done
    i=$((i + 1))
  done
  wait
  : > "$WORK/flags.$config"
  for ((i = 0; i < $#; i++)); do
    [ -s "$dir/$i" ] || { echo "counter-access-check: no device flags ($config, unit $((i + 1)))" >&2; return 1; }
    cat "$dir/$i" >> "$WORK/flags.$config"
  done
}

# The units $4... of root $1 whose preprocessed text in configuration $2
# differs from the one in configuration $3 (both of whose flags unit_flags
# wrote), on stdout. The device configurations' build directories (a
# variant's sdkconfig.h) and macro files (named by target and content) are
# named alike in the line markers.
changed_units() {
  local root="$1" config="$2" ref="$3" c
  shift 3
  mkdir -p "$WORK/pp"
  for c in "$config" "$ref"; do
    while read -r unit rest; do
      printf '%s\0' "cd $(printf %q "$root") && clang++ -E $rest $(printf %q "$unit") 2> /dev/null | sed 's|/device-config/[a-z0-9-]*/|/device-config/-/|g; s|/device-[a-z0-9-]*-macros-|/device-macros-|g' > $(printf %q "$WORK/pp/$c.$(echo "$unit" | tr / _)")"
    done < <(for unit in "$@"; do grep -m1 "^$unit " "$WORK/flags.$c"; done)
  done | xargs -0 -P "${CXXV_JOBS:-6}" -I{} bash -c '{}'
  for unit in "$@"; do
    local n
    n=$(echo "$unit" | tr / _)
    # A unit that does not preprocess (empty) counts as changed: the scan
    # reports it.
    if [ ! -s "$WORK/pp/$config.$n" ] || ! cmp -s "$WORK/pp/$config.$n" "$WORK/pp/$ref.$n"; then
      echo "$unit"
    fi
  done
}

# The found lines of the units $3... (relative to root $1), configuration $2
# (whose flags unit_flags wrote), on stdout; status 1 when a unit fails to
# compile.
scan() {
  local root="$1" config="$2" q out status=0 unit
  shift 2
  q="$WORK/query.txt"
  out="$WORK/out.$config"
  mkdir -p "$out"
  # One clang-query session per unit; the commands in a fixed order, each
  # closed by its "N matches." line.
  printf '%s\n' "${QUERY[@]}" > "$q"
  [ $# -gt 0 ] || return 0
  # The flags (written by unit_flags).
  for unit in "$@"; do
    grep -m1 "^$unit " "$WORK/flags.$config" || { echo "counter-access-check: no flags of $unit ($config)" >&2; return 1; }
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
  local table="$1" fields offsets watched=() w
  fields=$(awk '$1 == "field" { printf "%s\"%s\"", (n++ ? "," : ""), $2 }' "$table")
  offsets=$(awk '$1 == "offset" { printf "%s\"%s\"", (n++ ? "," : ""), $2 }' "$table")
  mapfile -t watched < <(awk '$1 == "watch" { print $2 }' "$table")
  { [ -n "$fields" ] || [ -n "$offsets" ]; } && [ ${#watched[@]} -gt 0 ] || { echo "counter-access-check: no field, offset or watch lines in $table" >&2; return 1; }
  # A table of offsets only (size-writers.txt): no field matches.
  [ -n "$fields" ] || fields='"::toit::counter_access_no_field_"'
  local named='functionDecl(isDefinition(), unless(cxxMethodDecl(ofClass(cxxRecordDecl(isLambda())))), optionally(anyOf(hasParent(cxxRecordDecl(unless(isLambda())).bind("c")), hasParent(functionTemplateDecl(hasParent(cxxRecordDecl(unless(isLambda())).bind("c"))))))).bind("f")'
  local reader='cxxMethodDecl(anyOf(cxxConversionDecl(), hasAnyName("load", "is_empty", "first", "last", "begin", "end", "is_linked")))'
  # A read member call, also through at most two qualification or base casts.
  local kinds='anyOf(hasCastKind("CK_NoOp"), hasCastKind("CK_UncheckedDerivedToBase"), hasCastKind("CK_DerivedToBase"))'
  local call="hasParent(memberExpr(member($reader)))"
  local cast1="hasParent(implicitCastExpr($kinds, $call))"
  local cast2="hasParent(implicitCastExpr($kinds, $cast1))"
  local readctx="anyOf(hasParent(implicitCastExpr(hasCastKind(\"CK_LValueToRValue\"))), $call, $cast1, $cast2, hasParent(varDecl(hasParent(declStmt(hasParent(cxxForRangeStmt()))))))"
  local write="member(fieldDecl(hasAnyName($fields))), unless($readctx)"
  # The head of the two write queries (without its closing parenthesis).
  local writer="memberExpr($write"
  if [ -n "$offsets" ]; then
    # An offset constant (`offset` lines: the words the raw accessors of
    # objects.h address) used anywhere but inside the arguments of a reading
    # accessor (_at, _word_at, ...): a write through _at_put, _word_at_put,
    # _root_at, _raw_at, arithmetic on it, ...
    local raw_reader='cxxMethodDecl(hasAnyName("_at", "_word_at", "_half_word_at", "_byte_at", "_int64_at", "_double_at", "_uint16_at"))'
    writer="expr(anyOf(memberExpr($write), declRefExpr(to(varDecl(hasAnyName($offsets))), unless(hasAncestor(callExpr(callee($raw_reader))))))"
  fi
  QUERY=(
    "set output diag"
    "set bind-root false"
    "match $writer, unless(hasAncestor(lambdaExpr())), hasAncestor($named)).bind(\"w\")"
    "match $writer, hasAncestor(lambdaExpr()), hasAncestor($named)).bind(\"w\")"
    "match cxxMemberCallExpr(callee(cxxMethodDecl(hasAnyName(\"unlink\", \"insert_after\", \"insert_before\", \"unlink_next\", \"unlink_prev\", \"operator=\"), ofClass(classTemplateSpecializationDecl(hasName(\"::DoubleLinkedListElement\"), hasTemplateArgument(0, refersToType(hasDeclaration(cxxRecordDecl(hasName(\"::toit::Chunk\"))))))))), unless(hasAncestor(classTemplateSpecializationDecl(hasAnyName(\"::DoubleLinkedList\", \"::DoubleLinkedListElement\")))), hasAncestor($named)).bind(\"w\")"
  )
  CALLEES=()
  # A watched NAME/N: only the overloads of N parameters.
  local fd
  for w in "${watched[@]}"; do
    fd="functionDecl(hasName(\"$w\"))"
    [[ "$w" == */* ]] && fd="functionDecl(hasName(\"${w%/*}\"), parameterCountIs(${w##*/}))"
    QUERY+=("match expr(anyOf(memberExpr(member($fd)), declRefExpr(to($fd))), hasAncestor($named)).bind(\"w\")")
    CALLEES+=("${w#::toit::}")
  done
  for w in "${watched[@]}"; do
    fd="functionDecl(hasName(\"$w\"))"
    [[ "$w" == */* ]] && fd="functionDecl(hasName(\"${w%/*}\"), parameterCountIs(${w##*/}))"
    QUERY+=("match expr(anyOf(memberExpr(member($fd), unless(hasParent(cxxMemberCallExpr()))), declRefExpr(to($fd), unless(hasParent(implicitCastExpr(hasCastKind(\"CK_FunctionToPointerDecay\"), hasParent(callExpr())))))), hasAncestor($named)).bind(\"w\")")
  done
  # Words that preselect the device units (a unit that names none of them
  # can't reference a field or a watched function).
  WORDS=$(awk '$1 == "field" || $1 == "offset" || $1 == "watch" { n = split($2, p, "::"); sub(/\/[0-9]+$/, "", p[n]); print p[n] }' "$table" | sort -u | paste -sd'|')
}

# The units of root $1 (as src/CMakeLists.txt globs them).
default_units() {
  (cd "$1" && ls src/*.cc src/resources/*.cc src/event_sources/*.cc src/third_party/dartino/*.cc src/ports/*.cc 2> /dev/null)
}

# The found set of the queries (make_queries) over root $1 in every
# configuration, into $WORK/found; the notes on stdout; status 1 when a unit
# fails to compile.
found_set() {
  local root="$1" units=()
  if [ -n "$UNITS" ]; then read -r -a units <<< "$UNITS"; else mapfile -t units < <(default_units "$root"); fi
  [ -n "$EXTRA" ] && units+=("$EXTRA")
  unit_flags "$root" host "${units[@]}" || return 1
  scan "$root" host "${units[@]}" > "$WORK/found" || return 1
  # The units the other configurations parse (see the top).
  local dunits=() cunits=() r
  mapfile -t dunits < <(cd "$root" && grep -lE "\\b($WORDS)\\b" "${units[@]}" src/*.h src/third_party/dartino/*.h 2> /dev/null | grep '\.cc$')
  # Headers name them too: the units that include them are in the list
  # through their own mention or not at all (an inline function is checked
  # in every unit that includes its header, the host's included).
  # (HOST_RGC=0: without host-rgc, the self-test's other cases.)
  if [ "${HOST_RGC:-1}" = 1 ]; then
    unit_flags "$root" host-rgc "${dunits[@]}" || return 1
    mapfile -t cunits < <(changed_units "$root" host-rgc host "${dunits[@]}")
    scan "$root" host-rgc "${cunits[@]}" > "$WORK/found.host-rgc" || return 1
    echo "note: host-rgc: ${#cunits[@]} of ${#dunits[@]} units parsed"
    sort -u "$WORK/found" "$WORK/found.host-rgc" -o "$WORK/found"
    unit_flags "$root" host-rgc-sweep "${dunits[@]}"
    r=$?
    if [ "$r" = 0 ]; then
      mapfile -t cunits < <(changed_units "$root" host-rgc-sweep host-rgc "${dunits[@]}")
      scan "$root" host-rgc-sweep "${cunits[@]}" > "$WORK/found.host-rgc-sweep" || return 1
      echo "note: host-rgc-sweep: ${#cunits[@]} of ${#dunits[@]} units parsed"
      sort -u "$WORK/found" "$WORK/found.host-rgc-sweep" -o "$WORK/found"
      unit_flags "$root" host-rgc-evac "${dunits[@]}"
      r=$?
      if [ "$r" = 0 ]; then
        mapfile -t cunits < <(changed_units "$root" host-rgc-evac host-rgc-sweep "${dunits[@]}")
        scan "$root" host-rgc-evac "${cunits[@]}" > "$WORK/found.host-rgc-evac" || return 1
        echo "note: host-rgc-evac: ${#cunits[@]} of ${#dunits[@]} units parsed"
        sort -u "$WORK/found" "$WORK/found.host-rgc-evac" -o "$WORK/found"
        unit_flags "$root" host-rgc-all "${dunits[@]}" || return 1
        mapfile -t cunits < <(changed_units "$root" host-rgc-all host-rgc-evac "${dunits[@]}")
        scan "$root" host-rgc-all "${cunits[@]}" > "$WORK/found.host-rgc-all" || return 1
        echo "note: host-rgc-all: ${#cunits[@]} of ${#dunits[@]} units parsed"
        sort -u "$WORK/found" "$WORK/found.host-rgc-all" -o "$WORK/found"
      elif [ "$r" != 3 ]; then
        return 1
      fi
    elif [ "$r" != 3 ]; then
      return 1
    fi
    unit_flags "$root" host-rgcgen "${dunits[@]}" || return 1
    mapfile -t cunits < <(changed_units "$root" host-rgcgen host-rgc "${dunits[@]}")
    scan "$root" host-rgcgen "${cunits[@]}" > "$WORK/found.host-rgcgen" || return 1
    echo "note: host-rgcgen: ${#cunits[@]} of ${#dunits[@]} units parsed"
    sort -u "$WORK/found" "$WORK/found.host-rgcgen" -o "$WORK/found"
  fi
  if [ "$HOST_ONLY" = 0 ]; then
    local config ref
    for config in esp32 esp32-rgcall esp32-rgc; do
      unit_flags "$root" "$config" "${dunits[@]}" > /dev/null
      r=$?
      if [ "$r" = 3 ]; then
        echo "note: device configurations skipped (no ESP-IDF or device compiler)"
        break
      fi
      [ "$r" = 0 ] || return 1
      case "$config" in
        esp32) cunits=("${dunits[@]}") ;;
        *) [ "$config" = esp32-rgcall ] && ref=esp32 || ref=esp32-rgcall
           mapfile -t cunits < <(changed_units "$root" "$config" "$ref" "${dunits[@]}")
           echo "note: $config: ${#cunits[@]} of ${#dunits[@]} units parsed" ;;
      esac
      scan "$root" "$config" "${cunits[@]}" > "$WORK/found.$config" || return 1
      sort -u "$WORK/found" "$WORK/found.$config" -o "$WORK/found"
    done
  fi
  sort -u "$WORK/found" -o "$WORK/found"
}

check() {
  local root="$1" table="$2" status=0
  make_queries "$table" || return 2
  found_set "$root" || return 1
  sed 's/ -- .*//; s/[[:space:]]*$//' "$table" | awk '$1 ~ /^(write|lambda|call|addr|link)$/' | sort -u > "$WORK/expected"
  local extra missing
  extra=$(comm -23 "$WORK/found" "$WORK/expected")
  missing=$(comm -13 "$WORK/found" "$WORK/expected")
  if [ -n "$extra" ]; then
    echo "${CHECK_LABEL:-Counter accesses} the table does not list (add them with a reason, or remove the access):"
    echo "$extra" | sed 's/^/  /'
    status=1
  fi
  if [ -n "$missing" ]; then
    echo "Table lines no unit has (stale):"
    echo "$missing" | sed 's/^/  /'
    status=1
  fi
  [ "$status" = 0 ] && echo "${CHECK_NAME:-counter access}: $(wc -l < "$WORK/found") accesses, all listed ($table)"
  return $status
}

self_test() {
  local tmp failures=0 got
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/counter-access-self-test.XXXXXX")
  # A small table over two units, and planted units: each must fail.
  local units="src/heap.cc src/third_party/dartino/two_space_heap.cc"
  local base="$tmp/table"
  grep -E '^(field|watch) ' "$TABLE" > "$base"
  # The found set of the two units in the host configuration (the cases of
  # the other configurations make their own below).
  (UNITS="$units"; HOST_ONLY=1; HOST_RGC=0; WORK="$tmp/w0"; mkdir -p "$WORK"; make_queries "$base" && found_set "$ROOT" > /dev/null && cat "$WORK/found") > "$tmp/found0"
  sed 's/$/ -- self-test/' "$tmp/found0" >> "$base"
  # NAME EXPECTED-EXIT TABLE [EXTRA-UNIT [EXPECTED-LINE...]]; CONFIGS=host
  # (default), host-rgc (host and host-rgc) or all (the devices too).
  run() {
    local name="$1" want="$2" table="$3" extra="${4:-}" line
    shift 3; [ $# -gt 0 ] && shift
    local host_only=1 host_rgc=0
    case "${CONFIGS:-host}" in host-rgc) host_rgc=1 ;; all) host_only=0; host_rgc=1 ;; esac
    (UNITS="$units"; HOST_ONLY=$host_only; HOST_RGC=$host_rgc; EXTRA="$extra"; WORK="$tmp/w-$name"; mkdir -p "$WORK"; check "$ROOT" "$table") > "$tmp/$name.out" 2>&1
    got=$?
    # A failure must report the planted accesses themselves.
    for line in "$@"; do
      if ! grep -qxF "  $line" "$tmp/$name.out"; then
        got="$got (without the line \"$line\")"
      fi
    done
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
  # Writers only the proved collector's configurations compile: on hosts
  # (host-rgc), and on the device with Kconfig TOIT_SANDBOX_RUST_GC_ALL
  # (esp32-rgcall) and without it (esp32-rgc).
  # One case, against the two units' found set in every configuration
  # (host and host-rgc only when the devices are missing).
  cat > "$ROOT/$p/rgc.cc" <<'EOF'
#define private public
#include "heap.h"
namespace toit {
#if defined(TOIT_SANDBOX_RUST_GC) && !defined(TOIT_FREERTOS)
void planted_rgc_host(ObjectHeap* heap) { heap->limit_ = 0; }
#endif
#if defined(TOIT_SANDBOX_RUST_GC_GEN) && !defined(TOIT_FREERTOS)
void planted_rgcgen_host(ObjectHeap* heap) { heap->pending_limit_ = 0; }
#endif
#if defined(TOIT_FREERTOS) && defined(CONFIG_TOIT_SANDBOX_RUST_GC_ALL)
void planted_rgcall_device(ObjectHeap* heap) { heap->limit_ = 0; }
#endif
#if defined(TOIT_FREERTOS) && defined(TOIT_SANDBOX_RUST_GC) && !defined(CONFIG_TOIT_SANDBOX_RUST_GC_ALL)
void planted_rgc_device(ObjectHeap* heap) { heap->max_heap_size_ = 0; }
#endif
}
EOF
  # The table lists no access (every access is reported, the planted ones
  # must be among them): the found set of the two units in the other
  # configurations is not computed (time).
  local rgcbase="$tmp/rgctable"
  grep -E '^(field|watch) ' "$TABLE" > "$rgcbase"
  if [ "$HOST_ONLY" = 0 ] && "$CHECKOUT_ROOT/verified/tools/device_config.sh" esp32 > /dev/null 2>&1; then
    CONFIGS=all run rgc 1 "$rgcbase" "$p/rgc.cc" "write $p/rgc.cc planted_rgc_host" "write $p/rgc.cc planted_rgcgen_host" \
      "write $p/rgc.cc planted_rgcall_device" "write $p/rgc.cc planted_rgc_device"
  else
    echo "note: self-test rgc without the devices (--host-only, or no ESP-IDF or device compiler)"
    CONFIGS=host-rgc run rgc 1 "$rgcbase" "$p/rgc.cc" "write $p/rgc.cc planted_rgc_host" \
      "write $p/rgc.cc planted_rgcgen_host"
  fi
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
