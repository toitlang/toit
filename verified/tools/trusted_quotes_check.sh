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

# The contracts quoted in verified/core/TRUSTED.md are the code's.
#
# Every fenced code block (```) of TRUSTED.md that names a function (`fn
# NAME`) is a quote of that function's contract, unless the nearest
# non-blank line before it is a label "Old:" / "OLD:" / "Before:" (a
# historical quote, kept for the record: skipped and reported). The
# function is looked up in verified/core/src/**/*.rs (rust_fns.awk); when
# the nearest heading above the block names it as `TYPE::NAME`, only a
# definition inside an `impl TYPE` block counts. The quote is compared with
# the source:
#   - from the line `fn NAME(` to the end of the contract: the line before
#     the body's `{` (a line at the function's indentation that starts with
#     `{`, or a `{` at parenthesis depth 0 before any requires/ensures
#     clause);
#   - preceded by the source's doc comments (`///`, `//`) only when the
#     quote has doc comment lines before its `fn` line, and by its
#     attributes (`#[...]`) only when the quote has attribute lines there;
#   - whitespace-normalised: runs of white space (line breaks included)
#     count as one space; leading and trailing white space is dropped.
#     Comments inside the contract are compared as text (a quote is a
#     verbatim copy).
# The functions listed in verified/core/trusted-quotes.txt (`require
# TYPE::NAME`) must have such a quote. Kinds of difference: `drift` (the
# quote differs), `missing` (a required function without a quote),
# `unresolved` (the quoted function is not found once). Each difference
# must be listed, with its kind and the proposal that clears it, in
# verified/core/TRUSTED-PENDING.txt (TRUSTED.md is an in-force trusted text
# and changes only after review); the check fails on an unlisted
# difference and on a listed entry that is no difference (stale). The
# pending differences are printed (a unified diff of the normalised lines).
#
# The bodies: every `external_body` function that TRUSTED.md quotes or must
# quote is pinned in verified/core/TRUSTED-BODIES.txt (sha256 of its body,
# line comments dropped, white space collapsed), and the C++ functions the
# trusted `ffi::Allocator` frame rests on in
# verified/core/TRUSTED-CXX-BODIES.txt (FILE, an anchor on the definition's
# first line, the hash; braces counted in the first branch of an `#if`).
# A changed body fails; either file changes only in a commit that also
# changes TRUSTED.md or TRUSTED-PENDING.txt.
#
# Usage: trusted_quotes_check.sh [--root DIR]      (default: this repository)
#        trusted_quotes_check.sh [--root DIR] --extract TYPE::NAME [--with-doc]
#            prints the source text the check compares a quote of TYPE::NAME
#            with (with --with-doc: with its doc comments and attributes),
#            ready to paste into TRUSTED.md
#        trusted_quotes_check.sh --self-test
# Exit status 0 when the check passes, 1 when it fails, 2 on usage errors.

set -u -o pipefail

TOOLS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TOOLS/../.." && pwd)"
MODE=check
EXTRACT=""
WITH_DOC=0

while [ $# -gt 0 ]; do
  case "$1" in
    --root) shift; ROOT="$(cd "$1" && pwd)" || exit 2 ;;
    --self-test) MODE=self-test ;;
    --extract) shift; MODE=extract; EXTRACT="$1" ;;
    --with-doc) WITH_DOC=1 ;;
    -h|--help) sed -n '/^# The contracts quoted/,/^# Exit status/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

