// Copyright (C) 2026 Toit contributors.

// The heap accounting of a process with a heap quota over every sequence
// of operations, by induction (docs/sandbox-guarantee.md, "Heap: the
// accounting invariant"). The invariant (A) to (C) and its exact slack are
// stated in heap_quota.h. This job is the inductive step: from ANY heap
// state that satisfies it (symbolic old and new space bytes, external
// bytes, limit, pending limit and quota, symbolic floor settings, either
// policy kind), each public entry point that changes a counter keeps it.
// The entry points, by CXXV_HEAP_OPS (a bit mask; default all):
//   1  GROW: TwoSpaceHeap::allocate(size), the one way every heap
//      allocator of ObjectHeap reaches the heap (allocate_raw; instances
//      use allocate_new_space, which never leaves the new space): a new
//      space miss, during a primitive's retry, takes the object from the
//      old space, which grows only by OldSpace::allocate_in_new_chunk
//      within TwoSpaceHeap::max_external_allocation (the heap's limit and
//      the sandbox's room above the floor);
//   2  EXTERNAL: Process::allocate_byte_array (external: above the internal
//      size, or forced) and Process::allocate_string (external), with
//      AllocationManager's admission (should_allow_external_allocation,
//      sandbox_floor_allows), its charge and its refund on failure, the
//      header allocation (which may grow the old space after the charge)
//      and the VM finalizer that owns the buffer;
//   4  REFUND: VmFinalizerNode::free_external_memory (a dead external byte
//      array or string: the collector's finalizer, and the heap's teardown
//      through heap_dying) and ByteArray::neuter (process_send transfers a
//      byte array's buffer to the message);
//   8  LIMIT: ObjectHeap::leave_primitive (installs the pending limit),
//      update_pending_limit, and ObjectHeap::gc (the collector by its
//      contract H-GC, heap_quota.h S5; then the pending limit and L = M);
//   16 RECEIVE: MessageDecoder::register_external_allocations, the
//      receiver's adoption of a message's out-of-line blocks
//      (task_receive_message, main_arguments, spawn_arguments) through
//      Process::adopt_external_allocations, which admits them as one
//      external allocation (since branch fix/receive-quota; before, it
//      charged them unchecked and the job assumed the hypothesis H-RECV,
//      the blocks within ObjectHeap::max_external_allocation(): the
//      finding heap-quota-receive, docs/sandbox-guarantee.md section 7
//      item 14). Also: a message refused for good (EXTERNALS_NEVER_FIT)
//      could never fit, its blocks exceed the quota less the heap's page.
//   32 NODE (since branch proofs/uncharged-memory): a callable finalizer
//      node (add_finalizer: a Toit finalizer or a weak map), charged to the
//      external memory while it exists: ObjectHeap::prepend_callable_finalizer
//      (the admission admit_callable_finalizer_node, the quota and the
//      sandbox floor as AllocationManager admits a buffer; the node's
//      allocation; its constructor's charge CallableFinalizerNode::charge
//      of CALLABLE_FINALIZER_NODE_BYTES), and the refund of a live node by
//      its destructor (every deletion: removal, delivery of its finalizer,
//      the collector's passes, the heap's teardown).
// Also (since branch proofs/heap-bound): a failed GROW (the mutator's
// TwoSpaceHeap::allocate), EXTERNAL allocation or NODE registration leaves
// the counters as they were (the out-of-memory clause of verified/core's
// ffi::Allocator, whose heap view includes the counters, quota.rs).
// With CXXV_HEAP_FLOOR the job checks the floor instead (heap-quota-floor):
// for a sandboxed process with a floor, a GROW, EXTERNAL or NODE operation that
// takes system memory succeeds only if the free system heap
// (Process::system_free_bytes, as sandbox_heap_room measures it) was at
// least the floor plus the growth headroom plus what it took.
//
// Hypotheses (each used where named): the invariant itself in the state
// before (the induction hypothesis); H-GC (S5); a
// refunded or transferred buffer, and a deleted node, is a live
// registration (its accounting size is part of `registered`: (A)); H-CFG (the floor and the growth
// headroom sum to a word); H-SIM (host: the simulated system heap's
// counter is at most INTPTR_MAX / 2). Other input-state constraints: the
// collection counts in their range, the lifetime totals 0 (statistics). Stubs, outside the property
// (heap_quota.h): S1 Space::size by ghost counters, S2 the page provider
// and installer, S3 OldSpace::allocate (bump and free list; a miss calls
// the real allocate_in_new_chunk), S4 the new space's bump allocation, S5
// the collector, S7 the metadata tables on a scratch card. The functions
// under test are the VM's: src/heap.cc, src/process.cc, src/process.h,
// and the extracted TwoSpaceHeap::{TwoSpaceHeap, max_external_allocation,
// allocate, new_space_allocation_failure, record_direct_old_allocation},
// OldSpace::allocate_in_new_chunk, promotion_chunk_size,
// ByteArray::neuter, VmFinalizerNode::free_external_memory,
// CallableFinalizerNode::{charge, ~CallableFinalizerNode} and
// MessageDecoder::register_external_allocations.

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
#if defined(CXXV_ESP32_CONFIG) && defined(CXXV_HEAP_FLOOR)
// The floor in the ESP32 configuration (heap_quota.h, S9): malloc in the VM
// sources is malloc, and records the last read of the free system heap
// before it, the one AllocationManager::alloc's admission of an external
// buffer used (sandbox_floor_allows, right before its malloc).
static intptr_t free_at_malloc;
static unsigned reads_at_malloc;
static void* observed_malloc(size_t size) {
  free_at_malloc = cxxv_last_free_read;
  reads_at_malloc = cxxv_free_reads;
  return malloc(size);
}
#if defined(CXXV_HEAP_OPS) && CXXV_HEAP_OPS == 32
// The NODE job alone (heap-quota-floor-node/ILP32-esp32): the node's
// allocation, `_new` (new (std::nothrow)), is the allocation the property
// is about, so the nothrow allocation function is replaced by one that
// records the read as observed_malloc does (admit_callable_finalizer_node's
// sandbox_floor_allows). Not in the other jobs: there it would record the
// VM finalizer node of an external buffer (EXTERNAL: add_vm_finalizer,
// after the header's page growth read the free heap again) as "the malloc"
// and drop the default allocator's failure path. It succeeds: ESBMC
// constructs at a null result of a replaced nothrow allocation function,
// and a failed allocation takes no memory, which the floor property holds
// of trivially (the hosts' floor job has the path).
#define CXXV_OBSERVE_NEW
void* operator new(size_t size, const std::nothrow_t&) noexcept {
  void* result = observed_malloc(size);
  CXXV_ASSUME(result != nullptr);
  return result;
}
#endif
#define malloc observed_malloc
#endif
#define private public
#define protected public
#define memset clear_range
#include "heap.cc"
#include "process.cc"
#undef memset
#undef protected
#undef private
#undef malloc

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
VM* VM::current_ = &vm;
extern Process sandbox;
extern Program image;
extern MessageDecoder decoder;

