// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A task whose wait ends with an error is no longer in the list of the tasks
  that wait.

A suspending task processes messages, which can throw (here an RPC reply
  handler that runs out of memory). The task used to stay in the list of the
  monitor it had waited in. The lists use the same field of the task, so when
  it waited in another monitor next, the two lists got mixed up, and a task
  behind it in the first list was never resumed: it slept forever, or waited
  for a free monitor forever.
*/

import expect show *
import monitor

import .message-error-util

main:
  run-in-process: | main-pid | spawn:: run-test main-pid:: test-sleep it
  run-in-process: | main-pid | spawn:: run-test main-pid:: test-enter it

/**
Waits in the $semaphore, with another task that waits behind this one there.
  This links the field that a stale entry in another list still uses.
*/
wait-with-another-task semaphore/monitor.Semaphore --ms/int -> none:
  task:: semaphore.down
  catch: with-timeout --ms=ms: semaphore.down

test-sleep errors/MessageErrors -> none:
  errors.request
  expect-equals "OUT_OF_MEMORY" (catch: sleep --ms=5_000)
  errors.stop

  is-awake := false
  task::
    sleep --ms=10
    is-awake = true
  // Lets the task sleep.
  yield
  semaphore := monitor.Semaphore
  wait-with-another-task semaphore --ms=500
  semaphore.up
  expect is-awake

test-enter errors/MessageErrors -> none:
  mutex := monitor.Mutex
  signal := monitor.Semaphore
  task:: mutex.do: signal.down
  // Lets the task take the mutex.
  yield
  errors.request
  expect-equals "OUT_OF_MEMORY" (catch: mutex.do: unreachable)
  errors.stop

  has-entered := false
  task:: mutex.do: has-entered = true
  // Lets the task wait for the mutex.
  yield
  semaphore := monitor.Semaphore
  task::
    // Runs when the main task waits in the semaphore, with a task behind it.
    yield
    signal.up
  wait-with-another-task semaphore --ms=500
  semaphore.up
  expect has-entered
