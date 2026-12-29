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
# 1. Stale names (stale_name_check.sh [ROOT]): no text of in-force-texts.txt
#    names a removed thing (stale-names.txt) as if it existed. A name may
#    occur
#      - after the heading "Historical: describes the collector before
#        2026-12-26; not in force" (to the end of that file), or
#      - next to a marker that says it is gone: "removed on YYYY-MM-DD",
#        "was removed", "were removed", "has been removed", "have been
#        removed", "no longer" (not "no longer than"), "until YYYY-MM-DD",
#        "not in force", "read by nothing" or "no job runs" (in any case).
#        The marker must be in the same clause as the name or at most 4
#        words from it (a word: anything between blanks with a letter or
#        digit in it). A clause ends at ";", ":", a parenthesis (not for a
#        name inside that parenthesis), " and " and " or " (not before a
#        quoted name: a list), " but " and the subordinating words
#        " while ", " after ", " before ", " when ", " whether ", " that ",
#        " which ", " because ", " if ", " unless ". A marker's date must not
#        be later than the reference date: STALE_NAMES_DATE if set, else
#        the commit date of ROOT's HEAD when ROOT is a clean git work tree,
#        else today.
#    The units: a sentence ends at ". "; a table row is cut into cells at
#    "| " and a cell into parts at "; ". Comment markers (#, //) of
#    non-Markdown files are stripped first; a line that ends in a letter or
#    digit and "-" is joined to the next without a blank (a name wrapped at
#    a hyphen); Markdown escapes (\_, \*) are undone.
#    stale-names.allow lists the hits that are accepted although they do
#    not meet this rule (path, name and a fragment of the sentence, with a
#    comment each); such a sentence needs a wording pass. An entry that
#    matches nothing fails, so the list shrinks with the texts. A failure
#    of the check itself (gawk) fails too, never reads as clean.
#    A line `PATH pending BRANCH` of in-force-texts.txt names a file whose
#    stale names BRANCH removes: its hits are printed and do not fail, as
#    long as BRANCH (or origin/BRANCH) is not an ancestor of HEAD. Once it
#    is, the mark itself fails: drop it in the merge commit.
# 2. Proof claims about uncalled code (same run): a unit that says
#    "proved", "proven", "verified to be/have", "functionally correct",
#    "formally verified" or "machine-checked" may not name an exec entry
#    point of verified/gc that verified/THEOREMS.txt lists (part 2: no
#    verified code calls it) and that nothing calls (no call in
#    verified/gc/src, no mention in src/), unless next to the name (the
#    same rule as for the markers) it says so: "no product path calls",
#    "no product code calls", "called by no", "no verified code calls",
#    "not called", "uncalled", "still verif", "not proved", "memory-safe
#    only".
# 3. Removed names are listed (stale_name_check.sh --recorded [ROOT], or
#    --removed BASE [HEAD] [ROOT]): every Rust fn of verified/, model-checker
#    job, CMake option, Kconfig config, harness or mutant script
#    (verified/cxx/harness, verified/cxx/annotated/mc-mutants), environment
#    knob (a "TOIT_..." literal of src/*.cc, src/*.h) or collector mode (a
#    strcmp literal of src/sandbox_gc.cc) that BASE has and HEAD does not
#    is in stale-names.txt (the name, or a listed name followed by -, _ or
#    . as its prefix). The jobs are those of `verified/cxx/annotated/run.sh
#    --list` (every job of both tiers, run on an export of the revision;
#    about two minutes, kept per commit id in STALE_NAMES_CACHE, default
#    ~/.cache/toit-stale-names) and of model-check-jobs.sh.
#    STALE_NAMES_NO_LIST=1 leaves out the listing (weaker; check.sh never
#    sets it).
#    --recorded compares the commit of stale-names.base with HEAD. If that
#    commit cannot be resolved (a shallow clone, a missing file) or is not
#    an ancestor of HEAD, the check FAILS: it never skips.
#
#    The recorded base. stale-names.base holds the head of the last round
#    whose texts were accepted with this gate: everything removed since
#    then must be listed. The integrator advances it, in the commit that
#    merges an accepted round (or right after it):
#      1. stale_name_check.sh --recorded   (passes: every removal listed)
#      2. write the merged head's full commit id into stale-names.base
#         (git rev-parse HEAD), commit.
#    Names stay in stale-names.txt after the base passes them: the texts
#    must still not use them. The base must stay reachable: do not rebase
#    or squash the integration branch below it (if that happens, set the
#    base to the new commit that corresponds to it, after a run of
#    --removed OLD-BASE NEW-HEAD on a clone that still has the old one).
#
# The gate does not replace the review of a "proved" sentence: it sees
# names and words, not meanings.
#
# Usage: stale_name_check.sh [ROOT]
#        stale_name_check.sh --recorded [ROOT]
#        stale_name_check.sh --removed BASE [HEAD] [ROOT]
#        stale_name_check.sh --self-test
# The lists are read from this script's directory, so the texts check can
# run on an export of another commit (ROOT). Exit 0 when clean, 1 with the
# hits listed, 2 on usage errors.