void Locker::enter() {}
void Locker::leave() {}

#include "heap_quota.h"

#ifndef CXXV_GROW_PATH
#define CXXV_GROW_PATH 3
#endif
#ifndef CXXV_HEAP_OPS
#define CXXV_HEAP_OPS 63
#endif

// The system bytes a successful operation took (pages and external
// buffers), for the floor.
static uword taken(uword before_old, uword before_external, ObjectHeap* heap) {
  uword grown_old = old_bytes > before_old ? old_bytes - before_old : 0;
  uword external = heap->external_memory_.load();
  uword grown_external = external > before_external ? external - before_external : 0;
  return grown_old + grown_external;
}

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "counter width");
  PrimitivePolicy policy;
  ObjectHeap* heap = &sandbox.object_heap_;
  heap_under_test = heap;
  *const_cast<const PrimitivePolicy**>(&sandbox.policy_) = &policy;
  *const_cast<Program**>(&heap->program_) = &image;
  heap->owner_ = &sandbox;
  heap->two_space_heap_.process_heap_ = heap;
  heap->two_space_heap_.program_ = &image;
  // The old space with its virtual functions (its fields are set below).
  new (&heap->two_space_heap_.old_space_) OldSpace(&image, &heap->two_space_heap_);
  heap->two_space_heap_.spare_chunk_ = nondet_bool() ? installed_chunk : nullptr;
  new (&heap->registered_vm_finalizers_) FinalizerNodeFifo();
  new (&heap->registered_callback_finalizers_) FinalizerNodeFifo();
