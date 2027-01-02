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

#ifdef TOIT_EC618

#include "FreeRTOS.h"
#include "semphr.h"
#include "task.h"
#include <malloc.h>
#include <sys/queue.h>

extern "C" {
  #include "cmsis_os2.h"
  #include "osasys.h"
  #include "rng.h"
  // heap_stats_t, tagged_memory_callback_t, vPortGetHeapStats,
  // vPortIterateAllocations, vPortSetHeapTag, vPortGetHeapTag
  // are now declared in portable.h (included via FreeRTOS.h).

  extern uint32_t SystemCoreClock;
  extern char end_ap_data;
  extern char start_up_buffer;
}

#include "flags.h"
#include "heap_report.h"
#include "memory.h"
#include "os.h"
#include "os_freertos.h"
#include "rtc_memory_ec618.h"
#include "process.h"
#include "program.h"
#include "scheduler.h"
#include "utils.h"
#include "uuid.h"
#include "vm.h"

namespace {

// Cortex-M3 has no 64-bit exclusive accesses. Protect the compiler's 64-bit
// atomic helpers against task switches and maskable interrupts on this single
// core. Restore PRIMASK so nested calls preserve the caller's interrupt state.
// NMI and fault handlers must not access these atomic objects.
class Atomic64Guard {
 public:
  Atomic64Guard() : mask_(__get_PRIMASK()) {
    __disable_irq();
    __DMB();
  }
  ~Atomic64Guard() {
    __DMB();
    __set_PRIMASK(mask_);
  }

 private:
  uint32_t mask_;
};

}  // namespace

// GCC emits these calls for std::atomic<uint64>. Provide at least the ordering
// requested by every memory-order argument, including sequential consistency.
// Use plain volatile accesses here to avoid recursively calling these helpers.
extern "C" uint64_t __atomic_load_8(const volatile void* ptr, int) {
  Atomic64Guard guard;
  return *static_cast<const volatile uint64_t*>(ptr);
}

extern "C" uint64_t __atomic_fetch_add_8(volatile void* ptr, uint64_t value, int) {
  Atomic64Guard guard;
  volatile uint64_t* target = static_cast<volatile uint64_t*>(ptr);
  uint64_t previous = *target;
  *target = previous + value;
  return previous;
}

extern "C" uint64_t __atomic_fetch_sub_8(volatile void* ptr, uint64_t value, int) {
  Atomic64Guard guard;
  volatile uint64_t* target = static_cast<volatile uint64_t*>(ptr);
  uint64_t previous = *target;
  *target = previous - value;
  return previous;
}

