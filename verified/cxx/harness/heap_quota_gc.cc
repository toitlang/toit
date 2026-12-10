// Copyright (C) 2026 Toit contributors.

// The default build's collection and the heap quota's counters
// (docs/sandbox-guarantee.md, 1.2 "heap jobs", hypothesis H-GC): a collection
// changes the counters of the accounting invariant (heap_quota.h: O, N, E,
// L, P, M) only through the steps the heap jobs prove, by exactly what
// those steps do, and keeps the invariant. The code under test is the REAL
// driver: src/third_party/dartino/two_space_heap.cc (a copy whose includes
// name src/, extracted by mc-mutants/heap-quota-gc.sh: collect_new_space,
// do_scavenge, swap_semi_spaces, the ScavengeVisitor's scavenge_root and
// clone_into_space, collect_old_space_if_needed, and, in heap-quota-gc-old,
// collect_old_space, perform_garbage_collection, sweep_heap, compact_heap),
// ObjectHeap::gc with the limit, refund and size functions it uses
// (heap.cc), the spaces' chunk lists (Space::size, Space::append,
// SemiSpace's constructor, append, allocate, flush, used, remove_chunk,
// take_survivors, Space::~Space, free_all_chunks), ObjectMemory::
// take_spare_chunk and free_chunk, and OldSpace::mark_chunk_ends_free (its
// free-list and metadata calls renamed to no-ops).
// Two entries (CXXV_GC_OLD):
//   heap-quota-gc-old       TwoSpaceHeap::collect_old_space (mark-sweep or
//                           compaction) alone;
//   heap-quota-gc-scavenge  ObjectHeap::gc (scavenge, then the old-space
//                           collection if needed, then the limits), the
//                           old-space collection by S11, the contract
//                           heap-quota-gc-old proves (CXXV_GC_OLD_BY_CONTRACT).
//
// The heap before: ANY state satisfying the invariant (A)-(D) (the old
// space's chunks, any page multiples, sum to memory that exists), with
// CXXV_OLD_CHUNKS chunks in the old space, the new space's one chunk of one
// page holding CXXV_OBJECTS objects (two root slots, each a Smi or one of
// them), any limits L, P <= M, the external bytes CXXV_REGISTRATIONS
// refundable registrations plus any rest; the per-heap spare page null or
// one page, the VM-wide spare one page, above or below the pages allocated
// later; any heuristics (large_heap_heuristics, water mark, promotion
// failure, large allocation failure, try_hard, force_compact).
//
// Properties (each its own message; mutants in mc-mutants/heap-quota-gc.sh):
//   NEW    scavenge: the new space ends with exactly one chunk of one page,
//          the to-space's, not the from-space's; old: the new space keeps
//          its chunk;
//   PAGES  the heap holds no page outside its spaces but the spare: every
//          chunk alive after the collection is on the old or the new space,
//          or is the per-heap or the VM-wide spare (one page each), and
//          every chunk so held is alive; the old space's chunks are those it
//          had plus those installed, less those freed, and O changes by
//          exactly those bytes;
//   EXT    the external bytes change exactly by the refunds of dead
//          registrations;
//   TYPE   scavenge: a collection that freed old-space pages reports an
//          old-space collection (ObjectHeap::gc then installs the limits of
//          one); old: it reports FULL_GC or COMPACTING_GC and clears the
//          promotion failure;
//   INV    the invariant (A)-(D) holds after the collection (after
//          ObjectHeap::gc's limits in the scavenge families).
// The failure paths are among the nondeterministic choices: a page that
// can't be had (S2 null: the per-heap spare page, the devices' candidate),
// a promotion that fails (S3': no room, no page, a promotion failure from
// before; the object goes to the to-space and an old-space collection
// follows), an empty new space (the old-space-only collection).
//
// The stubs, and what each may do. By the access check
// (counter-access-check.sh, check.sh section counter-access) the counters
// are written only by the functions counter-access.txt lists, and those are
// called only as it lists: outside the code under test, a collection can
// reach a counter write only through GROW (OldSpace::allocate_in_new_chunk,
// called only by OldSpace::allocate; heap-quota-grow proves it from any
// state satisfying the invariant), REFUND (Process::
// unregister_external_allocation, through VmFinalizerNode::
// free_external_memory; heap-quota-refund) and the sweep's chunk release
// (OldSpace::sweep, called only by sweep_heap). So a stub of an inner loop
// may do GROW steps and REFUND steps, and nothing else to the counters; here
// at most CXXV_GROWS GROW steps from the inner loops, one promotion per
// object and one refund per registration in a collection (bounds):
//   S1  Chunk's constructor, destructor and set_owner: the descriptor, no
//       metadata (gc-chunk-lifecycle, gc-chunk-insert, gc-metadata-*);
//   S2  ObjectMemory::allocate_chunk (the per-heap spare page, the devices'
//       candidate): null, or a new chunk of the size asked (gc-host-pages,
//       gc-chunk-lifecycle), backed by a harness pool slot;
//   S3  OldSpace::allocate: a bump or free-list hit (no counter change;
//       free-list-* jobs), or allocate_in_new_chunk after the window's flush;
//       its retry right after an installation hits (old-chunk-expansion), as
//       heap_quota.h S3;
//   S3' OldSpace::allocate_in_new_chunk, GROW, by what heap-quota-grow proves
//       of it: a failure changes no counter, a success installs one chunk of
//       whole pages that keeps the invariant;
//   S4  OldSpace::use_whole_chunk, flush, start/end_scavenge,
//       complete_scavenge, visit_remembered_set, SemiSpace::complete_scavenge,
//       clear_free_list, zap_object_starts, Space::clear_mark_bits,
//       iterate_objects (of the new space), FixPointersVisitor::do_roots,
//       iterate_finalization_roots, MarkingStack::process: the window, the
//       promoted track, the drains, the marks and the pointer fixing, no
//       counter (old-chunk-install, gc-scavenge-phases, gc-mark-*,
//       gc-compaction-fix-roots); the drains' promotions are the roots'
//       (below), the marking may do a GROW step;
//   S5  ObjectHeap::iterate_roots: with the scavenger, the real
//       ScavengeVisitor::do_roots on the two root slots (every promotion is
//       the real scavenge_root's, through S3); otherwise nothing;
//   S6  the finalizer passes: callbacks and queue may do a GROW step; every
//       pass refunds each dead registration once, by the real
//       ObjectHeap::unregister_external_allocation (the VM finalizers'
//       buffers: REFUND, heap-quota-refund, gc-external-finalizer for the
//       key's death; the callable nodes the callback passes delete, their
//       destructors: NODE, heap-quota-node);
//   S7  compute_compaction_destinations: any value; the compaction
//       (CompactingVisitor over the old space): each chunk's compaction top
//       its start (emptied) or its usable end (full), any used total
//       (gc-compaction-*); the real mark_chunk_ends_free then frees the
//       emptied ones;
//   S8  OldSpace::sweep: each chunk kept, or unlinked and freed whole, any
//       used total at most the kept chunks' bytes (gc-sweep-chunk);
//   S9  HeapObject::size: two words (gc-object-size); the objects sit in
//       the from-space chunk's pool slot, so promotions and copies are real
//       memory operations;
//   S10 Locker, OS::get_monotonic_time: nothing;
//   S11 (scavenge families) collect_old_space by heap-quota-gc-old.
// Not modelled: the sandbox's room above the floor (TwoSpaceHeap::
// max_external_allocation with no owner; the room only lowers the GROW
// step's limit, heap-quota-floor-*); TOIT_DEBUG validation and tracing.


