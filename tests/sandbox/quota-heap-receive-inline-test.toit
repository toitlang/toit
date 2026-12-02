// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .sandbox

// The part of a received message that is not out of line is decoded into
// the receiver's heap by ordinary allocation, which the heap quota bounds:
// a sandbox that keeps such messages gets ALLOCATION_FAILED at its quota
// (quota-heap-receive-test is the same for the out-of-line blocks).
//
// Each message holds 8 byte arrays of 129 bytes (out of line, the most a
// message has: MESSAGING_ENCODING_MAX_EXTERNALS), then 8 arrays of 3,000
// bytes, inline because the blocks are used up, and 50 arrays of 100 bytes,
// inline by their size (at most MESSAGING_ENCODING_MAX_INLINED_SIZE): 1 KB
// out of line and 29 KB decoded into the heap. All are in the sender's heap
// with every page size (below the largest heap object of a 4 kB page), so
// the sender keeps them and every message is a new copy.
QUOTA ::= 2_000_000

main args:
  sandbox-test args --quotas={"heap": QUOTA} --error="ALLOCATION_FAILED": | arguments/Map |
    contents := (List 8: ByteArray 129) + (List 8: ByteArray 3_000) + (List 50: ByteArray 100)
    sent := 0
    contents.do: sent += it.size
    kept := []
    total := 0
    error := catch:
      1_000.repeat:
        process-send_ Process.current.id USER-MESSAGE-TYPE contents
        message := task-receive-message_
        if message is List and message.size == 4 and message[3] is List:
          received := 0
          message[3].do: received += it.size
          if received != sent: throw "RECEIVED $received OF $sent BYTES"
          total += received
          kept.add message
    kept = []
    print "received $total bytes, quota $QUOTA"
    if total > QUOTA: throw "OVER QUOTA: $total bytes received, quota $QUOTA"
    if total < QUOTA / 2: throw "ONLY $total BYTES RECEIVED: $error"
    throw error
