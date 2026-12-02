// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests the growth budget of heaps collected by the proved collector near the
  growth mark (src/sandbox_gc.cc, rust_gc_collect_first): while the system
  heap has less than the growth mark plus the soft margin free, a sandbox
  heap that has taken a page since its last collection collects before it
  takes another, instead of growing with garbage to its limit.

A sandboxed churner keeps a live set of a few pages and allocates garbage;
  after each round it calls the trusted provider, which reads the churner's
  reserved heap. Run twice on a simulated system heap with a floor: with the
  margin 0 (the budget off, as before) the heap grows with garbage to its
  limit (two to four times the heap after a collection); with a margin that
  covers the whole simulated heap (the budget always on) it stays within the
  live set plus a few pages. Registered only with the proved collector
  (TOIT_SANDBOX_GC=rust-inplace).
*/

import expect show *
import ..sandbox-util show *

PROGRAM ::= """
import system
import system.containers
import system.services show ServiceSelector ServiceProvider ServiceHandler ServiceClient

interface TestService:
  static SELECTOR ::= ServiceSelector
      --uuid="b3e0a6d4-7c21-4e85-9f3a-5a1d2c6e8b70"
      --major=1
      --minor=0
  tick pid/int -> none
  static TICK-INDEX ::= 0

class TestClient extends ServiceClient implements TestService:
  static SELECTOR ::= TestService.SELECTOR
  constructor selector/ServiceSelector=SELECTOR:
    super selector
  tick pid/int -> none:
    invoke_ TestService.TICK-INDEX pid

class TestProvider extends ServiceProvider implements ServiceHandler:
  peak := 0
  ticks := 0

  constructor:
    super "test/growth-budget" --major=1 --minor=0
    provides TestService.SELECTOR --handler=this
  accepts-untrusted-clients -> bool:
    return true
  handle index/int arguments/any --gid/int --client/int -> any:
    // The churner waits for this reply: its heap is read as it is now.
    stats := system.process-stats gid arguments
    if stats:
      ticks++
      reserved := stats[system.STATS-INDEX-RESERVED-MEMORY]
      if reserved > peak: peak = reserved
    return null

main args:
  if args is Map:
    churn args["live"] args["rounds"]
    return
  provider := TestProvider
  provider.install
  services := [TestService.SELECTOR.uuid]
  arguments := {"live": int.parse args[0], "rounds": int.parse args[1]}
  container := containers.start containers.current arguments --untrusted --services=services
  container.wait
  print "peak: \$provider.peak ticks: \$provider.ticks"
  provider.uninstall

churn live-kb/int rounds/int -> none:
  service := TestClient
  service.open
  pid := Process.current.id
  live := List live-kb: ByteArray 1_000
  sum := 0
  rounds.repeat: | round |
    // About 300 KB of garbage per round.
    300.repeat:
      garbage := List 30: it * round
      sum += garbage.size
    service.tick pid
  print "churner: \$live.size KB live"
"""

LIVE-KB ::= 100
ROUNDS ::= 60
FLAGS ::= ["-Xsandbox_heap_floor=1000000", "-Xsandbox_system_heap=20000000", "-Xsandbox_growth_headroom=1000000"]

main args:
  toit-run := args[0]
  with-tmp-directory: | dir |
    source := "$dir/growth-budget-main.toit"
    write-file source PROGRAM
    off := peak toit-run source "0"
    on := peak toit-run source "1000000"
    print "peak reserved: budget off $off, on $on"
    // Off, the heap grows with garbage well beyond its live set.
    expect off > LIVE-KB * 1_000 * 2
    // On, it stays within the live set and a few pages (32 KB on 64-bit
    // hosts, 4 KB on 32-bit ones).
    expect on < off
    expect on < LIVE-KB * 1_000 + 4 * 32 * 1024
  print "growth-budget-test OK"

peak toit-run/string source/string soft-kb/string -> int:
  result := run-process [toit-run] + FLAGS + [source, "$LIVE-KB", "$ROUNDS"]
      --timeout-ms=60_000
      --environment={"TOIT_SANDBOX_GC_SOFT_KB": soft-kb}
  print result.output
  expect-equals 0 result.exit-code
  lines := (result.output.split "\n").filter: it.starts-with "peak: "
  expect-equals 1 lines.size
  parts := lines[0].split " "
  expect-equals "$ROUNDS" parts[3]
  return int.parse parts[1]
