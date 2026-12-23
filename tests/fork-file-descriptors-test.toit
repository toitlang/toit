// Copyright (C) 2026 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file
import host.pipe
import system show platform PLATFORM-FREERTOS PLATFORM-WINDOWS

main:
  // Only POSIX hosts fork.
  if platform == PLATFORM-FREERTOS or platform == PLATFORM-WINDOWS: return

  test-failed-fork
  test-shared-descriptor
  // Must be last, as it closes the standard streams.
  test-low-descriptors

open-descriptors -> int:
  stream := directory.DirectoryStream "/dev/fd"
  result := 0
  while stream.next: result++
  stream.close
  return result

/** A program that can't be started must not leak file descriptors. */
test-failed-fork:
  // The first call sets up the resource groups.
  expect-throws "NO_SUCH_PROGRAM": fork-missing
  before := open-descriptors
  10.repeat: expect-throws "NO_SUCH_PROGRAM": fork-missing
  expect-equals before open-descriptors

fork-missing:
  exception := catch: pipe.fork "/no-such-program" ["/no-such-program"]
  if exception: throw "NO_SUCH_PROGRAM"

expect-throws expected/string [block]:
  expect-equals expected (catch block)

/** The same descriptor can be used for stdout and stderr. */
test-shared-descriptor:
  stream := pipe.Stream --child-to-parent
  fork-data := pipe.fork_
      true
      pipe.PIPE-INHERITED
      stream.fd_
      stream.fd_
      "sh"
      ["sh", "-c", "echo out; echo err >&2"]
  process := pipe.Process fork-data
  expect-equals "out\nerr\n" stream.in.read-all.to-string
  expect-equals 0 (pipe.exit-code process.wait)
  stream.close

/**
The descriptors for the child can have the numbers that the child uses for
  its standard streams, but in a different order.
*/
test-low-descriptors:
  // Make sure that the descriptor for the current directory is open, so that it
  // doesn't take one of the numbers below.
  expect (file.is-directory ".")

  pipe.stdin.close
  // The child's end of the pipe is now descriptor 0.
  process := pipe.fork "sh" ["sh", "-c", "read x; test \"\$x\" = hello"] --create-stdin
  process.stdin.out.write "hello\n"
  process.stdin.close
  expect-equals 0 (pipe.exit-code process.wait)

  // Both ends of the first pipe are now 0 and 1.
  pipe.stdout.close
  2.repeat:
    process = pipe.fork "sh" ["sh", "-c", "read x; echo \"out \$x\"; echo \"err \$x\" >&2"]
        --create-stdin
        --create-stdout
        --create-stderr
    process.stdin.out.write "hello\n"
    process.stdin.close
    expect-equals "out hello\n" process.stdout.in.read-all.to-string
    expect-equals "err hello\n" process.stderr.in.read-all.to-string
    expect-equals 0 (pipe.exit-code process.wait)
    process.stdout.close
    process.stderr.close

  // The pipe for the error of a missing program also has a low number.
  expect-throws "NO_SUCH_PROGRAM":
    exception := catch:
      pipe.fork "/no-such-program" ["/no-such-program"] --create-stdout --create-stderr
    if exception: throw "NO_SUCH_PROGRAM"
