// Copyright (C) 2026 Toit contributors.

// The heap accounting of a process with a heap quota in the proved
// collector's configuration, by induction (docs/sandbox-guarantee.md, "Heap:
// the accounting invariant"; the invariant (A) to (D) and its slack are
// heap_quota.h's). TOIT_SANDBOX_RUST_GC (CMake on hosts, Kconfig on devices)
// defines TOIT_SANDBOX_COPYING_HEAP: the heap of an untrusted process (with
// TOIT_SANDBOX_GC=rust-inplace-all or Kconfig TOIT_SANDBOX_RUST_GC_ALL, of
// every process) is in the copying mode of src/sandbox_gc.cc, one space of
// whole pages that grows by a page (TwoSpaceHeap::copying_allocate_slow)
// within the heap's limit and the sandbox's room above the floor
// (TwoSpaceHeap::max_external_allocation), collected in place by the proved
// collector (verified/gc), and never uses the old space. heap_quota_step is
// the same step for the default build (the generational collector).
//
// THE COPYING MODE adds to the invariant:
//   (E) O = 0 and N >= TOIT_PAGE_SIZE: the old space has no chunk, the
//       copying space at least one page (the heap is built with its initial
//       page, heap_quota_run; the collector keeps at least one, below).
// This job is the inductive step: from ANY copying-mode heap state that
// satisfies (A) to (E) (symbolic page bytes, external bytes, limit, pending
// limit and quota, symbolic floor settings and copying-mode knobs, either
// policy kind), each public entry point that changes a counter keeps them.
// The entry points, by CXXV_HEAP_OPS (a bit mask; default all):
//   1  GROW: TwoSpaceHeap::copying_allocate (ObjectHeap::allocate_raw in the
//      copying mode): the bump in the window, and on a miss
//      copying_allocate_slow: the tail of the page before the spare page
//      reopened, the stress window moved on, or a new page (the system heap
//      or, for a trusted heap, the page pool) when max_external_allocation
//      leaves at least a page, else a collection is asked for;
//   2  EXTERNAL: Process::allocate_byte_array and allocate_string
//      (external), as in heap_quota_step; the header comes from the copying
//      space (GROW);
//   4  REFUND: VmFinalizerNode::free_external_memory, the variant the
//      proved collector's glue splits (external_memory, then
//      free_external_memory(memory, size): ObjectHeap::rust_gc_apply_verdicts'
//      FREE verdict and the heap's teardown), and ByteArray::neuter;
//   8  LIMIT: ObjectHeap::leave_primitive, update_pending_limit, and
//      ObjectHeap::gc: TwoSpaceHeap::collect by its contract H-GC-R (below),
//      then the pending limit, the limit of trusted heaps
//      (TwoSpaceHeap::rust_gc_adjust_limit) and L = M;
//   (RECEIVE, heap_quota_step's 16, runs in the default build only: its code
//      has no branch on the copying mode and reaches no allocation.)
// Also: a failed allocation (GROW, EXTERNAL) leaves the counters as they
// were (the out-of-memory clause of verified/core's ffi::Allocator).
// With generations (CMake TOIT_SANDBOX_RUST_GC_GEN, T1's E6 and T2, in force since 2026-12-19,
// verified/gc/GENERATIONAL.md 15.6 and 16.2; the jobs heap-quota-rust-gen-*, GROW
// only) also, from any generational state under H-GEN-FRESH (below): when
// the fresh page is refused (the system heap or the pool; where
// max_external_allocation leaves less than a page, or under the test knob,
// the tail is reopened before the page provider is asked) or the proved
// collector's tables for it are refused while the window is closed at the
// last old page's top and the object fits that page's tail, the allocation
// succeeds there; an object placed in an old page's tail sets the full
// collection owed (rust_gen_full_next_); no allocation clears it; a refused
// page or table growth records a refused page as the next collection's
// reason (rust_gc_why_ = WHY_NOPAGE: the full collection owed compacts,
// rust_sweep_decide); a reopened tail adds exactly the object to the used
// bytes (the closed bytes put back).
//
// Hypotheses (each used where named): the invariant (A) to (E) in the state
// before (the induction hypothesis); H-GC-R, the collection's contract:
// TwoSpaceHeap::collect keeps a non-empty set of whole pages: a subset of
// the copying space's pages (the compacting entry ensures `tn == 0 || 1 <=
// tn <= nf`; the sweeping one keeps every page of the table with its new
// top; the glue keeps pages 0..tn and at most page tn after a compaction,
// the pages with a non-zero top and at most one of top 0 after a sweep, and
// frees the others) or, in a VM built with TOIT_SANDBOX_RUST_GC_EVACUATE,
// after an evacuation, a set of pages of the table, which includes the pages
// the glue added before the call, each admitted while the heap's pages and
// external memory plus that page stayed within the quota: then the pages
// kept and the external memory before the collection are within the quota
// (sandbox_gc_sweep_verdicts' extension, (E0) and (S5); model-checked,
// gc-rebuild-*, bounded; in force since 2026-12-19); and refunds
// external memory only for registrations it ends (the FREE verdicts,
// ObjectHeap::rust_gc_apply_verdicts, by the sizes rust_gc_fill_nodes read;
// and, since branch proofs/uncharged-memory, the DELETE verdict of a
// callable finalizer node, whose destructor refunds its charge); in the
// hosts' evacuating build (-DTOIT_SANDBOX_RUST_GC_EVACUATE, the jobs
// heap-quota-rust-evac-*) its evacuation variant (the
// collection may keep a page more than before, within the quota: the stub
// below, verified/gc/EVACUATE.md 9.8);
// a refunded or
// transferred buffer is a live registration ((A)); H-CFG, H-SIM as in
// heap_quota_step; H-ROOM: the room the policy gives trusted heaps of the
// proved collector (rust_gc_trusted_room, a configuration value in KB) is at
// most INTPTR_MAX / 2 bytes (rust_gc_adjust_limit adds it to the heap's
// bytes; trusted heaps only). Stubs, outside the property: S1 Space::size by
// ghost counters (heap_quota.h), the page provider and the trusted heaps'
// page pool (one page or nothing), the proved collector's table reservation
// (malloc'ed tables outside the counters: any result), the diagnostics and
// knobs of src/sandbox_gc.cc (any value), memset (heap_quota_step's S6), the
// metadata tables on a scratch card. The functions under test are the VM's:
// src/heap.cc, src/process.cc, src/process.h, the extracted ones of
// heap_quota_step and TwoSpaceHeap::{process, copying_cut_window,
// copying_allocate_slow, rust_gc_adjust_limit}, and the glue's
// VmFinalizerNode::{free_external_memory, external_memory}.