#if CXXV_HEAP_OPS & 32
  // NODE's refund: a live node, made before the state below (its
  // constructor's charge is part of the symbolic `registered`).
  uword key_storage[2];
  Instance* node_key = static_cast<Instance*>(HeapObject::from_address(reinterpret_cast<uword>(key_storage)));
  Object* node_lambda = Smi::from(0);
  CallableFinalizerNode* live_node = nondet_bool()
      ? static_cast<CallableFinalizerNode*>(new ToitFinalizerNode(node_key, node_lambda, heap))
      : new WeakMapFinalizerNode(node_key, node_lambda, heap);
  CXXV_ASSUME(live_node != nullptr);
#endif
  scratch_metadata();
  // The program's byte array and string classes (headers of the external
  // objects).
  uint16 classes[2];
  CXXV_ASSUME(Program::class_tag_from_class_bits(classes[0]) == BYTE_ARRAY_TAG &&
              Program::class_tag_from_class_bits(classes[1]) == STRING_TAG);
  image.class_bits = List<uint16>(classes, 2);
  image._builtin_class_ids[Program::byte_array_class_id_INDEX] = Smi::from(0);
  image._builtin_class_ids[Program::string_class_id_INDEX] = Smi::from(1);

  // The policy: a sandbox, or a trusted process with a heap cap.
  policy.kind_ = nondet_bool() ? PrimitivePolicy::UNTRUSTED : PrimitivePolicy::TRUSTED;
#ifdef CXXV_ESP32_CONFIG
  // The floor settings: the Kconfig values (H-KCFG, device_esp32.h; their
  // sum is at most 2 MB, so H-CFG holds), the free system heap from
  // heap_caps_get_free_size (H-CAPS).
  cxxv_esp32_setup();
#else
  // The floor settings (host: the simulated system heap holds the heaps of
  // the sandboxed processes; this one as it last counted itself).
  Flags::sandbox_heap_floor = nondet_int();
  Flags::sandbox_growth_headroom = nondet_int();
  Flags::sandbox_system_heap = nondet_int();
  simulated_sandbox_bytes = nondet_word();
  // H-CFG: the floor and the growth headroom (configuration: Kconfig KB
  // values on devices, -X flags on hosts) sum to a word (Process::
  // sandbox_heap_room adds them without a check: on a 32-bit host, flags
  // summing above INT32_MAX overflow it).
  CXXV_ASSUME(static_cast<int64>(Flags::sandbox_heap_floor) + Flags::sandbox_growth_headroom <= INTPTR_MAX);
  sandbox.simulated_heap_bytes_ = nondet_word();
  // Host only: the simulated system heap counts memory that exists (the
  // sandboxes' heaps, each counted at most INTPTR_MAX / 4): far from
  // INTPTR_MAX (H-SIM).
  CXXV_ASSUME(0 <= sandbox.simulated_heap_bytes_ && sandbox.simulated_heap_bytes_ <= simulated_sandbox_bytes.load());
  CXXV_ASSUME(simulated_sandbox_bytes.load() <= INTPTR_MAX / 2);