set -u
export LC_ALL=C
HERE=$(cd "$(dirname "$0")" && pwd)
NAMES=${STALE_NAMES:-$HERE/stale-names.txt}
FILES=${IN_FORCE_TEXTS:-$HERE/in-force-texts.txt}
ALLOW=${STALE_NAMES_ALLOW:-$HERE/stale-names.allow}
BASEFILE=${STALE_NAMES_BASEFILE:-$HERE/stale-names.base}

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

# The reference date for the markers' dates.
ref_date() {
  local root=$1
  if [ -n "${STALE_NAMES_DATE:-}" ]; then echo "$STALE_NAMES_DATE"; return; fi
  if git -C "$root" rev-parse --is-inside-work-tree > /dev/null 2>&1 &&
     [ "$(git -C "$root" rev-parse --show-toplevel 2>/dev/null)" = "$(cd "$root" && pwd -P)" ] &&
     [ -z "$(git -C "$root" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
    git -C "$root" log -1 --format=%cs
  else
    date +%F
  fi
}

# Whether BRANCH (or origin/BRANCH) is an ancestor of HEAD in ROOT.
merged() {
  local root=$1 b=$2 r
  git -C "$root" rev-parse --is-inside-work-tree > /dev/null 2>&1 || return 1
  for r in "$b" "origin/$b"; do
    if git -C "$root" rev-parse -q --verify "$r^{commit}" > /dev/null 2>&1 &&
       git -C "$root" merge-base --is-ancestor "$r" HEAD 2>/dev/null; then return 0; fi
  done
  return 1
}

check_texts() {
  local root=$1 status=0 line path pending unc ref out rc
  [ -f "$NAMES" ] || die "no $NAMES"
  [ -f "$FILES" ] || die "no $FILES"
  unc=$(mktemp); uncalled "$root" > "$unc"
  ref=$(ref_date "$root")
  while read -r line; do
    case "$line" in ''|'#'*) continue ;; esac
    path=${line%% *}; pending=""
    case "$line" in *" pending "*) pending=${line##* pending } ;; esac
    if [ ! -f "$root/$path" ]; then echo "$path: missing"; status=1; continue; fi
    if [ -n "$pending" ]; then
      if merged "$root" "$pending"; then
        echo "$path: pending mark for $pending, which HEAD contains: drop the mark (in-force-texts.txt)"
        status=1; pending=""
      else
        echo "pending mark: $path until $pending is merged"
      fi
    fi
    out=$(gawk -v DEBUG="${STALE_NAMES_DEBUG:-}" -v NAMES="$NAMES" -v UNC="$unc" -v ALLOW="$ALLOW" -v F="$path" -v REF="$ref" '
      BEGIN {
        while ((getline l < NAMES) > 0) { sub(/[ \t]*#.*/, "", l); gsub(/[ \t]+$/, "", l); if (l != "" && l !~ /^=/) name[++k] = l }
        while ((getline l < UNC) > 0) if (l != "") unc[++u] = l
        while ((getline l < ALLOW) > 0) {
          if (l ~ /^[ \t]*(#|$)/) continue
          if (split(l, f, "\t") != 3) { printf "%s: malformed line (PATH<TAB>NAME<TAB>FRAGMENT): %s\n", ALLOW, l; bad = 1; continue }
          if (f[1] == F) { na++; aname[na] = f[2]; afrag[na] = f[3] }
        }
        MARK = "(was|were|have been|has been) removed|removed on [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]|no longer|until [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]|not in force|read by nothing|no job runs"
        EXEMPT = "no product path calls|no product code calls|called by no|no verified code calls|not called|uncalled|still verif|not proved|memory-safe only|MEMORY-SAFE ONLY"
        PROOF = "[Pp]roved|PROVED|[Pp]roven|PROVEN|verified to (be|have)|[Ff]unctionally correct|[Ff]ormally verified|[Mm]achine-checked"
        BOUND = "[;:()]| and | but | or | while | after | before | when | whether | that | which | because | if | unless "
        NEAR = 4
        md = (F ~ /\.md$/); hist = 0; para = ""; state = ""
      }
      function isword(c) { return c ~ /[A-Za-z0-9_]/ }
      # Occurrences of n in s: start positions in os[], ends (exclusive) in oe[].
      function occ(s, n, os, oe,    c, p, i, st, b, a) {
        c = 0; p = 0
        while ((i = index(substr(s, p + 1), n)) > 0) {
          st = p + i; p = st
          if (substr(n, 1, 1) == "_") {
            b = (st > 1) ? substr(s, st - 1, 1) : " "; a = substr(s, st + length(n), 1)
            if (isword(b) || isword(a)) continue
          }
          c++; os[c] = st; oe[c] = st + length(n)
        }
        return c
      }
      # Matches of the regex re in s, kept by keep(): starts in ms[], ends in me[].
      function matches(s, re, ms, me, dated,    c, p, rest, st, en, m, d) {
        if (dated) s = tolower(s)
        c = 0; p = 0; rest = s
        while (match(rest, re)) {
          st = p + RSTART; en = st + RLENGTH; m = substr(rest, RSTART, RLENGTH)
          p = en - 1; rest = substr(s, p + 1)
          if (RLENGTH == 0) { p++; rest = substr(s, p + 1); continue }
          if (dated) {
            if (match(m, /[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/) && substr(m, RSTART, RLENGTH) > REF) continue
            if (m == "no longer" && substr(s, en, 5) == " than") continue
          }
          c++; ms[c] = st; me[c] = en
        }
        return c
      }
      function nwords(s,    a, n, i, c) {
        n = split(s, a, /[ \t]+/); c = 0
        for (i = 1; i <= n; i++) if (a[i] ~ /[A-Za-z0-9]/) c++
        return c
      }
      # Whether one of the matches (ms, me; nm of them) is next to the
      # occurrence [p, q) of s: in its clause, or at most NEAR words away.
      function near(s, p, q, ms, me, nm,    bs, be, nb, i, l, r, t, inpar) {
        # The occurrence covers its whole word.
        while (p > 1 && substr(s, p - 1, 1) !~ /[ \t]/) p--
        while (q <= length(s) && substr(s, q, 1) !~ /[ \t]/) q++
        nb = matches(s, BOUND, bs, be, 0)
        l = 1; r = length(s) + 1
        # Inside parentheses, the parentheses do not end the clause; " and "
        # or " or " before a quoted name continues a list.
        t = substr(s, 1, p); inpar = gsub(/\(/, "(", t) > gsub(/\)/, ")", t)
        for (i = 1; i <= nb; i++) {
          if (inpar && substr(s, bs[i], 1) ~ /[()]/) continue
          if (substr(s, bs[i], 1) == " " && substr(s, be[i], 1) == "`" && substr(s, bs[i], be[i] - bs[i]) ~ /^ (and|or) $/) continue
          if (be[i] <= p && be[i] > l) l = be[i]
          if (bs[i] >= q && bs[i] < r) r = bs[i]
        }
        for (i = 1; i <= nm; i++) {
          if (ms[i] >= l && me[i] <= r) return 1
          if (ms[i] >= q && nwords(substr(s, q, ms[i] - q)) <= NEAR) return 1
          if (me[i] <= p && nwords(substr(s, me[i], p - me[i])) <= NEAR) return 1
          if (ms[i] < q && me[i] > p) return 1
        }
        return 0
      }
      function allowed(unit, n,    i) {
        for (i = 1; i <= na; i++) if (aname[i] == n && index(unit, afrag[i]) > 0) { aused[i] = 1; return 1 }
        return 0
      }
      function check(text, line,    n, units, i, j, c, os, oe, x, nm, ms, me, ne, es, ee, bad1) {
        n = split(text, units, /\. |; |\| /)
        for (i = 1; i <= n; i++) {
          nm = 0
          for (j = 1; j <= k; j++) {
            c = occ(units[i], name[j], os, oe)
            if (c == 0) continue
            if (nm == 0) { delete ms; delete me; nm = matches(units[i], MARK, ms, me, 1); if (nm == 0) nm = -1 }
            bad1 = 0
            for (x = 1; x <= c; x++) if (nm < 0 || !near(units[i], os[x], oe[x], ms, me, nm)) bad1 = 1
            if (bad1 && !allowed(units[i], name[j])) { printf "%s:%d: stale name %s\n", F, line, name[j]; if (DEBUG) printf "      in: %s\n", units[i] }
          }
          if (units[i] ~ PROOF) {
            delete es; delete ee; ne = matches(units[i], EXEMPT, es, ee, 0)
            for (j = 1; j <= u; j++) {
              c = occ(units[i], unc[j], os, oe)
              bad1 = 0
              for (x = 1; x <= c; x++) {
                if (isword(substr(units[i], os[x] - 1, 1)) || isword(substr(units[i], oe[x], 1))) continue
                if (ne == 0 || !near(units[i], os[x], oe[x], es, ee, ne)) bad1 = 1
              }
              if (bad1 && !allowed(units[i], unc[j])) { printf "%s:%d: \"proved\" next to %s, which nothing calls\n", F, line, unc[j]; if (DEBUG) printf "      in: %s\n", units[i] }
            }
          }
        }
      }
      function flush() { if (para != "") check(para, pline); para = "" }
      function add(t, s) {
        if (s != state) flush(); state = s
        sub(/^[ \t]+/, "", t)
        if (para == "") { pline = FNR; para = t }
        else if (para ~ /[A-Za-z0-9]-$/) para = para t
        else para = para " " t
      }
      md { gsub(/\\_/, "_"); gsub(/\\\*/, "*") }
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
      END {
        flush()
        for (i = 1; i <= na; i++) if (!aused[i]) printf "%s: allow-list entry not used (drop it): %s\t%s\n", F, aname[i], afrag[i]
        if (bad) exit 1
      }
    ' "$root/$path" 2>&1); rc=$?
    # A failure of gawk itself must not read as a clean file.
    if [ $rc != 0 ] && [ -z "$out" ]; then out="$path: the check itself failed (gawk exit $rc)"; fi
    if [ $rc != 0 ] && [ -n "$pending" ]; then echo "$out"; status=1; continue; fi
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

# The jobs of `run.sh --list` at commit $1 (none if the commit has no
# run.sh); cached per commit id.
listed_jobs() {
  local id=$1 cache d sub
  git -C "$GIT_ROOT" cat-file -e "$id:verified/cxx/annotated/run.sh" 2> /dev/null || return 0
  [ -n "${STALE_NAMES_NO_LIST:-}" ] && return 0
  cache=${STALE_NAMES_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/toit-stale-names}
  if [ -s "$cache/$id.jobs" ]; then cat "$cache/$id.jobs"; return 0; fi
  d=$(mktemp -d)
  mkdir -p "$d/src" "$d/work"
  git -C "$GIT_ROOT" archive "$id" | tar -x -C "$d/src" || { rm -rf "$d"; return 1; }
  # The submodules (read only: the listing extracts a few headers).
  if [ -f "$d/src/.gitmodules" ]; then
    git config -f "$d/src/.gitmodules" --get-regexp '\.path$' | awk '{print $2}' | while read -r sub; do
      if [ -d "$GIT_ROOT/$sub" ] && rmdir "$d/src/$sub" 2> /dev/null; then
        ln -s "$(cd "$GIT_ROOT/$sub" && pwd -P)" "$d/src/$sub"
      fi
    done
  fi
  # The Toit packages of verified/tools (not in git; read only): without
  # them the listing cannot prepare the jobs whose wrappers run a tool that
  # imports a package (process-array-allocation: array_allocation.toit),
  # and run.sh --list fails for a selected job it cannot list.
  if [ -d "$GIT_ROOT/verified/tools/.packages" ] && [ -d "$d/src/verified/tools" ] &&
     [ ! -e "$d/src/verified/tools/.packages" ]; then
    ln -s "$(cd "$GIT_ROOT/verified/tools/.packages" && pwd -P)" "$d/src/verified/tools/.packages"
  fi
  if ! ACXX_WORK="$d/work" "$d/src/verified/cxx/annotated/run.sh" --list > "$d/log" 2>&1 ||
     [ ! -s "$d/work/list/jobs.tsv" ]; then
    echo "stale_name_check: run.sh --list failed at $id:" >&2; tail -5 "$d/log" >&2
    rm -rf "$d"; return 1
  fi
  cut -f1 "$d/work/list/jobs.tsv" | sed -E 's#[/:].*##' | sort -u > "$d/jobs"
  mkdir -p "$cache" && cp "$d/jobs" "$cache/$id.jobs.$$" && mv "$cache/$id.jobs.$$" "$cache/$id.jobs"
  cat "$d/jobs"
  rm -rf "$d"
}

# Names of one kind at a revision of the repository at $GIT_ROOT.
names_at() {
  local rev=$1 kind=$2
  case $kind in
    fn) git -C "$GIT_ROOT" grep -h -o -E '\bfn +[A-Za-z_][A-Za-z0-9_]*' "$rev" -- 'verified/*.rs' | sed -E 's/^fn +//' ;;
    job) { git -C "$GIT_ROOT" show "$rev:verified/cxx/annotated/model-check-jobs.sh" 2>/dev/null |
             awk '/^[ \t]*[a-z_]+ +"?[a-z0-9][a-z0-9-]*[\/" ]/ && $1 != "for" && $1 != "if" { n = $2; gsub(/"/, "", n); sub(/\/.*/, "", n); if (n ~ /^[a-z0-9][a-z0-9-]*$/) print n }'
           listed_jobs "$rev" || return 1; } ;;
    option) git -C "$GIT_ROOT" grep -h -o -E 'option *\( *[A-Za-z0-9_]+' "$rev" -- '*CMakeLists.txt' '*.cmake' | sed -E 's/^option *\( *//' ;;
    config) git -C "$GIT_ROOT" grep -h -o -E '^[ \t]*(menu)?config +[A-Z0-9_]+' "$rev" -- '*Kconfig*' | awk '{print $2}' ;;
    file) git -C "$GIT_ROOT" ls-tree -r --name-only "$rev" -- verified/cxx/harness verified/cxx/annotated/mc-mutants |
            sed -E 's#.*/##' ;;
    knob) git -C "$GIT_ROOT" grep -h -o -E '"TOIT_[A-Z0-9_]+"' "$rev" -- 'src/*.cc' 'src/*.h' | tr -d '"' ;;
    mode) git -C "$GIT_ROOT" grep -h -o -E 'strcmp\(v, "[a-z0-9-]+"\)' "$rev" -- src/sandbox_gc.cc | sed -E 's/.*"([a-z0-9-]+)".*/\1/' ;;
  esac
}

