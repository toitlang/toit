// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests the proved collector's evacuating full collection (CMake
  TOIT_SANDBOX_RUST_GC_EVACUATE, TOIT_SANDBOX_GC=rust-evacuate[-all];
  verified/gc/EVACUATE.md, src/sandbox_gc.cc SandboxRustCollector::add_targets,
  its evacuation branch, apply_sweep and TwoSpaceHeap::rust_sweep_decide) in
  the verify mode (TOIT_SANDBOX_GC_VERIFY=1: after each sweep or evacuation
  every page is walked object by object to its top, the fillers are the
  waste, every reference is the start of a kept object below a top (so none
  points into an evacuated page, whose top is 0), the reachability walk
  reaches exactly the kept objects; after an evacuation the target pages are
  dense, their tops add up to the words moved, at most the budget, and the
  evacuated pages have top 0). The collections are read from the trace
  (TOIT_SANDBOX_GC_SWEEP_TRACE=1).

The scenarios, each a run of the program below:
  kinds     a heap of interleaved live and dead objects of every kind
            (arrays, large arrays, byte arrays, strings, maps, sets, floats,
            large integers, instances, lambdas, task stacks), a part of the
            live set replaced in every round, the contents checked; every
            collection evacuates (TOIT_SANDBOX_GC_SWEEP_FORCE=evacuate);
            once more with the trusted heaps' page pool (target pages from
            the pool, with old contents);
  weak      weak maps and finalizers across evacuations: the values held
            stay (and move), the others go, every dead object's finalizer
            runs once;
  deep      tasks blocked deep in recursions (stacks of several kB, each
            evacuated whole) while every collection evacuates;
  policy    the default policy on a growing fragmented heap: sweeps, and
            evacuations when the waste reaches 1/32 of the kept pages;
  sequence  in a sandbox growing until its heap quota refuses it: a sweep,
            an evacuation, a sweep, a compaction (at the quota or trying
            hard), in this order;
  quota     a sandbox near its heap quota with fragmented pages, the
            waste compaction off: the program fits as with the compacting
            collector; one that does not fit is refused at the compacting
            collector's step when target pages are added but nothing moves
            (they are admitted against the quota), and within 1 % of it, after
            a try-hard compaction, when objects moved (the compaction packs
            them in an order the evacuations changed);
  floor     a sandbox on a simulated system heap with a floor, every
            collection adding the target pages it can get: they leave the
            growth mark plus the start bytes free (the margin), and without
            start bytes they go beyond that bound.
Registered only with TOIT_SANDBOX_RUST_GC_EVACUATE. The refusal paths one by
  one: evacuate-refusal-test.toit.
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
  // A local that must survive the collections of the blocked task.
  marker := "depth \$depth"
  result := 1 + (recurse depth - 1 latch)
  if marker != "depth \$depth": throw "stack slot \$depth"
  return result

kinds rounds/int -> none:
  live := List 3000
  live.size.repeat: live[it] = make it it
  latches := []
  results := []
  8.repeat: | t |
    latch := monitor.Latch
    latches.add latch
    task:: results.add (recurse (scaled 50 + t * 20) latch)
  rounds.repeat: | round |
    live.size.repeat: | i |
      garbage := make (i + round) i
      if (i + round) % 8 == 0:
        live[i] = make (i + 3 * round) (i + round)
    live.size.repeat: | i |
      if (i + round) % 8 == 0: check-value (i + 3 * round) (i + round) live[i]
    // Every entry, not only the replaced ones, survives the moves.
    live.size.repeat: | i |
      if (i + round) % 8 != 0 and live[i] == null: throw "lost \$i"
    f := :: live.size + round
    if f.call != live.size + round: throw "lambda"
    if round == rounds / 2:
      4.repeat: latches[it].set it
  latches.do: | latch | if not latch.has-value: latch.set 0
  while results.size < 8: sleep --ms=1
  expected := 0
  8.repeat: expected += scaled 50 + it * 20
  sum := 0
  results.do: sum += it
  if sum != expected: throw "depths \$sum"
  print "kinds OK \$results.size"

finalized_ := 0
added_ := 0

