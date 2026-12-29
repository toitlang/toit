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

# The stale-name gate over the in-force texts.
#
# 1. Stale names (stale_name_check.sh [ROOT]): no in-force text
#    (in-force-texts.txt) names a removed thing (stale-names.txt) as if it
#    existed. A name may occur
#      - after the heading "Historical: describes the collector before
#        2026-12-26; not in force" (to the end of that file), or
#      - in a sentence that says it is gone: one that contains "removed on
#        YYYY-MM-DD", "was removed", "were removed", "has been removed",
#        "have been removed", "no longer", "until YYYY-MM-DD", "not in
#        force", "read by nothing" or "no job runs". (Not "removed" alone:
#        "the old pages are removed from the young list" says nothing about
#        a name.)
#    A sentence ends at ". "; a table row is cut into cells at "| " and a
#    cell into parts at "; ". Comment markers (#, //) of non-Markdown files
#    are stripped first.
# 2. Proof claims about uncalled code (same run): a sentence that says
#    "proved" may not name an exec entry point of verified/gc that
#    verified/THEOREMS.txt lists (part 2: no verified code calls it) and that
#    nothing calls (no call in verified/gc/src, no mention in src/), unless
#    the sentence says so ("no product path calls", "no product code
#    calls", "called by no", "no verified code calls", "not called",
#    "uncalled", "still verif", "not proved", "memory-safe only").
# 3. Removed names are listed (stale_name_check.sh --removed BASE [HEAD]):
#    every Rust fn of verified/, model-checker job
#    (verified/cxx/annotated/model-check-jobs.sh), CMake option, Kconfig
#    config, harness or mutant script (verified/cxx/harness,
#    verified/cxx/annotated/mc-mutants), environment knob (gc_getenv or
#    getenv of a TOIT_ name in src/) or collector mode (a strcmp literal of
#    sandbox_gc_mode) that BASE has and HEAD (default HEAD) does not, is in
#    stale-names.txt (the name, or a listed name followed by - or _ as its
#    prefix). Revisions of the repository of ROOT (default: this script's).
#
# The gate does not replace the review of a "proved" sentence: it sees
# names, not meanings.
#
# Usage: stale_name_check.sh [ROOT]
#        stale_name_check.sh --removed BASE [HEAD] [ROOT]
#        stale_name_check.sh --self-test
# The lists are read from this script's directory, so the check can run on
# an export of another commit (ROOT). Exit 0 when clean, 1 with the hits
# listed, 2 on usage errors.

set -u
export LC_ALL=C
HERE=$(cd "$(dirname "$0")" && pwd)
NAMES=${STALE_NAMES:-$HERE/stale-names.txt}
FILES=${IN_FORCE_TEXTS:-$HERE/in-force-texts.txt}

die() { echo "stale_name_check: $*" >&2; exit 2; }

