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

# The writers of the heap view (verified/gc/REFINE.md 8.9 and 8.11): every
# function of the verified core that could change the heap view
# (`view::Heap`) or write memory outside Verus' permission discipline is
# listed, with its kind, in verified/core/heap-writers.txt. What is
# enforced, and by what:
#
#   (1) Rust's privacy: `pub struct Heap` in verified/core/src/view.rs has
#       no `pub`, `pub(crate)`, `pub(super)` or `pub(in ...)` field, and
#       view.rs declares no child module. So only view.rs's code can touch
#       a `Heap`'s fields; every other module changes a `Heap` only by
#       calling view.rs's functions, by replacing it with another `Heap`
#       value (which only view.rs can make: see (6)), or by code outside
#       Verus' checks (see (3)).
#   (2) view.rs's candidates: every item of view.rs (function, method of
#       any type, trait impl's method, struct, top level) that has, outside
#       comments and strings and outside `spec fn`s, one of
#         - `mut` in any case (`&mut`, `&'a mut`, `mut self`, `*mut`,
#           `DerefMut`, `borrow_mut`, `Option<&mut Heap>`, ...),
#         - `unsafe`, or an interior-mutability type (`Cell`, `Mutex`,
#           `RwLock`, `Atomic...`),
#         - in an executable function's signature: a by-value receiver
#           (`(self`, `self` alone on a line), a typed receiver (`self:`,
#           `self: Box<Self>`), or a `Heap`/`Self` by value (`: Heap`,
#           `<Heap>`, `<Self>`),
#         - a `Heap {` or `Self {` struct expression or pattern (in `impl
#           Heap`), or `Heap::new`/`Self::new`,
#         - an item-position macro invocation (`NAME!(...)` directly in an
#           `impl`, `trait`, `mod` or at the top level, except the file's
#           `verus!`),
#       is listed with FILE `view.rs`. A `macro_rules!` in view.rs fails
#       outright (a macro could make a method the check cannot see).
#   (3) the crate's escape hatches: every item of every source file of
#       verified/core/src (recursively) that has `unsafe`, `external_body`,
#       `external_fn_specification`, `assume_specification`, `assume_new`,
#       `verifier::external`, `extern "..."`, `no_mangle`, a raw permission
#       write or read (`ptr_mut_write`, `ptr_mut_read`), `PPtr`, `PCell`,
#       `UnsafeCell`, `transmute`, `write_volatile`, `static mut`,
#       `from_raw_parts_mut` or `asm!` is listed with its file. These are
#       the places where memory may change other than through a permission
#       Verus has checked (or where a permission is made from nothing).
#   (4) no other source file names `HeapMem` or `CardBytes` (the heap
#       view's permission types) outside a comment;
#   (5) no other source file has an `impl` block for `Heap`;
#   (6) every use of `Heap::new` outside view.rs (a new heap view: a
#       derivation point) is in a listed item, and no source file renames
#       `Heap` (`Heap as`, `type X = ...Heap;`).
#   (7) the scanned files are the crate's sources: no source file has
#       `path =` (a `#[path]` attribute, also inside `cfg_attr`; also with
#       the line broken before the `=`), an attribute whose name is a
#       macro parameter (`#[$a ...]`) or stands on another line than its
#       `#[`, or the name `include` (`include!`, `include_str!`,
#       `include_bytes!`, also qualified or renamed by a `use`);
#       verified/core/src holds only plain `*.rs` files (no other file, no
#       link); there is no verified/core/build.rs and no `build =` or
#       `path =` key of its own in verified/core/Cargo.toml (a
#       dependency's inline `path` is fine). With --dep-info FILE
#       (verified/check.sh section core-store-test, after it builds the
#       crate for 64 and 32 bits): every file in rustc's dep-info of the
#       crate is a scanned one.
#       So no text reaches the compiler as part of the crate except the
#       files (2)-(6) scan (rustc reads a module only from `mod NAME;` as
#       NAME.rs or NAME/mod.rs under src, without `#[path]`).
# The list is EXACT: an item found by (2), (3) or (6) that is not listed
# fails, a listed item that none of them finds fails (stale), a line
# without a known KIND or without a `# reason` fails.
#
# So, between two derivation points, the heap view's permissions change
# only in the listed items of view.rs (the only code that can reach them)
# and memory changes outside Verus' permissions only in the listed escape
# hatches; every other function of the core changes the heap view only by
# calling listed ones. What the check does NOT establish: that the KIND
# given to an item is right (review), what a listed trusted body does
# (TRUSTED.md, trusted-quotes), the C++ side.
#
# Items are found by verified/tools/rust_items.awk (comments, strings and
# character literals removed; an occurrence it cannot place is attributed
# to an enclosing item or to `-`, which then must be listed: fail-closed).
#
# Usage: heap_writers_check.sh [--root DIR]   (default: this repository)
#        heap_writers_check.sh --found [--root DIR]  (print what (2), (3),
#                                                     (6) find, with why)
#        heap_writers_check.sh [--root DIR] --dep-info FILE  (also (7)'s
#            comparison with rustc's dep-info FILE of the crate)
#        heap_writers_check.sh --self-test
# Exit status 0 when the check passes, 1 when it fails, 2 on usage errors.

