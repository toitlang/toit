// Copyright (C) 2026 Toit contributors.

// Allocation after a sweep or an evacuation: "nothing is allocated below a
// kept top" (verified/gc/SWEEP.md 6.1 "Not covered" and (S4),
// EVACUATE.md 9.8's S4 row, GENSWEEP.md 7.1 clause 5;
// docs/sandbox-guarantee.md 2.8, "Allocation after a sweep or an
// evacuation" and list item (b)). After a sweep (or an evacuation) every
// page the collection kept is tiled by objects and fillers up to its new
// top (the kept top), and the words above it are free; the mutator's
// allocations must never return memory below a kept top, or they would
// overwrite live objects. The function under test is the VM's allocation
// path of the copying mode: TwoSpaceHeap::copying_allocate (the bump in the
// window) and, on a miss, copying_allocate_slow (the stress window moved
// on, the reopenable tail the glue named, the last old page's tail with
// generations, a fresh page), with copying_cut_window: src/sandbox_gc.cc
// and the headers, as heap_quota_rust.cc includes them (this file includes
// heap_quota_rust.cc with its main renamed: its stubs, page provider and
// collection contract; only this file's main runs).
//
// The state, by induction (the invariant KEPT): the space holds the page
// the collection kept with a live object before the allocation page (K, its
// kept top any value below the page's end), when there is one, and the
// allocation page (C, its kept top any value: 0 for the spare page); a page
// taken after the collection (N, from the page provider) has kept top 0.
// KEPT: the window is in the current page (copying_current_chunk(): K or C,
// or N once taken) at or above its kept top (the top and the limit; the
// top below the page's end, room for its sentinel; the limit at most the
// page's end); the reopenable tail (rust_tail_chunk_), if
// any, is K or C at or above its kept top. The base case is the state the
// glue leaves after a sweep or an evacuation: SWEEP.md 6.1's (S4) (the top
// at the spare page's start or at the last kept page's new top, the tail the
// last kept page at its new top), model-checked by gc-rebuild-sweep* and
// gc-rebuild-evac* (group "window"), and with generations active
// GENSWEEP.md 7.1 clause 5 (the window closed at the last old page's top,
// no tail; the kept page of top 0 the young space), model-checked by
// gc-rebuild-gen-* (group "handover"). With generations active and no page
// taken since the collection (the window closed at the last old page's top)
// the state is that one exactly (H-GEN-FRESH as heap_quota_rust.cc states
// it; T2).
// Properties (group `kept`):
//   an allocation never returns memory below the kept top of its page (the
//     object in K, C or N, at or above that page's kept top);
//   KEPT holds after the allocation (the induction: the window, and the
//     reopenable tail, at or above their pages' kept tops; the window in a
//     page of the space).
// Bounds: one allocation (the step); the pages K, C and N (more kept pages
// below K are never reached by the allocation path: it only names the
// current page, the tail and a fresh page); the generational knobs and every
// counter any value under heap_quota_rust.cc's invariant (A) to (E), which
// keeps the arithmetic of the room in range.

#define main heap_quota_rust_main
#include "heap_quota_rust.cc"
#undef main

#ifndef TOIT_SANDBOX_RUST_GC_SWEEP
#error "heap_quota_swept is the sweep's configuration (TOIT_SANDBOX_RUST_GC_SWEEP)"
#endif

// K: the page the collection kept before the allocation page.
alignas(TOIT_PAGE_SIZE) static uword kept_page[TOIT_PAGE_SIZE / sizeof(uword)];
static Chunk* kept_chunk;
static bool two_pages;
static uword kept_top_k, kept_top_c;  // The kept tops, in bytes from the page's start.

