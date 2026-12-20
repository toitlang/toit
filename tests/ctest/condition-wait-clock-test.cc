// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Checks that a timed condition wait (OS::wait_us) doesn't depend on the
// wall clock: the hand-off of collections to a scheduler thread
// (Scheduler::gc_on_scheduler_thread) bounds its waits with it. This test
// replaces clock_gettime for CLOCK_REALTIME by one that is SKEW_S seconds
// behind (then 5 s ahead), as if the wall clock had been stepped. A
// deadline on the wall clock would then lie in the past (the wait returns
// at once) or 5 s later; one on the monotonic clock is not affected.

#include <cstdio>
#include <cstdlib>
#include <time.h>
#include <sys/syscall.h>
#include <unistd.h>

#include "../../src/top.h"
#include "../../src/os.h"

#define CHECK(cond) do { \
  if (!(cond)) { \
    std::fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #cond); \
    std::abort(); \
  } \
} while (false)

static const long SKEW_S = 3600;
static long skew_s = 0;

#ifdef TOIT_LINUX
// The VM's calls of clock_gettime come here (the executable's definition
// takes precedence over the C library's).
extern "C" int clock_gettime(clockid_t clock, struct timespec* time) {
  int result = static_cast<int>(syscall(SYS_clock_gettime, clock, time));
  if (result == 0 && clock == CLOCK_REALTIME) time->tv_sec -= skew_s;
  return result;
}
#endif

static long long monotonic_us() {
  struct timespec time;
  CHECK(syscall(SYS_clock_gettime, CLOCK_MONOTONIC, &time) == 0);
  return time.tv_sec * 1000000LL + time.tv_nsec / 1000;
}

int main() {
#ifdef TOIT_LINUX
  using namespace toit;
  OS::set_up();
  Mutex* mutex = OS::allocate_mutex(0, "condition-wait-clock-test");
  ConditionVariable* condition = OS::allocate_condition_variable(mutex);
  const int64 WAIT_US = 200000;
  // The wall clock, as the VM reads it, is an hour behind: a deadline
  // computed from it lies an hour in the past, and the wait would return
  // at once.
  skew_s = SKEW_S;
  { Locker locker(mutex);
    long long start = monotonic_us();
    bool signalled = OS::wait_us(condition, WAIT_US);
    long long waited = monotonic_us() - start;
    std::printf("waited %lld us for %lld us (wall clock skewed by %ld s)\n",
                waited, static_cast<long long>(WAIT_US), SKEW_S);
    CHECK(!signalled);
    CHECK(waited >= WAIT_US);
    CHECK(waited < WAIT_US + 10 * 1000000LL);
  }
  // The wall clock steps forward by 5 s: a deadline from it would make the
  // wait 5 s longer.
  skew_s = -5;
  { Locker locker(mutex);
    long long start = monotonic_us();
    bool signalled = OS::wait_us(condition, WAIT_US);
    long long waited = monotonic_us() - start;
    CHECK(!signalled);
    CHECK(waited >= WAIT_US);
    CHECK(waited < WAIT_US + 3 * 1000000LL);
  }
  skew_s = 0;
  OS::dispose(condition);
  OS::dispose(mutex);
  OS::tear_down();
#endif
  return 0;
}