#include "prelude.h"
#include <string.h>
#ifdef TOIT_FREERTOS
// The devices' Mutex is FreeRTOS's semaphore; the job takes the hosts'
// declaration (Locker is a stub, S10), as gc_spare_selection.cc does.
#undef TOIT_FREERTOS
#include "mutex.h"
#define TOIT_FREERTOS
#endif
#define private public
#define protected public
#include "two_space_heap.inc"
#undef protected
#undef private

namespace toit {
// The free-list and metadata calls of mark_chunk_ends_free (renamed by the
// extraction): no counter (S4).
static void harness_add_region(FreeList*, uword, uword) {}
static void harness_initialize_starts(Chunk*, uword) {}
static void harness_initialize_remembered(Chunk*, uword) {}
#define private public
#define protected public
#include "heap_quota_gc.inc"
#undef protected
#undef private
}

using namespace toit;

GcMetadata GcMetadata::singleton_;
extern ObjectHeap gc_heap;
extern Program image;
extern Mutex spare_mutex;

static TwoSpaceHeap* const two = &gc_heap.two_space_heap_;
static OldSpace* const old_space = &gc_heap.two_space_heap_.old_space_;

// The invariant of heap_quota.h, (A)-(D), with O and N as the code counts
// them (Space::size, real, over the real chunk lists) instead of
// heap_quota.h's ghosts (whose stubs of the chunk lists this job replaces
// by the real code; heap_quota.h is not included for that reason).
static uword registered;  // (A): the sum of the live registrations.
#if CXXV_WORD_BITS == 32
typedef uint64 WideBytes;
#else
typedef unsigned __int128 WideBytes;
#endif
static word quota_bound(word max) {
  const word page = static_cast<word>(TOIT_PAGE_SIZE);
  return max > page ? max : page;
}
static uword old_size() { return old_space->size(); }
static uword new_size() { return two->new_space()->size(); }
// O + N + E + extra <= max(M, page), as a mathematical sum.
static bool heap_within(uword extra) {
  WideBytes sum = static_cast<WideBytes>(old_size()) + new_size() + gc_heap.external_memory_.load() + extra;
  return sum <= static_cast<WideBytes>(static_cast<uword>(quota_bound(gc_heap.max_heap_size_)));
}
static bool invariant() {
  ObjectHeap* heap = &gc_heap;
  word max = heap->max_heap_size_;
  return heap->external_memory_.load() == registered &&                                   // (A)
         max > 0 && heap->pending_limit_ <= max && heap->limit_ <= max &&                  // (B)
         heap_within(0) &&                                                                 // (C)
         old_size() % TOIT_PAGE_SIZE == 0 && new_size() % TOIT_PAGE_SIZE == 0;             // (D)
}

