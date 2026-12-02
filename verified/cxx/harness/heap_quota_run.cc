// Copyright (C) 2026 Toit contributors.

// The heap accounting invariant of heap_quota_step (heap_quota.h) on a new
// process: the base case of the induction. The real Process constructor
// (src/process.cc) builds the heap from an initial page (InitialMemoryManager)
// with the real ObjectHeap and TwoSpaceHeap constructors and installs the
// policy's max_heap_bytes; the job checks the invariant there, and that the
// first limit is the pending limit min(M, 4 pages), installed right after
// M (since branch fix/receive-quota; before, the first limit was the two
// pages the ObjectHeap constructor computed before M was installed). Then
// CXXV_RUN_STEPS (2) operations (GROW, EXTERNAL, REFUND, LIMIT, RECEIVE, as
// in heap_quota_step), each a symbolic choice with symbolic
// sizes, with the invariant after each; the external counter is checked
// against the list of the registrations made so far (not a summary), and a
// refund refunds one of them.
//
// With CXXV_NO_SLACK the bound is M itself (no slack): heap-quota-slack
// expects its violation, a witness that the slack is needed (a heap with M
// below one page exceeds M with its initial page).
//
// The constructor's own task allocation (ObjectHeap::allocate_task, in the
// new space) fails here (S4 with semi_space_fails): it changes no counter,
// and its stack's initialization loop over a symbolic length is not this
// job's subject (allocate-task).

#include "prelude.h"
#ifdef CXXV_ESP32_CONFIG
#include "device_esp32.h"
#endif
#include <string.h>
// S6. memset in the VM sources (an external buffer's clearing,
// ByteArray::_clear, through the address the header holds): nothing. The
// content is not this job's subject and its memory safety is
// process-blob-allocation's and external-blob-allocation's; ESBMC loses
// the provenance of a pointer read back from the header's word.
static void* clear_range(void* p, int, size_t) { return p; }
#define private public
#define protected public
#define memset clear_range
#include "heap.cc"
#include "process.cc"
#undef memset
#include "process_group.cc"
#undef protected
#undef private

namespace toit {
#define private public
#define protected public
#include "heap_quota.inc"
#undef protected
#undef private
}

using namespace toit;

GcMetadata GcMetadata::singleton_;
extern VM vm;
extern Scheduler scheduler;
VM* VM::current_ = &vm;
extern Mutex mailbox_mutex;
Mutex* OS::process_mutex_ = &mailbox_mutex;
extern Program image;
extern Chunk first_page;
extern Mutex heap_mutex;
extern MessageDecoder decoder;

void Locker::enter() {}
void Locker::leave() {}

#include "heap_quota.h"

#ifndef CXXV_RUN_STEPS
#define CXXV_RUN_STEPS 2
#endif

static word quota_or_slack(word max) {
#ifdef CXXV_NO_SLACK
  return max;
#else
  return quota_bound(max);
#endif
}

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "counter width");
  scratch_metadata();
  uint16 classes[2];
  CXXV_ASSUME(Program::class_tag_from_class_bits(classes[0]) == BYTE_ARRAY_TAG &&
              Program::class_tag_from_class_bits(classes[1]) == STRING_TAG);
  image.class_bits = List<uint16>(classes, 2);
  image._builtin_class_ids[Program::byte_array_class_id_INDEX] = Smi::from(0);
  image._builtin_class_ids[Program::string_class_id_INDEX] = Smi::from(1);
  // A format-2 program (as every untrusted one): its bytecodes start with
  // the tag (Program::is_format2).
  static uint8 bytecodes[4] = {'T', 'B', 'C', '3'};
  image.bytecodes = List<uint8>(bytecodes, 4);

  PrimitivePolicy policy;
  policy.kind_ = nondet_bool() ? PrimitivePolicy::UNTRUSTED : PrimitivePolicy::TRUSTED;
  word max = nondet_word();
  CXXV_ASSUME(max > 0);
  policy.quotas_.max_heap_bytes = max;
#ifdef CXXV_ESP32_CONFIG
  // The ESP32 configuration (ILP32-esp32): the floor settings are the
  // Kconfig values (H-KCFG; their sum is at most 2 MB, so H-CFG holds), the
  // free system heap is heap_caps_get_free_size's (H-CAPS, any value at
  // each call), there is no simulated system heap.
  cxxv_esp32_setup();
#else
  Flags::sandbox_heap_floor = nondet_int();
  Flags::sandbox_growth_headroom = nondet_int();
  Flags::sandbox_system_heap = nondet_int();
  simulated_sandbox_bytes = 0;
  // H-CFG (heap_quota_step): the floor and the growth headroom sum to a word.
  CXXV_ASSUME(static_cast<int64>(Flags::sandbox_heap_floor) + Flags::sandbox_growth_headroom <= INTPTR_MAX);