# The exec entry points of verified/gc that nothing calls.
uncalled() {
  local root=$1 n
  [ -f "$root/verified/THEOREMS.txt" ] || return 0
  awk '/^Verified exec entry points: crate gc/{p=1; next} /^Verified exec entry points: crate/{p=0}
       p && /^--- [A-Za-z_][A-Za-z0-9_]*  /{print $2}' "$root/verified/THEOREMS.txt" | sort -u |
  while read -r n; do
    if cat "$root"/verified/gc/src/*.rs | grep -E "(^|[^A-Za-z0-9_])$n *\(" | grep -q -v -E "fn +$n\b"; then continue; fi
    if cat "$root"/src/*.cc "$root"/src/*.h 2>/dev/null | grep -q -w -- "$n"; then continue; fi
    echo "$n"
  done
}

check_texts() {
  local root=$1 status=0 line path pending unc
  [ -f "$NAMES" ] || die "no $NAMES"
  [ -f "$FILES" ] || die "no $FILES"
  unc=$(mktemp); uncalled "$root" > "$unc"
  while read -r line; do
    case "$line" in ''|'#'*) continue ;; esac
    path=${line%% *}; pending=""
    case "$line" in *" pending "*) pending=${line##* pending } ;; esac
    if [ ! -f "$root/$path" ]; then echo "$path: missing"; status=1; continue; fi
    out=$(gawk -v NAMES="$NAMES" -v UNC="$unc" -v F="$path" '
      BEGIN {
        while ((getline l < NAMES) > 0) { sub(/[ \t]*#.*/, "", l); gsub(/[ \t]+$/, "", l); if (l != "" && l !~ /^=/) name[++k] = l }
        while ((getline l < UNC) > 0) if (l != "") unc[++u] = l
        marker = "(was|were|have been|has been) removed|removed on [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]|no longer|until [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]|not in force|read by nothing|no job runs"
        exempt = "no product path calls|no product code calls|called by no|no verified code calls|not called|uncalled|still verif|not proved|memory-safe only|MEMORY-SAFE ONLY|that no product|calls? no"
        md = (F ~ /\.md$/); hist = 0; para = ""; state = ""
      }
      function tokhit(s, n,    i, p, b, a) {
        p = 0
        while ((i = index(substr(s, p + 1), n)) > 0) {
          p += i
          b = (p > 1) ? substr(s, p - 1, 1) : " "
          a = substr(s, p + length(n), 1)
          if (b !~ /[A-Za-z0-9_]/ && a !~ /[A-Za-z0-9_]/) return 1
        }
        return 0
      }
      function hit(s, n) { return (substr(n, 1, 1) == "_") ? tokhit(s, n) : (index(s, n) > 0) }
      function check(text, line,    n, units, i, j) {
        n = split(text, units, /\. |; |\| /)
        for (i = 1; i <= n; i++) {
          for (j = 1; j <= k; j++)
            if (hit(units[i], name[j]) && units[i] !~ marker)
              printf "%s:%d: stale name %s\n", F, line, name[j]
          if (units[i] ~ /[Pp]roved|PROVED/ && units[i] !~ exempt)
            for (j = 1; j <= u; j++)
              if (tokhit(units[i], unc[j]))
                printf "%s:%d: \"proved\" next to %s, which nothing calls\n", F, line, unc[j]
        }
      }
      function flush() { if (para != "") check(para, pline); para = "" }
      function add(t, s) { if (s != state) flush(); state = s; if (para == "") pline = FNR; para = para " " t }
      md && /^#+ Historical: describes the collector before 2026-12-26; not in force/ { flush(); hist = 1 }
      hist { next }
      md && /^\|/ { flush(); check($0, FNR); next }
      md && /^#/ { flush(); check($0, FNR); next }
      /^[ \t]*$/ { flush(); next }
      !md && /^[ \t]*(#|\/\/)/ {
        t = $0; sub(/^[ \t]*(#+|\/\/[\/!]?)[ \t]?/, "", t)
        if (t ~ /^[ \t]*$/) { flush(); next }
        add(t, "c"); next
      }
      { add($0, "x") }
      END { flush() }
    ' "$root/$path")
    if [ -n "$out" ]; then
      if [ -n "$pending" ]; then
        echo "$out" | awk -v p="$pending" '{print "pending (" p "): " $0}'
      else
        echo "$out"; status=1
      fi
    fi
  done < "$FILES"
  rm -f "$unc"
  return $status
}

# Names of one kind at a revision of the repository at $GIT_ROOT.
names_at() {
  local rev=$1 kind=$2
  case $kind in
    fn) git -C "$GIT_ROOT" grep -h -o -E '\bfn +[A-Za-z_][A-Za-z0-9_]*' "$rev" -- 'verified/*.rs' | sed -E 's/^fn +//' ;;
    job) git -C "$GIT_ROOT" show "$rev:verified/cxx/annotated/model-check-jobs.sh" 2>/dev/null |
           awk '/^[ \t]*[a-z_]+ +"?[a-z0-9][a-z0-9-]*[\/" ]/ && $1 != "for" && $1 != "if" { n = $2; gsub(/"/, "", n); sub(/\/.*/, "", n); if (n ~ /^[a-z0-9][a-z0-9-]*$/) print n }' ;;
    option) git -C "$GIT_ROOT" grep -h -o -E 'option *\( *[A-Za-z0-9_]+' "$rev" -- '*CMakeLists.txt' '*.cmake' | sed -E 's/^option *\( *//' ;;
    config) git -C "$GIT_ROOT" grep -h -o -E '^[ \t]*(menu)?config +[A-Z0-9_]+' "$rev" -- '*Kconfig*' | awk '{print $2}' ;;
    file) git -C "$GIT_ROOT" ls-tree -r --name-only "$rev" -- verified/cxx/harness verified/cxx/annotated/mc-mutants |
            sed -E 's#.*/##' ;;
    knob) git -C "$GIT_ROOT" grep -h -o -E '"TOIT_[A-Z0-9_]+"' "$rev" -- 'src/*.cc' 'src/*.h' | tr -d '"' ;;
    mode) git -C "$GIT_ROOT" grep -h -o -E 'strcmp\(v, "[a-z0-9-]+"\)' "$rev" -- src/sandbox_gc.cc | sed -E 's/.*"([a-z0-9-]+)".*/\1/' ;;
  esac | sort -u
}