#endif

  // The heap before: any state that satisfies the invariant.
  word max = nondet_word();
  heap->max_heap_size_ = max;
  heap->limit_ = nondet_word();
  heap->pending_limit_ = nondet_word();
  old_bytes = nondet_ulong();
  new_bytes = nondet_ulong();
  registered = nondet_ulong();
  heap->external_memory_.store(registered);
  // The lifetime totals (statistics, not counters of the invariant).
  heap->total_external_memory_.store(0);
  heap->two_space_heap_.total_bytes_allocated_.store(0);
  CXXV_ASSUME(limits_ok(heap) && bound_ok(heap) && pages_ok());
  CXXV_ASSUME(accounting_ok(heap));
  // The collection counts (statistics; ObjectHeap::next_gc_count keeps
  // them in [0, min(MAX_SMI_VALUE, INT32_MAX)], VeriFast gc-count).
  const word count_limit = Smi::MAX_SMI_VALUE < INT32_MAX ? Smi::MAX_SMI_VALUE : INT32_MAX;
  heap->gc_count_ = nondet_int();
  heap->full_gc_count_ = nondet_int();
  heap->full_compacting_gc_count_ = nondet_int();
  CXXV_ASSUME(0 <= heap->gc_count_ && heap->gc_count_ <= count_limit && 0 <= heap->full_gc_count_ &&
              heap->full_gc_count_ <= count_limit && 0 <= heap->full_compacting_gc_count_ &&
              heap->full_compacting_gc_count_ <= count_limit);
  heap->retrying_primitive_ = nondet_bool();
  heap->allocation_failure_recoverable_ = nondet_bool();
  OldSpace& old_space = heap->two_space_heap_.old_space_;
  old_space.promotion_failed_ = nondet_bool();
  old_space.tracking_allocations_ = false;
  old_space.used_ = nondet_ulong();
  CXXV_ASSUME(old_space.used_ <= old_bytes);
  // The old space's window (S3 decides its bumps).
  old_space.top_ = 0;
  old_space.limit_ = 0;
  heap->two_space_heap_.large_allocation_failed_ = nondet_bool();
  heap->two_space_heap_.malloc_failed_ = nondet_bool();

#ifdef CXXV_HEAP_FLOOR
  // The floor job: a sandbox with a floor, the free system heap as
  // sandbox_heap_room measures it (this heap counted as it is now).
  policy.kind_ = PrimitivePolicy::UNTRUSTED;
#ifdef CXXV_ESP32_CONFIG
  // The ESP32 configuration: the floor and the growth headroom are the
  // Kconfig values (here, independently of the VM's own computation of them),
  // and every step that takes system memory is checked against the free
  // system heap the VM read for it (S9, heap_quota.h; below for the external
  // buffer). There is no simulated system heap; no H-SIM.
  CXXV_ASSUME(cxxv_sandbox_heap_floor_kb > 0);
  floor_mark = (static_cast<word>(cxxv_sandbox_heap_floor_kb) + cxxv_sandbox_growth_headroom_kb) * KB;
  floor_checked = true;
  reads_at_start = cxxv_free_reads;
  reads_at_malloc = cxxv_free_reads;
#else
  CXXV_ASSUME(Flags::sandbox_heap_floor > 0 && Flags::sandbox_growth_headroom >= 0);
  // H-SIM (host): the simulated system heap counts a sandbox's heap exactly
  // up to INTPTR_MAX / 4 (Process::count_simulated_heap clamps there; above
  // it, growth is not counted and the floor check sees stale free bytes:
  // 512 MB on a 32-bit host). The job takes quotas below the clamp.
  CXXV_ASSUME(quota_bound(max) <= INTPTR_MAX / 4);
  sandbox.count_simulated_heap();
  word free_before = Process::system_free_bytes();
  word mark = static_cast<word>(Flags::sandbox_heap_floor) + Flags::sandbox_growth_headroom;
