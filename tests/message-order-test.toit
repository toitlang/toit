// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor

/**
Checks that messages are handled in the order in which they were sent, also if the
  task that handles them is the only one that is awake when they arrive.
*/

TYPE ::= RESERVED-MESSAGE-TYPES_ + 1
BURST ::= 20
ROUNDS ::= 50

class Sender implements SystemMessageHandler_:
  stop/monitor.Latch ::= monitor.Latch

  on-message type/int gid/int pid/int message/any -> none:
    if message == "stop": stop.set null
    else: send-burst pid

  send-burst pid/int -> none:
    BURST.repeat: process-send_ pid TYPE it

class Receiver implements SystemMessageHandler_:
  received/List := []
  done/monitor.Latch := monitor.Latch

  on-message type/int gid/int pid/int message/any -> none:
    received.add message
    if received.size == BURST: done.set null

main:
  receiver := Receiver
  set-system-message-handler_ TYPE receiver
  receiver-pid := Process.current.id
  sender := spawn::
    handler := Sender
    set-system-message-handler_ TYPE handler
    // Tells the receiver that the handler is installed.
    handler.send-burst receiver-pid
    handler.stop.get
  receiver.done.get

  expected := List BURST: it
  wrong := 0
  ROUNDS.repeat:
    receiver.received = []
    receiver.done = monitor.Latch
    process-send_ sender.id TYPE "burst"
    // Wake the idle task that handles messages, as its timer does. It is then the last
    // one that is awake, and waits for the burst.
    message-processor_.notify_
    receiver.done.get
    if receiver.received != expected: wrong++
  process-send_ sender.id TYPE "stop"
  expect-equals 0 wrong
