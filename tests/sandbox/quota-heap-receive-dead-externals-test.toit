// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .sandbox

// A receive that the quota refuses has already made byte arrays and strings
// over the message's out-of-line blocks. They stay on the heap until the next
// collection, but the blocks are the message's again, and the next receive
// makes new objects over them: the objects of the failed receive must not
// refer to the blocks any more (the verified core and the proved collectors
// give a block one owner on the heap). The content of every message must
// arrive whole, also after the collections that remove the dead objects.
QUOTA ::= 150_000
BLOCK ::= 3_000
MESSAGES ::= 30
STRINGS ::= 5

string-block seed/int -> string: return "$(%03d seed)" * (BLOCK / 3)

check message/any seq/int -> none:
  if not (message is List and message.size == 4 and message[3] is List): throw "UNEXPECTED: $message"
  content := message[3]
  if content[0] != seq: throw "LOST: expected $seq, received $content[0]"
  4.repeat: | i |
    bytes/ByteArray := content[1][i]
    if bytes.size != BLOCK: throw "NOT WHOLE: $seq"
    bytes.do: if it != (seq + i) & 0xff: throw "WRONG BYTES: $seq"
    if content[2][i] != (string-block (seq + i) % STRINGS): throw "WRONG STRING: $seq"

main args:
  sandbox-test args --quotas={"heap": QUOTA} --error="RECEIVED": | arguments/Map |
    // The sources stay: a send copies them (the arrays are heap objects with
    // every page size), so only a receive needs more room.
    arrays := List 4: ByteArray BLOCK
    strings := List STRINGS: string-block it
    kept := []
    failures := 0
    MESSAGES.repeat: | seq |
      4.repeat: arrays[it].fill (seq + it) & 0xff
      process-send_ Process.current.id USER-MESSAGE-TYPE [
        seq,
        arrays,
        List 4: strings[(seq + it) % STRINGS],
      ]
      while true:
        message := null
        exception := catch: message = task-receive-message_
        if not exception:
          check message seq
          kept.add [seq, message]
          break
        if exception != "ALLOCATION_FAILED": throw exception
        if kept.is-empty: throw "FAILED WITH NOTHING KEPT"
        failures++
        // The next receive finds the dead objects of this one on the heap
        // unless a collection comes first.
        kept.do: check it[1] it[0]
        kept = []
    kept.do: check it[1] it[0]
    if failures < 2: throw "ONLY $failures FAILURES"
    print "$MESSAGES messages, $failures failures"
    throw "RECEIVED"