check_removed() {
  local base=$1 head=$2 status=0 kind n t
  base=$(git -C "$GIT_ROOT" rev-parse -q --verify "$base^{commit}") || { echo "stale_name_check: no revision $1"; return 1; }
  head=$(git -C "$GIT_ROOT" rev-parse -q --verify "$head^{commit}") || { echo "stale_name_check: no revision $2"; return 1; }
  t=$(mktemp -d)
  sed -e 's/[ \t]*#.*//' -e 's/[ \t]*$//' -e 's/^=//' "$NAMES" | grep -v '^$' | sort -u > "$t/listed"
  : > "$t/out"
  for kind in fn job option config file knob mode; do
    names_at "$base" $kind > "$t/b" || { echo "stale_name_check: cannot list the ${kind}s of $base"; status=1; continue; }
    names_at "$head" $kind > "$t/h" || { echo "stale_name_check: cannot list the ${kind}s of $head"; status=1; continue; }
    comm -23 <(sort -u "$t/b") <(sort -u "$t/h") |
    while read -r n; do
      if grep -q -x -F -- "$n" "$t/listed"; then continue; fi
      if awk -v n="$n" '{ if (index(n, $0) == 1 && (substr(n, length($0) + 1, 1) ~ /[-_.]/)) f = 1 } END { exit !f }' "$t/listed"; then continue; fi
      echo "removed $kind $n (${1}..${2}) is not in $(basename "$NAMES")"
    done >> "$t/out"
  done
  if [ -s "$t/out" ]; then cat "$t/out"; status=1; fi
  rm -rf "$t"
  return $status
}

