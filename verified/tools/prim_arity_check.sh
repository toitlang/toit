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

# The verifier's primitive table (verified/spec/src/v2/prim_arity.rs) is
# what verified/tools/gen_prim_arity.toit generates from src/primitive.h,
# byte for byte. The table decides which primitive a verified method may
# name and with which arity; a hand edit or a forgotten regeneration after a
# change of src/primitive.h fails here. (The layout check compares the
# arities with the VM's at run time, not the names or the text.)
#
# Usage: prim_arity_check.sh               the check
#        prim_arity_check.sh --self-test   the check on planted inputs
# Environment: TOIT, the toit executable (default: toit on the PATH). The
# packages of verified/tools must be installed (make download-packages, or
# toit pkg install --project-root verified/tools).
# Exit status 0 when the table is up to date (all planted cases behave),
# 1 otherwise.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
TOIT="${TOIT:-$(command -v toit || true)}"
GEN="$HERE/gen_prim_arity.toit"
HEADER="$REPO/src/primitive.h"
TABLE="$REPO/verified/spec/src/v2/prim_arity.rs"

if [ -z "$TOIT" ] || ! [ -x "$TOIT" ]; then
  echo "prim_arity_check: no toit executable (TOIT, or toit on the PATH)" >&2
  exit 1
fi

run_check() {  # [--header PATH] [--table PATH]
  "$TOIT" run "$GEN" -- --check "$@"
}

if [ "${1:-}" != --self-test ]; then
  run_check
  exit $?
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/prim-arity-self-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
failures=0

# CASE NAME EXPECTED(pass|fail) HEADER TABLE
expect() {
  local name="$1" want="$2" header="$3" table="$4" got
  if run_check --header "$header" --table "$table" > "$WORK/$name.log" 2>&1; then
    got=pass
  elif grep -q '^FAIL: prim_arity: ' "$WORK/$name.log"; then
    got=fail
  else
    got="an error (not the check's verdict)"
  fi
  if [ "$got" = "$want" ]; then
    echo "ok   $name ($got)"
  else
    echo "FAIL $name: expected $want, got $got"
    sed 's/^/     /' "$WORK/$name.log"
    failures=$((failures + 1))
  fi
}

cp "$HEADER" "$WORK/primitive.h"
cp "$TABLE" "$WORK/prim_arity.rs"

# The repository's own pair.
expect up-to-date pass "$WORK/primitive.h" "$WORK/prim_arity.rs"

# An arity changed in the header (the table keeps the old one).
sed 's/^\(  PRIMITIVE(task_new, \)1)/\12)/' "$WORK/primitive.h" > "$WORK/arity.h"
cmp -s "$WORK/primitive.h" "$WORK/arity.h" && { echo "FAIL arity: the planted change did not apply"; failures=$((failures + 1)); }
expect arity fail "$WORK/arity.h" "$WORK/prim_arity.rs"

# A primitive renamed in the header (same arity: the layout check would
# not see it).
sed 's/^\(  PRIMITIVE(\)task_transfer\(, 2)\)/\1task_handover\2/' "$WORK/primitive.h" > "$WORK/name.h"
cmp -s "$WORK/primitive.h" "$WORK/name.h" && { echo "FAIL name: the planted change did not apply"; failures=$((failures + 1)); }
expect name fail "$WORK/name.h" "$WORK/prim_arity.rs"

# A module appended to the header (upstream's zephyr module came this way).
awk '
  /^  M\(zephyr, *MODULE_ZEPHYR\) *\\$/ { print; print "  M(planted, MODULE_PLANTED)                 \\"; next }
  { print }
  END { print ""; print "#define MODULE_PLANTED(PRIMITIVE)            \\"; print "  PRIMITIVE(one, 1)                          \\"; print "" }
' "$WORK/primitive.h" > "$WORK/module.h"
grep -q 'M(planted, MODULE_PLANTED)' "$WORK/module.h" || { echo "FAIL module: the planted module did not apply"; failures=$((failures + 1)); }
expect module fail "$WORK/module.h" "$WORK/prim_arity.rs"

# A hand edit of the table that keeps every name and arity (only the text).
sed '0,/^    ("core", &\[$/s//    ("core",  \&[/' "$WORK/prim_arity.rs" > "$WORK/text.rs"
cmp -s "$WORK/prim_arity.rs" "$WORK/text.rs" && { echo "FAIL text: the planted change did not apply"; failures=$((failures + 1)); }
expect text fail "$WORK/primitive.h" "$WORK/text.rs"

# An arity changed in the table only.
sed '0,/("task_new", 1)/s//("task_new", 0)/' "$WORK/prim_arity.rs" > "$WORK/table-arity.rs"
cmp -s "$WORK/prim_arity.rs" "$WORK/table-arity.rs" && { echo "FAIL table-arity: the planted change did not apply"; failures=$((failures + 1)); }
expect table-arity fail "$WORK/primitive.h" "$WORK/table-arity.rs"

# No table file.
expect missing fail "$WORK/primitive.h" "$WORK/absent.rs"

if [ $failures -ne 0 ]; then
  echo "prim_arity_check self-test: $failures failure(s)"
  exit 1
fi
echo "prim_arity_check self-test: all cases behave"
