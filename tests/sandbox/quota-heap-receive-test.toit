// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .sandbox

// Received messages are charged to the heap quota: a sandbox that takes its
// messages with the receive primitive alone (task-receive-message_, without
// task-has-messages_, whose check refuses a receive above the limit) and
// keeps them gets ALLOCATION_FAILED at its quota.
//
// Each message is a list of 8 byte arrays of 3,000 bytes, which the encoder
// copies out of line (8 blocks, 24 KB); the receiver's decoder adopts the
// blocks as external memory (MessageDecoder::register_external_allocations),
// which since branch fix/receive-quota admits them like an external
// allocation (Process::adopt_external_allocations): when the quota has no
// room, the receive fails with ALLOCATION_FAILED, the message stays queued,
// and the interpreter collects and retries before the error reaches the
// program. Before, the sandbox held 30,960,000 bytes of received byte arrays
// with a quota of 2,000,000 ("OVER QUOTA" below; docs/sandbox-guarantee.md,
// section 7, item 14).
//
// The arrays are in the sender's heap with every page size (below the
// largest heap object of a 4 kB page, the devices' and the 32-bit host
// build with TOIT_HOST_SMALL_PAGES), so the sender keeps them and every
// message is a new copy. A larger array (30 KB, say) is external with 4 kB
// pages: the first send transfers its buffer to the message and empties
// the sender's array, and later messages would carry nothing.
QUOTA ::= 2_000_000
BLOCK ::= 3_000

main args:
  sandbox-test args --quotas={"heap": QUOTA} --error="ALLOCATION_FAILED": | arguments/Map |
    bytes := List 8: ByteArray BLOCK
    kept := []
    total := 0
    error := catch:
      1_000.repeat:
        process-send_ Process.current.id USER-MESSAGE-TYPE bytes
        // The arrays were copied, not transferred.
        bytes.do: if it.size != BLOCK: throw "TRANSFERRED"
        message := task-receive-message_
        if message is List and message.size == 4 and message[3] is List:
          message[3].do: total += it.size
          kept.add message
    kept = []
    print "received $total bytes, quota $QUOTA"
    // The received blocks are external memory of the heap: within the quota.
    if total > QUOTA: throw "OVER QUOTA: $total bytes received, quota $QUOTA"
    // The quota was reached (more than the quota less a few pages arrived):
    // the error is the receipt's, not a refused send or an early end.
    if total < QUOTA / 2: throw "ONLY $total BYTES RECEIVED: $error"
    throw error