populate-weak map/Map round/int -> none:
  100.repeat: | i |
    value := "v \$round \$i"
    if i % 2 == 0: pinned_.add value
    map[i] = value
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
    2000.repeat: List 20
    system.process-stats --gc
    maps.size.repeat: | r |
      100.repeat: | i |
        if i % 2 == 0 and maps[r][i] != "v \$r \$i": throw "weak value lost"
        if i % 2 == 1 and (maps[r].get i) != null: throw "weak value kept"
  // The pinned finalizable objects kept their fields across the moves.
  pinned_.do: | o | if o is Point and o.y >= 50: throw "point moved wrongly"
  pinned_ = []
  3.repeat:
    system.process-stats --gc
    sleep --ms=100
  if finalized_ != added_: throw "finalized \$finalized_ of \$added_"
  print "weak OK \$finalized_"

deep rounds/int -> none:
  depths := 0
  rounds.repeat: | round |
    latches := []
    dones := []
    4.repeat: | t |
      latch := monitor.Latch
      done := monitor.Latch
      latches.add latch
      dones.add done
      task:: done.set (recurse (scaled 150 + 50 * t) latch)
    3000.repeat: List 30
    latches.do: it.set 0
    dones.do: depths += it.get
    3000.repeat: List 30
  print "deep OK \$depths"

policy rounds/int -> none:
  kept := List 6000: "keep \$it"
  rounds.repeat: | round |
    6000.repeat: | i |
      g := List 10
      if (i + round) % 16 == 0: kept[i] = "keep \$i \$round"
  kept.size.repeat: | i |
    if not kept[i].starts-with "keep \$i": throw "kept \$i"
  print "policy OK \$kept.size"

// In the sandbox: a fragmented phase, then growth to [chunks] live chunks of
// 1 KB, each checked at the end.
quota chunks/int -> none:
  fragments := []
  20_000.repeat: fragments.add (ByteArray 64)
  half := []
  fragments.size.repeat: if it % 2 == 0: half.add fragments[it]
  fragments = []
  live := []
  exception := catch:
    chunks.repeat: | i |
      bytes := ByteArray 1_000
      bytes[0] = i & 0xff
      live.add bytes
  size := live.size
  live.size.repeat: | i | if live[i][0] != (i & 0xff): throw "chunk \$i"
  half.size.repeat: | i | if half[i].size != 64: throw "fragment \$i"
  kept := half.size
  live = []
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
  if what == "deep": deep rounds
  if what == "policy": policy rounds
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

FORCED ::= {
  "TOIT_SANDBOX_GC": "rust-evacuate-all",
  "TOIT_SANDBOX_GC_SWEEP_FORCE": "evacuate",
  "TOIT_SANDBOX_GC_SWEEP_MIN_KB": "0",
}

main args:
  toit-run := args[0]
  with-tmp-directory: | dir |
    source := "$dir/evacuate-main.toit"
    write-file source PROGRAM
    test-kinds toit-run source
    test-weak toit-run source
    test-deep toit-run source
    test-policy toit-run source
    test-sequence toit-run source
    test-quota toit-run source
    test-floor toit-run source
  print "evacuate-test OK"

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

// The evacuations that moved something into target pages the glue added.
moving lines/List -> int:
  return (lines.filter: | line/string |
    line.starts-with "[rust-sweep] evacuate" and not line.contains "moved_kb=0 " and not line.ends-with "targets=0").size

summary lines/List kind/string -> string:
  return "$(count lines "sweep") sweeps, $(count lines "evacuate") evacuations ($(moving lines) moving), $(count lines "compact") compactions"

test-kinds toit-run/string source/string -> none:
  lines := run toit-run source "kinds" 12 FORCED
  expect (lines.any: it.starts-with "kinds OK 8")
  print "kinds: $(summary lines "kinds")"
  expect-equals 0 (count lines "sweep")
  expect (moving lines) > 0
  // The same with the trusted heaps' page pool (the program runs in the
  // trusted main process): freed pages go to the pool and target pages come
  // from it first, with their old contents (the sentinel at their start is
  // all the collector needs; the verify mode walks the result).
  pool-env := FORCED.copy
  pool-env["TOIT_SANDBOX_GC_TRUSTED_RETAIN_PAGES"] = "16"
  pool-lines := run toit-run source "kinds" 12 pool-env
  expect (pool-lines.any: it.starts-with "kinds OK 8")
  print "kinds with the page pool: $(summary pool-lines "kinds")"
  expect (moving pool-lines) > 0

