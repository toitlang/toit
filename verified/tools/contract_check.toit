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
Checks verified/CONTRACTS.toml against both of its renderings: the
  requires/ensures clauses of each Verus external_body function (in order,
  whitespace aside) and the requires/ensures conjuncts of the VeriFast
  contract of the C++ function in its generated rendering. Reports the
  clauses one side lacks ("MISSING": known disagreements) without failing.
  The Verus clauses that wait for a reviewed text change are listed in
  verified/CONTRACTS-PENDING.toml (reported; a stale entry fails).

Usage: toit run verified/tools/contract_check.toit -- [--root DIR]
Exit status 1 on any difference between the table and a source.
*/

import cli
import fs
import host.directory
import host.file
import system
import .toml

normalize s/string -> string:
  out := []
  space := false
  s.size.repeat: | i |
    c := s.at --raw i
    if c == ' ' or c == '\n' or c == '\t' or c == '\r':
      space = true
    else:
      if space and not out.is-empty: out.add " "
      space = false
      out.add (string.from-rune c)
  return out.join ""

/** Splits $text at depth-0 occurrences of $sep (parens, brackets, braces and closure bars count). */
split-top text/string sep/string -> List:
  result := []
  depth := 0
  bars := false
  start := 0
  i := 0
  while i < text.size:
    c := text.at --raw i
    if c == '|' and not bars:
      before := text[..i].trim
      if before.ends-with "exists" or before.ends-with "forall" or before.ends-with "choose": bars = true
    else if c == '|' and bars:
      bars = false
    else if not bars and (c == '(' or c == '[' or c == '{'):
      depth++
    else if not bars and (c == ')' or c == ']' or c == '}'):
      depth--
    if depth == 0 and not bars and text[i..].starts-with sep:
      result.add text[start..i]
      i += sep.size
      start = i
      continue
    i++
  result.add text[start..]
  return (result.map: normalize it).filter: it != ""

/** The requires and ensures clauses of Verus function $name in $path. */
verus-clauses path/string name/string -> Map:
  text := (file.read-contents path).to-string
  at := text.index-of "fn $name("
  if at < 0: throw "no fn $name in $path"
  // The signature ends at the body's brace at depth 0.
  depth := 0
  end := -1
  for i := at; i < text.size; i++:
    c := text.at --raw i
    if c == '(' or c == '[': depth++
    if c == ')' or c == ']': depth--
    if c == '{' and depth == 0:
      end = i
      break
  // Line comments between the clauses are not part of them.
  header := ((text[at..end].split "\n").map: | line/string |
    c := line.index-of "//"
    c >= 0 ? line[..c] : line).join "\n"
  // A clause keyword at the start of a line, whatever the indentation (a
  // method of an impl block is indented more).
  line-start := : | keyword/string |
    at-kw := -1
    offset := 0
    (header.split "\n").do: | line/string |
      if at-kw < 0 and offset > 0 and ((line.trim.starts-with "$keyword ") or (line.trim == keyword)):
        at-kw = offset - 1
      offset += line.size + 1
    at-kw
  req := line-start.call "requires"
  ens := line-start.call "ensures"
  // `requires X,` on the signature line itself.
  if req < 0: req = header.index-of " requires "
  if ens < 0: ens = header.index-of " ensures"
  result := {"requires": [], "ensures": []}
  if req >= 0:
    stop := ens >= 0 ? ens : header.size
    from := (header.index-of "requires" req) + 8
    result["requires"] = split-top header[from..stop] ","
  if ens >= 0:
    from := (header.index-of "ensures" ens) + 7
    result["ensures"] = split-top header[from..] ","
  return result

/** The requires and ensures conjuncts of the prototype of $name in the rendering $path. */
verifast-clauses path/string name/string -> Map:
  lines := (file.read-contents path).to-string.split "\n"
  start := -1
  lines.size.repeat: | i |
    l := lines[i]
    if start < 0 and l.ends-with ");" and (l.contains " $name(" or l.contains "*$name("): start = i
  if start < 0: throw "no prototype of $name in $path"
  ghost := []
  i := start + 1
  in-block := false
  while i < lines.size:
    l := lines[i].trim
    if in-block:
      ghost.add (l.replace "@*/" "")
      if l.contains "@*/": in-block = false
    else if l.starts-with "//@":
      ghost.add l[3..]
    else if l.starts-with "/*@":
      rest := l[3..]
      if rest.contains "@*/": ghost.add (rest.replace "@*/" "")
      else:
        ghost.add rest
        in-block = true
    else:
      break
    i++
  text := normalize (ghost.join " ")
  result := {:}
  ["requires", "ensures"].do: | kind |
    k := text.index-of "$kind "
    if k < 0: throw "no $kind in the contract of $name in $path"
    e := text.index-of ";" k
    result[kind] = split-top text[k + kind.size + 1..e] "&*&"
  return result

same a/List b/List -> bool:
  if a.size != b.size: return false
  a.size.repeat: if a[it] != b[it]: return false
  return true

main args:
  command := cli.Command "contract_check"
      --help="Checks verified/CONTRACTS.toml against the Verus and the VeriFast sources."
      --options=[
        cli.Option "root" --default=(fs.dirname (fs.dirname system.program-path))
            --help="The verified/ directory.",
      ]
      --run=:: run it["root"]
  command.run args

run root/string:
  table := parse-toml (file.read-contents "$root/CONTRACTS.toml").to-string
  contracts := table["contract"]
  clauses := table["clause"]
  bridges := table["bridge"]
  failures := 0
  gaps := []
  // The Verus clauses that wait for the review of a proposed text change
  // (CONTRACTS.toml is an in-force text): CONTRACTS-PENDING.toml, entries
  // [[pending]] with contract, side, name, after (the name of the table
  // clause of the same side it follows; "" for the first), verus and
  // reference (the proposal). Compared like table clauses on the Verus side
  // (they have no VeriFast side); an entry whose contract or `after` clause
  // the table does not have, or whose text the table already has (stale:
  // remove it with the integration), fails.
  pending-path := "$root/CONTRACTS-PENDING.toml"
  pending := []
  if file.is-file pending-path:
    pending = (parse-toml (file.read-contents pending-path).to-string).get "pending" --if-absent=: []
  pending.do: | p/Map |
    problems := []
    if (contracts.filter: it["name"] == p["contract"]).is-empty: problems.add "no contract `$p["contract"]` in CONTRACTS.toml"
    if (p.get "reference" --if-absent=: "") == "": problems.add "no reference (the proposal that clears it)"
    if (p.get "verus" --if-absent=: "") == "": problems.add "no Verus text"
    after := p.get "after" --if-absent=: ""
    if after != "" and (clauses.filter: it["contract"] == p["contract"] and it["side"] == p["side"] and it["name"] == after).is-empty:
      problems.add "no clause `$after` ($p["side"]) to follow in contract `$p["contract"]`"
    if not (clauses.filter: it["contract"] == p["contract"] and it["side"] == p["side"] and (normalize it["verus"]) == (normalize (p.get "verus" --if-absent=: ""))).is-empty:
      problems.add "STALE: CONTRACTS.toml has this clause now (remove the pending entry)"
    if problems.is-empty:
      print "pending contract $p["contract"], $p["side"] `$p["name"]`: in the Verus source, not yet in CONTRACTS.toml: $p["reference"]"
    else:
      failures++
      print "FAIL  pending clause $p["contract"], $p["side"] `$p["name"]` (CONTRACTS-PENDING.toml):"
      problems.do: print "    $it"
  contracts.do: | c/Map |
    name := c["name"]
    mine := clauses.filter: it["contract"] == name
    mine-pending := pending.filter: it["contract"] == name
    problems := []
    mine.do: | cl/Map |
      b := cl.get "bridge"
      if b and not bridges.contains b: problems.add "clause `$cl["name"]`: no bridge `$b`"
      if cl["verus"] == "MISSING" or (cl.get "verifast") == "MISSING":
        gaps.add "$name, $cl["side"] `$cl["name"]`: $(cl["verus"] == "MISSING" ? "not in the Verus contract" : "not in the VeriFast contract") ($(cl.get "verifast" --if-absent=: "") $(cl.get "note" --if-absent=: ""))"
    // A contract between two pieces of C++ (the allocator's, for the
    // renderings) has no Verus side.
    e1 := c["verus_fn"] == "" ? null : catch --trace:
      verus := verus-clauses "$root/$c["verus_file"]" c["verus_fn"]
      ["requires", "ensures"].do: | side |
        // An empty Verus text: a VeriFast conjunct the Verus side states
        // by a type (the views of a `&mut Heap`), compared on one side only.
        want := []
        (mine-pending.filter: it["side"] == side and (it.get "after" --if-absent=: "") == "").do: want.add (normalize it["verus"])
        (mine.filter: it["side"] == side).do: | cl/Map |
          if cl["verus"] != "MISSING" and cl["verus"] != "": want.add (normalize cl["verus"])
          (mine-pending.filter: it["side"] == side and (it.get "after" --if-absent=: "") == cl["name"]).do: want.add (normalize it["verus"])
        have := verus[side]
        if not (same want have):
          problems.add "Verus $side of $c["verus_fn"] ($c["verus_file"]):\n      table:  $(want.join " | ")\n      source: $(have.join " | ")"
    if e1: problems.add "reading the Verus source: $e1"
    if c["rendering"] != "":
      e2 := catch --trace:
        vf := verifast-clauses "$root/$c["rendering"]" c["cxx_fn"]
        ["requires", "ensures"].do: | side |
          want := []
          (mine.filter: it["side"] == side and (it.get "verifast") != "MISSING" and (it.get "verifast" --if-absent=: "") != "").do: | cl |
            want.add-all (split-top cl["verifast"] "&*&")
          have := vf[side]
          if not (same want have):
            problems.add "VeriFast $side of $c["cxx_fn"] ($c["rendering"]):\n      table:  $(want.join " &*& ")\n      source: $(have.join " &*& ")"
      if e2: problems.add "reading the rendering: $e2"
    if problems.is-empty:
      print "ok    contract $name: $c["status"]"
    else:
      failures++
      print "FAIL  contract $name:"
      problems.do: print "    $it"
  gaps.do: print "gap   $it"
  failures += check-assumptions root (table.get "assumption" --if-absent=: [])
  failures += check-prim-retry root (table.get "prim_retry" --if-absent=: null) (table.get "unreachable" --if-absent=: null)
  failures += check-unreachable root (table.get "unreachable" --if-absent=: null) (table.get "prim_retry" --if-absent=: null)
  failures += check-prim-readonly root (table.get "prim_readonly" --if-absent=: null) (table.get "prim_retry" --if-absent=: null) (table.get "unreachable" --if-absent=: null)
  failures += check-never-oom root (table.get "prim_retry" --if-absent=: null) (table.get "unreachable" --if-absent=: null)
  failures += check-prim-cards root (table.get "prim_cards" --if-absent=: null) (table.get "prim_retry" --if-absent=: null) (table.get "unreachable" --if-absent=: null)
  exit (failures == 0 ? 0 : 1)

