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

#ifdef TOIT_ESP32

#include <esp_efuse.h>
#include <esp_chip_info.h>
#include <esp_heap_caps.h>
#include <esp_log.h>
#include <esp_sleep.h>
#include <esp_timer.h>
#include <freertos/FreeRTOS.h>
#include <freertos/semphr.h>
#include <freertos/task.h>
#include <hal/efuse_hal.h>
#include <malloc.h>
#include <sdkconfig.h>
#include <sys/time.h>
#include <sys/queue.h>

#include "driver/uart.h"
#include "flags.h"
#include "heap_report.h"
#include "memory.h"
#include "os.h"
#include "os_condition_wait.h"
#include "rtc_memory_esp32.h"
#include "scheduler.h"
#include "utils.h"
#include "vm.h"

#include "third_party/dartino/gc_metadata.h"

#include <soc/soc.h>
#include <soc/uart_reg.h>
#include <hal/efuse_hal.h>

#if CONFIG_IDF_TARGET_ESP32
  #include <esp32/rtc.h>
#elif CONFIG_IDF_TARGET_ESP32C3
  #include <esp32c3/rtc.h>
#elif CONFIG_IDF_TARGET_ESP32C6
  #include <esp32c6/rtc.h>
#elif CONFIG_IDF_TARGET_ESP32P4
  #include <esp32p4/rtc.h>
#elif CONFIG_IDF_TARGET_ESP32S2
  #include <esp32s2/rtc.h>
#elif CONFIG_IDF_TARGET_ESP32S3
  #include <esp32s3/rtc.h>
#else
  #error "Unknown target"
#endif

#if defined(CONFIG_ESP32_ECO3_CACHE_LOCK_FIX) && !defined(CONFIG_ESP_INT_WDT)
  // ESP-IDF's runtime check in freertos/app_startup.c uses assert(), which is
  // compiled out when CONFIG_COMPILER_OPTIMIZATION_ASSERTIONS_DISABLE=y.
  #error "CONFIG_ESP32_ECO3_CACHE_LOCK_FIX requires CONFIG_ESP_INT_WDT"
#endif

#include "uuid.h"

namespace toit {

// Flags used to get memory for the Toit heap, which needs to be fast and 8-bit
// capable.  We will set this to the most useful value when we have detected
// which types of RAM are available.
bool OS::use_spiram_for_heap_ = false;
bool OS::use_spiram_for_metadata_ = false;

static const int EXTERNAL_CAPS = MALLOC_CAP_8BIT | MALLOC_CAP_SPIRAM;
static const int INTERNAL_CAPS = MALLOC_CAP_8BIT | MALLOC_CAP_INTERNAL | MALLOC_CAP_DMA;

int OS::toit_heap_caps_flags_for_heap() {
  if (use_spiram_for_heap()) {
    return EXTERNAL_CAPS;
  } else {
    return INTERNAL_CAPS;
  }
}

int OS::toit_heap_caps_flags_for_metadata() {
  if (use_spiram_for_metadata()) {
    return EXTERNAL_CAPS;
  } else {
    return INTERNAL_CAPS;
  }
}

void panic_put_char(char c) {
  while (((READ_PERI_REG(UART_STATUS_REG(CONFIG_ESP_CONSOLE_UART_NUM)) >> UART_TXFIFO_CNT_S)&UART_TXFIFO_CNT) >= 126) ;
  WRITE_PERI_REG(UART_FIFO_REG(CONFIG_ESP_CONSOLE_UART_NUM), c);
}

void panic_put_string(const char* str) {
  for (int i = 0; str[i]; i++) panic_put_char(str[i]);
}

void panic_put_hex(uword hex) {
  bool printing = false;
  for (int i = 28; i >= 0; i -= 4) {
    int digit = (hex >> i) & 0xf;
    if (printing || digit != 0 || i == 0) {
      panic_put_char("0123456789abcdef"[digit]);
      printing = true;
    }
  }
}

int64 OS::get_system_time() {
  // The esp_rtc_get_time_us method returns the time since RTC was cleared,
  // that is, any non-deep-sleep wakeups.
  return esp_rtc_get_time_us();
}

int OS::num_cores() {
  esp_chip_info_t info;
  esp_chip_info(&info);
  return info.cores;
}

void OS::close(int fd) {
  // Do nothing.
}

// Condition variables must not share the task-notification slot. Other users
// of that slot, or a timed-out wait, can leave notification bits behind for an
// unrelated condition variable wait on the same task. A stale semaphore give
// can only cause a conventional spurious wakeup on its owning thread.
struct ConditionWaitPlatform {
  using Signal = SemaphoreHandle_t;
  using Timer = esp_timer_handle_t;
  using Callback = esp_timer_cb_t;

