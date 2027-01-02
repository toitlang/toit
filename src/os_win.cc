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

#include "top.h"

#ifdef TOIT_WINDOWS

#include "linked.h"
#include "os.h"
#include "process.h"
#include "program.h"
#include "utils.h"
#include "uuid.h"
#include "memory.h"
#include "program_memory.h"

#include <errno.h>
#include <memoryapi.h>
#include <pthread.h>
#include <sys/time.h>
#include <windows.h>

namespace toit {

/// Converts the given string to wide (16-bit) characters.
/// The string is allocated using 'malloc' and must be freed by the caller.
static wchar_t* to_wide_string(const char* string) {
  word length_w = Utils::utf_8_to_16(unsigned_cast(string), strlen(string));
  wchar_t* result_w = reinterpret_cast<wchar_t*>(malloc((length_w + 1) * sizeof(wchar_t)));
  Utils::utf_8_to_16(unsigned_cast(string), strlen(string), result_w, length_w);
  result_w[length_w] = '\0';
  return result_w;
}

/// Converts the given string to narrow (8-bit) characters.
/// The string is allocated using 'malloc' and must be freed by the caller.
static char* to_narrow_string(const wchar_t* string_w, word length_w) {
  word length = Utils::utf_16_to_8(string_w, length_w, null, 0);
  char* result = unvoid_cast<char*>(malloc(length + 1));
  Utils::utf_16_to_8(string_w, length_w, unsigned_cast(result), length);
  result[length] = '\0';
  return result;
}

/// Converts the given string to narrow (8-bit) characters.
/// The string is allocated using 'malloc' and must be freed by the caller.
static char* to_narrow_string(const wchar_t* string_w) {
  word length_w = wcslen(string_w);
  return to_narrow_string(string_w, length_w);
}

char* OS::get_executable_path() {
  const int BUFFER_SIZE = 32767 + 1;
  wchar_t* buffer = unvoid_cast<wchar_t*>(malloc(BUFFER_SIZE * sizeof(wchar_t)));
  word length_w = GetModuleFileNameW(NULL, buffer, BUFFER_SIZE);
  // GetModuleFileNameW truncates the path to the buffer size.
  // If the returned length is equal to the BUFFER_SIZE we assume that the
  // buffer wasn't big enough.
  if (length_w == 0 || length_w >= BUFFER_SIZE) {
    free(buffer);
    return null;
  }
  char* result = to_narrow_string(buffer, length_w);
  free(buffer);
  return result;
}

char* OS::get_executable_path_from_arg(const char* source_arg) {
  wchar_t* source_arg_w = to_wide_string(source_arg);

  word result_length_w = GetFullPathNameW(source_arg_w, 0, NULL, NULL);
  if (result_length_w == 0) {
    free(source_arg_w);
    return null;
  }

  wchar_t* result_w = unvoid_cast<wchar_t*>(malloc(result_length_w * sizeof(wchar_t)));

  if (GetFullPathNameW(source_arg_w, result_length_w, result_w, NULL) == 0) {
    free(source_arg_w);
    free(result_w);
    return null;
  }

  free(source_arg_w);

  char* result = to_narrow_string(result_w);
  free(result_w);
  return result;
}

int64 OS::get_system_time() {
  int64 us;
  if (!monotonic_gettime(&us)) {
    FATAL("failed getting system time");
  }
  return us;
}

bool OS::get_process_cpu_times(int64* user_us, int64* system_us) {
  FILETIME creation_time;
  FILETIME exit_time;
  FILETIME kernel_time;
  FILETIME user_time;
  if (!GetProcessTimes(GetCurrentProcess(),
                       &creation_time,
                       &exit_time,
                       &kernel_time,
                       &user_time)) {
    return false;
  }
  uint64 kernel_ticks = (static_cast<uint64>(kernel_time.dwHighDateTime) << 32) |
      kernel_time.dwLowDateTime;
  uint64 user_ticks = (static_cast<uint64>(user_time.dwHighDateTime) << 32) |
      user_time.dwLowDateTime;
  *user_us = user_ticks / 10;
  *system_us = kernel_ticks / 10;
  return true;
}

// The handles a thread uses to wait for condition variables. A thread waits for
// at most one condition variable at a time, so it needs only one set.
struct WaitHandles {
  HANDLE wakeup;  // An auto-reset event.
  HANDLE timer;   // A manual-reset timer. Only allocated when needed.
};

static pthread_key_t wait_handles_key;

static void delete_wait_handles(void* value) {
  WaitHandles* handles = unvoid_cast<WaitHandles*>(value);
  CloseHandle(handles->wakeup);
  if (handles->timer != NULL) CloseHandle(handles->timer);
  delete handles;
}

static WaitHandles* current_wait_handles() {
  WaitHandles* result = unvoid_cast<WaitHandles*>(pthread_getspecific(wait_handles_key));
  if (result != null) return result;
  result = _new WaitHandles();
  if (result == null) FATAL("unable to allocate wait handles");
  result->wakeup = CreateEventW(NULL, FALSE, FALSE, NULL);
  if (result->wakeup == NULL) FATAL("CreateEvent() error: %lu", GetLastError());
  result->timer = NULL;
  if (pthread_setspecific(wait_handles_key, void_cast(result)) != 0) {
    FATAL("pthread_setspecific failed");
  }
  return result;
}

#ifndef CREATE_WAITABLE_TIMER_HIGH_RESOLUTION
#define CREATE_WAITABLE_TIMER_HIGH_RESOLUTION 0x00000002
#endif

static HANDLE ensure_wait_timer(WaitHandles* handles) {
  if (handles->timer == NULL) {
    // Use a manual-reset timer so SetWaitableTimer() is guaranteed to clear any
    // signaled state on both Windows and Wine (e.g. if wakeup and timer raced).
    handles->timer = CreateWaitableTimerExW(
        NULL,
        NULL,
        CREATE_WAITABLE_TIMER_MANUAL_RESET | CREATE_WAITABLE_TIMER_HIGH_RESOLUTION,
        TIMER_ALL_ACCESS);
    if (handles->timer == NULL) {
      // Versions before Windows 10 1803 don't have high-resolution timers.
      handles->timer = CreateWaitableTimerExW(
          NULL, NULL, CREATE_WAITABLE_TIMER_MANUAL_RESET, TIMER_ALL_ACCESS);
    }
    if (handles->timer == NULL) FATAL("CreateWaitableTimerEx() error: %lu", GetLastError());
  }
  return handles->timer;
}

class ConditionVariableWaiter;
typedef DoubleLinkedList<ConditionVariableWaiter> ConditionVariableWaiterList;

class ConditionVariableWaiter : public ConditionVariableWaiterList::Element {
 public:
  explicit ConditionVariableWaiter(HANDLE wakeup) : wakeup(wakeup) {}