#include "prelude.h"
#ifdef CXXV_ESP32_CONFIG
#include "device_esp32.h"
#endif
#include <string.h>
static void* clear_range(void* p, int, size_t) { return p; }
#define private public
#define protected public
#define memset clear_range
#include "heap.cc"
#include "process.cc"
#undef memset
#undef protected
#undef private

#ifndef TOIT_SANDBOX_RUST_GC
#error "heap_quota_rust is the TOIT_SANDBOX_RUST_GC configuration"
#endif
// The evacuation variant of H-GC-R (below) weakened by this many bytes: the
// finding heap-quota-rust-evac-slack (a page) shows that its quota disjunct
// is what keeps the bound.
#ifndef CXXV_HGCR_EV_SLACK
#define CXXV_HGCR_EV_SLACK 0
#endif

#include "rust_pool_knobs.h"  // src/: the declaration sandbox_gc.cc uses.

namespace toit {

// The helpers of src/sandbox_gc.cc that the extracted functions call: the
// diagnostics (counters nobody reads here), the knobs (any value), the
// trusted heaps' page pool and the proved collector's tables (below).
enum RustGcWhy {
  WHY_NONE, WHY_LIMIT, WHY_FLOOR, WHY_GROWTH, WHY_SOFT, WHY_NOPAGE,
  WHY_HARD, WHY_OOM, WHY_EXT, WHY_OTHER, WHY_COUNT
};
static std::atomic<uint32> rust_gc_tails_reopened{0};
static std::atomic<uint32> rust_gc_by_limit{0};
static std::atomic<uint32> rust_gc_by_floor{0};
static std::atomic<uint32> rust_gc_by_soft{0};
static std::atomic<uint32> rust_gc_by_growth{0};
static std::atomic<uint32> rust_gc_cross_requests{0};
static std::atomic<uint32> rust_gc_tab_soft[3];
static std::atomic<uint32> rust_pool_floor{0};
static std::atomic<uint32> rust_pool_rescued{0};
static std::atomic<uint32> rust_room_raised{0};
static std::atomic<int> rust_pool_size{0};
static RustPoolKnobs pool_knobs;  // src/rust_pool_knobs.h.
static const RustPoolKnobs& rust_pool_knobs() { return pool_knobs; }
static void rust_pool_trim(bool, std::atomic<uint32>*) {}
static bool rust_gc_cross_due() { return nondet_bool(); }
static bool rust_gc_collect_first(uword) { return nondet_bool(); }
static bool rust_gc_trusted_collect_first(int, uword, uword) { return nondet_bool(); }
// Whether the proved collector's tables for a page more were refused and are
// required (in the VM: a sandboxed heap; copying_allocate_slow asks only
// after rust_gc_reserve failed): no page is added then. Any answer.
static bool tables_refused = false;
static bool rust_gc_tables_optional(Process*) {
  bool optional = nondet_bool();
  if (!optional) tables_refused = true;
  return optional;
}
// The real one (the policy's kind, 0 to 2).
static int rust_gc_kind(Process* process) {
  if (process == null) return PrimitivePolicy::TRUSTED;
  int kind = process->policy()->kind();
  return (kind >= 0 && kind <= 2) ? kind : PrimitivePolicy::TRUSTED;
}
// H-ROOM: the configured room of trusted heaps.
static word rust_gc_trusted_room_for(int) {
  word room = nondet_word();
  CXXV_ASSUME(room <= INTPTR_MAX / 2);
  return room;
}
static Chunk* rust_pool_take(Space* owner);
#ifdef TOIT_SANDBOX_RUST_GC_GEN
// The generations' configuration (CMake TOIT_SANDBOX_RUST_GC_GEN; the jobs
// heap-quota-rust-gen-*): src/sandbox_gc.cc's reasons of a full collection,
// which copying_allocate_slow records.
enum {
  RUST_GEN_WHY_OFF, RUST_GEN_WHY_LIMIT, RUST_GEN_WHY_FREED, RUST_GEN_WHY_HARD, RUST_GEN_WHY_PAGE,
  RUST_GEN_WHY_FALLBACK
};
#endif

#define private public
#define protected public
#include "heap_quota.inc"
#include "heap_quota_copying.inc"
#include "heap_quota_rust.inc"
#undef protected
#undef private
}

