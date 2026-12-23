// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import rpc.broker show *

/**
Tests how the queue of the RPC broker shares its tasks and entries between
  processes.
*/

// Processes that don't exist. The replies are dropped.
PID-1 ::= 1_000_001
PID-2 ::= 1_000_002

main:
  test-no-useless-tasks
  test-request-limit
  test-finished-requests-are-released

class Requests:
  queue/RpcRequestQueue_ ::= RpcRequestQueue_ RpcBroker.MAX-TASKS
  id_/int := 0
  started/int := 0
  latch_/monitor.Latch ::= monitor.Latch

  add pid/int --latch/monitor.Latch=latch_ -> RpcRequest_?:
    request := RpcRequest_ pid 0 id_++ null:: | _ _ _ |
      started++
      latch.get
      null
    return (queue.add request) ? request : null

  release -> none:
    latch_.set true
    with-timeout --ms=5_000:
      while queue.unprocessed_ > 0: sleep --ms=5

/** Tasks that can't process anything because of the limit aren't started. */
test-no-useless-tasks:
  requests := Requests
  (RpcBroker.MAX-TASKS-PER-PROCESS + 5).repeat: requests.add PID-1
  sleep --ms=50
  expect-equals RpcBroker.MAX-TASKS-PER-PROCESS requests.started
  expect-equals RpcBroker.MAX-TASKS-PER-PROCESS requests.queue.tasks_

  // Another process still gets a task.
  latch := monitor.Latch
  requests.add PID-2 --latch=latch
  sleep --ms=50
  expect-equals (RpcBroker.MAX-TASKS-PER-PROCESS + 1) requests.started
  latch.set true

  // Its task ends when it is idle.
  sleep --ms=(RpcRequestQueue_.IDLE-TIME-MS + 200)
  expect-equals RpcBroker.MAX-TASKS-PER-PROCESS requests.queue.tasks_

  requests.release
  expect-equals (RpcBroker.MAX-TASKS-PER-PROCESS + 6) requests.started

/** One process can't use all entries of the queue. */
test-request-limit:
  requests := Requests
  accepted := 0
  (RpcBroker.MAX-REQUESTS + 1).repeat: if requests.add PID-1: accepted++
  expect-equals RpcBroker.MAX-REQUESTS-PER-PROCESS accepted
  expect-not-null (requests.add PID-2)
  requests.release
  expect-not-null (requests.add PID-1)

/** A blocked request doesn't keep the ones alive that came after it. */
test-finished-requests-are-released:
  requests := Requests
  latch := monitor.Latch
  requests.add PID-1 --latch=latch
  (RpcBroker.MAX-TASKS-PER-PROCESS - 1).repeat: requests.add PID-1
  // Both requests have to wait for a task.
  first := requests.add PID-1
  requests.add PID-1
  sleep --ms=50
  expect-equals RpcBroker.MAX-TASKS-PER-PROCESS requests.started

  latch.set true
  sleep --ms=50
  expect-equals (RpcBroker.MAX-TASKS-PER-PROCESS + 1) requests.started
  expect-null first.next
  requests.release