  const HANDLE wakeup;
  bool signaled = false;
};

// The timeouts of winpthreads (and of WaitForSingleObject) only have the
// resolution of the system tick, normally 15.6 ms, and winpthreads doesn't get
// better when the tick is shortened with 'timeBeginPeriod'. High-resolution
// timers are precise to about a millisecond, and need no shorter system tick,
// which would cost energy all the time.
// A pthread condition can't be combined with a timer, which is why this class
// keeps its own list of waiting threads.
class ConditionVariable {
 public:
  explicit ConditionVariable(Mutex* mutex)
      : mutex_(mutex) {}

  ~ConditionVariable() {
    ASSERT(waiters_.is_empty());
  }

  void wait() {
    if (!mutex_->is_locked()) {
      FATAL("wait on unlocked mutex");
    }
    Mutex* mutex = mutex_;
    ConditionVariableWaiter waiter(current_wait_handles()->wakeup);
    waiters_.append(&waiter);
    mutex->unlock();
    DWORD result = WaitForSingleObject(waiter.wakeup, INFINITE);
    if (result != WAIT_OBJECT_0) FATAL("WaitForSingleObject() error: %lu", GetLastError());
    mutex->lock();
    // Whoever signaled has already removed the waiter from the list.
    ASSERT(waiter.signaled);
  }

