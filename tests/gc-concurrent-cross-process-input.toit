// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The program of gc-concurrent-cross-process-test-compiler.toit: it runs with
// a limit on the native memory that is lower than GARBAGE + NEEDED, but higher
// than two times NEEDED.

import expect show *

ROUNDS ::= 5

GARBAGE ::= 300_000_000
NEEDED ::= 100_000_000

main:
  ROUNDS.repeat: round

round:
  garbage/ByteArray? := ByteArray GARBAGE
  // Runs a GC, since the process has allocated so much. Afterwards it only
  // collects again when it has allocated a lot more.
  sleep --ms=1
  garbage = null
  // This process is now idle. Its garbage is only freed when another process
  // collects all processes.
  start := Time.monotonic-us + 50_000
  2.repeat: spawn:: allocate start
  sleep --ms=1_000

allocate start/int:
  // Both processes should run out of memory at the same time.
  while Time.monotonic-us < start: null
  bytes := ByteArray NEEDED
  expect-equals NEEDED bytes.size
  print "ALLOCATED"
