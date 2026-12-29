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

# The occurrences of a pattern in Rust (Verus) sources, each with the item
# it is in, one record per occurrence:
#
#   FILE <TAB> LINE <TAB> PATH <TAB> KIND <TAB> TEXT <TAB> WHERE
#
# The pattern (RUST_ITEMS_PAT) is matched against the code of each line: line
# comments (`//` to the end), block comments, the contents of string
# literals and character literals removed. PATH names the innermost item
# around the occurrence with the items around it, joined by `::`: `impl`
# blocks by their type (`impl<..> T<..>` and `impl<..> Tr for T<..>` are
# `T`, a path's last segment), traits, modules, structs, enums, unions,
# `macro_rules!` macros and functions by their names, `assume_specification`
# items by the function they specify (the text between `[` and `]`, blanks
# replaced by `_`: `<*mut_T>::wrapping_add`):
# `Heap::set_word`; `Heap::f::g` for a function `g` in the body of
# `Heap::f`; `-` outside every item. KIND is the innermost item's kind:
# `fn`, `spec_fn`, `proof_fn` (a function declared `spec fn` or `proof
# fn`), `impl`, `trait`, `mod`, `struct`, `enum`, `union`, `macro`,
# `assume_spec`, `extern` (an `extern "C"` block, named `extern`), or `-`. An occurrence in an attribute line (`#[...]`), or in
# a qualifier before an item's keyword on the same line (`pub unsafe extern
# "C" fn`, `unsafe impl`), belongs to the item that follows. An occurrence
# in a function's signature or its Verus clauses (`requires`, `ensures`,
# ...) belongs to the function. WHERE is `head` for an occurrence in an
# item's head (its attributes, qualifiers, signature and clauses: before the
# `{` of its body or block) and `body` otherwise.
#
# How a function's body is found (the formatting of verified/core): its
# `{` is at parenthesis depth 0 before any clause keyword, or it is the
# first `{` of a line that starts with `{` at the indentation of the `fn`
# line; other braces between the `fn` and its body are the clauses'. A `;`
# at parenthesis depth 0 before a body ends a declaration without one.
# Braces close items by depth. What this does not understand is attributed
# to an enclosing item or to `-`, never dropped: a check that lists the
# items it allows fails on it (fail-closed).
#
# Usage: RUST_ITEMS_PAT=REGEX awk -f rust_items.awk FILE...
# (the environment variable keeps the pattern free of awk -v escape processing;
# `awk -v PAT=...` works for patterns without backslashes)

