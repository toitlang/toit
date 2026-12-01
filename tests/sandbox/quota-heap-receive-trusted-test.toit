// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .sandbox

// A trusted container without a heap quota receives large messages as
// before: the receipt's admission (Process::adopt_external_allocations)
// checks only a heap with a quota. It keeps 100 messages of 240 KB out of
// line each (24 MB), far beyond the quota of quota-heap-receive-test.
MESSAGES ::= 100
BLOCK ::= 30_000

main args:
  sandbox-test args --trusted --error="RECEIVED": | arguments/Map |
    kept := []
    total := 0
    MESSAGES.repeat:
      // A new array each time: the first reference of an external one is
      // transferred to the message (and emptied).
      bytes := ByteArray BLOCK
      process-send_ Process.current.id USER-MESSAGE-TYPE (List 8: bytes)
      message := task-receive-message_
      if not (message is List and message.size == 4 and message[3] is List):
        throw "UNEXPECTED: $message"
      message[3].do: total += it.size
      kept.add message
    if total != MESSAGES * 8 * BLOCK: throw "RECEIVED ONLY $total BYTES"
    throw "RECEIVED"
