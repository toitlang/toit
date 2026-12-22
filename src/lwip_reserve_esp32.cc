// Copyright (C) 2026 Toit contributors.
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

#include "top.h"

#if defined(TOIT_ESP32) && defined(CONFIG_TOIT_ENABLE_IP)

#include <freertos/FreeRTOS.h>

#include <lwip/memp.h>
#include <lwip/timeouts.h>
#include <lwip/priv/tcpip_priv.h>

// LwIP allocates its small management objects with malloc. For most of them,
// running out of memory only fails a single operation. For two of them it is
// fatal:
// - Timers. LwIP allocates a new object whenever a periodic timer is started
//   again. If that fails, the timer silently stops, and is never started again.
//   Without the TCP timer there are no retransmits and no timeouts until the next
//   reboot.
// - Messages to the LwIP thread. All network primitives, and closing a socket,
//   depend on them.
//
// We reserve some memory for these objects, and only use malloc when the
// reserve is used up. The linker redirects the calls of LwIP to the functions
// in this file (see the '--wrap' options in the CMakeLists.txt of the component).

namespace toit {

template<typename T, int N>
class ReservedObjects {
 public:
  void* allocate() {
    void* result = null;
    portENTER_CRITICAL(&spinlock_);
    for (int i = 0; i < N; i++) {
      if ((used_ & (1 << i)) == 0) {
        used_ |= 1 << i;
        result = &objects_[i];
        break;
      }
    }
    portEXIT_CRITICAL(&spinlock_);
    return result;
  }

  // Returns false if the object isn't one of the reserved ones.
  bool free(void* object) {
    uword address = reinterpret_cast<uword>(object);
    uword start = reinterpret_cast<uword>(&objects_[0]);
    if (address < start || address >= start + sizeof(objects_)) return false;
    int index = (address - start) / sizeof(objects_[0]);
    portENTER_CRITICAL(&spinlock_);
    used_ &= ~(1 << index);
    portEXIT_CRITICAL(&spinlock_);
    return true;
  }

 private:
  static_assert(N <= 32, "Too many objects for the bit set");

  struct alignas(T) Storage { uint8 bytes[sizeof(T)]; };
  Storage objects_[N];
  uint32 used_ = 0;
  portMUX_TYPE spinlock_ = portMUX_INITIALIZER_UNLOCKED;
};

// LwIP itself has less than 10 periodic timers.
static ReservedObjects<struct sys_timeo, 16> reserved_timers;
// The callers wait for their message to be handled, so there is at most one for
// each thread that uses the network.
static ReservedObjects<struct tcpip_msg, 6> reserved_messages;

} // namespace toit

extern "C" {

void* __real_memp_malloc(memp_t type);
void __real_memp_free(memp_t type, void* object);

void* __wrap_memp_malloc(memp_t type) {
  void* result = null;
  if (type == MEMP_SYS_TIMEOUT) {
    result = toit::reserved_timers.allocate();
  } else if (type == MEMP_TCPIP_MSG_API) {
    result = toit::reserved_messages.allocate();
  }
  return result != null ? result : __real_memp_malloc(type);
}

void __wrap_memp_free(memp_t type, void* object) {
  if (type == MEMP_SYS_TIMEOUT && toit::reserved_timers.free(object)) return;
  if (type == MEMP_TCPIP_MSG_API && toit::reserved_messages.free(object)) return;
  __real_memp_free(type, object);
}

} // extern "C"

#endif // defined(TOIT_ESP32) && defined(CONFIG_TOIT_ENABLE_IP)
