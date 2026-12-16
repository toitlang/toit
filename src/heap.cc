// Copyright (C) 2023 Toitware ApS.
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

#include "heap.h"

#include "flags.h"
#include "heap_report.h"
#include "heap_roots.h"
#include "interpreter.h"
#include "objects_inline.h"
#include "os.h"
#include "primitive.h"
#include "printing.h"
#include "process.h"
#include "scheduler.h"
#include "utils.h"
#include "vm.h"

#ifdef TOIT_ESP32
#include "esp_heap_caps.h"
#include <sdkconfig.h>
#endif
#if defined(TOIT_ESP32) && defined(TOIT_GC_DEVICE_STATS)
#include <esp_cpu.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>
#endif

namespace toit {

#if defined(TOIT_ESP32) && defined(TOIT_GC_DEVICE_STATS)
// EXPERIMENTAL measurement (Kconfig TOIT_GC_DEVICE_STATS, default off;
// verified/gc/DEVICE-GEN.md): every collection of every heap, timed in CPU
// cycles around TwoSpaceHeap::collect in ObjectHeap::gc, by kind; one
// "GCDEV" line per heap that collected, when it dies.
enum {
  DEVICE_GC_SCAVENGE,      // C++: a scavenge alone.
  DEVICE_GC_MARK_SWEEP,    // C++: a scavenge and an old-space mark-sweep.
  DEVICE_GC_MARK_COMPACT,  // C++: a scavenge and an old-space mark-compact.
  DEVICE_GC_MINOR,         // Proved: a minor collection.
  DEVICE_GC_COMPACT,       // Proved: a full compacting collection.
  DEVICE_GC_SWEEP,         // Proved: a full sweeping collection.
  DEVICE_GC_EVACUATE,      // Proved: a full evacuating collection.
  DEVICE_GC_SKIPPED,       // Proved: a collection that was skipped.
};

// The phases of the running collection, per core (the cycle counter is per
// core; a heap's collections hold its mutex, two heaps may collect at once
// on the two cores of a classic ESP32).
struct DevicePhases {
  uint32 last;
  uword current;
  uint32 cycles[DEVICE_PH_N];
};
static DevicePhases device_phases[portNUM_PROCESSORS];

extern "C" void toit_gc_tick(uword phase) {
  DevicePhases* p = &device_phases[xPortGetCoreID()];
  uint32 now = static_cast<uint32>(esp_cpu_get_cycle_count());
  p->cycles[p->current] += now - p->last;
  p->last = now;
  p->current = phase < DEVICE_PH_N ? phase : static_cast<uword>(DEVICE_PH_POST);
}

static void device_phases_start() {
  DevicePhases* p = &device_phases[xPortGetCoreID()];
  memset(p->cycles, 0, sizeof(p->cycles));
  p->current = DEVICE_PH_PRE;
  p->last = static_cast<uint32>(esp_cpu_get_cycle_count());
}

// The slot of a kind's phase sums: the C++ collector's kinds 0-2, the
// proved collector's minor, compacting, sweeping, evacuating collections
// 0-3; -1: a skipped collection.
static int device_gc_slot(int kind) {
  if (kind <= DEVICE_GC_MARK_COMPACT) return kind;
  if (kind == DEVICE_GC_SKIPPED) return -1;
  return kind - DEVICE_GC_MINOR;
}

void ObjectHeap::device_gc_note(int kind, uint32 cycles, uword size_before, uword free_before, uword largest_before) {
  if (kind < 0 || kind >= DEVICE_GC_KINDS) kind = DEVICE_GC_SKIPPED;
  {
    // The phases (closed here: the rest of the collection is POST).
    toit_gc_tick(DEVICE_PH_POST);
    DevicePhases* p = &device_phases[xPortGetCoreID()];
    p->cycles[DEVICE_PH_POST] += static_cast<uint32>(esp_cpu_get_cycle_count()) - p->last;
    int slot = device_gc_slot(kind);
    if (slot >= 0) {
      for (int i = 0; i < DEVICE_PH_COUNT; i++) device_ph_sum_[slot][i] += p->cycles[i] >> 4;
      uword used = two_space_heap_.used();
      if (cycles > device_gc_max_[kind]) {
        memcpy(device_ph_max_[slot], p->cycles, sizeof(p->cycles));
        device_ph_max_used_[slot] = static_cast<uint32>(used);
      }
      if (kind != DEVICE_GC_MINOR && kind != DEVICE_GC_SCAVENGE) {
        int bin = Utils::min<int>(static_cast<int>(used >> 14), DEVICE_GC_BINS - 1);
        device_bin_n_[slot][bin]++;
        device_bin_sum_[slot][bin] += cycles >> 4;
        if (cycles > device_bin_max_[slot][bin]) device_bin_max_[slot][bin] = cycles;
      }
#ifdef TOIT_SANDBOX_COPYING_HEAP
      if (kind == DEVICE_GC_MINOR) {
        for (int i = 0; i < 6; i++) device_minor_info_[i] += two_space_heap_.device_gc_info_[i];
        if (cycles > device_gc_max_[kind]) memcpy(device_minor_max_info_, two_space_heap_.device_gc_info_, sizeof(device_minor_max_info_));
      }
#endif
    }
  }
  device_gc_n_[kind]++;
  device_gc_cycles_[kind] += cycles;
  if (cycles > device_gc_max_[kind]) device_gc_max_[kind] = cycles;
  device_gc_peak_size_ = Utils::max(device_gc_peak_size_, Utils::max(size_before, two_space_heap_.size()));
  device_gc_min_free_ = Utils::min(device_gc_min_free_, free_before);
  device_gc_min_largest_ = Utils::min(device_gc_min_largest_, largest_before);
#ifdef TOIT_SANDBOX_COPYING_HEAP
  device_gc_tables_max_ = Utils::max(device_gc_tables_max_, two_space_heap_.device_gc_table_bytes());
#endif
}

void ObjectHeap::device_gc_print() {
  unsigned total = 0;
  for (int i = 0; i < DEVICE_GC_KINDS; i++) total += device_gc_n_[i];
  if (total == 0 || owner_ == null) return;
  static const char* const classes[3] = { "system", "trusted", "untrusted" };
  int kind = owner_->policy()->kind();
  unsigned local_min = static_cast<unsigned>(device_gc_min_largest_);
  // Kilocycles (240 MHz: 1 kcyc = 4.17 us).
  printf("GCDEV pid=%d cls=%s life_ms=%u peak=%u min_free_gc=%u min_largest_gc=%u free_now=%u"
         " n=%u,%u,%u,%u,%u,%u,%u,%u"
         " kcyc=%u,%u,%u,%u,%u,%u,%u,%u"
         " maxkcyc=%u,%u,%u,%u,%u,%u,%u,%u migrated=%u tables=%u stack_free=%u\n",
         owner_->id(), (kind >= 0 && kind <= 2) ? classes[kind] : "?",
         static_cast<unsigned>((OS::get_monotonic_time() - device_gc_born_us_) / 1000),
         static_cast<unsigned>(Utils::max(device_gc_peak_size_, two_space_heap_.size())),
         static_cast<unsigned>(device_gc_min_free_), local_min,
         static_cast<unsigned>(heap_caps_get_free_size(MALLOC_CAP_8BIT)),
         device_gc_n_[0], device_gc_n_[1], device_gc_n_[2], device_gc_n_[3],
         device_gc_n_[4], device_gc_n_[5], device_gc_n_[6], device_gc_n_[7],
         static_cast<unsigned>(device_gc_cycles_[0] / 1000), static_cast<unsigned>(device_gc_cycles_[1] / 1000),
         static_cast<unsigned>(device_gc_cycles_[2] / 1000), static_cast<unsigned>(device_gc_cycles_[3] / 1000),
         static_cast<unsigned>(device_gc_cycles_[4] / 1000), static_cast<unsigned>(device_gc_cycles_[5] / 1000),
         static_cast<unsigned>(device_gc_cycles_[6] / 1000), static_cast<unsigned>(device_gc_cycles_[7] / 1000),
         device_gc_max_[0] / 1000, device_gc_max_[1] / 1000, device_gc_max_[2] / 1000, device_gc_max_[3] / 1000,
         device_gc_max_[4] / 1000, device_gc_max_[5] / 1000, device_gc_max_[6] / 1000, device_gc_max_[7] / 1000,
         device_gc_migrated_, static_cast<unsigned>(device_gc_tables_max_),
         // The least free stack (bytes) the printing thread ever had (a scheduler
         // thread: the collections of its heaps ran there).
         static_cast<unsigned>(uxTaskGetStackHighWaterMark(null)));
  device_gc_phases_print();
  fflush(stdout);
}

// One "GCPH" line per slot that ran: the phases' kilocycles summed, then
// the longest collection's phases in kilocycles and the heap's used bytes
// after it; one "GCBIN" line per slot of full collections: per 16 KB bin
// of used bytes after the collection, count/kilocycles/longest kilocycles;
// one "GCMINOR" line: the sums of young pages, old pages, survivor bytes,
// roots, gathered slots (always 0: the aging slot buffer that counted them
// was removed), pages kept, then the longest minor collection's.
void ObjectHeap::device_gc_phases_print() {
  static const char* const cxx[3] = { "scavenge", "marksweep", "markcompact" };
  static const char* const proved[4] = { "minor", "compact", "sweep", "evacuate" };
  bool copying = false;
#ifdef TOIT_SANDBOX_COPYING_HEAP
  copying = two_space_heap_.is_copying();
#endif
  for (int slot = 0; slot < DEVICE_GC_SLOTS; slot++) {
    int kind = copying ? slot + DEVICE_GC_MINOR : slot;
    if (!copying && slot == 3) continue;
    if (device_gc_n_[kind] == 0) continue;
    const char* name = copying ? proved[slot] : cxx[slot];
    printf("GCPH pid=%d kind=%s n=%u sum=", owner_->id(), name, device_gc_n_[kind]);
    for (int i = 0; i < DEVICE_PH_COUNT; i++) {
      printf("%s%u", i == 0 ? "" : ",", static_cast<unsigned>((static_cast<uint64>(device_ph_sum_[slot][i]) << 4) / 1000));
    }
    printf(" max=");
    for (int i = 0; i < DEVICE_PH_COUNT; i++) {
      printf("%s%u", i == 0 ? "" : ",", static_cast<unsigned>(device_ph_max_[slot][i] / 1000));
    }
    printf(" maxused=%u\n", static_cast<unsigned>(device_ph_max_used_[slot]));
    bool any = false;
    for (int b = 0; b < DEVICE_GC_BINS; b++) any = any || device_bin_n_[slot][b] != 0;
    if (any) {
      printf("GCBIN pid=%d kind=%s", owner_->id(), name);
      for (int b = 0; b < DEVICE_GC_BINS; b++) {
        if (device_bin_n_[slot][b] == 0) continue;
        printf(" %d:%u/%u/%u", b * 16, device_bin_n_[slot][b],
               static_cast<unsigned>((static_cast<uint64>(device_bin_sum_[slot][b]) << 4) / 1000),
               static_cast<unsigned>(device_bin_max_[slot][b] / 1000));
      }
      printf("\n");
    }
  }
  if (copying && device_gc_n_[DEVICE_GC_MINOR] != 0) {
    printf("GCMINOR pid=%d sum=%u,%u,%u,%u,%u,%u max=%u,%u,%u,%u,%u,%u\n", owner_->id(),
           static_cast<unsigned>(device_minor_info_[0]), static_cast<unsigned>(device_minor_info_[1]),
           static_cast<unsigned>(device_minor_info_[2]), static_cast<unsigned>(device_minor_info_[3]),
           static_cast<unsigned>(device_minor_info_[4]), static_cast<unsigned>(device_minor_info_[5]),
           static_cast<unsigned>(device_minor_max_info_[0]), static_cast<unsigned>(device_minor_max_info_[1]),
           static_cast<unsigned>(device_minor_max_info_[2]), static_cast<unsigned>(device_minor_max_info_[3]),
           static_cast<unsigned>(device_minor_max_info_[4]), static_cast<unsigned>(device_minor_max_info_[5]));
  }
}
#endif

#if defined(TOIT_ESP32) && CONFIG_TOIT_HEARTBEAT_S > 0
// Diagnostic (with the heartbeat, src/scheduler.cc): the collections of the
// generational collector in the heaps of untrusted processes, by kind, and
// their time (ObjectHeap::gc).
static std::atomic<uint32> heartbeat_scavenges{0};
static std::atomic<uint32> heartbeat_full_gcs{0};
static std::atomic<uint32> heartbeat_gc_max_us{0};
static std::atomic<uint32> heartbeat_gc_sum_us{0};

void ObjectHeap::heartbeat_gc_counters(uint32* scavenges, uint32* full, uint32* max_us, uint32* sum_us) {
  *scavenges = heartbeat_scavenges.load(std::memory_order_relaxed);
  *full = heartbeat_full_gcs.load(std::memory_order_relaxed);
  *max_us = heartbeat_gc_max_us.load(std::memory_order_relaxed);
  *sum_us = heartbeat_gc_sum_us.load(std::memory_order_relaxed);
}

static void heartbeat_note_gc(GcType type, uint32 us) {
  if (type == NEW_SPACE_GC) {
    heartbeat_scavenges.fetch_add(1, std::memory_order_relaxed);
  } else {
    heartbeat_full_gcs.fetch_add(1, std::memory_order_relaxed);
  }
  heartbeat_gc_sum_us.fetch_add(us, std::memory_order_relaxed);
  uint32 old = heartbeat_gc_max_us.load(std::memory_order_relaxed);
  while (us > old && !heartbeat_gc_max_us.compare_exchange_weak(old, us, std::memory_order_relaxed)) {}
}

// Diagnostic (with the heartbeat): every collection of every heap, by the
// class of its process (the policy's kind: the system process, trusted
// containers, sandboxed containers), for either collector (ObjectHeap::gc):
// collections, their time (sum, longest, longest in the heartbeat window,
// those over 5 ms and over 10 ms), the bytes in use and the heap's size
// after the last one, and the largest size after one.
enum {
  HB_CLASS_N, HB_CLASS_SUM_US, HB_CLASS_MAX_US, HB_CLASS_WINDOW_MAX_US, HB_CLASS_OVER_5MS,
  HB_CLASS_OVER_10MS, HB_CLASS_USED_AFTER, HB_CLASS_SIZE_AFTER, HB_CLASS_MAX_SIZE_AFTER, HB_CLASS_FIELDS
};
static std::atomic<uint32> heartbeat_class[3][HB_CLASS_FIELDS];

static void heartbeat_class_max(std::atomic<uint32>* cell, uint32 value) {
  uint32 old = cell->load(std::memory_order_relaxed);
  while (value > old && !cell->compare_exchange_weak(old, value, std::memory_order_relaxed)) {}
}

static void heartbeat_note_class(int kind, uint32 us, uword used_after, uword size_after) {
  if (kind < 0 || kind > 2) return;
  std::atomic<uint32>* c = heartbeat_class[kind];
  c[HB_CLASS_N].fetch_add(1, std::memory_order_relaxed);
  c[HB_CLASS_SUM_US].fetch_add(us, std::memory_order_relaxed);
  heartbeat_class_max(&c[HB_CLASS_MAX_US], us);
  heartbeat_class_max(&c[HB_CLASS_WINDOW_MAX_US], us);
  if (us > 5000) c[HB_CLASS_OVER_5MS].fetch_add(1, std::memory_order_relaxed);
  if (us > 10000) c[HB_CLASS_OVER_10MS].fetch_add(1, std::memory_order_relaxed);
  c[HB_CLASS_USED_AFTER].store(static_cast<uint32>(used_after), std::memory_order_relaxed);
  c[HB_CLASS_SIZE_AFTER].store(static_cast<uint32>(size_after), std::memory_order_relaxed);
  heartbeat_class_max(&c[HB_CLASS_MAX_SIZE_AFTER], static_cast<uint32>(size_after));
}

void ObjectHeap::heartbeat_print_classes() {
  static const char* const names[3] = { "system", "trusted", "untrusted" };
  for (int i = 0; i < 3; i++) {
    std::atomic<uint32>* c = heartbeat_class[i];
    auto get = [&](int field) { return static_cast<unsigned>(c[field].load(std::memory_order_relaxed)); };
    unsigned window_max = static_cast<unsigned>(c[HB_CLASS_WINDOW_MAX_US].exchange(0, std::memory_order_relaxed));
    printf("[gc-class] %s n=%u sum_ms=%u max_us=%u window_max_us=%u over5ms=%u over10ms=%u used=%u size=%u max_size=%u\n",
           names[i], get(HB_CLASS_N), get(HB_CLASS_SUM_US) / 1000, get(HB_CLASS_MAX_US), window_max,
           get(HB_CLASS_OVER_5MS), get(HB_CLASS_OVER_10MS), get(HB_CLASS_USED_AFTER), get(HB_CLASS_SIZE_AFTER),
           get(HB_CLASS_MAX_SIZE_AFTER));
  }
}

#ifdef CONFIG_TOIT_SANDBOX_GC_FOOTPRINT
// Diagnostic (Kconfig TOIT_SANDBOX_GC_FOOTPRINT, with the heartbeat): the
// footprint of the heaps of untrusted processes around their collections,
// for either collector, summed over one heartbeat window (read and reset by
// the heartbeat): bucket 0 the scavenges, bucket 1 every other collection
// (the generational collector's old-space collections, every collection of
// the proved collector). Per bucket: collections, the heap's pages (bytes)
// before, the bytes in use and the pages (bytes) after, the largest heap
// after, the bytes given back (pages before minus pages after, when
// positive) and taken (the other way), and the collections that tried hard
// (the second attempt of a failed allocation, cross-process collections).
static std::atomic<uint32> footprint[2][8];

static void footprint_add(std::atomic<uint32>* cell, uint32 value) {
  cell->fetch_add(value, std::memory_order_relaxed);
}

static void footprint_note_gc(GcType type, bool try_hard, uword size_before, uword used_after, uword size_after) {
  std::atomic<uint32>* b = footprint[type == NEW_SPACE_GC ? 0 : 1];
  footprint_add(&b[0], 1);
  footprint_add(&b[1], static_cast<uint32>(size_before));
  footprint_add(&b[2], static_cast<uint32>(used_after));
  footprint_add(&b[3], static_cast<uint32>(size_after));
  uint32 old = b[4].load(std::memory_order_relaxed);
  uint32 after = static_cast<uint32>(size_after);
  while (after > old && !b[4].compare_exchange_weak(old, after, std::memory_order_relaxed)) {}
  if (size_before > size_after) footprint_add(&b[5], static_cast<uint32>(size_before - size_after));
  if (size_after > size_before) footprint_add(&b[6], static_cast<uint32>(size_after - size_before));
  if (try_hard) footprint_add(&b[7], 1);
}

void ObjectHeap::heartbeat_footprint(uint32 out[2][8]) {
  for (int i = 0; i < 2; i++) {
    for (int j = 0; j < 8; j++) out[i][j] = footprint[i][j].exchange(0, std::memory_order_relaxed);
  }
}
#endif
#endif

Instance* ObjectHeap::allocate_instance(Smi* class_id) {
  word size = program()->allocation_instance_size_for(class_id);
  TypeTag class_tag = program()->class_tag_for(class_id);
  if (size < Instance::HEADER_SIZE) {
    set_last_allocation_result(ALLOCATION_HIT_LIMIT);
    return null;
  }
  uword result_word = allocate_new_space(size);
  if (!result_word) return null;  // Allocation failure.
  // Initialize object.
  Object** fields = reinterpret_cast<Object**>(result_word + Instance::HEADER_SIZE);
  Utils::fill_words<Object*>(fields, Instance::fields_from_size(size), program()->null_object());
  HeapObject* result = HeapObject::from_address(result_word);
  result->_set_header(class_id, class_tag);
  return Instance::cast(result);
}

Array* ObjectHeap::allocate_array(word length, Object* filler) {
  if (length < 0 || length > Array::max_length_in_process()) return null;
  HeapObject* result = allocate_raw(Array::allocation_size(length));
  if (result == null) {
    return null;  // Allocation failure.
  }
  // Initialize object.
  result->_set_header(program_, program_->array_class_id());
  Array::cast(result)->_initialize_no_write_barrier(length, filler);
  return Array::cast(result);
}

ByteArray* ObjectHeap::allocate_internal_byte_array(word length) {
  // Byte array should fit within one heap block.
  if (length < 0 || length > ByteArray::max_internal_size_in_process()) return null;
  ByteArray* result = unvoid_cast<ByteArray*>(allocate_raw(ByteArray::internal_allocation_size(length)));
  if (result == null) return null;  // Allocation failure.
  // Initialize object.
  result->_set_header(program_, program_->byte_array_class_id());
  result->_initialize(length);
  return result;
}

Double* ObjectHeap::allocate_double(double value) {
  HeapObject* result = allocate_raw(Double::allocation_size());
  if (result == null) return null;  // Allocation failure.
  // Initialize object.
  result->_set_header(program_, program_->double_class_id());
  Double::cast(result)->_initialize(value);
  return Double::cast(result);
}

LargeInteger* ObjectHeap::allocate_large_integer(int64 value) {
  HeapObject* result = allocate_raw(LargeInteger::allocation_size());
  if (result == null) return null;  // Allocation failure.
  // Initialize object.
  result->_set_header(program_, program_->large_integer_class_id());
  LargeInteger::cast(result)->_initialize(value);
  return LargeInteger::cast(result);
}

String* ObjectHeap::allocate_internal_string(word length) {
  ASSERT(length >= 0);
  ASSERT(length <= String::max_internal_size_in_process());
  HeapObject* result = allocate_raw(String::internal_allocation_size(length));
  if (result == null) return null;
  // Initialize object.
  Smi* string_id = program()->string_class_id();
  result->_set_header(string_id, program()->class_tag_for(string_id));
  String::cast(result)->_set_length(length);
  String::cast(result)->_raw_set_hash_code(String::NO_HASH_CODE);
  String::MutableBytes bytes(String::cast(result));
  bytes._set_end();
  ASSERT(bytes.length() == length);
  return String::cast(result);
}

bool InitialMemoryManager::can_allocate_task(Program* program) {
  Smi* id = program->task_class_id();
  if (!is_smi(id)) return false;
  word index = Smi::value(id);
  if (index < 0 || index >= program->class_bits.length()) return false;
  int bits = program->class_bits[index];
  if (Program::class_tag_from_class_bits(bits) != TASK_TAG) return false;
  word task_size = Program::instance_size_from_class_bits(bits);
  word stack_size = Stack::allocation_size(Stack::initial_length(program));
  return task_size >= Instance::allocation_size(Task::ID_INDEX + 1) &&
         stack_size + task_size + SENTINEL_SIZE <= TOIT_PAGE_SIZE;
}

bool InitialMemoryManager::allocate() {
  initial_chunk = ObjectMemory::allocate_chunk(null, TOIT_PAGE_SIZE);
  if (!initial_chunk) return false;
  heap_mutex = OS::allocate_mutex(6, "ObjectHeapMutex");
  return heap_mutex != null;
}

InitialMemoryManager::~InitialMemoryManager() {
  if (initial_chunk) {
    ObjectMemory::free_chunk(initial_chunk);
  }
  if (heap_mutex) {
    OS::dispose(heap_mutex);
  }
}

ObjectHeap::ObjectHeap(Program* program, Process* owner, Chunk* initial_chunk, Object** global_variables, Mutex* mutex)
    : program_(program)
    , owner_(owner)
    , two_space_heap_(program, this, initial_chunk)
    , external_memory_(0)
    , total_external_memory_(0)
    , global_variables_(global_variables)
    , mutex_(mutex) {
  if (!initial_chunk) return;
#if defined(TOIT_ESP32) && defined(TOIT_GC_DEVICE_STATS)
  device_gc_born_us_ = OS::get_monotonic_time();
#endif
#ifdef TOIT_SANDBOX_COPYING_HEAP
  // Opt-in (src/sandbox_gc.h): a sandboxed process may use a sandbox collector.
  if (owner != null && sandbox_copying_gc_wanted(owner)) two_space_heap_.enable_copying_gc();
#endif
  task_ = allocate_task();
  ASSERT(task_);  // ProcessGroup::create checked both objects fit on the initial page.
  // Currently the heap is empty and it has one block allocated for objects.
  update_pending_limit();
  limit_ = pending_limit_;
}

static void clean_up_finalizers(FinalizerNodeFifo* list) {
  while (auto finalizer = list->remove_first()) {
    finalizer->heap_dying();
    delete finalizer;
  }
}

ObjectHeap::~ObjectHeap() {
  // If the process is still linked into the ProcessGroup then this is
  // only called with the scheduler lock.  Once the process has been
  // unlinked, this may be called without the scheduler lock.  We don't
  // use the lock of the ObjectHeap itself for this.  Implicitly called
  // from the destructor of the Process.
#if defined(TOIT_ESP32) && defined(TOIT_GC_DEVICE_STATS)
  device_gc_print();
#endif
  free(global_variables_);

  clean_up_finalizers(&registered_callback_finalizers_);
  clean_up_finalizers(&runnable_finalizers_);
  clean_up_finalizers(&registered_vm_finalizers_);

  OS::dispose(mutex_);

  ASSERT(object_notifiers_.is_empty());
}

// Heap space and externally backed objects can together exceed a signed word.
static uword combined_heap_bytes(uword internal, uword external) {
  if (external > UINTPTR_MAX - internal) return UINTPTR_MAX;
  return internal + external;
}

uword ObjectHeap::reserved_heap_bytes() const {
  return combined_heap_bytes(two_space_heap_.size(), external_memory());
}

static word doubled_heap_limit(uword bytes) {
  if (bytes > INTPTR_MAX / 2) return INTPTR_MAX;
  return static_cast<word>(bytes * 2);
}

word ObjectHeap::update_pending_limit() {
  word next = doubled_heap_limit(reserved_heap_bytes());
  if (next < TOIT_PAGE_SIZE) next = TOIT_PAGE_SIZE;
  if (has_max_heap_size()) {
    // Allow twice as much growth when the configured maximum bounds it.
    next = doubled_heap_limit(static_cast<uword>(next));
    if (next > max_heap_size_) next = max_heap_size_;
  }
  pending_limit_ = next;
  return next;
}

word ObjectHeap::max_external_allocation() {
  if (!has_limit() && !has_max_heap_size()) return _UNLIMITED_EXPANSION;
  uword total = reserved_heap_bytes();
  if (limit_ < 0 || total > static_cast<uword>(limit_)) return -1;
  return limit_ - static_cast<word>(total);
}

void ObjectHeap::register_external_allocation(word size) {
  if (size == 0) return;
  // The live and lifetime counts are updated independently.
  ASSERT(size >= 0);
  external_memory_.fetch_add(static_cast<uword>(size));
  total_external_memory_.fetch_add(size, std::memory_order_relaxed);
}

void ObjectHeap::unregister_external_allocation(word size) {
  if (size == 0) return;
  ASSERT(size >= 0);
  uword released = static_cast<uword>(size);
  uword before = external_memory_.fetch_sub(released);
  USE(before);
  ASSERT(before >= released);
}

ByteArray* ObjectHeap::allocate_external_byte_array(word length, uint8* memory, bool dispose, bool clear_content) {
  ByteArray* result = unvoid_cast<ByteArray*>(allocate_raw(ByteArray::external_allocation_size()));
  if (result == null) return null;  // Allocation failure.
  // Initialize object.
  result->_set_header(program_, program_->byte_array_class_id());
  result->_initialize_external_memory(length, memory, clear_content);
  //  We add a specialized finalizer on the result so we can free the external memory.
  if (dispose) {
    if (Flags::allocation) printf("External memory for byte array %p [length = %" PRIdPTR "] setup for finalization.\n", memory, length);
    Process* process = owner();
    ASSERT(process != null);
    if (!add_vm_finalizer(result)) {
      set_last_allocation_result(ALLOCATION_OUT_OF_MEMORY);
      return null;  // Allocation failure.
    }
  }
  return result;
}

String* ObjectHeap::allocate_external_string(word length, uint8* memory, bool dispose) {
  String* result = unvoid_cast<String*>(allocate_raw(String::external_allocation_size()));
  if (result == null) return null;  // Allocation failure.
  // Initialize object.
  result->_set_header(program(), program()->string_class_id());
  result->_set_external_length(length);
  result->_raw_set_hash_code(String::NO_HASH_CODE);
  result->_set_external_address(memory);
  ASSERT(!result->content_on_heap());
  if (memory[length] != '\0') {
    // TODO(florian): we should not have '\0' at the end of strings anymore.
    String::MutableBytes bytes(String::cast(result));
    bytes._set_end();
  }
  if (dispose) {
    // Ensure finalizer is created for string with external memory.
    if (Flags::allocation) printf("External memory for string %p [length = %" PRIdPTR "] setup for finalization.\n", memory, length);
    Process* process = owner();
    ASSERT(process != null);
    if (!add_vm_finalizer(result)) {
      set_last_allocation_result(ALLOCATION_OUT_OF_MEMORY);
      return null;  // Allocation failure.
    }
  }
  return result;
}

Task* ObjectHeap::allocate_task() {
  // IDs are unique within the process and must fit both a Smi and the profiler's int.
  if (!owner()->has_task_id()) {
    set_last_allocation_result(ALLOCATION_HIT_LIMIT);
    return null;
  }
  // First allocate the stack.
  Stack* stack = allocate_stack(Stack::initial_length(program()));
  if (stack == null) return null;  // Allocation failure.
  // Then allocate the task.
  Smi* task_id = program()->task_class_id();
  Task* result = unvoid_cast<Task*>(allocate_instance(task_id));
  if (result == null) return null;  // Allocation failure.
  Task::cast(result)->_initialize(stack, Smi::from(owner()->next_task_id()));
  return result;
}

Stack* ObjectHeap::allocate_stack(word length) {
  word size = Stack::allocation_size(length);
  Stack* result = unvoid_cast<Stack*>(allocate_raw(size));
  if (result == null) return null;  // Allocation failure.
  // Initialize object.
  result->_set_header(program(), program()->stack_class_id());
  Stack::cast(result)->_initialize(length);
  // The verified core takes a view of every word, including unused slots.
  if (program()->is_format2()) {
    Utils::fill_words<Object*>(result->_stack_limit_addr(), length, Smi::zero());
  }
  return result;
}

void ObjectHeap::iterate_roots(RootCallback* callback) {
  // Process the roots in the object heap.
  callback->do_root(reinterpret_cast<Object**>(&task_));
  callback->do_roots(global_variables_, program()->global_variables.length());
  for (auto root : external_roots_) {
    callback->do_roots(root->slot(), 1);
  }

  // Process roots in the object_notifiers_ list.
  for (ObjectNotifier* n : object_notifiers_) {
    n->roots_do(callback);
  }
}

void ObjectHeap::iterate_chunks(void* context, process_chunk_callback_t* callback) {
  Locker locker(mutex_);
  two_space_heap_.iterate_chunks(context, callback);
}

int ObjectHeap::next_gc_count(int count) {
  const word limit = Smi::MAX_SMI_VALUE < INT32_MAX ? Smi::MAX_SMI_VALUE : INT32_MAX;
  if (count == limit) return 0;
  return count + 1;
}

void ObjectHeap::record_gc(GcType type) {
  gc_count_ = next_gc_count(gc_count_);
  if (type != NEW_SPACE_GC) full_gc_count_ = next_gc_count(full_gc_count_);
  if (type == COMPACTING_GC) full_compacting_gc_count_ = next_gc_count(full_compacting_gc_count_);
}

GcType ObjectHeap::gc(bool try_hard) {
  Locker locker(mutex_);
#if defined(TOIT_ESP32) && CONFIG_TOIT_HEARTBEAT_S > 0
  int64 heartbeat_start = OS::get_monotonic_time();
#ifdef CONFIG_TOIT_SANDBOX_GC_FOOTPRINT
  uword footprint_size_before = two_space_heap_.size();
#endif
#endif
#if defined(TOIT_ESP32) && defined(TOIT_GC_DEVICE_STATS)
  uword device_size_before = two_space_heap_.size();
  uword device_free_before = heap_caps_get_free_size(MALLOC_CAP_8BIT);
  uword device_largest_before = heap_caps_get_largest_free_block(MALLOC_CAP_8BIT);
  BaseType_t device_core = xPortGetCoreID();
  int64 device_us = OS::get_monotonic_time();
  device_phases_start();
  uint32 device_cycles = static_cast<uint32>(esp_cpu_get_cycle_count());
#endif
#ifdef TOIT_SANDBOX_COPYING_HEAP
  GcType type = two_space_heap_.collect(try_hard);
#else
  GcType type = two_space_heap_.collect_new_space(try_hard);
#endif
#if defined(TOIT_ESP32) && defined(TOIT_GC_DEVICE_STATS)
  {
    // The cycle counter is per core: a collection that moved to the other
    // core is timed by the microsecond clock instead.
    uint32 cycles = static_cast<uint32>(esp_cpu_get_cycle_count()) - device_cycles;
    if (xPortGetCoreID() != device_core) {
      device_gc_migrated_++;
      cycles = static_cast<uint32>((OS::get_monotonic_time() - device_us) * CONFIG_ESP_DEFAULT_CPU_FREQ_MHZ);
    }
    int kind = type == NEW_SPACE_GC ? DEVICE_GC_SCAVENGE : type == FULL_GC ? DEVICE_GC_MARK_SWEEP : DEVICE_GC_MARK_COMPACT;
#ifdef TOIT_SANDBOX_COPYING_HEAP
    if (two_space_heap_.is_copying()) kind = two_space_heap_.device_gc_kind_;
#endif
    device_gc_note(kind, cycles, device_size_before, device_free_before, device_largest_before);
  }
#endif
#if defined(TOIT_ESP32) && CONFIG_TOIT_HEARTBEAT_S > 0
  bool heartbeat_copying = false;
#ifdef TOIT_SANDBOX_COPYING_HEAP
  heartbeat_copying = two_space_heap_.is_copying();
#endif
  uint32 heartbeat_us = static_cast<uint32>(OS::get_monotonic_time() - heartbeat_start);
  if (!heartbeat_copying && owner_ != null && owner_->policy()->is_untrusted()) {
    heartbeat_note_gc(type, heartbeat_us);
  }
  if (owner_ != null) {
    heartbeat_note_class(owner_->policy()->kind(), heartbeat_us, two_space_heap_.used(), two_space_heap_.size());
  }
#ifdef CONFIG_TOIT_SANDBOX_GC_FOOTPRINT
  if (owner_ != null && owner_->policy()->is_untrusted()) {
    footprint_note_gc(type, try_hard, footprint_size_before, two_space_heap_.used(), two_space_heap_.size());
  }
#endif
#endif
  record_gc(type);
  advance_v2_epoch();
  if (type != NEW_SPACE_GC) {
    // Update the pending limit that will be installed after the current
    // primitive (that caused the GC) completes.
    update_pending_limit();
#ifdef TOIT_SANDBOX_RUST_GC
    // Trusted heaps of the proved collector: the room the policy gives them
    // (src/sandbox_gc.cc, TwoSpaceHeap::rust_gc_adjust_limit).
    pending_limit_ = two_space_heap_.rust_gc_adjust_limit(pending_limit_, reserved_heap_bytes(),
                                                           has_max_heap_size() ? max_heap_size_ : 0);
#endif
    // Use only the hard limit for the rest of this primitive.  We don't want to
    // trigger any heuristic GCs before the primitive is over or we might cause a
    // triple GC, which throws an exception.
    limit_ = max_heap_size_;
  }
  // Will be cleared again immediately if the GC succeeded in freeing up enough
  // to complete the primitive.
  retrying_primitive_ = true;
  return type;
}

// Install a new allocation limit at the end of a primitive that caused a GC.
void ObjectHeap::install_heap_limit() {
  uword total = reserved_heap_bytes();
  if (pending_limit_ < 0 || total > static_cast<uword>(pending_limit_)) {
    // If we already went over the heuristic limit that triggers a new GC we set
    // a flag that means the next scavenge won't promote into old space.
    two_space_heap_.set_promotion_failed();
  }
  limit_ = pending_limit_;
}

void ObjectHeap::process_registered_callback_finalizers(RootCallback* ss, LivenessOracle* from_space) {
  process_registered_finalizers_helper(&registered_callback_finalizers_, ss, from_space, false);
}

void ObjectHeap::process_registered_vm_finalizers(RootCallback* ss, LivenessOracle* from_space) {
  process_registered_finalizers_helper(&registered_vm_finalizers_, ss, from_space, false);
}

void ObjectHeap::process_finalizer_queue(RootCallback* ss, LivenessOracle* from_space) {
  process_registered_finalizers_helper(&runnable_finalizers_, ss, from_space, true);
}

void ObjectHeap::process_registered_finalizers_helper(FinalizerNodeFifo* list, RootCallback* ss, LivenessOracle* from_space, bool in_closure_queue) {
  list->remove_wherever([ss, from_space, in_closure_queue](FinalizerNode* node) -> bool {
    return node->weak_processing(in_closure_queue, ss, from_space);
  });
}

#if defined(TOIT_SANDBOX_GC_PROTOTYPES) && !defined(TOIT_FREERTOS)
void ObjectHeap::dump_finalizer_nodes(void* context, void (*f)(void* context, int list, int kind, void* node, Object* key, Object* lambda)) {
  for (auto node : registered_callback_finalizers_) {
    auto callable = static_cast<CallableFinalizerNode*>(node);
    f(context, 0, callable->keep_after_callback() ? 1 : 0, node, node->key(), callable->lambda());
  }
  for (auto node : runnable_finalizers_) {
    auto callable = static_cast<CallableFinalizerNode*>(node);
    f(context, 1, callable->keep_after_callback() ? 1 : 0, node, node->key(), callable->lambda());
  }
  for (auto node : registered_vm_finalizers_) {
    f(context, 2, 4, node, node->key(), null);
  }
}
#endif

#ifdef TOIT_SANDBOX_RUST_GC
// The node kinds and verdicts of verified/gc/src/fin.rs.
static const uword RUST_GC_KIND_VM = 4;
static const uword RUST_GC_KEEP = 0;
static const uword RUST_GC_QUEUE = 1;
static const uword RUST_GC_DELETE = 2;
static const uword RUST_GC_FREE = 3;

// The functions below take the heap's three lists (the ObjectHeap members
// pass their own), so that the model-checker job, verified/cxx/harness/
// gc_nodes.cc, checks them without a whole heap. Each list's pass is a
// function of its own with one lambda: ESBMC gives the instantiations of a
// template for two lambdas of the same function one name, and checks one
// body for both (verified/cxx/annotated/README.md, "Known model-checker
// pitfalls").
static word rust_gc_node_count_of(FinalizerNodeFifo& registered_callback_finalizers_, FinalizerNodeFifo& runnable_finalizers_,
                                  FinalizerNodeFifo& registered_vm_finalizers_, word* callback_nodes) {
  word callbacks = 0;
  for (auto node : registered_callback_finalizers_) { USE(node); callbacks++; }
  for (auto node : runnable_finalizers_) { USE(node); callbacks++; }
  word count = callbacks;
  for (auto node : registered_vm_finalizers_) { USE(node); count++; }
  *callback_nodes = callbacks;
  return count;
}

static void rust_gc_fill_nodes_of(FinalizerNodeFifo& registered_callback_finalizers_, FinalizerNodeFifo& runnable_finalizers_,
                                  FinalizerNodeFifo& registered_vm_finalizers_, uword* nodes, uword* external) {
  auto put = [&](uword kind, Object* key, Object* lambda) {
    nodes[0] = kind;
    nodes[1] = reinterpret_cast<uword>(key);
    nodes[2] = reinterpret_cast<uword>(lambda);
    nodes[3] = RUST_GC_KEEP;  // Not ZAPPED: the collector's marks start clear.
    nodes[4] = 0;
    nodes[5] = 0;
    nodes += 6;
  };
  for (auto node : registered_callback_finalizers_) {
    auto callable = static_cast<CallableFinalizerNode*>(node);
    put(callable->keep_after_callback() ? 1 : 0, callable->key(), callable->lambda());
  }
  for (auto node : runnable_finalizers_) {
    auto callable = static_cast<CallableFinalizerNode*>(node);
    put(callable->keep_after_callback() ? 3 : 2, callable->key(), callable->lambda());
  }
  for (auto node : registered_vm_finalizers_) {
    put(RUST_GC_KIND_VM, node->key(), reinterpret_cast<Object*>(0));
    uint8* memory = null;
    word size = 0;
    // Only a key with its finalizer bit set can get FREE.
    if (node->key()->has_active_finalizer()) VmFinalizerNode::external_memory(node->key(), &memory, &size);
    external[0] = reinterpret_cast<uword>(memory);
    external[1] = static_cast<uword>(size);
    external += 2;
  }
}

// The verdict of one callback node, the next in the array ([nodes] moves
// past it); true: unlinked (by the list's remove_wherever).
static bool rust_gc_apply_callback_verdict(CallableFinalizerNode* callable, bool in_queue, FinalizerNodeFifo& queued,
                                           const uword*& nodes) {
  uword verdict = nodes[3];
  HeapObject* key = reinterpret_cast<HeapObject*>(nodes[1]);
  Object* lambda = reinterpret_cast<Object*>(nodes[2]);
  nodes += 6;
  if (verdict == RUST_GC_KEEP || verdict == RUST_GC_QUEUE) {
    callable->set_key(key);
    callable->set_lambda(lambda);
    if (verdict == RUST_GC_KEEP || in_queue) return false;
    queued.append(callable);
    return true;  // Unlinked here, appended to the queue by the caller.
  }
  if (verdict != RUST_GC_DELETE) FATAL("sandbox Rust GC: verdict %zu for a callback node", static_cast<size_t>(verdict));
  delete callable;
  return true;
}

// The verdict of one VM node, the next in the array ([nodes] and [external]
// move past it); true: unlinked.
static bool rust_gc_apply_vm_verdict(VmFinalizerNode* vm, const uword*& nodes, const uword*& external) {
  uword verdict = nodes[3];
  HeapObject* key = reinterpret_cast<HeapObject*>(nodes[1]);
  uint8* memory = reinterpret_cast<uint8*>(external[0]);
  word size = static_cast<word>(external[1]);
  nodes += 6;
  external += 2;
  if (verdict == RUST_GC_KEEP) {
    vm->set_key(key);
    return false;
  }
  if (verdict == RUST_GC_FREE) {
    vm->free_external_memory(memory, size);
  } else if (verdict != RUST_GC_DELETE) {
    FATAL("sandbox Rust GC: verdict %zu for a VM node", static_cast<size_t>(verdict));
  }
  delete vm;
  return true;
}

// The verdicts of a list of callback nodes (the registered ones, or the
// queue: [in_queue]); a registered node that gets QUEUE goes to [queued].
static void rust_gc_apply_callback_verdicts(FinalizerNodeFifo& list, bool in_queue, FinalizerNodeFifo& queued,
                                            const uword*& nodes) {
  list.remove_wherever([&](FinalizerNode* node) -> bool {
    return rust_gc_apply_callback_verdict(static_cast<CallableFinalizerNode*>(node), in_queue, queued, nodes);
  });
}

static void rust_gc_apply_vm_verdicts(FinalizerNodeFifo& list, const uword*& nodes, const uword*& external) {
  list.remove_wherever([&](FinalizerNode* node) -> bool {
    return rust_gc_apply_vm_verdict(static_cast<VmFinalizerNode*>(node), nodes, external);
  });
}

static void rust_gc_apply_verdicts_of(FinalizerNodeFifo& registered_callback_finalizers_, FinalizerNodeFifo& runnable_finalizers_,
                                      FinalizerNodeFifo& registered_vm_finalizers_, const uword* nodes, const uword* external) {
  FinalizerNodeFifo queued;
  rust_gc_apply_callback_verdicts(registered_callback_finalizers_, false, queued, nodes);
  rust_gc_apply_callback_verdicts(runnable_finalizers_, true, queued, nodes);
  // As queue_finalizer does during the C++ collectors' weak processing: the
  // newly queued nodes after the ones already in the queue.
  while (FinalizerNode* node = queued.remove_first()) runnable_finalizers_.append(node);
  rust_gc_apply_vm_verdicts(registered_vm_finalizers_, nodes, external);
}

word ObjectHeap::rust_gc_node_count(word* callback_nodes) {
  return rust_gc_node_count_of(registered_callback_finalizers_, runnable_finalizers_, registered_vm_finalizers_,
                               callback_nodes);
}

void ObjectHeap::rust_gc_fill_nodes(uword* nodes, uword* external) {
  rust_gc_fill_nodes_of(registered_callback_finalizers_, runnable_finalizers_, registered_vm_finalizers_, nodes, external);
}

void ObjectHeap::rust_gc_apply_verdicts(const uword* nodes, const uword* external) {
  rust_gc_apply_verdicts_of(registered_callback_finalizers_, runnable_finalizers_, registered_vm_finalizers_, nodes, external);
}

#ifdef TOIT_SANDBOX_RUST_GC_GEN
static const uword RUST_GC_KIND_TOIT_QUEUED = 2;

static word rust_gen_node_count_of(FinalizerNodeFifo& registered_callback_finalizers_, FinalizerNodeFifo& runnable_finalizers_,
                                    FinalizerNodeFifo& registered_vm_finalizers_, word* callback_nodes,
                                    ObjectHeap::RustGenIsOld is_old, void* data) {
  word callbacks = 0;
  for (auto node : registered_callback_finalizers_) { USE(node); callbacks++; }
  for (auto node : runnable_finalizers_) { USE(node); callbacks++; }
  word count = callbacks;
  for (auto node : registered_vm_finalizers_) {
    if (!is_old(data, node->key())) count++;
  }
  *callback_nodes = callbacks;
  return count;
}

static void rust_gen_fill_nodes_of(FinalizerNodeFifo& registered_callback_finalizers_, FinalizerNodeFifo& runnable_finalizers_,
                                   FinalizerNodeFifo& registered_vm_finalizers_, uword* nodes, uword* external,
                                   ObjectHeap::RustGenIsOld is_old, void* data) {
  auto put = [&](uword kind, Object* key, Object* lambda) {
    nodes[0] = kind;
    nodes[1] = reinterpret_cast<uword>(key);
    nodes[2] = reinterpret_cast<uword>(lambda);
    nodes[3] = RUST_GC_KEEP;
    nodes[4] = 0;
    nodes[5] = 0;
    nodes += 6;
  };
  for (auto node : registered_callback_finalizers_) {
    auto callable = static_cast<CallableFinalizerNode*>(node);
    uword kind = is_old(data, callable->key()) ? RUST_GC_KIND_TOIT_QUEUED : (callable->keep_after_callback() ? 1 : 0);
    put(kind, callable->key(), callable->lambda());
  }
  for (auto node : runnable_finalizers_) {
    auto callable = static_cast<CallableFinalizerNode*>(node);
    uword kind = is_old(data, callable->key()) ? RUST_GC_KIND_TOIT_QUEUED : (callable->keep_after_callback() ? 3 : 2);
    put(kind, callable->key(), callable->lambda());
  }
  for (auto node : registered_vm_finalizers_) {
    if (is_old(data, node->key())) continue;
    put(RUST_GC_KIND_VM, node->key(), reinterpret_cast<Object*>(0));
    uint8* memory = null;
    word size = 0;
    if (node->key()->has_active_finalizer()) VmFinalizerNode::external_memory(node->key(), &memory, &size);
    external[0] = reinterpret_cast<uword>(memory);
    external[1] = static_cast<uword>(size);
    external += 2;
  }
}

// The VM nodes' verdicts; a node with an old key was left out of the array
// (its key did not move): untouched.
static void rust_gen_apply_vm_verdicts(FinalizerNodeFifo& list, const uword*& nodes, const uword*& external,
                                       ObjectHeap::RustGenIsOld is_old, void* data) {
  list.remove_wherever([&](FinalizerNode* node) -> bool {
    auto vm = static_cast<VmFinalizerNode*>(node);
    if (is_old(data, vm->key())) return false;
    return rust_gc_apply_vm_verdict(vm, nodes, external);
  });
}

static void rust_gen_apply_verdicts_of(FinalizerNodeFifo& registered_callback_finalizers_, FinalizerNodeFifo& runnable_finalizers_,
                                       FinalizerNodeFifo& registered_vm_finalizers_, const uword* nodes, const uword* external,
                                       ObjectHeap::RustGenIsOld is_old, void* data) {
  // The callback nodes as rust_gc_apply_verdicts (an old key's node gets
  // KEEP: its key and lambda words are written back, it stays where it is).
  FinalizerNodeFifo queued;
  rust_gc_apply_callback_verdicts(registered_callback_finalizers_, false, queued, nodes);
  rust_gc_apply_callback_verdicts(runnable_finalizers_, true, queued, nodes);
  while (FinalizerNode* node = queued.remove_first()) runnable_finalizers_.append(node);
  rust_gen_apply_vm_verdicts(registered_vm_finalizers_, nodes, external, is_old, data);
}

// The members on the heap's three lists (the functions above take the lists, so
// that the model-checker job, verified/cxx/harness/gen_nodes.cc, checks them
// without a whole heap).
word ObjectHeap::rust_gen_node_count(word* callback_nodes, RustGenIsOld is_old, void* data) {
  return rust_gen_node_count_of(registered_callback_finalizers_, runnable_finalizers_, registered_vm_finalizers_,
                                callback_nodes, is_old, data);
}

void ObjectHeap::rust_gen_fill_nodes(uword* nodes, uword* external, RustGenIsOld is_old, void* data) {
  rust_gen_fill_nodes_of(registered_callback_finalizers_, runnable_finalizers_, registered_vm_finalizers_,
                         nodes, external, is_old, data);
}

void ObjectHeap::rust_gen_apply_verdicts(const uword* nodes, const uword* external, RustGenIsOld is_old, void* data) {
  rust_gen_apply_verdicts_of(registered_callback_finalizers_, runnable_finalizers_, registered_vm_finalizers_,
                             nodes, external, is_old, data);
}
#endif
#endif

void ObjectHeap::iterate_finalization_roots(RootCallback* cb) {
  for (auto finalizer : registered_callback_finalizers_) finalizer->roots_do(cb);
  for (auto finalizer : registered_vm_finalizers_) finalizer->roots_do(cb);
  for (auto finalizer : runnable_finalizers_) finalizer->roots_do(cb);
}

bool ObjectHeap::add_callable_finalizer(Instance* key, Object* lambda, bool weak_map) {
  // The primitive rejects keys that already have an active finalizer.
  ASSERT(!key->has_active_finalizer());
  if (!prepend_callable_finalizer(key, lambda, weak_map)) return false;
  key->set_has_active_finalizer();
  return true;
}

bool ObjectHeap::admit_callable_finalizer_node() {
  // As AllocationManager::alloc admits an external buffer.
  Process* process = owner();
  if (!process->should_allow_external_allocation(CALLABLE_FINALIZER_NODE_BYTES)) return false;
  if (!process->sandbox_floor_allows(CALLABLE_FINALIZER_NODE_BYTES)) {
    set_last_allocation_result(ALLOCATION_HIT_LIMIT);
    return false;
  }
  return true;
}

bool ObjectHeap::prepend_callable_finalizer(Instance* key, Object* lambda, bool weak_map) {
  // The node's constructor charges it to the external memory.
  if (!admit_callable_finalizer_node()) return false;
  CallableFinalizerNode* node;
  if (weak_map) {
    ASSERT(!key->can_be_toit_finalized(program()));
    ASSERT(!key->has_active_finalizer());
    auto weak_node = _new WeakMapFinalizerNode(key, lambda, this);
    node = weak_node;
  } else {
    ASSERT(key->can_be_toit_finalized(program()));
    ASSERT(!key->has_active_finalizer());
    auto ordinary_node = _new ToitFinalizerNode(key, lambda, this);
    node = ordinary_node;
  }
  if (node == null) return false;  // Allocation failed.
  registered_callback_finalizers_.prepend(node);
  return true;
}

void ObjectHeap::remove_callable_finalizer(Instance* key) {
  unlink_callable_finalizers(key);
  key->clear_has_active_finalizer();
}

void ObjectHeap::unlink_callable_finalizers(Instance* key) {
  // Unlink the node now instead of at the next GC. Otherwise a program that
  // adds and removes a finalizer in a loop without allocating grows the list
  // (malloced memory) without bound, and the nodes of a key that gets a new
  // finalizer before the next GC stay on the list for as long as the key
  // lives, since the GC only looks at the key's finalizer bit.
  registered_callback_finalizers_.remove_wherever([key](FinalizerNode* node) -> bool {
    if (node->key() != key) return false;
    delete node;
    return true;
  });
}

bool ObjectHeap::add_vm_finalizer(HeapObject* key) {
  ASSERT(!key->can_be_toit_finalized(program()));
  // We should already have checked whether the object is already registered.
  auto node = _new VmFinalizerNode(key, this);
  if (node == null) return false;  // Allocation failed.
  registered_vm_finalizers_.append(node);
  key->set_has_active_finalizer();
  return true;
}

Object* ObjectHeap::next_finalizer_to_run() {
  auto node = static_cast<CallableFinalizerNode*>(runnable_finalizers_.remove_first());
  if (node == null) {
    return program()->null_object();
  }

  Object* result = node->lambda();
  if (node->keep_after_callback()) {
    registered_callback_finalizers_.prepend(node);
  } else {
    delete node;
  }
  return result;
}

ObjectNotifier::ObjectNotifier(Process* process, Object* object)
    : process_(process)
    , object_(object)
    , message_(null) {
  process_->object_heap()->object_notifiers_.prepend(this);
}

ObjectNotifier::~ObjectNotifier() {
  unlink();
  if (message_ && message_->clear_object_notifier()) delete message_;
}

void ObjectNotifier::roots_do(RootCallback* cb) {
  cb->do_root(reinterpret_cast<Object**>(&object_));
}

}