/**
Checks the [prim_cards] table: the evidence, per primitive of the
  untrusted set, for the card clause of the primitive heap contract (for
  the generational collector; relied on since 2026-12-19 by T1's E7 in
  the hosts' TOIT_SANDBOX_RUST_GC_GEN builds): after the call, every
  object of the heap before it whose reference words changed has the card
  of its header marked, and no card byte was cleared (model/objects.render
  `refs_kept`, `carded`, `marks_kept`; model/card_table.h `card_table`).
  Prints the tally, one line per primitive, and fails when a primitive has
  none.

Evidence: "verifast" (writes no reference) when every rendered definition
  of the primitive's body states `refs_kept(` in its ensures, hands back
  the heap unchanged (`heap(objs, H)` and no new heap) or holds no heap,
  and a rendering is a `pass` entry of cxx/annotated/run.sh; "verifast
  carded" when a rendered definition states `carded(` and `marks_kept(` in
  its ensures and `card_table(` in its requires (and every other one one of
  the forms above): the primitive must then be an entry of `writers`, and
  no other primitive with VeriFast evidence may be one; "esbmc" for an
  entry of `esbmc` (a model-checker harness of the body that includes
  card_clause.h and states CXXV_CARD, its jobs spawned at LP64 and ILP32,
  and a mutant (cpp_violation, in run.sh or cxx/annotated/mc-mutants) that
  expects a `card: ` property, or `implied_by` a mutant of the job's
  read-only property on the same snapshots, or `why` no mutant can reach
  them, the last two with a `group HARNESS "card"` line of
  mutation-coverage.txt); "unreachable" for the C++ behind a port of
  [unreachable]; "open" for an entry of `open`: not yet proved (the clause
  is not relied on yet), with what remains (`why`); no evidence.

Families: every rendering that proves the clause for a primitive of the set
  (`refs_kept(` or `carded(`) is in one entry of `families`, whose `mutants`
  are `mutant`s of run.sh, each on one of the family's sidecars and
  expecting an error naming the clause (`refs_kept`, `carded`,
  `marks_kept`, `card_table`, the card byte's `table_address`; a writers'
  mutant named card-* may expect any proof failure of the card byte); a
  family without a mutant says why none can be written (`why`).
*/
check-prim-cards root/string table/Map? prim-retry/Map? unreachable/Map? -> int:
  if not table or not prim-retry or not unreachable:
    print "FAIL  no [prim_cards], [prim_retry] or [unreachable] table"
    return 1
  failures := 0
  problem := : | message |
    failures++
    print "FAIL  prim_cards: $message"
  repo := fs.dirname root
  run-sh := (file.read-contents "$root/cxx/annotated/run.sh").to-string
  run-lines := run-sh.split "\n"
  mutant-text := run-sh
  (files-under "$root/cxx/annotated/mc-mutants").do: | path/string |
    if path.ends-with ".sh": mutant-text += "\n" + (file.read-contents "$root/cxx/annotated/mc-mutants/$path").to-string
  mc-jobs := "\n" + (file.read-contents "$root/cxx/annotated/model-check-jobs.sh").to-string
  coverage := "\n" + (file.read-contents "$root/cxx/annotated/mutation-coverage.txt").to-string
  allowed := untrusted-set repo prim-retry
  rendered := rendered-primitives root prim-retry["sources"]
  unreachable-names := {}
  unreachable["primitives"].do: unreachable-names.add it
  is-pass := : | path/string |
    found := false
    run-lines.do: | l/string |
      if not found and (l.contains " pass \"\" $path ") or (l.ends-with " pass \"\" $path"): found = true
    found
  esbmc := {:}
  (table.get "esbmc" --if-absent=: []).do: | e/Map | esbmc[e["name"]] = e
  open := {:}
  (table.get "open" --if-absent=: []).do: | e/Map | open[e["name"]] = e
  writers := {:}
  (table.get "writers" --if-absent=: []).do: | e/Map | writers[e["name"]] = e
  [esbmc, open, writers].do: | m/Map |
    m.do --keys: | name | if not allowed.contains name: problem.call "$name is listed but not in the untrusted set"
  proving-renderings := {}
  counts := {:}
  count := : | key | counts[key] = (counts.get key --if-absent=: 0) + 1
  lines := []
  allowed.do: | name/string |
    evidence := null
    where := ""
    defs := rendered.get name --if-absent=: []
    if not defs.is-empty:
      states := true
      carded := false
      passes := false
      defs.do: | def/List |
        path := def[0]
        contract := def[1]
        at := contract.index-of "ensures"
        ensures := at < 0 ? "" : contract[at..]
        requires := at < 0 ? contract : contract[..at]
        no-heap := not contract.contains "heap("
        unchanged := (ensures.contains "heap(objs, H)") and not (ensures.contains "heap(?")
        if (ensures.contains "carded(") and (ensures.contains "marks_kept(") and (requires.contains "card_table("):
          carded = true
          proving-renderings.add path
        else if ensures.contains "refs_kept(":
          proving-renderings.add path
        else if not no-heap and not unchanged:
          states = false
        if is-pass.call path: passes = true
        where = path
      if states and passes:
        evidence = carded ? "verifast-carded" : "verifast"
        if carded and not writers.contains name:
          problem.call "$name: its renderings prove the carded form (a reference writer) but it is not in `writers`"
        if not carded and writers.contains name and not esbmc.contains name:
          problem.call "$name is in `writers` but its renderings prove that it writes no reference"
      else if not passes:
        problem.call "$name: its renderings ($((defs.map: it[0]).join ", ")) are not `pass` entries of cxx/annotated/run.sh"
    if esbmc.contains name:
      e := esbmc[name]
      if evidence: problem.call "$name has VeriFast evidence and an esbmc entry"
      evidence = "esbmc"
      path := e.get "harness" --if-absent=: ""
      where = path
      harness := path == "" or not file.is-file "$root/$path" ? null : (file.read-contents "$root/$path").to-string
      if not harness:
        problem.call "$name: no harness `$path`"
      else if not (harness.contains "CXXV_CARD(") or not (harness.contains "#include \"card_clause.h\""):
        problem.call "$name: $path states no card property (CXXV_CARD of card_clause.h)"
      stem := fs.basename path
      if stem.ends-with ".cc": stem = stem[..stem.size - 3]
      jobs := e.get "jobs" --if-absent=: []
      if jobs.is-empty: problem.call "$name: an esbmc evidence names its jobs"
      jobs.do: | job |
        ["LP64", "ILP32"].do: | abi |
          if not (job-spawned run-sh job abi stem):
            problem.call "$name: no model-checker job $job/$abi of harness $stem in cxx/annotated/run.sh"
          if mc-jobs.contains "\nknown_noverdict $job/$abi ":
            problem.call "$name: $job/$abi is a known no-verdict job"
      // Its mutant expects a card property, or (`implied_by`) the card
      // statement follows from the job's read-only one on the same
      // snapshots: then that ro_kept mutant, and a line of
      // mutation-coverage.txt for the harness's card group.
      implied := e.get "implied_by" --if-absent=: ""
      mutant := implied != "" ? implied : (e.get "mutant" --if-absent=: "")
      want := implied != "" ? "\"ro_kept: " : "\"card: "
      at := mutant == "" ? -1 : mutant-text.index-of "cpp_violation $mutant "
      // (The area files spawn some through wrappers: `sched_mc_plain abi NAME`.)
      if mutant != "" and at < 0 and implied != "": at = mutant-text.index-of " $mutant "
      none := mutant == "" and (e.get "why" --if-absent=: "") != ""
      if none:
        // No mutant can reach the job's objects (`why`): the coverage file
        // says so for the harness's card group.
        if not coverage.contains "\ngroup $stem \"card\" ":
          problem.call "$name: a card evidence without a mutant needs a `group $stem \"card\"` line in cxx/annotated/mutation-coverage.txt"
      else if at < 0:
        problem.call "$name: no mutant `$mutant` (cpp_violation) in cxx/annotated/run.sh or mc-mutants"
      else if not (command-at mutant-text at).contains want:
        problem.call "$name: the mutant $mutant does not expect a $(implied != "" ? "ro_kept" : "card") property"
      if implied != "" and not coverage.contains "\ngroup $stem \"card\" ":
        problem.call "$name: implied_by needs a `group $stem \"card\"` line in cxx/annotated/mutation-coverage.txt"
    if not evidence and unreachable-names.contains name:
      evidence = "unreachable"
      where = unreachable["list"]
    if open.contains name:
      if evidence: problem.call "$name has evidence ($evidence) and an open entry"
      else if (open[name].get "why" --if-absent=: "") == "": problem.call "$name: an open entry needs what remains (why)"
      evidence = "open"
    if not evidence:
      problem.call "$name has no evidence for the card clause (VeriFast, esbmc, unreachable) and is not listed as open"
      evidence = "none"
    if writers.contains name and (writers[name].get "why" --if-absent=: "") == "":
      problem.call "$name: a writer needs its store sites and barriers (why)"
    count.call evidence
    lines.add "      $(pad name 40) $(pad evidence 16) $(writers.contains name ? "writes references " : "")$where"
  // The families: each rendering proving the clause is in one, each family
  // has a mutant that the clause kills.
  in-family := {}
  (table.get "families" --if-absent=: []).do: | f/Map |
    renderings := f.get "renderings" --if-absent=: []
    mutants := f.get "mutants" --if-absent=: []
    renderings.do: | r/string |
      if in-family.contains r: problem.call "$r is in two families"
      in-family.add r
    if mutants.is-empty and (f.get "why" --if-absent=: "") == "":
      problem.call "family $(f.get "name"): no mutant and no reason (why)"
    mutants.do: | mutant/string |
      at := -1
      run-lines.size.repeat: | i |
        if at < 0 and run-lines[i].starts-with "mutant $mutant ": at = i
      if at < 0:
        problem.call "family $(f.get "name"): no mutant $mutant in cxx/annotated/run.sh"
      else:
        words := run-lines[at].split " "
        sidecar := words.size > 2 ? words[2] : ""
        covered := sidecar.ends-with ".render" ? "$(sidecar[..sidecar.size - ".render".size]).gen.c" : ""
        if not renderings.contains covered:
          problem.call "family $(f.get "name"): the mutant $mutant is not on one of its renderings"
        clause-error := ["refs_kept", "carded", "marks_kept", "card_table", "table_address"].any: run-lines[at].contains it
        // The writers' mutants break the card byte itself (its value, its
        // address): named card-*, expecting a proof failure.
        byte-error := (mutant.starts-with "card-") and not (["\"PASS\"", "\"DRIFT\"", "\"RENDER:"].any: run-lines[at].contains it)
        if not clause-error and not byte-error:
          problem.call "family $(f.get "name"): the mutant $mutant does not expect an error of the card clause"
  proving-renderings.do: | path |
    if not in-family.contains path:
      problem.call "$path proves the card clause but is in no family of `families`"
  get := : | key | counts.get key --if-absent=: 0
  if failures == 0:
    lines.do: print it
    print "ok    prim_cards: $allowed.size primitives of the untrusted set (the remembered-set clause; relied on by T1's E7 until 2026-12-26, by no collector derivation point since [after gc/scavenger-fixes]): $(get.call "verifast") verifast (write no reference), $(get.call "verifast-carded") verifast (write references, carded), $(get.call "esbmc") esbmc, $(get.call "unreachable") unreachable (Rust port), $(get.call "open") open (not yet proved); $writers.size write a reference into an existing object"
  return failures

