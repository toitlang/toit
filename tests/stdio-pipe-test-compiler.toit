// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.pipe
import io
import system

// Tests the standard streams of a program that is connected through pipes.

// The output fits into the buffers between the child and its parent on all
// platforms, but not into a single buffer of 8192 bytes on Windows.
CHUNK-SIZE ::= 100
CHUNK-COUNT ::= 130

// Marked as compiler test so we get the toit.run path.
main args:
  if args.size == 1:
    if args[0] == "CHILD-IN": child-in
    else if args[0] == "CHILD-OUT": child-out
    else: test args[0]

/** Reads stdin until its end. */
child-in:
  data := io.stdin.read-all
  io.stdout.write "size: $data.size"

/** Writes to stdout and ends immediately. */
child-out:
  CHUNK-COUNT.repeat: pipe.stdout.out.write (ByteArray CHUNK-SIZE: 'x')

test toit-run/string:
  // The end of the pipe isn't an error.
  process := pipe.fork
      --create-stdin
      --create-stdout
      toit-run
      [toit-run, system.program-path, "CHILD-IN"]
  process.stdin.out.write "hello"
  process.stdin.close
  expect-equals "size: 5" process.stdout.in.read-all.to-string
  expect-equals 0 (pipe.exit-code process.wait)

  // The data arrives, even if it is only read after the child has ended its program.
  process = pipe.fork
      --create-stdout
      toit-run
      [toit-run, system.program-path, "CHILD-OUT"]
  sleep --ms=3_000
  expect-equals (CHUNK-SIZE * CHUNK-COUNT) process.stdout.in.read-all.size
  expect-equals 0 (pipe.exit-code process.wait)
