// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests allocations of a process with a heap limit.

If another process has taken the memory for a short time, then the allocation must
  wait for it, as in a process without a limit. If the process has reached its own
  limit, then waiting doesn't help, and the allocation must fail immediately.

This test does not need any external wiring.
*/

import expect show *
import system

import .test

KB ::= 1024

main:
  run-test: test

test:
  // Prints the heap report, which takes a while. There are no more than one in 10 seconds.
  catch: ByteArray 10_000_000

  if free > 1_000_000:
    print "The heap is in PSRAM. A process can't take all of it in a short time."
  else:
    test-short-shortage --limit=0
    test-short-shortage --limit=(reserved + 60 * KB)
  test-own-limit

// Measuring the memory must not use any.
stats_ ::= List system.STATS-LIST-SIZE_

free -> int:
  return (system.process-stats stats_)[system.STATS-INDEX-SYSTEM-FREE-MEMORY]

/** Whether there is a block that is large enough for a page of the heap. */
has-page -> bool:
  return (system.process-stats stats_)[system.STATS-INDEX-SYSTEM-LARGEST-FREE] >= 4 * KB

reserved -> int:
  return (system.process-stats --gc stats_)[system.STATS-INDEX-RESERVED-MEMORY]

/** Another process has all large blocks for 100 ms. */
test-short-shortage --limit/int:
  set-max-heap-size_ limit
  spawn::
    blocks := List 300
    count := 0
    while has-page: blocks[count++] = ByteArray.external 1 * KB
    // Doesn't sleep, as that could need a larger stack, and there is no memory for it.
    end := Time.monotonic-us + 100_000
    while Time.monotonic-us < end: null
    blocks = []
    system.process-stats --gc stats_
  while has-page: sleep --ms=1
  start := Time.monotonic-us
  // Needs new pages for the heap.
  data := List 12: ByteArray 1000
  elapsed := (Time.monotonic-us - start) / 1000
  print "limit $limit: got the memory after $elapsed ms"
  expect-equals 12 data.size
  data = []
  sleep --ms=500
  set-max-heap-size_ 0

test-own-limit:
  set-max-heap-size_ (reserved + 12 * KB)
  data := []
  start := 0
  exception := catch:
    while true:
      start = Time.monotonic-us
      data.add (ByteArray 1000)
  elapsed := (Time.monotonic-us - start) / 1000
  size := data.size
  data = []
  set-max-heap-size_ 0
  print "own limit: $exception after $elapsed ms, $size arrays, $free bytes free"
  expect (exception == "OUT_OF_MEMORY" or exception == "ALLOCATION_FAILED")
  // Waiting takes 250 ms.
  expect elapsed < 150
