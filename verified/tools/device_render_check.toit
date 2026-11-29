// Copyright (C) 2026 Toit contributors.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

/**
The proved C++ under the device configuration: compares, for every
  function a sidecar of verified/cxx/annotated renders (`@render`), the
  preprocessed tokens of its definition in the host build's 32-bit
  configuration (the ILP32 proofs: Clang for i686 with the flags of env.sh's
  vm_cxx_flags) with those of each device configuration (the ESP-IDF
  firmware's compile command, verified/tools/device_config.sh).

The definition is located in its source file by the sidecar's copy of it
  (the token sequence the renderer's drift check compares with the source;
  annotations dropped), which gives its lines. The preprocessor output of
  the function's translation unit (its line markers) gives the tokens those
  lines expand to. Equal tokens: the device compiles the text that was
  proved. Different tokens (a conditional inside the function, a macro
  that expands differently, a function the device does not compile): the
  proof is of the host configuration only, and the difference must be
  listed in verified/cxx/annotated/device-differences.toml with the digest
  of both token sequences. The check fails on an unlisted difference and on
  a listed one that is gone or has another digest.

A sidecar with `@device TARGET` is rendered from the AST of that firmware
  configuration (clang-ast.sh --device: Clang with the firmware's defines,
  include paths and GCC macros), not the host's: its functions are
  compared on TARGET only, Clang's preprocessed tokens in that
  configuration (DIR/clang-TARGET) against the device GCC's, so that what
  was rendered is what the firmware compiles.

What this does not compare: the meaning of the same tokens under another
  ABI (type widths, alignment, char signedness: device_render_check.sh
  compares the ABI facts separately), and the declarations around the
  function (class layouts, constants: the constant checks).

Usage:
  toit run device_render_check.toit -- --repo ROOT --annotated DIR --list-units
      prints the translation units of the rendered functions, one per line;
  toit run device_render_check.toit -- --repo ROOT --annotated DIR \
      --pp host=DIR --pp TARGET=DIR... --table FILE [--report FILE]
      compares (DIR/<unit with / replaced by _>.i: the preprocessed units).
Exit status 1 on a difference that is not listed, a stale entry, or a
  function that cannot be located.
*/

import cli
import crypto.sha256
import fs
import host.file
import system
import .toml

class Token:
  text/string
  offset/int
  ghost/bool
  constructor .text .offset --.ghost=false:

PUNCT3 ::= {"<<=", ">>=", "...", "->*"}
PUNCT2 ::= {"::", "->", "++", "--", "<<", ">>", "<=", ">=", "==", "!=", "&&",
            "||", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", ".*", "##"}

is-ident-start c/int -> bool:
  return ('a' <= c <= 'z') or ('A' <= c <= 'Z') or c == '_'
is-digit c/int -> bool:
  return '0' <= c <= '9'
is-ident-char c/int -> bool:
  return (is-ident-start c) or (is-digit c)

/**
Tokenizes C++ text as cxx_render.toit does (comments and whitespace
  dropped; ghost comments, the annotations, kept with --keep-ghosts).
*/
tokenize text/string --keep-ghosts/bool=false -> List:
  result := []
  n := text.size
  i := 0
  while i < n:
    c := text.at --raw i
    if c == ' ' or c == '\t' or c == '\n' or c == '\r':
      i++
      continue
    if c == '/' and i + 1 < n and (text.at --raw i + 1) == '/':
      end := text.index-of "\n" i
      if end < 0: end = n
      if keep-ghosts and i + 2 < n and (text.at --raw i + 2) == '@':
        result.add (Token text[i..end] i --ghost)
      i = end
      continue
    if c == '/' and i + 1 < n and (text.at --raw i + 1) == '*':
      end := text.index-of "*/" (i + 2)
      if end < 0: end = n - 2
      end += 2
      if keep-ghosts and i + 2 < n and (text.at --raw i + 2) == '@':
        result.add (Token text[i..end] i --ghost)
      i = end
      continue
    start := i
    if is-ident-start c:
      while i < n and (is-ident-char (text.at --raw i)): i++
    else if (is-digit c) or (c == '.' and i + 1 < n and (is-digit (text.at --raw i + 1))):
      i++
      while i < n:
        d := text.at --raw i
        if (is-ident-char d) or d == '.':
          i++
        else if (d == '+' or d == '-') and ((text.at --raw i - 1) == 'e' or (text.at --raw i - 1) == 'E'):
          i++
        else:
          break
    else if c == '"' or c == '\'':
      i++
      while i < n and (text.at --raw i) != c:
        if (text.at --raw i) == '\\': i++
        i++
      i++
    else if i + 3 <= n and PUNCT3.contains text[i..i + 3]:
      i += 3
    else if i + 2 <= n and PUNCT2.contains text[i..i + 2]:
      i += 2
    else:
      i++
    result.add (Token text[start..(min i n)] start)
  return result

// A directive line of a sidecar: an at sign and a letter.
is-directive line/string -> bool:
  return line.size > 1 and (line.at --raw 0) == '@' and (is-ident-start (line.at --raw 1))

class Rendered:
  sidecar/string    // Relative to the annotated directory.
  line/int          // Of the directive.
  path/string       // The source file of the definition (relative to the repository).
  qname/string
  tu/string
  copy/List         // The copy's tokens (strings), annotations dropped.
  device/string?    // `@device TARGET`: rendered from that configuration's AST.
  first/int := 0    // The definition's lines in $path.
  last/int := 0
  constructor .sidecar .line .path .qname .tu .copy .device:
  key -> string: return "$sidecar|$qname|$line"

/** The `@render` sections of the sidecars listed in $list (paths relative to $dir). */
read-sidecars dir/string list/string -> List:
  result := []
  sidecars := []
  ((file.read-contents list).to-string.split "\n").do: | name/string |
    if name != "": sidecars.add name
  sidecars.do: | rel/string |
    lines := (file.read-contents "$dir/$rel").to-string.split "\n"
    device/string? := null
    lines.do: | l/string |
      if l.starts-with "@device ": device = l[8..].trim
    current/List? := null
    body := []
    flush := ::
      if current:
        words := current[0]
        path := words[1]
        qname := words[2]
        tu := path
        words[3..].do: if it.starts-with "tu=": tu = it[3..]
        copy := ((tokenize (body.join "\n") --keep-ghosts).filter: not it.ghost).map: it.text
        result.add (Rendered rel current[1] path qname tu copy device)
      current = null
      body = []
    lines.size.repeat: | index/int |
      line := lines[index]
      if is-directive line:
        flush.call
        words := (line[1..].split " ").filter: it != ""
        if words[0] == "render": current = [words, index + 1]
      else:
        body.add line
    flush.call
  return result

/** Finds $r's copy in its source file and sets its lines. */
locate r/Rendered repo/string sources/Map -> string?:
  source := sources.get r.path --init=: (file.read-contents "$repo/$r.path").to-string
  tokens := tokenize source
  n := r.copy.size
  matches := []
  for i := 0; i + n <= tokens.size; i++:
    if (tokens[i] as Token).text != r.copy[0]: continue
    ok := true
    for j := 1; j < n; j++:
      if (tokens[i + j] as Token).text != r.copy[j]:
        ok = false
        break
    if ok: matches.add i
  if matches.size == 0: return "$r.sidecar:$r.line: the copy of $r.qname is not in $r.path (drift: the matrix's render check says where)"
  // Identical text in several places: the same lines must expand alike
  // everywhere, so the first one stands for all (each is compared below).
  start := (tokens[matches[0]] as Token).offset
  end := (tokens[matches[0] + n - 1] as Token).offset
  r.first = line-of source start
  r.last = line-of source end
  return null

line-of text/string offset/int -> int:
  line := 1
  for i := 0; i < offset and i < text.size; i++:
    if (text.at --raw i) == '\n': line++
  return line

/**
The preprocessed lines of a unit, by source file (normalized relative to
  the repository when inside it) and line: path -> (line -> text).
*/
read-preprocessed path/string repo/string -> Map:
  result := {:}
  current := null
  line := 0
  text := (file.read-contents path).to-string
  (text.split "\n").do: | raw/string |
    if raw.starts-with "# " and raw.size > 2 and (is-digit (raw.at --raw 2)):
      // # LINE "FILE" FLAGS
      space := raw.index-of " " 2
      quote := raw.index-of "\"" 2
      end := raw.index-of "\"" (quote + 1)
      if space > 0 and quote > 0 and end > quote:
        line = int.parse raw[2..space]
        current = normalize raw[quote + 1..end] repo
        continue.do
    if raw.starts-with "#line ":
      continue.do
    if current:
      lines := result.get current --init=: {:}
      if raw.trim != "":
        lines[line] = (lines.get line --if-absent=: "") + " " + raw
      line++
  return result

normalize path/string repo/string -> string:
  p := path
  if not p.starts-with "/": p = "$repo/$p"
  // Resolve `.` and `..`.
  parts := []
  (p.split "/").do: | part/string |
    if part == "" or part == ".": continue.do
    if part == "..":
      if not parts.is-empty: parts.resize (parts.size - 1)
    else:
      parts.add part
  p = "/" + (parts.join "/")
  prefix := repo.ends-with "/" ? repo : "$repo/"
  return p.starts-with prefix ? p[prefix.size..] : p

/** The tokens of lines $first..$last of $path in a preprocessed unit, or null if none. */
tokens-of unit/Map path/string first/int last/int -> List?:
  lines := unit.get path
  if not lines: return null
  pieces := []
  for l := first; l <= last; l++:
    t := lines.get l
    if t: pieces.add t
  if pieces.is-empty: return null
  return canonical ((tokenize (pieces.join "\n")).map: it.text)

/**
The tokens with two differences that do not change what the code means
  removed, so that they do not hide the ones that do:
* a section attribute (`__attribute__((section(...)))`: the device's IRAM
  placement, ESP-IDF's IRAM_ATTR) is dropped: it places the code, the same
  code;
* an integer literal is written as its value and its type class on a
  32-bit target (int, unsigned int, long long, unsigned long long; `long`
  is int's width and conversions there), so that `2147483647` (glibc's
  INT_MAX) and `0x7fffffff` (newlib's) or `0x7fffffffL` (newlib's
  INTPTR_MAX, a long where glibc has an int) read alike, and a literal of
  another value or another class does not.
*/
canonical tokens/List -> List:
  result := []
  i := 0
  while i < tokens.size:
    t := tokens[i]
    if t == "__attribute__" and i + 3 < tokens.size and tokens[i + 1] == "(" and tokens[i + 2] == "(" and tokens[i + 3] == "section":
      depth := 0
      j := i + 1
      while j < tokens.size:
        if tokens[j] == "(": depth++
        else if tokens[j] == ")":
          depth--
          if depth == 0: break
        j++
      i = j + 1
      continue
    result.add (canonical-literal t)
    i++
  return result

/** An integer literal as `VALUE:CLASS` (see $canonical); any other token unchanged. */
canonical-literal t/string -> string:
  if t.size == 0 or not (is-digit (t.at --raw 0)): return t
  if t.contains "." or t.contains "'": return t
  text := t.to-ascii-lower
  hex := text.starts-with "0x"
  if not hex and (text.contains "e"): return t  // A floating literal.
  if text.starts-with "0b": return t
  digits-end := text.size
  while digits-end > 0 and ((text.at --raw digits-end - 1) == 'u' or (text.at --raw digits-end - 1) == 'l'):
    digits-end--
  suffix := text[digits-end..]
  body := hex ? text[2..digits-end] : text[..digits-end]
  radix := hex ? 16 : ((body.size > 1 and body.starts-with "0") ? 8 : 10)
  value := 0  // Modulo 2^64.
  body.do --runes: | c/int |
    d := ('0' <= c <= '9') ? c - '0' : (('a' <= c <= 'f') ? c - 'a' + 10 : 99)
    if d >= radix: return t
    value = value * radix + d
  is-unsigned := suffix.contains "u"
  long-long := suffix.contains "ll"
  fits31 := (value >>> 31) == 0
  fits32 := (value >>> 32) == 0
  fits63 := value >= 0
  cls := ?
  if is-unsigned:
    cls = (not long-long and fits32) ? "u32" : "u64"
  else if radix == 10:
    cls = (not long-long and fits31) ? "i32" : "i64"
  else if not long-long and fits31:
    cls = "i32"
  else if not long-long and fits32:
    cls = "u32"
  else:
    cls = fits63 ? "i64" : "u64"
  return "$(%x value):$cls"

unit-file dir/string tu/string -> string:
  return "$dir/$(tu.replace --all "/" "_").i"

digest host/List? device/List? -> string:
  text := "host\n$((host or ["<absent>"]).join " ")\ndevice\n$((device or ["<absent>"]).join " ")"
  hash := sha256.sha256 text
  out := ""
  8.repeat: out += "$(%02x hash[it])"
  return out

/** The differing middle of two token lists: [host part, device part]. */
middle a/List? b/List? -> List:
  if not a: return ["<the device unit has no line of it>", ""]
  if not b: return ["", "<the device unit has no line of it>"]
  p := 0
  while p < a.size and p < b.size and a[p] == b[p]: p++
  s := 0
  while s < a.size - p and s < b.size - p and a[a.size - 1 - s] == b[b.size - 1 - s]: s++
  clip := :: | l/List |
    t := l.join " "
    t.size > 240 ? t[..240] + " ..." : t
  return [clip.call a[p..a.size - s], clip.call b[p..b.size - s]]

quote text/string -> string:
  return "\"" + ((text.replace --all "\\" "\\\\").replace --all "\"" "\\\"") + "\""

main args:
  command := cli.Command "device_render_check"
      --help="Compares the preprocessed tokens of the rendered functions, host 32-bit and device."
      --options=[
        cli.Option "repo" --required,
        cli.Option "annotated" --required,
        cli.Option "work" --required --help="DIR: DIR/sidecars lists the sidecars (relative to --annotated); DIR/host and DIR/TARGET hold the preprocessed units.",
        cli.Option "facts" --help="DIR: DIR/abi-NAME.txt, the ABI facts (`fact value` lines) of the host and each target; DIR/constants-TARGET.txt, the constant checks that fail on TARGET (`FILE<TAB>MESSAGE` lines).",
        cli.Option "targets" --help="The device targets, comma-separated.",
        cli.Flag "list-units",
        cli.Option "table",
        cli.Option "report",
      ]
      --run=:: run it
  command.run args

run parsed:
  repo := parsed["repo"]
  annotated := parsed["annotated"]
  work := parsed["work"]
  rendered := read-sidecars annotated "$work/sidecars"
  if parsed["list-units"]:
    // The host configuration's units; a `@device` sidecar's as `TARGET UNIT`
    // (preprocessed by Clang in that configuration, compared with that
    // target only).
    units := {}
    rendered.do: | r/Rendered | units.add (r.device ? "$r.device $r.tu" : r.tu)
    units.do: print it
    return
  failures := 0
  sources := {:}
  located := []
  rendered.do: | r/Rendered |
    error := locate r repo sources
    if error:
      print "FAIL  $error"
      failures++
    else:
      located.add r
  // (Few long arguments: the VM refuses to start a program with more than
  // about eight arguments longer than 128 bytes.)
  targets := parsed["targets"] ? ((parsed["targets"].split ",").filter: it != "") : []
  facts-dir := parsed["facts"]
  host-dir := "$work/host"
  pps := {:}
  targets.do: pps[it] = "$work/$it"
  // Listed differences.
  table-entries := {:}   // "sidecar|qname|target" -> entry.
  if parsed["table"] and file.is-file parsed["table"]:
    t := parse-toml (file.read-contents parsed["table"]).to-string
    (t.get "difference" --if-absent=: []).do: | e/Map |
      table-entries["$e["sidecar"]|$e["function"]|$e["target"]"] = e
  seen := {}
  report := []
  same := 0
  differ := 0
  units-cache := {:}
  unit := :: | name/string dir/string tu/string |
    units-cache.get "$name|$tu" --init=: read-preprocessed (unit-file dir tu) repo
  targets.do: | target/string |
    located.do: | r/Rendered |
      // A `@device` sidecar: its own configuration as Clang preprocessed it
      // for the rendering, against the device GCC's, on that target only.
      if r.device and r.device != target: continue.do
      host := r.device
          ? tokens-of (unit.call "clang-$target" "$work/clang-$target" r.tu) r.path r.first r.last
          : tokens-of (unit.call "host" host-dir r.tu) r.path r.first r.last
      if not host:
        print "FAIL  $r.sidecar:$r.line: $r.qname: no line $r.first..$r.last of $r.path in the $(r.device ? "Clang $r.device" : "host") unit $r.tu"
        failures++
        continue.do
      device := tokens-of (unit.call target pps[target] r.tu) r.path r.first r.last
      key := "$r.sidecar|$r.qname|$target"
      if device == host:
        same++
        if table-entries.contains key:
          print "FAIL  stale entry: $r.qname ($r.sidecar, $target) no longer differs on the device: remove it from the table"
          failures++
          seen.add key
        continue.do
      differ++
      d := digest host device
      m := middle host device
      report.add "[[difference]]\nsidecar = $(quote r.sidecar)\nfunction = $(quote r.qname)\ntarget = $(quote target)\nsource = $(quote "$r.path:$r.first-$r.last")\ndigest = $(quote d)\nhost = $(quote m[0])\ndevice = $(quote m[1])\n"
      entry := table-entries.get key
      if not entry:
        print "FAIL  $r.qname ($r.sidecar:$r.line, $r.path:$r.first-$r.last) differs on $target and is not in the table: host `$m[0]`, device `$m[1]` (digest $d)"
        failures++
      else:
        seen.add key
        if entry["digest"] != d:
          print "FAIL  $r.qname ($r.sidecar, $target) differs on the device otherwise than the table says (digest $d, the table has $entry["digest"]): host `$m[0]`, device `$m[1]`"
          failures++
  table-entries.do --keys: | key/string |
    if not seen.contains key:
      parts := key.split "|"
      if targets.contains parts[2]:
        print "FAIL  stale entry: $parts[1] ($parts[0], $parts[2]) is no rendered function (or no longer differs)"
        failures++
  // The ABI facts: each one that differs between the host 32-bit
  // configuration and a target is listed ([[abi]]: target, fact, host,
  // device), and each listed one still differs so.
  abi-files := {:}
  if facts-dir:
    (["host"] + targets).do: abi-files[it] = read-facts "$facts-dir/abi-$(it).txt"
  abi-listed := {:}
  if parsed["table"] and file.is-file parsed["table"]:
    t := parse-toml (file.read-contents parsed["table"]).to-string
    (t.get "abi" --if-absent=: []).do: | e/Map |
      abi-listed["$e["target"]|$e["fact"]"] = e
  abi-differ := 0
  abi-seen := {}
  if abi-files.contains "host":
    host-facts := abi-files["host"]
    targets.do: | target/string |
      facts := abi-files.get target
      if not facts:
        print "FAIL  no ABI facts of $target"
        failures++
        continue.do
      all := host-facts.keys + (facts.keys.filter: not host-facts.contains it)
      all.do: | fact/string |
        h := host-facts.get fact
        d := facts.get fact
        key := "$target|$fact"
        if h == d:
          if abi-listed.contains key:
            print "FAIL  stale ABI entry: $fact is the same on $target and the host: remove it from the table"
            failures++
            abi-seen.add key
          continue.do
        abi-differ++
        report.add "[[abi]]\ntarget = $(quote target)\nfact = $(quote fact)\nhost = $h\ndevice = $d\n"
        e := abi-listed.get key
        abi-seen.add key
        if not e:
          print "FAIL  ABI fact $fact differs on $target (host $h, device $d) and is not in the table"
          failures++
        else if e["host"] != h or e["device"] != d:
          print "FAIL  ABI fact $fact on $target: host $h, device $d; the table says $e["host"], $e["device"]"
          failures++
    abi-listed.do --keys: | key/string |
      if not abi-seen.contains key and targets.contains (key.split "|")[0]:
        print "FAIL  stale ABI entry: $key"
        failures++
  // The constants the proofs used that have another value on a target (a
  // failed static assertion of the renderings' constant checks): listed as
  // [[constant]] (target, file, check), and each listed one still fails.
  constant-listed := {:}
  if parsed["table"] and file.is-file parsed["table"]:
    t := parse-toml (file.read-contents parsed["table"]).to-string
    (t.get "constant" --if-absent=: []).do: | e/Map |
      constant-listed["$e["target"]|$e["file"]|$e["check"]"] = e
  constant-differ := 0
  constant-seen := {}
  (facts-dir ? targets : []).do: | target/string |
    ((file.read-contents "$facts-dir/constants-$(target).txt").to-string.split "\n").do: | line/string |
      tab := line.index-of "\t"
      if tab < 0: continue.do
      key := "$target|$line[..tab]|$line[tab + 1..]"
      constant-differ++
      constant-seen.add key
      report.add "[[constant]]\ntarget = $(quote target)\nfile = $(quote line[..tab])\ncheck = $(quote line[tab + 1..])\n"
      if not constant-listed.contains key:
        print "FAIL  constant check `$line[tab + 1..]` of $line[..tab] fails on $target (the proof used another value) and is not in the table"
        failures++
  constant-listed.do --keys: | key/string |
    parts := key.split "|"
    if not constant-seen.contains key and targets.contains parts[0]:
      print "FAIL  stale constant entry: `$parts[2]` of $parts[1] holds on $parts[0]: remove it from the table"
      failures++
  if parsed["report"]:
    file.write-contents (report.join "\n") --path=parsed["report"]
  functions := {}
  located.do: | r/Rendered | functions.add "$r.path|$r.first"
  print "$(failures == 0 ? "ok  " : "FAIL")  device rendering: $rendered.size rendered functions ($functions.size distinct definitions) on $(targets.join ", "): $same same as the rendered configuration (the host's 32-bit one; a `@device` sidecar's own), $differ different ($table-entries.size listed); ABI facts: $abi-differ different ($abi-listed.size listed); constant checks: $constant-differ failing ($constant-listed.size listed)"
  exit (failures == 0 ? 0 : 1)

/** The facts of a file of `fact value` lines. */
read-facts path/string -> Map:
  result := {:}
  ((file.read-contents path).to-string.split "\n").do: | line/string |
    words := (line.split " ").filter: it != ""
    if words.size == 2: result[words[0]] = int.parse words[1]
  return result
