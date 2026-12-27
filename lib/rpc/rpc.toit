// Copyright (C) 2020 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import monitor

invoke name/int arguments/any --sequential/bool=false -> any:
  return Rpc.instance.invoke -1 name arguments --sequential=sequential

invoke pid/int name/int arguments/any --sequential/bool=false -> any:
  return Rpc.instance.invoke pid name arguments --sequential=sequential

/**
Variant of $(invoke pid name arguments) for calls that take something, for example
  data from a socket. It would be lost if the caller just stopped waiting for it.

If this task is canceled or times out, asks the other process to cancel the
  request, and waits until it has answered. That is quick unless the other process
  is stuck. If the answer is a result, calls $if-interrupted with true and the
  result. If there is no answer, so that something might be lost, calls it with
  false and null. The exception of the interruption is thrown in all cases.
*/
invoke pid/int name/int arguments/any [--if-interrupted] -> any:
  return Rpc.instance.invoke pid name arguments --if-interrupted=if-interrupted

class Rpc implements SystemMessageHandler_:
  static instance ::= Rpc.internal_
  synchronizer_/RpcSynchronizer_ ::= RpcSynchronizer_

  // Sometimes it is useful to be able to force requests from various tasks
  // to be sent in sequence rather than concurrently. We use a mutex for this.
  sequencer_/monitor.Mutex ::= monitor.Mutex

  constructor:
    return instance

  constructor.internal_:
    set-system-message-handler_ SYSTEM-RPC-REPLY_ this

  invoke pid/int name/int arguments/any --sequential/bool -> any:
    if arguments is RpcSerializable: arguments = arguments.serialize-for-rpc
    send ::= :
      synchronizer_.send pid: | id pid |
        process-send_ pid SYSTEM-RPC-REQUEST_ [ id, name, arguments ]
    return sequential ? (sequencer_.do send) : send.call

  invoke pid/int name/int arguments/any [--if-interrupted] -> any:
    if arguments is RpcSerializable: arguments = arguments.serialize-for-rpc
    call := RpcCall_ pid
    try:
      return synchronizer_.send pid --interruptible-call=call: | id pid |
        process-send_ pid SYSTEM-RPC-REQUEST_ [ id, name, arguments ]
    finally:
      if call.is-interrupted and call.result is not RpcException_:
        // The block might do other calls, so the synchronizer must be unlocked.
        if identical RpcSynchronizer_.EMPTY call.result: if-interrupted.call false null
        else: if-interrupted.call true call.result

  /** Fails outstanding calls to a process whose termination was observed. */
  peer-terminated pid/int -> none:
    synchronizer_.peer-terminated pid

  on-message type gid pid reply -> none:
    assert: type == SYSTEM-RPC-REPLY_
    if reply is not List or reply.size < 3 or reply[0] is not int: return
    id/int := reply[0]
    if not (synchronizer_.expects id pid): return
    if reply[1] is not bool: return
    is-exception/bool := reply[1]
    if is-exception and reply.size < 4: return
    result/any := reply[2]
    if is-exception: result = RpcException_ result reply[3]
    synchronizer_.receive id pid result

class RpcException_:
  exception/any
  trace/any
  constructor .exception .trace:

/** An outstanding call: the process it went to, and its result once known. */
class RpcCall_:
  pid/int
  result/any := RpcSynchronizer_.EMPTY
  // Whether the caller stopped waiting. Only set for interruptible calls.
  is-interrupted/bool := false

  // Negative destinations are aliases for the system process.
  // Replies carry its actual PID, not the alias used to submit the request.
  constructor pid/int:
    this.pid = pid < 0 ? SYSTEM-PROCESS-ID_ : pid