// What a primitive whose call cannot fail for want of memory must not
// contain (comments aside): an allocation, an allocating argument kind, an
// out-of-memory error. A tripwire, not a proof: a helper that allocates
// is the classification's business (README, "The retry obligation").
ALLOCATING-TOKENS ::= [
  "ALLOCATION_FAILED", "MALLOC_FAILED", "CROSS_PROCESS_GC", "allocate", "Primitive::integer",
  "_new", "malloc", "calloc", "realloc", "MallocedBuffer", "MutableBlob", "cstring",
  "blob_or_string_with_terminating_null", "new ",
]

/** The names in the C array $array-name of $text (`Prefix::name` entries). */
policy-names text/string array-name/string prefix/string -> List:
  at := text.index-of "$(array-name)[] = {"
  if at < 0: throw "no $array-name"
  end := text.index-of "};" at
  result := []
  body := text[at..end]
  i := 0
  while true:
    i = body.index-of prefix i
    if i < 0: break
    j := i + prefix.size
    k := j
    while k < body.size and (is-identifier-char (body.at --raw k)): k++
    result.add body[j..k]
    i = k
  return result

is-identifier-char c/int -> bool:
  return ('a' <= c <= 'z') or ('A' <= c <= 'Z') or ('0' <= c <= '9') or c == '_'

/** The primitives `PRIMITIVE(name, arity)` of `#define MODULE_<NAME>(PRIMITIVE)` in $header. */
module-primitives header/string module/string -> List:
  lines := header.split "\n"
  macro := "#define MODULE_$(module.to-ascii-upper)(PRIMITIVE)"
  at := -1
  lines.size.repeat: if at < 0 and lines[it].starts-with macro: at = it
  if at < 0: throw "no $macro"
  result := []
  i := at + 1
  while i < lines.size and (lines[i].trim.starts-with "PRIMITIVE("):
    l := lines[i].trim
    result.add l["PRIMITIVE(".size..l.index-of ","]
    i++
  return result

/** The body of `PRIMITIVE(name) {` in $text, comments removed; null if absent. */
primitive-body text/string name/string -> string?:
  lines := text.split "\n"
  at := -1
  lines.size.repeat: if at < 0 and lines[it].starts-with "PRIMITIVE($name) {": at = it
  if at < 0:
    // `PRIMITIVE(name) MACRO(args)`: the body is the macro's definition.
    lines.size.repeat:
      if at < 0 and lines[it].starts-with "PRIMITIVE($name) ": at = it
    if at < 0: return null
    rest := lines[at]["PRIMITIVE($name) ".size..].trim
    paren := rest.index-of "("
    if paren <= 0: return null
    macro := rest[..paren]
    start := -1
    lines.size.repeat: if start < 0 and lines[it].starts-with "#define $macro(": start = it
    if start < 0: return null
    out := []
    i := start
    while i < lines.size:
      out.add lines[i]
      if not lines[i].ends-with "\\": break
      i++
    return out.join "\n"
  out := []
  i := at
  while i < lines.size:
    l := lines[i]
    c := l.index-of "//"
    out.add (c >= 0 ? l[..c] : l)
    if l == "}": break
    i++
  return out.join "\n"

