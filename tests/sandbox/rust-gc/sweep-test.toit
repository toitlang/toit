// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests the proved collector's sweeping full collection (CMake
  TOIT_SANDBOX_RUST_GC_SWEEP, TOIT_SANDBOX_GC=rust-sweep[-all];
  verified/gc/SWEEP.md, src/sandbox_gc.cc SandboxRustCollector::apply_sweep
  and TwoSpaceHeap::rust_sweep_decide) in the verify mode
  (TOIT_SANDBOX_GC_VERIFY=1: after each sweep every kept page is walked
  object by object to its top, the fillers are the waste, every reference is
  a kept object, and the reachability walk reaches exactly the kept objects).
  The collections are read from the trace (TOIT_SANDBOX_GC_SWEEP_TRACE=1).

The scenarios, each a run of the program below:
  kinds     a heap of interleaved live and dead objects of every kind
            (arrays, large arrays, byte arrays, strings, maps, sets, floats,
            large integers, instances, lambdas, task stacks), a part of the
            live set replaced in every round, the contents checked;
  weak      weak maps and finalizers across sweeps: the values held stay,
            the others go, every dead object's finalizer runs once;
  stack     a task's stack grown deep and back while the heap is swept and
            compacted (sweeps shrink no stack, compactions do);
  sequence  a sweep, then a compaction by the waste trigger, then a sweep;
  quota     a sandbox near its heap quota with fragmented pages: with the
            waste trigger off, the policy compacts at the quota, and the
            program fits as it does with the compacting collector alone;
            one that does not fit after a compaction is refused with both;
  mark      the bound rule (TOIT_SANDBOX_GC_BOUND_RULE, verified/gc/
            DEVICE-GEN.md stage 11): the kinds scenario in a trusted heap
            while the (simulated) system heap is below the growth mark:
            under rule 0 every collection compacts at the bound; under the
            default rule the waste rule decides for the program's heap and
            the trace names the relaxed decisions; the system process's
            heap keeps the bound unless its old pages' tails count as waste
            (review of the bound rule, A6): with
            TOIT_SANDBOX_GC_WASTE_TAILS=2 no collection compacts at the
            bound.
Registered only with TOIT_SANDBOX_RUST_GC_SWEEP.
*/

import expect show *
import host.os
import ..sandbox-util show *

