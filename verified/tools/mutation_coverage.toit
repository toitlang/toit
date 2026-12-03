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
The mutation coverage of the residual C++ matrix
  (verified/cxx/annotated/run.sh; README, "Mutation coverage").

Reads what `run.sh --list` writes (the model-checker jobs with their
  command lines, the mutants' targets, the VeriFast entries and mutants),
  the harnesses and the sidecars, and finds:
* model-checker families (a job name without its configuration) without a
  mutant; a mutant is attributed to the family whose job has the same
  harness, configuration and options (the -I directories aside);
* configuration classes of a family (64: LP64; 32: the hosts' 32-bit
  configuration; device: ILP32-4k, ILP32-abi, ILP32-esp32, FreeRTOS, EC618)
  in which it runs but has no mutant (known no-verdict jobs aside);
* property groups of a harness without a mutant. A group is the prefix of
  an assertion message (`oom_clean: ...`, `ro_kept: ...`, `P3: ...`: an
  identifier, a colon and a blank); the unprefixed messages of a harness
  are one group, `main`, except in a harness declared `fine` in the
  coverage file, where each message is its own group. ESBMC's own checks
  (overflow, bounds, pointers, unwinding) are no group;
* VeriFast renderings without a proof mutant (a mutant of mutant.sh whose
  pattern is not DRIFT, PASS or RENDER:), and, as an inventory, the
  rendered functions with a contract no mutant changes the body or
  contract of, and the top-level ensures conjuncts no killed mutant's
  first error points at (from a run's verdict lines, --verdicts).
Every gap must be listed in the coverage file with a reason; an entry that
  is no longer a gap (or names nothing) fails too.

Usage: toit run verified/tools/mutation_coverage.toit -- --list-dir DIR
  --harness DIR --annotated DIR --coverage FILE [--report FILE]
  [--verdicts FILE] [--evidence FILE] [--drop-mutant NAME]...
  [--drop-vf-mutant NAME]...
  --list-dir: run.sh --list's work directory (listing.tsv, mutants.tsv,
    verifast.tsv).
  --report: the inventory, one line per item (tab-separated).
  --evidence: key=value lines for the matrix's evidence file.
  --drop-mutant, --drop-vf-mutant: ignore a mutant (the self-tests).
Exit status: 0 when every gap is listed and every entry is a gap; 1
  otherwise.
*/

import host.file
import host.directory
import crypto.sha256 show sha256
import encoding.hex

// ---------------------------------------------------------------- inputs

class Job:
  name/string      // NAME/ABI, or NAME/ABI:MODE.
  family/string
  abi/string
  mode/string?
  tier/string
  kind/string
  words/List
  harness/string?
  key/string?      // harness|abi|options without -I.
  config/string    // 64, 32 or device.

  constructor .name .tier .kind command/string:
    words = split-command command
    slash := name.index-of "/"
    family = slash < 0 ? name : name[..slash]
    rest := slash < 0 ? "" : name[slash + 1..]
    colon := rest.index-of ":"
    abi = colon < 0 ? rest : rest[..colon]
    mode = colon < 0 ? null : rest[colon + 1..]
    harness = null
    options := []
    cbmc := false
    if not words.is-empty and (words[0].ends-with "/cbmc"): cbmc = true
    for i := 1; i < words.size; i++:
      w/string := words[i]
      if w.starts-with "../harness/":
        harness = base-name w
      else if w.ends-with ".i" and cbmc:
        harness = base-name w
      else if w.starts-with "-I":
        // A directory of inputs (the sources, a mutant's copy, prepared files).
      else:
        options.add w
    key = harness == null ? null : "$harness|$abi|$(options.join " ")"
    config = config-class words cbmc

  is-mutant -> bool:
    if kind == "mutant": return true
    // The mutant modes of a job with its own verdict (MC_CHECK:
    // process-array-allocation/ABI:MODE; the mode `proof` is the job).
    return mode != null and mode != "proof"

/** The configuration class of a job's command line (run.sh mc_run's record). */
config-class words/List cbmc/bool -> string:
  if cbmc: return "device"  // The EC618's allocator, preprocessed by its GCC.
  bits := 64
  device := false
  words.do: | w/string |
    if w == "--32": bits = 32
    if w == "-DTOIT_HOST_SMALL_PAGES" or w == "-DTOIT_FREERTOS" or w == "-D__FREERTOS__" or w == "-DESP_PLATFORM" or w == "-Wp,-malign-double":
      device = true
  if bits == 64: return "64"
  return device ? "device" : "32"

/** The words of a command line printed with printf %q. */
split-command command/string -> List:
  result := []
  current := []
  escaped := false
  command.size.repeat: | i |
    c := command.at --raw i
    if escaped:
      current.add c
      escaped = false
    else if c == '\\':
      current.add c
      escaped = true
    else if c == ' ':
      if not current.is-empty: result.add (string.from-runes current)
      current = []
    else:
      current.add c
  if not current.is-empty: result.add (string.from-runes current)
  return result

base-name path/string -> string:
  slash := path.index-of --last "/"
  name := slash < 0 ? path : path[slash + 1..]
  dot := name.index-of --last "."
  return dot < 0 ? name : name[..dot]

/** The fields of a line written by run.sh's list_fields (\t and \n escaped). */
fields line/string -> List:
  return (line.split "\t").map: | f/string | unescape f

/** $f with run.sh list_fields' escapes (\\, \t, \n) undone. */
unescape f/string -> string:
  if not f.contains "\\": return f
  out := []
  i := 0
  while i < f.size:
    c := f.at --raw i
    if c == '\\' and i + 1 < f.size:
      d := f.at --raw i + 1
      out.add (d == 'n' ? '\n' : d == 't' ? '\t' : d)
      i += 2
    else:
      out.add c
      i++
  return (ByteArray out.size: out[it]).to-string-non-throwing

read-lines path/string -> List:
  if not file.is-file path: return []
  return ((file.read-contents path).to-string.split "\n").filter: it != ""

// ------------------------------------------------- harness assertion messages

BASE-ASSERTIONS ::= ["CXXV_ASSERT", "__ESBMC_assert", "__CPROVER_assert"]

/** The text of $text with comments replaced by blanks (strings kept). */
strip-comments text/string -> string:
  out := ByteArray text.size
  i := 0
  while i < text.size:
    c := text.at --raw i
    if c == '"' or c == '\'':
      quote := c
      out[i] = c
      i++
      while i < text.size:
        d := text.at --raw i
        out[i] = d
        i++
        if d == '\\' and i < text.size:
          out[i] = text.at --raw i
          i++
        else if d == quote or d == '\n':
          break
    else if c == '/' and i + 1 < text.size and (text.at --raw i + 1) == '/':
      while i < text.size and (text.at --raw i) != '\n':
        out[i] = ' '
        i++
    else if c == '/' and i + 1 < text.size and (text.at --raw i + 1) == '*':
      while i < text.size and not (i + 1 < text.size and (text.at --raw i) == '*' and (text.at --raw i + 1) == '/'):
        out[i] = (text.at --raw i) == '\n' ? '\n' : ' '
        i++
      if i < text.size:
        out[i] = ' '
        out[i + 1] = ' '
        i += 2
    else:
      out[i] = c
      i++
  return out.to-string-non-throwing

is-ident-char c/int -> bool:
  return c == '_' or ('a' <= c and c <= 'z') or ('A' <= c and c <= 'Z') or ('0' <= c and c <= '9')

/**
The top-level arguments of the call whose opening parenthesis is at $open
  in $text, and the index after its closing one: [args, end].
*/
call-args text/string open/int -> List:
  args := []
  depth := 0
  start := open + 1
  i := open
  while i < text.size:
    c := text.at --raw i
    if c == '"' or c == '\'':
      quote := c
      i++
      while i < text.size:
        d := text.at --raw i
        i++
        if d == '\\': i++
        else if d == quote: break
      continue
    if c == '(' or c == '[' or c == '{':
      depth++
    else if c == ')' or c == ']' or c == '}':
      depth--
      if depth == 0:
        args.add text[start..i]
        return [args, i + 1]
    else if c == ',' and depth == 1:
      args.add text[start..i]
      start = i + 1
    i++
  return [args, text.size]

/** The string literals of $text, concatenated, or null when it has none. */
literals text/string -> string?:
  parts := []
  i := 0
  found := false
  while i < text.size:
    c := text.at --raw i
    if c == '"':
      found = true
      i++
      while i < text.size:
        d := text.at --raw i
        if d == '\\' and i + 1 < text.size:
          e := text.at --raw i + 1
          parts.add (e == 'n' ? '\n' : e)
          i += 2
        else if d == '"':
          i++
          break
        else:
          parts.add d
          i++
    else:
      i++
  return found ? string.from-runes parts : null

/** The words of $text that are identifiers outside string literals. */
idents text/string -> Set:
  result := {}
  i := 0
  while i < text.size:
    c := text.at --raw i
    if c == '"':
      i++
      while i < text.size and (text.at --raw i) != '"':
        if (text.at --raw i) == '\\': i++
        i++
      i++
    else if is-ident-char c and not ('0' <= c and c <= '9'):
      s := i
      while i < text.size and is-ident-char (text.at --raw i): i++
      result.add text[s..i]
    else:
      i++
  return result

class Harness:
  name/string
  files/List := []
  messages/Set := {}   // Static assertion messages.
  own/Set := {}        // Those of the harness file itself (not of a header).
  dynamic/int := 0     // Assertion sites without a literal message.

  constructor .name:

/**
Reads harness $name of directory $dir (NAME.cc or NAME.c) and the headers
  of $dir it includes, transitively; finds the assertion messages.
*/
read-harness dir/string name/string -> Harness:
  h := Harness name
  first := file.is-file "$dir/$(name).cc" ? "$(name).cc" : "$(name).c"
  todo := [first]
  seen := {}
  texts := []
  while not todo.is-empty:
    f := todo.remove-last
    if seen.contains f or not file.is-file "$dir/$f": continue
    seen.add f
    h.files.add f
    text := (strip-comments (file.read-contents "$dir/$f").to-string).replace --all "\\\n" " "
    texts.add text
    (text.split "\n").do: | line/string |
      t := line.trim
      if t.starts-with "#include \"":
        inc := t[10..]
        q := inc.index-of "\""
        if q > 0: todo.add inc[..q]
  // Derived assertion macros: `#define NAME(P...) BASE(cond, "prefix" P)`.
  macros := {:}  // NAME -> prefix.
  texts.do: | text/string |
    (text.split "\n").do: | line/string |
      t := line.trim
      if t.starts-with "#define ":
        body := t[8..]
        open := body.index-of "("
        if open > 0 and (idents body[..open]).size == 1:
          macro := body[..open]
          params := body[open + 1..body.index-of ")"]
          BASE-ASSERTIONS.do: | base |
            at := body.index-of "$base("
            if at > 0:
              args := (call-args body (at + base.size))[0]
              last/string := args.is-empty ? "" : args.last
              lit := literals last
              // The message ends with a parameter: a prefix.
              param-names := idents params
              if lit != null and not ((idents last).filter: param-names.contains it).is-empty:
                macros[macro] = lit
  all-names := BASE-ASSERTIONS + macros.keys
  texts.size.repeat: | k |
    text/string := texts[k]
    all-names.do: | macro/string |
      from := 0
      while true:
        at := text.index-of "$macro(" from
        if at < 0: break
        from = at + 1
        if at > 0 and is-ident-char (text.at --raw at - 1): continue
        // Not the definition itself.
        line-start := (text.index-of --last "\n" 0 at) + 1
        if text[line-start..at].trim.starts-with "#define": continue
        args := (call-args text (at + macro.size))[0]
        if args.is-empty: continue
        last/string := args.last
        lit := literals last
        prefix := macros.get macro --if-absent=: ""
        if lit == null or (idents last).size > 0:
          h.dynamic++
        else:
          h.messages.add "$prefix$lit"
          if k == 0: h.own.add "$prefix$lit"
  return h

PREFIX-CHARS_ ::= "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_"

/** The group prefix of $message (`oom_clean`, `P3`), or null. */
message-prefix message/string -> string?:
  colon := message.index-of ": "
  if colon <= 0: return null
  head := message[..colon]
  first := head.at --raw 0
  if not (('a' <= first and first <= 'z') or ('A' <= first and first <= 'Z')): return null
  head.size.repeat: if not is-ident-char (head.at --raw it): return null
  return head

BUILTIN-MARKERS ::= [
  "arithmetic overflow", "dereference failure", "array bounds violated",
  "division by zero", "unwinding assertion", "floating-point", "NaN",
  "memory leak", "Same object violation", "invalid pointer", "pointer arithmetic",
  "Operand of free", "dereferenced", "Invalid pointer", "unwinding",
]

is-builtin property/string -> bool:
  BUILTIN-MARKERS.do: if property.contains it: return true
  return false

group-of message/string fine/bool -> string:
  prefix := message-prefix message
  if prefix: return prefix
  return fine ? message : "main"

// --------------------------------------------------------- coverage file

class Entry:
  kind/string
  subject/string
  item/string?
  reason/string
  line/int
  used := false
  constructor .kind .subject .item .reason .line:

/** Splits $text into words; a word in double quotes may contain blanks. */
quoted-words text/string -> List:
  result := []
  i := 0
  while i < text.size:
    c := text.at --raw i
    if c == ' ' or c == '\t':
      i++
    else if c == '"':
      e := text.index-of "\"" (i + 1)
      if e < 0: e = text.size
      result.add text[i + 1..e]
      i = e + 1
    else:
      e := i
      while e < text.size and (text.at --raw e) != ' ' and (text.at --raw e) != '\t': e++
      result.add text[i..e]
      i = e
  return result

/**
The coverage file: `fine HARNESS REASON`, `family FAMILY REASON`,
  `config FAMILY CLASS REASON`, `group HARNESS GROUP REASON` (GROUP in double
  quotes when it has blanks), `rendering FILE REASON`.
*/
read-coverage path/string problems/List -> List:
  entries := []
  lines := (file.read-contents path).to-string.split "\n"
  lines.size.repeat: | n |
    line/string := lines[n].trim
    if line == "" or line.starts-with "#": continue.repeat
    w := quoted-words line
    kind := w[0]
    arity := (kind == "config" or kind == "group") ? 3 : 2
    if not ["fine", "family", "config", "group", "rendering"].contains kind or w.size <= arity:
      problems.add "$path:$(n + 1): not an entry with a reason: $line"
      continue.repeat
    item := arity == 3 ? w[2] : null
    entries.add (Entry kind w[1] item (w[arity..].join " ") (n + 1))
  return entries

// -------------------------------------------------------------- VeriFast

class Function:
  sidecar/string
  name/string
  contract-only/bool
  text/string          // As in the sidecar (annotations included).
  code/string          // Normalized, annotations removed.
  full/string          // Normalized, annotations kept.
  ensures/List         // Top-level conjuncts of its ensures clause.
  targeted := false
  constructor .sidecar .name .contract-only .text .code .full .ensures:

normalize-ws s/string -> string:
  out := []
  space := false
  s.size.repeat: | i |
    c := s.at --raw i
    if c == ' ' or c == '\n' or c == '\t' or c == '\r':
      space = true
    else:
      if space and not out.is-empty: out.add ' '
      space = false
      out.add c
  return string.from-runes out

/** $text without its VeriFast annotations (`//@ ...`, `/*@ ... @*/`). */
strip-annotations text/string -> string:
  result := text
  while true:
    a := result.index-of "/*@"
    if a < 0: break
    b := result.index-of "@*/" a
    if b < 0: break
    result = result[..a] + " " + result[b + 3..]
  return ((result.split "\n").map: | l/string |
    c := l.index-of "//@"
    c >= 0 ? l[..c] : l).join "\n"

/** The annotation text of $text (the contents of its annotations, in order). */
annotations text/string -> string:
  out := []
  i := 0
  while i < text.size:
    a := text.index-of "/*@" i
    b := text.index-of "//@" i
    if a < 0 and b < 0: break
    if a >= 0 and (b < 0 or a < b):
      e := text.index-of "@*/" a
      if e < 0: e = text.size
      out.add text[a + 3..e]
      i = e + 3
    else:
      e := text.index-of "\n" b
      if e < 0: e = text.size
      out.add text[b + 3..e]
      i = e
  return out.join "\n"

split-top text/string sep/string -> List:
  result := []
  depth := 0
  start := 0
  i := 0
  while i < text.size:
    c := text.at --raw i
    if c == '(' or c == '[' or c == '{': depth++
    if c == ')' or c == ']' or c == '}': depth--
    if depth == 0 and text[i..].starts-with sep:
      result.add text[start..i]
      i += sep.size
      start = i
      continue
    i++
  result.add text[start..]
  return (result.map: normalize-ws it).filter: it != ""

/** The top-level conjuncts of the first ensures clause of annotation text $a. */
ensures-conjuncts a/string -> List:
  k := -1
  from := 0
  while true:
    k = a.index-of "ensures" from
    if k < 0: return []
    if (k == 0 or not is-ident-char (a.at --raw k - 1)) and (k + 7 >= a.size or not is-ident-char (a.at --raw k + 7)): break
    from = k + 1
  depth := 0
  e := k + 7
  while e < a.size:
    c := a.at --raw e
    if c == '(' or c == '[' or c == '{': depth++
    if c == ')' or c == ']' or c == '}': depth--
    if c == ';' and depth == 0: break
    e++
  conjuncts := split-top a[k + 7..e] "&*&"
  if conjuncts.size == 1 and conjuncts[0] == "true": return []
  return conjuncts

read-sidecar path/string sidecar/string -> List:
  result := []
  if not file.is-file path: return result
  lines := (file.read-contents path).to-string.split "\n"
  current := null
  body := []
  flush := :
    if current:
      text := body.join "\n"
      words := current
      only := (words.filter: it == "trusted" or (it.starts-with "checked-by=")).size > 0
      // The contract: the annotations before the body's first brace.
      contract := annotations text
      // The function's own contract is the first ensures in its text.
      result.add (Function sidecar words[2] only text (normalize-ws (strip-annotations text)) (normalize-ws text) (ensures-conjuncts contract))
  lines.do: | line/string |
    if line.starts-with "@":
      flush.call
      current = null
      body = []
      if line.starts-with "@render ":
        w := (line.split " ").filter: it != ""
        if w.size >= 3: current = w
    else if current:
      body.add line
  flush.call
  return result

class VfMutant:
  name/string
  sidecar/string
  source/string
  pattern/string
  device/bool
  pairs/List
  constructor .name .sidecar .source .pattern .device .pairs:

  is-proof -> bool:
    return pattern != "DRIFT" and pattern != "PASS" and not pattern.starts-with "RENDER:"

/** Marks the functions of $functions (one sidecar) that mutant $m changes. */
locate m/VfMutant functions/List -> bool:
  located := false
  for i := 0; i < m.pairs.size; i += 2:
    from/string := m.pairs[i]
    in-sidecar := false
    if from.starts-with "SIDECAR::":
      from = from[9..]
      in-sidecar = true
    else if from.starts-with "SOURCE::":
      from = from[8..]
    anchor := null
    at := from.index-of "@@"
    if at >= 0:
      anchor = normalize-ws (strip-annotations from[..at])
      from = from[at + 2..]
    from = from.replace --all "\\n" "\n"
    needle := normalize-ws (in-sidecar ? from : (strip-annotations from))
    if needle == "": needle = normalize-ws from
    functions.do: | f/Function |
      hay := in-sidecar ? f.full : f.code
      if (anchor == null or f.code.contains anchor or f.full.contains anchor) and (hay.contains needle or f.full.contains needle):
        f.targeted = true
        located = true
  return located

// ------------------------------------------------------------------ main

main args:
  list-dir := null
  harness-dir := null
  annotated-dir := null
  coverage-path := null
  report-path := null
  verdicts-path := null
  evidence-path := null
  drop := {}
  drop-vf := {}
  ledgers := []
  i := 0
  while i < args.size:
    a := args[i]
    v := i + 1 < args.size ? args[i + 1] : ""
    if a == "--list-dir": list-dir = v
    else if a == "--harness": harness-dir = v
    else if a == "--annotated": annotated-dir = v
    else if a == "--coverage": coverage-path = v
    else if a == "--report": report-path = v
    else if a == "--verdicts": verdicts-path = v
    else if a == "--evidence": evidence-path = v
    else if a == "--drop-mutant": drop.add v
    else if a == "--drop-vf-mutant": drop-vf.add v
    else if a == "--ledger": ledgers.add v
    else:
      print "usage: mutation_coverage.toit --list-dir DIR --harness DIR --annotated DIR --coverage FILE [...]"
      exit 2
    i += 2
  if not list-dir or not harness-dir or not annotated-dir or not coverage-path:
    print "usage: mutation_coverage.toit --list-dir DIR --harness DIR --annotated DIR --coverage FILE [...]"
    exit 2

  problems := []
  entries := read-coverage coverage-path problems
  entry-of := : | kind/string subject/string item |
    found := null
    entries.do: | e/Entry |
      if e.kind == kind and e.subject == subject and e.item == item: found = e
    found
  fine := {}
  entries.do: | e/Entry | if e.kind == "fine": fine.add e.subject

  // The model-checker jobs.
  jobs := []
  (read-lines "$list-dir/listing.tsv").do: | line/string |
    f := line.split "\t"
    if f.size >= 4: jobs.add (Job f[0] f[1] f[2] f[3])
  mc-targets := {:}  // NAME/ABI -> [harness, file, property, from, to].
  (read-lines "$list-dir/mutants.tsv").do: | line/string |
    f := fields line
    if f.size >= 6: mc-targets[f[0]] = f[1..]

  families := {:}     // FAMILY -> list of its jobs.
  by-key := {:}       // key -> the families with a job of that key.
  harness-families := {:}
  jobs.do: | j/Job |
    if j.kind == "job" and not j.is-mutant:
      (families.get j.family --init=: []).add j
      if j.key: (by-key.get j.key --init=: {}).add j.family
      if j.harness: (harness-families.get j.harness --init=: {}).add j.family
  harnesses := {:}
  harness-families.keys.do: | h | harnesses[h] = read-harness harness-dir h
  if fine.size > 0:
    fine.do: | h |
      if not harnesses.contains h:
        e := entry-of.call "fine" h null
        problems.add "coverage line $e.line: `fine $h`: no model-checker job uses harness $h"
      else:
        (entry-of.call "fine" h null).used = true

  // The mutants, attributed to families.
  family-mutants := {:}   // FAMILY -> list of [name, config, group].
  harness-guarded := {:}  // HARNESS -> GROUP -> list of mutant names.
  unattributed := []
  n-mutant-lines := 0
  jobs.do: | j/Job |
    if not j.is-mutant: continue.do
    base := j.name[..j.name.index-of "/"]
    if drop.contains base or drop.contains j.name: continue.do
    n-mutant-lines++
    family := null
    if j.mode != null:
      family = j.family
    else if j.key and by-key.contains j.key:
      family = pick-family (by-key[j.key]) base
    else if j.harness:
      // Options other than the family's (a mutant switch, a check the
      // mutant does without): the family of the same harness and
      // configuration whose defines (-D) are the mutant's, else a subset of
      // them, with the fewest other differences.
      mine := option-set j
      my-defines := mine.filter: it.starts-with "-D"
      best := null
      best-rank := -1
      tie := false
      jobs.do: | k/Job |
        if k.kind == "job" and not k.is-mutant and k.harness == j.harness and k.abi == j.abi:
          theirs := option-set k
          their-defines := theirs.filter: it.starts-with "-D"
          if (their-defines.filter: not my-defines.contains it).is-empty:
            extra := (my-defines.filter: not their-defines.contains it).size
            diff := (mine.filter: not theirs.contains it).size + (theirs.filter: not mine.contains it).size
            rank := extra * 1000 + diff
            if best-rank < 0 or rank < best-rank:
              best = k.family
              best-rank = rank
              tie = false
            else if rank == best-rank and k.family != best:
              tie = true
      if best and not tie: family = best
    if not family:
      unattributed.add j.name
      continue.do
    target := mc-targets.get j.name
    property := target ? target[2] : (j.mode != null ? "mode:$j.mode" : "?")
    h := j.harness
    harness/Harness? := h ? harnesses.get h : null
    group := null
    if j.mode != null:
      group = "main"
    else if is-builtin property and not (harness and harness.messages.contains property):
      group = "builtin"
    else:
      group = group-of property (h != null and fine.contains h)
    (family-mutants.get family --init=: []).add [base, j.config, group, property]
    if h: ((harness-guarded.get h --init=: {:}).get group --init=: {}).add base

  unattributed.do: problems.add "mutant $it matches no model-checker job (harness, configuration and options other than -I)"

  // The ledgers (run.sh mutant_record; the committed mutant-ledger.tsv):
  // every model-checker mutant with a target record needs a killed run of
  // its current text (mutant-hash). Lines NAME/ABI TIER HASH DATE RESULT.
  ledger := {:}  // NAME/ABI -> list of [tier, hash, date, result].
  ledgers.do: | path/string |
    (read-lines path).do: | line/string |
      f := line.split "\t"
      if f.size >= 5: (ledger.get f[0] --init=: []).add f[1..5]
  mutant-lines := []
  n-ledger-current := 0
  n-ledger-missing := 0
  if not ledgers.is-empty:
    jobs.do: | j/Job |
      if not j.is-mutant or j.mode != null: continue.do
      base := j.name[..j.name.index-of "/"]
      if drop.contains base or drop.contains j.name: continue.do
      target := mc-targets.get j.name
      if not target: continue.do
      options := target.size >= 6 ? target[5] : ""
      current := mutant-hash harness-dir target[0] target[2] target[3] target[4] options
      records := ledger.get j.name --if-absent=: []
      killed := records.filter: it[1] == current and it[3] == "killed"
      last := null
      records.do: if last == null or it[2] > last[2]: last = it
      state := last == null ? "never" : (last[1] == current ? "current" : "stale")
      mutant-lines.add "mutation_mutant $j.name tier=$j.tier last=$(last ? last[2] : "never") result=$(last ? last[3] : "none") hash=$state"
      if killed.is-empty:
        n-ledger-missing++
        how := j.tier == "fast" ? "" : " --$(j.tier == "slow" ? "slow" : "slow-mutants")"
        problems.add "mutant $j.name ($j.tier tier) has no recorded killed run of its current text (hash $current; last: $(last ? "$last[3] $last[2] $state" : "none")): run.sh$how $base, then mutation-check.sh --record"
      else:
        n-ledger-current++

  // Families, configurations, groups.
  report := []
  evidence := []
  n-families := 0
  n-families-guarded := 0
  n-groups := 0
  n-groups-guarded := 0
  n-messages := 0
  n-messages-guarded := 0
  n-config-gaps := 0
  families-sorted := families.keys.sort
  harness-groups := {:}   // HARNESS -> set of declared groups.
  harnesses.do: | name/string h/Harness |
    groups := {}
    h.messages.do: | m | groups.add (group-of m (fine.contains name))
    harness-groups[name] = groups
  families-sorted.do: | family/string |
    fam-jobs/List := families[family]
    n-families++
    mutants := family-mutants.get family --if-absent=: []
    configs := {}
    harness-name := null
    fam-jobs.do: | j/Job |
      if j.tier != "known-noverdict": configs.add j.config
      if j.harness: harness-name = j.harness
    mutant-configs := {}
    mutants.do: mutant-configs.add it[1]
    names := {}
    mutants.do: names.add it[0]
    if mutants.is-empty:
      e := entry-of.call "family" family null
      if e:
        e.used = true
      else:
        problems.add "family $family has no mutant (add one, or a `family` line with the reason to the coverage file)"
    else:
      n-families-guarded++
      e := entry-of.call "family" family null
      if e: problems.add "coverage line $e.line: family $family has mutants now ($(names.to-list.join ", ")): remove the entry"
      ["64", "32", "device"].do: | c |
        if configs.contains c and not mutant-configs.contains c:
          n-config-gaps++
          ce := entry-of.call "config" family c
          if ce: ce.used = true
          else: problems.add "family $family runs in configuration class $c but no mutant does (add one, or a `config $family $c` line with the reason)"
    // Its harness's groups and how many are guarded (by a mutant of any
    // family of the harness).
    groups := {}
    guarded := {:}
    if harness-name:
      groups = harness-groups.get harness-name --if-absent=: {}
      guarded = harness-guarded.get harness-name --if-absent=: {:}
    g-guarded := (groups.filter: guarded.contains it).size
    abis := (fam-jobs.map: | j/Job | j.abi + (j.tier == "fast" ? "" : "($j.tier)")).join ","
    evidence.add "mutation_family $family harness=$harness-name groups=$groups.size guarded=$g-guarded mutants=$names.size configs=$((configs.to-list.sort).join ",") mutant_configs=$((mutant-configs.to-list.sort).join ",")"
    report.add "family\t$family\t$harness-name\t$abis\t$(names.to-list.sort.join ",")\t$((mutant-configs.to-list.sort).join ",")"

  harnesses.keys.sort.do: | name/string |
    h/Harness := harnesses[name]
    groups/Set := harness-groups[name]
    guarded := harness-guarded.get name --if-absent=: {:}
    n-messages += h.messages.size
    h.messages.do: | m |
      g := group-of m (fine.contains name)
      if guarded.contains g: n-messages-guarded++
    groups.to-list.sort.do: | g/string |
      n-groups++
      names := guarded.get g --if-absent=: {}
      // A group stated only by a shared header of the harness directory
      // (heap_quota.h, device_esp32.h): guarded where a mutant of another
      // harness that includes the header targets it (one statement, one
      // mutant).
      fine-here := fine.contains name
      group-messages := h.messages.filter: (group-of it fine-here) == g
      if names.is-empty and not group-messages.is-empty and (group-messages.filter: h.own.contains it).is-empty:
        via := {}
        harnesses.do: | other-name/string other/Harness |
          if other-name != name and (group-messages.filter: not other.messages.contains it).is-empty:
            ((harness-guarded.get other-name --if-absent=: {:}).get g --if-absent=: {}).do: via.add it
        if not via.is-empty: names = via
      if not names.is-empty:
        n-groups-guarded++
        e := entry-of.call "group" name g
        if e: problems.add "coverage line $e.line: group \"$g\" of $name has mutants now ($(names.to-list.join ", ")): remove the entry"
        report.add "group\t$name\t$g\tguarded\t$(names.to-list.sort.join ",")"
      else:
        e := entry-of.call "group" name g
        if e:
          e.used = true
          report.add "group\t$name\t$g\tlisted\t$e.reason"
        else:
          problems.add "property group \"$g\" of harness $name has no mutant (add one, or a `group $name \"$g\"` line with the reason)"
          report.add "group\t$name\t$g\tunguarded\t"
    // Groups targeted by mutants that the harness does not declare
    // statically (a message built at run time): reported only.
    guarded.keys.do: | g |
      if g != "builtin" and not groups.contains g:
        report.add "group\t$name\t$g\tundeclared\t$(guarded[g].to-list.sort.join ",")"

  // VeriFast.
  renderings := {:}   // FILE -> sidecar path (relative), or "".
  vf-mutants := []
  (read-lines "$list-dir/verifast.tsv").do: | line/string |
    f := fields line
    if f[0] == "entry" and f.size >= 5 and f[3] == "pass":
      file-name := f[4]
      sidecar := file-name.ends-with ".gen.c" ? file-name[..file-name.size - 6] + ".render" : ""
      renderings[file-name] = sidecar
    else if f[0] == "mutant" and f.size >= 7:
      if not drop-vf.contains f[1]:
        vf-mutants.add (VfMutant f[1] f[2] f[3] f[4] (f[5] == "1") f[6..])
  sidecar-functions := {:}
  renderings.do: | file-name sidecar |
    if sidecar != "": sidecar-functions[sidecar] = read-sidecar "$annotated-dir/$sidecar" sidecar
  rendering-mutants := {:}
  unlocated := []
  vf-mutants.do: | m/VfMutant |
    file-name := m.sidecar.ends-with ".render" ? m.sidecar[..m.sidecar.size - 7] + ".gen.c" : m.sidecar
    if not renderings.contains file-name:
      problems.add "mutant $m.name: its sidecar $m.sidecar is no rendering of a `pass` entry"
      continue.do
    if not m.is-proof: continue.do
    (rendering-mutants.get file-name --init=: []).add m.name
    functions := sidecar-functions.get m.sidecar --if-absent=: []
    if not functions.is-empty and not (locate m functions): unlocated.add m.name

  // The conjuncts the killed mutants' first errors point at (LP64 lines
  // of a run: `ok NAME/LP64 fail: FILE(LINE,C1-C2): error: ...`).
  conjunct-hits := {:}  // FILE -> list of [line, col].
  if verdicts-path:
    proof-names := {}
    vf-mutants.do: | m/VfMutant | if m.is-proof: proof-names.add m.name
    (read-lines verdicts-path).do: | line/string |
      if not line.starts-with "ok ": continue.do
      w := (line.split " ").filter: it != ""
      if w.size < 4 or w[2] != "fail:": continue.do
      if not w[1].ends-with "/LP64": continue.do
      if not proof-names.contains w[1][..w[1].size - 5]: continue.do
      loc/string := w[3]
      p := loc.index-of "("
      c := loc.index-of ","
      d := loc.index-of "-" c
      q := loc.index-of ")"
      if p < 0 or c < 0 or q < 0: continue.do
      file-name := loc[..p]
      line-no := int.parse loc[p + 1..c] --if-error=: -1
      col := int.parse loc[c + 1..(d > 0 and d < q ? d : q)] --if-error=: -1
      if line-no > 0 and col > 0: (conjunct-hits.get file-name --init=: []).add [line-no, col]

  n-renderings := 0
  n-renderings-guarded := 0
  n-functions := 0
  n-functions-targeted := 0
  n-conjuncts := 0
  n-conjuncts-hit := 0
  n-renderings-untargeted-conjuncts := 0
  renderings.keys.sort.do: | file-name/string |
    n-renderings++
    names := rendering-mutants.get file-name --if-absent=: []
    e := entry-of.call "rendering" file-name null
    if names.is-empty:
      if e: e.used = true
      else: problems.add "rendering $file-name has no proof mutant (add one, or a `rendering $file-name` line with the reason)"
    else:
      n-renderings-guarded++
      if e: problems.add "coverage line $e.line: rendering $file-name has mutants now: remove the entry"
    sidecar := renderings[file-name]
    functions := sidecar-functions.get sidecar --if-absent=: []
    proved := functions.filter: | f/Function | not f.contract-only and not f.ensures.is-empty
    targeted := proved.filter: | f/Function | f.targeted
    n-functions += proved.size
    n-functions-targeted += targeted.size
    hits := conjunct-hits.get file-name --if-absent=: []
    spans := hits.is-empty ? [] : (ensures-spans "$annotated-dir/$file-name")
    hit-conjuncts := {}
    hits.do: | h |
      spans.do: | s |
        after-start := h[0] > s[1] or (h[0] == s[1] and h[1] >= s[2])
        before-end := h[0] < s[3] or (h[0] == s[3] and h[1] <= s[4])
        if after-start and before-end: hit-conjuncts.add s[0]
    n-conjuncts += spans.size
    n-conjuncts-hit += hit-conjuncts.size
    untargeted-conjuncts := spans.size - hit-conjuncts.size
    if untargeted-conjuncts > 0: n-renderings-untargeted-conjuncts++
    report.add "rendering\t$file-name\tmutants=$names.size\tfunctions=$proved.size\ttargeted=$targeted.size\tconjuncts=$spans.size\thit=$hit-conjuncts.size\tmutant_names=$(names.join ",")\tuntargeted_functions=$(((proved.filter: | f/Function | not f.targeted).map: | f/Function | f.name).join ",")"
  unlocated.do: report.add "vf-mutant-unlocated\t$it"

  entries.do: | e/Entry |
    if not e.used and not (problems.any: it.starts-with "coverage line $e.line:"):
      problems.add "coverage line $e.line: `$e.kind $e.subject$(e.item ? " $e.item" : "")` is no gap (stale entry)"

  evidence-head := [
    "mutation_families=$n-families",
    "mutation_families_with_mutants=$n-families-guarded",
    "mutation_config_gaps_listed=$n-config-gaps",
    "mutation_groups=$n-groups",
    "mutation_groups_guarded=$n-groups-guarded",
    "mutation_messages=$n-messages",
    "mutation_messages_in_guarded_groups=$n-messages-guarded",
    "mutation_mc_mutant_lines=$n-mutant-lines",
    "mutation_renderings=$n-renderings",
    "mutation_renderings_with_mutants=$n-renderings-guarded",
    "mutation_functions_with_contract=$n-functions",
    "mutation_functions_targeted=$n-functions-targeted",
    "mutation_conjuncts=$(verdicts-path ? n-conjuncts : "not measured")",
    "mutation_conjuncts_hit=$(verdicts-path ? n-conjuncts-hit : "not measured")",
    "mutation_mc_mutants_killed_current=$(ledgers.is-empty ? "not checked" : n-ledger-current)",
    "mutation_mc_mutants_without_current_kill=$(ledgers.is-empty ? "not checked" : n-ledger-missing)",
    "mutation_coverage_problems=$problems.size",
  ]
  if report-path:
    file.write-contents --path=report-path ((report.join "\n") + "\n")
  if evidence-path:
    file.write-contents --path=evidence-path (((evidence-head + evidence + mutant-lines).join "\n") + "\n")
  problems.do: print "FAIL  mutation-coverage: $it"
  summary := "$n-families-guarded of $n-families families with mutants, $n-groups-guarded of $n-groups property groups guarded ($(n-groups - n-groups-guarded) listed), $n-renderings-guarded of $n-renderings renderings, $n-functions-targeted of $n-functions contracts targeted"
  if problems.is-empty:
    print "ok    mutation-coverage: $summary"
  else:
    print "FAIL  mutation-coverage: $problems.size problems; $summary"
  exit (problems.is-empty ? 0 : 1)

/**
The hash of a model-checker mutant's current text, as run.sh's mutant_hash
  computes it: harness $harness of $dir and the files of $dir it includes
  (`#include "F"` lines, transitively; each as its name, a newline and its
  bytes, in name order), then $property, $from, $to and $options, each
  followed by a newline; the first 16 hex digits of the SHA-256.
*/
mutant-hash dir/string harness/string property/string from/string to/string options/string -> string:
  first := file.is-file "$dir/$(harness).cc" ? "$(harness).cc" : "$(harness).c"
  seen := {}
  todo := [first]
  while not todo.is-empty:
    f := todo.remove-last
    if seen.contains f or not file.is-file "$dir/$f": continue
    seen.add f
    ((file.read-contents "$dir/$f").to-string-non-throwing.split "\n").do: | line/string |
      t := line.trim
      if t.starts-with "#include \"":
        rest := t[10..]
        q := rest.index-of "\""
        if q >= 0: todo.add rest[..q]
  data := #[]
  seen.to-list.sort.do: | f/string |
    data += "$f\n".to-byte-array
    data += file.read-contents "$dir/$f"
  data += "$property\n$from\n$to\n$options\n".to-byte-array
  return (hex.encode (sha256 data))[..16]

/**
The family of mutant $base among the $candidates whose jobs have its key (a
  cpp_variant family shares the key of the family it varies): the longest
  family name that $base starts with (and a dash), else the shortest name.
*/
pick-family candidates/Set base/string -> string:
  best := null
  candidates.do: | f/string |
    if base.starts-with "$f-" and (best == null or f.size > best.size): best = f
  if best: return best
  candidates.do: | f/string |
    if best == null or f.size < best.size or (f.size == best.size and f < best): best = f
  return best

/** The options of job $j (its key's: the words other than -I, the harness, the tool). */
option-set j/Job -> Set:
  result := {}
  ((j.key.split "|")[2].split " ").do: if it != "": result.add it
  return result

/**
The top-level ensures conjuncts of the rendering $path: a list of
  [id, first-line, first-col, last-line, last-col] (1-based).
*/
ensures-spans path/string -> List:
  if not file.is-file path: return []
  lines := (file.read-contents path).to-string.split "\n"
  result := []
  n := 0
  while n < lines.size:
    line/string := lines[n]
    k := line.index-of "ensures "
    trimmed := line.trim
    if k >= 0 and (trimmed.starts-with "//@ ensures" or trimmed.starts-with "/*@ ensures" or trimmed.starts-with "ensures "):
      // Walk from after `ensures` to the `;` at depth 0, splitting at &*&.
      depth := 0
      l := n
      c := k + 8
      start-l := l
      start-c := c
      done := false
      while l < lines.size and not done:
        text/string := lines[l]
        while c < text.size:
          ch := text.at --raw c
          if ch == '(' or ch == '[' or ch == '{': depth++
          else if ch == ')' or ch == ']' or ch == '}': depth--
          if depth == 0 and ch == ';':
            result.add ["$path:$start-l:$start-c", start-l + 1, start-c + 1, l + 1, c]
            done = true
            break
          if depth == 0 and text[c..].starts-with "&*&":
            result.add ["$path:$start-l:$start-c", start-l + 1, start-c + 1, l + 1, c]
            c += 3
            start-l = l
            start-c = c
            continue
          c++
        if not done:
          l++
          c = 0
      n = l + 1
    else:
      n++
  return result
