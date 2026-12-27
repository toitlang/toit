// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
The result of a remote call arrives, but the deadline of the caller expires before it
  continues. If the caller can't tell the other side, then it must get the result.

The result can be the handle of a new resource. Nobody could close that otherwise.
*/

import core.message_ show *
import expect show *
import rpc

/** The other side of the call. Only collects the messages. */
class Peer implements SystemMessageHandler_:
  cancels/List ::= []

  on-message type/int gid/int pid/int message/any -> none:
    if type == SYSTEM-RPC-CANCEL_: cancels.add message[0]

// Sending a message to this process throws, like it does without enough memory.
INVALID-PID ::= 1 << 40

/**
Calls the process $pid. The $result arrives just before the caller is interrupted.
Returns the result and the exception of the call.
*/
call pid/int --result/any --cancel/bool=false -> List:
  synchronizer := rpc.Rpc.instance.synchronizer_
  call-id := null
  value := null
  exception := null
  is-done := false
  caller := task::
    exception = catch:
      with-timeout --ms=20:
        value = synchronizer.send pid: | id _ |
          call-id = id
          true
    critical-do: is-done = true
  yield
  expect-not-null call-id
  synchronizer.calls_[call-id].result = result
  if cancel: caller.cancel
  // Doesn't let the caller run until the deadline has expired.
  end := Time.monotonic-us + 30_000
  while Time.monotonic-us < end: null
  while not is-done: sleep --ms=1
  return [value, exception]

main:
  peer := Peer
  set-system-message-handler_ SYSTEM-RPC-CANCEL_ peer
  synchronizer := rpc.Rpc.instance.synchronizer_
  size := synchronizer.calls_.size

  // Normally the other side is told, and the caller gets the exception.
  expect-equals [null, DEADLINE-EXCEEDED-ERROR]
      call Process.current.id --result=42
  sleep --ms=10
  expect-equals 1 peer.cancels.size
  expect-equals size synchronizer.calls_.size

  expect-equals [42, null] (call INVALID-PID --result=42)
  expect-equals [43, null] (call INVALID-PID --result=43 --cancel)

  // There is nothing to release after an exception.
  result := call INVALID-PID --result=(rpc.RpcException_ "FAILED" null)
  expect-null result[0]
  expect-not-null result[1]

  // The calls are removed before the next one.
  call Process.current.id --result=44
  expect-equals size synchronizer.calls_.size
  exit 0
