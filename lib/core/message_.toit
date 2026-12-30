// Copyright (C) 2019 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

// System message types.
SYSTEM-TERMINATED_ ::= 0
SYSTEM-SPAWNED_    ::= 1
SYSTEM-TRACE_      ::= 2  // Stack traces, histograms, and profiling information.

// System message types for service RPCs.
SYSTEM-RPC-REQUEST_           ::= 3
SYSTEM-RPC-REPLY_             ::= 4
SYSTEM-RPC-CANCEL_            ::= 5
SYSTEM-RPC-NOTIFY-TERMINATED_ ::= 6
SYSTEM-RPC-NOTIFY-RESOURCE_   ::= 7

// System message types for external notifications.
SYSTEM-EXTERNAL-NOTIFICATION_ ::= 8

RESERVED-MESSAGE-TYPES_ ::= 64

/**
Sends the $message with $type to the process identified by $pid and
  returns whether the $message was delivered.

It must be possible to encode the $message with the built-in
  message encoder. Throws "NESTING_TOO_DEEP" for deep or cyclic
  data structures or a serialization error for unserializable
  messages.

Throws "PERMISSION_DENIED" for $SYSTEM-TERMINATED_ and $SYSTEM-SPAWNED_.
  Only the VM sends these messages.
*/
process-send_ pid/int type/int message -> bool:
  #primitive.core.process-send:
    if it is List and it.size != 0 and it[0] is int:
      serialization-failure_ it[0]
    throw it

/**
Returns the process ID for the process with the given external $id.

If no process with the external ID exists, returns -1.
*/
pid-for-external-id_ id/string -> int:
  #primitive.core.pid-for-external-id

/** Registered system message handlers for this process. */
system-message-handlers_ ::= {:}

interface SystemMessageHandler_:
  /**
  Handles the $message of the $type from the process with group ID $gid and
    process ID $pid.
  */
  on-message type/int gid/int pid/int message/any -> none

/**
Sets the $handler as the system message handler for message of the $type.
*/
set-system-message-handler_ type/int handler/SystemMessageHandler_:
  system-message-handlers_[type] = handler

/**
Removes the handler for the given $type.
*/
clear-system-message-handler_ type/int:
  system-message-handlers_.remove type

/**
Notifications of resources that nobody handles yet.

A resource can send notifications as soon as it exists, so they can arrive
  while the client is still waiting for, or processing, the reply with the
  handle of the resource. They are kept until the proxy of the resource is
  registered. Most entries are for proxies that have been closed, so only the
  latest ones are kept.

This list doesn't belong to the handler of these notifications. Otherwise every
  client would have to install the handler, just in case that the service has
  resources with notifications.
*/
early-notifications_/List ::= []
MAX-EARLY-NOTIFICATIONS_ ::= 8

class EarlyNotification_:
  pid/int
  client/any
  handle/any
  message/any
  constructor .pid .client .handle .message:

keep-early-notification_ pid/int message/any -> none:
  if message is not List or message.size != 3: return
  if early-notifications_.size >= MAX-EARLY-NOTIFICATIONS_:
    early-notifications_.remove --at=0
  early-notifications_.add (EarlyNotification_ pid message[0] message[1] message[2])

/** Flag to track if we're currently processing messages. */
is-processing-messages_ := false

/**
The RPC reply that is being handled, until its handler has finished.

A reply handler that runs out of memory (it could not grow its stack or
  allocate) would lose the reply: it was already taken from the mailbox,
  and its caller, which is not necessarily the task that processes the
  messages, would wait forever. The next call of $process-messages_ handles
  a reply that is still here again, before any other message. Handling a
  reply twice is harmless: the second time, no call waits for it.
*/
pending-rpc-reply_/Array_? := null

/**
The monitor that is being notified, until all its tasks have been woken.

Like $pending-rpc-reply_, this avoids losing a message when its handler runs out
  of memory: the tasks waiting for a timer or for the state of a resource would
  wait forever. Notifying a monitor twice is harmless, since the tasks check what
  they are waiting for again.
*/
pending-notification_/__Monitor__? := null

// We cache a message processor, so we don't have to keep allocating
// new tasks for processing messages all the time.
message-processor_/MessageProcessor_ := MessageProcessor_ null