using namespace toit;

GcMetadata GcMetadata::singleton_;
extern VM vm;
VM* VM::current_ = &vm;
extern Process sandbox;
extern Program image;

void Locker::enter() {}
void Locker::leave() {}

#define CXXV_NO_COLLECTOR
#include "heap_quota.h"

// (E).
static bool copying_ok() {
  return old_bytes == 0 && new_bytes >= static_cast<uword>(TOIT_PAGE_SIZE);
}

// The pages: the copying space's current page and the one a growth takes,
// real memory (the bump allocation writes the sentinel after the object and
// the external allocators the header at its start).
alignas(TOIT_PAGE_SIZE) static uword current_page[TOIT_PAGE_SIZE / sizeof(uword)];
alignas(TOIT_PAGE_SIZE) static uword new_page[TOIT_PAGE_SIZE / sizeof(uword)];
static Chunk* current_chunk;  // Typed objects (not placement in bytes: the list links are pointers).
static Chunk* new_chunk;
static Chunk* taken_chunk;
// Whether the page provider (or the pool) refused a page in this step.
static bool page_refused = false;
#ifdef TOIT_SANDBOX_RUST_GC_GEN
// rust_gen_active (src/sandbox_gc.cc: generations on for the heap now, from
// the old records; it changes only at a collection that ran): any value,
// the same throughout the step.
static bool gen_active = false;
#endif

