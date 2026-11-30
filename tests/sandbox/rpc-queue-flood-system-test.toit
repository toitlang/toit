// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import system.api.service-discovery show ServiceDiscoveryService ServiceDiscoveryServiceClient
import .sandbox

/**
A sandbox can't make the RPC requests of other processes to the system
  process fail by flooding the system process' request queue.

The untrusted container sends RPC requests to the system process as fast
  as its mailbox quota allows, without waiting for the replies. The RPC
  broker of a process has room for 64 unprocessed requests; when they were
  all taken by the sandbox, the requests of every other client failed with
  "Cannot enqueue more requests". A single process now gets at most a
  quarter of the queue. The driver makes discovery requests while the
  flood runs: all of them must succeed.

The system process answers every request it takes from its mailbox, and
  the VM ends a sandbox whose mailbox has no room for a reply (exit code
  244, docs/sandbox-policy.md, "Replies that can't be sent"). The mailbox
  of the sandbox holds 4 * 256 messages, and the sandbox only processes it
  when it yields. The sandbox counts the replies to its flood and doesn't
  send while $MAX-UNANSWERED requests are unanswered: its unprocessed
  replies are among those. (It used to yield only when a send failed; when
  the system process kept up with the flood for about a thousand requests,
  the sandbox was ended with 244.)
*/

RPC-SERVICES-INVOKE ::= 302  // From lib/system/services.toit.
FLOOD-US ::= 3_000_000
// The most flood requests that are without a processed reply.
MAX-UNANSWERED ::= 512
// The ids of the flood requests start here, so that a reply to one is
// never taken for the reply to a call of the sandbox's own RPC client.
FLOOD-ID-BASE ::= 1_000_000

/**
Counts the replies to the flood requests and hands the other replies to
  the RPC client.
*/
class FloodReplies implements SystemMessageHandler_:
  rpc/SystemMessageHandler_
  received/int := 0

  constructor .rpc:

  on-message type/int gid/int pid/int message/any -> none:
    if message is List and message.size > 0 and message[0] is int and message[0] >= FLOOD-ID-BASE:
      received++
    else:
      rpc.on-message type gid pid message

probe client/SiblingClient -> none:
  discovery := ServiceDiscoveryServiceClient
  discovery.open
  sleep --ms=200
  ok := 0
  failed := 0
  start := Time.monotonic-us
  while Time.monotonic-us - start < FLOOD-US - 500_000:
    exception := catch: discovery.discover "no-such-service" --no-wait
    if exception:
      failed++
      if failed == 1: print "driver: $exception"
    else:
      ok++
  discovery.close
  print "driver: $ok requests succeeded, $failed failed"
  expect-equals 0 failed
  expect ok > 0

main args:
  sandbox-test args --error="DONE" --during=(:: probe it): | arguments/Map |
    discovery := ServiceDiscoveryServiceClient
    discovery.open
    id := discovery.id
    request := [RPC-SERVICES-INVOKE, [id, ServiceDiscoveryService.DISCOVER-INDEX, ["no-such-service", false]]]
    replies := FloodReplies system-message-handlers_[SYSTEM-RPC-REPLY_]
    set-system-message-handler_ SYSTEM-RPC-REPLY_ replies
    sent := 0
    start := Time.monotonic-us
    while Time.monotonic-us - start < FLOOD-US:
      delivered := false
      if sent - replies.received < MAX-UNANSWERED:
        catch:
          delivered = process-send_ -1 SYSTEM-RPC-REQUEST_ [FLOOD-ID-BASE + sent, request[0], request[1]]
      if delivered:
        sent++
      else:
        // The system process' mailbox has no room for more requests of
        // this sandbox, or too many are unanswered: process the replies.
        yield
    // Every delivered request gets exactly one reply. Once all have
    // arrived, the system process has no more requests of this sandbox,
    // and its queue has room for the next one (the sandbox prints through
    // it). The deadline only detects a lost reply.
    deadline := Time.monotonic-us + 10_000_000
    while replies.received < sent:
      if Time.monotonic-us > deadline: throw "$(sent - replies.received) replies missing"
      sleep --ms=1
    set-system-message-handler_ SYSTEM-RPC-REPLY_ replies.rpc
    throw "DONE"
