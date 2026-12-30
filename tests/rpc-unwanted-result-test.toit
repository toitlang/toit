// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A caller of a remote procedure that gives up must tell the other side, because
  that might have created a resource for the call.

The caller sends a message when it gives up. If it ran out of memory, then that
  fails, too. In that case the message is sent when the result arrives.
*/

import core.message_ show *
import expect show *
import rpc

/** The other side of the call. Only collects the messages. */
class Peer implements SystemMessageHandler_:
  requests/List ::= []
  cancels/List ::= []

  on-message type/int gid/int pid/int message/any -> none:
    if type == SYSTEM-RPC-REQUEST_: requests.add message[0]
    else: cancels.add message[0]

main:
  peer := Peer
  set-system-message-handler_ SYSTEM-RPC-REQUEST_ peer
  set-system-message-handler_ SYSTEM-RPC-CANCEL_ peer
  own := Process.current.id

  // Make sure that the handler for the replies is installed.
  exception := catch: with-timeout --ms=20: rpc.invoke own 1 null
  expect-equals DEADLINE-EXCEEDED-ERROR exception
  sleep --ms=10
  id := peer.requests[0]
  expect-equals [id] peer.cancels
  peer.cancels.clear

  // The result arrives, but nobody takes it.
  process-send_ own SYSTEM-RPC-REPLY_ [id, false, 42]
  sleep --ms=10
  expect-equals [id] peer.cancels
  peer.cancels.clear

  // There are no resources if the call failed.
  process-send_ own SYSTEM-RPC-REPLY_ [id, true, "ERROR", null]
  sleep --ms=10
  expect-equals [] peer.cancels

  // A result that somebody takes doesn't lead to a message.
  result := null
  task:: result = rpc.invoke own 1 null
  sleep --ms=10
  id = peer.requests.last
  process-send_ own SYSTEM-RPC-REPLY_ [id, false, 42]
  sleep --ms=10
  expect-equals 42 result
  expect-equals [] peer.cancels
  exit 0
