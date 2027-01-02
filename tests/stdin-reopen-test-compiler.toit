// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.pipe
import io
import system

/**
Tests that processes can open the standard input one after the other.
*/

ROUNDS ::= 20

// Marked as compiler test so we get the toit.run path.
main args:
  if args.size == 1 and args[0] == "READ":
    read-in-processes
    return

  process := pipe.fork --create-stdin args[0] [args[0], system.program-path, "READ"]
  process.stdin.close
  exit-value := with-timeout --ms=60_000: process.wait
  expect-null (pipe.exit-signal exit-value)
  expect-equals 0 (pipe.exit-code exit-value)

read-in-processes:
  group := (system.process-stats)[system.STATS-INDEX-GROUP-ID]
  ROUNDS.repeat:
    process := spawn:: expect-null io.stdin.read
    // Wait until the process is gone and has closed the standard input.
    while system.process-stats group process.id: sleep --ms=1