/**
Checks the [prim_retry] table: every C++ primitive the untrusted policy
  allows (src/primitive_policy.cc: UNTRUSTED_CORE, UNTRUSTED_BITMAP and
  the whole modules of WHOLE_MODULES, src/primitive.h) is classified
  exactly once, and nothing else is: (a) cannot fail for want of memory
  (its body has none of ALLOCATING-TOKENS, a cross-check: the evidence is
  check-never-oom's), (b) fails for want of memory
  only before any visible effect (evidence: "test", a case of the
  prim-retry ctest; "verifast", a rendering that proves it; "esbmc", a
  model-checker harness of the body that states it, run at both widths,
  with a mutant it catches, and optionally `callees`, the jobs of other
  harnesses that prove its stubbed callees, run at both widths too;
  "review", with the argument), (c) violates it (must name its fix).
*/
check-prim-retry root/string table/Map? unreachable/Map? -> int:
  if not table or not unreachable:
    print "FAIL  no [prim_retry] or [unreachable] table"
    return 1
  unreachable-names := {}
  unreachable["primitives"].do: unreachable-names.add it
  repo := fs.dirname root
  test := (file.read-contents "$repo/$table["test"]").to-string
  run-sh := (file.read-contents "$root/cxx/annotated/run.sh").to-string
  mc-jobs := "\n" + (file.read-contents "$root/cxx/annotated/model-check-jobs.sh").to-string
  allowed := untrusted-set repo table
  sources := table["sources"]
  failures := 0
  problem := : | message |
    failures++
    print "FAIL  prim_retry: $message"
  classified := {:}
  counts := {:}
  ["a", "b", "c"].do: | kind |
    (table.get kind --if-absent=: []).do: | entry |
      name := entry is string ? entry : entry["name"]
      if classified.contains name: problem.call "$name classified twice"
      classified[name] = kind
      counts[kind] = (counts.get kind --if-absent=: 0) + 1
      if kind != "a" and entry is string: problem.call "$name ($kind) needs its evidence"
      module := name[..name.index-of "."]
      primitive := name[(name.index-of ".") + 1..]
      body := null
      if sources.contains module:
        body = primitive-body (file.read-contents "$repo/$sources[module]").to-string primitive
      if not body:
        problem.call "$name: no PRIMITIVE($primitive) in $(sources.get module)"
      else if kind == "a":
        ALLOCATING-TOKENS.do: | token |
          if body.contains token: problem.call "$name is (a) but its body contains `$token`"
      else if kind == "b":
        evidence := entry["evidence"]
        counts["b $evidence"] = (counts.get "b $evidence" --if-absent=: 0) + 1
        if evidence == "test" or evidence == "verifast":
          spelled := module == "core" ? "CORE($primitive)" : "\"$name\""
          if not test.contains spelled: problem.call "$name: no case $spelled in $table["test"]"
        if evidence == "verifast":
          path := entry["rendering"]
          rendering := (file.read-contents "$root/$path").to-string
          // The definition (the last occurrence; VeriFast checks a
          // prototype's contract against it) states oom_clean (every
          // error leaves the heap unchanged) or oom_unchanged (every
          // error that asks for a GC and a retry does: the retry
          // protocol's oom_error, which rests on the loader's distinct
          // error roots) in its contract, and the matrix proves the
          // rendering.
          at := rendering.index-of --last "primitive_$primitive("
          open := at < 0 ? -1 : rendering.index-of "\n{" at
          if at < 0 or open < 0:
            problem.call "$name: not rendered in $path"
          else if not (rendering[at..open].contains "oom_clean(") and not (rendering[at..open].contains "oom_unchanged("):
            problem.call "$name: the contract of primitive_$primitive in $path states neither oom_clean nor oom_unchanged"
          prefix := "cxx/annotated/"
          if not (path.starts-with prefix) or not (run-sh.contains " pass \"\" $path[prefix.size..] "):
            problem.call "$name: $path is not proved by cxx/annotated/run.sh (no `pass` entry)"
        else if evidence == "esbmc":
          // A model-checker harness of the primitive's body states the
          // rule (CXXV_OOM_CLEAN, verified/cxx/harness/oom_clean.h); its
          // jobs run at both widths in a tier of run.sh (not a known
          // no-verdict); its mutant (a state change before an
          // out-of-memory return) must violate an oom_clean property.
          path := entry.get "harness" --if-absent=: ""
          harness := path == "" or not file.is-file "$root/$path" ? null : (file.read-contents "$root/$path").to-string
          if not harness:
            problem.call "$name: no harness `$path`"
          else:
            if not harness.contains "primitive_$primitive(": problem.call "$name: $path does not call primitive_$primitive"
            if not harness.contains "CXXV_OOM_CLEAN(": problem.call "$name: $path states no oom_clean property (CXXV_OOM_CLEAN)"
          jobs := entry.get "jobs" --if-absent=: []
          if jobs.is-empty: problem.call "$name: an esbmc evidence names its jobs"
          stem := fs.basename path
          if stem.ends-with ".cc": stem = stem[..stem.size - 3]
          jobs.do: | job |
            ["LP64", "ILP32"].do: | abi |
              if not (job-spawned run-sh job abi stem):
                problem.call "$name: no model-checker job $job/$abi of harness $stem in cxx/annotated/run.sh"
              if mc-jobs.contains "\nknown_noverdict $job/$abi ":
                problem.call "$name: $job/$abi is a known no-verdict job"
              tier := (mc-jobs.contains "\nslow $job/$abi ") ? "esbmc slow" : "esbmc fast"
              counts[tier] = (counts.get tier --if-absent=: 0) + 1
          // The jobs that prove a stubbed callee of the harness (optional:
          // `callees`, each a harness and its jobs), run as the others.
          (entry.get "callees" --if-absent=: []).do: | callee/Map |
            callee-path := callee.get "harness" --if-absent=: ""
            if callee-path == "" or not file.is-file "$root/$callee-path":
              problem.call "$name: no callee harness `$callee-path`"
            callee-stem := fs.basename callee-path
            if callee-stem.ends-with ".cc": callee-stem = callee-stem[..callee-stem.size - 3]
            callee-jobs := callee.get "jobs" --if-absent=: []
            if callee-jobs.is-empty: problem.call "$name: the callee harness $callee-path names no jobs"
            callee-jobs.do: | job |
              ["LP64", "ILP32"].do: | abi |
                if not (job-spawned run-sh job abi callee-stem):
                  problem.call "$name: no model-checker job $job/$abi of harness $callee-stem in cxx/annotated/run.sh"
                if mc-jobs.contains "\nknown_noverdict $job/$abi ":
                  problem.call "$name: $job/$abi is a known no-verdict job"
                tier := (mc-jobs.contains "\nslow $job/$abi ") ? "esbmc slow" : "esbmc fast"
                counts[tier] = (counts.get tier --if-absent=: 0) + 1
          mutant := entry.get "mutant" --if-absent=: ""
          at := mutant == "" ? -1 : run-sh.index-of "cpp_violation $mutant "
          if at < 0:
            problem.call "$name: no mutant `$mutant` (cpp_violation) in cxx/annotated/run.sh"
          else if not (command-at run-sh at).contains "\"oom_clean: ":
            problem.call "$name: the mutant $mutant does not expect an oom_clean property"
        else if evidence == "unreachable":
          if not unreachable-names.contains name:
            problem.call "$name: unreachable evidence, not in [unreachable]"
        else if evidence == "review":
          if (entry.get "why" --if-absent=: "") == "": problem.call "$name: a review needs its argument (why)"
        else if evidence != "test":
          problem.call "$name: unknown evidence `$evidence`"
      else:
        if (entry.get "fix" --if-absent=: "") == "": problem.call "$name is (c): name its fix"
  allowed.do: | name |
    if not classified.contains name: problem.call "$name is allowed for untrusted programs but not classified"
  classified.do --keys: | name |
    if not allowed.contains name: problem.call "$name is classified but not in the untrusted set"
  if failures == 0:
    count := : | key | counts.get key --if-absent=: 0
    print "ok    prim_retry: $allowed.size primitives of the untrusted set classified: $(count.call "a") (a), $(count.call "b") (b: $(count.call "b verifast") proved and tested, $(count.call "b esbmc") proved by model-checker jobs ($(count.call "esbmc fast") fast, $(count.call "esbmc slow") slow job-widths), $(count.call "b unreachable") unreachable (Rust port), $(count.call "b test") tested, $(count.call "b review") reviewed), $(count.call "c") (c)"
  return failures

/**
Whether cxx/annotated/run.sh ($run-sh) runs the model-checker job $job
  of the harness $harness at $abi: a line `spawn cpp_equivalence JOB ABI
  BITS HARNESS ...`, or a function whose body runs `cpp_equivalence JOB
  "$abi" "$bits" HARNESS` and a line `spawn FUNCTION ABI ...`.
*/
job-spawned run-sh/string job/string abi/string harness/string -> bool:
  lines := run-sh.split "\n"
  direct := "spawn cpp_equivalence $job $abi "
  in-function := "cpp_equivalence $job \"\$abi\" \"\$bits\" $harness"
  functions := []
  function := null
  lines.do: | l/string |
    if l.starts-with direct:
      words := l.split " "
      if words.size > 5 and words[5] == harness: return true
    if l.ends-with "() {" and not l.starts-with " ":
      function = l[..l.size - 4]
    else if l.starts-with "}":
      function = null
    else if function and (l.trim.starts-with in-function):
      functions.add function
  functions.do: | f/string |
    spawned := "spawn $f $abi "
    lines.do: | l/string |
      if l.starts-with spawned: return true
  return false

/** The shell command of $text that starts at $at, with its continuation lines. */
command-at text/string at/int -> string:
  end := at
  while true:
    nl := text.index-of "\n" end
    if nl < 0: return text[at..]
    if nl == 0 or text[nl - 1] != '\\': return text[at..nl]
    end = nl + 1

