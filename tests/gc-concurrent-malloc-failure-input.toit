// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The program of gc-concurrent-malloc-failure-test-compiler.toit: it runs with
// a limit on the native memory that is lower than three times HUGE.

import expect show *
import monitor

HOGS ::= 2
IDLERS ::= 6
DURATION-MS ::= 3_000

HUGE ::= 300_000_000

// Any types a process may send.
TYPE ::= 4711
TYPE-READY ::= 4712
TYPE-START ::= 4713

class Handler implements SystemMessageHandler_:
  channel_/monitor.Channel ::= monitor.Channel HOGS

  constructor type/int:
    set-system-message-handler_ type this

  on-message type/int gid/int pid/int message/any -> none:
    channel_.send [pid, message]

  receive -> List:
    return channel_.receive

main:
  // A hog may only start to copy when all hogs have their byte array.
  // Otherwise the copy could take the memory for the byte array of another one.
  ready := Handler TYPE-READY
  main-pid := Process.current.id
  HOGS.repeat: spawn:: hog main-pid
  pids := List HOGS: ready.receive[0]

  test-end := Time.monotonic-us + DURATION-MS * 1_000
  IDLERS.repeat: | n | spawn:: idle n test-end
  pids.do: process-send_ it TYPE-START test-end

// Mostly waits, but always has some garbage and some live objects.
idle n/int test-end/int:
  round := 0
  while Time.monotonic-us < test-end:
    keep := List 1000: "$it-$n-$round"
    sleep --ms=1
    keep.size.repeat: expect-equals "$it-$n-$round" keep[it]
    round++

hog main-pid/int:
  start := Handler TYPE-START
  slice := (ByteArray HUGE)[1..]
  process-send_ main-pid TYPE-READY null
  test-end := start.receive[1]
  failures := 0
  while Time.monotonic-us < test-end:
    // The message needs a copy of the slice, for which there is no memory.
    exception := catch: process-send_ Process.current.id TYPE [slice]
    if exception: failures++
  expect (failures > 0)
  print "HOG DONE"
