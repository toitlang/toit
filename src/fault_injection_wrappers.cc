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

#include <errno.h>
#include <new>
#include <stdlib.h>

#include "fault_injection.h"

// The linker redirects the calls of the VM (but not those in libc) to these
// functions. See the '--wrap' options in CMakeLists.txt.
// Only 'toit.run' is linked with these options and this file.
extern "C" {

void* __real_malloc(size_t size);
void* __real_calloc(size_t count, size_t size);
void* __real_realloc(void* pointer, size_t size);

void* __wrap_malloc(size_t size) {
  if (toit::FaultInjection::should_fail(toit::FaultInjection::MALLOC, size)) {
    errno = ENOMEM;
    return null;
  }
  return __real_malloc(size);
}

void* __wrap_calloc(size_t count, size_t size) {
  if (toit::FaultInjection::should_fail(toit::FaultInjection::MALLOC, count * size)) {
    errno = ENOMEM;
    return null;
  }
  return __real_calloc(count, size);
}

void* __wrap_realloc(void* pointer, size_t size) {
  if (size != 0 && toit::FaultInjection::should_fail(toit::FaultInjection::MALLOC, size)) {
    errno = ENOMEM;
    return null;
  }
  return __real_realloc(pointer, size);
}

#if defined(TOIT_ASAN) || defined(TOIT_TSAN)
// The sanitizers bring their own versions of 'new'. See top.cc.
#ifdef BUILD_64
#define NEW(prefix) prefix##__ZnwmRKSt9nothrow_t
#define NEW_ARRAY(prefix) prefix##__ZnamRKSt9nothrow_t
#else
#define NEW(prefix) prefix##__ZnwjRKSt9nothrow_t
#define NEW_ARRAY(prefix) prefix##__ZnajRKSt9nothrow_t
#endif

void* NEW(__real)(size_t size, const std::nothrow_t& tag);
void* NEW_ARRAY(__real)(size_t size, const std::nothrow_t& tag);

void* NEW(__wrap)(size_t size, const std::nothrow_t& tag) {
  if (toit::FaultInjection::should_fail(toit::FaultInjection::MALLOC, size)) return null;
  return NEW(__real)(size, tag);
}

void* NEW_ARRAY(__wrap)(size_t size, const std::nothrow_t& tag) {
  if (toit::FaultInjection::should_fail(toit::FaultInjection::MALLOC, size)) return null;
  return NEW_ARRAY(__real)(size, tag);
}
#endif

}  // extern "C"
