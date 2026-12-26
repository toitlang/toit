// Copyright (C) 2021 Toitware ApS.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

import rpc show RpcSerializable

class RpcBroker implements SystemMessageHandler_:
  static MAX-TASKS/int     ::= 16
  static MAX-REQUESTS/int? ::= 64

  procedures_/Map ::= {:}
  queue_/RpcRequestQueue_ ::= RpcRequestQueue_ MAX-TASKS

  install:
    set-system-message-handler_ SYSTEM-RPC-REQUEST_ this
    set-system-message-handler_ SYSTEM-RPC-CANCEL_ this

  /**
  Determine if an incoming request from a given sender is accepted.

  This method is typically overridden in subclasses to filter out
  requests from unwanted senders.
  */
  accept gid/int pid/int -> bool:
    return true

  /**
  Registers a procedure to handle a message.  The arguments to the
    handler will be:
  - arguments/List
  - group-id/int
  - process-id/int
  */
  register-procedure name/int action/Lambda -> none:
    procedures_[name] = action

  // Unregister a procedure to handle a message.
  unregister-procedure name/int -> none:
    procedures_.remove name

  /**
  Cancels all requests associated with a given process id (pid).
  */
  cancel-requests pid/int -> none:
    queue_.cancel: | request/RpcRequest_ | request.pid == pid

  on-message type gid/int pid/int message/any -> none:
    // When canceling requests for specific processes, there can still be
    // enqueued system messages from such a process that will end up here.
    // To avoid having requests from such processes in the broker request
    // queue it is important to make 'accept' return false for them as part
    // of canceling their requests (do it before canceling to be sure).
    if not accept gid pid: return

    // Any process can send these messages. Drop malformed ones instead of
    // throwing: the handler runs in whatever task processes the messages.
    if message is not List or message.size < 1 or message[0] is not int: return
    id/int := message[0]
    if type == SYSTEM-RPC-CANCEL_:
      queue_.cancel: | request/RpcRequest_ | request.pid == pid and request.id == id
      return

    assert: type == SYSTEM-RPC-REQUEST_
    if message.size < 3 or message[1] is not int: return
    name/int := message[1]
    arguments := message[2]

    send-exception-reply :=: | exception |
      process-send_ pid SYSTEM-RPC-REPLY_ [ id, true, exception, null ]
      return

    procedure := procedures_.get name
    if not procedure: send-exception-reply.call "No such procedure registered: $name"
    is-enqueued := false
    exception := catch:
      is-enqueued = queue_.add (RpcRequest_ pid gid id arguments procedure)
    // Without a reply the client would wait forever.
    if exception: send-exception-reply.call exception
    if not is-enqueued: send-exception-reply.call "Cannot enqueue more requests"

class RpcRequest_:
  next/RpcRequest_? := null

  pid/int
  gid/int
  id/int
  arguments/any
  procedure/Lambda

  // The outcome of the call.
  has-result_/bool := false
  result_/any := null
  error_/any := "OUT_OF_MEMORY"  // Unless we get to know something better.
  trace_/any := null

  constructor .pid .gid .id .arguments .procedure:

  /**
  Calls the procedure.

  Exceptions from the procedure are kept for $send-reply. Only a lack of memory
    can lead to an exception here.
  */
  call -> none:
    try:
      result := procedure.call arguments gid pid
      if result is RpcSerializable: result = result.serialize-for-rpc
      result_ = result
      has-result_ = true
    finally: | is-exception exception |
      if is-exception:
        error_ = exception.value
        trace_ = exception.trace
      return  // Stops any unwinding.

  /**
  Sends the result or the error to the client.

  Throws if that fails, usually because there isn't enough memory. The next call
    then sends a shorter reply.
  */
  send-reply -> none:
    if has-result_:
      result := result_
      // If sending the result fails (for example because it can't be serialized)
      // then the client gets the error instead.
      has-result_ = false
      result_ = null
      exception := catch: process-send_ pid SYSTEM-RPC-REPLY_ [ id, false, result ]
      if not exception: return
      error_ = exception
    error := error_
    trace := trace_
    error_ = "OUT_OF_MEMORY"
    trace_ = null
    // We send a string representation of the error to avoid running into
    // issues with unserializable exceptions.
    process-send_ pid SYSTEM-RPC-REPLY_
        [ id, true, error.stringify, trace ]

