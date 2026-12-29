// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Requests that arrive while there is no memory for another processing task.

They fail, but later requests are processed again. The tasks that could not
  be created used to be counted nevertheless: the request was never
  processed, and after a while the broker didn't process anything at all.
*/

import expect show *
import monitor
import rpc.broker show *

// There is no such process. The replies are dropped.
PID ::= 1_000_000

HEAP ::= 200_000
ROUNDS ::= 10

ballast/List? := null

main:
  set-max-heap-size_ HEAP
  queue := RpcRequestQueue_ RpcBroker.MAX-TASKS

  failures := 0
  ROUNDS.repeat:
    latch := monitor.Latch
    enqueued := 0
    processed := 0
    // Create the requests while there is memory.
    requests := List RpcBroker.MAX-TASKS:
      RpcRequest_ PID 0 it null:: | _ _ _ |
        latch.get
        processed++
        null
    exception := catch:
      [10_000, 1_000, 100].do: | size/int |
        catch: while true: ballast = [ballast, ByteArray size]
      // Each request needs a new task, as the other tasks are blocked.
      requests.do:
        if queue.add it: enqueued++
    ballast = null
    if exception: failures++

    // With enough memory the broker works again: it processes the requests
    // it accepted, and new ones.
    latch.set true
    added := queue.add
        RpcRequest_ PID 0 1_000 null:: processed++
    expect added
    with-timeout --ms=5_000:
      while queue.unprocessed_ > 0: sleep --ms=1
    expect-equals (enqueued + 1) processed

    // The tasks end, so that the next round needs new ones.
    queue.processing-tasks_.do: if it: it.cancel
    with-timeout --ms=5_000:
      while queue.tasks_ > 0: sleep --ms=1

  // Otherwise this test doesn't test anything.
  expect failures > 0