  static Signal create_signal() { return xSemaphoreCreateBinary(); }
  static void delete_signal(Signal signal) { vSemaphoreDelete(signal); }
  static Timer create_timer(Callback callback, void* arg) {
    esp_timer_create_args_t args{};
    args.callback = callback;
    args.arg = arg;
    args.name = "toit condition wait";
    Timer timer = null;
    if (esp_timer_create(&args, &timer) != ESP_OK) return null;
    return timer;
  }
  static void delete_timer(Timer timer) {
    if (esp_timer_delete(timer) != ESP_OK) FATAL("unable to delete condition wait timer");
  }
};

using ConditionWaitTimer = ConditionWaitResources<ConditionWaitPlatform>;

// A native thread can only wait on one condition variable at a time, so one
// timer per thread is sufficient. Toit task timers are multiplexed separately
// by TimerEventSource; they do not each block a native thread.
//
// Threads spawned through Thread::spawn prepare their resources before the
// task starts, so their first timed wait cannot fail on allocation. Threads
// supplied by the platform (the main task) use the thread-local fallback and
// allocate on their first wait.
__thread ConditionWaitTimer condition_wait_timer_{};
__thread ConditionWaitTimer* prepared_condition_wait_timer_ = null;

static ConditionWaitTimer* condition_wait_resources() {
  return prepared_condition_wait_timer_ == null ? &condition_wait_timer_ : prepared_condition_wait_timer_;
}

static SemaphoreHandle_t current_condition_wake_semaphore() {
  ConditionWaitTimer* result = condition_wait_resources();
  if (!result->initialize_wake()) FATAL("unable to allocate condition wait semaphore");
  return result->wake;
}

static void condition_wait_timeout(void* arg) {
  auto timer = reinterpret_cast<ConditionWaitTimer*>(arg);
  // The condition may have been signaled at the same time as the timeout. In
  // that case the binary wake semaphore is already full, which is fine.
  xSemaphoreGive(timer->wake);
  if (xSemaphoreGive(timer->callback_complete) != pdTRUE) {
    FATAL("condition-variable timer callback completed twice");
  }
}

static ConditionWaitTimer* current_condition_wait_timer() {
  ConditionWaitTimer* result = condition_wait_resources();
  if (!result->initialize(condition_wait_timeout)) {
    FATAL("unable to allocate condition wait timer");
  }
  return result;
}

// Inspired by pthread_cond_t impl on esp32-idf.
struct ConditionVariableWaiter {
  SemaphoreHandle_t wake;
  bool signaled;
  bool uses_timer;
  // Link to next semaphore to be notified.
  TAILQ_ENTRY(ConditionVariableWaiter) link;
};

class ConditionVariable {
 public:
  explicit ConditionVariable(Mutex* mutex)
    : mutex_(mutex) {
    TAILQ_INIT(&waiter_list_);
  }

  ~ConditionVariable() {}

  void wait() {
    wait_ticks(portMAX_DELAY);
  }

  bool wait_us(int64 us) {
    if (us <= 0LL) return false;
    // The esp_timer computes an absolute alarm time from the delay, which
    // must not overflow.
    if (us > OS::MAX_WAIT_US) us = OS::MAX_WAIT_US;

    if (!mutex_->is_locked()) {
      FATAL("wait on unlocked mutex");
    }

    ConditionWaitTimer* timer = current_condition_wait_timer();
    // Every timed wait finishes or cancels its callback before returning, so
    // both semaphores must be empty here.
    if (xSemaphoreTake(timer->wake, 0) == pdTRUE ||
        xSemaphoreTake(timer->callback_complete, 0) == pdTRUE) {
      FATAL("stale condition-variable timer wakeup");
    }

    ConditionVariableWaiter w{};
    w.wake = timer->wake;
    w.uses_timer = true;
    TAILQ_INSERT_TAIL(&waiter_list_, &w, link);

    if (esp_timer_start_once(timer->timer, us) != ESP_OK) {
      FATAL("unable to start condition wait timer");
    }

    mutex_->unlock();

    if (xSemaphoreTake(w.wake, portMAX_DELAY) != pdTRUE) {
      FATAL("condition-variable timer wait failed");
    }

    mutex_->lock();

    esp_err_t stop_result = esp_timer_stop(timer->timer);
    if (stop_result == ESP_ERR_INVALID_STATE) {
      // The timer is removed from the timer queue before its callback runs.
      // Wait for the callback so it cannot leave a wakeup behind for the next
      // condition-variable wait on this thread.
      if (xSemaphoreTake(timer->callback_complete, portMAX_DELAY) != pdTRUE) {
        FATAL("condition-variable timer callback wait failed");
      }
    } else if (stop_result != ESP_OK) {
      FATAL("unable to stop condition wait timer");
    }

    if (w.signaled) {
      // A simultaneous timer expiry and condition signal can each give the
      // binary semaphore. Consume the second wakeup before reusing it.
      xSemaphoreTake(w.wake, 0);
    } else {
      TAILQ_REMOVE(&waiter_list_, &w, link);
    }

    return w.signaled;
  }

