// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.pipe
import system

// Several Toit processes can use the standard pipes of the program.

// Marked as compiler test so we get the toit.run path.
main args:
  if args[0] == "SHARED":
    child-shared
  else if args[0] == "ENDED":
    child-ended
  else if args[0] == "CLOSED":
    child-closed
  else if args[0] == "FULL-CLOSE":
    child-full-close
  else:
    test args[0]

test toit-run/string:
  expect-equals "0:line\n1:end\n" (run toit-run "SHARED")
  print-newline := system.platform == system.PLATFORM-WINDOWS ? "\r\n" : "\n"
  expect-equals "spawned\nprint$(print-newline)main\n" (run toit-run "ENDED")
  expect-equals "before\n" (run toit-run "CLOSED")
  test-full-close toit-run

test-full-close toit-run/string:
  process := pipe.fork
      --create-stdout
      --create-stderr
      toit-run
      [toit-run, system.program-path, "FULL-CLOSE"]
  // Do not read stdout yet; closing a full stdout pipe must not deadlock the
  // child VM.
  expect-equals "closed" process.stderr.in.read-line
  process.stdout.in.read-all
  expect-equals 0 (pipe.exit-code process.wait)

run toit-run/string name/string -> string:
  process := pipe.fork
      --create-stdin
      --create-stdout
      toit-run
      [toit-run, system.program-path, name]
  process.stdin.out.write "line\n"
  output := process.stdout.in.read-all
  process.stdin.close
  expect-equals 0 (pipe.exit-code process.wait)
  return output ? output.to-string : ""

/** Two processes have opened the same pipes at the same time. */
child-shared:
  spawn::
    pipe.stdin
    pipe.stdout
    sleep --ms=600
  sleep --ms=200
  line := pipe.stdin.in.read-line
  pipe.stdout.out.write "0:$line\n"
  // The other process ends.
  sleep --ms=1_000
  pipe.stdout.out.write "1:end\n"

/** A process that ends must not close the pipes for the others. */
child-ended:
  spawn:: pipe.stdout.out.write "spawned\n"
  sleep --ms=500
  print "print"
  pipe.stdout.out.write "main\n"

/** Closing the pipe explicitly is visible to the reader. */
child-closed:
  pipe.stdout.out.write "before\n"
  pipe.stdout.close
  // The parent only closes our stdin once it has seen the end of the output.
  pipe.stdin.in.read-line
  expect-null pipe.stdin.in.read

/** Closing a full stdout pipe must not deadlock the VM. */
child-full-close:
  // Larger than the pipe buffers on Linux, macOS, and Windows.
  payload := ByteArray 256 * 1024
  task::
    catch: pipe.stdout.out.write payload
  sleep --ms=150
  pipe.stdout.close
  pipe.stderr.out.write "closed\n"
