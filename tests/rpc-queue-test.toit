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
PID-3 ::= 1_000_003
PID-4 ::= 1_000_004

main:
  test-no-useless-tasks
  test-request-limit
  test-reserved-tasks
  test-reserved-tasks-after-idle-tasks
  test-reserved-requests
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

/** Two processes together can't use all tasks. */
test-reserved-tasks:
  unreserved := RpcBroker.MAX-TASKS - RpcBroker.RESERVED-TASKS
  requests := Requests
  (RpcBroker.MAX-REQUESTS / 4).repeat:
    requests.add PID-1
    requests.add PID-2
  sleep --ms=50
  expect-equals unreserved requests.started
  expect-equals unreserved requests.queue.tasks_

  // Another process gets one of the reserved tasks, but not more.
  latch-3 := monitor.Latch
  3.repeat: requests.add PID-3 --latch=latch-3
  sleep --ms=50
  expect-equals (unreserved + 1) requests.started
  expect-equals (unreserved + 1) requests.queue.tasks_

  // The other reserved tasks are still available.
  latch-4 := monitor.Latch
  requests.add PID-4 --latch=latch-4
  sleep --ms=50
  expect-equals (unreserved + 2) requests.started

  // The next request of the third process can use the task once the first one is done.
  latch-3.set true
  sleep --ms=50
  expect-equals (unreserved + 4) requests.started
  latch-4.set true
  sleep --ms=50
  expect-equals (unreserved + 4) requests.started

  requests.release
  expect-equals (RpcBroker.MAX-REQUESTS / 4 * 2 + 4) requests.started

/** Idle tasks don't count for the limit. */
test-reserved-tasks-after-idle-tasks:
  unreserved := RpcBroker.MAX-TASKS - RpcBroker.RESERVED-TASKS
  requests := Requests
  latch := monitor.Latch
  (unreserved / 2).repeat:
    requests.add PID-1 --latch=latch
    requests.add PID-2 --latch=latch
  sleep --ms=50
  latch.set true
  sleep --ms=50
  // All tasks are idle now.
  expect-equals unreserved requests.queue.tasks_
  expect-equals 0 requests.queue.unprocessed_

  (unreserved / 2).repeat:
    requests.add PID-1
    requests.add PID-2
  requests.add PID-1
  sleep --ms=50
  expect-equals (2 * unreserved) requests.started
  requests.release

/** Several processes together can't use all entries of the queue. */
test-reserved-requests:
  requests := Requests
  accepted := 0
  RpcBroker.MAX-REQUESTS.repeat:
    if requests.add PID-1: accepted++
    if requests.add PID-2: accepted++
  expect-equals (RpcBroker.MAX-REQUESTS - RpcBroker.RESERVED-REQUESTS) accepted
  expect-not-null (requests.add PID-3)
  expect-null (requests.add PID-3)
  // The processes without requests get the rest, but not more.
  (RpcBroker.RESERVED-REQUESTS - 1).repeat: expect-not-null (requests.add (PID-4 + it))
  expect-null (requests.add (PID-4 + RpcBroker.RESERVED-REQUESTS))
  requests.release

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