/**
Processes the incoming messages sent to tasks in this process.

If we're already processing messages in another task, there is
  no need to take any action here.
*/
process-messages_:
  if is-processing-messages_: return
  // Without messages the loop below would do nothing (and need no try).
  if not pending-rpc-reply_ and not pending-notification_ and not task-has-messages_: return
  is-processing-messages_ = true

  try:
    pending := pending-rpc-reply_
    if pending:
      critical-do --no-respect-deadline:
        MessageProcessor_.invoke-handler SYSTEM-RPC-REPLY_ pending
      pending-rpc-reply_ = null
    notification := pending-notification_
    if notification:
      notification.notify_
      pending-notification_ = null
    while task-has-messages_:
      message := task-receive-message_
      // Recorded before anything else that can run out of memory.
      if message is Array_ and message[0] == SYSTEM-RPC-REPLY_:
        pending-rpc-reply_ = message
      if message is __Monitor__:
        // Runs inline and must not block: this loop is the only reader
        // of the messages, including the ones that would unblock it.
        pending-notification_ = message
        message.notify_
        pending-notification_ = null
        continue
      else if not message:
        // Under certain conditions messages can be canceled while
        // enqueued. Such messages are returned as null. Skip them.
        continue

      // The message processing can be called on a canceled task
      // when it is terminating. We need to make sure that the
      // handler code can run even in that case, so we do it in
      // a critical section and we do not care about the current
      // task's deadline if any.
      critical-do --no-respect-deadline:
        if message is Array_:
          type := message[0]
          if type == SYSTEM-RPC-REQUEST_
              or type == SYSTEM-RPC-REPLY_
              or type == SYSTEM-RPC-CANCEL_:
            // These handlers never block, so they don't need another task.
            MessageProcessor_.invoke-handler type message
            pending-rpc-reply_ = null
          else:
            processor := message-processor_
            if not processor.run message:
              processor = MessageProcessor_ message
              message-processor_ = processor
            processor.detach-if-not-done_
        else if message is Lambda:
          pending-finalizers_.add message
        else:
          assert: false
  finally:
    is-processing-messages_ = false

monitor MessageProcessor_:
  static IDLE-TIME-MS /int ::= 100

  task_/Task? := null
  message_/Array_? := null

  constructor .message_:
    // The task code runs outside the monitor, so the monitor
    // is unlocked when the messages are being processed.
    task_ = task --name="Message processing task" --no-background::
      try:
        // Message handlers run in critical regions, so they
        // cannot be canceled and they avoid yielding after
        // monitor operations. This makes it more likely that
        // they will complete quickly.
        critical-do:
          while true:
            next := message_
            if not next:
              // Waiting for more messages only avoids creating a new task. If there
              // isn't enough memory for that, the task ends. An uncaught
              // exception would end the whole program.
              catch: wait-for-next
              // If we got a message, we must deal with it even if we timed out.
              next = message_
              if not next: break
            try:
              invoke-handler next[0] next
            finally:
              message_ = null
      finally:
        task_ = null

  static invoke-handler type/int message/Array_ -> none:
    handler/SystemMessageHandler_? ::= system-message-handlers_.get type
    if not handler and type != SYSTEM-RPC-NOTIFY-RESOURCE_:
      print_ "WARNING: unhandled system message $type"
      return
    gid ::= message[1]
    pid ::= message[2]
    arguments ::= message[3]
    // The message comes from another process. An exception in its handler
    // must not unwind the task that happens to process the messages: that
    // would let any process that can send to us kill one of our tasks (and
    // with it this process).
    exception := catch --trace:
      if handler: handler.on-message type gid pid arguments
      else: keep-early-notification_ pid arguments
    // A reply handler that ran out of memory (it could not grow its stack or
    // allocate) did not deliver the reply. It stays in $pending-rpc-reply_,
    // and the next round of message processing handles it again. The
    // exception goes to the task that processes the messages, as the
    // OUT_OF_MEMORY of a message that can't be decoded does: it gives that
    // task the chance to release memory (and fails the call, if that task is
    // the caller). The reply handler drops malformed replies without
    // throwing, so it only fails when this process is out of memory.
    if type == SYSTEM-RPC-REPLY_
        and (identical exception "OUT_OF_MEMORY"
            or identical exception "ALLOCATION_FAILED"
            or identical exception "MALLOC_FAILED"):
      throw exception

  run message/Array_ -> bool:
    if message_ or not task_: return false
    message_ = message
    return true

  detach-if-not-done_ -> none:
    task/any := task_
    if task: task-transfer-to_ task false
    // If we come back here and the message hasn't been cleared out,
    // we detach this message processor by clearing out the task
    // field. This forces it to stop when it is done with the message.
    if message_: task_ = null

  wait-for-next -> none:
    deadline ::= Time.monotonic-us + IDLE-TIME-MS * 1_000
    try-await --deadline=deadline: message_ or not task_

task-has-messages_ -> bool:
  #primitive.core.task-has-messages

task-receive-message_:
  #primitive.core.task-receive-message
