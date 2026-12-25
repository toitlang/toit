// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A TLS handshake that runs out of memory releases everything.

Only a few handshakes can run at the same time, on an ESP32 a single one. If one of them
  doesn't release its token, then no task can do a handshake anymore.
*/

import expect show *
import io
import monitor
import tls.session show Session

class Cell:
  next/any
  data/any
  constructor .next .data=null:

ballast/Cell? := null

/** Fills the heap, except for $spare small objects. */
fill --spare/int -> none:
  catch: while true: ballast = Cell ballast (ByteArray 200)
  catch: while true: ballast = Cell ballast
  spare.repeat: if ballast: ballast = ballast.next

class In extends io.CloseableReader:
  read_ -> ByteArray?: return null
  close_ -> none:

class Out extends io.CloseableWriter:
  try-write_ data/io.Data from/int to/int -> int: return to - from
  close_ -> none:

/** A session whose handshake fails after it has got everything it needs. */
class TestSession extends Session:
  constructor.client: super.client In Out

  handshake_ tls-state/monitor.ResourceState_ --session-state/ByteArray?=null -> none:
    throw "NO PEER"

/** Calls the $block with more stack in use, so that the stack has to grow at another place. */
at-depth depth/int [block] -> none:
  if depth == 0: block.call
  else: at-depth depth - 1 block

main:
  set-max-heap-size_ 100_000
  failed := 0
  40.repeat: | depth/int |
    25.repeat: | spare/int |
      session := TestSession.client
      done := monitor.Latch
      // A new task has a small stack.
      task::
        exception := catch: with-timeout --ms=5_000:
          at-depth depth:
            fill --spare=spare
            session.handshake
        ballast = null
        done.set exception
      exception := done.get
      expect (exception == "NO PEER" or exception == "OUT_OF_MEMORY" or exception == "ALLOCATION_FAILED" or exception == "MALLOC_FAILED")
      if exception != "NO PEER": failed++
      // Other tasks that wait for this handshake have been told.
      expect-null session.handshake-in-progress_
      session.close
  // The test is pointless if there was enough memory.
  expect failed > 100

  // Other sessions can still do a handshake.
  exception := catch: with-timeout --ms=5_000: TestSession.client.handshake
  expect-equals "NO PEER" exception
