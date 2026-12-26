// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor

/**
Tests the interaction of statemachines with tasks.
*/

log/List := []

main:
  with-timeout --ms=20_000:
    test-run
    test-run-of-outer-state
    test-run-in-one-state
    test-run-starts-after-chain
    test-run-ends-by-itself
    test-run-with-block
    test-local-events
    test-cleanup-calls-machine
    test-cleanup-waits
    test-enter-is-not-canceled
    test-leave-is-protected
    test-initial-failure
    test-events-wait
    test-event-timeout
    test-event-cancel
    test-await
    test-await-state-changed
    test-await-timeout
    test-await-in-run
    test-await-with-pending-change
    test-await-condition-changes-state
    test-starvation
    test-become-loses
    test-event-of-run-loses
    test-await-with-this

/** Waits for the $condition. The tests must not depend on the precision of the timers. */
wait-until [condition]:
  while not condition.call: sleep --ms=1

check-log expected/List -> none:
  expect-list-equals expected log
  log = []

/** Runs the $code in a task, and returns its result or exception. */
in-task code/Lambda -> monitor.Latch:
  result := monitor.Latch
  task::
    value := null
    exception := catch: value = code.call
    critical-do: result.set (exception or value)
  return result

statemachine Run:
  pause-ms/int
  constructor --.pause-ms=1:

  stop -> none:
  is-done -> bool: return false
  wait-done -> none: await: is-done

  initial state working:
    run:
      try:
        2.repeat:
          log.add it
          sleep --ms=pause-ms
        become done "result"
      finally:
        log.add "cleanup"
    enter: log.add "enter working"
    leave: log.add "leave working"
    stop: become done "stopped"

  state done text/string:
    is-done: return true
    enter: log.add "done $text"

test-run:
  machine := Run
  // The code only runs when this task waits.
  check-log ["enter working"]
  machine.wait-done
  check-log [0, 1, "cleanup", "leave working", "done result"]

  // Leave the state before `run` has started.
  machine = Run
  machine.stop
  check-log ["enter working", "leave working", "done stopped"]
  yield
  check-log []

  machine = Run --pause-ms=15_000
  yield
  machine.stop
  // `leave` waits for the cleanup of `run`.
  check-log ["enter working", 0, "cleanup", "leave working", "done stopped"]

statemachine OuterRun:
  next -> none:
  tick -> none: throw "NOT_ALLOWED"
  has-ticked -> bool: return false
  finish -> none: become finished
  initial state outer:
    ticks := 0
    tick: ticks++
    has-ticked: return ticks > 0
    run:
      while true:
        sleep --ms=1
        tick
    leave: log.add ticks > 0
    initial state one:
      run:
        try: sleep --ms=15_000
        finally: log.add "one"
      next: become two
    state two:
      next: become one
  state finished:

test-run-of-outer-state:
  machine := OuterRun
  wait-until: machine.has-ticked
  machine.next
  sleep --ms=3
  machine.next
  check-log ["one"]
  yield  // Starts the `run` of the inner state.
  machine.finish
  check-log ["one", true]
  sleep --ms=3
  check-log []

/**
A machine in which only one inner state has a `run`, and no state has `enter` or
  `leave`.
*/
statemachine OneRun:
  go target/string -> none:
    if target == "plain": become plain
    if target == "other": become other
    if target == "runner": become runner
  ticks := 0

  initial state plain:
  state outer:
    initial state other:
    state runner:
      run:
        try:
          while true:
            ticks++
            sleep --ms=1
        finally:
          log.add "stopped"

test-run-in-one-state:
  machine := OneRun
  machine.go "other"
  sleep --ms=3
  expect-equals 0 machine.ticks
  machine.go "runner"
  wait-until: machine.ticks > 1
  check-log []
  // The code is stopped before the event returns.
  machine.go "other"
  check-log ["stopped"]
  ticks := machine.ticks
  sleep --ms=3
  expect-equals ticks machine.ticks
  // It starts again, also when the state is entered from the outside.
  machine.go "plain"
  machine.go "runner"
  wait-until: machine.ticks > ticks
  machine.go "plain"
  check-log ["stopped"]

statemachine Chain:
  initial state start:
    run: become outer
  state outer:
    run: log.add "run outer"
    initial state one:
      enter: become two
      run: log.add "run one"
    state two:
      run: log.add "run two"

test-run-starts-after-chain:
  Chain
  wait-until: log.size == 2
  // The state 'one' was only passed through.
  check-log ["run outer", "run two"]

statemachine Ends:
  value := 0
  get -> int: return value
  finish -> none:
  initial state only:
    run:
      if value == 0:
        value = 1
        return
      value = 2
    finish: become end
  state end:

test-run-ends-by-itself:
  machine := Ends
  yield
  expect-equals 1 machine.get
  yield
  machine.finish

statemachine WithBlock:
  each [block] -> none: 3.repeat: block.call it
  name -> string: return "start"
  initial state start:
    run:
      each:
        log.add it
        if it == 1: become end it
      log.add "not reached"
  state end value/int:
    name: return "end $value"

