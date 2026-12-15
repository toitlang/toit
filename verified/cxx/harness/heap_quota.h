// Copyright (C) 2026 Toit contributors.

// The heap accounting invariant of heap_quota_step and heap_quota_run
// (included after the VM sources and heap_quota.inc, the functions
// run.sh extracts from src/third_party/dartino/, objects_runtime.cc,
// heap_roots.cc and messaging.cc).
//
// THE COUNTERS of a process heap (ObjectHeap, generational collector, the
// default build: no TOIT_SANDBOX_COPYING_HEAP):
//   O = old_space_.size()        the bytes of the chunks on the old space's
//                                list (Space::size, object_memory.cc);
//   N = new_space()->size()      the same for the new space: its one chunk
//                                (the semi space never grows; a scavenge
//                                swaps in the spare page);
//   E = external_memory_         the external bytes charged to the heap;
//   R = reserved_heap_bytes()    O + N + E, saturated at UINTPTR_MAX;
//   L = limit_, P = pending_limit_, M = max_heap_size_ (the policy's
//                                max_heap_bytes, installed by the Process
//                                constructor; set_max_heap_size is denied
//                                to sandboxes, so M never changes).
// THE INVARIANT, for a heap with M > 0 (every sandbox whose launcher did not
// give the heap quota 0, "unlimited"):
//   (A) E is the sum of the accounting sizes of the live registrations:
//       the external byte arrays and strings with an active VM finalizer
//       (a byte array its external length, a string its length + 1, the
//       sizes VmFinalizerNode::free_external_memory refunds) and an
//       AllocationManager's buffer between its alloc and keep_result,
//       and every callable finalizer node (add_finalizer's Toit and weak
//       map nodes, CALLABLE_FINALIZER_NODE_BYTES each, from its constructor
//       to its destructor; since branch proofs/uncharged-memory)
//       (`registered` below);
//   (B) P <= M and L <= M;
//   (C) O + N + E <= max(M, TOIT_PAGE_SIZE) (so R does not saturate).
//   (D) O and N are page multiples (every chunk is).
// THE SLACK, exactly: max(0, TOIT_PAGE_SIZE - M), the initial page of a
// heap whose quota is below one page (32 KB on LP64, 4 KB on ILP32; the
// defaults are 64 MB and 128 KB). Since branch fix/receive-quota the
// Process constructor installs the capped limit (L = P) right after M;
// before, the ObjectHeap constructor's first limit (L = 2 pages, computed
// before M was installed) stayed in force until the first primitive
// returned or the first collection, and the slack was max(0, 2 pages - M)
// with L <= max(M, 2 pages) (docs/sandbox-guarantee.md section 7 item 15).
// Outside the counters, so outside the bound: the collector's per-heap
// spare page (TwoSpaceHeap::spare_chunk_, one page, taken by a
// scavenge when GcMetadata::large_heap_heuristics() > 60: the host default
// 100; the device default 0 uses the shared spare page), the chunk
// descriptors and page metadata, and the VM finalizer nodes of external
// objects (malloc; the callable nodes are charged since branch
// proofs/uncharged-memory).
//
// A message's out-of-line blocks, which the receiver's decoder adopts as
// external memory (MessageDecoder::register_external_allocations, from
// task_receive_message, main_arguments, spawn_arguments), are admitted
// like an external allocation (Process::adopt_external_allocations, since
// branch fix/receive-quota). Before, they were charged without a check:
// the jobs covered the receipt only under the hypothesis H-RECV that the
// blocks fit, and the finding job heap-quota-receive showed the violation
// without it (docs/sandbox-guarantee.md, section 7, item 14); both are
// gone, the mutant heap-quota-receive-unchecked takes the check out.

#pragma once

// The ghost state: the chunk bytes of the two spaces (S1), the sum of the
// live registrations (A), the pages the collector holds outside the
// counters (the per-heap spare page).
static uword old_bytes, new_bytes, registered, spare_bytes;
static ObjectHeap* heap_under_test;

static word quota_bound(word max) {
  const word page = static_cast<word>(TOIT_PAGE_SIZE);
  return max > page ? max : page;
}

// (A).
static bool accounting_ok(ObjectHeap* heap) {
  return heap->external_memory_.load() == registered;
}