#endif
#endif

  uword before_old = old_bytes, before_external = heap->external_memory_.load();
  int operation = nondet_int();
  CXXV_ASSUME(0 <= operation && operation < 6 && ((CXXV_HEAP_OPS >> operation) & 1) != 0);
  if (false) {
#if CXXV_HEAP_OPS & 1
  } else if (operation == 0) {
    // GROW: a mutator allocation, or a promotion of the collector (a
    // scavenge allocates its survivors in the old space directly, with
    // the window flushed and the allocations tracked; H-GC (ii)).
    uword size = nondet_ulong();
    CXXV_ASSUME(size >= static_cast<uword>(HeapObject::SIZE) && size % WORD_SIZE == 0);
    // CXXV_GROW_PATH: 1 the mutator's, 2 the promotion, 3 either.
    if ((CXXV_GROW_PATH & 1) != 0 && ((CXXV_GROW_PATH & 2) == 0 || nondet_bool())) {
      HeapObject* result = heap->two_space_heap_.allocate(size);
      // The allocators' out-of-memory clause (verified/core ffi::Allocator:
      // a failed allocation leaves the heap view, its counters included).
      CXXV_ASSERT(result != null || (old_bytes == before_old && heap->external_memory_.load() == before_external),
                  "a failed allocation leaves the counters as they were");
    } else {
      old_space.tracking_allocations_ = true;
      old_space.allocate(size);
    }
#endif
#if CXXV_HEAP_OPS & 2
  } else if (operation == 1) {
    // EXTERNAL.
    word length = nondet_word();
    bool string = nondet_bool();
    if (string) {
      CXXV_ASSUME(length > String::max_internal_size_in_process());
      String* result = sandbox.allocate_string(length);
      if (result != null) registered += static_cast<uword>(length) + 1;
      CXXV_ASSERT(result != null || (old_bytes == before_old && heap->external_memory_.load() == before_external),
                  "a failed allocation leaves the counters as they were");
    } else {
      bool force_external = nondet_bool();
      CXXV_ASSUME(force_external || length > ByteArray::max_internal_size_in_process());
      ByteArray* result = sandbox.allocate_byte_array(length, force_external);
      if (result != null) registered += static_cast<uword>(length);
      CXXV_ASSERT(result != null || (old_bytes == before_old && heap->external_memory_.load() == before_external),
                  "a failed allocation leaves the counters as they were");
    }
#endif
#if CXXV_HEAP_OPS & 4
  } else if (operation == 2) {
    // REFUND: a live registration of `size` accounting bytes.
    bool string = nondet_bool();
    word size = nondet_word();
    CXXV_ASSUME((string ? size >= 1 : size >= 0) && static_cast<uword>(size) <= registered);
    uint8* memory = static_cast<uint8*>(malloc(1));
    CXXV_ASSUME(memory != nullptr);
    uword storage[ByteArray::EXTERNAL_SIZE / WORD_SIZE + 2];
    HeapObject* key = external_key(storage, string, size, memory);
    registered -= static_cast<uword>(size);
    if (!string && nondet_bool()) {
      // The transfer to a message (the encoder's take_buffer).
      uint8* buffer = ByteArray::cast(key)->neuter(&sandbox);
      CXXV_ASSERT(buffer == memory, "transfer the owned buffer");
      free(buffer);
    } else {
      VmFinalizerNode node(key, heap);
      node.free_external_memory();
    }
#endif
#if CXXV_HEAP_OPS & 8
  } else if (operation == 3) {
    // LIMIT.
    int which = nondet_int();
    if (which == 0) {
      heap->leave_primitive();
    } else if (which == 1) {
      heap->update_pending_limit();
    } else {
      heap->gc(nondet_bool());
    }
#endif
#if CXXV_HEAP_OPS & 16
  } else if (operation == 4) {
    // RECEIVE: the blocks of one message (at most
    // MESSAGING_ENCODING_MAX_EXTERNALS), as the decoder recorded them.
    *const_cast<Process**>(&decoder.process_) = &sandbox;
    unsigned count = nondet_uint();
    CXXV_ASSUME(count <= MESSAGING_ENCODING_MAX_EXTERNALS);
    decoder.externals_count_ = count;
    // The exact sum (eight blocks can exceed a 32-bit word).
    WideBytes sum = 0;
    for (unsigned i = 0; i < MESSAGING_ENCODING_MAX_EXTERNALS; i++) {
      word size = nondet_word();
      // A block is shorter than MESSAGING_ENCODING_MAX_SIZE (read_block),
      // a string's accounting size one more.
      CXXV_ASSUME(0 <= size && size <= MESSAGING_ENCODING_MAX_SIZE);
      decoder.externals_sizes_[i] = size;
      if (i < count) sum += static_cast<uword>(size);
    }
    ExternalAdmission admission = decoder.register_external_allocations();
    CXXV_ASSERT(admission == EXTERNALS_ADOPTED || admission == EXTERNALS_NO_ROOM || admission == EXTERNALS_NEVER_FIT,
                "a receipt is adopted, refused for now or refused for good");
    CXXV_ASSERT(admission != EXTERNALS_NEVER_FIT || sum + TOIT_PAGE_SIZE > static_cast<WideBytes>(max),
                "a message refused for good could never fit: its blocks exceed the quota less the heap's page");
    // Only an adopted receipt is charged (accounting_ok below: a refused
    // one leaves the counter as it was).
    if (admission == EXTERNALS_ADOPTED) registered += static_cast<uword>(sum);
#endif
#if CXXV_HEAP_OPS & 32
#if defined(CXXV_ESP32_CONFIG) && defined(CXXV_HEAP_FLOOR) && !defined(CXXV_OBSERVE_NEW)
#error "the ESP32 floor job of NODE runs NODE alone (CXXV_HEAP_OPS=32): it observes the node's new"
#endif
  } else if (operation == 5) {
    // NODE.
    if (nondet_bool()) {
      // A registration (add_finalizer's add_callable_finalizer).
      bool added = heap->prepend_callable_finalizer(node_key, node_lambda, nondet_bool());
      if (added) registered += static_cast<uword>(CALLABLE_FINALIZER_NODE_BYTES);
      CXXV_ASSERT(added || (old_bytes == before_old && heap->external_memory_.load() == before_external),
                  "a failed allocation leaves the counters as they were");
    } else {
      // The deletion of a live node (its charge part of `registered`).
      CXXV_ASSUME(static_cast<uword>(CALLABLE_FINALIZER_NODE_BYTES) <= registered);
      registered -= static_cast<uword>(CALLABLE_FINALIZER_NODE_BYTES);
      delete live_node;
    }
#endif
  } else {
    CXXV_ASSUME(false);
  }

