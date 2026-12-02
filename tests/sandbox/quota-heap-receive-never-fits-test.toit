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
// refers to it 8 times: 240 KB out of line, more than the quota less one
// page (32 KB on hosts, 4 KB on devices and on the 32-bit host build with
// TOIT_HOST_SMALL_PAGES). With 32 kB pages the array is in the heap and
// the encoder copies each reference into a block of its own; with 4 kB
// pages it is external, its first reference transfers its buffer to the
// message (the sender's array is emptied) and the other 7 are copies.
QUOTA ::= 150_000
BLOCK ::= 30_000

main args:
  sandbox-test args --quotas={"heap": QUOTA} --error="DROPPED": | arguments/Map |
    bytes := ByteArray BLOCK
    process-send_ Process.current.id USER-MESSAGE-TYPE (List 8: bytes)
    process-send_ Process.current.id USER-MESSAGE-TYPE "after"
    first := task-receive-message_
    if first != null: throw "NOT DROPPED"
    second := task-receive-message_
    if not (second is List and second.size == 4 and second[3] == "after"):
      throw "UNEXPECTED: $second"
    // A message that fits is received as before: 60 KB out of line (a new
    // array: the first may have been emptied by the transfer).
    bytes = ByteArray BLOCK
    process-send_ Process.current.id USER-MESSAGE-TYPE (List 2: bytes)
    third := task-receive-message_
    if not (third is List and third[3] is List and third[3].size == 2
        and third[3][0].size == BLOCK and third[3][1].size == BLOCK):
      throw "UNEXPECTED: $third"
    throw "DROPPED"