// The pages: a pool of chunk-sized backings (the objects and sentinels the
// real code writes land in them; a chunk claims its full size, the code
// touches only the first words).
// The counts of a job (constants: symbolic counts make the lists' shapes
// symbolic, which ESBMC 8.6 ran out of memory on): the old space's chunks
// before, the new space's objects, the inner loops' GROW steps, the
// refundable registrations.
#ifndef CXXV_OLD_CHUNKS
#define CXXV_OLD_CHUNKS 1
#endif
#ifndef CXXV_OBJECTS
#define CXXV_OBJECTS 1
#endif
#ifndef CXXV_GROWS
#define CXXV_GROWS 0
#endif
#ifndef CXXV_REGISTRATIONS
#define CXXV_REGISTRATIONS 1
#endif
static_assert(CXXV_OLD_CHUNKS <= 2 && CXXV_OBJECTS <= 2 && CXXV_GROWS <= 2 && CXXV_REGISTRATIONS <= 2, "bounds");
// The pool's slots, in increasing address order: the from-space's chunk,
// the VM-wide spare (low), the per-heap spare, the one fresh page a
// collection may get from S2 (the per-heap spare page or the devices'
// candidate: S2 is asked for a second only after the first failed), the
// old chunks and the GROW steps' chunks (dynamic), the VM-wide spare
// (high). The pages whose memory the code writes (sentinels, copies: the
// new space's and the to-space's) have constant slots (ESBMC 8.6 makes an
// invalid pointer of an integer address into a slot of symbolic index).
static const unsigned SLOT_FROM = 0, SLOT_SHARED_LOW = 1, SLOT_PER_HEAP = 2, SLOT_FRESH = 3, FIRST_DYNAMIC = 4;
static const unsigned POOL = FIRST_DYNAMIC + CXXV_OLD_CHUNKS + CXXV_OBJECTS + CXXV_GROWS + 1;
static const unsigned SLOT_SHARED_HIGH = POOL - 1;
static const unsigned POOL_WORDS = 4 + 4 * CXXV_OBJECTS;
// The new space's objects: two words each (a promotion's or copy's memcpy
// of a constant size; the inner loops' GROW steps take any size).
static const uword OBJECT_SIZE = 2 * WORD_SIZE;
static uword pool[POOL][POOL_WORDS];
static Chunk* chunks[POOL];   // The descriptor of each pool slot, or null.
static bool alive[POOL];       // Allocated and not freed.
static bool before_old[POOL];  // On the old space before the collection.
static bool installed[POOL];   // Installed in the old space by the collection.
static unsigned next_dynamic = FIRST_DYNAMIC;
static uword installed_bytes, freed_old_bytes;