monitor RpcRequestQueue_:
  static IDLE-TIME-MS ::= 1_000

  // We keep track of the current requests being processed in two parallel lists: One
  // containing the request being processed and one containing the processing task.
  // This allows the request and the associated task to be canceled if the client asks
  // for that.
  processing-requests_/List ::= ?
  processing-tasks_/List ::= ?

  first_/RpcRequest_? := null
  last_/RpcRequest_? := null

  unprocessed_/int := 0
  tasks_/int := 0

  constructor max-tasks/int:
    processing-requests_ = List max-tasks
    processing-tasks_ = List max-tasks

  add request/RpcRequest_ -> bool:
    if unprocessed_ >= RpcBroker.MAX-REQUESTS:
      // It should not be necessary to ask for more processing tasks here,
      // but we do it (defensively) anyway to guard against issues in the
      // bookkeeping of unprocessed requests and processing tasks.
      ensure-processing-task_
      return false

    // Enqueue the new request in the linked list.
    last := last_
    if last:
      last.next = request
      last_ = request
    else:
      first_ = last_ = request
    unprocessed_++

    try:
      ensure-processing-task_
    finally: | is-exception _ |
      if is-exception:
        // There isn't enough memory for the task that should process the request.
        // Remove the request again. Don't call anything, as that could fail too.
        last_ = last
        if last: last.next = null
        else: first_ = null
        unprocessed_--
    return true

  remove-first task-index/int -> RpcRequest_?:
    while true:
      request := first_
      if not request:
        deadline := Time.monotonic-us + (IDLE-TIME-MS * 1_000)
        if not (try-await --deadline=deadline: first_ != null):
          return null
        continue

      // Dequeue the first request from the linked list.
      next := request.next
      if identical last_ request: last_ = next
      first_ = next

      // Mark the request as being processed by the task with the
      // given index while still holding the monitor lock. This
      // ensures that the returned request can be canceled even
      // though it isn't in the linked list anymore.
      processing-requests_[task-index] = request
      return request

  cancel [predicate] -> none:
    // First we get rid of any unprocessed request where the 'predicate' block
    // answers true. This is a simple linked list traversal with the usual
    // bookkeeping challenges that come from removing from a linked list with
    // insertion at the end.
    previous := null
    current := first_
    while current:
      next := current.next
      if predicate.call current:
        if previous:
          previous.next = next
        else:
          first_ = next
        if not next:
          last_ = previous
        unprocessed_--
      else:
        previous = current
      current = next
    // Then we cancel any requests that are in progress by canceling the
    // associated processing task.
    processing-requests_.size.repeat:
      request/RpcRequest_? := processing-requests_[it]
      if request and predicate.call request:
        processing-tasks_[it].cancel

  ensure-processing-task_ -> none:
    // If there are requests that could be processed by spawning more tasks,
    // we do that now. To avoid spending too much memory on tasks, we prefer
    // to keep some requests unprocessed and enqueued.
    while unprocessed_ > tasks_ and tasks_ < processing-tasks_.size:
      task-index := processing-tasks_.index-of null
      processing-tasks_[task-index] = task --name="RPC processing task" --background::
        // The task code runs outside the monitor, so the monitor
        // is unlocked when the requests are being processed but
        // locked when the requests are being dequeued.
        assert: identical processing-tasks_[task-index] Task.current
        try:
          try:
            while not Task.current.is-canceled:
              next/RpcRequest_? := null
              // Waiting handles messages and needs a timer. If there isn't enough
              // memory for that, end the task: nobody could catch the exception,
              // and it would end the process.
              exception := catch: next = remove-first task-index
              if not next:
                // Without an exception this task was idle or is canceled. If a request has
                // arrived since, then $ensure-processing-task_ below starts a new task.
                if not exception or not first_: break
                wait-for-memory_
                continue
              try:
                // An exception would end the process, and without a reply the client
                // would wait forever. Catch the exceptions here, and not deeper in the
                // stack, where calling 'catch' could need a larger stack.
                catch: next.call
                while true:
                  error := catch: next.send-reply
                  if not error or Task.current.is-canceled: break
                  wait-for-memory_
              finally:
                // Only a canceled task unwinds.
                processing-requests_[task-index] = null
                unprocessed_--
          finally:
            processing-tasks_[task-index] = null
            tasks_--
            // An exception would end the process. Without a task the requests that are
            // still waiting would never be handled.
            while (catch: ensure-processing-task_): wait-for-memory_
        finally: | is-exception exception |
          // The stack of a new task is small. If it can't grow, then not even 'catch' can be
          // called above. Only end this task then, and not the process. The next request
          // starts a new task. This must not call anything; 'identical' compares the
          // contents of strings and isn't a call.
          if is-exception and identical exception.value "OUT_OF_MEMORY": continue.task
      // Creating the task fails if there isn't enough memory. Don't count it then.
      tasks_++
