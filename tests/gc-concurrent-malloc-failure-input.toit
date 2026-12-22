// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The program of gc-concurrent-malloc-failure-test-compiler.toit: it runs with
// a limit on the native memory that is lower than two times HUGE.

import expect show *

HOGS ::= 2
IDLERS ::= 6
DURATION-MS ::= 3_000

HUGE ::= 300_000_000

TYPE ::= 4711  // Any type a process may send. The message is never sent.

main:
  test-end := Time.monotonic-us + DURATION-MS * 1_000
  IDLERS.repeat: | n | spawn:: idle n test-end
  HOGS.repeat: spawn:: hog test-end

// Mostly waits, but always has some garbage and some live objects.
idle n/int test-end/int:
  round := 0
  while Time.monotonic-us < test-end:
    keep := List 1000: "$it-$n-$round"
    sleep --ms=1
    keep.size.repeat: expect-equals "$it-$n-$round" keep[it]
    round++

hog test-end/int:
  slice := (ByteArray HUGE)[1..]
  failures := 0
  while Time.monotonic-us < test-end:
    // The message needs a copy of the slice, for which there is no memory.
    exception := catch: process-send_ Process.current.id TYPE [slice]
    if exception: failures++
  expect (failures > 0)
  print "HOG DONE"
