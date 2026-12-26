// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A caller of a remote procedure still gets the result if it runs out of memory after
  the result has arrived.

The result can be the handle of a new resource. Nobody could close that otherwise.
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

/** Runs out of memory when the caller continues with the result. */
class FailingCall extends rpc.RpcCall_:
  has-failed/bool := false

  constructor pid/int: super pid

  result -> any:
    value := super
    if value == 42 and not has-failed:
      has-failed = true
      throw "OUT_OF_MEMORY"
    return value

main:
  peer := Peer
  set-system-message-handler_ SYSTEM-RPC-REQUEST_ peer
  set-system-message-handler_ SYSTEM-RPC-CANCEL_ peer
  own := Process.current.id
  synchronizer := rpc.Rpc.instance.synchronizer_
  calls := synchronizer.calls_
  size := calls.size
  slow-result := null
  task:: slow-result = rpc.invoke own 1 null
  sleep --ms=10
  slow-id := peer.requests.last

  failing := FailingCall own
  result := null
  task::
    result = synchronizer.send own --interruptible-call=failing: | id pid |
      process-send_ pid SYSTEM-RPC-REQUEST_ [id, 1, null]
  sleep --ms=10
  process-send_ own SYSTEM-RPC-REPLY_ [peer.requests.last, false, 42]
  sleep --ms=10
  expect failing.has-failed
  expect-equals 42 result
  expect-equals [] peer.cancels
  expect-equals (size + 1) calls.size

  // A finished call that couldn't be removed, because there wasn't enough memory.
  finished := rpc.RpcCall_ own
  finished.result = 44
  calls[-1] = finished
  synchronizer.has-finished-calls_ = true

  // Another call that finishes in the meantime doesn't change that.
  process-send_ own SYSTEM-RPC-REPLY_ [slow-id, false, 43]
  sleep --ms=10
  expect-equals 43 slow-result
  expect-equals (size + 1) calls.size

  // It is removed before the next one.
  catch: with-timeout --ms=20: rpc.invoke own 1 null
  expect-equals size calls.size
  exit 0
