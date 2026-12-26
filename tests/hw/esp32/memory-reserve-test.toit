// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that an application that uses up its memory leaves a page for the heap of
  the system process. Without it, the device restarts as soon as the system
  process needs memory.

Doesn't need any connections.
*/

import expect show *
import system
import system.storage

import .test

PAGE-SIZE ::= 4096

class Node:
  data/ByteArray
  next/Node?
  constructor .data .next:

main:
  run-test: test

free -> int:
  return (system.process-stats)[system.STATS-INDEX-SYSTEM-FREE-MEMORY]

largest-free -> int:
  return (system.process-stats)[system.STATS-INDEX-SYSTEM-LARGEST-FREE]

fill size/int -> Node?:
  chain/Node? := null
  catch: while true: chain = Node (ByteArray size) chain
  return chain

test:
  if free > 1_000_000:
    print "The heap is in PSRAM, which has no reserve."
    return

  5.repeat: | i/int |
    chain := fill 100 + i * 150
    largest := largest-free
    // The system process needs memory for the requests. They may fail, but the
    // device must not restart.
    catch:
      10.repeat:
        bucket := storage.Bucket.open --ram "memory-reserve-$it"
        bucket["key"] = it
        bucket.close
    chain = null
    expect largest >= PAGE-SIZE