check_removed() {
  local base=$1 head=$2 status=0 kind n listed
  git -C "$GIT_ROOT" rev-parse -q --verify "$base^{commit}" > /dev/null || die "no revision $base"
  git -C "$GIT_ROOT" rev-parse -q --verify "$head^{commit}" > /dev/null || die "no revision $head"
  listed=$(mktemp)
  sed -e 's/[ \t]*#.*//' -e 's/[ \t]*$//' -e 's/^=//' "$NAMES" | grep -v '^$' | sort -u > "$listed"
  for kind in fn job option config file knob mode; do
    comm -23 <(names_at "$base" $kind) <(names_at "$head" $kind) |
    while read -r n; do
      if grep -q -x -F -- "$n" "$listed"; then continue; fi
      if awk -v n="$n" '{ if (index(n, $0) == 1 && (substr(n, length($0) + 1, 1) ~ /[-_.]/)) f = 1 } END { exit !f }' "$listed"; then continue; fi
      echo "removed $kind $n ($base..$head) is not in $(basename "$NAMES")"
    done
  done > "$listed.out"
  if [ -s "$listed.out" ]; then cat "$listed.out"; status=1; fi
  rm -f "$listed" "$listed.out"
  return $status
}

self_test() {
  local d fails=0
  d=$(mktemp -d)
  trap 'rm -rf "$d"' RETURN
  mkdir -p "$d/r/verified/gc/src" "$d/r/src"
  printf '%s\n' gc-rebuild verify_and_poison _EVACUATE gen_glue > "$d/names"
  printf '%s\n' t.md t.toml > "$d/files"
  cat > "$d/r/verified/THEOREMS.txt" <<'EOF'
Verified exec entry points: crate gc (2)
--- collect_old  (gc/src/a.rs)
--- collect_new  (gc/src/a.rs)
Verified exec entry points: crate vmverify (0)
EOF
  printf 'pub fn collect_old() {}\npub fn collect_new() {}\npub fn entry() { collect_new(); }\n' > "$d/r/verified/gc/src/a.rs"
  : > "$d/r/src/x.cc"
  run() { STALE_NAMES="$d/names" IN_FORCE_TEXTS="$d/files" "$HERE/stale_name_check.sh" "$d/r" > "$d/out" 2>&1; }
  expect() { # expect pass|fail DESCRIPTION MD TOML
    printf '%s\n' "$3" > "$d/r/t.md"; printf '%s\n' "$4" > "$d/r/t.toml"
    if run; then r=pass; else r=fail; fi
    if [ "$r" = "$1" ]; then echo "ok    $2"; else echo "FAIL  $2 (expected $1, got $r)"; cat "$d/out"; fails=$((fails + 1)); fi
  }
  expect pass "clean text" "The compacting collection is proved." "# nothing"
  expect fail "a stale name next to an unrelated \"removed\"" \
    "The verify mode runs \`verify_and_poison\` after every collection; the old pages are removed from the young list first." "#"
  expect fail "a stale name next to an unrelated \"deleted\" in a table cell" \
    "| x | checked by \`gc-rebuild\` (LP64); the spare page is deleted at exit |" "#"
  expect fail "a short name in a table cell" \
    "| What the AST is of | with or without \`TOIT_SANDBOX_RUST_GC_GEN\`, \`_SWEEP\` and \`_EVACUATE\`; one cell removed elsewhere |" "#"
  expect pass "a short name inside a longer live name" "The option \`TOIT_X_EVACUATE_LATER\` is live." "#"
  expect fail "a stale name in a comment of a non-Markdown file" "Clean." "# the harness gen_glue.cc checks the glue"
  expect pass "a stale name said to be removed" \
    "The jobs \`gc-rebuild\` were removed on 2026-12-26." "# gen_glue.cc: no job runs it"
  expect pass "a stale name in a sentence in the past passive" \
    "The \`gen_glue\` jobs were removed, and nothing replaced them." "#"
  expect fail "a stale name in a sentence that says \"are removed\"" \
    "The \`gen_glue\` job runs while the pages are removed." "#"
  expect pass "a stale name after the historical heading" \
    "$(printf 'Status.\n\n## Historical: describes the collector before 2026-12-26; not in force\n\nThe `gc-rebuild` jobs check it.')" "#"
  expect fail "\"proved\" next to an uncalled entry point" "The sweep is proved by \`collect_old\`." "#"
  expect pass "\"proved\" next to a called entry point" "The sweep is proved by \`collect_new\`." "#"
  expect pass "\"proved\" next to an uncalled entry point said to be uncalled" \
    "\`collect_old\` is proved, but no product path calls it." "#"
  # The mechanical part, on a scratch repository.
  (
    set -e
    cd "$d" && mkdir g && cd g && git init -q && git config user.email t@t && git config user.name t
    mkdir -p verified/x verified/cxx/harness src
    printf 'fn keep() {}\nfn gone_fn() {}\n' > verified/x/a.rs
    printf 'int main() {}\n' > verified/cxx/harness/old_harness.cc
    printf 'option(TOIT_GONE "x" OFF)\n' > CMakeLists.txt
    printf 'x = gc_getenv("TOIT_OLD_KNOB");\nif (strcmp(v, "rust-gone") == 0) {}\n' > src/sandbox_gc.cc
    git add -A && git commit -q -m base
    printf 'fn keep() {}\n' > verified/x/a.rs
    rm verified/cxx/harness/old_harness.cc
    : > CMakeLists.txt; : > src/sandbox_gc.cc
    git add -A && git commit -q -m head
  )
  printf '%s\n' gone_fn old_harness TOIT_GONE TOIT_OLD_KNOB rust-gone > "$d/names2"
  if STALE_NAMES="$d/names2" "$HERE/stale_name_check.sh" --removed HEAD~1 HEAD "$d/g" > "$d/out" 2>&1; then
    echo "ok    removed names all listed"
  else echo "FAIL  removed names all listed"; cat "$d/out"; fails=$((fails + 1)); fi
  for drop in gone_fn old_harness TOIT_GONE TOIT_OLD_KNOB rust-gone; do
    grep -v -x -F "$drop" "$d/names2" > "$d/names3"
    if STALE_NAMES="$d/names3" "$HERE/stale_name_check.sh" --removed HEAD~1 HEAD "$d/g" > "$d/out" 2>&1; then
      echo "FAIL  removed $drop not listed passed"; fails=$((fails + 1))
    else echo "ok    removed $drop not listed fails"; fi
  done
  if [ $fails = 0 ]; then echo "stale_name_check self-test: all passed"; return 0; fi
  echo "stale_name_check self-test: $fails failed"; return 1
}

case "${1:-}" in
  --self-test) self_test; exit $? ;;
  --removed)
    [ $# -ge 2 ] || die "usage: --removed BASE [HEAD] [ROOT]"
    GIT_ROOT=${4:-$(cd "$HERE/../.." && pwd)}
    check_removed "$2" "${3:-HEAD}"; exit $? ;;
  -*) die "usage: stale_name_check.sh [ROOT] | --removed BASE [HEAD] [ROOT] | --self-test" ;;
  *)
    ROOT=${1:-$(cd "$HERE/../.." && pwd)}
    if check_texts "$ROOT"; then echo "stale_name_check: no stale name and no proof claim about uncalled code in the in-force texts"; exit 0; fi
    exit 1 ;;
esac