# The source span of the function defined at FILE:LINE (see above). DOCS,
# ATTRS: 1 to include the doc comments, the attributes before it.
source_span() {  # FILE LINE DOCS ATTRS
  awk -v L="$2" -v docs="$3" -v attrs="$4" '
    { lines[NR] = $0 }
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    END {
      s = L
      while (s > 1) {
        t = trim(lines[s - 1])
        if (t ~ /^\/\// || t ~ /^#\[/) s--; else break
      }
      for (i = s; i < L; i++) {
        t = trim(lines[i])
        if ((t ~ /^\/\// && docs) || (t ~ /^#\[/ && attrs)) print lines[i]
      }
      match(lines[L], /^[ \t]*/)
      indent = substr(lines[L], 1, RLENGTH)
      pdepth = 0; clause = 0
      for (i = L; i <= NR; i++) {
        t = lines[i]
        if (i > L && substr(t, 1, length(indent) + 1) == indent "{") break
        code = t; sub(/\/\/.*$/, "", code)
        if (trim(code) ~ /^(requires|ensures|recommends|decreases|returns|opens_invariants|no_unwind)([ \t]|$)/) clause = 1
        if (!clause) {
          cut = 0
          for (j = 1; j <= length(code); j++) {
            c = substr(code, j, 1)
            if (c == "(") pdepth++
            else if (c == ")") pdepth--
            else if (c == "{" && pdepth == 0) { cut = j; break }
            else if (c == ";" && pdepth == 0) { cut = -j; break }
          }
          if (cut > 0) { u = substr(t, 1, cut - 1); sub(/[ \t]+$/, "", u); if (trim(u) != "") print u; exit }
          if (cut < 0) { print substr(t, 1, -cut); exit }
        }
        print t
      }
    }
  ' "$1"
}

# The body of the function defined at FILE:LINE: from the body's `{` (found
# as source_span finds it) to the matching `}`; line comments dropped.
# Braces in string and character literals are not counted (a body with an
# unbalanced brace in a literal is cut short: its hash still changes when
# the body does).
body_span() {  # FILE LINE
  awk -v L="$2" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    NR < L { next }
    {
      t = $0; code = t; sub(/\/\/.*$/, "", code)
      lit = code; gsub(/"([^"\\]|\\.)*"/, "\"\"", lit); gsub(/\047(\\.|[^\047\\])\047/, "\047 \047", lit)
      # C++ preprocessor conditionals: braces count in the first branch only
      # (an `#else` or `#elif` branch often repeats an opening line).
      if (t ~ /^[ \t]*#[ \t]*(if|ifdef|ifndef)([ \t]|$)/) { ppd++ }
      else if (t ~ /^[ \t]*#[ \t]*(else|elif)([ \t]|$)/) { if (!skip) skip = ppd }
      else if (t ~ /^[ \t]*#[ \t]*endif([ \t]|$)/) { if (skip == ppd) skip = 0; ppd-- }
      if (skip) lit = ""
      if (!started) {
        if (NR == L) { match(t, /^[ \t]*/); indent = substr(t, 1, RLENGTH) }
        if (trim(code) ~ /^(requires|ensures|recommends|decreases|returns|opens_invariants|no_unwind)([ \t]|$)/) clause = 1
        from = 0
        if (NR > L && substr(t, 1, length(indent) + 1) == indent "{") from = length(indent) + 1
        else if (!clause) {
          for (j = 1; j <= length(lit); j++) {
            c = substr(lit, j, 1)
            if (c == "(") pdepth++
            else if (c == ")") pdepth--
            else if (c == "{" && pdepth == 0) { from = j; break }
            else if (c == ";" && pdepth == 0) exit
          }
        }
        if (!from) next
        started = 1; depth = 0
        code = substr(code, from); lit = substr(lit, from)
      }
      for (j = 1; j <= length(lit); j++) {
        c = substr(lit, j, 1)
        if (c == "{") depth++
        else if (c == "}") { depth--; if (depth == 0) { print substr(code, 1, j); exit } }
      }
      print code
    }
  ' "$1"
}

# 1 when the function defined at FILE:LINE has `external_body` among the
# attributes before it.
is_external_body() {  # FILE LINE
  awk -v L="$2" '
    { lines[NR] = $0 }
    NR == L {
      for (s = L - 1; s >= 1; s--) {
        t = lines[s]; sub(/^[ \t]+/, "", t)
        if (t ~ /^#\[/ && t ~ /external_body/) { print 1; exit }
        if (!(t ~ /^\/\// || t ~ /^#\[/)) break
      }
      print 0; exit
    }
  ' "$1"
}

# The pin of a body: sha256 of its text, line comments dropped, white space
# collapsed.
body_hash() {  # FILE LINE
  body_span "$1" "$2" | flat | sha256sum | cut -c1-64
}

# The commit rule of a pin file (relative to ROOT): it changes only together
# with the trusted text or the pending list (in the same commit, or both
# uncommitted). Prints the failure, returns 1.
commit_rule() {  # ROOT RELFILE
  local root="$1" relb="$2" c name
  local texts=(verified/core/TRUSTED.md verified/core/TRUSTED-PENDING.txt)
  name="$(basename "$relb")"
  git -C "$root" rev-parse --git-dir > /dev/null 2>&1 || return 0
  if ! git -C "$root" ls-files --error-unmatch -- "$relb" > /dev/null 2>&1 ||
     ! git -C "$root" diff --quiet HEAD -- "$relb" 2>/dev/null; then
    if git -C "$root" diff --quiet HEAD -- "${texts[@]}" 2>/dev/null &&
       git -C "$root" ls-files --error-unmatch -- "${texts[@]}" > /dev/null 2>&1; then
      echo "FAIL: $name is changed (uncommitted) without a change of verified/core/TRUSTED.md or verified/core/TRUSTED-PENDING.txt"
      return 1
    fi
  else
    c="$(git -C "$root" log -1 --format=%H -- "$relb" 2>/dev/null)"
    if [ -n "$c" ] && ! git -C "$root" show --name-only --format= "$c" -- "${texts[@]}" | grep -q .; then
      echo "FAIL: the last commit that changed $name ($(git -C "$root" log -1 --format='%h %s' "$c")) changes neither verified/core/TRUSTED.md nor verified/core/TRUSTED-PENDING.txt"
      return 1
    fi
  fi
  return 0
}

# One line of text, white space collapsed.
flat() { tr '\n\t' '  ' | sed 's/  */ /g; s/^ //; s/ $//'; }
# Lines trimmed and collapsed, blank lines dropped (for the diffs).
lines_norm() { sed 's/[ \t][ \t]*/ /g; s/^ //; s/ $//' | grep -v '^$'; }

# The definitions of the core: FILE LINE IMPL NAME PARAMS.
core_fns() {  # ROOT
  find "$1/verified/core/src" -name '*.rs' | sort | xargs awk -f "$TOOLS/rust_fns.awk"
}

# The definition of TYPE::NAME (or NAME when TYPE is empty): "FILE LINE" when
# there is exactly one, else nothing; the count on stderr.
lookup() {  # FNS-FILE TYPE NAME
  awk -F'\t' -v ty="$2" -v nm="$3" '$4 == nm && (ty == "" || $3 == ty) { print $1 "\t" $2 "\t" $3 }' "$1"
}

check() {  # ROOT
  local root="$1"
  local doc="$root/verified/core/TRUSTED.md"
  local req="$root/verified/core/trusted-quotes.txt"
  local pend="$root/verified/core/TRUSTED-PENDING.txt"
  local work status=0
  for f in "$doc" "$req" "$pend"; do
    [ -f "$f" ] || { echo "trusted-quotes: missing $f"; return 1; }
  done
  work="$(mktemp -d "${TMPDIR:-/tmp}/trusted-quotes.XXXXXX")"
  core_fns "$root" > "$work/fns"

  # The fenced blocks: $work/b.N, and an index line per block:
  # N <TAB> first line <TAB> label <TAB> heading.
  awk -v out="$work" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    /^[ \t]*```/ {
      if (!inside) {
        inside = 1; n++; file = out "/b." n
        printf "" > file
        printf "%d\t%d\t%s\t%s\n", n, FNR + 1, label, heading > (out "/index")
      } else {
        inside = 0; close(file)
      }
      next
    }
    inside { print > file; next }
    /^#/ { heading = $0 }
    trim($0) != "" { label = trim($0) }
  ' "$doc"
  touch "$work/index"

  : > "$work/diffs"          # KEY <TAB> KIND
  : > "$work/quoted"         # TYPE::NAME of the compared quotes
  local n start label heading fn ty key hits count file line itype qd qa
  while IFS=$'\t' read -r n start label heading; do
    fn="$(sed 's,//.*$,,' "$work/b.$n" | grep -oE '(^|[^A-Za-z0-9_])fn[ \t]+[A-Za-z_][A-Za-z0-9_]*' | head -1 | sed -E 's/.*fn[ \t]+//')"
    if [ -z "$fn" ]; then
      echo "skipped: TRUSTED.md line $start: the block names no function"
      continue
    fi
    if printf '%s\n' "$label" | grep -qE '^(Old|OLD|Before|BEFORE)[: ]'; then
      echo "skipped: TRUSTED.md line $start: fn $fn, labelled '$label' (a historical quote)"
      continue
    fi
    ty="$(printf '%s\n' "$heading" | grep -oE "[A-Za-z_][A-Za-z0-9_]*::$fn([^A-Za-z0-9_]|\$)" | head -1 | sed -E "s/::$fn.*//")"
    key="${ty:+$ty::}$fn"
    hits="$(lookup "$work/fns" "$ty" "$fn")"
    count=$(printf '%s' "$hits" | grep -c . || true)
    if [ "$count" != 1 ]; then
      echo "compared: TRUSTED.md line $start: $key: UNRESOLVED ($count definitions in verified/core/src)"
      printf '%s\tunresolved\n' "$key" >> "$work/diffs"
      continue
    fi
    IFS=$'\t' read -r file line itype <<< "$hits"
    key="$itype::$fn"; [ "$itype" = - ] && key="$fn"
    echo "$key" >> "$work/quoted"
    # The quote's lines before its fn line decide what the source contributes.
    awk -v fn="$fn" '
      { if (!seen && match($0, "(^|[^A-Za-z0-9_])fn[ \t]+" fn "([^A-Za-z0-9_]|$)")) seen = 1 }
      !seen { print }
    ' "$work/b.$n" > "$work/pre.$n"
    qd=0; qa=0
    grep -qE '^[ \t]*//' "$work/pre.$n" && qd=1
    grep -qE '^[ \t]*#\[' "$work/pre.$n" && qa=1
    source_span "$file" "$line" "$qd" "$qa" > "$work/src.$n"
    if [ "$(flat < "$work/b.$n")" = "$(flat < "$work/src.$n")" ]; then
      echo "compared: TRUSTED.md line $start: $key with ${file#"$root"/}:$line: identical"
    else
      echo "compared: TRUSTED.md line $start: $key with ${file#"$root"/}:$line: DIFFERS"
      printf '%s\tdrift\n' "$key" >> "$work/diffs"
      {
        echo "--- $key: the quote (TRUSTED.md line $start), normalised"
        echo "+++ $key: the code (${file#"$root"/}:$line), normalised"
        diff -u <(lines_norm < "$work/b.$n") <(lines_norm < "$work/src.$n") | tail -n +3
      } > "$work/diff.$key.drift"
    fi
  done < "$work/index"

  # Required quotes.
  local r
  while read -r r; do
    if ! grep -qxF "$r" "$work/quoted"; then
      echo "required: $r: NO QUOTED CONTRACT in TRUSTED.md"
      printf '%s\tmissing\n' "$r" >> "$work/diffs"
      echo "$r is required (trusted-quotes.txt) but TRUSTED.md quotes no contract of it." > "$work/diff.$r.missing"
    else
      echo "required: $r: quoted"
    fi
  done < <(sed 's/#.*$//' "$req" | awk '$1 == "require" { print $2 }')
  local badreq
  badreq="$(sed 's/#.*$//' "$req" | awk 'NF > 0 && ($1 != "require" || NF != 2)')"
  if [ -n "$badreq" ]; then
    echo "FAIL: trusted-quotes.txt has lines that are not 'require TYPE::NAME':"
    printf '%s\n' "$badreq" | sed 's/^/  /'
    status=1
  fi

  # The pinned bodies: every external_body function that TRUSTED.md quotes
  # or must quote has its body's hash in TRUSTED-BODIES.txt.
  local bodies="$root/verified/core/TRUSTED-BODIES.txt" h rec rel
  if [ ! -f "$bodies" ]; then
    echo "FAIL: missing $bodies"
    status=1
  else
    sed 's/#.*$//' "$bodies" | awk 'NF > 0' > "$work/bodies.lines"
    local badbody
    badbody="$(awk 'NF != 2 || $2 !~ /^[0-9a-f]{64}$/' "$work/bodies.lines")"
    if [ -n "$badbody" ]; then
      echo "FAIL: TRUSTED-BODIES.txt has lines that are not 'TYPE::NAME SHA256':"
      printf '%s\n' "$badbody" | sed 's/^/  /'
      status=1
    fi
    : > "$work/pinned"
    while read -r r; do
      ty="${r%::*}"; fn="${r##*::}"; [ "$ty" = "$r" ] && ty=""
      hits="$(lookup "$work/fns" "$ty" "$fn")"
      [ "$(printf '%s' "$hits" | grep -c .)" = 1 ] || continue
      IFS=$'\t' read -r file line itype <<< "$hits"
      [ "$(is_external_body "$file" "$line")" = 1 ] || continue
      h="$(body_hash "$file" "$line")"
      echo "$r" >> "$work/pinned"
      rel="${file#"$root"/}"
      rec="$(awk -v k="$r" '$1 == k { print $2 }' "$work/bodies.lines")"
      if [ -z "$rec" ]; then
        echo "FAIL: UNPINNED trusted body: $r ($rel:$line, external_body, quoted or required) has no line in TRUSTED-BODIES.txt; add: $r $h"
        status=1
      elif [ "$rec" != "$h" ]; then
        echo "FAIL: TRUSTED BODY CHANGED: $r ($rel:$line): recorded $rec, now $h."
        echo "  A trusted body is part of the trusted text. Update its line in verified/core/TRUSTED-BODIES.txt"
        echo "  in a commit that also changes verified/core/TRUSTED.md or verified/core/TRUSTED-PENDING.txt"
        echo "  (the trusted text, or the pending list naming the proposal that covers the new body), for review."
        body_span "$file" "$line" | sed 's/^/    /' | head -40
        status=1
      else
        echo "pinned: $r: body unchanged ($rel:$line)"
      fi
    done < <(cat "$work/quoted" <(sed 's/#.*$//' "$req" | awk '$1 == "require" { print $2 }') | sort -u)
    while read -r k; do
      echo "FAIL: STALE line in TRUSTED-BODIES.txt: $k is no external_body function that TRUSTED.md quotes or must quote (remove the line)"
      status=1
    done < <(comm -13 <(sort -u "$work/pinned") <(awk '{ print $1 }' "$work/bodies.lines" | sort -u))
    # The commit rule: a change of TRUSTED-BODIES.txt comes with a change of
    # the trusted text or the pending list (in the same commit, or both
    # uncommitted).
    commit_rule "$root" verified/core/TRUSTED-BODIES.txt || status=1
  fi

  # The pinned C++ bodies that the trusted contracts rest on (the C++ behind
  # `ffi::Allocator`'s frame `view::cxx_allocated`): TRUSTED-CXX-BODIES.txt,
  # one line per function, FILE<TAB>ANCHOR<TAB>SHA256. ANCHOR is a fixed
  # text that occurs on exactly one line of FILE (relative to the
  # repository), the line that starts the definition; the body is from its
  # `{` to the matching `}`, line comments dropped, white space collapsed
  # (body_hash). A changed body, an anchor not found or not unique, or a
  # malformed line fails.
  local cxxb="$root/verified/core/TRUSTED-CXX-BODIES.txt" cf ca cs n cl
  if [ ! -f "$cxxb" ]; then
    echo "FAIL: missing $cxxb"
    status=1
  else
    while IFS= read -r rec; do
      case "$rec" in ''|'#'*) continue ;; esac
      IFS=$'\t' read -r cf ca cs <<< "$rec"
      if [ -z "$cf" ] || [ -z "$ca" ] || ! [[ "$cs" =~ ^[0-9a-f]{64}$ ]]; then
        echo "FAIL: TRUSTED-CXX-BODIES.txt has a line that is not 'FILE<TAB>ANCHOR<TAB>SHA256': $rec"
        status=1
        continue
      fi
      if [ ! -f "$root/$cf" ]; then
        echo "FAIL: TRUSTED-CXX-BODIES.txt: no file $cf (anchor '$ca')"
        status=1
        continue
      fi
      n="$(grep -cF -- "$ca" "$root/$cf")"
      if [ "$n" != 1 ]; then
        echo "FAIL: TRUSTED-CXX-BODIES.txt: the anchor '$ca' occurs on $n lines of $cf (exactly one: the definition)"
        status=1
        continue
      fi
      cl="$(grep -nF -- "$ca" "$root/$cf" | cut -d: -f1)"
      h="$(body_hash "$root/$cf" "$cl")"
      if [ "$h" != "$cs" ]; then
        echo "FAIL: TRUSTED C++ BODY CHANGED: $cf:$cl '$ca': recorded $cs, now $h."
        echo "  The trusted contracts rest on this C++ (TRUSTED.md, the frame of ffi::Allocator). Update its line in"
        echo "  verified/core/TRUSTED-CXX-BODIES.txt in a commit that also changes verified/core/TRUSTED.md or"
        echo "  verified/core/TRUSTED-PENDING.txt (the trusted text, or the pending list naming the proposal), for review."
        body_span "$root/$cf" "$cl" | sed 's/^/    /' | head -40
        status=1
      else
        echo "pinned: C++ $cf:$cl '$ca': body unchanged"
      fi
    done < "$cxxb"
  fi
  commit_rule "$root" verified/core/TRUSTED-CXX-BODIES.txt || status=1

  # Against the pending list.
  sort -u "$work/diffs" > "$work/diffs.sorted"
  sed 's/#.*$//' "$pend" | awk 'NF > 0' > "$work/pending.lines"
  local badpend
  badpend="$(awk 'NF < 3 || ($2 != "drift" && $2 != "missing" && $2 != "unresolved")' "$work/pending.lines")"
  if [ -n "$badpend" ]; then
    echo "FAIL: TRUSTED-PENDING.txt has lines that are not 'TYPE::NAME KIND REFERENCE' (KIND drift, missing or unresolved):"
    printf '%s\n' "$badpend" | sed 's/^/  /'
    status=1
  fi
  awk '{ print $1 "\t" $2 }' "$work/pending.lines" | sort -u > "$work/pending.sorted"
  local k kind ref
  echo
  while IFS=$'\t' read -r k kind; do
    ref="$(awk -v k="$k" -v kd="$kind" '$1 == k && $2 == kd { $1 = ""; $2 = ""; sub(/^ +/, ""); print; exit }' "$work/pending.lines")"
    if [ -n "$ref" ]; then
      echo "PENDING ($kind): $k: listed in TRUSTED-PENDING.txt: $ref"
    else
      echo "FAIL: UNLISTED difference ($kind): $k (TRUSTED.md is not the code; list it in verified/core/TRUSTED-PENDING.txt with the proposal that clears it, or fix the quote)"
      status=1
    fi
    sed 's/^/    /' "$work/diff.$k.$kind" 2>/dev/null | head -80
  done < "$work/diffs.sorted"
  while IFS=$'\t' read -r k kind; do
    echo "FAIL: STALE entry in TRUSTED-PENDING.txt: $k $kind is no difference now (remove the entry)"
    status=1
  done < <(comm -13 "$work/diffs.sorted" "$work/pending.sorted")
  if [ $status -eq 0 ]; then
    echo "trusted-quotes: passed ($(wc -l < "$work/quoted") quote(s) compared, $(wc -l < "$work/diffs.sorted") pending difference(s), each listed)"
  fi
  rm -rf "$work"
  return $status
}

extract() {  # ROOT TYPE::NAME
  local ty="${2%::*}" fn="${2##*::}" fns hits file line itype
  [ "$ty" = "$2" ] && ty=""
  fns="$(mktemp "${TMPDIR:-/tmp}/trusted-quotes-fns.XXXXXX")"
  core_fns "$1" > "$fns"
  hits="$(lookup "$fns" "$ty" "$fn")"
  rm -f "$fns"
  if [ "$(printf '%s' "$hits" | grep -c .)" != 1 ]; then
    echo "extract: $2: not exactly one definition in verified/core/src" >&2
    return 1
  fi
  IFS=$'\t' read -r file line itype <<< "$hits"
  source_span "$file" "$line" "$WITH_DOC" "$WITH_DOC"
}

self_test() {
  local work failures=0
  work="$(mktemp -d "${TMPDIR:-/tmp}/trusted-quotes-self-test.XXXXXX")"
  local base="$work/base"
  mkdir -p "$base/verified/core"
  cp -r "$ROOT/verified/core/src" "$base/verified/core/src"
  cp "$ROOT/verified/core/TRUSTED.md" "$ROOT/verified/core/trusted-quotes.txt" "$ROOT/verified/core/TRUSTED-PENDING.txt" \
    "$ROOT/verified/core/TRUSTED-BODIES.txt" "$ROOT/verified/core/TRUSTED-CXX-BODIES.txt" \
    "$base/verified/core/"
  # The C++ files the C++ pins name.
  local cxf
  while IFS=$'\t' read -r cxf _; do
    case "$cxf" in ''|'#'*) continue ;; esac
    mkdir -p "$base/$(dirname "$cxf")"; cp "$ROOT/$cxf" "$base/$cxf"
  done < "$ROOT/verified/core/TRUSTED-CXX-BODIES.txt"

  expect() {  # NAME WANT(pass|fail) DIR [PATTERN: the failure must mention it]
    local out r
    out="$(check "$3" 2>&1)"
    r=$?
    if [ "$2" = pass ] && [ $r -eq 0 ]; then
      echo "ok: $1: passes"
    elif [ "$2" = fail ] && [ $r -ne 0 ] && { [ -z "${4:-}" ] || echo "$out" | grep -q -- "$4"; }; then
      echo "ok: $1: fails: $(echo "$out" | grep -m1 '^FAIL' | cut -c1-150)"
    else
      echo "SELF-TEST FAILURE: $1 should $2${4:+ with '$4'} (status $r):"
      echo "$out" | sed 's/^/    /'
      failures=$((failures + 1))
    fi
  }
  variant() {  # NAME [FROM, default the unmodified copy]
    rm -rf "${work:?}/$1"
    cp -r "${2:-$base}" "$work/$1"
    echo "$work/$1"
  }
  # Appends a section quoting FILE's text as a "New:" block for TYPE::NAME.
  add_quote() {  # DIR TYPE::NAME FILE
    printf '\n### 99. `%s` (self-test)\n\nNew:\n\n```rust\n' "$2" >> "$1/verified/core/TRUSTED.md"
    cat "$3" >> "$1/verified/core/TRUSTED.md"
    printf '```\n' >> "$1/verified/core/TRUSTED.md"
  }

  # The current quote of a function in TRUSTED.md (not one labelled "Old:"):
  # dropped, or given one more precondition.
  edit_quote() {  # DIR FUNCTION drop|drift
    awk -v name="$2" -v how="$3" '
      /^Old:/ { old = 1 }
      /^[ \t]*```/ {
        if (!inside) { inside = 1; buf = $0 "\n"; next }
        inside = 0; buf = buf $0 "\n"
        if (!old && index(buf, "fn " name "(")) {
          if (how == "drop") buf = ""
          else sub(/\n[ \t]*requires[ \t\n]/, "&true, ", buf)
        }
        printf "%s", buf
        old = 0; next
      }
      inside { buf = buf $0 "\n"; next }
      { print }
    ' "$1/verified/core/TRUSTED.md" > "$1/TRUSTED.md.new" && mv "$1/TRUSTED.md.new" "$1/verified/core/TRUSTED.md"
  }

  expect "unmodified copy (the real pending list)" pass "$base"

  local d q="$work/quote.set_byte_at"
  extract "$base" Heap::set_byte_at > "$q" || { echo "SELF-TEST FAILURE: extract Heap::set_byte_at"; failures=$((failures + 1)); }
  d="$(variant correct-quote)"
  add_quote "$d" Heap::set_byte_at "$q"
  expect "a correct quote of an unlisted function" pass "$d"

  WITH_DOC=1 extract "$base" Heap::set_byte_at > "$q.doc"
  d="$(variant correct-quote-doc)"
  add_quote "$d" Heap::set_byte_at "$q.doc"
  expect "a correct quote with doc comments and attributes" pass "$d"

  d="$(variant drift)"
  awk 'BEGIN { done = 0 } !done && /requires/ { print; getline; sub(/,[ \t]*$/, " \\&\\& true,"); done = 1 } { print }' "$q" > "$q.drift"
  cmp -s "$q" "$q.drift" && { echo "SELF-TEST FAILURE: seeding the drift"; failures=$((failures + 1)); }
  add_quote "$d" Heap::set_byte_at "$q.drift"
  expect "a drift in the quote of an unlisted function" fail "$d" "UNLISTED difference (drift): Heap::set_byte_at"

  d="$(variant reflow)"
  tr '\n' ' ' < "$q" | sed 's/  */ /g' > "$q.flat"; echo >> "$q.flat"
  add_quote "$d" Heap::set_byte_at "$q.flat"
  expect "the same quote reflowed onto one line" pass "$d"

  d="$(variant unresolved)"
  printf '    pub fn seeded_nothing(&mut self)\n        requires true,\n' > "$work/quote.none"
  add_quote "$d" Heap::seeded_nothing "$work/quote.none"
  expect "a quote of a function the core does not have" fail "$d" "UNLISTED difference (unresolved): Heap::seeded_nothing"

  # The plants on the pending list start from a copy with two listed
  # differences of their own (the real list may be empty): set_word's quote
  # drifted, set_byte's missing.
  local pending
  pending="$(variant pending)"
  edit_quote "$pending" set_word drift
  edit_quote "$pending" set_byte drop
  sed -i '/^Heap::set_word /d; /^Heap::set_byte /d' "$pending/verified/core/TRUSTED-PENDING.txt"
  printf 'Heap::set_word drift self-test\nHeap::set_byte missing self-test\n' >> "$pending/verified/core/TRUSTED-PENDING.txt"
  expect "a drifted and a missing quote, both listed" pass "$pending"

  d="$(variant no-word-entry "$pending")"
  sed -i '/^Heap::set_word /d' "$d/verified/core/TRUSTED-PENDING.txt"
  expect "the set_word pending entry removed" fail "$d" "UNLISTED difference (drift): Heap::set_word"

  d="$(variant no-byte-entry "$pending")"
  sed -i '/^Heap::set_byte /d' "$d/verified/core/TRUSTED-PENDING.txt"
  expect "the set_byte pending entry removed" fail "$d" "UNLISTED difference (missing): Heap::set_byte"

  d="$(variant wrong-kind "$pending")"
  sed -i 's/^Heap::set_word drift /Heap::set_word missing /' "$d/verified/core/TRUSTED-PENDING.txt"
  expect "the set_word entry with the wrong kind" fail "$d" "STALE entry"

  d="$(variant stale "$pending")"
  WITH_DOC=1 extract "$base" Heap::set_word > "$work/quote.set_word"
  awk -v q="$work/quote.set_word" '
    /^New:/ { newlabel = 1 }
    /^[ \t]*```/ {
      if (!inside) { inside = 1; buf = ""; print; next }
      inside = 0
      if (newlabel && buf ~ /fn set_word\(/) { while ((getline l < q) > 0) print l; close(q) } else printf "%s", buf
      newlabel = 0
      print; next
    }
    inside { buf = buf $0 "\n"; next }
    { print }
  ' "$d/verified/core/TRUSTED.md" > "$d/TRUSTED.md.new" && mv "$d/TRUSTED.md.new" "$d/verified/core/TRUSTED.md"
  expect "set_word's quote made the code's (its entry stale)" fail "$d" "STALE entry in TRUSTED-PENDING.txt: Heap::set_word drift"

  d="$(variant quote-removed "$pending")"
  edit_quote "$d" set_word drop
  expect "set_word's quote removed (missing, listed as drift)" fail "$d" "UNLISTED difference (missing): Heap::set_word"

  d="$(variant bad-entry)"
  echo "Heap::set_word drift" >> "$d/verified/core/TRUSTED-PENDING.txt"
  expect "a pending entry without a reference" fail "$d" "not 'TYPE::NAME KIND REFERENCE'"

  # The pinned bodies.
  d="$(variant body-changed)"
  sed -i 's/^\(            \*((obj - HEAP_TAG) as \*mut usize).add(k) = v\);/\1 ^ 0;/' "$d/verified/core/src/view.rs"
  grep -q 'add(k) = v ^ 0;' "$d/verified/core/src/view.rs" || { echo "SELF-TEST FAILURE: seeding body-changed"; failures=$((failures + 1)); }
  expect "a seeded change of set_word's trusted body" fail "$d" "TRUSTED BODY CHANGED: Heap::set_word"

  d="$(variant body-comment)"
  sed -i 's/^\(            \*((obj - HEAP_TAG) as \*mut usize).add(k) = v;\)$/            \/\/ A comment is no change of the body.\n\1/' "$d/verified/core/src/view.rs"
  grep -q 'A comment is no change of the body' "$d/verified/core/src/view.rs" || { echo "SELF-TEST FAILURE: seeding body-comment"; failures=$((failures + 1)); }
  expect "a comment and a reflow in set_word's body" pass "$d"

  d="$(variant body-allocator)"
  sed -i 's/unsafe { toit_v2_try_allocate_double(self.process, bits) }/unsafe { toit_v2_try_allocate_double(self.process, bits ^ 1) }/' "$d/verified/core/src/ffi.rs"
  grep -q 'bits ^ 1' "$d/verified/core/src/ffi.rs" || { echo "SELF-TEST FAILURE: seeding body-allocator"; failures=$((failures + 1)); }
  expect "a seeded change of an Allocator body (required, not yet quoted)" fail "$d" "TRUSTED BODY CHANGED: Allocator::double"

  d="$(variant unpinned)"
  sed -i '/^Heap::set_word /d' "$d/verified/core/TRUSTED-BODIES.txt"
  expect "set_word's pin removed" fail "$d" "UNPINNED trusted body: Heap::set_word"

  d="$(variant stale-pin)"
  echo "Heap::set_field 0000000000000000000000000000000000000000000000000000000000000000" >> "$d/verified/core/TRUSTED-BODIES.txt"
  expect "a pin of a function that is no trusted quoted one" fail "$d" "STALE line in TRUSTED-BODIES.txt: Heap::set_field"

  # The pinned C++ bodies.
  d="$(variant cxx-body-changed)"
  sed -i 's/^\(  String::cast(result)->_raw_set_hash_code(String::NO_HASH_CODE);\)$/\1\n  String::cast(result)->_set_length(length + 0);/' "$d/src/heap.cc"
  grep -q '_set_length(length + 0);' "$d/src/heap.cc" || { echo "SELF-TEST FAILURE: seeding cxx-body-changed"; failures=$((failures + 1)); }
  expect "a seeded change of ObjectHeap::allocate_internal_string's body" fail "$d" "TRUSTED C++ BODY CHANGED: src/heap.cc"

  # Since 4ba75b7be (the collector of 2026-12-26) copying_allocate_slow has
  # no #else branch: the seed is in one of its #ifdef blocks.
  d="$(variant cxx-ifdef-branch)"
  sed -i 's/^\(      copying_pages_since_gc_ >= rust_gen_young_pages()) {\)$/      copying_pages_since_gc_ > rust_gen_young_pages()) {/' "$d/src/sandbox_gc.cc"
  grep -q 'copying_pages_since_gc_ > rust_gen_young_pages()' "$d/src/sandbox_gc.cc" || { echo "SELF-TEST FAILURE: seeding cxx-ifdef-branch"; failures=$((failures + 1)); }
  expect "a seeded change in an #ifdef block of copying_allocate_slow" fail "$d" "TRUSTED C++ BODY CHANGED: src/sandbox_gc.cc"

  d="$(variant cxx-comment)"
  sed -i 's/^\(  String::cast(result)->_raw_set_hash_code(String::NO_HASH_CODE);\)$/  \/\/ A comment is no change of the body.\n\1/' "$d/src/heap.cc"
  grep -q 'A comment is no change of the body' "$d/src/heap.cc" || { echo "SELF-TEST FAILURE: seeding cxx-comment"; failures=$((failures + 1)); }
  expect "a line comment in a pinned C++ body" pass "$d"

  d="$(variant cxx-anchor-twice)"
  echo '// String* ObjectHeap::allocate_internal_string(word length) {' >> "$d/src/heap.cc"
  expect "a pinned C++ anchor that occurs twice" fail "$d" "occurs on 2 lines of src/heap.cc"

  d="$(variant cxx-anchor-gone)"
  sed -i 's/^String\* ObjectHeap::allocate_internal_string(word length) {$/String* ObjectHeap::allocate_internal_string(word length)  {/' "$d/src/heap.cc"
  expect "a pinned C++ anchor that no longer occurs" fail "$d" "occurs on 0 lines of src/heap.cc"

  d="$(variant cxx-malformed)"
  printf 'src/heap.cc\tno hash\n' >> "$d/verified/core/TRUSTED-CXX-BODIES.txt"
  expect "a malformed C++ pin" fail "$d" "is not 'FILE<TAB>ANCHOR<TAB>SHA256'"

  # The commit rule, in a git repository of the copy.
  if command -v git > /dev/null; then
    d="$(variant commit-rule)"
    local g=(git -C "$d" -c user.name=self-test -c user.email=self-test@invalid -c commit.gpgsign=false)
    "${g[@]}" init -q && "${g[@]}" add -A && "${g[@]}" commit -q -m base
    expect "a repository whose last commit added everything" pass "$d"
    sed -i 's/^\(            \*((obj - HEAP_TAG) as \*mut usize).add(k) = v\);/\1 ^ 0;/' "$d/verified/core/src/view.rs"
    local nh
    nh="$(body_hash "$d/verified/core/src/view.rs" "$(grep -n 'pub fn set_word(' "$d/verified/core/src/view.rs" | cut -d: -f1)")"
    sed -i "s/^Heap::set_word .*/Heap::set_word $nh/" "$d/verified/core/TRUSTED-BODIES.txt"
    expect "a new body and its pin, uncommitted, without the trusted text" fail "$d" "is changed (uncommitted) without a change"
    "${g[@]}" commit -q -am "body and pin only"
    expect "a new body and its pin committed without the trusted text" fail "$d" "the last commit that changed TRUSTED-BODIES.txt"
    echo "# self-test: the proposal that covers the new body" >> "$d/verified/core/TRUSTED-PENDING.txt"
    expect "the same with the pending list changed (uncommitted)" fail "$d" "the last commit that changed TRUSTED-BODIES.txt"
    sed -i "s/^Heap::set_word [0-9a-f]*/& /" "$d/verified/core/TRUSTED-BODIES.txt"
    "${g[@]}" commit -q -am "pin and pending list together"
    expect "a pin committed together with the pending list" pass "$d"
    sed -i 's/^\(src\/heap.cc\tvoid ObjectHeap::add_vm_finalizer(HeapObject\* key, VmFinalizerNode\* node) {\t\).*$/\10000000000000000000000000000000000000000000000000000000000000000/' "$d/verified/core/TRUSTED-CXX-BODIES.txt"
    "${g[@]}" commit -q -am "a C++ pin only"
    expect "a C++ pin committed without the trusted text" fail "$d" "the last commit that changed TRUSTED-CXX-BODIES.txt"
  fi

  rm -rf "$work"
  if [ $failures -ne 0 ]; then
    echo "trusted-quotes self-test: $failures FAILURE(S)"
    return 1
  fi
  echo "trusted-quotes self-test: passed"
}

case "$MODE" in
  check) check "$ROOT" ;;
  extract) extract "$ROOT" "$EXTRACT" ;;
  self-test) self_test ;;
esac
