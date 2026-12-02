// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .sandbox

// A receive that fails for lack of room changes nothing: the message stays
// queued and whole, and once the receiver has room again the same message
// is received, in order, none lost (docs/sandbox-policy.md, "Quotas", the
// "has no room now" row). Only a message that can never fit (its out-of-line
// blocks exceed the quota less the page a heap always holds) is dropped.
//
// The sandbox sends itself numbered messages and keeps every message it
// receives with the receive primitive (task-receive-message_), two messages
// ahead in the mailbox. At its quota a receive fails with ALLOCATION_FAILED
// (after the interpreter's collections and retries); the sandbox drops what
// it kept and receives again: it must get the message whose receive failed.
// Each message carries 8 byte arrays of 3,000 bytes (24 KB out of line):
// heap objects with every page size, so every send copies them (a larger
// array would be external with 4 kB pages and the send would move it).
//
// The loop never yields between a failure and the next receive: a yield
// (or a call that waits, such as print, which is an RPC to the print
// service) runs the library's message loop, which receives the message
// itself and hands it to the system message handler of its type, or drops
// it if there is none. The last part shows that: the message is not lost,
// it goes to the handler (a receive-quota check on a classic ESP32 "lost"
// exactly these messages: its raw receiver printed after a failure and had
// no handler for the type).
QUOTA ::= 150_000
BLOCK ::= 3_000
MESSAGES ::= 40
AHEAD ::= 2
// A message that can never fit: one array of 30 KB referenced 8 times, 240 KB
// out of line (as in quota-heap-receive-never-fits-test), sent right after
// message NEVER-FITS-AFTER, while the sandbox keeps nothing.
NEVER-FITS ::= 30_000
NEVER-FITS-AFTER ::= 0

main args:
  sandbox-test args --quotas={"heap": QUOTA} --error="RETRIED": | arguments/Map |
    bytes := List 8: ByteArray BLOCK
    sent := 0
    never-fits-after := NEVER-FITS-AFTER
    send := :
      process-send_ Process.current.id USER-MESSAGE-TYPE [sent, bytes]
      // The arrays were copied, not transferred.
      bytes.do: if it.size != BLOCK: throw "TRANSFERRED"
      if sent == never-fits-after:
        big := ByteArray NEVER-FITS
        process-send_ Process.current.id USER-MESSAGE-TYPE [-1, List 8: big]
      sent++
    AHEAD.repeat: send.call

    kept := []
    expected := 0
    failures := 0
    retried := 0
    dropped := 0
    while expected < MESSAGES:
      message := null
      exception := catch: message = task-receive-message_
      if exception:
        if exception != "ALLOCATION_FAILED": throw exception
        if kept.is-empty: throw "FAILED WITH NOTHING KEPT"
        failures++
        // Room for the message again; the next receive must find it.
        kept = []
        retried = expected
        continue
      if message == null:
        // Only the never-fitting message is dropped, at its place.
        if expected != NEVER-FITS-AFTER + 1: throw "LOST: expected $expected, received null"
        dropped++
        continue
      if not (message is List and message.size == 4 and message[3] is List):
        throw "UNEXPECTED: $message"
      seq := message[3][0]
      if seq != expected: throw "LOST: expected $expected, received $seq"
      if message[3][1].size != 8: throw "NOT WHOLE: $seq"
      message[3][1].do: if it.size != BLOCK: throw "NOT WHOLE: $seq"
      kept.add message
      expected++
      if sent < MESSAGES: send.call
    if failures < 2: throw "ONLY $failures FAILURES"
    if dropped != 1: throw "DROPPED $dropped"

    // After a failure, a yield lets the library's message loop take the
    // message: it goes to the handler of its type, not lost.
    handler := Collector_
    set-system-message-handler_ USER-MESSAGE-TYPE handler
    kept = []
    sent = 0
    expected = 0
    never-fits-after = -1
    AHEAD.repeat: send.call
    while true:
      message := null
      exception := catch: message = task-receive-message_
      if exception:
        if exception != "ALLOCATION_FAILED": throw exception
        kept = []
        yield
        // The library received the message and the one behind it (it
        // takes all it has room for).
        if handler.seqs.is-empty or handler.seqs[0] != expected:
          throw "NOT HANDED OVER: expected $expected, handler got $handler.seqs"
        handler.seqs.do: | seq |
          if seq != expected: throw "LOST: expected $expected, handler got $seq"
          expected++
        break
      seq := message[3][0]
      if seq != expected: throw "LOST: expected $expected, received $seq"
      kept.add message
      expected++
      send.call
    print "$MESSAGES messages, $failures failures, $dropped dropped, retried $retried"
    throw "RETRIED"

class Collector_ implements SystemMessageHandler_:
  seqs := []
  on-message type/int gid/int pid/int message/any -> none:
    seqs.add message[0]