function impl_type(t,    n, parts, depth, i, ch) {
  sub(/^[ \t]*impl[ \t]*/, "", t)
  if (substr(t, 1, 1) == "<") {
    depth = 0
    for (i = 1; i <= length(t); i++) {
      ch = substr(t, i, 1)
      if (ch == "<") depth++
      else if (ch == ">") { depth--; if (depth == 0) break }
    }
    t = substr(t, i + 1)
  }
  if (match(t, /[ \t]for[ \t]+/)) t = substr(t, RSTART + RLENGTH)
  sub(/^[ \t]+/, "", t)
  sub(/^&[ \t]*('[A-Za-z_]+[ \t]+)?(mut[ \t]+)?/, "", t)
  sub(/[ \t<{(].*$/, "", t)
  n = split(t, parts, "::")
  if (parts[n] == "") return "?"
  return parts[n]
}

function cur_path(    s, i) {
  s = ""
  for (i = 1; i <= sp; i++) s = s (s == "" ? "" : "::") sname[i]
  return s
}

function cur_kind() { return sp > 0 ? skind[sp] : "-" }

function join(a, b) { return a == "" ? b : a "::" b }

function emit(line, p, kind, text, where) {
  if (p == "") p = "-"
  printf "%s\t%d\t%s\t%s\t%s\t%s\n", curfile, line, p, kind, text, where
}

# The occurrences waiting for the next item (attribute lines, qualifiers).
function flush_waiting(p, kind,    i) {
  for (i = 1; i <= nwait; i++) emit(wline[i], p, kind, wtext[i], "head")
  nwait = 0
}

function begin_item(kind, name) {
  pend = kind; pname = name; pdepth0 = depth; pclause = 0; ppdepth = 0; pindent = indent
  flush_waiting(join(cur_path(), name), kind)
}

# The code of a line: comments removed, string and character literals
# emptied (their quotes kept).
function strip(line,    out, i, ch, nx, n) {
  out = ""
  n = length(line)
  i = 1
  while (i <= n) {
    ch = substr(line, i, 1)
    nx = substr(line, i + 1, 1)
    if (in_block) {
      if (ch == "*" && nx == "/") { in_block--; i += 2; continue }
      if (ch == "/" && nx == "*") { in_block++; i += 2; continue }
      i++; continue
    }
    if (in_str) {
      if (ch == "\\") { i += 2; continue }
      if (ch == "\"") { in_str = 0; out = out "\"" }
      i++; continue
    }
    if (ch == "/" && nx == "/") break
    if (ch == "/" && nx == "*") { in_block = 1; i += 2; continue }
    if (ch == "\"") { in_str = 1; out = out "\""; i++; continue }
    if (ch == "'") {
      # A character literal: 'x' or '\..' (a lifetime has no closing quote
      # right after one character).
      if (nx == "\\" && match(substr(line, i), /^'\\[^']*'/)) { out = out "' '"; i += RLENGTH; continue }
      if (substr(line, i + 2, 1) == "'") { out = out "' '"; i += 3; continue }
    }
    out = out ch
    i++
  }
  return out
}

BEGIN { if (PAT == "") PAT = ENVIRON["RUST_ITEMS_PAT"] }

FNR == 1 {
  if (nwait > 0) flush_waiting(cur_path(), cur_kind())
  curfile = FILENAME
  sp = 0; depth = 0; pend = ""; nwait = 0; in_block = 0; in_str = 0
}

{
  code = strip($0)
  match(code, /^[ \t]*/)
  indent = RLENGTH
  trimmed = substr(code, indent + 1)
  is_attr = (trimmed ~ /^#!?\[/)
  if ((pend == "fn" || pend == "spec_fn" || pend == "proof_fn" || pend == "assume_spec") &&
      trimmed ~ /^(requires|ensures|recommends|decreases|returns|opens_invariants|no_unwind|invariant|via)([ \t]|$)/) pclause = 1

  # The occurrences of the pattern on this line, by position: each match is
  # masked (by \001, no identifier or blank character) before the next is
  # searched, so positions stay and `^` anchors only at the line's start.
  nocc = 0
  rest = code
  while (PAT != "" && match(rest, PAT)) {
    nocc++
    opos[nocc] = RSTART
    otext[nocc] = substr(rest, RSTART, RLENGTH)
    adv = RSTART + (RLENGTH > 0 ? RLENGTH : 1) - 1
    mask = ""
    for (m = 1; m <= adv; m++) mask = mask "\001"
    rest = mask substr(rest, adv + 1)
    if (adv >= length(code)) break
  }
  k = 1

  n = length(code)
  for (i = 1; i <= n + 1; i++) {
    while (k <= nocc && opos[k] == i) {
      after = substr(code, i)
      if (is_attr) { nwait++; wline[nwait] = FNR; wtext[nwait] = otext[k] }
      else if (pend == "" && after ~ /^(assume_specification|(unsafe[ \t]+)?extern[ \t]*(""[ \t]*)?\{|macro_rules!)/) {
        nwait++; wline[nwait] = FNR; wtext[nwait] = otext[k]
      }
      else if (pend == "" && substr(code, 1, i - 1) ~ /^[ \t]*((pub(\([^)]*\))?|unsafe|extern[ \t]*""|default|const)[ \t]+)*$/ &&
               after ~ /^(unsafe|extern|default)[^;{]*(^|[ \t])(fn|impl|trait)([ \t<]|$)/) {
        nwait++; wline[nwait] = FNR; wtext[nwait] = otext[k]
      }
      else if (pend != "") emit(FNR, join(cur_path(), pname), pend, otext[k], "head")
      else emit(FNR, cur_path(), cur_kind(), otext[k], "body")
      k++
    }
    if (i > n) break
    ch = substr(code, i, 1)
    prev = (i > 1) ? substr(code, i - 1, 1) : " "

    if (prev !~ /[A-Za-z0-9_]/ && !is_attr && ch ~ /[a-z]/) {
      tail = substr(code, i)
      before = substr(code, 1, i - 1)
      if (match(tail, /^fn[ \t]+[A-Za-z_][A-Za-z0-9_]*/)) {
        nm = substr(tail, 1, RLENGTH); sub(/^fn[ \t]+/, "", nm)
        kd = "fn"
        if (before ~ /(^|[^A-Za-z0-9_])spec[ \t]+$/ || before ~ /(^|[^A-Za-z0-9_])spec[ \t]*\([^)]*\)[ \t]+$/) kd = "spec_fn"
        else if (before ~ /(^|[^A-Za-z0-9_])proof[ \t]+$/) kd = "proof_fn"
        begin_item(kd, nm)
        i += RLENGTH - 1
        continue
      }
      if (match(tail, /^assume_specification/)) {
        nm = tail
        if (match(nm, /\[[^]]*\]/)) nm = substr(nm, RSTART + 1, RLENGTH - 2)
        else nm = "?"
        gsub(/[ \t]+/, "_", nm)
        begin_item("assume_spec", nm)
        i += length("assume_specification") - 1
        continue
      }
      if (match(tail, /^impl([ \t<]|$)/) && before ~ /^[ \t]*((pub(\([^)]*\))?|unsafe|default)[ \t]+)*$/) {
        begin_item("impl", impl_type(tail))
        i += 3
        continue
      }
      if (match(tail, /^(trait|mod|struct|enum|union)[ \t]+[A-Za-z_][A-Za-z0-9_]*/) &&
          before ~ /^[ \t]*((pub(\([^)]*\))?|unsafe|tracked|ghost|open|closed)[ \t]+)*$/) {
        kd = tail; sub(/[ \t].*$/, "", kd)
        nm = substr(tail, 1, RLENGTH); sub(/^[a-z]+[ \t]+/, "", nm)
        begin_item(kd, nm)
        i += RLENGTH - 1
        continue
      }
      if (match(tail, /^extern[ \t]*(""[ \t]*)?\{/)) {
        begin_item("extern", "extern")
        i += 5
        continue
      }
      if (match(tail, /^macro_rules![ \t]*[A-Za-z_][A-Za-z0-9_]*/)) {
        nm = substr(tail, 1, RLENGTH); sub(/^macro_rules![ \t]*/, "", nm)
        begin_item("macro", nm)
        i += RLENGTH - 1
        continue
      }
    }

    if (ch == "(" && pend != "") ppdepth++
    else if (ch == ")" && pend != "") ppdepth--
    else if (ch == ";" && pend != "" && depth == pdepth0 && ppdepth == 0) {
      pend = ""
    } else if (ch == "{") {
      opens = 0
      if (pend == "impl" || pend == "trait" || pend == "mod" || pend == "struct" || pend == "enum" || pend == "union" || pend == "macro" || pend == "extern") {
        if (depth == pdepth0) opens = 1
      } else if (pend != "") {
        if (!pclause && ppdepth == 0 && depth == pdepth0) opens = 1
        else if (i == indent + 1 && indent == pindent && depth == pdepth0) opens = 1
      }
      depth++
      if (opens) {
        sp++; sname[sp] = pname; skind[sp] = pend; sdepth[sp] = depth
        pend = ""
      }
    } else if (ch == "}") {
      depth--
      while (sp > 0 && sdepth[sp] > depth) sp--
    }
  }
  # A line of code that started no item after waiting occurrences (a
  # `use`, a `const`, a field): they belong to the scope.
  if (nwait > 0 && !is_attr && pend == "" && code !~ /^[ \t]*$/) flush_waiting(cur_path(), cur_kind())
}

END {
  if (nwait > 0) flush_waiting(cur_path(), cur_kind())
}