#if defined(CXXV_HEAP_FLOOR) && defined(CXXV_ESP32_CONFIG)
  // The pages: at each installation (S9). The external buffer: against the
  // read its admission made (the last one before its malloc).
  uword external_after = heap->external_memory_.load();
  uword took_external = external_after > before_external ? external_after - before_external : 0;
  USE(taken);
  USE(before_old);
  CXXV_ASSERT(took_external == 0 || (reads_at_malloc > reads_at_start && free_at_malloc >= floor_mark &&
                                     took_external <= static_cast<uword>(free_at_malloc - floor_mark)),
              "a sandbox's heap growth leaves the floor and the growth headroom free");
#elif defined(CXXV_HEAP_FLOOR)
  uword took = taken(before_old, before_external, heap);
  // (mark >= floor: the free heap was at or above the floor before, and is
  // at or above floor + headroom after.)
  CXXV_ASSERT(took == 0 || (free_before >= mark && took <= static_cast<uword>(free_before - mark)),
              "a sandbox's heap growth leaves the floor and the growth headroom free");
#else
  USE(taken);
  CXXV_ASSERT(accounting_ok(heap), "the external counter is the sum of the live registrations");
  CXXV_ASSERT(limits_ok(heap), "the limits stay within the quota");
  CXXV_ASSERT(bound_ok(heap), "the heap stays within its quota");
  CXXV_ASSERT(pages_ok(), "the spaces hold whole pages");
#endif
  exit(0);  // The modeled objects outlive the check.
}