/**
The C++ primitives the untrusted policy allows (src/primitive_policy.cc:
  UNTRUSTED_CORE, UNTRUSTED_BITMAP and the whole modules of WHOLE_MODULES,
  src/primitive.h), as `module.name`.
*/
untrusted-set repo/string prim-retry/Map -> List:
  policy := (file.read-contents "$repo/$prim-retry["policy"]").to-string
  header := (file.read-contents "$repo/src/primitive.h").to-string
  allowed := []
  (policy-names policy "UNTRUSTED_CORE" "CoreIndex::").do: allowed.add "core.$it"
  (policy-names policy "UNTRUSTED_BITMAP" "BitmapIndex::").do: allowed.add "bitmap.$it"
  if policy.contains "UNTRUSTED_PROGRAMS_REGISTRY[] = {":
    (policy-names policy "UNTRUSTED_PROGRAMS_REGISTRY" "ProgramsRegistryIndex::").do: allowed.add "programs_registry.$it"
  (policy-names policy "WHOLE_MODULES" "MODULE_INDEX_").do: | module |
    (module-primitives header module).do: allowed.add "$module.$it"
  return allowed

/** The lines of $text from the line starting with $start to the next line that is exactly $end. */
text-block text/string start/string end/string -> List:
  lines := text.split "\n"
  result := []
  on := false
  lines.do: | line/string |
    if not on and line.starts-with start: on = true
    else if on and line == end: on = false
    else if on: result.add line
  return result

/** The `ix::NAME` constants in $lines, lowercased, in order. */
index-names lines/List -> List:
  result := []
  lines.do: | line/string |
    i := 0
    while true:
      i = line.index-of "ix::" i
      if i < 0: break
      j := i + 4
      k := j
      while k < line.size and (is-identifier-char (line.at --raw k)): k++
      result.add line[j..k].to-ascii-lower
      i = k
  return result

/**
Checks the [unreachable] table against the Verus list it names (the
  `(i == ix::NAME && n == ARITY)` lines of the `never_falls_back_*` spec
  fns): the same primitives, each with the arity of
  verified/core/src/prims/index.rs `TABLE`, ported (`family`) and in the
  untrusted set. Prints how the C++ behind the ports of the untrusted set
  divides: VeriFast-proved (a rendered, not contract-only, definition of
  primitive_NAME; as metrics.sh), unreachable from untrusted code (the
  list, less the proved ones), contract-only (the rest).
*/
check-unreachable root/string table/Map? prim-retry/Map? -> int:
  if not table or not prim-retry:
    print "FAIL  no [unreachable] or [prim_retry] table"
    return 1
  failures := 0
  problem := : | message |
    failures++
    print "FAIL  unreachable: $message"
  repo := fs.dirname root
  mod := (file.read-contents "$root/$table["list"]").to-string
  index := (file.read-contents "$root/core/src/prims/index.rs").to-string
  // The Verus list: name -> arity.
  verus := {:}
  (mod.split "\n").do: | line/string |
    l := line.trim
    if l.starts-with "||| (i == ix::":
      name-end := l.index-of " && n == "
      close := l.index-of ")" name-end
      if name-end < 0 or close < 0:
        problem.call "cannot read `$l` in $table["list"]"
      else:
        name := l["||| (i == ix::".size..name-end].to-ascii-lower
        arity := int.parse l[name-end + " && n == ".size..close]
        if verus.contains name: problem.call "$name listed twice in $table["list"]"
        verus[name] = arity
  if verus.is-empty: problem.call "no list in $table["list"]"
  // index.rs TABLE: (b"name\0", index, arity).
  arities := {:}
  (index.split "\n").do: | line/string |
    l := line.trim
    if l.starts-with "(b\"":
      q := l.index-of "\\0\""
      parts := l[q + 3..].split ","
      if q > 0 and parts.size >= 3 and (parts[2].index-of ")") > 0:
        arities[l[3..q]] = int.parse parts[2][..parts[2].index-of ")"].trim
  ported := index-names (text-block mod "pub fn family(" "}")
  allowed := untrusted-set repo prim-retry
  listed := (table["primitives"].map: it[5..])  // Without "core.".
  table["primitives"].do: | name/string |
    if not name.starts-with "core.": problem.call "$name: only core primitives have Rust ports"
  listed.do: | name |
    if not verus.contains name: problem.call "core.$name is in [unreachable] but not in the Verus list ($table["list"])"
  verus.do: | name arity |
    if not listed.contains name: problem.call "core.$name is in the Verus list ($table["list"]) but not in [unreachable]"
    if (arities.get name) != arity: problem.call "core.$name: arity $arity in the Verus list, $(arities.get name) in core/src/prims/index.rs"
    if not ported.contains name: problem.call "core.$name has no Rust port (prims::family)"
    if not allowed.contains "core.$name": problem.call "core.$name is not in the untrusted set"
  // The counts, as metrics.sh determines the proved C++ bodies.
  proved := {}
  (files-under "$root/cxx/annotated").do: | path/string |
    if path.ends-with ".gen.c":
      lines := (file.read-contents "$root/cxx/annotated/$path").to-string.split "\n"
      (lines.size - 1).repeat: | i |
        l := lines[i]
        if l.starts-with "Object *primitive_" and l.ends-with "(Process *process, Object **__args)":
          next := lines[i + 1]
          if next.starts-with "/*@" or next.starts-with "//@":
            proved.add l["Object *primitive_".size..l.index-of "("]
  ported-untrusted := (allowed.filter: it.starts-with "core." and ported.contains it[5..]).map: it[5..]
  n-proved := (ported-untrusted.filter: proved.contains it).size
  n-unreachable := (ported-untrusted.filter: verus.contains it and not proved.contains it).size
  n-both := (ported-untrusted.filter: verus.contains it and proved.contains it).size
  if failures == 0:
    print "ok    unreachable: $verus.size ports never fall back ($table["theorem"]); the C++ behind the $ported-untrusted.size ports of the untrusted set: $n-proved VeriFast-proved, $n-unreachable unreachable from untrusted code (proved in Verus; of the list, $n-both counted as VeriFast-proved), $(ported-untrusted.size - n-proved - n-unreachable) contract-only"
  return failures

/**
The VeriFast contracts of the rendered primitive definitions under
  $root/cxx/annotated: a map from `module.name` (the module from the
  `// C++: src/FILE toit::primitive_NAME` line before the definition and the
  [prim_retry] sources) to a list of [path, contract], the contract the
  annotation lines between the definition and its body, joined.
*/
rendered-primitives root/string sources/Map -> Map:
  module-of := {:}
  sources.do: | module path | module-of[path] = module
  result := {:}
  (files-under "$root/cxx/annotated").do: | path/string |
    if path.ends-with ".gen.c":
      lines := (file.read-contents "$root/cxx/annotated/$path").to-string.split "\n"
      (lines.size - 1).repeat: | i |
        l := lines[i]
        if l.starts-with "Object *primitive_" and l.ends-with "(Process *process, Object **__args)" and i > 0:
          name := l["Object *primitive_".size..l.index-of "("]
          tag := lines[i - 1]
          module := null
          if tag.starts-with "// C++: ":
            source := (tag["// C++: ".size..].split " ")[0]
            module = module-of.get source
          next := lines[i + 1]
          if module and (next.starts-with "/*@" or next.starts-with "//@"):
            contract := []
            j := i + 1
            while j < lines.size and lines[j] != "{":
              contract.add lines[j]
              j++
            key := "$module.$name"
            (result.get key --init=: []).add [path, contract.join "\n"]
  return result