  bool wait_ticks(uint32 ticks) {
    if (!mutex_->is_locked()) {
      FATAL("wait on unlocked mutex");
    }

    ConditionVariableWaiter w{};
    w.wake = current_condition_wake_semaphore();
    if (w.wake == null) FATAL("unable to allocate condition wake semaphore");

    TAILQ_INSERT_TAIL(&waiter_list_, &w, link);

    mutex_->unlock();

    bool woke = xSemaphoreTake(w.wake, ticks) == pdTRUE;

    mutex_->lock();
    if (w.signaled) {
      // If the semaphore wait timed out, a signal claimed this waiter while it
      // was reacquiring the mutex. Consume that signal before reusing the
      // task-local semaphore for another condition-variable wait.
      if (!woke && xSemaphoreTake(w.wake, 0) != pdTRUE) {
        FATAL("condition-variable signal without semaphore wakeup");
      }
    } else {
      // No signal claimed this waiter, so it is still on the list.
      TAILQ_REMOVE(&waiter_list_, &w, link);
      if (woke) FATAL("condition-variable wakeup without signal");
    }

    return w.signaled;
  }

  void signal() {
    if (!mutex_->is_locked()) {
      FATAL("signal on unlocked mutex");
    }
    ConditionVariableWaiter* entry = TAILQ_FIRST(&waiter_list_);
    if (entry) {
      TAILQ_REMOVE(&waiter_list_, entry, link);
      entry->signaled = true;
      if (xSemaphoreGive(entry->wake) != pdTRUE && !entry->uses_timer) {
        FATAL("unable to signal condition variable");
      }
    }
  }

  void signal_all() {
    if (!mutex_->is_locked()) {
      FATAL("signal_all on unlocked mutex");
    }
    while (ConditionVariableWaiter* entry = TAILQ_FIRST(&waiter_list_)) {
      TAILQ_REMOVE(&waiter_list_, entry, link);
      entry->signaled = true;
      if (xSemaphoreGive(entry->wake) != pdTRUE && !entry->uses_timer) {
        FATAL("unable to signal condition variable");
      }
    }
  }

 private:
  Mutex* mutex_;

