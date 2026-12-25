// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor

/**
Tests how `defer` interacts with `with-timeout`, `Task.cancel`, and explicit
  `critical-do --no-respect-deadline`, verifying it behaves identically to
  `finally`.
*/

SHORT-MS ::= 10
// Long enough that the tests would time out.
FOREVER-MS ::= 1_000_000

main:
  test-timeout-non-yielding
  test-timeout-yielding-unprotected
  test-timeout-with-critical-do
  test-timeout-during-critical-cleanup
  test-cancel-non-yielding
  test-cancel-yielding-unprotected
  test-cancel-with-critical-do
  test-critical-do-with-inner-timeout

/**
Runs the $lambda in a task, and cancels it once it is blocked.

Returns the exception that escaped from the lambda.
*/
run-canceled lambda/Lambda -> any:
  done := monitor.Latch
  canceled-task := task:: report-exception lambda done
  sleep --ms=SHORT-MS
  canceled-task.cancel
  return done.get

report-exception lambda/Lambda done/monitor.Latch -> none:
  try:
    lambda.call
  finally: | is-exception exception |
    critical-do: done.set (is-exception ? exception.value : null)
    return

// Non-yielding `defer` bodies run on timeout expiration, just like `finally`.
test-timeout-non-yielding:
  log := []
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=SHORT-MS:
      defer: | is-exception exception |
        log.add "first $is-exception $(exception and exception.value)"
      defer:
        log.add "second"
      sleep --ms=FOREVER-MS
  expect-list-equals ["second", "first true $DEADLINE-EXCEEDED-ERROR"] log

// Unprotected yielding inside `defer` is interrupted when the deadline has
// already expired, matching `finally`.
test-timeout-yielding-unprotected:
  log := []
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=SHORT-MS:
      defer: log.add "outer"
      defer:
        log.add "inner-before-yield"
        sleep --ms=1
        log.add "not-reached"
      sleep --ms=FOREVER-MS
  expect-list-equals ["inner-before-yield", "outer"] log

// Explicit `critical-do --no-respect-deadline` inside `defer` allows yielding
// cleanup after a surrounding timeout expires, and restores the deadline.
test-timeout-with-critical-do:
  self := Task.current
  log := []
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=SHORT-MS:
      deadline := self.deadline
      expect-not-null deadline
      defer:
        expect-equals deadline self.deadline
        critical-do --no-respect-deadline:
          expect-null self.deadline
          sleep --ms=1
          log.add "first"
        expect-equals deadline self.deadline
      defer:
        critical-do --no-respect-deadline:
          sleep --ms=1
          log.add (catch: throw "caught")
      sleep --ms=FOREVER-MS
  expect-list-equals ["caught", "first"] log
  expect-null self.deadline

  // Also works when acquiring a mutex held by another task.
  mutex := monitor.Mutex
  latch := monitor.Latch
  task::
    mutex.do:
      latch.set null
      sleep --ms=(SHORT-MS * 5)
  latch.get
  log.clear
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=SHORT-MS:
      defer: critical-do --no-respect-deadline: mutex.do: log.add "in mutex"
      sleep --ms=FOREVER-MS
  expect-list-equals ["in mutex"] log

// Deadline expires while a `critical-do --no-respect-deadline` cleanup is
// running after a successful body; value is preserved and deadline is restored.
test-timeout-during-critical-cleanup:
  log := []
  result := with-timeout --ms=SHORT-MS:
    defer:
      critical-do --no-respect-deadline:
        sleep --ms=(SHORT-MS * 3)
        log.add "cleanup"
    42
  expect-equals 42 result
  expect-list-equals ["cleanup"] log

  // The next blocking operation after the critical cleanup throws.
  log.clear
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=SHORT-MS:
      if true:
        defer:
          critical-do --no-respect-deadline:
            sleep --ms=(SHORT-MS * 3)
            log.add "cleanup"
        log.add "body"
      sleep --ms=1
      log.add "not-reached"
  expect-list-equals ["body", "cleanup"] log

// Non-yielding `defer` bodies run on task cancellation, just like `finally`.
test-cancel-non-yielding:
  log := []
  e := run-canceled::
    defer: | is-exception exception |
      log.add "first $is-exception $(exception and exception.value)"
    defer: log.add "second"
    sleep --ms=FOREVER-MS
  expect-equals CANCELED-ERROR e
  expect-list-equals ["second", "first true $CANCELED-ERROR"] log

// Unprotected yielding inside `defer` is aborted on task cancellation,
// matching `finally`.
test-cancel-yielding-unprotected:
  log := []
  e := run-canceled::
    defer: log.add "outer"
    defer:
      log.add "inner-before-yield"
      sleep --ms=1
      log.add "not-reached"
    sleep --ms=FOREVER-MS
  expect-equals CANCELED-ERROR e
  expect-list-equals ["inner-before-yield", "outer"] log

// Explicit `critical-do` / `critical-do --no-respect-deadline` inside `defer`
// allows yielding cleanup during cancellation.
test-cancel-with-critical-do:
  log := []
  e := run-canceled::
    defer:
      critical-do:
        sleep --ms=1
        log.add "first"
    defer:
      critical-do --no-respect-deadline:
        sleep --ms=1
        log.add "second"
    sleep --ms=FOREVER-MS
  expect-equals CANCELED-ERROR e
  expect-list-equals ["second", "first"] log

  // The task is canceled while the critical cleanup is running.
  log.clear
  in-cleanup := monitor.Latch
  done := monitor.Latch
  canceled-task := task:: report-exception (::
    if true:
      defer:
        critical-do:
          in-cleanup.set null
          sleep --ms=SHORT-MS
          log.add "cleanup"
      log.add "body"
    sleep --ms=1
    log.add "not-reached"
  ) done
  in-cleanup.get
  canceled-task.cancel
  expect-equals CANCELED-ERROR done.get
  expect-list-equals ["body", "cleanup"] log

// Bounded critical cleanup can be composed explicitly with `critical-do` and
// `with-timeout`.
test-critical-do-with-inner-timeout:
  log := []
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=SHORT-MS:
      defer:
        critical-do --no-respect-deadline:
          e := catch:
            // Generous enough for a short sleep on Windows (15.6 ms timer tick).
            with-timeout --ms=200:
              sleep --ms=1
              log.add "ran"
              sleep --ms=FOREVER-MS
          expect-equals DEADLINE-EXCEEDED-ERROR e
          log.add "bounded"
      sleep --ms=FOREVER-MS
  expect-list-equals ["ran", "bounded"] log
