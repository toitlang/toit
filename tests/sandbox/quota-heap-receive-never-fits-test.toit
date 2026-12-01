// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .sandbox

// A message whose out-of-line blocks are more than the receiver's heap quota
// can ever hold (the quota less the page a heap always holds) is dropped
// when it is received, like a malformed message: the receive gives null
// (the library skips it as a canceled message) and the messages behind it
// are received. Kept, it would block the mailbox for good: every receive
// would fail with ALLOCATION_FAILED (docs/sandbox-policy.md, "Quotas").
//
// The sender (the sandbox itself) holds one 30 KB byte array; the message
// refers to it 8 times, and the encoder copies each reference into a block
// of its own: 240 KB out of line, more than the quota less one page (32 KB
// on 64-bit hosts, 4 KB on 32-bit ones).
QUOTA ::= 150_000

main args:
  sandbox-test args --quotas={"heap": QUOTA} --error="DROPPED": | arguments/Map |
    bytes := ByteArray 30_000
    process-send_ Process.current.id USER-MESSAGE-TYPE (List 8: bytes)
    process-send_ Process.current.id USER-MESSAGE-TYPE "after"
    first := task-receive-message_
    if first != null: throw "NOT DROPPED"
    second := task-receive-message_
    if not (second is List and second.size == 4 and second[3] == "after"):
      throw "UNEXPECTED: $second"
    // A message that fits is received as before.
    process-send_ Process.current.id USER-MESSAGE-TYPE (List 2: bytes)
    third := task-receive-message_
    if not (third is List and third[3] is List and third[3].size == 2 and third[3][1].size == 30_000):
      throw "UNEXPECTED: $third"
    throw "DROPPED"
