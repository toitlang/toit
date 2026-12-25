// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
The garbage collector shrinks stacks. It must leave enough space for the function
  that is running, which only checks for that when it starts.

It only knew the needs of methods, and not the ones of blocks and lambdas. They wrote
  over the end of the stack.
*/

import expect show *
import system

/** The caller needs a lot of stack, but this function doesn't. */
last
    x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 x15 x16 x17 x18 x19 x20 x21 x22 x23 x24 x25 x26 x27 x28 x29 x30 x31 x32 x33 x34 x35 x36 x37 x38 x39 x40 x41 x42 x43 x44 x45 x46 x47 x48 x49 x50 x51 x52 x53 x54 x55 x56 x57 x58 x59 x60 x61 x62 x63 x64 x65 x66 x67 x68 x69 x70 x71 x72 x73 x74 x75 x76 x77 x78 x79 x80 x81 x82 x83 x84 x85 x86 x87 x88 x89 x90 x91 x92 x93 x94 x95 x96 x97 x98 x99:
  return x99

grow-stack depth/int -> int:
  return depth == 0 ? 0 : 1 + (grow-stack depth - 1)

collect-garbage -> none:
  system.process-stats --gc

main:
  test-lambda
  test-block

test-lambda:
  // The stack of a new task is only as big as needed.
  done := false
  task::
    v := 499
    grow-stack 200
    3.repeat: collect-garbage
    // Doesn't call anything while it pushes the arguments.
    expect-equals 499
        last v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v
    collect-garbage
    done = true
  while not done: sleep --ms=1

test-block:
  done := false
  task::
    run:
      v := 499
      grow-stack 200
      3.repeat: collect-garbage
      expect-equals 499
          last v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v v
      collect-garbage
    done = true
  while not done: sleep --ms=1

run [block]: block.call