// (B).
static bool limits_ok(ObjectHeap* heap) {
  word max = heap->max_heap_size_;
  return max > 0 && heap->pending_limit_ <= max && heap->limit_ <= max;
}

// O + N + E <= bound, as a mathematical sum (no wrapping).
#if CXXV_WORD_BITS == 32
typedef uint64 WideBytes;
#else
typedef unsigned __int128 WideBytes;
#endif
static bool within(ObjectHeap* heap, uword bound) {
  WideBytes sum = static_cast<WideBytes>(old_bytes) + new_bytes + heap->external_memory_.load();
  return sum <= bound;
}

// (C).
static bool bound_ok(ObjectHeap* heap) {
  return within(heap, static_cast<uword>(quota_bound(heap->max_heap_size_)));
}

// (D) The page counters count whole pages (every chunk is a page multiple:
// ObjectMemory::allocate_chunk rounds up).
static bool pages_ok() {
  return old_bytes % TOIT_PAGE_SIZE == 0 && new_bytes % TOIT_PAGE_SIZE == 0;
}

// A scratch object: every object an allocation returns (the bump
// allocators' results are never read back here), with the cards of its
// start in the metadata tables (S7).
alignas(TOIT_PAGE_SIZE) static uword scratch[256 / sizeof(uword)];
static uint8 scratch_starts[4], scratch_remembered[4];
static Chunk* const installed_chunk = reinterpret_cast<Chunk*>(scratch);

static void scratch_metadata() {
  uword card = reinterpret_cast<uword>(scratch) >> GcMetadata::CARD_SIZE_LOG_2;
  GcMetadata::singleton_.starts_bias_ = reinterpret_cast<uword>(scratch_starts) - card;
  GcMetadata::singleton_.remembered_set_bias_ = reinterpret_cast<uword>(scratch_remembered) - card;
}

// S1. Space::size (object_memory.cc) sums the chunk sizes on the space's
// list; the ghost counters are those sums, which the page provider's
// contract (S2) and the collector's (S5) update.
uword Space::size() const {
  const TwoSpaceHeap& heap = heap_under_test->two_space_heap_;
  if (this == &heap.old_space_) return old_bytes;
  CXXV_ASSERT(this == heap.new_space(), "read a space of the heap under test");
  return new_bytes;
}

static bool just_installed;  // S3: the next OldSpace::allocate is the retry.

#if defined(CXXV_ESP32_CONFIG) && defined(CXXV_HEAP_FLOOR)
// S9. The floor in the ESP32 configuration (heap_quota_step's
// ILP32-esp32 floor jobs). The free system heap is whatever
// heap_caps_get_free_size returns at each call (H-CAPS, device_esp32.h: other
// tasks allocate and free concurrently), so the property is per step: every
// page the heap installs leaves the floor plus the growth headroom free in
// the free system heap the VM read for it, the last read before the
// installation (TwoSpaceHeap::max_external_allocation's
// Process::sandbox_heap_room), which must be one of this operation.
static bool floor_checked;
static word floor_mark;
static unsigned reads_at_start;
static void floor_step(uword size) {
  if (!floor_checked) return;
  CXXV_ASSERT(cxxv_free_reads > reads_at_start && cxxv_last_free_read >= floor_mark &&
              size <= static_cast<uword>(cxxv_last_free_read - floor_mark),
              "a sandbox's heap growth leaves the floor and the growth headroom free");
}
#endif

// S2. The page provider and the chunk installer (ObjectMemory::allocate_chunk,
// Space::append, OldSpace::use_whole_chunk; old-chunk-install proves the
// installer): null, or one chunk of exactly `size` bytes (a page multiple:
// promotion_chunk_size rounds) appended to the old space, its window the
// chunk less the sentinel word.
Chunk* OldSpace::allocate_and_use_chunk(uword size) {
  CXXV_ASSERT(size != 0 && size % TOIT_PAGE_SIZE == 0, "install whole pages");
  if (nondet_bool()) return nullptr;
#if defined(CXXV_ESP32_CONFIG) && defined(CXXV_HEAP_FLOOR)
  floor_step(size);
#endif
  CXXV_ASSUME(size <= UINTPTR_MAX - old_bytes);
  old_bytes += size;
  just_installed = true;
  used_ += size - WORD_SIZE;
  return installed_chunk;
}