PROGRAM ::= """
import monitor
import system
import system.containers

// The recursion depths in percent of their full depth (the third argument;
// 100 by default).
depth-percent_ := 100

scaled n/int -> int:
  return n * depth-percent_ / 100

class Point:
  x/int
  y/int
  constructor .x .y:

pinned_ := []

make kind/int i/int -> any:
  k := kind % 11
  if k == 0: return List 4: i + it
  if k == 1: return List 3000: i
  if k == 2: return ByteArray 24: i & 0xff
  if k == 3: return ByteArray 5000: i & 0xff
  if k == 4: return "s-\$i"
  if k == 5: return "long string \$i " * 40
  if k == 6: return {"a": i, "b": "\$i"}
  if k == 7: return {i, i + 1, i + 2}
  if k == 8: return i * 1.5
  if k == 9: return 0x4000_0000_0000_0000 + i
  return Point i (i + 1)

check-value kind/int i/int value -> none:
  k := kind % 11
  if k == 0: if value[3] != i + 3: throw "list \$i"
  if k == 1: if value.size != 3000 or value[2999] != i: throw "large list \$i"
  if k == 2: if value[23] != (i & 0xff): throw "bytes \$i"
  if k == 3: if value.size != 5000 or value[4999] != (i & 0xff): throw "large bytes \$i"
  if k == 4: if value != "s-\$i": throw "string \$i"
  if k == 5: if value.size != ("long string \$i ").size * 40: throw "long string \$i"
  if k == 6: if value["a"] != i or value["b"] != "\$i": throw "map \$i"
  if k == 7: if not value.contains i + 2: throw "set \$i"
  if k == 8: if value != i * 1.5: throw "float \$i"
  if k == 9: if value != 0x4000_0000_0000_0000 + i: throw "large int \$i"
  if k == 10: if value.y != i + 1: throw "point \$i"

recurse depth/int latch/monitor.Latch -> int:
  if depth == 0:
    latch.get
    return 0
  return 1 + (recurse depth - 1 latch)

kinds rounds/int -> none:
  live := List 3000
  live.size.repeat: live[it] = make it it
  latches := []
  results := []
  // Task stacks: some stay blocked deep in a recursion, others end.
  8.repeat: | t |
    latch := monitor.Latch
    latches.add latch
    task:: results.add (recurse (scaled 50 + t * 20) latch)
  rounds.repeat: | round |
    // Garbage interleaved with replacements of an eighth of the live set.
    live.size.repeat: | i |
      garbage := make (i + round) i
      if (i + round) % 8 == 0:
        live[i] = make (i + 3 * round) (i + round)
    live.size.repeat: | i |
      if (i + round) % 8 == 0: check-value (i + 3 * round) (i + round) live[i]
    // A lambda capturing live data.
    f := :: live.size + round
    if f.call != live.size + round: throw "lambda"
    if round == rounds / 2:
      // Half of the tasks end: their stacks die.
      4.repeat: latches[it].set it
  latches.do: | latch | if not latch.has-value: latch.set 0
  while results.size < 8: sleep --ms=1
  print "kinds OK \$results.size"

finalized_ := 0
added_ := 0

// The weak map's values and the finalized objects are made here, so that no
// stack slot of the caller holds one.
populate-weak map/Map round/int -> none:
  100.repeat: | i |
    value := "v \$round \$i"
    if i % 2 == 0: pinned_.add value
    map[i] = value
  // Finalizers: half of the objects stay.
  50.repeat: | i |
    o := Point round i
    add-finalizer o:: finalized_++
    added_++
    if i % 2 == 0: pinned_.add o

weak rounds/int -> none:
  maps := []
  rounds.repeat: | round |
    map := Map.weak
    maps.add map
    populate-weak map round
    // Garbage, so that collections happen.
    2000.repeat: List 20
    system.process-stats --gc
    // The values held stay (in this round's map and in every earlier one);
    // the others are zapped (null) or gone.
    maps.size.repeat: | r |
      100.repeat: | i |
        if i % 2 == 0 and maps[r][i] != "v \$r \$i": throw "weak value lost"
        if i % 2 == 1 and (maps[r].get i) != null: throw "weak value kept"
  pinned_ = []
  3.repeat:
    system.process-stats --gc
    sleep --ms=100
  if finalized_ != added_: throw "finalized \$finalized_ of \$added_"
  print "weak OK \$finalized_"

stack rounds/int -> none:
  depths := 0
  rounds.repeat: | round |
    latch := monitor.Latch
    done := monitor.Latch
    task::
      done.set (recurse (scaled 300) latch)
    3000.repeat: List 30
    latch.set 0
    depths += done.get
    3000.repeat: List 30
  print "stack OK \$depths"

sequence rounds/int -> none:
  kept := List 4000: "keep \$it"
  rounds.repeat: | round |
    4000.repeat: | i |
      g := List 10
      if (i + round) % 16 == 0: kept[i] = "keep \$i \$round"
  print "sequence OK \$kept.size"

// In the sandbox: [chunks] live chunks of 1 KB after a fragmented phase.
quota chunks/int -> none:
  fragments := []
  20_000.repeat: fragments.add (ByteArray 64)
  // Every other fragment dies: half of their pages' words are waste after a
  // sweep.
  half := []
  fragments.size.repeat: if it % 2 == 0: half.add fragments[it]
  fragments = []
  live := []
  exception := catch:
    chunks.repeat: live.add (ByteArray 1_000)
  size := live.size
  kept := half.size
  live = []  // Printing allocates.
  half = []
  print "quota \$(exception or "fits") \$size \$kept"

main args:
  if args is Map:
    quota args["chunks"]
    return
  what := args[0]
  rounds := int.parse args[1]
  if args.size > 2: depth-percent_ = int.parse args[2]
  if what == "kinds": kinds rounds
  if what == "weak": weak rounds
  if what == "stack": stack rounds
  if what == "sequence": sequence rounds
  if what == "quota":
    container := containers.start containers.current {"chunks": rounds}
        --untrusted
        --quotas={"heap": 3_000_000}
    container.wait
"""

BASE-ENV ::= {
  "TOIT_BYTECODE_FORMAT": "2",
  "TOIT_V2_UNCHECKED": "0",
  "TOIT_SANDBOX_GC_VERIFY": "1",
  "TOIT_SANDBOX_GC_SWEEP_TRACE": "1",
  // The scenarios choose their decisions: none forced by the caller (an
  // empty value is refused by pipe.fork; "none" is no force value).
  "TOIT_SANDBOX_GC_SWEEP_FORCE": "none",
}

main args:
  toit-run := args[0]
  with-tmp-directory: | dir |
    source := "$dir/sweep-main.toit"
    write-file source PROGRAM
    test-kinds toit-run source
    test-weak toit-run source
    test-stack toit-run source
    test-sequence toit-run source
    test-quota toit-run source
    test-mark toit-run source
  print "sweep-test OK"

// The recursion depths of the program in percent of their full depth:
// TOIT_TEST_DEPTH_PERCENT (tests/sandbox/CMakeLists.txt: 20 on the 32-bit
// host build with 4 kB pages, whose stack, one page, holds about 140
// frames), 100 by default.
DEPTH-PERCENT ::= depth-percent-from-env

