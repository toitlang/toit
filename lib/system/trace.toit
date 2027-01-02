// Copyright (C) 2022 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import system.api.trace show TraceService TraceServiceClient

// Cached trace service. Looked up dynamically and reset on exceptions.
service_/TraceService? := null

/**
Sends a trace message to a registered $TraceService if one exists.

The trace message is forwarded to the system's trace message handler
  if there is no registered $TraceService, or if the registered
  one fails to handle the message.
*/
send-trace-message message/ByteArray -> none:
  unhandled/ByteArray? := message
  try:
    service := service_
    if is-processing-messages_:
      // The trace service is called through RPC. While this process is
      // processing its messages (for example when a system message handler
      // threw), the reply could only be taken from the mailbox by the
      // message processing that is waiting for the call: the call would wait
      // forever, and so would every task of this process. Such traces go to
      // the system process directly.
      service = null
    else if service:
      unhandled = service.handle-trace message
    else:
      service = (TraceServiceClient).open --if-absent=: null
      if service:
        unhandled = service.handle-trace message
        service_ = service
  finally: | is-exception exception |
    // If the service handled the trace, we do not need to let the system
    // know about it. It is nice that others take care of our traces!
    if not unhandled: return
    // If we got an exception during the processing, then we do not want
    // to reuse the trace service we just tried.
    if is-exception: service_ = null
    // Send the trace to the system process using the more primitive messaging
    // infrastructure. This allows the system to produce a meaningful trace
    // or print it for manual processing.
    process-send_ -1 SYSTEM-TRACE_ unhandled
    // We check for messages here in case there is no system process. This allows
    // the traces to be discovered in the message queue and handled right here.
    process-messages_
    // The process might end now. The trace of the system process is in its own queue,
    // possibly behind other messages.
    if Process.current.id == SYSTEM-PROCESS-ID_ and not is-processing-messages_:
      while task-has-messages_: process-messages_
    // Stop any unwinding by returning.
    return