// The pool slot of a chunk, from its start address (every chunk is a pool
// slot's: S2).
static unsigned slot_of(Chunk* chunk) {
  uword offset = chunk->start() - reinterpret_cast<uword>(pool);
  unsigned i = static_cast<unsigned>(offset / sizeof(pool[0]));
  CXXV_ASSERT(offset % sizeof(pool[0]) == 0 && i < POOL && chunks[i] == chunk, "a chunk of the pool");
  return i;
}

// A chunk in slot i (not used before).
static Chunk* chunk_at(unsigned i, Space* owner, uword size) {
  CXXV_ASSUME(chunks[i] == null);
  Chunk* chunk = new Chunk(owner, reinterpret_cast<uword>(pool[i]), size);
  chunks[i] = chunk;
  alive[i] = true;
  return chunk;
}
// A chunk in the next dynamic slot.
static Chunk* new_chunk(Space* owner, uword size) {
  CXXV_ASSUME(next_dynamic < SLOT_SHARED_HIGH);
  return chunk_at(next_dynamic++, owner, size);
}

namespace toit {

// S1.
Chunk::Chunk(Space* owner, uword start, uword size)
    : owner_(owner), start_(start), end_(start + size), scavenge_pointer_(start) {}
Chunk::~Chunk() {
  unsigned i = slot_of(this);
  CXXV_ASSERT(alive[i], "free a live chunk once");
  alive[i] = false;
  if (before_old[i] || installed[i]) freed_old_bytes += size();
}
void Chunk::set_owner(Space* value) { owner_ = value; }

// S2 (the collection asks it only for the per-heap spare page and, on
// devices, take_spare_chunk's candidate; the old space's pages come from
// S3').
Chunk* ObjectMemory::allocate_chunk(Space* owner, uword size) {
  if (nondet_bool()) return null;
  return chunk_at(SLOT_FRESH, owner, size);
}

// S3'. OldSpace::allocate_in_new_chunk, the GROW step, by what heap-quota-grow
// proves of it from any state satisfying the invariant (its real body,
// promotion_chunk_size and allocate_and_use_chunk, is that job's code under
// test): it fails without a counter change (a promotion failure from before,
// no room, no page: promotion_failed_ set, malloc_failed_ perhaps), or it
// installs one chunk of whole pages in the old space (Space::append, real)
// that keeps the invariant, and the retry allocates in its window.
uword OldSpace::allocate_in_new_chunk(uword size) {
  if (promotion_failed_ || nondet_bool()) {
    if (nondet_bool()) heap_->report_malloc_failed();
    set_promotion_failed(true);
    return 0;
  }
  uword pages = nondet_ulong();
  CXXV_ASSUME(pages >= 1 && pages <= UINTPTR_MAX / TOIT_PAGE_SIZE);
  uword chunk_size = pages * TOIT_PAGE_SIZE;
  CXXV_ASSUME(heap_within(chunk_size));
  Chunk* chunk = new_chunk(this, chunk_size);
  installed[slot_of(chunk)] = true;
  installed_bytes += chunk_size;
  append(chunk);
  use_whole_chunk(chunk);
  return allocate(size);
}

// S3.
static bool just_installed;
static uword promoted_scratch[4][4];
static unsigned promoted_count;
static uword scratch_object() {
  CXXV_ASSUME(promoted_count < 4);
  return reinterpret_cast<uword>(promoted_scratch[promoted_count++]);
}
uword OldSpace::allocate(uword size) {
  if (just_installed) {
    just_installed = false;
    return scratch_object();
  }
  if (nondet_bool()) return nondet_bool() ? 0 : scratch_object();
  top_ = 0;
  limit_ = 0;
  return allocate_in_new_chunk(size);
}

// S4.
void OldSpace::use_whole_chunk(Chunk* chunk) {
  top_ = chunk->start();
  limit_ = top_ + chunk->size() - WORD_SIZE;
  used_ += chunk->size() - WORD_SIZE;
  just_installed = true;
}
void OldSpace::flush() {
  if (top_ != 0) {
    used_ -= limit_ - top_;
    top_ = 0;
    limit_ = 0;
  }
}
static bool scavenging;
void OldSpace::start_scavenge() { tracking_allocations_ = true; scavenging = true; }
void OldSpace::end_scavenge() { tracking_allocations_ = false; scavenging = false; }
bool OldSpace::complete_scavenge(ScavengeVisitor*) { flush(); return false; }
void OldSpace::visit_remembered_set(ScavengeVisitor*) {}
bool SemiSpace::complete_scavenge(ScavengeVisitor*) { return false; }
void OldSpace::clear_free_list() {}
void OldSpace::zap_object_starts() {}
void Space::clear_mark_bits() {}
void FixPointersVisitor::do_roots(Object**, word) {}
void ObjectHeap::iterate_finalization_roots(RootCallback*) {}

// The inner loops' GROW steps (at most CXXV_GROWS per collection).
static unsigned grow_budget = CXXV_GROWS;
static void maybe_grow() {
  if (grow_budget == 0 || !nondet_bool()) return;
  grow_budget--;
  uword size = nondet_ulong();
  CXXV_ASSUME(size >= 2 * WORD_SIZE && size <= 4 * TOIT_PAGE_SIZE && size % WORD_SIZE == 0);
  old_space->allocate(size);
}
void MarkingStack::process(RootCallback*, Space*, Space*) { maybe_grow(); }

// S5.
#ifndef CXXV_ROOTS
#define CXXV_ROOTS 2
#endif
static_assert(1 <= CXXV_ROOTS && CXXV_ROOTS <= 2, "bounds");
static Object* roots[CXXV_ROOTS];
void ObjectHeap::iterate_roots(RootCallback* visitor) {
  CXXV_ASSERT(this == &gc_heap, "the roots of the heap under test");
  if (scavenging) visitor->do_roots(roots, CXXV_ROOTS);
}

// S6.
static uword registration[2];  // The first CXXV_REGISTRATIONS are refundable.
static bool live[2];
static uword refunded;
// Each pass refunds dead registrations once: the VM finalizers' external
// buffers, and (since branch proofs/uncharged-memory) the callable nodes
// the callback passes delete (their destructors' refunds).
static void refund_in_pass(ObjectHeap* heap) {
  for (unsigned i = 0; i < CXXV_REGISTRATIONS; i++) {
    if (live[i] && nondet_bool()) {
      live[i] = false;
      registered -= registration[i];
      refunded += registration[i];
      heap->unregister_external_allocation(static_cast<word>(registration[i]));
    }
  }
}
void ObjectHeap::process_registered_callback_finalizers(RootCallback*, LivenessOracle*) {
  maybe_grow();
  refund_in_pass(this);
}
void ObjectHeap::process_finalizer_queue(RootCallback*, LivenessOracle*) {
  maybe_grow();
  refund_in_pass(this);
}
void ObjectHeap::process_registered_vm_finalizers(RootCallback*, LivenessOracle*) {
  refund_in_pass(this);
}

// S7.
word OldSpace::compute_compaction_destinations() { return nondet_word(); }
CompactingVisitor::CompactingVisitor(Program* program, OldSpace* space, FixPointersVisitor* fix)
    : HeapObjectVisitor(program),
      used_(0),
      dest_(space->chunk_list_begin(), space->chunk_list_end()),
      fix_pointers_visitor_(fix) {}
uword CompactingVisitor::visit(HeapObject*) { return 0; }
void Space::iterate_objects(HeapObjectVisitor* visitor, LivenessOracle*) {
  if (this != old_space) return;  // The new space's pointer fixing (S4).
  uword used = 0;
  for (auto chunk : chunk_list_) {
    bool emptied = nondet_bool();
    chunk->set_compaction_top(emptied ? chunk->start() : chunk->usable_end());
    if (!emptied) used += chunk->size() - WORD_SIZE;
  }
  uword reported = nondet_ulong();
  CXXV_ASSUME(reported <= used);
  static_cast<CompactingVisitor*>(visitor)->used_ = reported;
}

// S8.
uword OldSpace::sweep() {
  uword kept = 0;
  Chunk* chunk = chunk_list_.first();
  while (chunk != null) {
    auto next_element = chunk->next();
    Chunk* next = next_element == &chunk_list_.anchor_ ? null : next_element->container();
    if (nondet_bool()) {
      chunk_list_.unlink(chunk);
      ObjectMemory::free_chunk(chunk);
    } else {
      kept += chunk->size();
    }
    chunk = next;
  }
  uword used = nondet_ulong();
  CXXV_ASSUME(used <= kept);
  return used;
}

#ifdef CXXV_GC_OLD_BY_CONTRACT
// S11. The old-space collection (collect_old_space with
// perform_garbage_collection, sweep_heap and compact_heap) by what
// heap-quota-gc-old proves of it, from any state satisfying the invariant:
// it frees any of the old space's chunks (whole: unlinked, then freed), may
// do GROW steps and refund dead registrations, leaves the new space as it
// was, clears the promotion failure and reports FULL_GC or COMPACTING_GC
// (its PAGES, EXT, NEW and TYPE properties; the invariant follows).
static void refund_dead_registrations() {
  for (unsigned i = 0; i < CXXV_REGISTRATIONS; i++) {
    if (live[i] && nondet_bool()) {
      live[i] = false;
      registered -= registration[i];
      refunded += registration[i];
      gc_heap.unregister_external_allocation(static_cast<word>(registration[i]));
    }
  }
}
GcType TwoSpaceHeap::collect_old_space(bool) {
  old_space_.sweep();
  maybe_grow();
  refund_dead_registrations();
  uword used = nondet_ulong();
  CXXV_ASSUME(used <= old_space_.size());
  old_space_.set_used(used);
  old_space_.set_promotion_failed(false);
  return nondet_bool() ? FULL_GC : COMPACTING_GC;
}
#endif

// S9.
word HeapObject::size(Program*) const { return OBJECT_SIZE; }

// S10.
void Locker::enter() {}
void Locker::leave() {}
int64 OS::get_monotonic_time() { return 0; }
// Not reached (the heap has no owner: TwoSpaceHeap::max_external_allocation
// is the heap's limit alone, which the room only lowers).
word Process::sandbox_heap_room() {
  CXXV_ASSERT(false, "the heap under test has no owner");
  return 0;
}

}  // namespace toit

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "counter width");
  ObjectHeap* heap = &gc_heap;
  heap->owner_ = null;
  heap->mutex_ = &spare_mutex;
  two->process_heap_ = heap;
  two->program_ = &image;
  two->spare_chunk_ = null;
  two->large_allocation_failed_ = nondet_bool();
  two->malloc_failed_ = false;
  GcMetadata::singleton_.lowest_address_ = 0;
  GcMetadata::singleton_.heap_extent_ = 0;
  GcMetadata::singleton_.large_heap_heuristics_ = nondet_int();
  ObjectMemory::spare_chunk_mutex_ = &spare_mutex;