// S3. OldSpace::allocate (object_memory_mark_sweep.cc): a bump in the
// window, or a region of the free list (both in chunks the space already
// has: no counter changes; the free-list-* jobs), or, when both miss,
// allocate_in_new_chunk (the function under test) after the free list
// flushed the window. Here the miss is a nondeterministic choice (a superset
// of the real body's paths). allocate_in_new_chunk's retry right after an
// installation is a bump in the new window, which holds the object
// (old-chunk-expansion checks that the installed window has room for it).
uword OldSpace::allocate(uword size) {
  if (just_installed) {
    just_installed = false;
    return reinterpret_cast<uword>(scratch);
  }
  if (nondet_bool()) return nondet_bool() ? 0 : reinterpret_cast<uword>(scratch);
  top_ = 0;
  limit_ = 0;
  return allocate_in_new_chunk(size);
}

// S4. The new space's bump allocation (object_memory_copying.cc) in its one
// chunk: 0 or an object; the chunk list does not change.
static bool semi_space_fails;
uword SemiSpace::allocate(uword size) {
  if (semi_space_fails || nondet_bool() || size > sizeof(scratch)) return 0;
  return reinterpret_cast<uword>(scratch);
}

// S8. The new space takes the initial chunk (object_memory_copying.cc:
// append, window, owner).
SemiSpace::SemiSpace(Program* program, Chunk* chunk)
    : Space(program, CANNOT_RESIZE, NEW_SPACE_PAGE) {
  if (!chunk) return;
  CXXV_ASSUME(chunk->size() <= UINTPTR_MAX - new_bytes);
  new_bytes += chunk->size();
}

#ifndef CXXV_NO_COLLECTOR
// S5. The collector (TwoSpaceHeap::collect_new_space: scavenge, and the
// old-space collections it starts; trusted, see verified/gc and the gc-*
// jobs). Its contract, the HYPOTHESIS H-GC of the jobs:
//   (i)   the new space keeps its chunk (the to-space is the spare page,
//         swapped with the from-space: swap_semi_spaces);
//   (ii)  the old space gets pages only by promotion through
//         OldSpace::allocate (allocate_in_new_chunk within
//         max_external_allocation), each an atomic step that the GROW
//         job covers from any state;
//   (iii) otherwise it only releases whole chunks (sweep, compaction);
//   (iv)  external memory is only refunded, by the finalizers of dead
//         registrations (VmFinalizerNode::free_external_memory: the
//         gc-external-finalizer jobs) and the destructors of the callable
//         nodes it deletes;
//   (v)   it may take the per-heap spare page (outside the counters).
GcType TwoSpaceHeap::collect_new_space(bool try_hard) {
  CXXV_ASSERT(this == &heap_under_test->two_space_heap_, "collect the heap under test");
  // (ii): the promotions are heap_quota_step's GROW step (each from any
  // state, during the collection as well), not repeated here.
  old_space_.top_ = 0;
  old_space_.limit_ = 0;
  uword released = nondet_ulong();
  CXXV_ASSUME(released <= old_bytes && released % TOIT_PAGE_SIZE == 0);
  old_bytes -= released;
  uword refund = nondet_ulong();
  CXXV_ASSUME(refund <= registered && refund <= static_cast<uword>(INTPTR_MAX));
  registered -= refund;
  process_heap_->unregister_external_allocation(static_cast<word>(refund));
  if (spare_chunk_ == null && nondet_bool()) {
    spare_bytes = TOIT_PAGE_SIZE;
    spare_chunk_ = installed_chunk;
  }
  int type = nondet_int();
  CXXV_ASSUME(type == NEW_SPACE_GC || type == FULL_GC || type == COMPACTING_GC);
  return static_cast<GcType>(type);
}
#endif

// The external byte array or string that a registration of `size`
// accounting bytes is attached to: a header in `storage` (as the decoder
// and the allocators make it), its finalizer bit set.
static HeapObject* external_key(uword* storage, bool string, word size, uint8* memory) {
  auto key = HeapObject::from_address(reinterpret_cast<uword>(storage));
  key->_set_header(Smi::from(3), string ? STRING_TAG : BYTE_ARRAY_TAG);
  if (string) {
    auto s = String::cast(key);
    s->_set_external_length(size - 1);
    s->_set_external_address(memory);
  } else {
    ByteArray::cast(key)->_initialize_external_memory(size, memory, false);
  }
  key->set_has_active_finalizer();
  return key;
}