test-weak toit-run/string source/string -> none:
  lines := run toit-run source "weak" 10 FORCED
  expect (lines.any: it.starts-with "weak OK")
  print "weak: $(summary lines "weak")"
  expect (count lines "evacuate") > 0
  expect (moving lines) > 0

test-deep toit-run/string source/string -> none:
  lines := run toit-run source "deep" 6 FORCED
  // 6 rounds of 4 tasks recursing 150, 200, 250 and 300 deep (scaled).
  expected := 0
  4.repeat: expected += 6 * (scaled 150 + 50 * it)
  expect (lines.any: it.starts-with "deep OK $expected")
  print "deep: $(summary lines "deep")"
  expect (moving lines) > 0

test-policy toit-run/string source/string -> none:
  lines := run toit-run source "policy" 40 {
    "TOIT_SANDBOX_GC": "rust-evacuate-all",
    "TOIT_SANDBOX_GC_SWEEP_MIN_KB": "0",
  }
  expect (lines.any: it.starts-with "policy OK")
  print "policy: $(summary lines "policy")"
  expect (count lines "sweep") > 0
  expect (moving lines) > 0
  // The waste trigger evacuates; it does not compact while pages can be had.
  expect-equals 0 (count lines "compact reason=waste")


// A collection every 8 pages (TOIT_SANDBOX_GC_BUDGET) in the quota
// scenarios, so that some happen below the quota, where an evacuation can
// add target pages; the others happen at the quota, where the policy
// compacts.
QUOTA-ENV ::= {
  "TOIT_SANDBOX_GC": "rust-evacuate",
  "TOIT_SANDBOX_GC_SWEEP_MIN_KB": "0",
  "TOIT_SANDBOX_GC_BUDGET": "8",
}

test-sequence toit-run/string source/string -> none:
  // More chunks than fit (as test-quota's TOO-BIG), so that the heap
  // reaches its quota on every word size and page size, where the policy
  // compacts: 2,000 chunks reached it on 64-bit hosts only (the 32-bit
  // build's heap stayed below it and never compacted).
  lines := run toit-run source "quota" 4_000 QUOTA-ENV
  refused-at lines
  // A sweep, an evacuation, a sweep, a compaction, in this order.
  state := 0
  (collections lines).do: | line/string |
    if state == 0 and line.starts-with "[rust-sweep] sweep": state = 1
    else if state == 1 and line.starts-with "[rust-sweep] evacuate": state = 2
    else if state == 2 and line.starts-with "[rust-sweep] sweep": state = 3
    else if state == 3 and line.starts-with "[rust-sweep] compact": state = 4
  print "sequence: $(summary lines "quota")"
  expect-equals 4 state
  expect (moving lines) > 0

refused-at lines/List -> int:
  refused := lines.filter: it.starts-with "quota ALLOCATION_FAILED "
  expect-equals 1 refused.size
  return int.parse (refused[0].split " ")[2]

