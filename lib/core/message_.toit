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

/** Flag to track if we're currently processing messages. */
is-processing-messages_ := false

/**
The message that is being handled: until its handler has finished, or until
  another task has taken it over.

If there isn't enough memory to handle the message (the stack can't grow, or
  there is no space for the task that should handle it) then the message would
  be lost: it was already taken from the mailbox. Without an RPC reply, the
  caller would wait forever; without the notification of a resource, the tasks
  that use it would; and without the message for a finalizer, the resources of
  the object would leak. The next call of $process-messages_ handles a message
  that is still here again, before any other message.

Handling a message twice is harmless. For an RPC reply, no call waits for it
  the second time. Monitors only check their conditions again.
*/
pending-message_/any := null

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
  if not pending-message_ and not task-might-have-messages_: return
  is-processing-messages_ = true

  try:
    while pending-message_ or task-has-messages_:
      message := pending-message_
      if not message:
        message = task-receive-message_
        // Under certain conditions messages can be canceled while
        // enqueued. Such messages are returned as null. Skip them.
        if not message: continue
        // Recorded before anything else that can run out of memory.
        pending-message_ = message
      if message is __Monitor__:
        // Runs inline and must not block: this loop is the only reader
        // of the messages, including the ones that would unblock it.
        message.notify_
        pending-message_ = null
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
          else:
            processor := message-processor_
            if not processor.run message:
              processor = MessageProcessor_ message
              message-processor_ = processor
            // The other task has the message now.
            pending-message_ = null
            if not processor.detach-if-not-done_:
              pending-message_ = message
              throw "OUT_OF_MEMORY"
        else if message is Lambda:
          pending-finalizers_.add message
        else:
          assert: false
      pending-message_ = null
  finally: | is-exception exception |
    // First, as the call below could run out of memory, too.
    is-processing-messages_ = false
    if is-exception:
      if not is-out-of-memory_ exception.value:
        // Only a lack of memory is temporary. Other exceptions would occur again.
        pending-message_ = null
      else:
        // Timers and other notifications might wait behind this message.
        deliver-notifications_
        // Let other tasks run first. They might release memory. A task that just tries
        // again, for example to sleep, would never let them run.
        self := Task_.current
        next := self.next-running_
        if not identical self next: task-transfer-to_ next false

/**
Handles the notifications that have arrived, also those behind other messages.

Used if there isn't enough memory for other messages. Notifications, for example from
  timers, don't need any, and the tasks that they wake might release some.
*/
deliver-notifications_ -> none:
  while notification := task-notification_ 0 false:
    notification.notify_
    // Not earlier, as the call above might need a larger stack and fail.
    task-notification_ 0 true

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
              // Waiting handles messages and needs a timer. If there isn't enough
              // memory for that, end the task: nobody could catch the exception.
              catch: next = wait-for-next
              if not next:
                if not message_: break
                continue
            // Handlers don't throw. An exception means that there isn't enough memory
            // to call the handler. It would end the process here, so try again.
            while (catch: invoke-handler next[0] next): wait-for-memory_
            message_ = null
      finally: | is-exception exception |
        task_ = null
        // The stack of a new task is small. If it can't grow, then not even 'catch' can be
        // called above. Only end this task then, and not the process. If the message hasn't
        // been handled, then $detach-if-not-done_ notices it. This must not call anything;
        // 'identical' compares the contents of strings and isn't a call.
        if is-exception:
          if identical exception.value "OUT_OF_MEMORY": continue.task
          // The handler was called. Calling it again would lead to the same exception.
          message_ = null

  static invoke-handler type/int message/Array_ -> none:
    handler ::= system-message-handlers_.get type --if-absent=:
      print_ "WARNING: unhandled system message $type"
      return
    gid ::= message[1]
    pid ::= message[2]
    arguments ::= message[3]
    // The message comes from another process. An exception in its handler
    // must not unwind the task that happens to process the messages: that
    // would let any process that can send to us kill one of our tasks (and
    // with it this process).
    exception := catch --trace: handler.on-message type gid pid arguments
    // A reply handler that ran out of memory (it could not grow its stack or
    // allocate) did not deliver the reply. It stays in $pending-message_,
    // and the next round of message processing handles it again. The
    // exception goes to the task that processes the messages, as the
    // OUT_OF_MEMORY of a message that can't be decoded does: it gives that
    // task the chance to release memory (and fails the call, if that task is
    // the caller). The reply handler drops malformed replies without
    // throwing, so it only fails when this process is out of memory.
    // The same is true for a cancelation. If it was lost, then the resources of the
    // canceled call would leak. A request handler has tried to reply with an exception
    // if it runs out of memory. If the request was lost, then the caller would wait
    // forever.
    if (type == SYSTEM-RPC-REPLY_
        or type == SYSTEM-RPC-CANCEL_
        or type == SYSTEM-RPC-REQUEST_)
        and is-out-of-memory_ exception:
      throw exception

  run message/Array_ -> bool:
    if message_ or not task_: return false
    message_ = message
    return true

  /**
  Runs the task of this processor, and detaches it if it needs more time.

  Returns false if the task has ended without handling the message, because there
    isn't enough memory.
  */
  detach-if-not-done_ -> bool:
    task/any := task_
    if task: task-transfer-to_ task false
    if message_ and not task_: return false
    // If we come back here and the message hasn't been cleared out,
    // we detach this message processor by clearing out the task
    // field. This forces it to stop when it is done with the message.
    if message_: task_ = null
    return true

  wait-for-next -> Array_?:
    deadline ::= Time.monotonic-us + IDLE-TIME-MS * 1_000
    try-await --deadline=deadline: message_ or not task_
    // If we got a message, we must return it and deal with even if we timed out.
    return message_

task-has-messages_ -> bool:
  #primitive.core.task-has-messages

/** Variant of $task-has-messages_ that doesn't throw if there isn't enough memory. */
task-might-have-messages_ -> bool:
  #primitive.core.task-has-messages:
    return true

task-receive-message_:
  #primitive.core.task-receive-message

/**
Returns the monitor of the notification with the given $index, or null if there aren't
  that many.

Doesn't count other messages. Removes the notification if $remove is true.
*/
task-notification_ index/int remove/bool:
  #primitive.core.task-notification
