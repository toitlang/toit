// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The program of gc-concurrent-cross-process-test-compiler.toit: it runs with
// a limit on the native memory that is lower than GARBAGE + NEEDED, but higher
// than two times NEEDED.

import expect show *
import monitor
import system

ROUNDS ::= 5

GARBAGE ::= 300_000_000
NEEDED ::= 100_000_000

PROCESSES ::= 2

// Any type a process may send.
TYPE-DONE ::= 4711

class Handler implements SystemMessageHandler_:
  done_/monitor.Semaphore ::= monitor.Semaphore

  on-message type/int gid/int pid/int message/any -> none:
    done_.up

  wait -> none:
    PROCESSES.repeat: done_.down

main:
  handler := Handler
  set-system-message-handler_ TYPE-DONE handler
  ROUNDS.repeat: round handler

round handler/Handler:
  garbage/ByteArray? := ByteArray GARBAGE
  // Runs a GC, since the process has allocated so much. Afterwards it only
  // collects again when it has allocated a lot more.
  sleep --ms=1
  garbage = null
  // This process is now idle. Its garbage is only freed when another process
  // collects all processes.
  start := Time.monotonic-us + 50_000
  pid := Process.current.id
  PROCESSES.repeat: spawn:: allocate start pid
  // The next round needs the memory of the processes. On a busy machine it can
  // take a while until they have given it back.
  handler.wait

allocate start/int parent/int:
  // Both processes should run out of memory at the same time.
  while Time.monotonic-us < start: null
  bytes/ByteArray? := ByteArray NEEDED
  expect-equals NEEDED bytes.size
  print "ALLOCATED"
  bytes = null
  system.process-stats --gc
  process-send_ parent TYPE-DONE null