depth-percent-from-env -> int:
  percent := os.env.get "TOIT_TEST_DEPTH_PERCENT"
  return percent ? int.parse percent : 100

scaled n/int -> int:
  return n * DEPTH-PERCENT / 100

/// Runs the program with [what] [rounds] and the environment; returns the
/// output's lines.
run toit-run/string source/string what/string rounds/int env/Map --flags/List=[] -> List:
  environment := BASE-ENV.copy
  env.do: | key value | environment[key] = value
  result := run-process [toit-run] + flags + [source, what, "$rounds", "$DEPTH-PERCENT"] --timeout-ms=300_000 --environment=environment
  if result.exit-code != 0: print result.output
  expect-equals 0 result.exit-code
  return result.output.split "\n"

collections lines/List -> List:
  return lines.filter: it.starts-with "[rust-sweep] "

count lines/List kind/string -> int:
  return (lines.filter: it.starts-with "[rust-sweep] $kind").size

test-kinds toit-run/string source/string -> none:
  lines := run toit-run source "kinds" 12 {
    "TOIT_SANDBOX_GC": "rust-sweep-all",
    "TOIT_SANDBOX_GC_SWEEP_MIN_KB": "0",
  }
  expect (lines.any: it.starts-with "kinds OK 8")
  sweeps := (collections lines).filter: it.starts-with "[rust-sweep] sweep"
  print "kinds: $sweeps.size sweeps, $(count lines "compact") compactions"
  expect sweeps.size > 0
  // Some sweep left fillers below a top.
  expect (sweeps.any: not it.contains "waste_kb=0 ")

test-weak toit-run/string source/string -> none:
  lines := run toit-run source "weak" 10 {
    "TOIT_SANDBOX_GC": "rust-sweep-all",
    "TOIT_SANDBOX_GC_SWEEP_FORCE": "sweep",
  }
  expect (lines.any: it.starts-with "weak OK")
  print "weak: $(count lines "sweep") sweeps, $(count lines "compact") compactions"
  expect (count lines "sweep") > 0

test-stack toit-run/string source/string -> none:
  lines := run toit-run source "stack" 6 {
    "TOIT_SANDBOX_GC": "rust-sweep-all",
    "TOIT_SANDBOX_GC_SWEEP_MIN_KB": "0",
    "TOIT_SANDBOX_GC_SWEEP_WASTE_DIV": "1000",
  }
  expect (lines.any: it.starts-with "stack OK $(6 * (scaled 300))")
  print "stack: $(count lines "sweep") sweeps, $(count lines "compact") compactions"
  expect (count lines "sweep") > 0
  expect (count lines "compact") > 0

test-sequence toit-run/string source/string -> none:
  lines := run toit-run source "sequence" 40 {
    "TOIT_SANDBOX_GC": "rust-sweep-all",
    "TOIT_SANDBOX_GC_SWEEP_MIN_KB": "0",
  }
  expect (lines.any: it.starts-with "sequence OK")
  // A sweep, a compaction by the waste trigger, a sweep, in this order.
  state := 0
  (collections lines).do: | line/string |
    if state == 0 and line.starts-with "[rust-sweep] sweep": state = 1
    else if state == 1 and line.starts-with "[rust-sweep] compact reason=waste": state = 2
    else if state == 2 and line.starts-with "[rust-sweep] sweep": state = 3
  print "sequence: $(count lines "sweep") sweeps, $(count lines "compact reason=waste") by the waste trigger"
  expect-equals 3 state

