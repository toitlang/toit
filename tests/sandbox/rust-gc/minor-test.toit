// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests the proved minor collection (CMake TOIT_SANDBOX_RUST_GC_GEN,
  TOIT_SANDBOX_GC=rust-inplace-minor-all; verified/gc/GENERATIONAL.md section
  15): references from old objects to young ones through every store path
  survive a minor collection with their contents (instance fields, array
  elements, array replace and list growth, a suspended task's stack, an old
  weak map, finalizers on young and old keys).

Run in verify mode (TOIT_SANDBOX_GC_VERIFY=1): before each minor collection
  the VM checks that every old object holding a young reference has a dirty
  card (a store that missed the write barrier stops the VM), after it every
  reference of the heap. Arguments: none (the store paths), "buffer" (run
  with a tiny root buffer, TOIT_SANDBOX_GC_GEN_ROOM: a minor collection
  whose remembered slots do not fit falls back to a full one, nothing lost),
  "stress" (minor and full collections alternating with mutations of old
  objects), "tail-skip" (run with TOIT_SANDBOX_GC_GEN_TAIL_SKIP=1: a full
  collection owed after an old page's tail was reopened at the heap's limit
  is skipped; no minor collection may run before a full collection that
  ran), "split" (run with TOIT_SANDBOX_GC_SPLIT and a young space of
  several pages: survivors spanning more than two pages, the full kept
  pages promoted, the last one kept young, old objects referring to it
  across later collections), "shrink" (old stacks with room above their tops
  at minor and full collections; run with -Xshrink_stacks_a_lot, a
  TOIT_DEBUG build's verify walks shrink them in place).

The same modes run with the sweep modes' full collections
  (TOIT_SANDBOX_GC=rust-minor-sweep-all, rust-minor-evacuate-all;
  verified/gc/GENSWEEP.md): with TOIT_SANDBOX_GC_GEN_FULL_EVERY=5 and
  TOIT_SANDBOX_GC_SWEEP_FORCE=cycle the minor collections run between
  sweeps, evacuations and compactions, and every value is checked after
  each collection.
*/

import expect show *
import host.os
import monitor show Channel
import system show process-stats STATS-INDEX-GC-COUNT STATS-INDEX-FULL-GC-COUNT

minors := 0
fulls-instead := 0

gc-count -> int: return (process-stats)[STATS-INDEX-GC-COUNT]
full-count -> int: return (process-stats)[STATS-INDEX-FULL-GC-COUNT]

/// A full collection: every survivor is old afterwards.
full-gc -> none:
  process-stats --gc

/**
Allocates garbage until a collection happens. Returns whether it was a minor
  one (the full-collection count did not change).
*/
collect-young -> bool:
  gc := gc-count
  full := full-count
  sink := null
  while gc-count == gc:
    sink = Array_ 64: it
  if full-count == full:
    minors++
    return true
  fulls-instead++
  return false

class Holder:
  field := null
  other := null
  constructor:
  constructor .field:

young-string tag/string i/int -> string:
  return "$tag-$i-$(i * 7)"

/**
A live old space of about 2 MB: the heap's limit (twice the heap after the
  last full collection) leaves room for many minor collections of a small
  young space (TOIT_SANDBOX_GC_YOUNG_KB) before the old space doubles.
*/
ballast := List 4000: Array_ 64: it

test-tail-skip -> none:
  // TOIT_SANDBOX_GC_GEN_TAIL_SKIP=1: after every minor collection that
  // closed the allocation window at the last old page's top, the next page
  // request takes the heap's limit as reached (the old page's tail is
  // reopened and a full collection is owed), and that full collection is
  // skipped as if its tables could not be had. A minor collection before a
  // full collection that ran would miss the objects in the reopened tail:
  // the chain below links each node (often in such a tail) to the next one
  // (young, referenced by nothing else), and every node is checked.
  head := Holder "tail-0"
  last := head
  count := 1
  full-gc
  60.repeat: | round |
    300.repeat:
      node := Holder (young-string "tail" count)
      last.other = node
      last = node
      count++
    collect-young
    // Walk the chain: every node is reachable with its contents.
    node/Holder? := head
    i := 0
    while node:
      if i > 0: expect-equals (young-string "tail" i) node.field
      node = node.other
      i++
    expect-equals count i

main args:
  mode := args.is-empty ? "paths" : args[0]
  expect-equals 4000 ballast.size
  if mode == "paths":
    test-fields
    test-array-elements
    test-replace
    test-list-growth
    test-task-stack
    test-weak-map
    test-finalizers
    // The policy may turn a minor collection into a full one (a minor that
    // freed little); most of the collections above must still be minor.
    expect minors > 10
  else if mode == "buffer":
    test-buffer-full
  else if mode == "stress":
    test-stress
  else if mode == "tail-skip":
    test-tail-skip
  else if mode == "split":
    test-split
  else if mode == "shrink":
    test-shrink
  else:
    throw "unknown mode $mode"
  print "minors=$minors fulls-instead=$fulls-instead"

test-fields -> none:
  holders := List 200: Holder
  full-gc
  5.repeat: | round |
    holders.size.repeat: | i |
      h/Holder := holders[i]
      h.field = young-string "field$round" i
      h.other = Holder (young-string "nested$round" i)
    collect-young
    holders.size.repeat: | i |
      h/Holder := holders[i]
      expect-equals (young-string "field$round" i) h.field
      expect-equals (young-string "nested$round" i) h.other.field

test-array-elements -> none:
  array := Array_ 500
  full-gc
  5.repeat: | round |
    array.size.repeat: array[it] = young-string "elem$round" it
    collect-young
    array.size.repeat: expect-equals (young-string "elem$round" it) array[it]

test-replace -> none:
  old-array := Array_ 300
  old-list := List 300
  full-gc
  4.repeat: | round |
    young/Array_? := Array_ 300: young-string "repl$round" it
    old-array.replace 0 young 0 300
    young-list/List? := List 300: young-string "lrepl$round" it
    old-list.replace 0 young-list
    young = null
    young-list = null
    collect-young
    300.repeat:
      expect-equals (young-string "repl$round" it) old-array[it]
      expect-equals (young-string "lrepl$round" it) old-list[it]

test-list-growth -> none:
  list := []
  full-gc
  // Growing an old list gives it a young backing store (a field store into
  // the old list object).
  1000.repeat: list.add (young-string "grow" it)
  collect-young
  1000.repeat: expect-equals (young-string "grow" it) list[it]

test-task-stack -> none:
  requests := Channel 1
  responses := Channel 1
  task::
    local := null
    local-round := -1
    while true:
      n/int := requests.receive
      if local:
        // The young objects this (old, suspended) stack held across the
        // collection.
        expect-equals 100 local.size
        local.size.repeat: expect-equals (young-string "stack$local-round" it) local[it]
      if n < 0:
        responses.send true
        break
      local = List 100: young-string "stack$n" it
      local-round = n
      responses.send true
  requests.send 0
  responses.receive
  full-gc  // The task's stack is old now.
  8.repeat: | round |
    requests.send round + 1
    responses.receive
    collect-young
  requests.send -1
  responses.receive

test-weak-map -> none:
  map := Map.weak
  keep := List 100
  full-gc  // The map is old.
  3.repeat: | round |
    100.repeat:
      value := young-string "weak$round" it
      keep[it] = value
      map[it] = value
    100.repeat:
      // Not kept: may be zapped by a full collection, never left dangling.
      map[1000 + it] = young-string "loose$round" it
    collect-young
    100.repeat: expect-equals (young-string "weak$round" it) (map.get it)
    100.repeat:
      value := map.get (1000 + it)
      if value != null: expect-equals (young-string "loose$round" it) value
  full-gc
  100.repeat: expect-equals (young-string "weak2" it) (map.get it)

test-finalizers -> none:
  ran := {}
  // An old key: kept by a minor collection (old objects are alive in it),
  // finalized after a full one.
  old-key/Holder? := Holder "old"
  add-finalizer old-key:: ran.add "old"
  full-gc
  old-key = null
  full-before := full-count
  collect-young
  sleep --ms=100
  if full-count == full-before: expect-not (ran.contains "old")
  // Young keys: unreachable at a minor collection, so finalized.
  10.repeat: | i |
    key := Holder "young$i"
    add-finalizer key:: ran.add "young$i"
  collect-young
  sleep --ms=100
  // A young key referenced from an old object survives.
  holder := Holder
  full-gc
  holder.field = Holder "held"
  add-finalizer holder.field:: ran.add "held"
  collect-young
  sleep --ms=100
  expect-not (ran.contains "held")
  expect-equals "held" holder.field.field
  full-gc
  sleep --ms=100
  expect (ran.contains "old")
  10.repeat: expect (ran.contains "young$it")
  expect-not (ran.contains "held")
  holder.field = null
  full-gc
  sleep --ms=100
  expect (ran.contains "held")

test-buffer-full -> none:
  // TOIT_SANDBOX_GC_GEN_ROOM is tiny: more remembered young references than
  // the root buffer holds make the minor collection fall back to a full
  // one (MINOR_FULL); nothing may be lost.
  array := Array_ 2000
  full-gc
  3.repeat: | round |
    // One young object in every slot: 2000 remembered slots, no allocation
    // (and so no collection) while they are stored.
    young := young-string "buf$round" round
    array.size.repeat: array[it] = young
    expect-not collect-young
    array.size.repeat: expect-equals (young-string "buf$round" round) array[it]
  // Few remembered references fit: minor collections again.
  small := Array_ 4
  full-gc
  4.repeat: | round |
    small.size.repeat: small[it] = young-string "few$round" it
    collect-young
    small.size.repeat: expect-equals (young-string "few$round" it) small[it]
  expect minors > 0

test-stress -> none:
  // Old structures mutated with young values between minor collections and
  // the occasional full one; every value checked after each collection.
  holders := List 64: Holder
  array := Array_ 256
  list := []
  map := {:}
  expected := List 256
  full-gc
  seed := 12345
  next := :: seed = (seed * 1103515245 + 12345) & 0x7fff_ffff; seed
  200.repeat: | round |
    40.repeat:
      choice := (next.call) % 5
      index := (next.call) % 256
      value := young-string "s$round" index
      if choice == 0:
        array[index] = value
        expected[index] = value
      else if choice == 1:
        (holders[index % 64] as Holder).field = value
      else if choice == 2:
        list.add value
        if list.size > 500: list = list[250..].copy
      else if choice == 3:
        map[index] = value
      else:
        (holders[index % 64] as Holder).other = Holder value
    if round % 17 == 0:
      full-gc
    else:
      collect-young
    256.repeat:
      if expected[it] != null: expect-equals expected[it] array[it]
    map.do: | k v | expect (v.starts-with "s")
    list.do: expect (it.starts-with "s")
    holders.do: | h/Holder |
      if h.field != null: expect (h.field.starts-with "s")
      if h.other != null: expect (h.other.field.starts-with "s")
  expect minors > 50

test-split -> none:
  // TOIT_SANDBOX_GC_SPLIT (verified/gc/DENSE.md): a minor collection whose
  // last kept page is filled below the percentage promotes the other kept
  // pages (every card byte set) and keeps that page young; the old pages'
  // cards are cleared except where a gathered slot refers to it. Each round
  // gives a part of the old holders young arrays of young strings, about
  // three pages of survivors, so that the collection keeps more than two
  // pages; the other holders keep referring to the survivors of earlier
  // rounds, some of them on the page kept young, across later collections
  // (verify mode checks the remembered set after each split). Every value
  // is checked after each collection.
  holders := List 192: Holder
  rounds := List 192
  full-gc
  80.repeat: | round |
    start := (round * 64) % holders.size
    64.repeat: | k |
      i := (start + k) % holders.size
      h/Holder := holders[i]
      h.field = Array_ 24: young-string "split$round-$i" it
      rounds[i] = round
      h.other = Holder (young-string "other$round" i)
    collect-young
    holders.size.repeat: | i |
      h/Holder := holders[i]
      if h.field != null:
        array/Array_ := h.field
        24.repeat: expect-equals (young-string "split$(rounds[i])-$i" it) array[it]
      if h.other != null:
        expect ((h.other as Holder).field.starts-with "other")
  // Every fifth collection may be a full one (the combined modes' test
  // knob), and collections also run while a round allocates: the minor
  // ones are counted by the statistics (GCGEN2 split=), not here.

/**
Recurses $depth frames deep, each holding a young string, calls $at-bottom
  at the bottom and checks every frame's string on the way back: the stack
  grows (a new, larger stack object) and its slots are checked after the
  collections at the bottom and after the return.
*/
recurse depth/int tag/string [at-bottom] -> int:
  value := young-string tag depth
  result := depth == 0 ? at-bottom.call : (recurse depth - 1 tag at-bottom)
  expect-equals (young-string tag depth) value
  return result + 1

// The recursion depth of test-shrink: 300, scaled to TOIT_TEST_DEPTH_PERCENT
// (tests/sandbox/CMakeLists.txt: 20 on the 32-bit host build with 4 kB
// pages, whose stack, one page, holds about 140 frames).
DEPTH ::= depth-from-env

depth-from-env -> int:
  percent := os.env.get "TOIT_TEST_DEPTH_PERCENT"
  return 300 * (percent ? int.parse percent : 100) / 100

test-shrink -> none:
  // Old stacks with room above their tops at a minor collection. Run with
  // -Xshrink_stacks_a_lot in a TOIT_DEBUG build in verify mode, the debug
  // exception of T1's E6 (ii) (verified/gc/GENERATIONAL.md section 9): the
  // verify walks shrink old stacks in place, a suspended task's before the
  // card scan (verify_minor_before) and the running one's after the
  // collection (verify_minor_after); the words given up become one-word
  // fillers and the old pages stay tiled. A release build ignores the flag
  // (the same scenario without the in-place shrinks).
  requests := Channel 1
  responses := Channel 1
  task::
    while true:
      n/int := requests.receive
      if n < 0:
        responses.send true
        break
      held := List 50: young-string "shrink-task$n" it
      // Deep: the stack grows; at the bottom the task waits while the main
      // task collects fully (its grown stack is old then).
      depth := recurse DEPTH "task$n":
        responses.send true
        requests.receive
        0
      expect-equals DEPTH + 1 depth
      // Back at the top: suspended in requests.receive with most of its
      // (old) stack free.
      held.size.repeat: expect-equals (young-string "shrink-task$n" it) held[it]
      responses.send true
  12.repeat: | round |
    requests.send round
    responses.receive  // The task is at the bottom.
    full-gc
    requests.send 0
    responses.receive  // The task is back at the top.
    collect-young  // Its old stack, suspended: shrunk before the card scan.
    // The running stack: grown, old at the bottom, then most of it free.
    depth := recurse DEPTH "main$round":
      full-gc
      0
    expect-equals DEPTH + 1 depth
    collect-young  // The running stack, old: shrunk after the collection.
  requests.send -1
  responses.receive
  expect minors > 6