  // Head of the list of semaphores.
  TAILQ_HEAD(, ConditionVariableWaiter) waiter_list_;
};

const int DEFAULT_STACK_SIZE = 2 * KB;

// Use C++x11 thread local variables for thread pointer.
// See
//   https://docs.espressif.com/projects/esp-idf/en/latest/esp32c3/api-guides/thread-local-storage.html
//   https://gcc.gnu.org/onlinedocs/gcc-5.5.0/gcc/Thread-Local.html#Thread-Local
__thread Thread* current_thread_ = null;

struct ThreadData {
  TaskHandle_t handle;
  SemaphoreHandle_t terminated;
  ConditionWaitTimer condition_wait;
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

static void esp_thread_start(void* arg) {
  thread_start(arg);
}

void Thread::_boot() {
  auto thread = reinterpret_cast<ThreadData*>(handle_);
  current_thread_ = this;
  prepared_condition_wait_timer_ = &thread->condition_wait;
  ASSERT(current() == this);
  HeapTagScope scope(ITERATE_CUSTOM_TAGS + OTHER_THREADS_MALLOC_TAG);
  entry();
  // Timed waits always cancel or finish their callback before returning, so
  // no callback can use these resources after the native thread exits.
  prepared_condition_wait_timer_->dispose();
  prepared_condition_wait_timer_ = null;
  // After signaling, do not touch ThreadData or take application locks: the
  // joiner may delete the data immediately.
  xSemaphoreGive(thread->terminated);
#ifdef CONFIG_FREERTOS_UNICORE
  // Self-deletion leaves the task's stack allocated until the idle task runs.
  // On a single core the joiner is what runs next, so let it delete this task
  // and reclaim the stack before it starts another worker.
  while (true) vTaskSuspend(null);
#else
  vTaskDelete(null);
#endif
}

bool Thread::spawn(int stack_size, int core) {
  HeapTagScope scope(ITERATE_CUSTOM_TAGS + THREAD_SPAWN_MALLOC_TAG);
  ThreadData* thread = _new ThreadData();
  if (thread == null) return false;
  thread->terminated = xSemaphoreCreateBinary();
  if (thread->terminated == null) {
    delete thread;
    return false;
  }
  // The condition-wait resources live as long as the thread. Allocating them
  // here makes their failure part of the fallible spawn instead of a FATAL in
  // the thread's first timed wait.
  if (!thread->condition_wait.initialize(condition_wait_timeout)) {
    vSemaphoreDelete(thread->terminated);
    delete thread;
    return false;
  }
  handle_ = void_cast(thread);

  if (stack_size == 0) stack_size = DEFAULT_STACK_SIZE;
  if (core == -1) core = tskNO_AFFINITY;

  BaseType_t res = xTaskCreatePinnedToCore(
    esp_thread_start,
    name_,
    stack_size,
    this,
    tskIDLE_PRIORITY + 1,  // We want to be scheduled before IDLE, but still after WiFi, etc.
    &thread->handle,
    core);
  if (res != pdPASS) {
    handle_ = null;
    thread->condition_wait.dispose();
    vSemaphoreDelete(thread->terminated);
    delete thread;
    return false;
  }
  return true;
}

// Run on current thread.
void Thread::run() {
  ASSERT(handle_ == null);
  thread_start(void_cast(this));
}

void Thread::cancel() {
  // No-op on ESP32. The thread will check for STOPPED state after
  // completing its current work item.
}

void Thread::join() {
  ASSERT(handle_ != null);
  auto thread = reinterpret_cast<ThreadData*>(handle_);
  if (xSemaphoreTake(thread->terminated, portMAX_DELAY) != pdTRUE) {
    FATAL("Thread join failed");
  }
#ifdef CONFIG_FREERTOS_UNICORE
  // The worker has signaled and suspended itself; see Thread::_boot.
  vTaskDelete(thread->handle);
#endif
  vSemaphoreDelete(thread->terminated);
  delete thread;
  handle_ = null;
}

void Thread::ensure_system_thread() {
  Thread* t = current_thread_;
  if (t != null) return;
  Thread* thread = _new SystemThread();
  if (thread == null) FATAL("unable to allocate SystemThread");
  current_thread_ = thread;
}

Thread* Thread::current() {
  Thread* result = current_thread_;
  if (result == null) FATAL("thread must be present");
  return result;
}

Thread* Thread::current_or_null() {
  return current_thread_;
}

void Thread::set_current(Thread* thread) {
  if (thread == null && prepared_condition_wait_timer_ == null) {
    // A task the VM did not create leaves its ExternalThreadScope. Without a
    // Thread it cannot have waited before the scope, so the timed-wait
    // resources it has were allocated in the scope: release them, so that
    // they are not lost when the task is deleted.
    condition_wait_timer_.dispose();
  }
  current_thread_ = thread;
}

void OS::set_up() {
  Thread::ensure_system_thread();
  set_up_mutexes();
  // This will normally return 100 or 300.  Perhaps later, more
  // CPU revisions will appear.
  cpu_revision_ = efuse_hal_chip_revision();
#if defined(CONFIG_IDF_TARGET_ESP32)
  const char* chip_name = "ESP32";
#elif defined(CONFIG_IDF_TARGET_ESP32C3)
  const char* chip_name = "ESP32C3";
#elif defined(CONFIG_IDF_TARGET_ESP32C6)
  const char* chip_name = "ESP32C6";
#elif defined(CONFIG_IDF_TARGET_ESP32P4)
  const char* chip_name = "ESP32P4";
#elif defined(CONFIG_IDF_TARGET_ESP32S2)
  const char* chip_name = "ESP32S2";
#elif defined(CONFIG_IDF_TARGET_ESP32S3)
  const char* chip_name = "ESP32S3";
#else
  #error "Unknown target"
#endif
  printf("[toit] INFO: running on %s - revision %d.%d\n", chip_name, cpu_revision_ / 100, cpu_revision_ % 100);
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
bool OS::prepare_timed_wait() { return condition_wait_resources()->initialize(condition_wait_timeout); }
void OS::signal(ConditionVariable* condition) { condition->signal(); }
void OS::signal_all(ConditionVariable* condition) { condition->signal_all(); }
void OS::dispose(ConditionVariable* condition) { delete condition; }

#ifdef CONFIG_TOIT_SYSTEM_HEAP_RESERVE
static const uword SYSTEM_HEAP_RESERVE = CONFIG_TOIT_SYSTEM_HEAP_RESERVE;
#else
static const uword SYSTEM_HEAP_RESERVE = 8 * KB;
#endif

// Whether the system process could still get a page for its heap.
static bool has_free_heap_page(int caps) {
  // The heap can't use the lowest part of the memory. Hold the pages from there, so
  // that the allocator returns others. They are linked with each other.
  void* unusable = null;
  void* page = null;
  while (true) {
    page = heap_caps_aligned_alloc(TOIT_PAGE_SIZE, TOIT_PAGE_SIZE, caps);
    if (page == null || GcMetadata::in_metadata_range(page)) break;
    *reinterpret_cast<void**>(page) = unusable;
    unusable = page;
  }
  while (unusable != null) {
    void* next = *reinterpret_cast<void**>(unusable);
    heap_caps_free(unusable);
    unusable = next;
  }
  if (page == null) return false;
  heap_caps_free(page);
  return true;
}

void* OS::allocate_pages(uword size, bool use_reserve) {
  size = Utils::round_up(size, TOIT_PAGE_SIZE);
  // Native code (WiFi, lwIP, Bluetooth) allocates internal memory on demand
  // and its allocation failures don't make the Toit heap collect garbage.
  // Refusing the page makes the caller collect garbage and retry, so the
  // heap does not grow into the memory native code needs. The system process
  // may use the reserve when the alternative is to restart the device.
  if (!use_reserve && SYSTEM_HEAP_RESERVE != 0 && !use_spiram_for_heap()) {
    uword free = heap_caps_get_free_size(toit_heap_caps_flags_for_heap());
    if (free < size + SYSTEM_HEAP_RESERVE) return null;
  }
  HeapTagScope scope(ITERATE_CUSTOM_TAGS + TOIT_HEAP_MALLOC_TAG);
  int caps = toit_heap_caps_flags_for_heap();
  void* allocation = heap_caps_aligned_alloc(TOIT_PAGE_SIZE, size, caps);
  if (allocation != null && !use_reserve && SYSTEM_HEAP_RESERVE != 0 && !use_spiram_for_heap()) {
    // The heap only grows by whole pages, but the last free bytes are often
    // only fragments. Make sure that there is still a page for the system process.
    // If the heap can't use the allocation, then the caller tries again anyway.
    if (GcMetadata::in_metadata_range(allocation) && !has_free_heap_page(caps)) {
      heap_caps_free(allocation);
      return null;
    }
  }
  return allocation;
}

void OS::free_pages(void* address, uword size) {
  heap_caps_free(address);
}

void* OS::grab_virtual_memory(void* address, uword size) {
  // On ESP32 this is only used for allocating the heap metadata.  We put this
  // in the same space as the heap itself.
  return heap_caps_malloc(size, toit_heap_caps_flags_for_metadata());
}

void OS::ungrab_virtual_memory(void* address, uword size) {
  free(address);
}

bool OS::use_virtual_memory(void* address, uword size) {
  return true;
}

void OS::unuse_virtual_memory(void* address, uword size) {}

OS::HeapMemoryRange OS::get_heap_memory_range() {
  multi_heap_info_t info{};

  int caps = EXTERNAL_CAPS;
  heap_caps_get_info(&info, caps);

  bool use_spiram = info.lowest_address != null;

#if !defined(CONFIG_CMPCT_MALLOC_HEAP)
  printf("[toit] WARN: not using cmpctmalloc - memory is not used efficiently\n");
#if defined(CONFIG_SPIRAM)
  printf("[toit] INFO: not using cmpctmalloc - cannot detect any SPIRAM\n");
#endif
#endif

#ifdef CONFIG_TOIT_SPIRAM_HEAP
  if (use_spiram) {
#if defined(CONFIG_IDF_TARGET_ESP32) && !defined(CONFIG_SPIRAM_CACHE_WORKAROUND)
    int cpu_revision = efuse_hal_chip_revision();
    if (cpu_revision < 300) {
      printf("[toit] INFO: SPIRAM detected, but CPU revision is only %d.%d\n", cpu_revision / 100, cpu_revision % 100);
      printf("[toit] INFO: no SPIRAM cache workaround configured\n");
      printf("[toit] INFO: not using SPIRAM\n");
      use_spiram = false;
    }
#endif
  }
#else  // ndef CONFIG_TOIT_SPIRAM_HEAP.
  if (use_spiram) {
    printf("[toit] INFO: SPIRAM detected, but Toit is not configured to use it\n");
    use_spiram = false;
  }
#endif
  if (use_spiram) {
    use_spiram_for_metadata_ = true;
    use_spiram_for_heap_ = true;
    printf("[toit] INFO: using SPIRAM for heap metadata and heap\n");
  }

  caps = toit_heap_caps_flags_for_heap();
  heap_caps_get_info(&info, caps);

  // Older esp-idfs or mallocs other than cmpctmalloc won't set the
  // lowest_address and highest_address fields.
  if (info.lowest_address != null) {
    HeapMemoryRange range;
    range.address = info.lowest_address;
    range.size = reinterpret_cast<uword>(info.highest_address) - reinterpret_cast<uword>(info.lowest_address);
    return range;
  }

  // In this case use hard coded ranges for internal RAM, covering the
  // chip's main DRAM region. The GC's ONLY_FOR_MALLOC adjustment trims
  // the low part of the range that's used for C allocations only.
  HeapMemoryRange range;
  range.address = reinterpret_cast<void*>(SOC_DRAM_LOW);
#ifdef CONFIG_IDF_TARGET_ESP32P4
  // The top CONFIG_CACHE_L2_CACHE_SIZE bytes of HP L2MEM are
  // used by the L2 cache and not available as heap.
  range.size = SOC_DRAM_HIGH - CONFIG_CACHE_L2_CACHE_SIZE - SOC_DRAM_LOW;
#else
  range.size = SOC_DRAM_HIGH - SOC_DRAM_LOW;
#endif
  return range;
}

void OS::tear_down() {
  // Shutting down quickly is very important on the ESP32, so we
  // simply avoid freeing memory and resources here.
}

const char* OS::get_platform() {
  return "FreeRTOS";
}

const char* OS::get_architecture() {
#if defined(CONFIG_IDF_TARGET_ESP32)
  return "esp32";
#elif defined(CONFIG_IDF_TARGET_ESP32C3)
  return "esp32c3";
#elif defined(CONFIG_IDF_TARGET_ESP32C6)
  return "esp32c6";
#elif defined(CONFIG_IDF_TARGET_ESP32P4)
  return "esp32p4";
#elif defined(CONFIG_IDF_TARGET_ESP32S2)
  return "esp32s2";
#elif defined(CONFIG_IDF_TARGET_ESP32S3)
  return "esp32s3";
#else
  #error "Unknown architecture"
#endif
}

int OS::read_entire_file(char* name, uint8** buffer) {
  return -1;
}

void OS::out_of_memory(const char* reason) {
  RtcMemory::on_out_of_memory();

  // The heap fragmentation dumper code has been temporarily disabled.
  // See https://github.com/toitware/toit/issues/3153.
  if (true) {
    panic_put_string(reason);
    panic_put_string("; restarting to attempt to recover.\n");

    // We use deep sleep here to preserve the RTC memory that contains our
    // bookkeeping data for out-of-memory situations. Using esp_restart()
    // might clear the RTC memory.
    esp_sleep_enable_timer_wakeup(100000);  // 100 ms.
    RtcMemory::on_deep_sleep_start();
    esp_deep_sleep_start();
  }

#ifdef TOIT_CMPCTMALLOC

  panic_put_string(reason);
  panic_put_string("; dumping flash partition and restarting to attempt to recover.\n");
  // Write to core dump flash partition.

  int num_tasks = uxTaskGetNumberOfTasks();
  TaskStatus_t tasks[num_tasks];
  num_tasks = uxTaskGetSystemState(tasks, num_tasks, null);

  for (int i = 0; i < num_tasks; i++) {
    if (tasks[i].xHandle != xTaskGetCurrentTaskHandle() && strncmp(tasks[i].pcTaskName, "IDLE", 4) != 0) {
      vTaskSuspend(tasks[i].xHandle);
    }
  }

  dump_heap_fragmentation(&panic_put_char);

  for (int i = 0; i < num_tasks; i++) {
    if (tasks[i].xHandle != xTaskGetCurrentTaskHandle() && strncmp(tasks[i].pcTaskName, "IDLE", 4) != 0) {
      vTaskResume(tasks[i].xHandle);
    }
  }

#endif // def TOIT_CMPCTMALLOC

  // TODO(kasper): This should probably be avoided because it clears RTC memory.
  esp_restart();
}

#ifdef TOIT_CMPCTMALLOC

void OS::set_heap_tag(word tag) {
  heap_caps_set_option(MALLOC_OPTION_THREAD_TAG, reinterpret_cast<void*>(tag));
}

word OS::get_heap_tag() {
  return reinterpret_cast<word>(heap_caps_get_option(MALLOC_OPTION_THREAD_TAG));
}

class HeapSummaryPage {
  uword MASK_ = ~(TOIT_PAGE_SIZE - 1);
 public:

  HeapSummaryPage() {
    set_address(null);
  }

  bool unused() {
    return address_ == 0;
  }

  bool matches(void* a) {
    uword address = reinterpret_cast<uword>(a);
    return (address & MASK_) == address_;
  }

  void set_address(void* a) {
    address_ = (reinterpret_cast<uword>(a) & MASK_);
    memset(void_cast(sizes_), 0, sizeof sizes_);
    memset(void_cast(counts_), 0, sizeof counts_);
    users_ = 0;
    largest_free_ = 0;
    owning_pid_ = -1;
  }

  int register_user(uword tag, uword size) {
    uint16 saturated_size = Utils::min(size, 0xffffu);
    int type = compute_allocation_type(tag);
    users_ |= 1 << type;
    sizes_[type] += saturated_size;
    counts_[type]++;
    if (type == FREE_MALLOC_TAG) {
      largest_free_ = Utils::max(largest_free_, saturated_size);
    }
    return type;
  }

  void print() {
    if (address_ == 0) return;
    printf("  ┌────────────┬─────────────────────────────────────────────┐\n");
    printf("  │ Page:      │   Largest free = %-5d                      │\n",
        largest_free_);
    printf("  │ %p ├───────────┬─────────┬───────────────────────┤\n",
        reinterpret_cast<void*>(address_));
    printf("  │            │   Bytes   │  Count  │  Type                 │\n");
    printf("  │            ├───────────┼─────────┼───────────────────────┤\n");
    for (int i = 0; i < NUMBER_OF_MALLOC_TAGS; i++) {
      if (users_ & (1 << i)) {
        printf("  │            │ %7d   │ %6d  │  %-20s │\n",
             sizes_[i], counts_[i], HeapSummaryPage::name_of_type(i));
      }
    }
    printf("  └────────────┴───────────┴─────────┴───────────────────────┘\n");
  }

  static const char* name_of_type(int tag) {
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
    }
    return "unknown";
  }

  void set_owning_pid(int pid) { owning_pid_ = pid; }

 private:
  uword address_;
  // In order to increase the chances of being able to make a report
  // on a memory-limited ESP32 we use uint16 here, with a little risk
  // of overflow.
  uint16 users_;
  uint16 sizes_[NUMBER_OF_MALLOC_TAGS];
  uint16 counts_[NUMBER_OF_MALLOC_TAGS];
  uint16 largest_free_;
  uint16 largest_allocation_;
  int owning_pid_;
};

class HeapSummaryCollector {
 public:
  HeapSummaryCollector(word max_pages, Process* current_process)
      : current_pid_(current_process == null ? -1 : current_process->id())
      , max_pages_(max_pages) {
    if (max_pages > 0) {
      pages_ = _new HeapSummaryPage[max_pages];
      out_of_memory_ = (pages_ == null);
    }
    memset(void_cast(sizes_), 0, sizeof sizes_);
    memset(void_cast(counts_), 0, sizeof counts_);
    memset(void_cast(toit_memory_), 0, sizeof toit_memory_);
    memset(void_cast(owners_used_), 0, sizeof owners_used_);
  }

