// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
An RPC reply whose handler runs out of memory reaches its caller later,
  also when another task processed the reply.

Like rpc-reply-oom-test, but the client has several tasks that call the
  service at the same time, so a reply is often processed by a task that
  is not the caller. When that reply handler ran out of memory, the reply
  was lost: the processing task got the OUT_OF_MEMORY, and the caller
  waited for the reply forever. Now the reply is handled again in the next
  round of message processing.

The driver checks that every task of the client keeps making progress
  through many out-of-memory episodes.
*/

import expect show *
import system.services

interface TestService:
  static SELECTOR ::= services.ServiceSelector
      --uuid="6b2f0d3e-1c84-4f7a-a5d9-3e8c0b7f2a61"
      --major=1
      --minor=0
  echo value/any -> any
  static ECHO-INDEX ::= 0
  report stats/List -> none
  static REPORT-INDEX ::= 1

class TestClient extends services.ServiceClient implements TestService:
  static SELECTOR ::= TestService.SELECTOR
  constructor selector/services.ServiceSelector=SELECTOR:
    super selector
  echo value/any -> any: return invoke_ TestService.ECHO-INDEX value
  report stats/List -> none: invoke_ TestService.REPORT-INDEX stats

class TestProvider extends services.ServiceProvider implements services.ServiceHandler:
  // Iterations per task, and the out-of-memory errors of all tasks.
  iterations/List := List TASKS: 0
  ooms := 0
  constructor:
    super "test/rpc-reply-oom-tasks" --major=1 --minor=0
    provides TestService.SELECTOR --handler=this
  handle index/int arguments/any --gid/int --client/int -> any:
    if index == TestService.ECHO-INDEX: return arguments
    if index == TestService.REPORT-INDEX:
      iterations[arguments[0]] = arguments[1]
      ooms = max ooms arguments[2]
      return null
    unreachable

HEAP ::= 150_000
TASKS ::= 4
RUN-MS ::= 30_000
STALL-MS ::= 4_000
OOMS ::= 100
// Every task must get this far, so a task that waits for a lost reply is
// noticed even when the others make the out-of-memory errors.
MIN-ITERATIONS ::= 500

ooms/int := 0
ballast/List := []
progress/List := List TASKS: 0

smallest list/List -> int:
  return list.reduce: | a b | min a b

running -> bool:
  return ooms < OOMS or (smallest progress) < MIN-ITERATIONS

// Called by every task that gets an OUT_OF_MEMORY. Shrinking the (small)
// list does not allocate.
release-ballast -> none:
  ooms++
  ballast.resize ballast.size / 2

is-oom exception -> bool:
  return exception == "OUT_OF_MEMORY"
      or exception == "ALLOCATION_FAILED"
      or exception == "MALLOC_FAILED"

run-task client/TestClient index/int -> none:
  iterations := 0
  while running:
    iterations++
    progress[index] = iterations
    exception := catch:
      payload := ByteArray 256 + (iterations * 37 + index * 101) % 512: it
      echoed := client.echo payload
      expect-equals payload.size echoed.size
      ballast.add (ByteArray 700)
    if is-oom exception:
      release-ballast
    else if exception:
      print "task $index: unexpected $exception"
      return
    if iterations % 10 == 0:
      exception = catch --unwind=(: not is-oom it):
        client.report [index, iterations, ooms]
      if exception: release-ballast
  ballast = []
  // The last report may have hit the out-of-memory condition too.
  client.report [index, iterations, ooms]

run-client -> none:
  set-max-heap-size_ HEAP
  client := TestClient
  client.open
  done := 0
  // The tasks run on after this task has ended. The last one closes the
  // client.
  TASKS.repeat: | index |
    task::
      try:
        run-task client index
      finally:
        done++
        if done == TASKS: client.close

main:
  provider := TestProvider
  provider.install
  spawn:: run-client
  deadline := Time.monotonic-us + RUN-MS * 1000
  last := List TASKS: -1
  last-change := List TASKS: Time.monotonic-us
  stalled := -1
  while Time.monotonic-us < deadline
      and (provider.ooms < OOMS or (smallest provider.iterations) < MIN-ITERATIONS):
    sleep --ms=100
    now := Time.monotonic-us
    TASKS.repeat: | index |
      if provider.iterations[index] != last[index]:
        last[index] = provider.iterations[index]
        last-change[index] = now
      else if now - last-change[index] > STALL-MS * 1000:
        stalled = index
    if stalled >= 0: break
  print "iterations $provider.iterations, out of memory $provider.ooms times"
  if stalled >= 0: print "task $stalled stopped making progress"
  expect-equals -1 stalled
  expect provider.ooms >= OOMS
  provider.iterations.do: expect it >= MIN-ITERATIONS
  provider.uninstall