/**
Checks the [prim_readonly] table: the evidence, per primitive of the
  untrusted set, for the read-only clause of the primitive heap contract
  (prim_heap_ok: every read-only object, i.e. every object of the program
  heap, is unchanged; model/objects.render `ro_kept`). Prints the tally,
  one line per primitive, and fails when a primitive has none.

Objects (header, length, fields, auxiliary words, number: VeriFast's
  `oinfo`): "verifast" when every rendered definition of the primitive's
  body states `ro_kept(` in its contract, hands back the heap unchanged
  (`heap(objs, H)` and no new heap), or holds no heap at all, and one of
  the renderings is a `pass` entry of cxx/annotated/run.sh; "esbmc" for an
  entry of `esbmc` (a model-checker harness of the body that states the
  clause with CXXV_RO_KEPT, cxx/harness/oom_clean.h, its jobs run at both
  widths in a tier, and its mutant expects a `ro_kept: ` property);
  "unreachable" for the C++ behind a port of [unreachable] (the Rust port
  runs, proved in Verus); "assumed" for an entry of `assumed`, with its
  reason. A primitive in none of them, or with evidence and also in
  `esbmc` or `assumed`, fails.

Bytes of strings and byte arrays (not in `oinfo`): the heap predicate
  holds the body of a program-heap string or byte array (its bytes,
  internal or external, and its length, address and hash words) at half
  (model/objects.render `body_share`; the process predicate ties the range
  to its program heap, `ro_lo`/`ro_hi`), so a VeriFast proof cannot write
  it, and the half it hands back is unchanged (README "The read-only
  clause"). The check fails when the model no longer says so. Evidence
  "verifast" when the objects evidence is "verifast" and every rendered
  contract of the body holds no heap, or holds it with at most one process
  predicate (the one program heap) and no byte chunk (`uchars`, `chars`,
  `u_character`) of its own in its requires; "esbmc" when its esbmc entry has
  `bytes = true` (the snapshot covers the read-only objects' bytes;
  `uncovered` names an argument the snapshots leave out, printed in the
  tally); "unreachable" as above; "assumed" for an entry of `bytes_assumed`,
  with its reason (`why`). A primitive with none of them fails. An entry of
  `byte_writers` names a primitive that writes bytes of an existing object
  (`why`: how its destination is known to be outside the program heap).

Mutants: each entry of `mutants` names a `mutant` of run.sh whose
  expected error mentions `ro_kept`; every rendering that proves the
  clause with `ro_kept(` for a primitive of the set is the sidecar of one
  of them.
*/
check-prim-readonly root/string table/Map? prim-retry/Map? unreachable/Map? -> int:
  if not table or not prim-retry or not unreachable:
    print "FAIL  no [prim_readonly], [prim_retry] or [unreachable] table"
    return 1
  failures := 0
  problem := : | message |
    failures++
    print "FAIL  prim_readonly: $message"
  repo := fs.dirname root
  run-sh := (file.read-contents "$root/cxx/annotated/run.sh").to-string
  run-lines := run-sh.split "\n"
  mc-jobs := "\n" + (file.read-contents "$root/cxx/annotated/model-check-jobs.sh").to-string
  allowed := untrusted-set repo prim-retry
  rendered := rendered-primitives root prim-retry["sources"]
  unreachable-names := {}
  unreachable["primitives"].do: unreachable-names.add it
  is-pass := : | path/string |
    found := false
    run-lines.do: | l/string |
      if not found and (l.contains " pass \"\" $path ") or (l.ends-with " pass \"\" $path"): found = true
    found
  esbmc := {:}
  (table.get "esbmc" --if-absent=: []).do: | e/Map | esbmc[e["name"]] = e
  assumed := {:}
  (table.get "assumed" --if-absent=: []).do: | e/Map | assumed[e["name"]] = e
  writers := {:}
  (table.get "byte_writers" --if-absent=: []).do: | e/Map | writers[e["name"]] = e
  bytes-assumed := {:}
  (table.get "bytes_assumed" --if-absent=: []).do: | e/Map | bytes-assumed[e["name"]] = e
  model := (file.read-contents "$root/cxx/annotated/model/objects.render").to-string
  half-held := (model.contains "[body_share(H, o)]body(o, header_tag2(o_hw(H(o)))") and
      (model.contains "(uword)prog == ro_lo() &*& (uword)prog + n == ro_hi()") and
      (model.contains "return ro_obj(o) && blob_tag2(header_tag2(o_hw(H(o)))) ? (real)1/2 : (real)1;")
  if not half-held:
    problem.call "model/objects.render: the heap predicate does not hold the program-heap strings' and byte arrays' bodies at half (heap_obj, body_share, the process predicate's ro_lo/ro_hi): no bytes evidence \"verifast\""
  [esbmc, assumed, writers, bytes-assumed].do: | m/Map |
    m.do --keys: | name | if not allowed.contains name: problem.call "$name is listed but not in the untrusted set"
  proving-renderings := {}
  counts := {:}
  count := : | key | counts[key] = (counts.get key --if-absent=: 0) + 1
  lines := []
  allowed.do: | name/string |
    objects := null
    bytes := null
    where := ""
    defs := rendered.get name --if-absent=: []
    if not defs.is-empty:
      states := true
      read-only := true
      passes := false
      defs.do: | def/List |
        path := def[0]
        contract := def[1]
        at := contract.index-of "ensures"
        ensures := at < 0 ? "" : contract[at..]
        requires := at < 0 ? contract : contract[..at]
        no-heap := not contract.contains "heap("
        unchanged := (ensures.contains "heap(objs, H)") and not (ensures.contains "heap(?")
        if ensures.contains "ro_kept(": proving-renderings.add path
        else if not no-heap and not unchanged: states = false
        // The bytes: the heap's half of the program heap's blob bodies is
        // the only permission to them (one process predicate: one program
        // heap; no byte chunk besides the heap's).
        processes := count-calls requires "process"
        byte-chunk := ["uchars", "uchars_", "chars", "chars_", "u_character", "character"].any: (count-calls requires it) > 0
        if not no-heap and (processes > 1 or byte-chunk): read-only = false
        if is-pass.call path: passes = true
        where = path
      if states and passes:
        objects = "verifast"
        bytes = read-only and half-held ? "verifast" : null
      else if not passes:
        problem.call "$name: its renderings ($((defs.map: it[0]).join ", ")) are not `pass` entries of cxx/annotated/run.sh"
    if esbmc.contains name:
      e := esbmc[name]
      if objects: problem.call "$name has VeriFast evidence and an esbmc entry"
      objects = "esbmc"
      if (e.get "bytes" --if-absent=: false) == true: bytes = "esbmc"
      uncovered := e.get "uncovered" --if-absent=: ""
      if uncovered != "": where = "(not compared: $uncovered) "
      path := e.get "harness" --if-absent=: ""
      where = "$where$path"
      harness := path == "" or not file.is-file "$root/$path" ? null : (file.read-contents "$root/$path").to-string
      if not harness:
        problem.call "$name: no harness `$path`"
      else if not harness.contains "CXXV_RO_KEPT(":
        problem.call "$name: $path states no read-only property (CXXV_RO_KEPT)"
      stem := fs.basename path
      if stem.ends-with ".cc": stem = stem[..stem.size - 3]
      jobs := e.get "jobs" --if-absent=: []
      if jobs.is-empty: problem.call "$name: an esbmc evidence names its jobs"
      jobs.do: | job |
        ["LP64", "ILP32"].do: | abi |
          if not (job-spawned run-sh job abi stem):
            problem.call "$name: no model-checker job $job/$abi of harness $stem in cxx/annotated/run.sh"
          if mc-jobs.contains "\nknown_noverdict $job/$abi ":
            problem.call "$name: $job/$abi is a known no-verdict job"
      mutant := e.get "mutant" --if-absent=: ""
      at := mutant == "" ? -1 : run-sh.index-of "cpp_violation $mutant "
      if at < 0:
        problem.call "$name: no mutant `$mutant` (cpp_violation) in cxx/annotated/run.sh"
      else if not (command-at run-sh at).contains "\"ro_kept: ":
        problem.call "$name: the mutant $mutant does not expect a ro_kept property"
    if not objects and unreachable-names.contains name:
      objects = "unreachable"
      bytes = "unreachable"
      where = unreachable["list"]
    if assumed.contains name:
      if objects: problem.call "$name has evidence ($objects) and an assumed entry"
      else if (assumed[name].get "why" --if-absent=: "") == "": problem.call "$name: an assumed entry needs its reason (why)"
      objects = "assumed"
    if not objects:
      problem.call "$name has no evidence for the read-only clause (VeriFast, esbmc, unreachable or assumed)"
      objects = "none"
    if bytes-assumed.contains name:
      if bytes: problem.call "$name has bytes evidence ($bytes) and a bytes_assumed entry"
      else if (bytes-assumed[name].get "why" --if-absent=: "") == "": problem.call "$name: a bytes_assumed entry needs its reason (why)"
      bytes = "assumed"
    if not bytes:
      problem.call "$name has no evidence for the bytes of the read-only clause (VeriFast, esbmc bytes, unreachable or bytes_assumed)"
      bytes = "none"
    if writers.contains name:
      if (writers[name].get "why" --if-absent=: "") == "": problem.call "$name: a byte writer needs its argument (why)"
    count.call "objects $objects"
    count.call "bytes $bytes"
    lines.add "      $(pad name 40) objects $(pad objects 12) bytes $(pad bytes 12) $(writers.contains name ? "writes bytes " : "")$where"
  mutant-sidecars := {}
  (table.get "mutants" --if-absent=: []).do: | mutant/string |
    at := -1
    run-lines.size.repeat: | i |
      if at < 0 and run-lines[i].starts-with "mutant $mutant ": at = i
    if at < 0:
      problem.call "no mutant $mutant in cxx/annotated/run.sh"
    else:
      words := run-lines[at].split " "
      sidecar := words.size > 2 ? words[2] : ""
      mutant-sidecars.add sidecar
      if not run-lines[at].contains "ro_kept": problem.call "the mutant $mutant does not expect a ro_kept error"
      covered := sidecar.ends-with ".render" ? "$(sidecar[..sidecar.size - ".render".size]).gen.c" : ""
      if proving-renderings.contains covered: proving-renderings.remove covered
  proving-renderings.do: | path |
    problem.call "$path proves the read-only clause but no mutant of `mutants` checks it"
  // The bytes: a mutant per rendering of `mutants` whose write of a
  // program-heap byte array fails for want of full permission.
  (table.get "byte_mutants" --if-absent=: []).do: | mutant/string |
    at := -1
    run-lines.size.repeat: | i |
      if at < 0 and run-lines[i].starts-with "mutant $mutant ": at = i
    if at < 0:
      problem.call "no mutant $mutant in cxx/annotated/run.sh"
    else:
      words := run-lines[at].split " "
      sidecar := words.size > 2 ? words[2] : ""
      if run-lines[at].contains "\"Assignment requires full permission\"":
        if mutant-sidecars.contains sidecar: mutant-sidecars.remove sidecar
      else if not (run-lines[at].contains "\"PASS\"" or run-lines[at].contains "\"No matching heap chunks: uchars\""):
        problem.call "the byte mutant $mutant expects neither the full-permission error, the content chunk's absence nor a pass"
  if half-held:
    mutant-sidecars.do: | sidecar |
      problem.call "$sidecar has a ro_kept mutant but no byte mutant of `byte_mutants` (\"Assignment requires full permission\")"
  get := : | key | counts.get key --if-absent=: 0
  if failures == 0:
    lines.do: print it
    print "ok    prim_readonly: $allowed.size primitives of the untrusted set; objects: $(get.call "objects verifast") verifast, $(get.call "objects esbmc") esbmc, $(get.call "objects unreachable") unreachable (Rust port), $(get.call "objects assumed") assumed; bytes: $(get.call "bytes verifast") verifast, $(get.call "bytes esbmc") esbmc, $(get.call "bytes unreachable") unreachable, $(get.call "bytes assumed") assumed ($writers.size write bytes of an existing object)"
  return failures