namespace toit {
Chunk::Chunk(Space* owner, uword start, uword size)
    : owner_(owner), start_(start), end_(start + size), scavenge_pointer_(start_) {}

// The page provider (ObjectMemory::allocate_chunk) for the copying space:
// nothing, or one page, which copying_allocate_slow appends to the space
// (checked below: the ghost counter counts it when it is handed out).
static Chunk* hand_out_page(Space* owner, uword size) {
  CXXV_ASSERT(owner == heap_under_test->two_space_heap_.new_space() && size == static_cast<uword>(TOIT_PAGE_SIZE),
              "the copying space grows by whole pages");
  CXXV_ASSERT(taken_chunk == nullptr, "an allocation takes at most one page");
  if (nondet_bool()) {
    page_refused = true;
    return nullptr;
  }
  CXXV_ASSUME(size <= UINTPTR_MAX - new_bytes);
  new_bytes += size;
  new_chunk->owner_ = owner;
  taken_chunk = new_chunk;
  return taken_chunk;
}
Chunk* ObjectMemory::allocate_chunk(Space* owner, uword size) { return hand_out_page(owner, size); }
static Chunk* rust_pool_take(Space* owner) { return hand_out_page(owner, TOIT_PAGE_SIZE); }

// The proved collector's tables (TwoSpaceHeap::rust_gc_tables_, malloc'ed,
// outside the counters): any result.
// SemiSpace::flush (object_memory_copying.cc, not under test): the sentinel at
// the top of a non-empty space.
void SemiSpace::flush() {
  if (!is_empty()) write_sentinel_at(top_);
}

bool TwoSpaceHeap::rust_gc_reserve(uword) { return nondet_bool(); }
uword TwoSpaceHeap::rust_gc_table_words(uword) { return nondet_ulong(); }

#ifdef TOIT_SANDBOX_RUST_GC_GEN
// The generations' policy knobs read by copying_allocate_slow: whether they
// are on (above) and the young space's pages (from the old records and
// the TOIT_SANDBOX_GC_YOUNG_* knobs: any value).
bool TwoSpaceHeap::rust_gen_active() const { return gen_active; }
uword TwoSpaceHeap::rust_gen_young_pages() const { return nondet_ulong(); }
#endif

// H-GC-R. TwoSpaceHeap::collect in the copying mode: the proved collector
// keeps a non-empty subset of the pages (the glue SandboxRustCollector::
// collect on the collector's proved result `1 <= tn <= nf`, reviewed; a
// collection whose tables can't be had is skipped, nothing changes) and
// refunds the external memory of the registrations it ends (FREE
// verdicts; DELETE of a callable node, its destructor). The old space
// stays empty. THE HYPOTHESIS H-GC-R.
GcType TwoSpaceHeap::collect(bool) {
  CXXV_ASSERT(this == &heap_under_test->two_space_heap_ && copying_, "collect the copying heap under test");
  uword kept = nondet_ulong();
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  // H-GC-R's evacuation variant (verified/gc/EVACUATE.md 9.8, scope change 5;
  // in force since 2026-12-19): the hosts' evacuating build (CMake TOIT_SANDBOX_RUST_GC_EVACUATE).
  // An evacuation adds target pages before the call (SandboxRustCollector::
  // add_targets), each only while TwoSpaceHeap::rust_evac_room leaves a page:
  // with a quota M, the heap's pages and external memory plus that page at
  // most M (the floor only lowers the room); apply_sweep keeps a subset of the
  // table's pages, the added ones among them (an unused target page is
  // normally kept as the spare page). So the pages kept are at most the
  // pages before (no page added) or, with a page added, at most the pages
  // after the additions, whose sum with the external memory before the
  // collection's refunds is at most M (gc-rebuild-evac*: "quota: ..."). The
  // refunds below come after (they only lower the external memory).
  // THE HYPOTHESIS H-GC-R, EVACUATION VARIANT.
  CXXV_ASSUME(kept % TOIT_PAGE_SIZE == 0 && static_cast<uword>(TOIT_PAGE_SIZE) <= kept &&
              (kept <= new_bytes ||
               (process_heap_->max_heap_size_ > 0 &&
                static_cast<WideBytes>(kept) + registered <=
                    static_cast<WideBytes>(process_heap_->max_heap_size_) + CXXV_HGCR_EV_SLACK)));
#else
  CXXV_ASSUME(kept % TOIT_PAGE_SIZE == 0 && static_cast<uword>(TOIT_PAGE_SIZE) <= kept && kept <= new_bytes);
#endif
  new_bytes = kept;
  uword refund = nondet_ulong();
  CXXV_ASSUME(refund <= registered && refund <= static_cast<uword>(INTPTR_MAX));
  registered -= refund;
  process_heap_->unregister_external_allocation(static_cast<word>(refund));
  int type = nondet_int();
  CXXV_ASSUME(type == NEW_SPACE_GC || type == FULL_GC || type == COMPACTING_GC);
  return static_cast<GcType>(type);
}
}  // namespace toit

