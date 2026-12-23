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

# The writer check of the words an object's size depends on
# (verified/gc/GENERATIONAL.md section 9, T1's E6 (ii): old objects do not
# change size in place between collections; docs/sandbox-guarantee.md, the
# E6 row): which functions of the VM's C++ (the verified core and the proved
# collector excepted: they are Rust) write an object's header word, the
# length word of an array or a byte array, a string's length, a stack's
# length or top word, or a one-word filler, and which functions call the
# functions that do. The engine is counter-access-check.sh (Clang's AST of
# every VM unit, every host and device configuration it parses), with the
# table size-writers.txt:
#   offset NAME   the offset constants of those words (HeapObject::
#                 HEADER_OFFSET, Array::LENGTH_OFFSET, ...): every use of
#                 one in a function that is not inside the arguments of a
#                 reading accessor (_at, _word_at, ...) is found, as
#                 `write FILE FUNCTION` (a write through _at_put,
#                 _word_at_put, _root_at, _raw_at, ...);
#   watch NAME    the setters that write them (_set_header, _set_length,
#                 _set_top, ...), the finalizer-bit setters, the forwarding
#                 header, Stack::shrink_v2_for_gc and the one-word filler's
#                 header: every call (`call NAME FILE FUNCTION`) and every
#                 other reference (`addr ...`) is found.
# The found set must equal the table's lines; each line's reason (after
# ` -- `) says why the write cannot change the size of an OLD object in place
# between collections (a new object, the program heap, a word no size
# depends on, a C++ collector that does not run on a generational heap), or
# that it is the debug exception of E6 (ii). A new writer, or a line no unit
# has, fails.
#
# What it does not see: writes not through those names (a raw `uword*`
# store or memcpy/memmove over an object's words, such as the collectors'
# object copies, the glue's poison and chunk-end sentinels, Utils::
# fill_words given another header): memory safety and review, as for
# counter-access-check.sh. The debug configuration (TOIT_DEBUG) is not
# parsed: the code it adds is assertions and checks; its one writer, the
# in-place shrink of -Xshrink_stacks_a_lot, is Stack::shrink_v2_for_gc's
# `aggressive` branch, which every configuration compiles (listed).
#
# Usage: size-writer-check.sh [--host-only] [--units "FILE..."]
#        size-writer-check.sh --self-test [--host-only]
# Exit status 0 when the found set equals the table, 1 otherwise, 2 on
# usage, 3 when clang-query is missing.

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TABLE="$HERE/size-writers.txt"
ENGINE="$HERE/counter-access-check.sh"
export CHECK_NAME="size writers" CHECK_LABEL="Writers of size words"

usage() { sed -n '/^# Usage:/,/^# usage, 3/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }

SELF_TEST=0
ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --self-test) SELF_TEST=1; shift ;;
    --host-only) ARGS+=(--host-only); shift ;;
    --units) ARGS+=(--units "$2"); shift 2 ;;
    *) usage ;;
  esac
done
command -v clang-query > /dev/null || { echo "SKIP: clang-query not found"; exit 3; }

if [ "$SELF_TEST" = 0 ]; then
  exec "$ENGINE" --table "$TABLE" "${ARGS[@]}"
fi