  bool wait_us(int64 us) {
    if (!mutex_->is_locked()) {
      FATAL("wait on unlocked mutex");
    }
    if (us <= 0LL) return false;
    // Avoid overflowing the computation of the timeout below. The delay can
    // come from user code (for example a timer deadline of int.MAX).
    if (us > OS::MAX_WAIT_US) us = OS::MAX_WAIT_US;

    Mutex* mutex = mutex_;
    WaitHandles* wait_handles = current_wait_handles();
    HANDLE timer = ensure_wait_timer(wait_handles);
    ConditionVariableWaiter waiter(wait_handles->wakeup);

    LARGE_INTEGER timeout;
    timeout.QuadPart = -us * 10LL;  // Units of 100 ns. Negative values are relative.
    // This also resets a timer that has expired.
    if (!SetWaitableTimer(timer, &timeout, 0, NULL, NULL, FALSE)) {
      FATAL("SetWaitableTimer() error: %lu", GetLastError());
    }

    waiters_.append(&waiter);
    mutex->unlock();
    HANDLE handles[] = { waiter.wakeup, timer };
    DWORD result = WaitForMultipleObjects(2, handles, FALSE, INFINITE);
    if (result != WAIT_OBJECT_0 && result != WAIT_OBJECT_0 + 1) {
      FATAL("WaitForMultipleObjects() error: %lu", GetLastError());
    }
    bool timed_out = result == WAIT_OBJECT_0 + 1;
    if (!timed_out && !CancelWaitableTimer(timer)) {
      FATAL("CancelWaitableTimer() error: %lu", GetLastError());
    }
    mutex->lock();

    if (!waiter.signaled) {
      ASSERT(timed_out);
      waiters_.unlink(&waiter);
      return false;
    }
    // If the signal arrived after the timeout, then the event is still set. The
    // next wait of this thread must not see it.
    if (timed_out && !ResetEvent(waiter.wakeup)) {
      FATAL("ResetEvent() error: %lu", GetLastError());
    }
    return true;
  }

  void signal() {
    if (!mutex_->is_locked()) {
      FATAL("signal on unlocked mutex");
    }
    if (!waiters_.is_empty()) signal_first();
  }

  void signal_all() {
    if (!mutex_->is_locked()) {
      FATAL("signal_all on unlocked mutex");
    }
    while (!waiters_.is_empty()) signal_first();
  }

 private:
  Mutex* mutex_;
  ConditionVariableWaiterList waiters_;  // The longest waiting thread is first.