test-quota toit-run/string source/string -> none:
  evac-env := QUOTA-ENV.copy
  evac-env["TOIT_SANDBOX_GC_SWEEP_WASTE_DIV"] = "0"
  compact-env := { "TOIT_SANDBOX_GC": "rust-inplace", "TOIT_SANDBOX_GC_BUDGET": "8" }
  FITS := 1_900
  fits-evac := run toit-run source "quota" FITS evac-env
  fits-compact := run toit-run source "quota" FITS compact-env
  expect (fits-compact.any: it.starts-with "quota fits $FITS")
  expect (fits-evac.any: it.starts-with "quota fits $FITS")
  print "quota: $(summary fits-evac "quota")"
  expect (moving fits-evac) > 0
  TOO-BIG := 4_000
  m := refused-at (run toit-run source "quota" TOO-BIG compact-env)
  // Target pages added at every collection the policy leaves to the waste
  // rule, but nothing evacuated (no page qualifies): the verify mode checks
  // that they were admitted against the quota; refused near the compacting
  // collector's step (see below).
  admit-env := evac-env.copy
  admit-env["TOIT_SANDBOX_GC_SWEEP_FORCE"] = "evacuate"
  admit-env["TOIT_SANDBOX_GC_EVAC_MAXOCC"] = "0"
  admit-lines := run toit-run source "quota" TOO-BIG admit-env
  admitted := refused-at admit-lines
  expect (admit-lines.any: it.starts-with "[rust-sweep] evacuate" and not it.ends-with "targets=0")
  expect (admitted - m).abs * 100 <= m
  // The policy: refused right after a try-hard compaction, near the
  // compacting collector's step; not exactly at it when objects moved (the
  // compaction packs the live objects in their address order, which the
  // evacuations changed, so the pages' tails differ: EVACUATE.md section 9).
  big-lines := run toit-run source "quota" TOO-BIG evac-env
  big := refused-at big-lines
  expect (count big-lines "compact reason=hard") > 0
  print "quota: compacting refused at $m, target pages only at $admitted, evacuating at $big ($(moving big-lines) moving evacuations)"
  expect (big - m).abs * 100 <= m

// The sandbox heap floor on the simulated system heap (4 MB; floor and
// growth headroom 512 KB each: the growth mark at 1 MB). Every collection
// the rules leave to the waste rule evacuates and moves nothing
// (FORCE=evacuate, MAXOCC=0), so each adds the target pages it can get.
// Their admission leaves the growth mark plus the start bytes free
// (TwoSpaceHeap::rust_evac_room's margin, EVACUATE.md 9.8): with 1 MB of
// start bytes a heap with its target pages stays within 4 - 1 - 1 = 2 MB
// (the only sandbox: the simulated system heap counts sandboxed heaps
// only); with 0 start bytes it takes target pages beyond that (so the
// margin is what bounds them).
FLOOR-SYSTEM ::= 4 * 1024 * 1024
FLOOR-MARK ::= 1024 * 1024
FLOOR-FLAGS ::= ["-Xsandbox_system_heap=$FLOOR-SYSTEM", "-Xsandbox_heap_floor=$(FLOOR-MARK / 2)",
    "-Xsandbox_growth_headroom=$(FLOOR-MARK / 2)"]
// TOIT_PAGE_SIZE: 32 kB on hosts, 4 kB on the 32-bit host build with
// TOIT_HOST_SMALL_PAGES (TOIT_TEST_PAGE_KB, tests/sandbox/CMakeLists.txt).
PAGE ::= page-kb-from-env * 1024

page-kb-from-env -> int:
  kb := os.env.get "TOIT_TEST_PAGE_KB"
  return kb ? int.parse kb : 32

// The most pages a heap held with target pages added (the evacuations'
// "pages=" before the collection: the heap's pages and its target pages).
most-with-targets lines/List -> int:
  most := 0
  lines.do: | line/string |
    if line.starts-with "[rust-sweep] evacuate" and not line.ends-with "targets=0":
      pages := int.parse ((line.split "pages=")[1].split "->")[0]
      most = max most pages
  return most

test-floor toit-run/string source/string -> none:
  env := QUOTA-ENV.copy
  env["TOIT_SANDBOX_GC_SWEEP_FORCE"] = "evacuate"
  env["TOIT_SANDBOX_GC_EVAC_MAXOCC"] = "0"
  START := 1024 * 1024
  margin := run toit-run source "quota" 2_000 env --flags=(FLOOR-FLAGS + ["-Xsandbox_start_bytes=$START"])
  none := run toit-run source "quota" 2_000 env --flags=(FLOOR-FLAGS + ["-Xsandbox_start_bytes=0"])
  with-margin := most-with-targets margin
  without := most-with-targets none
  print "floor: most pages with targets $with-margin (start bytes 1 MB), $without (0); $(summary margin "quota")"
  expect with-margin > 0
  expect with-margin * PAGE <= FLOOR-SYSTEM - FLOOR-MARK - START
  expect without * PAGE > FLOOR-SYSTEM - FLOOR-MARK - START