set -u -o pipefail

TOOLS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TOOLS/../.." && pwd)"
SELF_TEST=0
FOUND=0
DEP_INFO=""

while [ $# -gt 0 ]; do
  case "$1" in
    --root) shift; ROOT="$(cd "$1" && pwd)" || exit 2 ;;
    --self-test) SELF_TEST=1 ;;
    --found) FOUND=1 ;;
    --dep-info) shift; DEP_INFO="$1" ;;
    -h|--help) sed -n '/^# The writers/,/^# Exit status/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

KINDS="store alloc helper window cxx-alloc derivation stack read other local type decl"

# The patterns of (2), (3) and (6) (ERE, for rust_items.awk).
VIEW_PAT='[Mm][Uu][Tt]|unsafe|Cell|Mutex|RwLock|Atomic|fn[ \t]+[A-Za-z_][A-Za-z0-9_]*[^(]*[(][ \t]*self[ \t]*[,)]|^[ \t]*self[ \t]*[,)]|(^|[^A-Za-z0-9_&])self[ \t]*:|:[ \t]*(Heap|Self)[ \t]*[,)>=]|<[ \t]*(Heap|Self)[ \t]*[,>]|((struct|impl|for)[ \t]+)?(Heap|Self)[ \t]*[{]|(Heap|Self)[ \t]*::[ \t]*new([^A-Za-z0-9_]|$)|[A-Za-z_][A-Za-z0-9_]*![ \t]*[({[]|macro_rules'
HATCH_PAT='unsafe|external_body|external_fn_specification|assume_specification|assume_new|verifier::external([^_A-Za-z0-9]|$)|extern[ \t]*"|no_mangle|ptr_mut_write|ptr_mut_read|PPtr|PCell|UnsafeCell|transmute|write_volatile|static[ \t]+mut|from_raw_parts_mut|asm!'
NEW_PAT='Heap[ \t]*::[ \t]*new([^A-Za-z0-9_]|$)'
RENAME_PAT='Heap[ \t]+as[ \t]|type[ \t]+[A-Za-z_][A-Za-z0-9_]*[^=;]*=[^;]*Heap[ \t]*(;|$)'
# (7): a file read into the crate other than as a module of src.
INCLUDE_PAT='(^|[^A-Za-z0-9_])path[ \t]*(=|$)|#!?[ \t]*[[][ \t]*([$]|$)|(^|[^A-Za-z0-9_])include(_str|_bytes)?([^A-Za-z0-9_]|$)'