#ifndef TOIT_FREERTOS
  Flags::tracegc = false;  // (a constant false on devices)
#endif
  // The collection counts (statistics), in their range (ObjectHeap::
  // next_gc_count wraps at the limit).
  const word count_limit = Smi::MAX_SMI_VALUE < INT32_MAX ? Smi::MAX_SMI_VALUE : INT32_MAX;
  heap->gc_count_ = nondet_int();
  heap->full_gc_count_ = nondet_int();
  heap->full_compacting_gc_count_ = nondet_int();
  CXXV_ASSUME(0 <= heap->gc_count_ && heap->gc_count_ <= count_limit &&
              0 <= heap->full_gc_count_ && heap->full_gc_count_ <= count_limit &&
              0 <= heap->full_compacting_gc_count_ && heap->full_compacting_gc_count_ <= count_limit);

  // The limits (B) and the external bytes (A).
  word max = nondet_word();
  heap->max_heap_size_ = max;
  heap->limit_ = nondet_word();
  heap->pending_limit_ = nondet_word();
  CXXV_ASSUME(max > 0 && heap->limit_ <= max && heap->pending_limit_ <= max);
  uword rest = nondet_ulong();
  WideBytes external = rest;
  for (unsigned i = 0; i < CXXV_REGISTRATIONS; i++) {
    registration[i] = nondet_ulong();
    live[i] = true;
    CXXV_ASSUME(registration[i] <= static_cast<uword>(INTPTR_MAX));
    external += registration[i];
  }
  CXXV_ASSUME(external <= static_cast<WideBytes>(static_cast<uword>(quota_bound(max))));
  registered = static_cast<uword>(external);
  heap->external_memory_.store(registered);

  // The new space: its one chunk of one page (D), CXXV_OBJECTS objects.
  Chunk* from = chunk_at(SLOT_FROM, null, TOIT_PAGE_SIZE);
  new (&two->semi_space_) SemiSpace(&image, from);
  uword base = from->start();
  for (unsigned i = 0; i < CXXV_OBJECTS; i++) {
    HeapObject::from_address(base + i * OBJECT_SIZE)->_set_header(Smi::from(1), BYTE_ARRAY_TAG);
  }
  two->semi_space_.top_ = base + CXXV_OBJECTS * OBJECT_SIZE;
  for (unsigned r = 0; r < CXXV_ROOTS; r++) {
    unsigned which = nondet_uint();
    CXXV_ASSUME(which <= CXXV_OBJECTS);
    roots[r] = which == CXXV_OBJECTS ? static_cast<Object*>(Smi::from(7)) : HeapObject::from_address(base + which * OBJECT_SIZE);
  }
  uword mark = nondet_ulong();
  CXXV_ASSUME(mark <= CXXV_OBJECTS * OBJECT_SIZE);
  two->water_mark_ = base + mark;

  // The old space: CXXV_OLD_CHUNKS chunks of any page multiple (D).
  new (&two->old_space_) OldSpace(&image, two);
  old_space->promotion_failed_ = nondet_bool();
  // Their bytes, as a mathematical sum: memory that exists, so (C) holds of
  // it, not only of Space::size's word (which would wrap past it).
  WideBytes old_chunks_bytes = 0;
  for (unsigned i = 0; i < CXXV_OLD_CHUNKS; i++) {
    uword pages = nondet_ulong();
    CXXV_ASSUME(pages >= 1 && pages <= UINTPTR_MAX / TOIT_PAGE_SIZE);
    Chunk* chunk = new_chunk(old_space, pages * TOIT_PAGE_SIZE);
    before_old[slot_of(chunk)] = true;
    old_space->Space::append(chunk);
    old_chunks_bytes += pages * TOIT_PAGE_SIZE;
  }
  CXXV_ASSUME(old_chunks_bytes + TOIT_PAGE_SIZE + registered <=
              static_cast<WideBytes>(static_cast<uword>(quota_bound(max))));
  uword used = nondet_ulong();
  CXXV_ASSUME(used <= old_size());
  old_space->used_ = used;

  // The spare pages: the per-heap one (if any) and the VM-wide one, one page
  // each (gc-spare-lifecycle, gc-spare-selection); the VM-wide one above or
  // below the pages allocated later (take_spare_chunk compares addresses on
  // devices).
  if (nondet_bool()) two->spare_chunk_ = chunk_at(SLOT_PER_HEAP, null, TOIT_PAGE_SIZE);
  if (nondet_bool()) {
    ObjectMemory::spare_chunk_ = chunk_at(SLOT_SHARED_LOW, null, TOIT_PAGE_SIZE);
  } else {
    ObjectMemory::spare_chunk_ = chunk_at(SLOT_SHARED_HIGH, null, TOIT_PAGE_SIZE);
  }
  slot_of(ObjectMemory::spare_chunk_);
  if (two->spare_chunk_ != null) slot_of(two->spare_chunk_);

  // The invariant before.
  CXXV_ASSUME(invariant());
  uword old_before = old_size();
  uword external_before = heap->external_memory_.load();