namespace toit {

// Task-to-thread map. We can't use FreeRTOS TLS pointers because the
// prebuilt libfreertos.a was compiled with configNUM_THREAD_LOCAL_STORAGE_POINTERS=0
// and changing it would break the TCB struct ABI.
static_assert(CONFIG_TOIT_EC618_MAX_THREADS > 0,
              "EC618 must support at least one Toit thread");
struct ThreadMapEntry {
  TaskHandle_t task;
  Thread* thread;
};
static ThreadMapEntry thread_map[CONFIG_TOIT_EC618_MAX_THREADS];
static ThreadMapEntry* cached_thread_entry;

// Returns the awake time at the resolution of the hardware SysTick counter.
// The kernel tick is 1 kHz, but the SysTick current-value register supplies
// the elapsed hardware-clock cycles within the current millisecond.
static int64 awake_time_us() {
  static uint32 previous_kernel_ticks = 0;
  static uint64 kernel_tick_epoch = 0;

  taskENTER_CRITICAL();
  uint32 kernel_ticks = xTaskGetTickCount();
  uint32 sub_ticks = SysTick->LOAD - SysTick->VAL;
  if ((SysTick->CTRL & SysTick_CTRL_COUNTFLAG_Msk) != 0) {
    sub_ticks = SysTick->LOAD - SysTick->VAL;
    kernel_ticks++;
  }
  if (kernel_ticks < previous_kernel_ticks) kernel_tick_epoch += 1ULL << 32;
  previous_kernel_ticks = kernel_ticks;
  uint64 extended_kernel_ticks = kernel_tick_epoch + kernel_ticks;
  taskEXIT_CRITICAL();

  ASSERT(SystemCoreClock != 0);
  return extended_kernel_ticks * 1000000ULL / configTICK_RATE_HZ
      + static_cast<uint64>(sub_ticks) * 1000000ULL / SystemCoreClock;
}

int64 OS::get_system_time() {
  // Combine the awake clock with accumulated time from previous sleep cycles.
  return RtcMemory::wakeup_time() * 1000LL + awake_time_us();
}

int OS::num_cores() {
  return 1;  // Cortex-M3 is single-core.
}

void OS::close(int fd) {
  // Do nothing.
}

const int DEFAULT_STACK_SIZE = 2 * KB;

static Thread* get_current_thread() {
  TaskHandle_t task = xTaskGetCurrentTaskHandle();
  if (task == null) return null;
  taskENTER_CRITICAL();
  Thread* result = null;
  ThreadMapEntry* cached = cached_thread_entry;
  if (cached != null && cached->task == task) {
    result = cached->thread;
  } else {
    for (int i = 0; i < CONFIG_TOIT_EC618_MAX_THREADS; i++) {
      if (thread_map[i].task == task) {
        cached_thread_entry = &thread_map[i];
        result = thread_map[i].thread;
        break;
      }
    }
  }
  taskEXIT_CRITICAL();
  return result;
}

static void set_current_thread(Thread* thread) {
  TaskHandle_t task = xTaskGetCurrentTaskHandle();
  taskENTER_CRITICAL();
  // Look for existing entry or empty slot.
  int empty = -1;
  bool found = false;
  for (int i = 0; i < CONFIG_TOIT_EC618_MAX_THREADS; i++) {
    if (thread_map[i].task == task) {
      thread_map[i].thread = thread;
      cached_thread_entry = &thread_map[i];
      found = true;
      break;
    }
    if (empty < 0 && thread_map[i].task == null) empty = i;
  }
  if (!found && empty >= 0) {
    thread_map[empty].task = task;
    thread_map[empty].thread = thread;
    cached_thread_entry = &thread_map[empty];
  }
  taskEXIT_CRITICAL();
  if (!found && empty < 0) FATAL("too many threads");
}

static void clear_current_thread() {
  TaskHandle_t task = xTaskGetCurrentTaskHandle();
  taskENTER_CRITICAL();
  for (int i = 0; i < CONFIG_TOIT_EC618_MAX_THREADS; i++) {
    if (thread_map[i].task == task) {
      thread_map[i].task = null;
      thread_map[i].thread = null;
      if (cached_thread_entry == &thread_map[i]) cached_thread_entry = null;
      break;
    }
  }
  taskEXIT_CRITICAL();
}

struct ThreadData {
  TaskHandle_t handle;
  SemaphoreHandle_t terminated;
};

Thread::Thread(const char* name)
    : name_(name)
    , handle_(null)
    , locker_(null) {}

void* thread_start(void* arg) {
  Thread* thread = unvoid_cast<Thread*>(arg);
  thread->_boot();
  return null;
}

static void ec618_thread_start(void* arg) {
  thread_start(arg);
}

void Thread::_boot() {
  auto thread = reinterpret_cast<ThreadData*>(handle_);
  set_current_thread(this);
  ASSERT(current() == this);
  HeapTagScope scope(ITERATE_CUSTOM_TAGS + OTHER_THREADS_MALLOC_TAG);
  entry();
  clear_current_thread();
  xSemaphoreGive(thread->terminated);
  vTaskDelete(null);
}

bool Thread::spawn(int stack_size, int core) {
  if (stack_size == 0) stack_size = DEFAULT_STACK_SIZE;
  if (stack_size < 0) return false;
  // Thread stack sizes are bytes. Unlike ESP-IDF, the EC618 FreeRTOS ABI
  // takes a count of StackType_t words; passing bytes allocates four times
  // the requested RAM. Round up and check the vendor's 16-bit depth limit.
  unsigned stack_words = (static_cast<unsigned>(stack_size) + sizeof(StackType_t) - 1)
      / sizeof(StackType_t);
  if (stack_words > UINT16_MAX) return false;

  HeapTagScope scope(ITERATE_CUSTOM_TAGS + THREAD_SPAWN_MALLOC_TAG);
  ThreadData* thread = _new ThreadData();
  if (thread == null) return false;
  thread->terminated = xSemaphoreCreateBinary();
  if (thread->terminated == null) {
    delete thread;
    return false;
  }
  handle_ = void_cast(thread);

  BaseType_t res = xTaskCreate(
    ec618_thread_start,
    name_,
    static_cast<uint16_t>(stack_words),
    this,
    tskIDLE_PRIORITY + 1,
    &thread->handle);
  if (res != pdPASS) {
    vSemaphoreDelete(thread->terminated);
    delete thread;
    return false;
  }
  return true;
}

void Thread::run() {
  ASSERT(handle_ == null);
  thread_start(void_cast(this));
}

void Thread::join() {
  ASSERT(handle_ != null);
  auto thread = reinterpret_cast<ThreadData*>(handle_);
  if (xSemaphoreTake(thread->terminated, portMAX_DELAY) != pdTRUE) {
    FATAL("Thread join failed");
  }
  vSemaphoreDelete(thread->terminated);
  delete thread;
  handle_ = null;
}

void Thread::ensure_system_thread() {
  Thread* t = get_current_thread();
  if (t != null) return;
  Thread* thread = _new SystemThread();
  if (thread == null) FATAL("unable to allocate SystemThread");
  set_current_thread(thread);
}

Thread* Thread::current() {
  Thread* result = current_or_null();
  if (result == null) FATAL("thread must be present");
  return result;
}

Thread* Thread::current_or_null() {
  return get_current_thread();
}

void Thread::set_current(Thread* thread) {
  if (thread == null) {
    clear_current_thread();
  } else {
    set_current_thread(thread);
  }
}

void OS::set_up() {
  Thread::ensure_system_thread();
  set_up_mutexes();
  printf("[toit] INFO: running on EC618 @ %ldMHz\n", SystemCoreClock / 1000000);
}

// Mutex forwarders.
Mutex* OS::allocate_mutex(int level, const char* title) { return _new Mutex(level, title); }
void OS::dispose(Mutex* mutex) { delete mutex; }
bool OS::is_locked(Mutex* mutex) { return mutex->is_locked(); }
void OS::lock(Mutex* mutex) { mutex->lock(); }
void OS::unlock(Mutex* mutex) { mutex->unlock(); }

// Condition variable forwarders.
ConditionVariable* OS::allocate_condition_variable(Mutex* mutex) { return _new ConditionVariable(mutex); }
void OS::wait(ConditionVariable* condition) { condition->wait(); }
bool OS::wait_us(ConditionVariable* condition, int64 us) { return condition->wait_us(us); }
void OS::signal(ConditionVariable* condition) { condition->signal(); }
void OS::signal_all(ConditionVariable* condition) { condition->signal_all(); }
void OS::dispose(ConditionVariable* condition) { delete condition; }

void* OS::allocate_pages(uword size, bool use_reserve) {
  size = Utils::round_up(size, TOIT_PAGE_SIZE);
  HeapTagScope scope(ITERATE_CUSTOM_TAGS + TOIT_HEAP_MALLOC_TAG);
  // aligned_alloc → newlib _memalign_r → __wrap__memalign_r → cmpct.
  void* allocation = aligned_alloc(TOIT_PAGE_SIZE, size);
  return allocation;
}

void OS::free_pages(void* address, uword size) {
  free(address);
}

void* OS::grab_virtual_memory(void* address, uword size) {
  return malloc(size);
}

void OS::ungrab_virtual_memory(void* address, uword size) {
  free(address);
}

bool OS::use_virtual_memory(void* address, uword size) {
  return true;
}

void OS::unuse_virtual_memory(void* address, uword size) {}

OS::HeapMemoryRange OS::get_heap_memory_range() {
#ifdef TOIT_CMPCTMALLOC
  heap_stats_t stats;
  vPortGetHeapStats(&stats);
  if (stats.lowest_address != null) {
    HeapMemoryRange range;
    range.address = stats.lowest_address;
    range.size = reinterpret_cast<uword>(stats.highest_address) -
                 reinterpret_cast<uword>(stats.lowest_address);
    return range;
  }
#endif
  // Fallback: use linker-defined symbols.
  HeapMemoryRange range;
  range.address = reinterpret_cast<void*>(&end_ap_data);
  range.size = reinterpret_cast<uword>(&start_up_buffer) - reinterpret_cast<uword>(&end_ap_data);
  return range;
}

void OS::tear_down() {
  // Like ESP32, skip freeing resources for fast shutdown.
}

const char* OS::get_platform() {
  return "FreeRTOS";
}

const char* OS::get_architecture() {
  return "ec618";
}

int OS::read_entire_file(char* name, uint8** buffer) {
  return -1;
}

void OS::out_of_memory(const char* reason) {
  printf("%s; restarting to attempt to recover.\n", reason);
  // TODO: Use deep sleep with RTC memory preservation once RTC memory is implemented.
  FATAL("out of memory");
}

#ifdef TOIT_CMPCTMALLOC

void OS::set_heap_tag(word tag) {
  vPortSetHeapTag(reinterpret_cast<void*>(tag));
}

word OS::get_heap_tag() {
  return reinterpret_cast<word>(vPortGetHeapTag());
}

static const char* heap_tag_name(int tag) {
  switch (tag) {
    case MISC_MALLOC_TAG: return "misc";
    case EXTERNAL_BYTE_ARRAY_MALLOC_TAG: return "external byte array";
    case BIGNUM_MALLOC_TAG: return "tls/bignum";
    case EXTERNAL_STRING_MALLOC_TAG: return "external string";
    case TOIT_HEAP_MALLOC_TAG: return "toit processes";
    case FREE_MALLOC_TAG: return "free";
    case LWIP_MALLOC_TAG: return "lwip";
    case HEAP_OVERHEAD_MALLOC_TAG: return "heap overhead";
    case EVENT_SOURCE_MALLOC_TAG: return "event source";
    case OTHER_THREADS_MALLOC_TAG: return "thread/other";
    case THREAD_SPAWN_MALLOC_TAG: return "thread/spawn";
    case NULL_MALLOC_TAG: return "untagged";
    case WIFI_MALLOC_TAG: return "wifi";
    default: return "unknown";
  }
}

// Accumulates sizes by tag during heap iteration.
struct HeapReportAccumulator {
  uword sizes[NUMBER_OF_MALLOC_TAGS];
  uword counts[NUMBER_OF_MALLOC_TAGS];
};

static int accumulate_allocation(void* self, void* tag, void* address, size_t size) {
  auto acc = reinterpret_cast<HeapReportAccumulator*>(self);
  int type = compute_allocation_type(reinterpret_cast<word>(tag));
  if (type < 0 || type >= NUMBER_OF_MALLOC_TAGS) type = UNKNOWN_MALLOC_TAG;
  acc->sizes[type] += size;
  acc->counts[type]++;
  return 0;
}

void OS::heap_summary_report(int max_pages, const char* marker, Process* process) {
  if (marker && strlen(marker) > 0) {
    printf("Heap report @ %s:\n", marker);
  } else {
    printf("Heap report:\n");
  }

  HeapReportAccumulator acc;
  memset(&acc, 0, sizeof(acc));
  // Use UNLOCKED iteration: the cmpctmalloc lock on EC618 uses
  // vTaskSuspendAll, which blocks the UART task used by printf below.
  int flags = ITERATE_ALL_ALLOCATIONS | ITERATE_UNALLOCATED | ITERATE_UNLOCKED;
  vPortIterateAllocations(&acc, null, reinterpret_cast<tagged_memory_callback_t>(accumulate_allocation), flags);

  word total_size = 0;
  word total_count = 0;
  for (int i = 0; i < NUMBER_OF_MALLOC_TAGS; i++) {
    if (i == FREE_MALLOC_TAG || acc.sizes[i] == 0) continue;
    printf("  %7d bytes  %5d allocs  %s\n",
        static_cast<int>(acc.sizes[i]),
        static_cast<int>(acc.counts[i]),
        heap_tag_name(i));
    total_size += acc.sizes[i];
    total_count += acc.counts[i];
  }

  heap_stats_t stats;
  vPortGetHeapStats(&stats);
  word capacity = stats.total_allocated_bytes + stats.total_free_bytes;
  printf("  Total: %d bytes in %d allocations, largest free %dk, total free %dk\n",
      static_cast<int>(total_size),
      static_cast<int>(total_count),
      static_cast<int>(stats.largest_free_block >> 10),
      static_cast<int>(stats.total_free_bytes >> 10));
}

#else  // !TOIT_CMPCTMALLOC

void OS::set_heap_tag(word tag) {}
word OS::get_heap_tag() { return 0; }

void OS::heap_summary_report(int max_pages, const char* marker, Process* process) {
  const uint8* uuid = process->program()->id();
  printf("%s process %d: %08x-%04x-%04x-%04x-%04x%08x.\n",
      (marker && strlen(marker) > 0) ? marker : "Out of memory",
      process->id(),
      static_cast<int>(Utils::read_unaligned_uint32_be(uuid)),
      static_cast<int>(Utils::read_unaligned_uint16_be(uuid + 4)),
      static_cast<int>(Utils::read_unaligned_uint16_be(uuid + 6)),
      static_cast<int>(Utils::read_unaligned_uint16_be(uuid + 8)),
      static_cast<int>(Utils::read_unaligned_uint16_be(uuid + 10)),
      static_cast<int>(Utils::read_unaligned_uint32_be(uuid + 12)));
}

#endif  // TOIT_CMPCTMALLOC

char* OS::getenv(const char* variable) {
  UNIMPLEMENTED();
}

bool OS::setenv(const char* variable, const char* value) {
  UNIMPLEMENTED();
}

bool OS::unsetenv(const char* variable) {
  UNIMPLEMENTED();
}

bool OS::set_real_time(struct timespec* time) {
  struct tm tm{};
  time_t secs = time->tv_sec;
  gmtime_r(&secs, &tm);
  // OsaTimerSync packing (from luat_rtc_ec618.c):
  //   Timer1: (year << 16) | (month << 8) | day
  //   Timer2: (hour << 24) | (min << 16) | (sec << 8) | timezone
  //   Timer3: milliseconds
  uint32_t t1 = (((tm.tm_year + 1900) << 16) & 0xfff0000)
              | (((tm.tm_mon + 1) << 8) & 0xff00)
              | (tm.tm_mday & 0xff);
  uint32_t t2 = ((tm.tm_hour << 24) & 0xff000000)
              | ((tm.tm_min << 16) & 0xff0000)
              | ((tm.tm_sec << 8) & 0xff00)
              | 32;  // UTC timezone (32 = no offset).
  uint32_t t3 = time->tv_nsec / 1000000;
  return OsaTimerSync(0, SET_LOCAL_TIME, t1, t2, t3) == 0;
}

// mbedTLS threading (MBEDTLS_THREADING_ALT) backed by FreeRTOS mutexes.
extern "C" {
  #include "mbedtls/platform_util.h"
  #include "mbedtls/threading.h"
  #include "psa/crypto_driver_random.h"
}

static int toit_mbedtls_mutex_init(mbedtls_platform_mutex_t* mutex) {
  if (mutex == null) return MBEDTLS_ERR_THREADING_USAGE_ERROR;
  mutex->mutex = xSemaphoreCreateMutex();
  mutex->is_valid = mutex->mutex != null;
  return mutex->is_valid ? 0 : MBEDTLS_ERR_THREADING_MUTEX_ERROR;
}

static void toit_mbedtls_mutex_free(mbedtls_platform_mutex_t* mutex) {
  if (mutex == null || !mutex->is_valid) return;
  vSemaphoreDelete(mutex->mutex);
  mutex->mutex = null;
  mutex->is_valid = 0;
}

static int toit_mbedtls_mutex_lock(mbedtls_platform_mutex_t* mutex) {
  if (mutex == null || !mutex->is_valid) return MBEDTLS_ERR_THREADING_USAGE_ERROR;
  if (xSemaphoreTake(mutex->mutex, portMAX_DELAY) != pdTRUE) {
    return MBEDTLS_ERR_THREADING_MUTEX_ERROR;
  }
  return 0;
}

static int toit_mbedtls_mutex_unlock(mbedtls_platform_mutex_t* mutex) {
  if (mutex == null || !mutex->is_valid) return MBEDTLS_ERR_THREADING_USAGE_ERROR;
  if (xSemaphoreGive(mutex->mutex) != pdTRUE) {
    return MBEDTLS_ERR_THREADING_MUTEX_ERROR;
  }
  return 0;
}

static void toit_ec618_cond_remove_waiter(mbedtls_platform_condition_variable_t* cond,
                                         struct toit_ec618_cond_waiter* waiter) {
  struct toit_ec618_cond_waiter** current = &cond->waiters;
  while (*current != null) {
    if (*current == waiter) {
      *current = waiter->next;
      waiter->next = null;
      return;
    }
    current = &(*current)->next;
  }
}

static int toit_mbedtls_cond_init(mbedtls_platform_condition_variable_t* cond) {
  if (cond == null) return MBEDTLS_ERR_THREADING_USAGE_ERROR;
  cond->mutex = xSemaphoreCreateMutex();
  cond->waiters = null;
  cond->is_valid = cond->mutex != null;
  return cond->is_valid ? 0 : MBEDTLS_ERR_THREADING_MUTEX_ERROR;
}

static void toit_mbedtls_cond_free(mbedtls_platform_condition_variable_t* cond) {
  if (cond == null || !cond->is_valid) return;
  vSemaphoreDelete(cond->mutex);
  cond->mutex = null;
  cond->waiters = null;
  cond->is_valid = 0;
}

static int toit_mbedtls_cond_signal(mbedtls_platform_condition_variable_t* cond) {
  if (cond == null || !cond->is_valid) return MBEDTLS_ERR_THREADING_USAGE_ERROR;
  if (xSemaphoreTake(cond->mutex, portMAX_DELAY) != pdTRUE) {
    return MBEDTLS_ERR_THREADING_MUTEX_ERROR;
  }
  struct toit_ec618_cond_waiter* waiter = cond->waiters;
  if (waiter != null) {
    cond->waiters = waiter->next;
    waiter->next = null;
    if (xSemaphoreGive(waiter->semaphore) != pdTRUE) {
      xSemaphoreGive(cond->mutex);
      return MBEDTLS_ERR_THREADING_MUTEX_ERROR;
    }
  }
  return (xSemaphoreGive(cond->mutex) == pdTRUE) ? 0 : MBEDTLS_ERR_THREADING_MUTEX_ERROR;
}

static int toit_mbedtls_cond_broadcast(mbedtls_platform_condition_variable_t* cond) {
  if (cond == null || !cond->is_valid) return MBEDTLS_ERR_THREADING_USAGE_ERROR;
  if (xSemaphoreTake(cond->mutex, portMAX_DELAY) != pdTRUE) {
    return MBEDTLS_ERR_THREADING_MUTEX_ERROR;
  }
  struct toit_ec618_cond_waiter* waiter = cond->waiters;
  cond->waiters = null;
  while (waiter != null) {
    struct toit_ec618_cond_waiter* next = waiter->next;
    waiter->next = null;
    if (xSemaphoreGive(waiter->semaphore) != pdTRUE) {
      xSemaphoreGive(cond->mutex);
      return MBEDTLS_ERR_THREADING_MUTEX_ERROR;
    }
    waiter = next;
  }
  return (xSemaphoreGive(cond->mutex) == pdTRUE) ? 0 : MBEDTLS_ERR_THREADING_MUTEX_ERROR;
}

static int toit_mbedtls_cond_wait(mbedtls_platform_condition_variable_t* cond,
                                  mbedtls_platform_mutex_t* mutex) {
  if (cond == null || mutex == null || !cond->is_valid || !mutex->is_valid) {
    return MBEDTLS_ERR_THREADING_USAGE_ERROR;
  }
  struct toit_ec618_cond_waiter waiter = { xSemaphoreCreateBinary(), null };
  if (waiter.semaphore == null) {
    return MBEDTLS_ERR_THREADING_MUTEX_ERROR;
  }
  if (xSemaphoreTake(cond->mutex, portMAX_DELAY) != pdTRUE) {
    vSemaphoreDelete(waiter.semaphore);
    return MBEDTLS_ERR_THREADING_MUTEX_ERROR;
  }
  waiter.next = cond->waiters;
  cond->waiters = &waiter;
  if (xSemaphoreGive(cond->mutex) != pdTRUE) {
    toit_ec618_cond_remove_waiter(cond, &waiter);
    vSemaphoreDelete(waiter.semaphore);
    return MBEDTLS_ERR_THREADING_MUTEX_ERROR;
  }

  int ret = toit_mbedtls_mutex_unlock(mutex);
  if (ret != 0) {
    if (xSemaphoreTake(cond->mutex, portMAX_DELAY) == pdTRUE) {
      toit_ec618_cond_remove_waiter(cond, &waiter);
      xSemaphoreGive(cond->mutex);
    }
    vSemaphoreDelete(waiter.semaphore);
    return ret;
  }

  if (xSemaphoreTake(waiter.semaphore, portMAX_DELAY) != pdTRUE) {
    if (xSemaphoreTake(cond->mutex, portMAX_DELAY) == pdTRUE) {
      toit_ec618_cond_remove_waiter(cond, &waiter);
      xSemaphoreGive(cond->mutex);
    }
    vSemaphoreDelete(waiter.semaphore);
    toit_mbedtls_mutex_lock(mutex);
    return MBEDTLS_ERR_THREADING_MUTEX_ERROR;
  }

  vSemaphoreDelete(waiter.semaphore);
  return toit_mbedtls_mutex_lock(mutex);
}

void set_up_mbedtls_threading() {
  mbedtls_threading_set_alt(
      toit_mbedtls_mutex_init,
      toit_mbedtls_mutex_free,
      toit_mbedtls_mutex_lock,
      toit_mbedtls_mutex_unlock,
      toit_mbedtls_cond_init,
      toit_mbedtls_cond_free,
      toit_mbedtls_cond_signal,
      toit_mbedtls_cond_broadcast,
      toit_mbedtls_cond_wait);
}

// Hardware entropy from the SDK's MP_TRNG driver. rngGenRandom runs the
// peripheral's validity/health checks and returns 24 bytes per successful call.
extern "C" int mbedtls_hardware_poll(
    void* data, unsigned char* output, size_t len, size_t* olen) {
  size_t total = 0;
  uint8_t rand_buf[24];
  while (total < len) {
    if (rngGenRandom(rand_buf) != 0) {
      mbedtls_platform_zeroize(rand_buf, sizeof(rand_buf));
      return -1;
    }
    size_t to_copy = Utils::min(len - total, sizeof(rand_buf));
    memcpy(output + total, rand_buf, to_copy);
    total += to_copy;
  }
  mbedtls_platform_zeroize(rand_buf, sizeof(rand_buf));
  *olen = total;
  return 0;
}

extern "C" int mbedtls_platform_get_entropy(psa_driver_get_entropy_flags_t flags,
                                            size_t* estimate_bits,
                                            unsigned char* output,
                                            size_t output_size) {
  if (flags != 0) return PSA_ERROR_NOT_SUPPORTED;
  size_t olen = 0;
  int ret = mbedtls_hardware_poll(null, output, output_size, &olen);
  if (ret != 0 || (output_size > 0 && olen == 0)) return PSA_ERROR_INSUFFICIENT_ENTROPY;
  *estimate_bits = olen * 8;
  return 0;
}

}  // namespace toit

// mbedTLS platform time function (MBEDTLS_PLATFORM_MS_TIME_ALT).
extern "C" int64_t mbedtls_ms_time(void) {
  return toit::OS::get_system_time() / 1000;
}

#endif  // TOIT_EC618