  void signal_first() {
    ConditionVariableWaiter* waiter = waiters_.remove_first();
    waiter->signaled = true;
    // The waiter can't return, and thus not disappear, before the mutex is
    // unlocked.
    if (!SetEvent(waiter->wakeup)) FATAL("SetEvent() error: %lu", GetLastError());
  }
};

static pthread_key_t thread_key;

static pthread_t pthread_from_handle(void* handle) {
  return reinterpret_cast<pthread_t>(handle);
}

Thread::Thread(const char* name)
    : name_(name)
    , handle_(null)
    , locker_(null) {
  USE(name_);
}

void* thread_start(void* arg) {
  Thread* thread = unvoid_cast<Thread*>(arg);
  thread->_boot();
  return null;
}

void Thread::_boot() {
  int result = pthread_setspecific(thread_key, void_cast(this));
  if (result != 0) FATAL("pthread_setspecific failed");
  ASSERT(current() == this);
  entry();
}

bool Thread::spawn(int stack_size, int core) {
  int result = pthread_create(reinterpret_cast<pthread_t*>(&handle_), null, &thread_start, void_cast(this));
  if (result != 0) {
    FATAL("pthread_create failed");
  }
  return true;
}

// Run on current thread.
void Thread::run() {
  ASSERT(handle_ == null);
  thread_start(void_cast(this));
}

void Thread::cancel() {
  ASSERT(handle_ != null);
  pthread_t thread = pthread_from_handle(handle_);
  pthread_cancel(thread);
  // winpthreads cancellation doesn't interrupt synchronous Win32 I/O. Wake
  // threads blocked in calls such as ReadFile so they can observe shutdown.
  CancelSynchronousIo(reinterpret_cast<HANDLE>(pthread_gethandle(thread)));
}

void Thread::join() {
  ASSERT(handle_ != null);
  void* return_value;
  pthread_join(pthread_from_handle(handle_), &return_value);
}

void Thread::ensure_system_thread() {
  Thread* t = unvoid_cast<Thread*>(pthread_getspecific(thread_key));
  if (t != null) return;
  Thread* thread = _new SystemThread();
  if (thread == null) FATAL("unable to allocate SystemThread");
  int result = pthread_setspecific(thread_key, void_cast(thread));
  if (result != 0) FATAL("pthread_setspecific failed");
}

void OS::set_up() {
  SetConsoleOutputCP(CP_UTF8);  // Enable UTF-8 on the terminal.
  SetConsoleCP(CP_UTF8);  // Enable UTF-8 on the input.
  ASSERT(sizeof(void*) == sizeof(pthread_t));
  if (pthread_key_create(&thread_key, null) != 0) {
    FATAL("pthread_key_create failed");
  }
  if (pthread_key_create(&wait_handles_key, &delete_wait_handles) != 0) {
    FATAL("pthread_key_create failed");
  }
  Thread::ensure_system_thread();
  set_up_mutexes();
}

void OS::tear_down() {
  tear_down_mutexes();
}

Thread* Thread::current() {
  Thread* result = current_or_null();
  if (result == null) FATAL("thread must be present");
  return result;
}

Thread* Thread::current_or_null() {
  return unvoid_cast<Thread*>(pthread_getspecific(thread_key));
}

void Thread::set_current(Thread* thread) {
  int result = pthread_setspecific(thread_key, void_cast(thread));
  if (result != 0) FATAL("pthread_setspecific failed");
}

// Mutex forwarders.
Mutex* OS::allocate_mutex(int level, const char* title) { return _new Mutex(level, title); }
void OS::dispose(Mutex* mutex) { delete mutex; }
bool OS::is_locked(Mutex* mutex) { return mutex->is_locked(); }  // For asserts.
void OS::lock(Mutex* mutex) { mutex->lock(); }
void OS::unlock(Mutex* mutex) { mutex->unlock(); }

// Condition variable forwarders.
ConditionVariable* OS::allocate_condition_variable(Mutex* mutex) { return _new ConditionVariable(mutex); }
void OS::wait(ConditionVariable* condition) { condition->wait(); }
bool OS::wait_us(ConditionVariable* condition, int64 us) { return condition->wait_us(us); }
void OS::signal(ConditionVariable* condition) { condition->signal(); }
void OS::signal_all(ConditionVariable* condition) { condition->signal_all(); }
void OS::dispose(ConditionVariable* condition) { delete condition; }

void OS::close(int fd) {}

void OS::out_of_memory(const char* reason) {
  fprintf(stderr, "%s; aborting.\n", reason);
  abort();
}

char* OS::getenv(const char* variable) {
  wchar_t* variable_w = to_wide_string(variable);
  // The function below only sets the error if it fails.
  SetLastError(ERROR_SUCCESS);

  const int BUFFER_SIZE = 32767;
  wchar_t* buffer = unvoid_cast<wchar_t*>(malloc(BUFFER_SIZE * sizeof(wchar_t)));
  int length_w = GetEnvironmentVariableW(variable_w, buffer, BUFFER_SIZE);
  // The length is also 0 if the variable exists, but is empty.
  bool is_missing = length_w == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND;
  free(variable_w);
  // The GetEnvironmentVariableW function returns the length the variable needs,
  // which could be bigger than the buffer.
  // If the returned length is equal to the BUFFER_SIZE then no `\0` was written
  // but we pass the length to `to_narrow_string` so that's fine.
  if (is_missing || length_w > BUFFER_SIZE) {
    free(buffer);
    return null;
  }
  char* result = to_narrow_string(buffer, length_w);
  free(buffer);
  return result;
}

bool OS::setenv(const char* variable, const char* value) {
  wchar_t* variable_w = to_wide_string(variable);
  wchar_t* value_w = to_wide_string(value);
  bool ok = SetEnvironmentVariableW(variable_w, value_w);
  free(variable_w);
  free(value_w);
  return ok;
}

bool OS::unsetenv(const char* variable) {
  wchar_t* variable_w = to_wide_string(variable);
  bool ok = SetEnvironmentVariableW(variable_w, null);
  free(variable_w);
  return ok;
}

bool OS::set_real_time(struct timespec* time) {
  FATAL("cannot set the time");
}

ProtectableAlignedMemory::~ProtectableAlignedMemory() {}

void ProtectableAlignedMemory::mark_read_only() {
  // TODO(anders): Unimplemented.
}

size_t ProtectableAlignedMemory::compute_alignment(size_t alignment) {
  SYSTEM_INFO si;
  GetSystemInfo(&si);
  return Utils::max<size_t>(alignment, si.dwPageSize);
}

int OS::num_cores() {
  return 1;
}

void* OS::grab_virtual_memory(void* address, uword size) {
  size = Utils::round_up(size, 4096);
  void* result = VirtualAlloc(address, size, MEM_RESERVE, PAGE_NOACCESS);
  return result;
}

void OS::ungrab_virtual_memory(void* address, uword size) {
  if (!address) return;
  BOOL ok = VirtualFree(address, 0, MEM_RELEASE);
  if (!ok) FATAL("ungrab_virtual_memory");
}

bool OS::use_virtual_memory(void* addr, uword sz) {
  ASSERT(addr != null);
  if (sz == 0) return true;
  uword address = reinterpret_cast<uword>(addr);
  uword end = address + sz;
  uword rounded = Utils::round_down(address, 4096);
  uword size = Utils::round_up(end - rounded, 4096);
  void* result = VirtualAlloc(reinterpret_cast<void*>(rounded), size, MEM_COMMIT, PAGE_READWRITE);
  if (result != reinterpret_cast<void*>(rounded)) FATAL("use_virtual_memory");
  return true;
}

void OS::unuse_virtual_memory(void* addr, uword sz) {
  uword address = reinterpret_cast<uword>(addr);
  uword end = address + sz;
  uword rounded = Utils::round_up(address, 4096);
  uword size = Utils::round_down(end - rounded, 4096);
  if (size != 0) {
    BOOL ok = VirtualFree(reinterpret_cast<void*>(rounded), size, MEM_DECOMMIT);
    if (!ok) FATAL("unuse_virtual_memory");
  }
}

void OS::free_block(ProgramBlock* block) {
  _aligned_free(block);
}

void OS::set_writable(ProgramBlock* block, bool value) {
  // TODO(anders): Unimplemented.
}

const char* OS::get_platform() {
  return "Windows";
}

const char* OS::get_architecture() {
#if defined(_M_AMD64)
  return "x86_64";
#elif defined(_M_ARM64)
  return "arm64";
#elif defined(_M_IX86)
  return "x86";
#else
  #error "Unknown architecture"
#endif
}

int OS::read_entire_file(char* name, uint8** buffer) {
  FATAL("read_entire_file unimplemented");
}

void OS::set_heap_tag(word tag) {}

word OS::get_heap_tag() { return 0; }

void OS::heap_summary_report(int max_pages, const char* marker, Process* process) {
  const uint8* uuid = process->program()->id();
  fprintf(stderr, "Out of memory in process %d: %08x-%04x-%04x-%04x-%04x%08x.\n",
      process->id(),
      static_cast<int>(Utils::read_unaligned_uint32_be(uuid)),
      static_cast<int>(Utils::read_unaligned_uint16_be(uuid + 4)),
      static_cast<int>(Utils::read_unaligned_uint16_be(uuid + 6)),
      static_cast<int>(Utils::read_unaligned_uint16_be(uuid + 8)),
      static_cast<int>(Utils::read_unaligned_uint16_be(uuid + 10)),
      static_cast<int>(Utils::read_unaligned_uint32_be(uuid + 12)));
}

} // namespace toit

#endif