monitor RpcSynchronizer_:
  static EMPTY ::= Object

  // How long to wait for the answer to a canceled request.
  static CANCEL-TIMEOUT-US_ ::= 5_000_000

  calls_/Map ::= {:}
  id_/int := 0
  // Whether there are finished calls that couldn't be removed, because there wasn't
  // enough memory.
  has-finished-calls_/bool := false

  send pid/int --interruptible-call/RpcCall_?=null [send] -> any:
    id := id_
    id_ = id > 0x3fff_ffff ? 0 : id + 1

    call := interruptible-call or (RpcCall_ pid)
    calls := calls_
    if has-finished-calls_:
      // Also removes calls whose callers haven't continued yet. They don't need the map.
      calls.filter --in-place: | _ call/RpcCall_ | identical EMPTY call.result
      has-finished-calls_ = false
    is-sent := false
    try:
      calls[id] = call
      // Lock is kept during the non-blocking send.
      is-sent = send.call id pid
      if is-sent: await: not identical EMPTY call.result
    finally: | is-exception exception |
      // A result that has arrived must not be lost: the caller can't close a resource that
      // it doesn't know, and telling the other side to do that needs memory. So neither
      // running out of memory while waking up nor while removing the call matters. There
      // might not even be enough stack for a small call like 'is-out-of-memory_'.
      value := is-exception ? exception.value : null
      result := call.result
      if not identical EMPTY result and result is not RpcException_:
        if not is-exception
            or identical value "OUT_OF_MEMORY"
            or identical value "ALLOCATION_FAILED"
            or identical value "MALLOC_FAILED":
          is-removed := false
          try:
            calls.remove id
            is-removed = true
          finally:
            // Other calls might be in the same situation, so don't just remember the ID.
            if not is-removed: has-finished-calls_ = true
            return result
      try:
        // Nobody takes the result anymore. This isn't only the case for timeouts and
        // cancelations. Waiting can also run out of memory. If the other side doesn't
        // get to know, then it keeps the resources it created for this call.
        if is-exception and is-sent:
          // Set first, since telling the other side can run out of memory, too.
          if interruptible-call: call.is-interrupted = true
          if interruptible-call and identical EMPTY call.result:
            // Tell the other side that we still take the result.
            process-send_ pid SYSTEM-RPC-CANCEL_ [ id, true ]
            deadline := Time.monotonic-us + CANCEL-TIMEOUT-US_
            critical-do --no-respect-deadline:
              try-await --deadline=deadline: not identical EMPTY call.result
          if not interruptible-call or identical EMPTY call.result:
            process-send_ pid SYSTEM-RPC-CANCEL_ [ id ]
      finally: | is-untold _ |
        // The result had already arrived when the caller was interrupted, and there isn't
        // enough memory to tell the other side that nobody takes it. There won't be
        // another reply either, so this is the last chance: let the caller have it.
        if is-untold
            and not interruptible-call
            and not identical EMPTY result
            and result is not RpcException_:
          has-finished-calls_ = true
          return result
        calls.remove id

    result := call.result
    if result is not RpcException_: throw "NO_SUCH_PROCESS"
    exception := result.exception
    if exception == CANCELED-ERROR: Task.current.cancel
    trace := result.trace
    if trace: rethrow exception trace
    throw exception

  peer-terminated pid/int -> none:
    calls_.do: | id/int call/RpcCall_ |
      if call.pid == pid and identical EMPTY call.result:
        call.result = RpcException_ "NO_SUCH_PROCESS" null

  expects id/int pid/int -> bool:
    call/RpcCall_? := calls_.get id
    return call != null and call.pid == pid

  receive id/int pid/int value/any -> none:
    call/RpcCall_? := calls_.get id
    if not call or call.pid != pid: return
    // Unless the existing value indicates that we are ready to receive
    // the result of the RPC call, we discard it.
    if identical EMPTY call.result: call.result = value

/**
Objects that are RPC-serializable can be serialized to a RPC-compatible
  value by calling their 'serialize_for_rpc' method.
*/
interface RpcSerializable:
  /// Must return a value that can be encoded using the built-in message encoder.
  serialize-for-rpc -> any