// The kept top of [chunk] (an address), or 0 for a page not in the state.
static uword kept_top(const Chunk* chunk) {
  if (chunk == kept_chunk) return chunk->start() + kept_top_k;
  if (chunk == current_chunk) return chunk->start() + kept_top_c;
  if (chunk == new_chunk) return chunk->start();
  return 0;
}
static bool in_space(const Chunk* chunk) {
  return (two_pages && chunk == kept_chunk) || chunk == current_chunk || (chunk == new_chunk && taken_chunk == new_chunk);
}
// KEPT.
static bool window_ok(TwoSpaceHeap& h) {
  Chunk* page = h.copying_current_chunk();
  uword top = h.semi_space_.top_, limit = h.semi_space_.limit_;
  return in_space(page) && kept_top(page) <= top && top <= limit && limit <= page->end() && top < page->end();
}
static bool tail_ok(TwoSpaceHeap& h) {
  Chunk* tail = h.rust_tail_chunk_;
  return tail == null ||
         (((two_pages && tail == kept_chunk) || tail == current_chunk) && kept_top(tail) <= h.rust_tail_top_ &&
          h.rust_tail_top_ < tail->end());
}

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

  // The policy, the floor and the heap's counters as heap_quota_rust.cc's
  // (any state under the invariant (A) to (E)).
  policy.kind_ = nondet_bool() ? PrimitivePolicy::UNTRUSTED : PrimitivePolicy::TRUSTED;
#ifdef CXXV_ESP32_CONFIG
  cxxv_esp32_setup();
#else
  Flags::sandbox_heap_floor = nondet_int();
  Flags::sandbox_growth_headroom = nondet_int();
  Flags::sandbox_system_heap = nondet_int();
  simulated_sandbox_bytes = nondet_word();
  CXXV_ASSUME(static_cast<int64>(Flags::sandbox_heap_floor) + Flags::sandbox_growth_headroom <= INTPTR_MAX);
  sandbox.simulated_heap_bytes_ = nondet_word();
  CXXV_ASSUME(0 <= sandbox.simulated_heap_bytes_ && sandbox.simulated_heap_bytes_ <= simulated_sandbox_bytes.load());
  CXXV_ASSUME(simulated_sandbox_bytes.load() <= INTPTR_MAX / 2);
