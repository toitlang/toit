// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import system show process-stats STATS-INDEX-GC-COUNT

// Tests `yield` and the waits in monitors, alone and with other tasks.

main:
  test-round-robin
  test-alone-handles-messages
  test-alone-runs-resumed-task
  test-wait-alone
  test-wait-with-yielding-task
  test-wait-with-pending-notification
  test-late-sleep
  test-flood
  test-remaining-messages

// Running tasks take turns in the order in which they were started.
test-round-robin:
  log := []
  task::
    3.repeat:
      log.add "a$it"
      yield
  task::
    3.repeat:
      log.add "b$it"
      yield
  3.repeat:
    log.add "main$it"
    yield
  expect-equals ["main0", "a0", "b0", "main1", "a1", "b1", "main2", "a2", "b2"] log
  // Let the tasks finish.
  yield
  yield

class FlagHandler implements SystemMessageHandler_:
  static TYPE ::= 998
  handled := false

  on-message type/int gid/int pid/int message/any -> none:
    handled = true

// A yield of the only running task handles the pending messages.
test-alone-handles-messages:
  handler := FlagHandler
  set-system-message-handler_ FlagHandler.TYPE handler
  try:
    expect (process-send_ Process.current.id FlagHandler.TYPE null)
    yield
    expect handler.handled
  finally:
    clear-system-message-handler_ FlagHandler.TYPE

// A task that the message processing of a yield resumes runs in that yield,
// even when the yielding task was the only running task before.
test-alone-runs-resumed-task:
  ran := false
  sleeper := task::
    // No yield when the sleep ends: the task runs to its end at once.
    critical-do: sleep --ms=10
    ran = true
  sleeper-impl := sleeper as Task_
  yields := 0
  while not ran:
    yield
    yields++
    // The sleeper only becomes a running task again when this task handles
    // the timer's message in a yield. It must have run before that yield
    // returned.
    expect (ran or sleeper-impl.state_ != Task_.STATE-RUNNING)
  expect yields > 1

// A wait of the only task ends when the message processing resumes it.
test-wait-alone:
  start := Time.monotonic-us
  sleep --ms=10
  expect Time.monotonic-us - start >= 10_000

// A wait ends when another task, which yields, resumes it through the
// message processing.
test-wait-with-yielding-task:
  stop := false
  yields := 0
  task::
    while not stop:
      yield
      yields++
  sleep --ms=10
  stop = true
  expect yields > 0
  yield

monitor Waiter:
  // Waits for a notification that is already in the mailbox when the wait starts.
  wait-for-pending-notification -> none:
    timer := Timer_
    timer.set-target this
    timer.arm Time.monotonic-us + 1_000
    while not task-has-messages_: null
    evaluated := false
    await:
      result := evaluated
      evaluated = true
      result
    timer.close

// A wait lets the other tasks run, even if the wait is over as soon as it has
// handled the messages. Otherwise a task that sleeps for a shorter time than it
// takes to handle its messages keeps the others from running.
test-wait-with-pending-notification:
  stop := false
  turns := 0
  task::
    while not stop:
      turns++
      yield
  waiter := Waiter
  // No yield when the monitor method ends.
  critical-do:
    3.repeat:
      before := turns
      waiter.wait-for-pending-notification
      expect turns > before
  stop = true
  yield

// A sleep whose time is already over lets the other tasks run, too. Otherwise a
// periodic task that is always late keeps them from running.
test-late-sleep:
  stop := false
  turns := 0
  task::
    while not stop:
      turns++
      yield
  [0, -5].do: | ms/int |
    before := turns
    sleep --ms=ms
    expect turns > before
  // The task can be canceled in the meantime.
  canceled := false
  sleeper := task::
    try:
      sleep --ms=0
    finally:
      canceled = Task.current.is-canceled
  task:: sleeper.cancel
  3.repeat: yield
  expect canceled
  stop = true
  yield

/** Sends the next message whenever it handles one, so there is always one waiting. */
class FloodHandler implements SystemMessageHandler_:
  static TYPE ::= 999
  // Ends the flood if no task gets to stop it.
  static LIMIT ::= 20_000
  handled := 0
  stop := false

  start -> none:
    set-system-message-handler_ TYPE this
    handled = 0
    stop = false
    send_

  on-message type/int gid/int pid/int message/any -> none:
    handled++
    if handled == LIMIT: stop = true
    if not stop: send_

  send_ -> none:
    process-send_ Process.current.id TYPE null

// Tasks run, even if there is always another message.
test-flood:
  flood := FloodHandler
  // The current task is the only one that is ready to run.
  flood.start
  3.repeat: yield
  sleep --ms=1
  flood.stop = true
  expect flood.handled < FloodHandler.LIMIT
  yield

  // Other tasks are ready to run, too.
  flood.start
  turns := 0
  task::
    while not flood.stop:
      turns++
      yield
  10.repeat: yield
  sleep --ms=1
  // A task that ends handles messages, too.
  task:: null
  10.repeat: yield
  flood.stop = true
  expect flood.handled < FloodHandler.LIMIT
  expect turns >= 20
  yield

COUNT ::= 100

class CountingHandler implements SystemMessageHandler_:
  static TYPE ::= 997
  parent/int
  handled := 0
  constructor .parent:
  on-message type/int gid/int pid/int message/any -> none:
    if ++handled != COUNT: return
    // Keeps the process alive.
    task:: process-send_ parent TYPE COUNT

class ResultHandler implements SystemMessageHandler_:
  result := null
  on-message type/int gid/int pid/int message/any -> none: result = message

wait-for-result [block] -> any:
  handler := ResultHandler
  set-system-message-handler_ CountingHandler.TYPE handler
  block.call Process.current.id
  with-timeout --ms=10_000:
    while not handler.result: sleep --ms=1
  return handler.result

// A process handles all its messages before it ends.
test-remaining-messages:
  [false, true].do: | with-task/bool |
    result := wait-for-result: | parent/int |
      spawn::
        set-system-message-handler_ CountingHandler.TYPE (CountingHandler parent)
        if with-task:
          task --background::
            while true: yield
        // Finalizers are handled first. They don't keep the process alive.
        COUNT.repeat: add-finalizer Object:: null
        gc-now
        COUNT.repeat: process-send_ Process.current.id CountingHandler.TYPE null
    expect-equals COUNT result

gc-now:
  before := (process-stats)[STATS-INDEX-GC-COUNT]
  while (process-stats)[STATS-INDEX-GC-COUNT] == before: ByteArray 1000