# The self-test: over one unit (src/objects_runtime.cc, which includes
# objects.h: its inline writers are found), a table of its found set must
# pass; a planted unit with a new writer of each kind must fail with that
# writer reported; a unit that only reads the words must pass; a stale
# table line must fail. Hosts only (the engine's own self-test covers the
# other configurations).
ROOT="$(cd "$HERE/../../.." && pwd)"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/size-writer-self-test.XXXXXX")
p="build/tmp/size-writer-self-test/$(basename "$tmp")"
mkdir -p "$ROOT/$p"
trap 'rm -rf "$tmp" "${ROOT:?}/$p"' EXIT
units="src/objects_runtime.cc"
base="$tmp/table"
grep -E '^(offset|watch) ' "$TABLE" > "$base"
export HOST_RGC=0
"$ENGINE" --table "$base" --host-only --units "$units" > "$tmp/found0.out" 2>&1
sed -n 's/^  \(write\|lambda\|call\|addr\|link\) /\1 /p' "$tmp/found0.out" | sed 's/$/ -- self-test/' >> "$base"
failures=0
# NAME EXPECTED-EXIT TABLE [EXTRA-UNIT [EXPECTED-LINE...]]
run() {
  local name="$1" want="$2" table="$3" extra="${4:-}" line got args=()
  shift 3; [ $# -gt 0 ] && shift
  [ -n "$extra" ] && args=(--extra-unit "$extra")
  "$ENGINE" --table "$table" --host-only --units "$units" "${args[@]}" > "$tmp/$name.out" 2>&1
  got=$?
  for line in "$@"; do
    grep -qxF "  $line" "$tmp/$name.out" || got="$got (without the line \"$line\")"
  done
  if [ "$got" = "$want" ]; then
    echo "ok    self-test $name (exit $got)"
  else
    echo "FAIL  self-test $name: exit $got, expected $want"; sed 's/^/      /' "$tmp/$name.out" | head -20
    failures=$((failures + 1))
  fi
}
cat > "$ROOT/$p/read.cc" <<'EOF'
#define private public
#define protected public
#include "objects.h"
namespace toit {
word planted_read(Array* a, Stack* s, HeapObject* o) {
  return a->length() + s->top() + s->_word_at(Stack::LENGTH_OFFSET) + Smi::value(o->header()) +
         static_cast<word>(a->_word_at(Array::LENGTH_OFFSET));
}
}
EOF
cat > "$ROOT/$p/length.cc" <<'EOF'
#define private public
#define protected public
#include "objects.h"
namespace toit {
void planted_length(Array* a) { a->_set_length(1); }
}
EOF
cat > "$ROOT/$p/raw-top.cc" <<'EOF'
#define private public
#define protected public
#include "objects.h"
namespace toit {
void planted_raw_top(Stack* s) { s->_word_at_put(Stack::TOP_OFFSET, 0); }
}
EOF
cat > "$ROOT/$p/root-header.cc" <<'EOF'
#define private public
#define protected public
#include "objects.h"
namespace toit {
void planted_root_header(HeapObject* o) { *o->_root_at(HeapObject::HEADER_OFFSET) = Smi::from(0); }
}
EOF
cat > "$ROOT/$p/header.cc" <<'EOF'
#define private public
#define protected public
#include "objects.h"
namespace toit {
void planted_header(HeapObject* o) { o->_set_header(Smi::from(0)); }
}
EOF
cat > "$ROOT/$p/shrink.cc" <<'EOF'
#define private public
#define protected public
#include "objects.h"
namespace toit {
word planted_shrink(Stack* s, RootCallback* cb) { return s->shrink_v2_for_gc(s->top(), 0, true, cb); }
}
EOF
cat > "$ROOT/$p/filler.cc" <<'EOF'
#define private public
#define protected public
#include "objects.h"
#include "utils.h"
namespace toit {
void planted_filler(Object** words) { Utils::fill_words(words, 4, FreeListRegion::single_free_word_header()); }
}
EOF
cat > "$ROOT/$p/lambda.cc" <<'EOF'
#define private public
#define protected public
#include "objects.h"
namespace toit {
void planted_lambda(Stack* s) { auto f = [s]() { s->_set_top(0); }; f(); }
}
EOF
run clean 0 "$base"
run read 0 "$base" "$p/read.cc"
run length 1 "$base" "$p/length.cc" "call Array::_set_length $p/length.cc planted_length"
run raw-top 1 "$base" "$p/raw-top.cc" "write $p/raw-top.cc planted_raw_top"
run root-header 1 "$base" "$p/root-header.cc" "write $p/root-header.cc planted_root_header"
run header 1 "$base" "$p/header.cc" "call HeapObject::_set_header $p/header.cc planted_header"
run shrink 1 "$base" "$p/shrink.cc" "call Stack::shrink_v2_for_gc $p/shrink.cc planted_shrink"
run filler 1 "$base" "$p/filler.cc" "call FreeListRegion::single_free_word_header $p/filler.cc planted_filler"
run lambda 1 "$base" "$p/lambda.cc" "call Stack::_set_top $p/lambda.cc planted_lambda"
{ cat "$base"; echo "write src/objects.h Array::planted -- stale"; } > "$tmp/stale"
run stale 1 "$tmp/stale" "" "write src/objects.h Array::planted"
[ "$failures" = 0 ]
