// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor

/**
Tests a statemachine that has a slow operation, by opening and closing it at all
  possible points of time.
*/

log := []

class Modem:
  static open := 0
  static link/Link? := null
  fails/int := ?
  connect-ms/int
  // If given, then the modem only connects when the gate is open.
  gate/monitor.Latch?
  started/monitor.Latch ::= monitor.Latch
  constructor --.fails=0 --.connect-ms=1 --.gate=null:
  connect -> Link:
    if not started.has-value: started.set true
    if gate: gate.get
    else: sleep --ms=connect-ms
    if fails > 0:
      fails--
      throw "NO_CARRIER"
    return Link

class Link:
  received ::= monitor.Channel 4
  constructor:
    Modem.open++
    Modem.link = this
  close:
    // Closing takes a while, as it does with a real modem.
    sleep --ms=5
    Modem.open--
  read: return received.receive

statemachine Connection:
  modem_/Modem

  constructor .modem_:

  // The events.
  open -> none: throw "ALREADY_OPEN"
  close -> none: become closed
  on-lost_ -> none:
  abstract name -> string
  is-online -> bool: return false
  send data/string -> none: throw "NOT_CONNECTED"

  wait-online -> none: await: is-online

  initial state closed:
    name: return "closed"
    open: become connecting 0
    close: log.add "already closed"

  state connecting attempt/int:
    name: return "connecting"
    close:
      if modem_.gate and not modem_.gate.has-value:
        // The modem connects in the meantime.
        modem_.gate.set true
        10.repeat: yield
      become closed
    run:
      sleep --ms=attempt * 10
      link/Link? := null
      failure := catch: link = modem_.connect
      if failure and attempt == 2: become failed failure
      if failure: become connecting (attempt + 1)
      // Only if another event was faster.
      try:
        become online link
      finally: | is-exception _ |
        if is-exception: critical-do --no-respect-deadline: link.close

  state failed reason/any:
    name: return "failed: $reason"
    open: become connecting 0

  state online link/Link:
    name: return "online"
    is-online: return true
    enter: log.add "enter online"
    leave:
      link.close
      log.add "leave online"
    send data: log.add "sent $data"
    on-lost_: become connecting 0
    run:
      try:
        while true:
          data := link.read
          if data == "bye": become closed
          if data == "lost": on-lost_
          log.add "got $data"
      finally:
        log.add "reader done"

main:
  with-timeout --ms=20_000:
    test-normal
    test-peer-closes
    test-run-calls-event
    test-retry
    test-close-while-connecting
    test-close-in-canceled-task
    test-two-tasks
    test-sweep
    test-lost-race

/** Waits for the $condition. The tests must not depend on the precision of the timers. */
wait-until [condition]:
  while not condition.call: sleep --ms=1

check expected/List:
  expect-list-equals expected log
  log.clear
  expect-equals 0 Modem.open

test-normal:
  c := Connection Modem
  expect-equals "closed" c.name
  expect-throw "NOT_CONNECTED": c.send "x"
  c.open
  expect-equals "connecting" c.name
  expect-throw "ALREADY_OPEN": c.open
  c.wait-online
  c.send "x"
  c.close
  expect-equals "closed" c.name
  c.close
  // The run code is done with its cleanup before the state is left.
  check ["enter online", "sent x", "reader done", "leave online", "already closed"]

test-peer-closes:
  c := Connection Modem
  c.open
  c.wait-online
  Modem.link.received.send "hi"
  Modem.link.received.send "bye"
  wait-until: c.name == "closed"
  check ["enter online", "got hi", "reader done", "leave online"]

test-run-calls-event:
  c := Connection Modem
  c.open
  c.wait-online
  Modem.link.received.send "lost"
  wait-until: (log.filter: it == "enter online").size == 2
  c.wait-online
  yield  // Starts the `run` of the new state.
  c.close
  expect-equals "closed" c.name
  expect-equals 2 (log.filter: it == "leave online").size
  expect-equals 2 (log.filter: it == "reader done").size
  log.clear
  expect-equals 0 Modem.open

test-retry:
  c := Connection (Modem --fails=2)
  c.open
  c.wait-online
  c.close
  check ["enter online", "reader done", "leave online"]
  c = Connection (Modem --fails=9)
  c.open
  wait-until: c.name == "failed: NO_CARRIER"
  check []

test-close-while-connecting:
  // Takes so long that it can't be connected when the test closes it.
  modem := Modem --connect-ms=15_000
  c := Connection modem
  c.open
  modem.started.get
  c.close
  expect-equals "closed" c.name
  sleep --ms=5
  expect-equals "closed" c.name
  check []

test-close-in-canceled-task:
  c := Connection Modem
  c.open
  c.wait-online
  t := task::
    try: sleep --ms=1000
    finally: c.close
  yield
  t.cancel
  wait-until: c.name == "closed"
  check ["enter online", "reader done", "leave online"]

/** While one task leaves a state, which takes 5ms, others have to wait. */
test-two-tasks:
  c := Connection Modem
  c.open
  c.wait-online
  task:: c.close
  yield
  expect-equals "closed" c.name
  check ["enter online", "reader done", "leave online"]

/** Closes at every point of time. Nothing may leak. */
test-sweep:
  gate := monitor.Latch
  gate.set true
  150.repeat: | k |
    c := Connection (Modem --gate=gate)
    c.open
    k.repeat: yield
    c.close
    expect-equals "closed" c.name
    expect-equals 0 Modem.open
  log.clear

/** The modem connects while another task is already closing. */
test-lost-race:
  modem := Modem --gate=monitor.Latch
  c := Connection modem
  c.open
  modem.started.get
  c.close
  expect-equals "closed" c.name
  check []