#ifndef CXXV_HEAP_OPS
#define CXXV_HEAP_OPS 15
#endif

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "counter width");
  PrimitivePolicy policy;
  ObjectHeap* heap = &sandbox.object_heap_;
  heap_under_test = heap;
  *const_cast<const PrimitivePolicy**>(&sandbox.policy_) = &policy;
  *const_cast<Program**>(&heap->program_) = &image;
  heap->owner_ = &sandbox;
  TwoSpaceHeap& space_heap = heap->two_space_heap_;
  space_heap.process_heap_ = heap;
  space_heap.program_ = &image;
  new (&space_heap.old_space_) OldSpace(&image, &space_heap);
  space_heap.spare_chunk_ = nullptr;
  new (&heap->registered_vm_finalizers_) FinalizerNodeFifo();
  scratch_metadata();
  uint16 classes[2];
  CXXV_ASSUME(Program::class_tag_from_class_bits(classes[0]) == BYTE_ARRAY_TAG &&
              Program::class_tag_from_class_bits(classes[1]) == STRING_TAG);
  image.class_bits = List<uint16>(classes, 2);
  image._builtin_class_ids[Program::byte_array_class_id_INDEX] = Smi::from(0);
  image._builtin_class_ids[Program::string_class_id_INDEX] = Smi::from(1);

  // The policy: a sandbox, or a trusted process with a heap cap (with the
  // proved collector for every process).
  policy.kind_ = nondet_bool() ? PrimitivePolicy::UNTRUSTED : PrimitivePolicy::TRUSTED;
#ifdef CXXV_ESP32_CONFIG
  cxxv_esp32_setup();
#else
  Flags::sandbox_heap_floor = nondet_int();
  Flags::sandbox_growth_headroom = nondet_int();
  Flags::sandbox_system_heap = nondet_int();
  simulated_sandbox_bytes = nondet_word();
  // H-CFG and H-SIM, as in heap_quota_step.
  CXXV_ASSUME(static_cast<int64>(Flags::sandbox_heap_floor) + Flags::sandbox_growth_headroom <= INTPTR_MAX);
  sandbox.simulated_heap_bytes_ = nondet_word();
  CXXV_ASSUME(0 <= sandbox.simulated_heap_bytes_ && sandbox.simulated_heap_bytes_ <= simulated_sandbox_bytes.load());
  CXXV_ASSUME(simulated_sandbox_bytes.load() <= INTPTR_MAX / 2);
