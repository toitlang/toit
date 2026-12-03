// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests the policy for trusted heaps when the proved collector collects every
  process (TOIT_SANDBOX_GC=rust-inplace-all; src/sandbox_gc.cc):

- The tables of trusted heaps (rust_gc_tables_optional): with
  TOIT_SANDBOX_GC_TABLE_FAIL=trusted:N every collection of a trusted heap
  first drops its tables and of every N + 1 growths of them N fail. The
  allocations must not fail for that: the page is added all the same and
  the collection is skipped, so the heap grows more than without the knob,
  and the program and a spawned child finish (with TOIT_SANDBOX_GC_VERIFY=1,
  which checks the heap after every collection that runs).
- The growth target (rust_gc_trusted_collect_first,
  TOIT_SANDBOX_GC_TRUSTED_GROWTH_PCT): with a target of 25 % the heap peaks
  lower than without one.
- The page pool of trusted heaps (rust_pool_put,
  TOIT_SANDBOX_GC_TRUSTED_RETAIN_PAGES, _MS): freed pages kept outside the
  heaps and taken again by both trusted processes, under the heap check.

The program runs as the main (trusted) process of a toit.run subprocess.
  Registered only with the proved collector.
*/

import expect show *
import ..sandbox-util show *

PROGRAM ::= """
import system

main args:
  rounds := int.parse args[0]
  child := args.size > 1
  if child:
    spawn:: print "child: \$(churn rounds)"
  print "peak: \$(churn rounds)"

churn rounds/int -> int:
  live := List 100: ByteArray 1_000: it
  peak := 0
  sum := 0
  stats := List system.STATS-INDEX-RESERVED-MEMORY + 1
  rounds.repeat: | round |
    // About 300 KB of garbage per round.
    300.repeat:
      garbage := List 30: it * round
      sum += garbage.size
    system.process-stats stats
    reserved := stats[system.STATS-INDEX-RESERVED-MEMORY]
    if reserved > peak: peak = reserved
  live.do: | bytes |
    if bytes.size != 1_000: throw "bad live set"
    bytes.size.repeat: if bytes[it] != (it & 0xff): throw "bad byte"
  if sum != rounds * 300 * 30: throw "bad sum"
  return peak
"""

ROUNDS ::= 40

main args:
  toit-run := args[0]
  with-tmp-directory: | dir |
    source := "$dir/trusted-heaps-main.toit"
    write-file source PROGRAM
    base := peak toit-run source {"TOIT_SANDBOX_GC_TRUSTED_GROWTH_PCT": "0"}
    failing := peak toit-run source {"TOIT_SANDBOX_GC_TRUSTED_GROWTH_PCT": "0", "TOIT_SANDBOX_GC_TABLE_FAIL": "trusted:3"} --child
    always := peak toit-run source {"TOIT_SANDBOX_GC_TRUSTED_GROWTH_PCT": "0", "TOIT_SANDBOX_GC_TABLE_FAIL": "trusted:1000"}
    target := peak toit-run source {"TOIT_SANDBOX_GC_TRUSTED_GROWTH_PCT": "25"}
    // The page pool: the pages the collections of the two trusted heaps
    // free are kept and taken again (never aged out; aged out after 1 ms;
    // with failing tables).
    pooled := peak toit-run source {"TOIT_SANDBOX_GC_TRUSTED_RETAIN_PAGES": "8", "TOIT_SANDBOX_GC_TRUSTED_RETAIN_MS": "0"} --child
    aged := peak toit-run source {"TOIT_SANDBOX_GC_TRUSTED_RETAIN_PAGES": "2", "TOIT_SANDBOX_GC_TRUSTED_RETAIN_MS": "1"} --child
    pooled-failing := peak toit-run source {"TOIT_SANDBOX_GC_TRUSTED_RETAIN_PAGES": "4", "TOIT_SANDBOX_GC_TABLE_FAIL": "trusted:3"} --child
    print "peak reserved: base $base, tables failing 3 of 4 $failing, 1000 of 1001 $always, growth target 25 % $target"
    print "  page pool: 8 pages $pooled, 2 pages aging $aged, 4 pages with failing tables $pooled-failing"
    // Collections skipped: the heap grows beyond the base.
    expect failing > base
    expect always >= failing
    expect target < base
    // The pool's pages are outside the heap: its peak is the growth target's.
    expect pooled < base
    expect aged < base
  print "trusted-heaps-test OK"

peak toit-run/string source/string environment/Map --child/bool=false -> int:
  arguments := [toit-run, source, "$ROUNDS"]
  if child: arguments.add "child"
  env := {
    "TOIT_SANDBOX_GC": "rust-inplace-all",
    "TOIT_SANDBOX_GC_VERIFY": "1",
  }
  environment.do: | key value | env[key] = value
  result := run-process arguments --timeout-ms=100_000 --environment=env
  print result.output
  expect-equals 0 result.exit-code
  if child:
    expect ((result.output.split "\n").any: it.starts-with "child: ")
  lines := (result.output.split "\n").filter: it.starts-with "peak: "
  expect-equals 1 lines.size
  return int.parse (lines[0].split " ")[1]