#ifdef CXXV_GC_OLD
  // The old-space collection alone (heap-quota-gc-old: the contract S11 of
  // the scavenge families).
  GcType type = two->collect_old_space(nondet_bool());
#else
  GcType type = heap->gc(nondet_bool());
#endif

  uword old_after = old_size();
  uword new_after = new_size();
  SemiSpace* young = two->new_space();
  Chunk* survivor = young->chunk_list_.first();
#ifdef CXXV_GC_OLD
  // NEW.
  CXXV_ASSERT(survivor == from && young->chunk_list_.last() == from && new_after == TOIT_PAGE_SIZE,
              "an old-space collection leaves the new space as it was");
#else
  // NEW.
  CXXV_ASSERT(survivor != null && survivor == young->chunk_list_.last() && survivor != from &&
              survivor->size() == TOIT_PAGE_SIZE && new_after == TOIT_PAGE_SIZE,
              "the new space ends with exactly one page, the to-space's");
#endif
  // PAGES.
  bool frame = true;
  bool on_old[POOL] = {};
  for (auto c : old_space->chunk_list_) {
    unsigned i = slot_of(c);
    if (!alive[i]) frame = false;
    on_old[i] = true;
  }
  int per_heap = two->spare_chunk_ == null ? -1 : static_cast<int>(slot_of(two->spare_chunk_));
  int shared = ObjectMemory::spare_chunk_ == null ? -1 : static_cast<int>(slot_of(ObjectMemory::spare_chunk_));
  if (shared < 0 || chunks[shared]->size() != TOIT_PAGE_SIZE) frame = false;
  if (per_heap >= 0 && chunks[per_heap]->size() != TOIT_PAGE_SIZE) frame = false;
  int young_slot = static_cast<int>(slot_of(survivor));
  // Each slot (written out: no loop for the unwinding bound).