// The model's statement of the retry rule's class (a) (model/objects.render)
// and the lemmas that read it in the retry protocol's terms
// (model/retry.h); check-never-oom fails when they change.
NOT-OOM-MODEL ::= [
  "fixpoint bool not_oom(void *result) {\n  return is_smi_w((uword)result) || is_heap_w((uword)result) || (uword)result % 4 != 3 ||\n         (Program_FIRST_ERROR_INDEX <= (uword)result / 4 && (uword)result / 4 < Program_ROOT_COUNT &&\n          (uword)result / 4 != Program_ALLOCATION_FAILED_INDEX && (uword)result / 4 != Program_MALLOC_FAILED_INDEX &&\n          (uword)result / 4 != Program_CROSS_PROCESS_GC_INDEX);\n}",
  "fixpoint bool not_oom_in(list<void *> objs, void *result) {\n  return mem(result, objs) || not_oom(result);\n}",
]
NOT-OOM-LEMMAS ::= [
  "lemma void not_oom_no_retry(Program *prog, Object *raw)\n  requires [_]program(prog, ?ids) &*& error_roots_ok(drop(Program_FIRST_ERROR_INDEX, program_roots(prog))) == true &*&\n           not_oom(raw) == true;\n  ensures oom_error(prog, raw) == false;\n{",
  "lemma void not_oom_in_no_retry(Program *prog, Object *raw)\n  requires [?f]heap(?objs, ?H) &*& [_]program(prog, ?ids) &*&\n           error_roots_ok(drop(Program_FIRST_ERROR_INDEX, program_roots(prog))) == true &*& not_oom_in(objs, raw) == true;\n  ensures [f]heap(objs, H) &*& oom_error(prog, raw) == false;\n{",
]
// The model-checker statement (cxx/harness/oom_clean.h).
NOT-OOM-HARNESS ::= [
  "#define CXXV_NOT_OOM(result, what) CXXV_ASSERT(cxxv::not_oom_result(result), \"not_oom: \" what)",
  "inline bool not_oom_result(toit::Object* result) {\n  ::uword w = reinterpret_cast<::uword>(result);\n  if ((w & toit::Error::ERROR_TAG) != toit::Error::ERROR_TAG) return true;\n  ::uword index = w >> toit::Error::ERROR_SHIFT;\n  return index >= static_cast<::uword>(toit::Program::FIRST_ERROR_INDEX) &&\n         index < static_cast<::uword>(toit::Program::ROOT_COUNT) &&\n         index != static_cast<::uword>(toit::Program::ALLOCATION_FAILED_INDEX) &&\n         index != static_cast<::uword>(toit::Program::MALLOC_FAILED_INDEX) &&\n         index != static_cast<::uword>(toit::Program::CROSS_PROCESS_GC_INDEX);\n}",
]

