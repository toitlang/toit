// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A task that leaves a monitor method because of an error doesn't release the
  monitor if another task owns it.

A canceled (or timed-out) `await` waits until it can take the monitor back.
  The task processes messages while it waits, which can throw (here an RPC
  reply handler that runs out of memory). The error then leaves the monitor
  method while another task is inside the monitor. The end of the method
  used to release that task's lock, so a third task could enter as well.
*/

import expect show *
import monitor

import .message-error-util

main:
  run-in-process: | main-pid | spawn:: run-test main-pid:: test it

monitor Exclusive:
  inside_ := null

  /** Waits until canceled. */
  wait -> none:
    await: false

  /**
  Stays inside the monitor until the $signal is up. Runs the $on-inside
    lambda when it is inside.
  */
  hold signal/monitor.Semaphore on-inside/Lambda -> none:
    inside_ = "holder"
    on-inside.call
    signal.down
    inside_ = null

  enter -> any:
    return inside_

test errors/MessageErrors -> none:
  exclusive := Exclusive
  signal := monitor.Semaphore
  done := monitor.Semaphore
  exception := null
  inside-before := null
  inside-at-enter := "not entered"
  waiter := task::
    exception = catch: exclusive.wait
    // The task is canceled.
    critical-do:
      errors.stop
      // The holder is still inside.
      inside-before = exclusive.inside_
      task::
        // Waits until the holder has left.
        inside-at-enter = exclusive.enter
        done.up
      yield
      signal.up
      done.up
  // Lets the waiter wait.
  yield
  exclusive.hold signal::
    waiter.cancel
    // The message is handled while the waiter waits for this task to leave.
    errors.request
  2.repeat: done.down
  expect-equals "OUT_OF_MEMORY" exception
  expect-equals "holder" inside-before
  expect-null inside-at-enter