test-run-with-block:
  machine := WithBlock
  yield
  yield
  expect-equals "end 1" machine.name
  check-log [0, 1]

statemachine Local:
  leave-it -> none:
  initial state one:
    count := 0
    add -> int:
      before := count
      yield
      count = before + 1
      return count
    run:
      add
      add
      log.add count
      critical-do: sleep --ms=2
      log.add (catch: add)
    leave-it: become two
  state two:

test-local-events:
  machine := Local
  wait-until: log.size == 1
  // The state waits for `run`, which still can call its methods.
  machine.leave-it
  check-log [2, null]

statemachine Cleanup:
  value := 0
  close -> none:
  helper x/int -> int:
    yield
    value += x
    return value
  change -> none: become closed
  initial state opened:
    run:
      try:
        sleep --ms=1000
      finally:
        critical-do:
          // The event that closes the machine isn't done. A lock would lead to a deadlock.
          log.add (helper 1)
          sleep --ms=1
          log.add (local 1)
          log.add (catch: change)
          log.add (catch: become closed)
    local x -> int: return helper x
    leave: log.add "leave"
    close: become closed
  state closed:

test-cleanup-calls-machine:
  machine := Cleanup
  yield
  other := in-task::
    // Has to wait for the event that closes the machine.
    sleep --ms=1
    machine.helper 10
  machine.close
  check-log [1, 2, "STATE_CHANGED", "STATE_CHANGED", "leave"]
  expect-equals 12 other.get

statemachine CleanupWaits:
  close -> none:
  initial state opened:
    run:
      try:
        sleep --ms=1000
      finally:
        critical-do: log.add (catch: await: false)
    close: become closed
  state closed:

test-cleanup-waits:
  machine := CleanupWaits
  yield
  machine.close
  check-log ["ALREADY_CHANGING_STATE"]

statemachine NotCanceled:
  go -> none:
  initial state one:
    run:
      go
      log.add "after go: $Task.current.is-canceled"
      sleep --ms=1000
      log.add "not reached"
    leave:
      sleep --ms=1
      log.add "leave"
    go: become two
  state two:
    enter:
      sleep --ms=1
      log.add "enter: $Task.current.is-canceled"

test-enter-is-not-canceled:
  machine := NotCanceled
  wait-until: log.size == 3
  check-log ["leave", "enter: false", "after go: true"]

statemachine Protected:
  go -> none:
  initial state one:
    leave:
      sleep --ms=5
      log.add "left"
    go: become two
  state two:
    enter: log.add "enter"

test-leave-is-protected:
  machine := Protected
  with-timeout --ms=2: machine.go
  check-log ["left", "enter"]

  machine = Protected
  canceled := task::
    try: sleep --ms=1000
    finally: machine.go
  yield
  canceled.cancel
  wait-until: log.size == 2
  check-log ["left", "enter"]

statemachine InitialFailure:
  initial state outer:
    run: log.add "run"
    leave: log.add "leave"
    initial state inner:
      enter: throw "INNER"

test-initial-failure:
  expect-throw "INNER": InitialFailure
  sleep --ms=2
  check-log ["leave"]

statemachine Slow:
  gate/monitor.Latch
  constructor .gate:
  slow -> int:
    log.add "slow"
    gate.get
    log.add "done"
    return 1
  // Private methods are events, too.
  private_ -> int: return slow
  fast -> int:
    log.add "fast"
    return 2
  initial state only:

test-events-wait:
  gate := monitor.Latch
  machine := Slow gate
  first := in-task:: machine.private_
  yield
  task::
    // Gives the other task the time to call the machine.
    3.repeat: yield
    gate.set true
  expect-equals 2 machine.fast
  check-log ["slow", "done", "fast"]
  expect-equals 1 first.get

test-event-timeout:
  gate := monitor.Latch
  machine := Slow gate
  first := in-task:: machine.slow
  yield
  expect-throw DEADLINE-EXCEEDED-ERROR: with-timeout --ms=2: machine.fast
  check-log ["slow"]
  gate.set true
  expect-equals 1 first.get
  expect-equals 2 machine.fast
  log = []

test-event-cancel:
  gate := monitor.Latch
  machine := Slow gate
  first := in-task:: machine.slow
  yield
  waiting := task::
    try: machine.fast
    finally: log.add "canceled"
  yield
  waiting.cancel
  yield
  check-log ["slow", "canceled"]
  gate.set true
  expect-equals 1 first.get
  expect-equals 2 machine.fast
  log = []

statemachine Counter:
  count := 0
  increment -> none: count++
  wait-for x/int -> string:
    await: count >= x
    // No other event runs between the condition and this line.
    return "$count"
  try-wait-for x/int --ms/int -> bool:
    return try-await --deadline=(Time.monotonic-us + ms * 1000): count >= x
  current -> int: return count
  initial state only:

test-await:
  machine := Counter
  waiting := in-task:: machine.wait-for 2
  yield
  2.repeat: machine.increment
  expect-equals "2" waiting.get
  // From the outside, with a condition that calls a method.
  other := in-task::
    machine.await: machine.current == 4
    "other"
  yield
  machine.increment
  yield
  expect-not other.has-value
  machine.increment
  expect-equals "other" other.get