  word allocation_requirement() {
    return max_pages_ * sizeof(HeapSummaryPage);
  }

  bool out_of_memory() const { return out_of_memory_; }

  ~HeapSummaryCollector() {
    delete[] pages_;
  }

  void register_allocation(void* t, void* address, uword size) {
    uword tag = reinterpret_cast<uword>(t);
    if (!current_page_ || !current_page_->matches(address)) {
      current_page_ = null;
      for (int i = 0; i < max_pages_; i++) {
        if (pages_[i].matches(address)) {
          current_page_ = &pages_[i];
          break;
        }
        bool unused = pages_[i].unused();
        if (unused || i == max_pages_ - 1) {
          current_page_ = &pages_[i];
          if (!unused) dropped_pages_++;
          current_page_->set_address(address);
          break;
        }
      }
    }
    int type = current_page_
        ? current_page_->register_user(tag, size)
        : compute_allocation_type(tag);
    sizes_[type] += size;
    counts_[type]++;
  }

  // Attributes the Toit heap pages to their processes. The walk holds the
  // scheduler lock. The report keeps copies of what it prints about the
  // processes: a process may be deleted as soon as the lock is released.
  void identify_processes() {
    VM::current()->scheduler()->iterate_process_chunks(this, chunk_callback);
  }

  static void chunk_callback(void* context, const Scheduler::ProcessChunkOwner* owner, uword address, uword size) {
    reinterpret_cast<HeapSummaryCollector*>(context)->chunk_callback(owner, address, size);
  }

