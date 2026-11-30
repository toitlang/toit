// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import rpc.broker show RpcBroker

/**
The requests of a process that is gone count towards the per-process
  limit of sandboxed clients in an RPC broker.

A process' requests stay in the receiver's mailbox when it ends. The
  broker limits a sandboxed client's unprocessed requests
  ($RpcBroker.MAX-REQUESTS-PER-UNTRUSTED-PROCESS), and asks the VM for the
  policy of the sender to know whether it is one. For a process that is
  gone the VM has no policy: the broker took its requests for a trusted
  client's, without the limit. A sandbox that ended with a full mailbox
  share at the system process (the VM ends a sandbox that doesn't process
  its replies) so took the system process' whole queue for a moment, and
  the requests of trusted clients failed with "Cannot enqueue more
  requests" (seen once in tests/sandbox/rpc-queue-flood-system-test.toit,
  in a run whose sandbox the VM ended).
*/

PROCEDURE ::= 900
// A process id without a process.
GONE-PID ::= 1919

main:
  broker := RpcBroker
  release := monitor.Latch
  broker.register-procedure PROCEDURE:: | arguments |
    release.get
    null

  limit := RpcBroker.MAX-REQUESTS-PER-UNTRUSTED-PROCESS
  // The requests are enqueued synchronously; their processing tasks only
  // run once this task yields.
  (limit + 1).repeat: | id |
    broker.on-message SYSTEM-RPC-REQUEST_ -1 GONE-PID [id, PROCEDURE, null]
  expect-equals limit broker.queue_.unprocessed_

  // The requests of a process that exists are not affected.
  myself := Process.current.id
  broker.on-message SYSTEM-RPC-REQUEST_ -1 myself [0, PROCEDURE, null]
  expect-equals (limit + 1) broker.queue_.unprocessed_

  release.set true
  deadline := Time.monotonic-us + 10_000_000
  while broker.queue_.unprocessed_ > 0:
    if Time.monotonic-us > deadline: throw "requests not processed"
    sleep --ms=1
  print "OK"