#endif
  heap->max_heap_size_ = nondet_word();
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
  heap->retrying_primitive_ = nondet_bool();
  space_heap.malloc_failed_ = nondet_bool();

  // The pages: K (when there is one), then C, the space's last page.
  space_heap.copying_ = true;
  space_heap.rust_inplace_ = true;
  SemiSpace& space = space_heap.semi_space_;
  new (&space) SemiSpace(&image, nullptr);
  new (&space.chunk_list_) ChunkList();
  current_chunk = new Chunk(&space, reinterpret_cast<uword>(current_page), TOIT_PAGE_SIZE);
  new_chunk = new Chunk(nullptr, reinterpret_cast<uword>(new_page), TOIT_PAGE_SIZE);
  kept_chunk = new Chunk(&space, reinterpret_cast<uword>(kept_page), TOIT_PAGE_SIZE);
  CXXV_ASSUME(current_chunk != nullptr && new_chunk != nullptr && kept_chunk != nullptr);
  two_pages = nondet_bool();
  CXXV_ASSUME(!two_pages || new_bytes >= 2 * static_cast<uword>(TOIT_PAGE_SIZE));
  if (two_pages) space.chunk_list_.append(kept_chunk);
  space.chunk_list_.append(current_chunk);
  const uword page_words = TOIT_PAGE_SIZE / WORD_SIZE;
  uword k_words = nondet_ulong();
  uword c_words = nondet_ulong();
  CXXV_ASSUME(k_words < page_words && c_words < page_words);
  kept_top_k = k_words * WORD_SIZE;
  kept_top_c = c_words * WORD_SIZE;

  // KEPT: the window in K or C at or above its kept top, the tail K or C at
  // or above its kept top; the other knobs any value.
  space_heap.copying_current_ = null;
  if (two_pages && nondet_bool()) space_heap.copying_current_ = kept_chunk;
  else if (nondet_bool()) space_heap.copying_current_ = current_chunk;
  Chunk* window = space_heap.copying_current_chunk();
  uword top_words = nondet_ulong();
  uword limit_words = nondet_ulong();
  CXXV_ASSUME(top_words <= limit_words && limit_words <= page_words && top_words < page_words);
  space.top_ = window->start() + top_words * WORD_SIZE;
  space.limit_ = window->start() + limit_words * WORD_SIZE;
  space_heap.rust_tail_chunk_ = null;
  if (nondet_bool()) {
    space_heap.rust_tail_chunk_ = (two_pages && nondet_bool()) ? kept_chunk : current_chunk;
    uword tail_words = nondet_ulong();
    CXXV_ASSUME(tail_words < page_words);
    space_heap.rust_tail_top_ = space_heap.rust_tail_chunk_->start() + tail_words * WORD_SIZE;
  }
  space_heap.copying_closed_used_ = nondet_ulong();
  CXXV_ASSUME(space_heap.copying_closed_used_ <= static_cast<uword>(TOIT_PAGE_SIZE));
  space_heap.copying_stress_window_ = nondet_ulong();
  space_heap.copying_page_budget_ = nondet_ulong();
  space_heap.copying_pages_since_gc_ = nondet_ulong();
  pool_knobs.pages = nondet_int();
  pool_knobs.floor_release = nondet_bool();
  pool_knobs.keep_hard = nondet_bool();
  pool_knobs.reserve = nondet_bool();
  rust_pool_size.store(nondet_int());
  int why_before = nondet_int();
  CXXV_ASSUME(0 <= why_before && why_before < WHY_COUNT);
  space_heap.rust_gc_why_ = static_cast<uint8>(why_before);
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  // The generations' state: any; with generations active and no page taken
  // since the collection, the window closed at the last old page's top (C at
  // its kept top), no current page and no tail (GENSWEEP.md 7.1 clause 5,
  // gc-rebuild-gen-*'s "handover"; H-GEN-FRESH).
  space_heap.rust_gen_ = nondet_bool();
  gen_active = nondet_bool();
  space_heap.rust_gen_full_next_ = nondet_bool();
  space_heap.rust_gen_next_why_ = nondet_int();
  space_heap.rust_gen_test_limit_ = nondet_bool();
  space_heap.rust_gen_test_skip_ = nondet_bool();
  space_heap.rust_gen_tails_ = nondet_ulong();
  if (space_heap.rust_gen_ && gen_active && space_heap.copying_pages_since_gc_ == 0) {
    space_heap.copying_current_ = null;
    space_heap.rust_tail_chunk_ = null;
    space.top_ = current_chunk->start() + kept_top_c;
    space.limit_ = space.top_;
  }
#endif
  CXXV_ASSUME(window_ok(space_heap) && tail_ok(space_heap));

  // GROW: a mutator allocation (ObjectHeap::allocate_raw in the copying mode).
  uword size = nondet_ulong();
  CXXV_ASSUME(size >= static_cast<uword>(HeapObject::SIZE) && size % WORD_SIZE == 0);
  HeapObject* result = space_heap.copying_allocate(size);
  if (result != null) {
    uword address = reinterpret_cast<uword>(result) - Object::HEAP_TAG;
    Chunk* page = address - kept_chunk->start() < static_cast<uword>(TOIT_PAGE_SIZE) ? kept_chunk
                : address - current_chunk->start() < static_cast<uword>(TOIT_PAGE_SIZE) ? current_chunk
                : address - new_chunk->start() < static_cast<uword>(TOIT_PAGE_SIZE) ? new_chunk
                : null;
    CXXV_ASSERT(page != null && in_space(page) && kept_top(page) <= address && size <= page->end() - address,
                "kept: an allocation never returns memory below the kept top of its page");
  }
  CXXV_ASSERT(window_ok(space_heap), "kept: the window stays in a page of the space, at or above its kept top");
  CXXV_ASSERT(tail_ok(space_heap), "kept: the reopenable tail stays at or above its page's kept top");
  exit(0);
}
