// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.pipe
import io
import system

// Tests that a read of stdin that is still waiting for input doesn't block the
// rest of the program, or its end.

// Marked as compiler test so we get the toit.run path.
main args:
  if args[0] == "PIPE-AND-IO":
    child-both: | read-pipe/Lambda read-io/Lambda | [read-pipe, read-io]
  else if args[0] == "IO-AND-PIPE":
    child-both: | read-pipe/Lambda read-io/Lambda | [read-io, read-pipe]
  else if args[0] == "CLOSE-PIPE-AND-IO":
    child-both --close: | read-pipe/Lambda read-io/Lambda | [read-pipe, read-io]
  else if args[0] == "CLOSE-IO-AND-PIPE":
    child-both --close: | read-pipe/Lambda read-io/Lambda | [read-io, read-pipe]
  else if args[0] == "SHARED-WITH-SUBPROCESS":
    child-shared-with-subprocess args[1]
  else if args[0] == "READ":
    pipe.stdout.out.write "reading\n"
    pipe.stdin.in.read
  else:
    test args[0]

test toit-run/string:
  [
    "PIPE-AND-IO",
    "IO-AND-PIPE",
    "CLOSE-PIPE-AND-IO",
    "CLOSE-IO-AND-PIPE",
    "SHARED-WITH-SUBPROCESS",
  ].do: | name/string |
    process := pipe.fork
        --create-stdin
        --create-stdout
        toit-run
        [toit-run, system.program-path, name, toit-run]
    // We don't write to stdin, and only close it at the end.
    stdin-closed := false
    try:
      with-timeout --ms=20_000:
        expect-equals "done" process.stdout.in.read-line
        if name == "SHARED-WITH-SUBPROCESS":
          stdin-closed = true
          process.stdin.close
        expect-equals 0 (pipe.exit-code process.wait)
    finally:
      if not stdin-closed: process.stdin.close

/** Both libraries wait for input when the program ends. */
child-both --close/bool=false [block]:
  read-pipe := :: catch: pipe.stdin.in.read
  read-io := :: catch: io.stdin.read
  (block.call read-pipe read-io).do: | read/Lambda |
    task --background read
    sleep --ms=200
  if close: pipe.stdin.close
  pipe.stdout.out.write "done\n"

/** A subprocess waits for input from the same pipe. */
child-shared-with-subprocess toit-run/string:
  process := pipe.fork
      --create-stdout
      toit-run
      [toit-run, system.program-path, "READ"]
  expect-equals "reading" process.stdout.in.read-line
  sleep --ms=200
  task:: catch: pipe.stdin.in.read
  sleep --ms=200
  pipe.stdin.close
  pipe.stdout.out.write "done\n"
  expect-equals 0 (pipe.exit-code process.wait)