check_recorded() {
  local base
  [ -f "$BASEFILE" ] || { echo "stale_name_check: no recorded base ($BASEFILE)"; return 1; }
  base=$(sed -e 's/#.*//' -e 's/[ \t]//g' "$BASEFILE" | grep -v '^$' | head -1)
  [ -n "$base" ] || { echo "stale_name_check: $BASEFILE names no commit"; return 1; }
  if ! git -C "$GIT_ROOT" rev-parse -q --verify "$base^{commit}" > /dev/null 2>&1; then
    echo "stale_name_check: the recorded base $base is not in this repository (a shallow clone?): fetch it (git fetch --unshallow)"
    return 1
  fi
  if ! git -C "$GIT_ROOT" merge-base --is-ancestor "$base" HEAD; then
    echo "stale_name_check: the recorded base $base is not an ancestor of HEAD (see stale_name_check.sh's header)"
    return 1
  fi
  check_removed "$base" HEAD
}

self_test() {
  local d fails=0 r
  d=$(mktemp -d)
  trap 'rm -rf "$d"' RETURN
  mkdir -p "$d/r/verified/gc/src" "$d/r/src"
  printf '%s\n' gc-rebuild verify_and_poison _EVACUATE gen_glue TOIT_SANDBOX_GC_AGE_PCT heap-quota-swept-two > "$d/names"
  printf '%s\n' t.md t.toml > "$d/files"
  : > "$d/allow"
  cat > "$d/r/verified/THEOREMS.txt" <<'EOF'
Verified exec entry points: crate gc (2)
--- collect_old  (gc/src/a.rs)
--- collect_new  (gc/src/a.rs)
Verified exec entry points: crate vmverify (0)
EOF
  printf 'pub fn collect_old() {}\npub fn collect_new() {}\npub fn entry() { collect_new(); }\n' > "$d/r/verified/gc/src/a.rs"
  : > "$d/r/src/x.cc"
  run() { STALE_NAMES="$d/names" IN_FORCE_TEXTS="$d/files" STALE_NAMES_ALLOW="$d/allow" STALE_NAMES_DATE=2026-12-29 \
          "$HERE/stale_name_check.sh" "$d/r" > "$d/out" 2>&1; }
  expect() { # expect pass|fail DESCRIPTION MD TOML
    printf '%s\n' "$3" > "$d/r/t.md"; printf '%s\n' "$4" > "$d/r/t.toml"
    if run; then r=pass; else r=fail; fi
    if [ "$r" = "$1" ]; then echo "ok    $2"; else echo "FAIL  $2 (expected $1, got $r)"; cat "$d/out"; fails=$((fails + 1)); fi
  }
  ok() { echo "ok    $1"; }
  no() { echo "FAIL  $1"; cat "$d/out"; fails=$((fails + 1)); }
  expect pass "clean text" "The compacting collection is proved." "# nothing"
  # Round 1's defeats.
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
  # Round 2's defeats (review of 2026-12-29, defeats 1 to 6).
  expect fail "a marker about something else in a subordinate clause (\"were removed\")" \
    "The \`gen_glue\` job runs after the spare pages were removed from the list." "#"
  expect fail "\"no longer than\"" \
    "The \`gen_glue\` job checks that the young list is no longer than 32 pages." "#"
  expect fail "a marker in another clause of the same sentence" \
    "The \`gen_glue\` harness checks the glue, and the knob TOIT_SANDBOX_GC_AGE_PCT was removed on 2026-12-26." "#"
  expect fail "a future date (\"until 2027-06-30\")" "The \`gen_glue\` jobs run until 2027-06-30." "#"
  expect pass "a past date (\"until 2026-12-26\")" "The \`gen_glue\` jobs ran until 2026-12-26." "#"
  expect fail "a future date (\"removed on 2027-01-05\")" "The \`gen_glue\` jobs, removed on 2027-01-05, check the glue." "#"
  expect fail "\"verified to be functionally correct\" next to an uncalled entry point" \
    "The sweep \`collect_old\` is verified to be functionally correct." "#"
  expect fail "an exemption word far from the uncalled entry point" \
    "The sweep \`collect_old\` is proved to be a spec collection, while the older loop is not called by anything." "#"
  expect fail "a name wrapped at a hyphen" "$(printf 'The job `heap-quota-\nswept-two` checks the quota.')" "#"
  expect fail "a Markdown-escaped name" 'The `gen\_glue` jobs check the glue.' "#"
  # Accepted forms of the proximity rule.
  expect pass "a marker in parentheses after the name" \
    "The solver time of \`gc-rebuild-empty\`/LP64 (a job removed on 2026-12-26) was 40 s." "#"
  expect pass "a marker after a comma" \
    "Port \`gen_glue.cc\`, removed on 2026-12-26 (\`git show b94da5f3e:x\`), to the new glue." "#"
  expect pass "a marker before the name" "Until 2026-12-26 the \`gen_glue\` jobs checked it." "#"
  expect pass "a name inside a parenthesized list, the marker after it" "The jobs (\`gen_glue\`, the policy groups of \`x\`) were removed." "#"
  expect pass "a name in a list joined by \"and\", the marker after it" "The jobs \`x\`, \`y\` and \`gen_glue\` were removed." "#"
  # The allow-list.
  printf '# A test entry.\nt.md\tgen_glue\tlist of jobs\n' > "$d/allow"
  expect pass "a hit on the allow-list" "The \`gen_glue\` job is in the list of jobs." "#"
  expect fail "an unused allow-list entry" "Clean." "#"
  printf "t.md gen_glue\n" > "$d/allow"
  expect fail "a malformed allow-list line" "Clean." "#"
  : > "$d/allow"
  # The pending marks, on a scratch repository.
  (
    set -e
    cd "$d" && mkdir p && cd p && git init -q -b main && git config user.email t@t && git config user.name t
    mkdir -p verified src && cp "$d/r/verified/THEOREMS.txt" verified/ && printf 'The `gen_glue` job.\n' > t.md
    git add -A && git commit -q -m one
    git checkout -q -b topic && printf 'x\n' > x && git add x && git commit -q -m topic
    git checkout -q main
  )
  printf 't.md pending topic\n' > "$d/pfiles"
  prun() { STALE_NAMES="$d/names" IN_FORCE_TEXTS="$d/pfiles" STALE_NAMES_ALLOW="$d/allow" STALE_NAMES_DATE=2026-12-29 \
           "$HERE/stale_name_check.sh" "$d/p" > "$d/out" 2>&1; }
  if prun && grep -q '^pending mark: t.md until topic' "$d/out"; then ok "a pending mark for an unmerged branch is printed"
  else no "a pending mark for an unmerged branch is printed"; fi
  git -C "$d/p" merge -q --no-edit topic > /dev/null
  if prun; then no "a pending mark for a merged branch fails"; else ok "a pending mark for a merged branch fails"; fi
  # The mechanical part, on a scratch repository with a runner that lists jobs.
  (
    set -e
    cd "$d" && mkdir g && cd g && git init -q && git config user.email t@t && git config user.name t
    mkdir -p verified/x verified/cxx/harness verified/cxx/annotated verified/tools src
    printf 'fn keep() {}\nfn gone_fn() {}\n' > verified/x/a.rs
    printf 'int main() {}\n' > verified/cxx/harness/old_harness.cc
    printf 'option(TOIT_GONE "x" OFF)\n' > CMakeLists.txt
    printf 'x = gc_getenv("TOIT_OLD_KNOB");\nif (strcmp(v, "rust-gone") == 0) {}\n' > src/sandbox_gc.cc
    printf '#!/bin/sh\nmkdir -p "$ACXX_WORK/list"\nprintf "keep-job/LP64\\tfast\\nold-job/LP64\\tfast\\nold-job/ILP32\\tfast\\n" > "$ACXX_WORK/list/jobs.tsv"\n' > verified/cxx/annotated/run.sh
    chmod +x verified/cxx/annotated/run.sh
    git add -A && git commit -q -m base
    printf 'fn keep() {}\n' > verified/x/a.rs
    rm verified/cxx/harness/old_harness.cc
    : > CMakeLists.txt; : > src/sandbox_gc.cc
    printf '#!/bin/sh\nmkdir -p "$ACXX_WORK/list"\nprintf "keep-job/LP64\\tfast\\n" > "$ACXX_WORK/list/jobs.tsv"\n' > verified/cxx/annotated/run.sh
    git add -A && git commit -q -m head
  )
  printf '%s\n' gone_fn old_harness TOIT_GONE TOIT_OLD_KNOB rust-gone old-job > "$d/names2"
  git -C "$d/g" rev-parse HEAD~1 > "$d/base"
  rrun() { STALE_NAMES="$1" STALE_NAMES_BASEFILE="$2" STALE_NAMES_CACHE="$d/cache" "$HERE/stale_name_check.sh" --recorded "$d/g" > "$d/out" 2>&1; }
  if rrun "$d/names2" "$d/base"; then ok "removed names all listed (recorded base)"; else no "removed names all listed (recorded base)"; fi
  for drop in gone_fn old_harness TOIT_GONE TOIT_OLD_KNOB rust-gone old-job; do
    grep -v -x -F "$drop" "$d/names2" > "$d/names3"
    if rrun "$d/names3" "$d/base"; then no "removed $drop not listed fails"; else ok "removed $drop not listed fails"; fi
  done
  if rrun "$d/names2" "$d/nobase"; then no "a missing recorded base fails"; else ok "a missing recorded base fails"; fi
  echo 0123456789abcdef0123456789abcdef01234567 > "$d/base2"
  if rrun "$d/names2" "$d/base2"; then no "an unresolvable recorded base fails"; else ok "an unresolvable recorded base fails"; fi
  git -C "$d/g" rev-parse HEAD > "$d/base3"
  git -C "$d/g" checkout -q HEAD~1
  if rrun "$d/names2" "$d/base3"; then no "a recorded base that is not an ancestor of HEAD fails"; else ok "a recorded base that is not an ancestor of HEAD fails"; fi
  if [ $fails = 0 ]; then echo "stale_name_check self-test: all passed"; return 0; fi
  echo "stale_name_check self-test: $fails failed"; return 1
}

case "${1:-}" in
  --self-test) self_test; exit $? ;;
  --recorded)
    GIT_ROOT=${2:-$(cd "$HERE/../.." && pwd)}
    check_recorded; exit $? ;;
  --removed)
    [ $# -ge 2 ] || die "usage: --removed BASE [HEAD] [ROOT]"
    GIT_ROOT=${4:-$(cd "$HERE/../.." && pwd)}
    check_removed "$2" "${3:-HEAD}"; exit $? ;;
  -*) die "usage: stale_name_check.sh [ROOT] | --recorded [ROOT] | --removed BASE [HEAD] [ROOT] | --self-test" ;;
  *)
    ROOT=${1:-$(cd "$HERE/../.." && pwd)}
    if check_texts "$ROOT"; then echo "stale_name_check: no stale name and no proof claim about uncalled code in the in-force texts"; exit 0; fi
    exit 1 ;;
esac
