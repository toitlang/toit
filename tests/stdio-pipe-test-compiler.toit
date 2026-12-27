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

// More than the buffers between two programs can hold on any platform. A write of
// this size has to wait for the reader.
BIG-SIZE ::= 200_000

// Marked as compiler test so we get the toit.run path.
main args:
  if args[0] == "CHILD-IN": child-in
  else if args[0] == "CHILD-IN-LATE": child-in --late
  else if args[0] == "CHILD-IGNORE-IN": sleep --ms=500
  else if args[0] == "CHILD-OUT": child-out
  else if args[0] == "CHILD-OUT-BIG": child-out-big
  else if args[0] == "CHILD-OUT-BIG-CLOSE": child-out-big --close
  else: test args[0]

/** Reads stdin until its end. */
child-in --late/bool=false:
  if late: sleep --ms=500
  data := io.stdin.read-all
  io.stdout.write "size: $data.size"

/** Writes to stdout and ends immediately. */
child-out:
  CHUNK-COUNT.repeat: pipe.stdout.out.write (ByteArray CHUNK-SIZE: 'x')

/** Writes everything at once to stdout and ends immediately. */
child-out-big --close/bool=false:
  pipe.stdout.out.write (ByteArray BIG-SIZE: 'x')
  if close: pipe.stdout.close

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

  // The same for a single write that has to wait for the reader.
  ["CHILD-OUT-BIG", "CHILD-OUT-BIG-CLOSE"].do: | mode/string |
    process = pipe.fork
        --create-stdout
        toit-run
        [toit-run, system.program-path, mode]
    sleep --ms=500
    expect-equals BIG-SIZE process.stdout.in.read-all.size
    expect-equals 0 (pipe.exit-code process.wait)

  // Closing the pipe immediately after such a write doesn't lose data either.
  process = pipe.fork
      --create-stdin
      --create-stdout
      toit-run
      [toit-run, system.program-path, "CHILD-IN-LATE"]
  process.stdin.out.write (ByteArray BIG-SIZE)
  process.stdin.close
  expect-equals "size: $BIG-SIZE" process.stdout.in.read-all.to-string
  expect-equals 0 (pipe.exit-code process.wait)

  // A write that waits fails if the reader goes away.
  process = pipe.fork
      --create-stdin
      toit-run
      [toit-run, system.program-path, "CHILD-IGNORE-IN"]
  expect-throw "Broken pipe": process.stdin.out.write (ByteArray BIG-SIZE)
  process.stdin.close
  expect-equals 0 (pipe.exit-code process.wait)
