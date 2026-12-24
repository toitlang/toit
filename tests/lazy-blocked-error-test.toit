// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A task that gets an error while it waits for another task to initialize a
  global is no longer in the list of the tasks that wait for the global.

A suspending task processes messages, which can throw (here an RPC reply
  handler that runs out of memory). The task used to stay in the list, whose
  link is the field that monitors use, too. When the task waited in a monitor
  next, a task behind it in the list was never resumed: it waited for the
  initialized global forever.
*/

import expect show *
import monitor

import .message-error-util

main:
  run-in-process: | main-pid | spawn:: run-test main-pid:: test it

signal ::= monitor.Semaphore

global ::= initialize-global

initialize-global -> int:
  signal.down
  return 42

test errors/MessageErrors -> none:
  // Initializes the global of the semaphore.
  signal.count
  task:: global
  // Lets the task start with the initialization.
  yield
  errors.request
  expect-equals "OUT_OF_MEMORY" (catch: global)
  errors.stop

  value := null
  task:: value = global
  // Lets the task wait for the global.
  yield
  semaphore := monitor.Semaphore
  task:: semaphore.down
  task::
    // Runs when the main task waits in the semaphore, with a task behind it.
    yield
    signal.up
  catch: with-timeout --ms=500: semaphore.down
  semaphore.up
  expect-equals 42 value
  expect-equals 42 global
