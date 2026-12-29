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

# The function definitions of Rust (Verus) sources, one record per line:
#
#   FILE <TAB> LINE <TAB> IMPL <TAB> NAME <TAB> PARAMS
#
# FILE and LINE locate the `fn NAME` token; IMPL is the type of the
# enclosing `impl` block (`impl<..> T<..>` -> T, `impl<..> Tr for T<..>` ->
# T, a path's last segment), or `-` outside one; PARAMS is the parameter
# list from its `(` to the matching `)`, on one line with runs of white
# space collapsed. Used by heap_writers_check.sh and
# trusted_quotes_check.sh.
#
# What it understands (the formatting of verified/core): `impl` blocks open
# on a line that starts with `impl` or `pub impl` at column 0 and close at
# the next line that is `}` at column 0 (also `} // ...`); line comments
# (`//` to the end of the line) are ignored; block comments, string
# literals that contain `//` or parentheses, and macros that generate
# functions are not. A parameter list may span lines.
#
# Usage: awk -f rust_fns.awk FILE...

function impl_type(line,    t, n, parts, depth, i, ch) {
  t = line
  sub(/^(pub(\([a-z]+\))?[ \t]+)?impl[ \t]*/, "", t)
  # Generic parameters of the impl: `<...>` (nested once is enough here).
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
  sub(/[ \t<{].*$/, "", t)
  n = split(t, parts, "::")
  return parts[n]
}

FNR == 1 { impl = "-"; collecting = 0; pending_open = 0 }

{
  line = $0
  sub(/\/\/.*$/, "", line)
}

collecting {
  for (i = 1; i <= length(line); i++) {
    ch = substr(line, i, 1)
    if (pending_open) { if (ch != "(") continue; pending_open = 0 }
    if (ch == "(") depth++
    else if (ch == ")") depth--
    params = params ch
    if (depth == 0) { collecting = 0; break }
  }
  if (collecting) params = params " "
  else emit()
  next
}

/^(pub(\([a-z]+\))?[ \t]+)?impl([ \t<]|$)/ { impl = impl_type(line) }
/^}/ { impl = "-" }

{
  if (match(line, /(^|[^A-Za-z0-9_])fn[ \t]+[A-Za-z_][A-Za-z0-9_]*/)) {
    head = substr(line, RSTART, RLENGTH)
    sub(/^.*fn[ \t]+/, "", head)
    name = head
    fline = FNR
    rest = substr(line, RSTART + RLENGTH)
    # Generic parameters before the parameter list.
    p = index(rest, "(")
    if (p == 0) {
      # The parameter list starts on a later line (not the formatting here):
      # wait for the first `(`.
      params = ""; depth = 0; collecting = 1; pending_open = 1
      next
    }
    params = ""; depth = 0; collecting = 1; pending_open = 0
    rest = substr(rest, p)
    for (i = 1; i <= length(rest); i++) {
      ch = substr(rest, i, 1)
      if (ch == "(") depth++
      else if (ch == ")") depth--
      params = params ch
      if (depth == 0) { collecting = 0; break }
    }
    if (collecting) params = params " "
    else emit()
  }
}

function emit(    q) {
  q = params
  gsub(/[ \t]+/, " ", q)
  printf "%s\t%d\t%s\t%s\t%s\n", FILENAME, fline, impl, name, q
}