test-await-timeout:
  machine := Counter
  expect-not (machine.try-wait-for 1 --ms=2)
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=2: machine.wait-for 1
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=2: machine.await: false
  expect-not (machine.try-await --deadline=Time.monotonic-us: false)
  waiting := in-task:: machine.try-wait-for 1 --ms=1000
  yield
  machine.increment
  expect-equals true waiting.get

statemachine Waiting:
  ready := false
  go -> none:
  request -> string: return "-"
  wait-in-machine -> string:
    await: ready
    return "machine"
  set-ready -> none: ready = true

  initial state one:
    request:
      try:
        await: ready
        return "ready"
      finally: | is-exception _ |
        // The rest of the event still owns the machine.
        log.add "finally $is-exception"
    go: become two
  state two:

test-await-state-changed:
  machine := Waiting
  waiting := in-task:: machine.request
  waiting-in-machine := in-task:: machine.wait-in-machine
  yield
  machine.go
  expect-equals "STATE_CHANGED" waiting.get
  check-log ["finally true"]
  // Methods of the machine don't depend on the state.
  expect-not waiting-in-machine.has-value
  machine.set-ready
  expect-equals "machine" waiting-in-machine.get

  machine = Waiting
  waiting = in-task:: machine.request
  yield
  machine.set-ready
  expect-equals "ready" waiting.get
  check-log ["finally false"]

statemachine AwaitInRun:
  data := 0
  put x/int -> none: data = x
  stop -> none:
  initial state reading:
    run:
      try:
        while true:
          await: data != 0
          if data < 0: become failed
          log.add data
          data = 0
      finally:
        log.add "stopped"
    stop: become stopped
  state failed:
    enter: log.add "failed"
  state stopped:

test-await-in-run:
  machine := AwaitInRun
  yield
  machine.put 1
  wait-until: log.size == 1
  machine.put 2
  wait-until: log.size == 2
  machine.put -1
  wait-until: log.size == 4
  check-log [1, 2, "stopped", "failed"]
  machine = AwaitInRun
  yield
  machine.stop
  check-log ["stopped"]

statemachine Pending:
  go -> none:
  initial state one:
    go:
      change
      await: true
    change: become two
  state two:

test-await-with-pending-change:
  machine := Pending
  expect-throw "ALREADY_CHANGING_STATE": machine.go

statemachine BadCondition:
  change -> bool:
    helper
    return true
  helper -> none:
  name -> string: return "one"
  initial state one:
    helper: become two
  state two:
    name: return "two"

test-await-condition-changes-state:
  machine := BadCondition
  expect-throw "ALREADY_CHANGING_STATE":
    machine.await:
      machine.change
      false
  expect-equals "one" machine.name

/** A task that calls the machine all the time doesn't keep other tasks from doing so. */
test-starvation:
  machine := Counter
  is-done := false
  busy := task::
    while not is-done:
      machine.increment
      yield
  waiting := in-task::
    3.repeat: machine.wait-for machine.current + 1
    "done"
  expect-equals "done" waiting.get
  is-done = true

statemachine Loses:
  gate/monitor.Latch ::= monitor.Latch
  close -> none:
  name -> string: return "one"
  initial state one:
    run:
      gate.get
      catch --unwind:
        try:
          become two
        finally: | is-exception exception |
          log.add (is-exception ? exception.value : "ok")
    close:
      // The `run` code asks for its change while this event is still active.
      gate.set true
      critical-do: sleep --ms=2
      become three
  state two:
    name: return "two"
  state three:
    name: return "three"

test-become-loses:
  machine := Loses
  yield
  machine.close
  expect-equals "three" machine.name
  expect-equals 1 log.size
  expect (log[0] == "STATE_CHANGED" or log[0] == CANCELED-ERROR)
  log = []

statemachine EventLoses:
  is-critical/bool
  is-calling := false
  constructor --.is-critical:

  finish -> none:
  stop -> none:
  is-stopped -> bool: return false

  initial state working:
    finish:
      log.add "finish"
      become finished
    stop:
      wait-until: is-calling
      become stopped
    run:
      yield
      is-calling = true
      // Has to wait for `stop`, which is faster.
      if is-critical:
        critical-do: finish
      else:
        finish
      log.add "not reached"

  state finished:
  state stopped:
    is-stopped: return true

test-event-of-run-loses:
  machine := EventLoses --is-critical=false
  machine.stop
  expect machine.is-stopped
  // The task was canceled while it was waiting.
  check-log []

  machine = EventLoses --is-critical
  machine.stop
  expect machine.is-stopped
  check-log ["finish"]

statemachine AwaitWithThis:
  request -> none:
  go -> none:
  is-ready -> bool: return true
  initial state waiting:
    is-ready: return false
    request: this.await: is-ready
    go: become ready
  state ready:

test-await-with-this:
  machine := AwaitWithThis
  waiting := in-task:: machine.request
  yield
  machine.go
  expect-equals "STATE_CHANGED" waiting.get