  void chunk_callback(const Scheduler::ProcessChunkOwner* owner, uword address, uword size) {
    for (int i = 0; i < MAX_PROCESSES; i++) {
      if (!owners_used_[i] || owners_[i].pid == owner->pid) {
        toit_memory_[i] += size;
        owners_[i] = *owner;
        owners_used_[i] = true;
        break;
      }
    }
    while (size >= TOIT_PAGE_SIZE) {
      for (int i = 0; i < max_pages_; i++) {
        if (pages_[i].matches(reinterpret_cast<void*>(address))) {
          pages_[i].set_owning_pid(owner->pid);
        }
      }
      size -= TOIT_PAGE_SIZE;
      address += TOIT_PAGE_SIZE;
    }
  }

  void print(const char* marker) {
    if (marker && strlen(marker) > 0) {
      printf("Heap report @ %s:\n", marker);
    } else {
      printf("Heap report:\n");
    }
    printf("  ┌───────────┬──────────┬─────────────────────────────────────────────────────┐\n");
    printf("  │   Bytes   │  Count   │  Type                                               │\n");
    printf("  ├───────────┼──────────┼─────────────────────────────────────────────────────┤\n");

    word size = 0;
    word count = 0;
    uword metadata_location, metadata_size;
    GcMetadata::get_metadata_extent(&metadata_location, &metadata_size);
    for (int i = 0; i < NUMBER_OF_MALLOC_TAGS; i++) {
      // Leave out free space and allocation types with no allocations.
      if (i == FREE_MALLOC_TAG || sizes_[i] == 0) continue;
      auto this_size = sizes_[i];
      if (i == TOIT_HEAP_MALLOC_TAG) {
        this_size -= TOIT_PAGE_SIZE + metadata_size;
      }
      printf("  │ %7d   │ %6d   │  %-50s │\n",
          this_size, counts_[i], HeapSummaryPage::name_of_type(i));
      size += sizes_[i];
      // The reported overhead isn't really separate allocations, so
      // don't count them as such.
      if (i != HEAP_OVERHEAD_MALLOC_TAG) {
        count += counts_[i];
      }
      if (i == TOIT_HEAP_MALLOC_TAG) {
        for (int j = 0; j < MAX_PROCESSES; j++) {
          if (owners_used_[j]) {
            const uint8* uuid = owners_[j].program_id;
            char uuid_buffer[37];
            bool is_system = owners_[j].is_boot_process;
            bool is_current = current_pid_ == owners_[j].pid;
            sprintf(uuid_buffer, "%08x-%04x-%04x-%04x-%04x%08x",
                static_cast<int>(Utils::read_unaligned_uint32_be(uuid)),
                static_cast<int>(Utils::read_unaligned_uint16_be(uuid + 4)),
                static_cast<int>(Utils::read_unaligned_uint16_be(uuid + 6)),
                static_cast<int>(Utils::read_unaligned_uint16_be(uuid + 8)),
                static_cast<int>(Utils::read_unaligned_uint16_be(uuid + 10)),
                static_cast<int>(Utils::read_unaligned_uint32_be(uuid + 12)));
            printf("  │   %7d │   %6d │    %s%4d %s │\n",
                static_cast<int>(toit_memory_[j]),
                static_cast<int>(toit_memory_[j] / TOIT_PAGE_SIZE),
                is_system ? "system " : is_current ? "current" : "other  ",
                owners_[j].pid,
                uuid_buffer);
          }
        }
        printf("  │ %7d   │      1   │  heap metadata                                      │\n"
               "  │ %7d   │      1   │  spare new-space                                    │\n",
               static_cast<int>(metadata_size),
               TOIT_PAGE_SIZE);
      }
    }

    multi_heap_info_t info;
    int caps = OS::toit_heap_caps_flags_for_heap();
    heap_caps_get_info(&info, caps);
    word capacity_bytes = info.total_allocated_bytes + info.total_free_bytes;
    word used_bytes = size * 100 / capacity_bytes;
    printf("  └───────────┴──────────┴─────────────────────────────────────────────────────┘\n");
    printf("  Total: %d bytes in %d allocations (%d%%), largest free %dk, total free %dk\n",
        static_cast<int>(size),
        static_cast<int>(count),
        static_cast<int>(used_bytes),
        static_cast<int>(info.largest_free_block >> 10),
        static_cast<int>(info.total_free_bytes >> 10));

    word page_count = 0;
    for (word i = 0; i < max_pages_; i++) {
      if (!pages_[i].unused()) page_count++;
    }
    if (page_count == 0) return;

    for (word i = 0; i < max_pages_; i++) {
      pages_[i].print();
    }
    if (dropped_pages_ > 0) {
      printf("\n  %d unreported pages, hit limit of %d.\n", dropped_pages_, max_pages_);
    }
  }