/**
Checks the evidence for the retry rule's class (a) ([prim_retry] `a`: the
  primitives that never return an out-of-memory error, so no collection and
  retry follow their calls) and prints the tally, one line per primitive.

"verifast": every rendered definition of the primitive's body states
  `not_oom(result) == true` or `not_oom_in(OBJS, result) == true` in its
  ensures (model/objects.render; retry.h's not_oom_no_retry and
  not_oom_in_no_retry prove from it, with the loader's distinct error
  roots, that the result is no `oom_error`), a rendering is a `pass` entry
  of cxx/annotated/run.sh, and every such rendering is the sidecar of a
  run.sh `mutant` expecting "not_oom" (an out-of-memory error on some path).
"esbmc": an entry of `a_esbmc` (harness, jobs, mutant): the harness calls
  the primitive and states CXXV_NOT_OOM (cxx/harness/oom_clean.h), its
  jobs run at LP64 and ILP32 (not known no-verdicts), its mutant (a
  `cpp_violation`) expects a "not_oom: " property. "unreachable": the C++
  behind a port of [unreachable] (never called for untrusted code; the
  port's results complete the primitive, no retry). "textual": none of
  these, only the textual check of check-prim-retry (no allocating token
  in the body): listed, not a failure. A primitive with no evidence at all
  (its body fails the textual check too) fails.
*/
check-never-oom root/string table/Map? unreachable/Map? -> int:
  if not table or not unreachable:
    print "FAIL  no [prim_retry] or [unreachable] table"
    return 1
  failures := 0
  problem := : | message |
    failures++
    print "FAIL  never_oom: $message"
  repo := fs.dirname root
  run-sh := (file.read-contents "$root/cxx/annotated/run.sh").to-string
  run-lines := run-sh.split "\n"
  mc-jobs := "\n" + (file.read-contents "$root/cxx/annotated/model-check-jobs.sh").to-string
  model := (file.read-contents "$root/cxx/annotated/model/objects.render").to-string
  retry := (file.read-contents "$root/cxx/annotated/model/retry.h").to-string
  harness-h := (file.read-contents "$root/cxx/harness/oom_clean.h").to-string
  NOT-OOM-MODEL.do: if not model.contains it: problem.call "model/objects.render no longer defines `$(it[..it.index-of "{"].trim)` as checked"
  NOT-OOM-LEMMAS.do: if not retry.contains it: problem.call "model/retry.h: no proved lemma `$(it[..it.index-of "("])` as checked"
  NOT-OOM-HARNESS.do: if not harness-h.contains it: problem.call "cxx/harness/oom_clean.h no longer states `$((it.split "\n")[0])` as checked"
  sources := table["sources"]
  rendered := rendered-primitives root sources
  unreachable-names := {}
  unreachable["primitives"].do: unreachable-names.add it
  is-pass := : | path/string |
    found := false
    run-lines.do: | l/string |
      if not found and (l.contains " pass \"\" $path ") or (l.ends-with " pass \"\" $path"): found = true
    found
  // The renderings a not_oom mutant covers (its sidecar).
  mutant-renderings := {}
  run-lines.do: | l/string |
    if l.starts-with "mutant ":
      words := l.split " "
      if words.size > 4 and words[4] == "\"not_oom\"" and words[2].ends-with ".render":
        mutant-renderings.add "$(words[2][..words[2].size - ".render".size]).gen.c"
  esbmc := {:}
  (table.get "a_esbmc" --if-absent=: []).do: | e/Map | esbmc[e["name"]] = e
  a-names := {}
  (table.get "a" --if-absent=: []).do: a-names.add it
  esbmc.do --keys: | name | if not a-names.contains name: problem.call "a_esbmc: $name is not an (a) primitive"
  states-clause := : | ensures/string |
    found := ensures.contains "not_oom(result) == true"
    at := ensures.index-of "not_oom_in("
    if at >= 0:
      close := ensures.index-of ")" at
      if close > 0 and ensures[..close].ends-with ", result" and ensures[close..].starts-with ") == true": found = true
    found
  counts := {:}
  count := : | key | counts[key] = (counts.get key --if-absent=: 0) + 1
  lines := []
  textual := []
  a-names.do: | name/string |
    evidence := []
    where := ""
    defs := rendered.get name --if-absent=: []
    if not defs.is-empty:
      stating := defs.filter: | def/List |
        contract := def[1]
        at := contract.index-of "ensures"
        at >= 0 and (states-clause.call contract[at..])
      passing := defs.filter: is-pass.call it[0]
      if stating.size == defs.size and not passing.is-empty:
        evidence.add "verifast"
        stating.do: | def/List |
          where = def[0]
          if not mutant-renderings.contains def[0]:
            problem.call "$name: $def[0] proves not_oom but no mutant of cxx/annotated/run.sh (pattern \"not_oom\") checks it"
      else if not stating.is-empty:
        problem.call "$name: only some renderings state not_oom, or none is a `pass` entry of cxx/annotated/run.sh ($((defs.map: it[0]).join ", "))"
    if esbmc.contains name:
      e := esbmc[name]
      primitive := name[(name.index-of ".") + 1..]
      path := e.get "harness" --if-absent=: ""
      harness := path == "" or not file.is-file "$root/$path" ? null : (file.read-contents "$root/$path").to-string
      ok := true
      if not harness:
        problem.call "$name: no harness `$path`"
        ok = false
      else:
        if not harness.contains "primitive_$primitive(": problem.call "$name: $path does not call primitive_$primitive"
        if not harness.contains "CXXV_NOT_OOM": problem.call "$name: $path states no not_oom property (CXXV_NOT_OOM)"
      stem := fs.basename path
      if stem.ends-with ".cc": stem = stem[..stem.size - 3]
      jobs := e.get "jobs" --if-absent=: []
      if jobs.is-empty: problem.call "$name: an esbmc evidence names its jobs"
      jobs.do: | job |
        ["LP64", "ILP32"].do: | abi |
          if not (job-spawned run-sh job abi stem):
            problem.call "$name: no model-checker job $job/$abi of harness $stem in cxx/annotated/run.sh"
          if mc-jobs.contains "\nknown_noverdict $job/$abi ":
            problem.call "$name: $job/$abi is a known no-verdict job"
      mutant := e.get "mutant" --if-absent=: ""
      at := mutant == "" ? -1 : run-sh.index-of "cpp_violation $mutant "
      if at < 0:
        problem.call "$name: no mutant `$mutant` (cpp_violation) in cxx/annotated/run.sh"
      else if not (command-at run-sh at).contains "\"not_oom: ":
        problem.call "$name: the mutant $mutant does not expect a not_oom property"
      evidence.add "esbmc"
      if where == "": where = "$path ($(jobs.join ", "))"
    if unreachable-names.contains name:
      evidence.add "unreachable"
      if where == "": where = unreachable["list"]
    if evidence.is-empty:
      // The textual check (check-prim-retry: no allocating token in the
      // body) is all there is.
      module := name[..name.index-of "."]
      body := sources.contains module ? primitive-body (file.read-contents "$repo/$sources[module]").to-string name[(name.index-of ".") + 1..] : null
      if body and not (ALLOCATING-TOKENS.any: body.contains it):
        evidence.add "textual"
        textual.add name
      else:
        problem.call "$name is (a) but has no evidence: no not_oom proof (VeriFast, esbmc), not unreachable, and its body fails the textual check"
        evidence.add "none"
    count.call evidence[0]
    also := evidence.size > 1 ? " (also $(evidence[1..].join ", "))" : ""
    lines.add "      $(pad name 40) $(pad evidence[0] 12) $where$also"
  get := : | key | counts.get key --if-absent=: 0
  if failures == 0:
    lines.do: print it
    textual.do: print "note  never_oom: $it: textual evidence only"
    print "ok    never_oom: $a-names.size (a) primitives: $(get.call "verifast") verifast, $(get.call "esbmc") esbmc, $(get.call "unreachable") unreachable (Rust port), $(get.call "textual") textual only"
  return failures

/**
The number of calls `$name(` in $text: occurrences not preceded by a
  letter, digit or underscore (`process(` but not `object_process(`).
*/
count-calls text/string name/string -> int:
  needle := "$name("
  count := 0
  from := 0
  while true:
    at := text.index-of needle from
    if at < 0: return count
    c := at == 0 ? ' ' : (text.at --raw (at - 1))
    if not ('a' <= c <= 'z' or 'A' <= c <= 'Z' or '0' <= c <= '9' or c == '_'): count++
    from = at + 1

/** $s padded with spaces to $width characters. */
pad s/string width/int -> string:
  return s.size >= width ? s : s + (" " * (width - s.size))

/**
The lemma prototypes (`lemma ... NAME(...);`, no body) of the VeriFast
  files under $dir: a map from the file (relative to $dir) to the names.
*/
lemma-prototypes dir/string --suffix/string -> Map:
  result := {:}
  (files-under dir).do: | path/string |
    if path.ends-with suffix:
      names := []
      ((file.read-contents "$dir/$path").to-string.split "\n").do: | line/string |
        l := line.trim
        if (l.starts-with "lemma ") or (l.starts-with "lemma_auto "):
          paren := l.index-of "("
          if paren > 0 and l.ends-with ");":
            names.add (l[..paren].split " ").last
      if not names.is-empty: result[path] = names
  return result

/** The lemmas with a body (`lemma ... NAME(...)` not ending with `;`) of the C files under $dir. */
proved-lemmas dir/string -> Set:
  result := {}
  (files-under dir).do: | path/string |
    if path.ends-with ".c" or path.ends-with ".gh":
      ((file.read-contents "$dir/$path").to-string.split "\n").do: | line/string |
        l := line.trim
        if ((l.starts-with "lemma ") or (l.starts-with "lemma_auto ")) and not l.ends-with ";":
          paren := l.index-of "("
          if paren > 0: result.add (l[..paren].split " ").last
  return result

files-under dir/string -> List:
  result := []
  stream := directory.DirectoryStream dir
  while entry := stream.next:
    if file.is-directory "$dir/$entry":
      (files-under "$dir/$entry").do: result.add "$entry/$it"
    else:
      result.add entry
  stream.close
  return result

/**
Checks the [[assumption]] table: each named lemma is a prototype (no
  body) of its rendering with the contract of the table (an assumption
  with an empty rendering is a C++ obligation without a VeriFast side,
  stated in words: only listed). Every bodiless
  lemma of a rendering (`*.gen.c`) must be listed; every lemma prototype
  of a header must be proved in some C or ghost file of the matrix.
*/
check-assumptions root/string assumptions/List -> int:
  failures := 0
  dir := "$root/cxx/annotated"
  listed := {}
  assumptions.do: | a/Map |
    listed.add a["name"]
    if a["rendering"] == "":
      // A C++ obligation with no VeriFast side (no lemma to compare):
      // listed for review only.
      print "ok    assumption $a["name"] (not rendered: reviewed)"
      continue.do
    problems := []
    e := catch:
      lines := (file.read-contents "$root/$a["rendering"]").to-string.split "\n"
      at := -1
      lines.size.repeat: if at < 0 and (lines[it].trim.starts-with "lemma ") and (lines[it].contains " $a["name"]("): at = it
      if at < 0: throw "no lemma $a["name"]"
      if not lines[at].trim.ends-with ";": problems.add "lemma $a["name"] has a body: not an assumption"
      // The clauses: `requires ...;` then `ensures ...;`, each possibly
      // over several lines.
      text := []
      i := at + 1
      ends := 0
      while i < lines.size and ends < 2:
        text.add lines[i]
        if lines[i].trim.ends-with ";": ends++
        i++
      while i < lines.size and lines[i].trim == "": i++
      if i < lines.size and lines[i].trim.starts-with "{": problems.add "lemma $a["name"] has a body: not an assumption"
      clauses := normalize (text.join " ")
      ["requires", "ensures"].do: | kind |
        k := clauses.index-of "$kind "
        if k < 0: throw "no $kind"
        stop := clauses.index-of ";" k
        have := split-top clauses[k + kind.size + 1..stop] "&*&"
        want := split-top a[kind] "&*&"
        if not (same want have):
          problems.add "$kind of $a["name"]:\n      table:  $(want.join " &*& ")\n      source: $(have.join " &*& ")"
    if e: problems.add "reading $a["rendering"]: $e"
    if problems.is-empty:
      print "ok    assumption $a["name"] ($a["rendering"])"
    else:
      failures++
      print "FAIL  assumption $a["name"]:"
      problems.do: print "    $it"
  // The renderings, and the ghost headers they include (a bodiless lemma
  // there is an axiom as well).
  [".gen.c", ".gh"].do: | suffix |
    (lemma-prototypes dir --suffix=suffix).do: | path/string names/List |
      names.do: | name/string |
        if not listed.contains name:
          failures++
          print "FAIL  unlisted assumption: bodiless lemma $name in cxx/annotated/$path (CONTRACTS.toml [[assumption]])"
  proved := proved-lemmas dir
  (lemma-prototypes dir --suffix=".h").do: | path/string names/List |
    names.do: | name/string |
      if not proved.contains name:
        failures++
        print "FAIL  unproved lemma prototype $name in cxx/annotated/$path"
  return failures
