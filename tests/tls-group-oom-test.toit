// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A TLS session gives up its use of the shared TLS group exactly once, even if the stack
  can't grow because there is no memory left.

If the use was given up twice, then the group would be freed while other sessions still
  use it.
*/

import expect show *
import io
import monitor
import tls.session show Session tls-group-client_

class Cell:
  next/any
  data/any
  constructor .next .data=null:

ballast/Cell? := null

/** Fills the heap. Only leaves room for a few small objects, but not for a bigger stack. */
fill -> none:
  catch: while true: ballast = Cell ballast (ByteArray 200)
  catch: while true: ballast = Cell ballast
  10.repeat: if ballast: ballast = ballast.next

class In extends io.CloseableReader:
  read_ -> ByteArray?: return null
  close_ -> none:

class Out extends io.CloseableWriter:
  try-write_ data/io.Data from/int to/int -> int: return to - from
  close_ -> none:

class TestSession extends Session:
  succeeds/bool
  constructor.client --.succeeds: super.client In Out

  handshake_ tls-state/monitor.ResourceState_ --session-state/ByteArray?=null -> none:
    if not succeeds: throw "NO PEER"

/**
Calls the $block with more stack in use, so that the stack has to grow at another place.
The $wide parameter changes the size in smaller steps than the $depth.
*/
at-depth depth/int wide/int [block] -> none:
  if depth > 0: at-depth depth - 1 wide block
  else if wide == 0: block.call
  else if wide == 1: with-one 1 block
  else if wide == 2: with-two 1 2 block
  else: with-three 1 2 3 block

with-one a [block] -> none: block.call
with-two a b [block] -> none: block.call
with-three a b c [block] -> none: block.call

/**
Calls the $action in a new task, which has a small stack, while the heap is full.
Returns whether the action ran out of memory.
*/
run-without-memory depth/int wide/int action/Lambda -> bool:
  done := monitor.Latch
  task::
    // Filling the heap must not need more stack than there is already.
    at-depth 10 0: null
    exception := catch:
      fill
      at-depth depth wide: action.call
    ballast = null
    done.set exception
  exception := done.get
  return exception != null and exception != "NO PEER"

main:
  set-max-heap-size_ 100_000
  test-close
  test-handshake

test-close:
  failed := 0
  wrong := 0
  50.repeat: | depth/int |
    4.repeat: | wide/int |
      session := TestSession.client --succeeds
      session.handshake
      expect-equals 1 tls-group-client_.users_
      if run-without-memory depth wide (:: session.close): failed++
      // The finalizer does the same.
      session.close
      if tls-group-client_.users_ != 0:
        wrong++
        tls-group-client_.users_ = 0
  // The test is pointless if there was enough memory.
  expect failed > 10
  expect-equals 0 wrong

test-handshake:
  failed := 0
  wrong := 0
  // Stands for another session that uses the group.
  tls-group-client_.use
  50.repeat: | depth/int |
    4.repeat: | wide/int |
      session := TestSession.client --no-succeeds
      if run-without-memory depth wide (:: session.handshake): failed++
      // Other tasks that wait for this handshake have been told.
      expect-null session.handshake-in-progress_
      session.close
      if tls-group-client_.users_ != 1:
        wrong++
        tls-group-client_.users_ = 1
  expect failed > 10
  expect-equals 0 wrong
  tls-group-client_.unuse