test-quota toit-run/string source/string -> none:
  sweep-env := {
    "TOIT_SANDBOX_GC": "rust-sweep",
    "TOIT_SANDBOX_GC_SWEEP_MIN_KB": "0",
    "TOIT_SANDBOX_GC_SWEEP_WASTE_DIV": "0",
  }
  compact-env := { "TOIT_SANDBOX_GC": "rust-inplace" }
  // Fits after a compaction: with the waste trigger off, the policy
  // compacts at the quota (or on try-hard) before refusing.
  FITS := 1_900
  fits-sweep := run toit-run source "quota" FITS sweep-env
  fits-compact := run toit-run source "quota" FITS compact-env
  expect (fits-compact.any: it.starts-with "quota fits $FITS")
  expect (fits-sweep.any: it.starts-with "quota fits $FITS")
  at-bound := (collections fits-sweep).filter: | line/string |
    line.starts-with "[rust-sweep] compact reason=quota" or line.starts-with "[rust-sweep] compact reason=hard"
  print "quota: $(count fits-sweep "sweep") sweeps, $at-bound.size compactions at the quota or trying hard"
  expect (count fits-sweep "sweep") > 0
  expect at-bound.size > 0
  // Does not fit even compacted: refused with both.
  TOO-BIG := 4_000
  big-sweep := run toit-run source "quota" TOO-BIG sweep-env
  big-compact := run toit-run source "quota" TOO-BIG compact-env
  print "quota: $(fits-sweep.filter: it.starts-with "quota ") $(fits-compact.filter: it.starts-with "quota ")"
  print "quota: $(big-sweep.filter: it.starts-with "quota ") $(big-compact.filter: it.starts-with "quota ")"
  refused-sweep := big-sweep.filter: it.starts-with "quota ALLOCATION_FAILED "
  refused-compact := big-compact.filter: it.starts-with "quota ALLOCATION_FAILED "
  expect-equals 1 refused-compact.size
  expect-equals 1 refused-sweep.size
  // Refused right after a try-hard compaction, so the sweep's waste costs
  // no live data: refused at the compacting collector's step up to the
  // pages' tails, which depend on the order the compaction packs the live
  // objects in, and the sweeps changed it (SWEEP.md 6.1: the step may
  // differ by page-tail packing; 64-bit hosts: the same step, the 32-bit
  // host build: one step earlier, 2156 against 2157). 1 % as in
  // evacuate-test's quota scenario. Sweeps instead of the compactions at
  // the quota and when trying hard refuse far earlier (a mutant on the
  // 32-bit build: the fit above fails; sweep-refusal-test's object path
  // is refused at 1357 against 2157); sweeps instead of the try-hard
  // compactions alone refuse at about the same step (the quota rule still
  // compacts), which only the trace shows.
  expect (count big-sweep "compact reason=hard") > 0
  m := int.parse (refused-compact[0].split " ")[2]
  at := int.parse (refused-sweep[0].split " ")[2]
  expect (at - m).abs * 100 <= m
  expect-equals (refused-compact[0].split " ")[3] (refused-sweep[0].split " ")[3]

// The simulated system heap (1 MB) is below the growth mark (floor and
// growth headroom 1 MB each) from the start, so every full collection of
// the trusted heap is one below the mark.
MARK-FLAGS ::= ["-Xsandbox_system_heap=1000000", "-Xsandbox_heap_floor=1000000", "-Xsandbox_growth_headroom=1000000"]

test-mark toit-run/string source/string -> none:
  env := {
    "TOIT_SANDBOX_GC": "rust-sweep-all",
    "TOIT_SANDBOX_GC_SWEEP_MIN_KB": "0",
  }
  old-env := env.copy
  old-env["TOIT_SANDBOX_GC_BOUND_RULE"] = "0"
  old := run toit-run source "kinds" 12 old-env --flags=MARK-FLAGS
  new := run toit-run source "kinds" 12 env --flags=MARK-FLAGS
  tails-env := env.copy
  tails-env["TOIT_SANDBOX_GC_WASTE_TAILS"] = "2"
  tails := run toit-run source "kinds" 12 tails-env --flags=MARK-FLAGS
  expect (old.any: it.starts-with "kinds OK 8")
  expect (new.any: it.starts-with "kinds OK 8")
  expect (tails.any: it.starts-with "kinds OK 8")
  relaxed := new.filter: it.starts-with "[rust-sweep-relaxed] mark"
  print "mark: rule 0 $(count old "sweep") sweeps, $(count old "compact reason=bound") at the bound; default rule $(count new "sweep") sweeps, $(count new "compact reason=bound") at the bound, $relaxed.size relaxed; with WASTE_TAILS=2 $(count tails "sweep") sweeps, $(count tails "compact reason=bound") at the bound"
  // Rule 0: below the growth mark every collection compacts.
  expect-equals 0 (count old "sweep")
  expect (count old "compact reason=bound") > 0
  expect (old.every: not it.starts-with "[rust-sweep-relaxed]")
  // The default rule: the mark is no bound for the program's (trusted)
  // heap; the system process's heap keeps it (its tails do not count).
  expect (count new "compact reason=bound") < (count old "compact reason=bound")
  expect (count new "sweep") > 0
  expect relaxed.size > 0
  // WASTE_TAILS=2 without generations (rust-sweep-all): the waste rule
  // counts no tails, so the system process's heap keeps its exception and
  // compacts at the mark as with the default (since 2026-12-20: before,
  // the knob alone lifted the exception and no heap compacted there).
  // The two runs may differ by a collection or two: how often the system
  // process collects depends on the scheduling (seen under load: 17 and 18).
  expect ((count new "compact reason=bound") - (count tails "compact reason=bound")).abs <= 2
  expect (count tails "compact reason=bound") > 0
  expect (count tails "sweep") > 0