# FILE <TAB> PATH <TAB> WHY for every item (2), (3), (6) find.
found() {  # ROOT
  local src="$1/verified/core/src"
  (
    cd "$src" || exit 1
    RUST_ITEMS_PAT="$VIEW_PAT" awk -f "$TOOLS/rust_items.awk" view.rs | awk -F'\t' '
      $4 == "spec_fn" { next }
      $5 ~ /^(struct|impl|for)[ \t]/ { next }
      $5 ~ /Self/ && $3 !~ /^Heap(::|$)/ { next }
      $5 ~ /!/ && $5 !~ /^macro_rules/ && ($4 ~ /fn$/ || $4 == "assume_spec" || $4 == "struct") { next }
      $5 ~ /^verus!/ && $3 == "-" { next }
      $5 ~ /self|Heap|Self/ && $5 !~ /[{]|new/ && !($6 == "head" && $4 == "fn") { next }
      { printf "%s\t%s\t(2) %s\n", $1, $3, $5 }' || exit 1
    find . -name '*.rs' | sed 's,^\./,,' | sort | while IFS= read -r f; do
      RUST_ITEMS_PAT="$HATCH_PAT" awk -f "$TOOLS/rust_items.awk" "$f" | awk -F'\t' '{ printf "%s\t%s\t(3) %s\n", $1, $3, $5 }' || exit 1
      if [ "$f" != view.rs ]; then
        RUST_ITEMS_PAT="$NEW_PAT" awk -f "$TOOLS/rust_items.awk" "$f" | awk -F'\t' '{ printf "%s\t%s\t(6) %s\n", $1, $3, $5 }' || exit 1
      fi
    done || exit 1
  )
}

check() {  # ROOT
  local root="$1"
  local src="$root/verified/core/src"
  local view="$src/view.rs"
  local list="$root/verified/core/heap-writers.txt"
  local status=0 work
  if [ ! -f "$view" ] || [ ! -f "$list" ]; then
    echo "heap-writers: missing $view or $list"
    return 1
  fi
  work="$(mktemp -d "${TMPDIR:-/tmp}/heap-writers.XXXXXX")"

  # (1) Heap's fields are private; no child module in view.rs.
  awk '
    /^pub struct Heap[ \t]*\{/ { inside = 1; next }
    inside && /^}/ { inside = 0 }
    inside {
      line = $0; sub(/\/\/.*$/, "", line)
      if (line ~ /^[ \t]*pub([ \t(]|$)/) printf "  line %d: %s\n", FNR, $0
    }
  ' "$view" > "$work/pubfields"
  if ! grep -q '^pub struct Heap[ \t]*{' "$view"; then
    echo "FAIL (1): view.rs has no 'pub struct Heap {' (the check cannot find the struct)"
    status=1
  elif [ -s "$work/pubfields" ]; then
    echo "FAIL (1): view.rs's Heap has a public field (its memory must stay private to view.rs):"
    cat "$work/pubfields"
    status=1
  else
    echo "ok (1): Heap's fields are private to view.rs"
  fi
  RUST_ITEMS_PAT='(^|[^A-Za-z0-9_])mod[ \t]+[A-Za-z_]' awk -f "$TOOLS/rust_items.awk" "$view" > "$work/mods"
  if [ -s "$work/mods" ]; then
    echo "FAIL (1): view.rs declares a module (it could see Heap's private memory):"
    awk -F'\t' '{ printf "  line %s: %s\n", $2, $5 }' "$work/mods"
    status=1
  fi
  RUST_ITEMS_PAT='macro_rules' awk -f "$TOOLS/rust_items.awk" "$view" > "$work/macros"
  if [ -s "$work/macros" ]; then
    echo "FAIL (2): view.rs defines a macro (a macro could make a function the check cannot see):"
    awk -F'\t' '{ printf "  line %s: %s\n", $2, $3 }' "$work/macros"
    status=1
  fi

  # The list.
  awk '
    /^[ \t]*(#|$)/ { next }
    {
      line = $0
      reason = ""
      if (index(line, "#") > 0) { reason = substr(line, index(line, "#") + 1); line = substr(line, 1, index(line, "#") - 1) }
      n = split(line, f, /[ \t]+/)
      if (f[1] == "") { for (i = 1; i < n; i++) f[i] = f[i + 1]; n-- }
      if (f[n] == "") n--
      gsub(/^[ \t]+|[ \t]+$/, "", reason)
      printf "%s\t%s\t%s\t%d\t%s\n", f[2], f[3], f[1], n, reason
    }
  ' "$list" > "$work/listed.raw"
  awk -F'\t' -v kinds="$KINDS" '
    BEGIN { n = split(kinds, k, " "); for (i = 1; i <= n; i++) ok[k[i]] = 1 }
    $4 != 3 || !($3 in ok) || $5 == "" { printf "  %s %s %s  (want: KIND FILE PATH  # reason; KIND one of: %s)\n", $3, $1, $2, kinds }
  ' "$work/listed.raw" > "$work/badlines"
  if [ -s "$work/badlines" ]; then
    echo "FAIL: $list has malformed lines:"
    cat "$work/badlines"
    status=1
  fi
  cut -f1,2 "$work/listed.raw" | sort > "$work/listed.all"
  sort -u "$work/listed.all" > "$work/listed"
  if ! cmp -s "$work/listed.all" "$work/listed"; then
    echo "FAIL: $list lists an item twice:"
    uniq -d "$work/listed.all" | sed 's/^/  /'
    status=1
  fi

  # (2), (3), (6) against the list.
  found "$root" > "$work/found.why" || { echo "FAIL: cannot scan $src"; status=1; }
  cut -f1,2 "$work/found.why" | sort -u > "$work/found"
  comm -23 "$work/found" "$work/listed" > "$work/unlisted"
  comm -13 "$work/found" "$work/listed" > "$work/stale"
  if [ -s "$work/unlisted" ]; then
    echo "FAIL (2,3,6): items that may change the heap view or write memory outside Verus' permissions, not in $list:"
    while IFS=$'\t' read -r f p; do
      printf '  %s %s:' "$f" "$p"
      awk -F'\t' -v f="$f" -v p="$p" '$1 == f && $2 == p { printf " %s;", $3 }' "$work/found.why"
      echo
    done < "$work/unlisted"
    echo "  (list each with its KIND and reason; verified/gc/REFINE.md 8.11 says what each kind means)"
    status=1
  fi
  if [ -s "$work/stale" ]; then
    echo "FAIL (2,3,6): listed items that the check does not find (stale list entries):"
    sed 's/\t/ /; s/^/  /' "$work/stale"
    status=1
  fi
  if [ ! -s "$work/unlisted" ] && [ ! -s "$work/stale" ]; then
    echo "ok (2,3,6): $(wc -l < "$work/found") items, exactly the list's ($(awk -F'\t' '{ print $3 }' "$work/listed.raw" | sort | uniq -c | awk '{ printf "%s%s %s", sep, $1, $2; sep = ", " }'))"
  fi

  # (4), (5), (6) renames: the other source files.
  : > "$work/names"
  : > "$work/impls"
  : > "$work/renames"
  local f rel
  while IFS= read -r f; do
    rel="${f#"$src"/}"
    RUST_ITEMS_PAT='(^|[^A-Za-z0-9_])(HeapMem|CardBytes)([^A-Za-z0-9_]|$)' awk -f "$TOOLS/rust_items.awk" "$f" \
      | awk -F'\t' -v rel="$rel" '{ printf "  %s:%s: %s\n", rel, $2, $5 }' > "$work/names.1"
    RUST_ITEMS_PAT="$RENAME_PAT" awk -f "$TOOLS/rust_items.awk" "$f" \
      | awk -F'\t' -v rel="$rel" '{ printf "  %s:%s: %s\n", rel, $2, $5 }' >> "$work/renames"
    [ "$f" = "$view" ] && continue
    cat "$work/names.1" >> "$work/names"
    sed 's,//.*$,,' "$f" | awk -v rel="$rel" '
      /^[ \t]*(pub(\([^)]*\))?[ \t]+)?(unsafe[ \t]+)?impl([ \t<]|$)/ {
        t = $0
        sub(/^[ \t]*(pub(\([^)]*\))?[ \t]+)?(unsafe[ \t]+)?impl[ \t]*/, "", t)
        if (substr(t, 1, 1) == "<") {
          d = 0
          for (i = 1; i <= length(t); i++) {
            c = substr(t, i, 1)
            if (c == "<") d++
            else if (c == ">") { d--; if (d == 0) break }
          }
          t = substr(t, i + 1)
        }
        if (match(t, /[ \t]for[ \t]+/)) t = substr(t, RSTART + RLENGTH)
        sub(/^[ \t]+/, "", t)
        sub(/^&[ \t]*(mut[ \t]+)?/, "", t)
        sub(/[ \t<{].*$/, "", t)
        n = split(t, parts, "::")
        if (parts[n] == "Heap") printf "  %s:%d: %s\n", rel, FNR, $0
      }
    ' >> "$work/impls"
  done < <(find "$src" -name '*.rs' | sort)
  if [ -s "$work/names" ]; then
    echo "FAIL (4): a source file other than view.rs names HeapMem or CardBytes:"
    cat "$work/names"
    status=1
  else
    echo "ok (4): no source file other than view.rs names HeapMem or CardBytes"
  fi
  if [ -s "$work/impls" ]; then
    echo "FAIL (5): an impl block for Heap outside view.rs:"
    cat "$work/impls"
    status=1
  else
    echo "ok (5): every impl block for Heap is in view.rs"
  fi
  if [ -s "$work/renames" ]; then
    echo "FAIL (6): a source file renames Heap (its uses could not be found by name):"
    cat "$work/renames"
    status=1
  else
    echo "ok (6): no source file renames Heap"
  fi

  # (7) The scanned files are the crate's sources: no source text reaches
  # the compiler except the `*.rs` files under src that (2)-(6) scan.
  : > "$work/incl"
  while IFS= read -r f; do
    rel="${f#"$src"/}"
    RUST_ITEMS_PAT="$INCLUDE_PAT" awk -f "$TOOLS/rust_items.awk" "$f" \
      | awk -F'\t' -v rel="$rel" '{ printf "  %s:%s: %s\n", rel, $2, $5 }' >> "$work/incl"
  done < <(find "$src" -name '*.rs' | sort)
  if [ -s "$work/incl" ]; then
    echo "FAIL (7): a source file reads another file into the crate (#[path], include!, include_str!, include_bytes!, or the name include):"
    cat "$work/incl"
    status=1
  else
    echo "ok (7): no #[path], include!, include_str! or include_bytes! in the core's sources"
  fi
  (cd "$src" && find . -mindepth 1 \( -type l -o \( ! -type d ! -name '*.rs' \) -o \( -type d -name '*.rs' \) \) | sed 's,^\./,  ,' | sort) > "$work/nonrs"
  if [ -s "$work/nonrs" ]; then
    echo "FAIL (7): verified/core/src has a file that is not a plain *.rs file, or a link (only *.rs files are scanned):"
    cat "$work/nonrs"
    status=1
  else
    echo "ok (7): verified/core/src has only plain *.rs files"
  fi
  local cargo="$root/verified/core/Cargo.toml"
  : > "$work/build"
  [ -e "$root/verified/core/build.rs" ] && echo "  verified/core/build.rs exists" >> "$work/build"
  if [ -f "$cargo" ]; then
    # A build script, or a target whose sources are elsewhere (`path =` as
    # a key of its own, not inside a dependency's inline table).
    sed 's/#.*$//' "$cargo" | awk '/^[ \t]*(build|path)[ \t]*=/ { printf "  Cargo.toml:%d: %s\n", NR, $0 }' >> "$work/build"
  fi
  if [ -s "$work/build" ]; then
    echo "FAIL (7): a build script or a target path in verified/core (code the check does not scan):"
    cat "$work/build"
    status=1
  else
    echo "ok (7): no build script and no target path in verified/core/Cargo.toml"
  fi
  if [ -n "$DEP_INFO" ]; then
    # rustc's dep-info of a build of the crate: every source file it read
    # is a scanned one.
    if [ ! -f "$DEP_INFO" ]; then
      echo "FAIL (7): no dep-info file $DEP_INFO"
      status=1
    else
      awk 'NR == 1 { sub(/^[^:]*:[ \t]*/, ""); n = split($0, a, /[ \t]+/); for (i = 1; i <= n; i++) if (a[i] != "") print a[i]; exit }' "$DEP_INFO" \
        | (cd "$root/verified/core" && xargs -r realpath -m --) | sort -u > "$work/dep"
      find "$src" -name '*.rs' | xargs -r realpath -m -- | sort -u > "$work/scanned"
      comm -23 "$work/dep" "$work/scanned" | sed 's/^/  /' > "$work/dep.extra"
      if [ ! -s "$work/dep" ]; then
        echo "FAIL (7): the dep-info file $DEP_INFO lists no source"
        status=1
      elif [ -s "$work/dep.extra" ]; then
        echo "FAIL (7): the compiler read files of the crate the check does not scan ($DEP_INFO):"
        cat "$work/dep.extra"
        status=1
      else
        echo "ok (7): the $(wc -l < "$work/dep") files rustc read for the crate ($(basename "$DEP_INFO")) are all scanned"
      fi
    fi
  fi

  rm -rf "$work"
  return $status
}

self_test() {
  local work failures=0
  work="$(mktemp -d "${TMPDIR:-/tmp}/heap-writers-self-test.XXXXXX")"
  local base="$work/base"
  mkdir -p "$base/verified/core"
  cp -r "$ROOT/verified/core/src" "$base/verified/core/src"
  cp "$ROOT/verified/core/heap-writers.txt" "$base/verified/core/"

  expect() {  # NAME WANT(pass|fail) DIR
    local out r
    out="$(check "$3" 2>&1)"
    r=$?
    if { [ "$2" = pass ] && [ $r -eq 0 ]; } || { [ "$2" = fail ] && [ $r -ne 0 ]; }; then
      if [ "$2" = fail ]; then
        echo "ok: $1: fails: $(echo "$out" | grep -m1 -A1 "^FAIL" | tr "\n" " " | cut -c1-160)"
      else
        echo "ok: $1: passes"
      fi
    else
      echo "SELF-TEST FAILURE: $1 should $2 (status $r):"
      echo "$out" | sed 's/^/    /'
      failures=$((failures + 1))
    fi
  }
  variant() {  # NAME: a fresh copy of the base in $work/NAME
    rm -rf "${work:?}/$1"
    cp -r "$base" "$work/$1"
    echo "$work/$1"
  }
  append() {  # NAME TEXT: a variant with TEXT appended to view.rs; expect failure
    local d
    d="$(variant "$1")"
    printf '%s\n' "$2" >> "$d/verified/core/src/view.rs"
    expect "$1" fail "$d"
  }

  expect "unmodified copy" pass "$base"

  local d
  d="$(variant new-method)"
  sed -i '0,/^impl Heap {/s//impl Heap {\n    pub fn seeded_writer(\&mut self, x: usize) { }/' "$d/verified/core/src/view.rs"
  grep -q seeded_writer "$d/verified/core/src/view.rs" || { echo "SELF-TEST FAILURE: seeding new-method"; failures=$((failures + 1)); }
  expect "a new &mut self method of Heap" fail "$d"

  d="$(variant new-method-multiline)"
  sed -i '0,/^impl Heap {/s//impl Heap {\n    fn seeded_writer2(\n        \&mut self,\n        x: usize,\n    ) { }/' "$d/verified/core/src/view.rs"
  expect "a new &mut self method of Heap (receiver on its own line)" fail "$d"

  d="$(variant by-value)"
  sed -i '0,/^impl Heap {/s//impl Heap {\n    pub fn seeded_into(self) -> Self { self }/' "$d/verified/core/src/view.rs"
  expect "a new by-value self method of Heap" fail "$d"

  d="$(variant by-value-multiline)"
  sed -i '0,/^impl Heap {/s//impl Heap {\n    pub fn seeded_into2(\n        self,\n    ) -> Self { self }/' "$d/verified/core/src/view.rs"
  expect "a new by-value self method of Heap (receiver on its own line)" fail "$d"

  d="$(variant second-impl)"
  printf '\nverus! {\nimpl Heap {\n    pub fn seeded_writer3(&mut self) { }\n}\n}\n' >> "$d/verified/core/src/view.rs"
  expect "a new &mut self method in another impl Heap block of view.rs" fail "$d"

  d="$(variant pub-mem)"
  sed -i 's/^    mem: Tracked<HeapMem>,/    pub mem: Tracked<HeapMem>,/' "$d/verified/core/src/view.rs"
  grep -q '^    pub mem: Tracked<HeapMem>,' "$d/verified/core/src/view.rs" || { echo "SELF-TEST FAILURE: seeding pub-mem"; failures=$((failures + 1)); }
  expect "a public mem field" fail "$d"

  d="$(variant crate-mem)"
  sed -i 's/^    mem: Tracked<HeapMem>,/    pub(crate) mem: Tracked<HeapMem>,/' "$d/verified/core/src/view.rs"
  expect "a pub(crate) mem field" fail "$d"

  append child-mod 'mod seeded_child {
}'

  d="$(variant new-helper)"
  sed -i '0,/^} \/\/ verus!/s//fn seeded_helper(Tracked(m): Tracked<\&mut HeapMem>, a: usize) { }\n\n} \/\/ verus!/' "$d/verified/core/src/view.rs"
  grep -q seeded_helper "$d/verified/core/src/view.rs" || { echo "SELF-TEST FAILURE: seeding new-helper"; failures=$((failures + 1)); }
  expect "a new helper taking Tracked<&mut HeapMem>" fail "$d"

  d="$(variant new-proof-helper)"
  sed -i '0,/^} \/\/ verus!/s//proof fn seeded_proof(tracked c: \&mut CardBytes) { }\n\n} \/\/ verus!/' "$d/verified/core/src/view.rs"
  expect "a new proof helper taking &mut CardBytes" fail "$d"

  d="$(variant other-file)"
  printf '\nfn seeded_other(m: &crate::view::HeapMem) { }\n' >> "$d/verified/core/src/gcbridge.rs"
  expect "another file names HeapMem" fail "$d"

  d="$(variant other-impl)"
  printf '\nimpl crate::view::Heap {\n    pub fn seeded_elsewhere(&self) { }\n}\n' >> "$d/verified/core/src/exec.rs"
  expect "an impl block for Heap in another file" fail "$d"

  d="$(variant stale)"
  echo "store view.rs Heap::seeded_absent  # a stale entry" >> "$d/verified/core/heap-writers.txt"
  expect "a stale list entry" fail "$d"

  d="$(variant unlisted)"
  sed -i '/ view\.rs write_hash /d' "$d/verified/core/heap-writers.txt"
  expect "a helper removed from the list" fail "$d"

  d="$(variant no-reason)"
  sed -i 's/^\(helper *view\.rs write_hash\) .*$/\1/' "$d/verified/core/heap-writers.txt"
  grep -qx 'helper *view\.rs write_hash' "$d/verified/core/heap-writers.txt" || { echo "SELF-TEST FAILURE: seeding no-reason"; failures=$((failures + 1)); }
  expect "a list entry without a reason" fail "$d"

  d="$(variant bad-kind)"
  sed -i 's/^helper\( *view\.rs write_hash .*\)$/writer\1/' "$d/verified/core/heap-writers.txt"
  grep -q '^writer *view\.rs write_hash' "$d/verified/core/heap-writers.txt" || { echo "SELF-TEST FAILURE: seeding bad-kind"; failures=$((failures + 1)); }
  expect "a list entry with an unknown kind" fail "$d"

  d="$(variant comment-only)"
  printf '\n// HeapMem in a comment is no use of it; unsafe { *(0 as *mut usize) = 0 } neither.\n' >> "$d/verified/core/src/exec.rs"
  printf '\n/* unsafe fn seeded(h: &mut Heap) {} */\n' >> "$d/verified/core/src/view.rs"
  expect "HeapMem, unsafe and &mut Heap in comments" pass "$d"

  # The review's writers the former check did not see
  # (opentoit-sandbox-artifacts/review-core-store-frame/heap-writers-defeat.sh:
  # each appended to view.rs).
  append defeat-freefn 'pub fn poke(h: &mut Heap, a: usize) { h.remembered_set_bias = a; }'
  append defeat-traitimpl 'impl core::ops::AddAssign<usize> for Heap { fn add_assign(&mut self, a: usize) { self.remembered_set_bias = a; } }'
  append defeat-othertype 'impl StackMem { pub fn poke(&mut self, h: &mut Heap) { h.remembered_set_bias = 0; } }'
  append defeat-refself 'impl Heap { pub fn sneaky(&self, obj: usize) { unsafe { *((obj - 1) as *mut usize) = 0; } } }'
  append defeat-lifetime "impl Heap { pub fn lt<'a>(&'a mut self) { self.remembered_set_bias = 0; } }"
  append defeat-macro 'macro_rules! mk { () => { pub fn viamacro(&mut self) { self.remembered_set_bias = 0; } } }
impl Heap { mk!(); }'
  append defeat-selfbox 'impl Heap { pub fn boxed(self: Box<Self>) -> Box<Self> { self } }'
  append defeat-optionmut 'pub fn take(h: Option<&mut Heap>) { if let Some(h) = h { h.remembered_set_bias = 0; } }'

  # More writers of the same families.
  append macro-call-only 'impl Heap { seeded_macro_from_elsewhere!(); }'
  append struct-literal 'impl Heap { pub fn seeded_copy(&self) -> Heap { Heap { remembered_set_bias: 0, mem: Tracked::assume_new(), acct: Ghost::assume_new() } } }'
  append by-value-param 'pub fn seeded_take(h: Heap) -> usize { 0 }'
  append refcell 'pub fn seeded_swap(a: &core::cell::RefCell<Heap>, b: &core::cell::RefCell<Heap>) { a.swap(b) }'
  append deref-generic 'pub fn seeded_deref<T: core::ops::DerefMut<Target = Heap>>(x: T) { }'
  append wrapper-struct "pub struct SeededWrap<'a>(&'a mut Heap);"
  d="$(variant escape-elsewhere)"
  printf '\nfn seeded_raw(a: usize) { unsafe { core::ptr::write(a as *mut usize, 0) } }\n' >> "$d/verified/core/src/exec.rs"
  expect "an unsafe raw write in another file" fail "$d"
  d="$(variant assume-new-elsewhere)"
  printf '\nverus! {\nfn seeded_forge() { let tracked p: PointsTo<usize> = Tracked::assume_new().get(); }\n}\n' >> "$d/verified/core/src/prims/fp.rs"
  expect "an assume_new in a subdirectory's file" fail "$d"
  d="$(variant external-body-elsewhere)"
  printf '\nverus! {\n#[verifier::external_body]\npub fn seeded_trusted(heap: &crate::view::Heap) { }\n}\n' >> "$d/verified/core/src/exec.rs"
  expect "an external_body function in another file" fail "$d"
  d="$(variant new-heap-elsewhere)"
  printf '\nfn seeded_derive(b: usize) { let h = crate::view::Heap::new(b); }\n' >> "$d/verified/core/src/exec.rs"
  expect "a Heap::new call in another file" fail "$d"
  d="$(variant rename)"
  printf '\nuse crate::view::Heap as SeededHeap;\n' >> "$d/verified/core/src/exec.rs"
  expect "Heap renamed in another file" fail "$d"

  # (7): the re-review's writers that reach the crate from files the check
  # did not scan (opentoit-sandbox-artifacts/review-core-store-frame-2/
  # heap-writers-defeat-2.sh: pathmod, pathinc, includebody, includeother,
  # includeitem), and more of the same family.
  d="$(variant defeat2-pathmod)"
  mkdir -p "$d/verified/core/extra"
  printf 'pub fn poke(a: usize) { unsafe { *(a as *mut usize) = 0; } }\n' > "$d/verified/core/extra/evil.rs"
  printf '\n#[path = "../extra/evil.rs"]\npub mod evil_path;\n' >> "$d/verified/core/src/lib.rs"
  expect "defeat2-pathmod: a module outside src through #[path]" fail "$d"
  d="$(variant defeat2-pathinc)"
  printf 'pub fn poke(a: usize) { unsafe { *(a as *mut usize) = 0; } }\n' > "$d/verified/core/src/evil.inc"
  printf '\n#[path = "evil.inc"]\npub mod evil_inc;\n' >> "$d/verified/core/src/lib.rs"
  expect "defeat2-pathinc: a non-.rs module under src through #[path]" fail "$d"
  d="$(variant pathinc-only-attr)"
  printf '\n#[cfg_attr(all(), path = "evil.rs.txt")]\npub mod evil_attr;\n' >> "$d/verified/core/src/lib.rs"
  expect "a #[path] spelled through cfg_attr" fail "$d"
  # The confirmation pass's two forms (opentoit-sandbox-artifacts/
  # review-core-store-frame-3/, p1 and p2).
  d="$(variant path-broken-line)"
  mkdir -p "$d/verified/core/extra"
  printf 'pub fn poke(a: usize) { unsafe { *(a as *mut usize) = 0; } }\n' > "$d/verified/core/extra/evil.rs"
  printf '\n#[path\n  = "../extra/evil.rs"]\npub mod evil_broken;\n' >> "$d/verified/core/src/lib.rs"
  expect "a #[path] with a line break before its =" fail "$d"
  d="$(variant path-macro-param)"
  mkdir -p "$d/verified/core/extra"
  printf 'pub fn poke(a: usize) { unsafe { *(a as *mut usize) = 0; } }\n' > "$d/verified/core/extra/evil.rs"
  printf '\nmacro_rules! seeded_mod { ($a:ident, $f:literal) => { #[$a = $f] pub mod evil_macro; } }\nseeded_mod!(path, "../extra/evil.rs");\n' >> "$d/verified/core/src/lib.rs"
  expect "a #[path] whose name comes from a macro parameter" fail "$d"
  d="$(variant defeat2-includebody)"
  printf 'unsafe { *((obj - 1) as *mut usize) = 0; }\n' > "$d/verified/core/src/body.in"
  printf 'impl Heap { pub fn innocent(&self, obj: usize) { include!("body.in") } }\n' >> "$d/verified/core/src/view.rs"
  expect "defeat2-includebody: include! in a &self method of view.rs" fail "$d"
  d="$(variant defeat2-includeother)"
  printf 'unsafe { *(a as *mut usize) = 0; }\n' > "$d/verified/core/src/body.in"
  printf '\npub fn innocent2(a: usize) { include!("body.in") }\n' >> "$d/verified/core/src/exec.rs"
  expect "defeat2-includeother: include! in a function of another file" fail "$d"
  d="$(variant defeat2-includeitem)"
  printf 'pub fn poke3(a: usize) { unsafe { *(a as *mut usize) = 0; } }\n' > "$d/verified/core/src/items.in"
  printf '\ninclude!("items.in");\n' >> "$d/verified/core/src/exec.rs"
  expect "defeat2-includeitem: include! at item position in another file" fail "$d"
  d="$(variant include-rs-only)"
  printf 'pub fn poke4(a: usize) { }\n' > "$d/verified/core/src/items_rs.rs"
  printf '\ncore::include!("items_rs.rs");\n' >> "$d/verified/core/src/exec.rs"
  expect "a qualified include! of a .rs file under src" fail "$d"
  d="$(variant include-renamed)"
  printf '\nuse core::include as seeded_inc;\n' >> "$d/verified/core/src/exec.rs"
  expect "include renamed by a use" fail "$d"
  d="$(variant include-str)"
  printf '\npub const SEEDED: &str = include_str!("exec.rs");\n' >> "$d/verified/core/src/exec.rs"
  expect "include_str!" fail "$d"
  d="$(variant include-bytes)"
  printf '\npub const SEEDED_B: &[u8] = include_bytes ! ("exec.rs");\n' >> "$d/verified/core/src/exec.rs"
  expect "include_bytes! with spaces" fail "$d"
  d="$(variant non-rs-file)"
  : > "$d/verified/core/src/prims/notes.txt"
  expect "a non-.rs file in a subdirectory of src" fail "$d"
  d="$(variant link-file)"
  ln -s exec.rs "$d/verified/core/src/seeded_link.rs"
  expect "a symbolic link under src" fail "$d"
  d="$(variant build-rs)"
  printf 'fn main() { }\n' > "$d/verified/core/build.rs"
  expect "a build.rs in verified/core" fail "$d"
  d="$(variant cargo-build-key)"
  printf '[package]\nname = "x"\nbuild = "gen/build.rs"\n[dependencies]\ntoit_spec = { path = "../spec" }\n' > "$d/verified/core/Cargo.toml"
  expect "a build key in Cargo.toml" fail "$d"
  d="$(variant cargo-lib-path)"
  printf '[package]\nname = "x"\n[lib]\npath = "../elsewhere/lib.rs"\n[dependencies]\ntoit_spec = { path = "../spec" }\n' > "$d/verified/core/Cargo.toml"
  expect "a [lib] path in Cargo.toml" fail "$d"
  d="$(variant cargo-dep-path)"
  printf '[package]\nname = "x"\n[dependencies]\ntoit_spec = { path = "../spec", default-features = false }\n' > "$d/verified/core/Cargo.toml"
  expect "a dependency's path in Cargo.toml (no target of the crate)" pass "$d"
  d="$(variant dep-info-ok)"
  printf '%s: src/lib.rs src/view.rs src/prims/mod.rs\n\nsrc/lib.rs:\n' "$d/out.rlib" > "$d/ok.d"
  local save_dep="$DEP_INFO"
  DEP_INFO="$d/ok.d"
  expect "a dep-info whose files are all scanned" pass "$d"
  printf '%s: src/lib.rs src/view.rs src/body.in ../extra/evil.rs\n\nsrc/lib.rs:\n' "$d/out.rlib" > "$d/bad.d"
  DEP_INFO="$d/bad.d"
  expect "a dep-info naming files the check did not scan" fail "$d"
  DEP_INFO="$d/missing.d"
  expect "a missing dep-info file" fail "$d"
  DEP_INFO="$save_dep"

  rm -rf "$work"
  if [ $failures -ne 0 ]; then
    echo "heap-writers self-test: $failures FAILURE(S)"
    return 1
  fi
  echo "heap-writers self-test: passed"
}

if [ "$SELF_TEST" = 1 ]; then
  self_test
elif [ "$FOUND" = 1 ]; then
  found "$ROOT"
else
  check "$ROOT"
fi