#endif

  // The heap before: any copying-mode state that satisfies the invariant.
  word max = nondet_word();
  heap->max_heap_size_ = max;
  heap->limit_ = nondet_word();
  heap->pending_limit_ = nondet_word();
  old_bytes = 0;
  new_bytes = nondet_ulong();
  registered = nondet_ulong();
  heap->external_memory_.store(registered);
  heap->total_external_memory_.store(0);
  space_heap.total_bytes_allocated_.store(0);
  CXXV_ASSUME(limits_ok(heap) && bound_ok(heap) && pages_ok() && copying_ok());
  CXXV_ASSUME(accounting_ok(heap));
  const word count_limit = Smi::MAX_SMI_VALUE < INT32_MAX ? Smi::MAX_SMI_VALUE : INT32_MAX;
  heap->gc_count_ = nondet_int();
  heap->full_gc_count_ = nondet_int();
  heap->full_compacting_gc_count_ = nondet_int();
  CXXV_ASSUME(0 <= heap->gc_count_ && heap->gc_count_ <= count_limit && 0 <= heap->full_gc_count_ &&
              heap->full_gc_count_ <= count_limit && 0 <= heap->full_compacting_gc_count_ &&
              heap->full_compacting_gc_count_ <= count_limit);
  heap->retrying_primitive_ = nondet_bool();
  heap->allocation_failure_recoverable_ = nondet_bool();
  space_heap.large_allocation_failed_ = nondet_bool();
  space_heap.malloc_failed_ = nondet_bool();

  // The copying mode (TwoSpaceHeap::enable_copying_gc) and its state: the
  // current page (the last one of the space; its descriptor real, the other
  // pages only counted), the window in it, the reopenable tail, the knobs.
  space_heap.copying_ = true;
  space_heap.rust_inplace_ = nondet_bool();
  SemiSpace& space = space_heap.semi_space_;
  new (&space) SemiSpace(&image, nullptr);  // Its virtual functions (S8, heap_quota.h).
  new (&space.chunk_list_) ChunkList();
  current_chunk = new Chunk(&space, reinterpret_cast<uword>(current_page), TOIT_PAGE_SIZE);
  new_chunk = new Chunk(nullptr, reinterpret_cast<uword>(new_page), TOIT_PAGE_SIZE);
  CXXV_ASSUME(current_chunk != nullptr && new_chunk != nullptr);
  Chunk* current = current_chunk;
  space.chunk_list_.append(current);
  uword top_words = nondet_ulong();
  uword limit_words = nondet_ulong();
  const uword page_words = TOIT_PAGE_SIZE / WORD_SIZE;
  CXXV_ASSUME(top_words < limit_words && limit_words <= page_words);
  space.top_ = current->start() + top_words * WORD_SIZE;
  space.limit_ = current->start() + limit_words * WORD_SIZE;
  space_heap.copying_current_ = nondet_bool() ? current : nullptr;
  space_heap.copying_closed_used_ = nondet_ulong();
  space_heap.copying_stress_window_ = nondet_ulong();
  space_heap.copying_page_budget_ = nondet_ulong();
  space_heap.copying_pages_since_gc_ = nondet_ulong();
  if (nondet_bool()) {
    uword tail_words = nondet_ulong();
    CXXV_ASSUME(tail_words < page_words);
    space_heap.rust_tail_chunk_ = current;
    space_heap.rust_tail_top_ = current->start() + tail_words * WORD_SIZE;
  } else {
    space_heap.rust_tail_chunk_ = nullptr;
  }
  pool_knobs.pages = nondet_int();
  pool_knobs.floor_release = nondet_bool();
  pool_knobs.keep_hard = nondet_bool();
  pool_knobs.reserve = nondet_bool();
  rust_pool_size.store(nondet_int());
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  // The generations' state: any. H-GEN-FRESH (T2): with generations on and
  // no page taken since the last collection, the current page is the last
  // old page and the allocation window is closed at its top, with no
  // current chunk and no reopenable tail; or, after a reopening of that
  // tail, open over it with rust_gen_full_next_ set (not modelled: the flag
  // is set and the compiled function has no assignment of false;
  // reviewed). That rust_gen_fresh_page(null) establishes the closed window
  // is model-checked (gen-glue-fresh); that every other end of a collection
  // with generations active leaves a page taken (copying_pages_since_gc_ ==
  // 1: the spare page, the aged page, the fresh page) is gen-glue-full,
  // gen-glue-age and gen-glue-relink; that the state persists until the
  // next allocation (the writers of the window, copying_current_ and
  // rust_tail_chunk_; collect's sequencing, the skipped full collection
  // included) is reviewed only.
  space_heap.rust_gen_ = nondet_bool();
  gen_active = nondet_bool();
  space_heap.rust_gen_full_next_ = nondet_bool();
  space_heap.rust_gen_next_why_ = nondet_int();
  space_heap.rust_gen_test_limit_ = nondet_bool();
  space_heap.rust_gen_test_skip_ = nondet_bool();
  space_heap.rust_gen_tails_ = nondet_ulong();
  const bool gen_closed = space_heap.rust_gen_ && gen_active && space_heap.copying_pages_since_gc_ == 0;
  if (gen_closed) {
    space.limit_ = space.top_;
    space_heap.copying_current_ = nullptr;
    space_heap.rust_tail_chunk_ = nullptr;
  }
  const bool full_owed_before = space_heap.rust_gen_full_next_;
  const uword tail_bytes = current->end() - space.top_;
  // The reason of the next full collection recorded by the allocation path
  // (rust_gc_why_, read by rust_sweep_decide): any value before.
  int why_before = nondet_int();
  CXXV_ASSUME(0 <= why_before && why_before < WHY_COUNT);
  space_heap.rust_gc_why_ = static_cast<uint8>(why_before);
  // The used bytes as TwoSpaceHeap::new_space_used counts them (this
  // configuration has no fillers), in unsigned arithmetic: the closed
  // pages' bytes and the current page up to the top.
  const uword used_before = space_heap.copying_closed_used_ + (space.top_ - current->start());
