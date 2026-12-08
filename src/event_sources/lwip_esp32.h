// Copyright (C) 2018 Toitware ApS.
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

#pragma once

#include <functional>

#if defined(TOIT_USE_LWIP) || (defined(TOIT_FREERTOS) && defined(CONFIG_TOIT_ENABLE_IP))

#include <lwip/tcpip.h>

#include "../resource.h"
#include "../os.h"
#include "../process.h"

namespace toit {

static const int FIRST_TOIT_ERROR = -126;
static const int ERR_NAME_LOOKUP_FAILURE = -126;
static const int ERR_MEM_NON_RECOVERABLE = -127;
static const int LAST_TOIT_ERROR = -128;

// Only accessed from the LWIP thread.
extern bool needs_gc;

// Returns the error as a string. Returns null on allocation failure.
Object* lwip_error(Process* process, err_t err);

// Returns a pbuf chain that a socket can keep for as long as it wants.
// A received pbuf can reference the receive buffer of the network driver
// (ESP-IDF's zero-copy receive: a custom pbuf that frees the buffer through
// the interface's netif). It must be freed before the interface is
// destroyed, but a socket keeps received data until it is read or the
// socket is closed, which can be after the network was closed.
// If p contains such pbufs, returns a copy in pbufs of the heap and frees
// p. Otherwise returns p. Returns null if the copy could not be allocated;
// p is then untouched. Must be called on the lwIP thread.
struct pbuf* lwip_detach_pbuf(struct pbuf* p);

// The LwipEventSource handles the LwIP thread, which is system-wide.  All LwIP
// code must run on this thread, and it blocks when nothing is happening in
// LwIP.
class LwipEventSource : public EventSource {
 public:
  static LwipEventSource* instance() { return instance_; }

  LwipEventSource();
  ~LwipEventSource();

  // Calls a closure on the LwIP thread, while temporarily blocking the thread
  // that calls call_on_thread. The LwIP thread code runs for a short time and
  // should never block.  Because we are blocking the calling thread it is OK
  // to do Toit heap operations in the closure code.
  Object* call_on_thread(const std::function<Object* ()>& func) {
    CallContext call = {
      null,
      func,
      false,
    };

    // Send a message to the LwIP thread that instructs it to run our code.
    // The '0' indicates that we should not block, but immediately below we
    // will manually block the thread using OS::wait.
    int err = tcpip_callback(&on_thread, void_cast(&call));
    if (err != ERR_OK) {
      FATAL("failed calling function on LwIP thread: %d\n", err);
    }

    // Wait for the LwIP thread to perform our task.
    Locker locker(mutex());
    while (!call.done) OS::wait(call_done_);
    return call.result;
  }

 private:
  struct CallContext {
    Object* result;
    const std::function<Object*()>& func;
    bool done;
  };

  static void on_thread(void* arg);
  ConditionVariable* call_done() const { return call_done_; }

  static LwipEventSource* instance_;
  ConditionVariable* call_done_;
};

} // namespace toit

#endif  // defined(TOIT_USE_LWIP) || (defined(TOIT_FREERTOS) && defined(CONFIG_TOIT_ENABLE_IP))