#define CHECK_SLOT(i)                                                                      \
  if (i < POOL) {                                                                          \
    bool held = on_old[i] || young_slot == i || per_heap == i || shared == i;              \
    if (alive[i] != held) frame = false;                                                   \
    if (on_old[i] != (alive[i] && (before_old[i] || installed[i]))) frame = false;         \
  }
  CHECK_SLOT(0) CHECK_SLOT(1) CHECK_SLOT(2) CHECK_SLOT(3) CHECK_SLOT(4)
  CHECK_SLOT(5) CHECK_SLOT(6) CHECK_SLOT(7) CHECK_SLOT(8) CHECK_SLOT(9)
  static_assert(POOL <= 10, "every slot checked");
#undef CHECK_SLOT
  WideBytes old_expected = static_cast<WideBytes>(old_before) + installed_bytes;
  if (old_expected < freed_old_bytes || old_expected - freed_old_bytes != old_after) frame = false;
  CXXV_ASSERT(frame, "the heap holds no page outside its spaces but the spare");
  // EXT.
  CXXV_ASSERT(heap->external_memory_.load() == external_before - refunded,
              "the external bytes change exactly by the refunds of dead registrations");
  // TYPE.
#ifdef CXXV_GC_OLD
  CXXV_ASSERT((type == FULL_GC || type == COMPACTING_GC) && !old_space->promotion_failed_,
              "an old-space collection reports itself and clears the promotion failure");
#else
  CXXV_ASSERT(freed_old_bytes == 0 || type == FULL_GC || type == COMPACTING_GC,
              "a collection that freed old-space pages reports an old-space collection");
#endif
  // INV.
  CXXV_ASSERT(invariant(), "the accounting invariant holds after the collection");
}