#endif
  vm.scheduler_ = &scheduler;
  auto* group = new ProcessGroup(1, nullptr, nullptr, &policy);
  CXXV_ASSUME(group != nullptr);

  // The initial page (InitialMemoryManager::allocate: one page from
  // ObjectMemory::allocate_chunk) and the heap's mutex.
  *const_cast<uword*>(&first_page.start_) = 16 * static_cast<uword>(TOIT_PAGE_SIZE);
  *const_cast<uword*>(&first_page.end_) = first_page.start_ + TOIT_PAGE_SIZE;
  InitialMemoryManager initial;
  initial.initial_chunk = &first_page;
  initial.global_variables = nullptr;
  initial.heap_mutex = &heap_mutex;
  old_bytes = 0;
  new_bytes = 0;
  registered = 0;
  semi_space_fails = true;
  // The heap's address is known before its construction (S1 reads it).
  void* storage = malloc(sizeof(Process));
  CXXV_ASSUME(storage != nullptr);
  heap_under_test = &static_cast<Process*>(storage)->object_heap_;
  auto* process = new (storage) Process(&image, nullptr, group, nullptr, &initial);
  semi_space_fails = false;
  ObjectHeap* heap = process->object_heap();
  CXXV_ASSERT(heap == heap_under_test, "the heap under test");
  new (&heap->registered_vm_finalizers_) FinalizerNodeFifo();

  // The base case.
  CXXV_ASSERT(old_bytes == 0 && new_bytes == static_cast<uword>(TOIT_PAGE_SIZE) && heap->max_heap_size_ == max,
              "a new heap holds its initial page and the policy's quota");
  word four_pages = 4 * static_cast<word>(TOIT_PAGE_SIZE);
  CXXV_ASSERT(heap->pending_limit_ == (max < four_pages ? max : four_pages),
              "the first pending limit is the quota or four pages");
  CXXV_ASSERT(heap->limit_ == heap->pending_limit_,
              "the first limit is the pending limit, computed after the quota is installed");
  CXXV_ASSERT(accounting_ok(heap), "the external counter is the sum of the live registrations");
  CXXV_ASSERT(limits_ok(heap), "the limits stay within the quota");
  CXXV_ASSERT(bound_ok(heap), "the heap stays within its quota");

  // The registrations made so far.
  word live[CXXV_RUN_STEPS];
  bool live_string[CXXV_RUN_STEPS];
  unsigned live_count = 0;
  OldSpace& old_space = heap->two_space_heap_.old_space_;
  old_space.top_ = 0;
  old_space.limit_ = 0;
  old_space.used_ = 0;
  old_space.promotion_failed_ = false;
  old_space.tracking_allocations_ = false;
  for (int step = 0; step < CXXV_RUN_STEPS; step++) {
    int operation = nondet_int();
    if (operation == 0) {
      uword size = nondet_ulong();
      CXXV_ASSUME(size >= static_cast<uword>(HeapObject::SIZE) && size % WORD_SIZE == 0);
      heap->two_space_heap_.allocate(size);
    } else if (operation == 1) {
      word length = nondet_word();
      bool string = nondet_bool();
      bool ok;
      if (string) {
        CXXV_ASSUME(length > String::max_internal_size_in_process());
        ok = process->allocate_string(length) != null;
      } else {
        bool force_external = nondet_bool();
        CXXV_ASSUME(force_external || length > ByteArray::max_internal_size_in_process());
        ok = process->allocate_byte_array(length, force_external) != null;
      }
      if (ok) {
        live[live_count] = string ? length + 1 : length;
        live_string[live_count] = string;
        live_count++;
      }
    } else if (operation == 2) {
      CXXV_ASSUME(live_count > 0);
      unsigned which = nondet_uint();
      CXXV_ASSUME(which < live_count);
      word size = live[which];
      bool string = live_string[which];
      live[which] = live[live_count - 1];
      live_string[which] = live_string[live_count - 1];
      live_count--;
      uint8* memory = static_cast<uint8*>(malloc(1));
      CXXV_ASSUME(memory != nullptr);
      uword storage[ByteArray::EXTERNAL_SIZE / WORD_SIZE + 2];
      HeapObject* key = external_key(storage, string, size, memory);
      if (!string && nondet_bool()) {
        free(ByteArray::cast(key)->neuter(process));
      } else {
        VmFinalizerNode node(key, heap);
        node.free_external_memory();
      }
    } else if (operation == 3) {
      int which = nondet_int();
      if (which == 0) {
        heap->leave_primitive();
      } else if (which == 1) {
        heap->update_pending_limit();
      } else {
        // The collector's refunds are of the registrations above.
        uword before = heap->external_memory_.load();
        registered = before;
        heap->gc(nondet_bool());
        uword refunded = before - heap->external_memory_.load();
        // Drop registrations whose sizes make up the refund (H-GC (iv)):
        // here, a refund is all of them or none.
        CXXV_ASSUME(refunded == 0 || refunded == before);
        if (refunded != 0) live_count = 0;
      }
    } else {
      // RECEIVE of a message with one block (admitted by the code since
      // branch fix/receive-quota; before, under the hypothesis H-RECV).
      *const_cast<Process**>(&decoder.process_) = process;
      word size = nondet_word();
      CXXV_ASSUME(0 <= size && size <= MESSAGING_ENCODING_MAX_SIZE);
      decoder.externals_count_ = 1;
      decoder.externals_sizes_[0] = size;
      if (decoder.register_external_allocations() == EXTERNALS_ADOPTED) {
        live[live_count] = size;
        live_string[live_count] = false;
        live_count++;
      }
    }
    uword sum = 0;
    for (unsigned i = 0; i < live_count; i++) sum += static_cast<uword>(live[i]);
    registered = sum;
    CXXV_ASSERT(accounting_ok(heap), "the external counter is the sum of the live registrations");
    CXXV_ASSERT(limits_ok(heap), "the limits stay within the quota");
    CXXV_ASSERT(within(heap, static_cast<uword>(quota_or_slack(max))), "the heap stays within its quota");
    CXXV_ASSERT(pages_ok(), "the spaces hold whole pages");
  }
  exit(0);  // The modeled objects outlive the check.
}
