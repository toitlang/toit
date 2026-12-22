// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that tasks that are canceled or time out while they wait for a $Signal or
  $Mailbox don't affect the other tasks.
*/

import expect show *
import monitor show Mailbox Semaphore Signal

main:
  with-timeout --ms=20_000:
    test-signal-timeout
    test-signal-canceled-after-raise
    test-signal-order
    test-signal-tickets-are-taken-back
    test-mailbox-withdrawn
    test-mailbox-reply-ignored
    test-mailbox-replied

test-signal-timeout:
  signal := Signal
  done := Semaphore
  woken := []
  task::
    expect-throw DEADLINE-EXCEEDED-ERROR: with-timeout --ms=1: signal.wait
    done.up
  2.repeat: | id |
    task::
      signal.wait
      woken.add id
      done.up
  done.down
  signal.raise --max=1
  done.down
  expect-equals [0] woken
  signal.raise --max=1
  done.down
  expect-equals [0, 1] woken

test-signal-canceled-after-raise:
  // The first task was chosen, but is canceled before it runs.
  signal := Signal
  done := Semaphore
  first := task::
    try:
      signal.wait
    finally:
      critical-do: done.up
  task::
    signal.wait
    done.up
  yield
  critical-do: // Don't yield when leaving the monitor.
    signal.raise --max=1
    first.cancel
  2.repeat: done.down

  // If all were chosen, then a later task is not woken up.
  done = Semaphore
  woken := false
  first = task::
    try:
      signal.wait
    finally:
      critical-do: done.up
  yield
  later := null
  critical-do:
    signal.raise
    first.cancel
    later = task::
      signal.wait
      woken = true
  done.down
  10.repeat: yield
  expect-not woken
  later.cancel

/** Raises wake tasks in the order in which they started to wait. */
test-signal-order:
  signal := Signal
  done := Semaphore
  woken := []
  timeouts := {1, 2, 4, 7}
  8.repeat: | id |
    task::
      if timeouts.contains id:
        catch: with-timeout --ms=(1 + id): signal.wait
      else:
        signal.wait
        woken.add id
      done.up
  timeouts.size.repeat: done.down
  signal.raise --max=2
  2.repeat: done.down
  expect-equals [0, 3] woken
  signal.raise --max=10
  2.repeat: done.down
  expect-equals [0, 3, 5, 6] woken

test-signal-tickets-are-taken-back:
  signal := Signal
  done := Semaphore
  task::
    signal.wait
    done.up
  yield
  100.repeat:
    catch: with-timeout --us=1: signal.wait
  expect-equals 1 signal.awaited_
  signal.raise --max=1
  done.down

test-mailbox-withdrawn:
  // The message is withdrawn if nobody received it.
  mailbox := Mailbox
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=1: mailbox.send "withdrawn"
  start-server mailbox
  expect-equals "reply to b" (mailbox.send "b")

test-mailbox-reply-ignored:
  // The reply to a message whose sender gave up isn't given to another sender.
  mailbox := Mailbox
  start-server mailbox
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=1: mailbox.send "a"
  expect-equals "reply to b" (mailbox.send "b")
  expect-equals "reply to c" (mailbox.send "c")

test-mailbox-replied:
  // The sender is canceled after the reply was given.
  mailbox := Mailbox
  done := Semaphore
  sender := task::
    try:
      mailbox.send "a"
    finally:
      critical-do: done.up
  expect-equals "a" mailbox.receive
  critical-do:
    mailbox.reply "unused"
    sender.cancel
  done.down
  start-server mailbox
  expect-equals "reply to b" (mailbox.send "b")

start-server mailbox/Mailbox:
  task --background::
    while true:
      message := mailbox.receive
      sleep --ms=10
      mailbox.reply "reply to $message"
