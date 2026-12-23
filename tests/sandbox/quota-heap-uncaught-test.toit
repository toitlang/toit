// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
An allocation that fails at the heap quota outside any `catch` ends the
  container with the uncaught OUT_OF_MEMORY, as any uncaught exception
  does (exit value 1), and nothing else: the driver, the system process and
  the next containers keep running.

The container fills its heap to the quota (byte arrays, each fill inside a
  catch), then allocates two-word objects in a loop without a catch until
  one fails, on every word size and page size: the heap is then full to its
  last words while the exception is raised and the container ends. An
  earlier copy of try-finally-resource-test allocated a list right after
  such a fill (without the two-word objects) and ended this way, on the
  32-bit host build only.
*/

import expect show *
import system.containers

class Cell:
  next/any
  constructor .next:

ROLE-KEY ::= "role"
FILL ::= "fill"
IDLE ::= "idle"

main args:
  if args is Map:
    if args[ROLE-KEY] == IDLE: return
    fill-then-allocate
    // Not reached: the loop above ends with the uncaught exception.
    exit 3
  3.repeat:
    container := containers.start containers.current {ROLE-KEY: FILL}
        --untrusted
        --quotas={"heap": 2_000_000}
    expect-equals 1 container.wait
  // The next container with the same quota starts and ends normally.
  container := containers.start containers.current {ROLE-KEY: IDLE}
      --untrusted
      --quotas={"heap": 2_000_000}
  expect-equals 0 container.wait
  print "OK"

fill-then-allocate -> none:
  filler := []
  [4_000, 256, 16].do: | size/int |
    catch:
      while true: filler.add (ByteArray size)
  chain := null
  while true: chain = Cell chain