#endif

  const uword before_new = new_bytes, before_external = heap->external_memory_.load();
  int operation = nondet_int();
  CXXV_ASSUME(0 <= operation && operation < 4 && ((CXXV_HEAP_OPS >> operation) & 1) != 0);
  if (false) {
#if CXXV_HEAP_OPS & 1
  } else if (operation == 0) {
    // GROW: a mutator allocation in the copying mode.
    uword size = nondet_ulong();
    CXXV_ASSUME(size >= static_cast<uword>(HeapObject::SIZE) && size % WORD_SIZE == 0);
    HeapObject* result = space_heap.copying_allocate(size);
    // The allocators' out-of-memory clause (verified/core ffi::Allocator:
    // a failed allocation leaves the heap view, its counters included).
    CXXV_ASSERT(result != null || (new_bytes == before_new && heap->external_memory_.load() == before_external),
                "a failed allocation leaves the counters as they were");
#ifdef TOIT_SANDBOX_RUST_GC_GEN
    // T2 with E6 (the young space starts on a fresh page; where it can't be
    // had the last old page's tail is reopened): a fresh page refused (the
    // heap's limit is the branch before the page provider; here the system
    // heap or the pool) while the window is closed at the last old page's
    // top and the object fits that page's tail: the object goes there.
    CXXV_ASSERT(!(gen_closed && page_refused && tail_bytes > size && result == null),
                "a refused fresh page reopens the last old page's tail when the object fits it");
    // The same where the proved collector's tables for a page more are
    // refused (a sandboxed heap: no page without them): the tail needs no
    // page and no table growth.
    CXXV_ASSERT(!(gen_closed && tables_refused && tail_bytes > size && result == null),
                "a refused table growth reopens the last old page's tail when the object fits it");
    // A refused page or table growth records a refused page as the reason,
    // the tail reopened or not: the full collection that follows is at a
    // bound and compacts (rust_sweep_decide's WHY_NOPAGE: gc-rebuild-sweep's
    // policy property, mutant gc-rebuild-sweep-nopage); it does not sweep
    // or evacuate (the system heap asked for target pages right after it
    // refused one).
    CXXV_ASSERT(!((page_refused && taken_chunk == nullptr) || tables_refused) || space_heap.rust_gc_why_ == WHY_NOPAGE,
                "a refused page or table growth makes the next full collection one at a bound");
    // A reopened tail (no page taken; the window was closed at the last old
    // page's top) adds exactly the object to the used bytes: the bytes
    // closed before the page request are put back.
    CXXV_ASSERT(!(gen_closed && result != null && taken_chunk == nullptr) ||
                    space_heap.copying_closed_used_ + (space.top_ - current->start()) == used_before + size,
                "a reopened tail adds exactly the object to the used bytes");
    // E6: an object placed in an old page (the window closed at its top, no
    // page taken) makes the next collection a full one.
    CXXV_ASSERT(!(gen_closed && result != null && taken_chunk == nullptr) || space_heap.rust_gen_full_next_,
                "an object placed in an old page's tail makes the next collection a full one");
    // The flag is never cleared by an allocation (only by a full collection
    // that ran, rust_gen_after_full).
    CXXV_ASSERT(!full_owed_before || space_heap.rust_gen_full_next_, "an allocation never clears the full collection owed");
#endif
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
      CXXV_ASSERT(result != null || (new_bytes == before_new && heap->external_memory_.load() == before_external),
                  "a failed allocation leaves the counters as they were");
    } else {
      bool force_external = nondet_bool();
      CXXV_ASSUME(force_external || length > ByteArray::max_internal_size_in_process());
      ByteArray* result = sandbox.allocate_byte_array(length, force_external);
      if (result != null) registered += static_cast<uword>(length);
      CXXV_ASSERT(result != null || (new_bytes == before_new && heap->external_memory_.load() == before_external),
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
  } else {
    CXXV_ASSUME(false);
  }

  // A page handed out went to the copying space (the ghost counter counted
  // it): it is the space's last page.
  CXXV_ASSERT(taken_chunk == nullptr || space.chunk_list_.last() == taken_chunk,
              "a page the copying space takes is added to it");
  CXXV_ASSERT(accounting_ok(heap), "the external counter is the sum of the live registrations");
  CXXV_ASSERT(limits_ok(heap), "the limits stay within the quota");
  CXXV_ASSERT(bound_ok(heap), "the heap stays within its quota");
  CXXV_ASSERT(pages_ok(), "the spaces hold whole pages");
  CXXV_ASSERT(copying_ok(), "the copying heap keeps no old space and at least one page");
  exit(0);
}