 private:
  static const int MAX_PROCESSES = 10;
  HeapSummaryPage* pages_ = null;
  HeapSummaryPage* current_page_ = null;
  uword sizes_[NUMBER_OF_MALLOC_TAGS];
  uword counts_[NUMBER_OF_MALLOC_TAGS];
  uword toit_memory_[MAX_PROCESSES];
  Scheduler::ProcessChunkOwner owners_[MAX_PROCESSES];
  bool owners_used_[MAX_PROCESSES];
  const int current_pid_;
  const word max_pages_;
  word dropped_pages_ = 0;
  bool out_of_memory_ = false;
};

bool register_allocation(void* self, void* tag, void* address, uword size) {
  auto collector = reinterpret_cast<HeapSummaryCollector*>(self);
  collector->register_allocation(tag, address, size);
  return false;
}

void OS::heap_summary_report(int max_pages, const char* marker, Process* process) {
  HeapSummaryCollector collector(max_pages, process);
  if (collector.out_of_memory()) {
    printf("Not enough memory for a heap report (%d bytes)\n", static_cast<int>(collector.allocation_requirement()));
    return;
  }
  int flags = ITERATE_ALL_ALLOCATIONS | ITERATE_UNALLOCATED;
  int caps = OS::toit_heap_caps_flags_for_heap();
  heap_caps_iterate_tagged_memory_areas(&collector, null, &register_allocation, flags, caps);
  collector.identify_processes();
  collector.print(marker);
}

#else // def TOIT_CMPCTMALLOC

void OS::set_heap_tag(word tag) {}
word OS::get_heap_tag() { return 0; }
void OS::heap_summary_report(int max_pages, const char* marker, Process* process) {}

#endif // def TOIT_CMPCTMALLOC

char* OS::getenv(const char* variable) {
  // Unimplemented on purpose.
  // We currently prefer not to expose environment variables on embedded devices.
  // There is no technical reason for it, so if circumstances change, one can
  // just add a call to `::getenv`.
  UNIMPLEMENTED();
}

bool OS::setenv(const char* variable, const char* value) {
  // Unimplemented on purpose.
  UNIMPLEMENTED();
}

bool OS::unsetenv(const char* variable) {
  // Unimplemented on purpose.
  UNIMPLEMENTED();
}

bool OS::set_real_time(struct timespec* time) {
  if (clock_settime(CLOCK_REALTIME, time) == 0) return true;
  struct timeval timeofday{};
  TIMESPEC_TO_TIMEVAL(&timeofday, time);
  return settimeofday(&timeofday, NULL) == 0;
}

}

#endif // TOIT_ESP32
