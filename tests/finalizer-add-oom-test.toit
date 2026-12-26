// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A finalizer that can't be added to the pending finalizers, because there isn't enough
  memory for the task that runs them, isn't pending. The caller adds it again later,
  and it must run only once.
*/

import core.finalization show *
import expect show *

HEAP ::= 150_000

class Cell:
  next/any
  data/any
  constructor .next .data=null:

ballast/Cell? := null

fill-memory free/int -> none:
  reserve/ByteArray? := ByteArray free
  [4_000, 500, 50].do: | size/int |
    catch: while true: ballast = Cell ballast (ByteArray size)
  catch: while true: ballast = Cell ballast
  reserve = null

pending/FinalizationStack_ := FinalizationStack_
finalizer/Lambda := :: null
memory-is-full := false

/**
Adds the finalizer when the stack has $coarse and $fine additional frames.
The frames have different sizes, so that all fill levels of the stack are tested.
*/
add coarse/int fine/int -> none:
  if coarse > 0:
    add coarse - 1 fine
    return
  add-fine fine 0

add-fine fine/int unused/int -> none:
  next := fine - 1
  if fine > 0:
    add-fine next unused
    return
  while not memory-is-full: yield
  pending.add finalizer

main:
  set-max-heap-size_ HEAP
  runs := 0
  added := 0
  failed := 0
  finalizer = :: runs++
  // Every attempt needs a new task, as stacks never shrink.
  [0, 500, 3_000].do: | free/int |
    40.repeat: | coarse/int |
      8.repeat: | fine/int |
        pending = FinalizationStack_
        // The list has space for the finalizer. Only the task needs memory.
        pending.lambdas_.add finalizer
        pending.lambdas_.remove-last
        memory-is-full = false
        success/bool? := null
        task::
          exception := catch: add coarse fine
          success = not exception
        yield
        catch: fill-memory free
        memory-is-full = true
        while success == null: catch: yield
        ballast = null
        if success:
          added++
        else:
          failed++
          expect pending.lambdas_.is-empty
        yield
  sleep --ms=10
  expect-equals added runs
  // The test is only useful if it has seen both.
  expect failed > 0
  expect added > 0
  print "added $added failed $failed"
