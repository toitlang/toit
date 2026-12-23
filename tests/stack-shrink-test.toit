// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import system

/**
Tests that a full GC gives back most of the unused part of a stack.

The tasks of this test wait at the same depth, but some of them called functions
  at a bigger depth before that. Once the garbage is collected this must not make
  a big difference for the used memory.
*/

TASKS ::= 20
WAIT-DEPTH ::= 120

recurse depth/int [block]:
  if depth == 0:
    block.call
  else:
    recurse (depth - 1) block

allocated -> int:
  stats := system.process-stats --gc
  return stats[system.STATS-INDEX-ALLOCATED-MEMORY]

/// Returns the bytes per task that waits after it reached the given $max-depth.
measure max-depth/int -> int:
  before := allocated
  done := monitor.Latch
  ready := monitor.Semaphore
  finished := monitor.Semaphore
  TASKS.repeat:
    task::
      recurse max-depth: null
      recurse WAIT-DEPTH:
        ready.up
        done.get
      finished.up
  TASKS.repeat: ready.down
  result := (allocated - before) / TASKS
  done.set null
  TASKS.repeat: finished.down
  return result

main:
  smallest := int.MAX
  biggest := 0
  for depth := WAIT-DEPTH; depth <= 4 * WAIT-DEPTH; depth += 10:
    bytes := measure depth
    smallest = min smallest bytes
    biggest = max biggest bytes
  print "bytes per waiting task: $smallest-$biggest"
  expect biggest * 3 < smallest * 4
