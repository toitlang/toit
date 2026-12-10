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

// The page half of the proved collector's glue (CMake/Kconfig
// TOIT_SANDBOX_RUST_GC; the assumption sandbox_gc_verdicts of
// verified/CONTRACTS.toml, H-GC-R of docs/sandbox-guarantee.md, verified/gc/
// TRUSTED.md section 10): TwoSpaceHeap::collect in the copying mode with
// SandboxRustCollector::collect, the VM's code (run.sh's area file
// mc-mutants/gc-rebuild.sh extracts them and their helpers from
// src/sandbox_gc.cc, and the space functions they call from
// src/third_party/dartino/, into gc_rebuild.inc).
// Bounds: a heap of exactly CXXV_NF pages, any CXXV_NF of CXXV_NP page slots
// (adjacent pages of one array), on its list in any order; any allocation
// window in any of them (the last one or a reopened tail); CXXV_NR root
// slots visited in two runs; CXXV_NN finalizer nodes, CXXV_NCB of them
// callback nodes (only the tables' sizes depend on them: the gc-nodes jobs
// check the nodes); tables kept from the last collection with any capacity
// (none included), a growth that may fail (the knob, or malloc); any policy
// kind, retain setting, spare-page answer, reopen knob, stress window. The
// counts are constants per job: with symbolic counts the table's offsets are
// symbolic and ESBMC runs out of memory. The collector
// (toit_gc_collect_inplace) is its contract (verified/gc entry::
// collect_inplace, `tn == 0 || 1 <= tn <= nf`, and "0: nothing written"),
// widened: any return value, any new tops for every table entry, any new
// root values (addresses of a pool), garbage at the words where the glue
// must write sentinels. Properties, by group:
//   table: the collector is called once, before the verdicts; its page table
//     is every page of the heap exactly once, in address order (disjoint,
//     ascending: what space::check_ftab requires), with each page's own mark
//     and line words (GcMetadata) and base pointers that are the first
//     page's; the new-top table zeroed; the allocation page flushed (the
//     sentinel at its top); the root array the slots' values in
//     iterate_roots' order; the node array the one the fill pass wrote and
//     its counts (E1 to E5 of entry::entry_ok, the parts the glue computes
//     from the heap; the program's tables and constants, read directly, are
//     not checked);
//   results: every root slot holds the value the collector wrote at its
//     position; the verdicts applied once, with the arrays filled before;
//   pages: the page list is exactly the first tn pages of the table in table
//     order, then the spare page (page tn) when the collection freed pages
//     and keep_spare_page agreed; it is well formed (ends within the bound,
//     back links, tail: checked through the descriptors); a sentinel at each kept page's new top (start plus
//     tused words) and at the spare page's start; every page's mark bits
//     cleared once; every sentinel written into a page; every other page freed exactly once (to the page pool
//     when the collection retains, else to the system heap), no kept page;
//   window: the allocation page is the last kept page (copying_current_
//     null): the spare page with the top at its start, else page tn - 1 with
//     the top at its new top; top < limit <= the page's end; the reopenable
//     tail is page tn - 1 at its new top, only with the spare page; the
//     pages taken since the collection are 1 with the spare page, else 0;
//     nothing (top, limit, current page, tail) points into a freed page;
//   accounting: the copying space's size (Space::size, the sum of its pages)
//     is (tn + spare) pages: a page multiple, at least one page, at most
//     the nf pages before (heap_quota_rust's hypothesis H-GC-R); the used
//     bytes (new_space_used) are the live bytes, the sum of the new tops;
//     the external counter, the limits and the empty old space unchanged by
//     the glue (refunds are the FREE
//     verdicts', the gc-nodes jobs); total_bytes_allocated grows by the
//     bytes the heap used before less those it uses after;
//   failure: a collection without its tables (or without a first page) is
//     skipped: the page list, window, current page, tail, roots unchanged,
//     no page freed, the collector not called, no verdict applied, the
//     failure reported (malloc_failed_: the allocation fails with
//     OUT_OF_MEMORY); a heap without pages gets one fresh page with the
//     window at its start; the VM stops (toit::fail) only for a refused
//     table (tn == 0 or tn > nf) or a page used to its last word, and on a
//     refused table before anything changed.
// Stubs, outside the properties: the collector (above); ObjectHeap's
// iterate_roots (the slots), rust_gc_node_count, rust_gc_fill_nodes (writes
// the last word of each of its regions), rust_gc_apply_verdicts (records the
// call: the gc-nodes jobs check them), max_external_allocation (any value);
// keep_spare_page (a policy: any answer); the knobs rust_gc_table_fail_mode,
// rust_gc_reuse_tail and the page pool's (any value); rust_pool_put and
// ObjectMemory::free_chunk record the page; ObjectMemory::allocate_chunk a
// fresh page or nothing; OS::get_monotonic_time, rust_gc_core (any value);
// verify_and_poison (the hosts' TOIT_SANDBOX_GC_VERIFY test mode: nothing);
// memset in GcMetadata records the mark bits it clears; write_sentinel_at
// (object_memory.h: one store of 0 at an address) stores into the page
// array by index, after checking that the address is a word of a page (an
// ESBMC cost, below); the Chunk constructor (the descriptor's fields).
// The heap before the collection: the copying mode's state as
// heap_quota_rust has it (top < limit within the allocation page, which is
// the last page or a reopened tail; any reopenable tail; any closed bytes up
// to the heap's size, none when it has no page: the glue never empties the
// list); the image's maximal stack height below 2^16 (the verified loader's
// bound). ESBMC costs, met writing this harness (see the area file): the
// heap under test is an object of its own, not inside the process; page
// addresses are integers without pointer provenance; the list is checked
// through the descriptors' links, not walked.

#include <stdlib.h>
#include <string.h>
#include <atomic>
#include "prelude.h"
#ifdef CXXV_ESP32_CONFIG
#include "device_esp32.h"
#endif

static void* record_clear(void* p, int c, size_t n);

#define private public
#define protected public
#include "third_party/dartino/object_memory.h"
#define memset record_clear
#include "third_party/dartino/gc_metadata.h"
#undef memset
#include "heap.h"
#include "objects_inline.h"
#include "os.h"
#include "primitive_policy.h"
#include "process.h"
#include "rust_pool_knobs.h"
#include "third_party/dartino/two_space_heap.h"

#ifndef TOIT_SANDBOX_RUST_GC
#error "gc_rebuild is the TOIT_SANDBOX_RUST_GC configuration"
#endif

#ifndef CXXV_NP
#define CXXV_NP 3
#endif
#ifndef CXXV_NF
#define CXXV_NF 2
#endif
#ifndef CXXV_NCB
#define CXXV_NCB 0
#endif
#ifndef CXXV_NR
#define CXXV_NR 2
#endif
#ifndef CXXV_NN
#define CXXV_NN 1
#endif

using namespace toit;

static const int NP = CXXV_NP;
static const int NF = CXXV_NF;
static_assert(0 <= CXXV_NF && CXXV_NF <= CXXV_NP && 0 <= CXXV_NCB && CXXV_NCB <= CXXV_NN, "bounds");
static const int NR = CXXV_NR;
static const uword PW = TOIT_PAGE_SIZE / WORD_SIZE;
static const uword MARK_BYTES = TOIT_PAGE_SIZE >> GcMetadata::MARK_BITS_SHIFT;
static const uword LINE_BYTES = TOIT_PAGE_SIZE >> GcMetadata::CUMULATIVE_MARK_BITS_SHIFT;

// The page slots (adjacent pages of one object), their mark and line words
// (real storage: the metadata addresses the glue computes are addresses in
// these objects), their descriptors (each made with a constant index).
alignas(TOIT_PAGE_SIZE) static uword heap_pages[NP * PW];
alignas(8) static uint32 marks[NP * MARK_BYTES / 4];
alignas(8) static uword lines[NP * LINE_BYTES / sizeof(uword)];
static Chunk* page[NP];
// The addresses of the page slots, their mark and line words, as integers
// without provenance (main: equal to the arrays' addresses): ESBMC's value sets
// follow integers made from pointers, and the glue keeps page addresses in its
// one table with the page and slot pointers, so a pointer loaded from that
// table would otherwise name every one of these objects.
static uword pages_base, marks_base, lines_base;
static uword start_of(int s) { return pages_base + static_cast<uword>(s) * TOIT_PAGE_SIZE; }

// The heap's pages (in_list) and the list order (pos); the state before.
static bool in_list[NP];
static int nf_h;
static int before_seq[NP];  // The slots in list order.
static uword before_top, before_limit;
static uword before_top_index;  // The word of heap_pages at the top.
static uword before_current_used;  // The allocation page's bytes below the top.
static Chunk* before_current;
static Chunk* before_tail;
static uword before_external, before_used;
static uint64 before_total;

// Observations.
static int calls, apply_calls, clears[NP], freed[NP], pooled[NP];
static int fresh_taken;
static bool retain_seen, keep_called, keep_answer;
static uword tn_h;
static uword tused_h[NP];
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
// The sweep mode: the sweeping entry was called (instead of the compacting
// one), the live words it returned.
static bool sweep_called;
static uword sweep_live_h;
#endif
static int rank_slot[NP];  // The slot of table entry i (recorded by the collector).
static uword* filled_nodes;
static uword* filled_external;
static bool stopping;      // toit::fail may be reached (a documented reason).
static bool refused;       // The table was refused (tn == 0 or tn > nf).

// The roots: NR slots, their values addresses of a pool; the collector
// writes addresses of another pool.
static uword root_pool[NR];
static uword result_pool[NR];
// Their addresses as integers without provenance (as the page addresses).
static uword root_base, result_base;
static uword root_value(int i) { return root_base + static_cast<uword>(i) * WORD_SIZE; }
static uword result_value(int i) { return result_base + static_cast<uword>(i) * WORD_SIZE; }
static Object* root_slot[NR];
static int root_split;
// The finalizer nodes (counted only).
static word nn_h, ncb_h;

GcMetadata GcMetadata::singleton_;
// The process, its object heap and the heap under test: three objects (the
// glue reaches the object heap and the process through pointers only). The
// heap under test is not the object heap's member: ESBMC's value sets put the
// page list's anchor among the pages a loaded page pointer may be, and a
// write through an address the glue computes then updates every field of the
// object that holds the anchor (with the heap inside the process: about 900
// updates per sentinel, beyond the solver's memory).
extern Process sandbox;
extern ObjectHeap object_heap;
extern TwoSpaceHeap heap_under_test;
extern Program image;
static TwoSpaceHeap* sandbox_heap() { return &heap_under_test; }

// The slot of a page descriptor (by pointer: its fields are not read through
// a pointer loaded from the glue's table, whose value set names every
// object the table points to).
static int slot_of_chunk(const Chunk* chunk) {
  int found = -1;
  for (int s = 0; s < NP; s++) {
    if (chunk == page[s]) found = s;
  }
  return found;
}

static int slot_of_start(uword start) {
  for (int s = 0; s < NP; s++) {
    if (start_of(s) == start) return s;
  }
  return -1;
}

// memset in GcMetadata: only clear_mark_bits_for_chunk is reached; record
// the page whose mark bits it clears.
static void* record_clear(void* p, int c, size_t n) {
  int found = -1;
  for (int s = 0; s < NP; s++) {
    if (reinterpret_cast<uword>(p) == marks_base + s * MARK_BYTES) found = s;
  }
  CXXV_ASSERT(found >= 0 && c == 0 && n == MARK_BYTES, "pages: the mark bits cleared are a page's, whole");
  if (found >= 0) clears[found]++;
  return p;
}

// Whether the page list is exactly the pages of slots[0..n), in that order:
// the anchor and each page linked forward and back to its neighbours (read
// through the descriptors, not by walking the list: a walk dereferences
// pointers whose value sets hold every page and the anchor).
static bool list_is(int n, const int* slots) {
  auto* anchor = &sandbox_heap()->new_space()->chunk_list_.anchor_;
  if (n == 0) return anchor->next_ == anchor && anchor->prev_ == anchor;
  bool ok = anchor->next_ == static_cast<ChunkList::Element*>(page[slots[0]]) &&
            anchor->prev_ == static_cast<ChunkList::Element*>(page[slots[n - 1]]);
  for (int j = 0; j < n; j++) {
    ChunkList::Element* e = page[slots[j]];
    ChunkList::Element* next = anchor;
    ChunkList::Element* prev = anchor;
    if (j + 1 < n) next = page[slots[j + 1]];
    if (j > 0) prev = page[slots[j - 1]];
    if (e->next_ != next || e->prev_ != prev) ok = false;
  }
  return ok;
}

namespace toit {

void fail(const char*, ...) {
  CXXV_ASSERT(stopping, "failure: the VM stops only for a refused table or a page used to its last word");
  if (refused) {
    // Nothing changed: the list, the window, the roots, no page freed, no
    // verdict applied.
    bool same = list_is(nf_h, before_seq);
    for (int s = 0; s < NP; s++) {
      if (freed[s] != 0 || pooled[s] != 0) same = false;
    }
    for (int i = 0; i < NR; i++) {
      if (reinterpret_cast<uword>(root_slot[i]) != root_value(i)) same = false;
    }
    SemiSpace* space = sandbox_heap()->new_space();
    CXXV_ASSERT(same && apply_calls == 0 && space->top_ == before_top && space->limit_ == before_limit,
                "failure: a refused table stops the VM before anything changed");
  }
  CXXV_ASSUME(false);
  abort();
}

Chunk::Chunk(Space* owner, uword start, uword size)
    : owner_(owner), start_(start), end_(start + size), scavenge_pointer_(start_) {}

Chunk* ObjectMemory::allocate_chunk(Space* owner, uword size) {
  CXXV_ASSERT(fresh_taken == 0 && nf_h == 0 && size == static_cast<uword>(TOIT_PAGE_SIZE),
              "failure: only a heap without pages takes a page, one");
  fresh_taken++;
  if (nondet_bool()) return null;
  page[0]->owner_ = owner;
  return page[0];
}
void ObjectMemory::free_chunk(Chunk* chunk) {
  int s = slot_of_chunk(chunk);
  CXXV_ASSERT(s >= 0, "pages: only the heap's pages are freed");
  if (s >= 0) freed[s]++;
}

word ObjectHeap::max_external_allocation() { return nondet_word(); }

void ObjectHeap::iterate_roots(RootCallback* callback) {
  callback->do_roots(root_slot, root_split);
  callback->do_roots(root_slot + root_split, NR - root_split);
}

word ObjectHeap::rust_gc_node_count(word* callback_nodes) {
  *callback_nodes = ncb_h;
  return nn_h;
}

void ObjectHeap::rust_gc_fill_nodes(uword* nodes, uword* external) {
  // The regions' last words (the tables are large enough: ESBMC's bounds
  // checks).
  nodes[6 * Utils::max<word>(nn_h, 1) - 1] = 0;
  if (nn_h > ncb_h) external[2 * (nn_h - ncb_h) - 1] = 0;
  filled_nodes = nodes;
  filled_external = external;
}

void ObjectHeap::rust_gc_apply_verdicts(const uword* nodes, const uword* external) {
  CXXV_ASSERT(calls == 1 && !refused, "results: the verdicts are applied after a collection that returned pages");
  CXXV_ASSERT(apply_calls == 0 && nodes == filled_nodes && external == filled_external,
              "results: the verdicts applied once, with the arrays filled before");
  apply_calls++;
}

int64 OS::get_monotonic_time() { return 0; }

// The helpers of src/sandbox_gc.cc the extracted functions call (knobs,
// the page pool, diagnostics).
static int rust_gc_table_fail_mode() {
  int mode = nondet_int();
  CXXV_ASSUME(-1 <= mode && mode <= 3);
  return mode;
}
static bool rust_gc_reuse_tail() { return nondet_bool(); }
static int rust_gc_core() { return 0; }
static RustPoolKnobs pool_knobs;
static const RustPoolKnobs& rust_pool_knobs() { return pool_knobs; }
static std::atomic<int> rust_pool_size{0};
static std::atomic<uint32> rust_pool_hard{0};
static void rust_pool_trim(bool, std::atomic<uint32>*) {}
static void rust_pool_tick() {}
static void rust_pool_put(Chunk* chunk) {
  int s = slot_of_chunk(chunk);
  CXXV_ASSERT(s >= 0 && retain_seen, "pages: a freed page goes to the pool only when the collection retains");
  if (s >= 0) pooled[s]++;
}
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
// The sweep mode's knobs (any value) and counters (nothing).
static uword rust_sweep_min_bytes() { return nondet_ulong(); }
static uword rust_sweep_waste_div() {
  uword div = nondet_ulong();
  CXXV_ASSUME(div <= 64);
  return div;
}
static int rust_sweep_force() {
  int force = nondet_int();
  CXXV_ASSUME(0 <= force && force <= 2);
  return force;
}
static void rust_sweep_record(bool, int, uword, uword, uword, uword, uint32, uint32, uint32) {}
// The system heap's floor, growth headroom and free bytes (process.cc):
// any values, fixed per run (main), so that the policy property can name
// them.
static word floor_h, headroom_h, free_h;
word Process::sandbox_heap_floor() { return floor_h; }
word Process::sandbox_growth_headroom() { return headroom_h; }
word Process::system_free_bytes() { return free_h; }
extern "C" uword toit_gc_collect_sweep(uword* base, uword* ftab, uword nf, uword pw, uint16* ctab, uword ncls,
                                       uword sw, uword null, uword map_cid, uword list_cid,
                                       uword tomb_cid, uword large_cid, uword* mtab, uint32* mbase, uword* ltab, uword* lbase,
                                       uword* roots, uword nroots, uword* nodes, uword ncb, uword nn,
                                       uword* tused);
#endif

}  // namespace toit

// write_sentinel_at (object_memory.h: one store of the sentinel, 0, at the
// address), for the glue: the address must be a word of a page slot; the
// store goes to the page array by index (ESBMC writes through an address
// computed from the glue's table to every object its value sets name, the
// heap under test among them: beyond the solver's memory).
static void record_sentinel(uword address) {
  uword base = pages_base;
  CXXV_ASSERT(address >= base && address - base < sizeof(heap_pages) && ((address - base) & (WORD_SIZE - 1)) == 0,
              "pages: every sentinel is written into a page of the heap");
  if (address >= base && address - base < sizeof(heap_pages)) heap_pages[(address - base) >> WORD_SHIFT] = 0;
}
#define write_sentinel_at record_sentinel
namespace toit {
#include "gc_rebuild.inc"
// The sweep mode's functions (gc-rebuild.sh: extracted inside
// #ifdef TOIT_SANDBOX_RUST_GC_SWEEP, so empty for the other jobs).
#include "gc_rebuild_sweep.inc"
#undef write_sentinel_at

// The policy: any answer.
bool SandboxRustCollector::keep_spare_page(ObjectHeap*, uword) {
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  if (sweep_called) {
    // After a sweep: when a page has top 0 and another a live object.
    bool zero = false, live = false;
    for (int r = 0; r < nf_h; r++) {
      if (tused_h[r] == 0) zero = true; else live = true;
    }
    CXXV_ASSERT(!keep_called && zero && live, "pages: the spare page is considered once, when a page has top 0 and another a live object");
  } else
#endif
  CXXV_ASSERT(!keep_called && tn_h < static_cast<uword>(nf_h), "pages: the spare page is considered once, when pages are freed");
  keep_called = true;
  keep_answer = nondet_bool();
  retain_seen = retain_;
  return keep_answer;
}

#ifndef TOIT_FREERTOS
void SandboxRustCollector::verify_and_poison(Chunk**, uword*) {}
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
// The hosts' test mode (nothing); it runs before the page list is rebuilt:
// where the harness sees whether the collection retains.
void SandboxRustCollector::verify_sweep(Chunk**, uword*) { retain_seen = retain_; }
#endif
#endif

GcType TwoSpaceHeap::collect_new_space(bool) {
  CXXV_ASSUME(false);
  return NEW_SPACE_GC;
}

// The collector: its contract, widened (the header).
extern "C" uword toit_gc_collect_inplace(uword* base, uword* ftab, uword nf, uword pw, uint16* ctab, uword ncls,
                                         uword sw, uword null, uword smin, uword map_cid, uword list_cid,
                                         uword tomb_cid, uword large_cid, uword* mtab, uint32* mbase, uword* ltab, uword* lbase,
                                         uword* roots, uword nroots, uword* nodes, uword ncb, uword nn,
                                         uword* tused) {
  USE(smin);
  calls++;
  CXXV_ASSERT(calls == 1 && apply_calls == 0, "table: the collector is called once, before the verdicts are applied");
  CXXV_ASSERT(nf == static_cast<uword>(nf_h) && pw == PW, "table: nf is the heap's page count, pw the page's words");
  for (uword i = 0; i < nf; i++) {
    int s = slot_of_start(ftab[i]);
    CXXV_ASSERT(s >= 0 && in_list[s], "table: every entry is a page of the heap");
    CXXV_ASSERT(i == 0 || ftab[i - 1] + TOIT_PAGE_SIZE <= ftab[i], "table: the pages in address order, disjoint");
    CXXV_ASSERT(s < 0 || (mtab[i] == reinterpret_cast<uword>(GcMetadata::mark_bits_for(start_of(s))) &&
                          ltab[i] == reinterpret_cast<uword>(GcMetadata::cumulative_mark_bits_for(start_of(s)))),
                "table: each page with its own mark and line words");
    CXXV_ASSERT(tused[i] == 0, "table: the new tops zeroed");
    rank_slot[i] = s;
  }
  CXXV_ASSERT(reinterpret_cast<uword>(base) == ftab[0] && reinterpret_cast<uword>(mbase) == mtab[0] &&
              reinterpret_cast<uword>(lbase) == ltab[0],
              "table: the base pointers are the first page's");
  CXXV_ASSERT(heap_pages[before_top_index] == 0, "table: the allocation page is flushed (a sentinel at its top)");
  CXXV_ASSERT(nroots == static_cast<uword>(NR), "table: the root array is the slots' values in iterate_roots' order");
  for (int i = 0; i < NR; i++) {
    CXXV_ASSERT(roots[i] == root_value(i), "table: the root array is the slots' values in iterate_roots' order");
  }
  CXXV_ASSERT(nodes == filled_nodes && ncb == static_cast<uword>(ncb_h) && nn == static_cast<uword>(nn_h),
              "table: the node array the fill pass wrote, its counts");
  USE(ctab); USE(ncls); USE(sw); USE(null); USE(map_cid); USE(list_cid); USE(tomb_cid); USE(large_cid);
  // The results.
  uword tn = nondet_ulong();
  tn_h = tn;
  refused = tn == 0 || tn > nf;
  if (tn == 0) {
    stopping = true;
    return 0;  // Nothing written.
  }
  bool full = false;
  for (uword i = 0; i < nf; i++) {
    uword t = nondet_ulong();
    tused[i] = t;
    tused_h[i] = t;
    if (i < tn && t >= PW) full = true;
    // Garbage where the glue must write the page's sentinel.
    if (i < tn && t < PW && rank_slot[i] >= 0) heap_pages[rank_slot[i] * PW + t] = 1;
  }
  if (tn < nf && rank_slot[tn] >= 0) heap_pages[rank_slot[tn] * PW] = 1;
  for (int i = 0; i < NR; i++) roots[i] = result_value(i);
  stopping = refused || full;
  return tn;
}

#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
// The sweeping collector (verified/gc entry::collect_sweep): its contract,
// widened: any return value (0: refused, nothing written; else one more than
// the live words, which the contract bounds by the sum of the new tops and
// the widening does not), any new top for every table entry (0 among them,
// in any position), any new root values (the contract keeps them; the glue
// writes back whatever is there), garbage at the words where the glue must
// write sentinels. The tables as for the compacting entry.
extern "C" uword toit_gc_collect_sweep(uword* base, uword* ftab, uword nf, uword pw, uint16* ctab, uword ncls,
                                       uword sw, uword null, uword map_cid, uword list_cid,
                                       uword tomb_cid, uword large_cid, uword* mtab, uint32* mbase, uword* ltab, uword* lbase,
                                       uword* roots, uword nroots, uword* nodes, uword ncb, uword nn,
                                       uword* tused) {
  calls++;
  sweep_called = true;
  CXXV_ASSERT(calls == 1 && apply_calls == 0, "table: the collector is called once, before the verdicts are applied");
  CXXV_ASSERT(nf == static_cast<uword>(nf_h) && pw == PW, "table: nf is the heap's page count, pw the page's words");
  for (uword i = 0; i < nf; i++) {
    int s = slot_of_start(ftab[i]);
    CXXV_ASSERT(s >= 0 && in_list[s], "table: every entry is a page of the heap");
    CXXV_ASSERT(i == 0 || ftab[i - 1] + TOIT_PAGE_SIZE <= ftab[i], "table: the pages in address order, disjoint");
    CXXV_ASSERT(s < 0 || (mtab[i] == reinterpret_cast<uword>(GcMetadata::mark_bits_for(start_of(s))) &&
                          ltab[i] == reinterpret_cast<uword>(GcMetadata::cumulative_mark_bits_for(start_of(s)))),
                "table: each page with its own mark and line words");
    CXXV_ASSERT(tused[i] == 0, "table: the new tops zeroed");
    rank_slot[i] = s;
  }
  CXXV_ASSERT(reinterpret_cast<uword>(base) == ftab[0] && reinterpret_cast<uword>(mbase) == mtab[0] &&
              reinterpret_cast<uword>(lbase) == ltab[0],
              "table: the base pointers are the first page's");
  CXXV_ASSERT(heap_pages[before_top_index] == 0, "table: the allocation page is flushed (a sentinel at its top)");
  CXXV_ASSERT(nroots == static_cast<uword>(NR), "table: the root array is the slots' values in iterate_roots' order");
  for (int i = 0; i < NR; i++) {
    CXXV_ASSERT(roots[i] == root_value(i), "table: the root array is the slots' values in iterate_roots' order");
  }
  CXXV_ASSERT(nodes == filled_nodes && ncb == static_cast<uword>(ncb_h) && nn == static_cast<uword>(nn_h),
              "table: the node array the fill pass wrote, its counts");
  USE(ctab); USE(ncls); USE(sw); USE(null); USE(map_cid); USE(list_cid); USE(tomb_cid); USE(large_cid);
  uword r = nondet_ulong();
  refused = r == 0;
  if (r == 0) {
    stopping = true;
    return 0;  // Nothing written.
  }
  bool full = false;
  bool zero = false;
  uword sum = 0;
  for (uword i = 0; i < nf; i++) {
    uword t = nondet_ulong();
    tused[i] = t;
    tused_h[i] = t;
    if (t >= PW) full = true;
    if (t < PW) sum += t;
    // Garbage where the glue must write the sentinels: a kept page's top,
    // the first page of top 0's start.
    if (t != 0 && t < PW && rank_slot[i] >= 0) heap_pages[rank_slot[i] * PW + t] = 1;
    if (t == 0 && !zero && rank_slot[i] >= 0) heap_pages[rank_slot[i] * PW] = 1;
    if (t == 0) zero = true;
  }
  sweep_live_h = r - 1;
  for (int i = 0; i < NR; i++) roots[i] = result_value(i);
  stopping = full || sweep_live_h > sum;
  return r;
}
#endif

}  // namespace toit

#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
// The properties after a sweep (the PROPOSED assumption
// sandbox_gc_sweep_verdicts, S1-S6, verified/gc/SWEEP.md section 6), by group:
//   results: every root slot holds the value at its position (S1); the
//     verdicts applied once (S2);
//   pages: the list is exactly the pages whose new top is non-zero, in table
//     order, then (when a page has top 0) the first such page: always when
//     no page has a live object, else when keep_spare_page agreed; a sentinel
//     at each kept page's top and at that page's start; every page's mark
//     bits cleared once (S6); every other page freed exactly once (to the
//     pool when the collection retains), no kept page (S3);
//   window: the allocation page is the list's last page; the top at the
//     start of the page of top 0, else at the new top of the last page with
//     a live object: never below a kept page's top; the limit in that page;
//     the reopenable tail only with a spare page, the last page with a live
//     object at its top; nothing points into a freed page (S4);
//   accounting: the space is the kept pages and that page (Space::size: at
//     least a page, at most the nf pages before); the used bytes are the
//     live bytes the collector returned; the waste is the tops' bytes less
//     the live bytes; the bytes allocated grow by those used before less the
//     live bytes; no external counter or limit changed (S5);
//   failure: the VM stops when the live words exceed the tops' sum.
static void check_sweep(TwoSpaceHeap& space_heap, SemiSpace& space, ObjectHeap* heap,
                        word before_heap_limit, word before_pending, word before_max) {
  int seq[NP];
  int n = 0;
  int last = -1;
  int first_zero = -1;
  uword sum = 0;
  for (int r = 0; r < nf_h; r++) {
    if (tused_h[r] != 0) {
      seq[n++] = rank_slot[r];
      sum += tused_h[r];
      last = r;
    } else if (first_zero < 0) {
      first_zero = r;
    }
  }
  int kept = n;
  CXXV_ASSERT(sweep_live_h <= sum, "failure: the VM stops when the live words exceed the tops' sum");
  bool spare = first_zero >= 0 && (kept == 0 || (keep_called && keep_answer));
  CXXV_ASSERT(keep_called == (first_zero >= 0 && kept > 0),
              "pages: the spare page is considered once, when a page has top 0 and another a live object");
  if (spare) seq[n++] = rank_slot[first_zero];

  // results.
  for (int i = 0; i < NR; i++) {
    CXXV_ASSERT(reinterpret_cast<uword>(root_slot[i]) == result_value(i),
                "results: every root slot holds the value the collector wrote at its position");
  }
  CXXV_ASSERT(apply_calls == 1, "results: the verdicts applied once, with the arrays filled before");

  // pages.
  CXXV_ASSERT(list_is(n, seq), "pages: the list is the pages with a non-zero top in table order, then the first of top 0 if kept");
  for (int r = 0; r < nf_h; r++) {
    CXXV_ASSERT(tused_h[r] == 0 || heap_pages[rank_slot[r] * PW + tused_h[r]] == 0,
                "pages: a sentinel at each kept page's new top, and at the start of the page of top 0 kept");
  }
  CXXV_ASSERT(!spare || heap_pages[rank_slot[first_zero] * PW] == 0,
              "pages: a sentinel at each kept page's new top, and at the start of the page of top 0 kept");
  for (int s = 0; s < NP; s++) {
    CXXV_ASSERT(clears[s] == (in_list[s] ? 1 : 0), "pages: every page's mark bits cleared once");
  }
  for (int r = 0; r < nf_h; r++) {
    int s = rank_slot[r];
    bool keep = tused_h[r] != 0 || (spare && r == first_zero);
    CXXV_ASSERT(freed[s] + pooled[s] == (keep ? 0 : 1), "pages: every other page freed exactly once, no kept page");
    CXXV_ASSERT(keep || (retain_seen ? pooled[s] == 1 : freed[s] == 1), "pages: a freed page goes to the pool only when the collection retains");
  }

  // window.
  Chunk* alloc = page[seq[n - 1]];
  CXXV_ASSERT(space_heap.copying_current_ == null && space_heap.copying_current_chunk() == alloc,
              "window: the allocation page is the list's last page");
  uword top = spare ? alloc->start() : alloc->start() + (tused_h[last] << WORD_SHIFT);
  CXXV_ASSERT(space.top_ == top && top < space.limit_ && space.limit_ <= alloc->end(),
              "window: the top at the kept page of top 0's start, else at the last kept page's new top; the limit in that page");
  bool tail_ok = spare && kept > 0
      ? (space_heap.rust_tail_chunk_ == null ||
         (space_heap.rust_tail_chunk_ == page[rank_slot[last]] &&
          space_heap.rust_tail_top_ == page[rank_slot[last]]->start() + (tused_h[last] << WORD_SHIFT)))
      : space_heap.rust_tail_chunk_ == null;
  CXXV_ASSERT(tail_ok, "window: the reopenable tail only with a spare page, the last page with a live object at its top");
  CXXV_ASSERT(space_heap.copying_pages_since_gc_ == (spare && kept > 0 ? 1u : 0u), "window: the spare page counts as a page taken");
  for (int r = 0; r < nf_h; r++) {
    if (tused_h[r] != 0 || (spare && r == first_zero)) continue;
    Chunk* gone = page[rank_slot[r]];
    CXXV_ASSERT(!(gone->start() <= space.top_ && space.top_ < gone->end()) &&
                !(gone->start() < space.limit_ && space.limit_ <= gone->end()) &&
                space_heap.copying_current_ != gone && space_heap.rust_tail_chunk_ != gone,
                "window: nothing points into a freed page");
  }

  // accounting.
  uword live = sweep_live_h << WORD_SHIFT;
  uword size = space.size();
  CXXV_ASSERT(size == static_cast<uword>(n) * TOIT_PAGE_SIZE && size >= static_cast<uword>(TOIT_PAGE_SIZE) &&
              size <= static_cast<uword>(nf_h) * TOIT_PAGE_SIZE,
              "accounting: the space keeps the pages with a live object and at most one other of its nf pages");
  CXXV_ASSERT(static_cast<uword>(space_heap.new_space_used()) == live, "accounting: the used bytes are the live bytes");
  CXXV_ASSERT(space_heap.copying_waste_ == (sum << WORD_SHIFT) - live, "accounting: the waste is the tops' bytes less the live bytes");
  CXXV_ASSERT(heap->external_memory_ == before_external && heap->limit_ == before_heap_limit &&
              heap->pending_limit_ == before_pending && heap->max_heap_size_ == before_max &&
              space_heap.old_space_.is_empty(),
              "accounting: the glue changes no external counter or limit, and takes no old-space page");
  CXXV_ASSERT(space_heap.total_bytes_allocated_.load() == before_total + static_cast<uint64>(before_used) - static_cast<uint64>(live),
              "accounting: the bytes allocated grow by the bytes used before less those after");
  exit(0);
}
#endif

int main() {
  PrimitivePolicy policy;
  ObjectHeap* heap = &object_heap;
  *const_cast<const PrimitivePolicy**>(&sandbox.policy_) = &policy;
  *const_cast<Program**>(&heap->program_) = &image;
  // The image: its programs' maximal stack height is below 2^16 (the verified
  // loader rejects others, verified/core loader.rs `p.max_height < 0x1_0000`;
  // the trusted programs are the compiler's), so the glue's shrink room does
  // not overflow.
  CXXV_ASSUME(image.global_max_stack_height() < 0x10000);
  heap->owner_ = &sandbox;
  int kind = nondet_int();
  CXXV_ASSUME(0 <= kind && kind <= 2);
  policy.kind_ = static_cast<PrimitivePolicy::Kind>(kind);
  TwoSpaceHeap& space_heap = heap_under_test;
  space_heap.process_heap_ = heap;
  space_heap.program_ = &image;
  new (&space_heap.old_space_) OldSpace(&image, &space_heap);
  SemiSpace& space = space_heap.semi_space_;
  new (&space) SemiSpace(&image, nullptr);
  new (&space.chunk_list_) ChunkList();

  // The metadata of the page slots (their mark and line words).
  pages_base = nondet_ulong();
  marks_base = nondet_ulong();
  lines_base = nondet_ulong();
  CXXV_ASSUME(pages_base == reinterpret_cast<uword>(heap_pages) && marks_base == reinterpret_cast<uword>(marks) &&
              lines_base == reinterpret_cast<uword>(lines));
  GcMetadata::singleton_.mark_bits_bias_ = marks_base - (pages_base >> GcMetadata::MARK_BITS_SHIFT);
  GcMetadata::singleton_.cumulative_mark_bits_bias_ = lines_base - (pages_base >> GcMetadata::CUMULATIVE_MARK_BITS_SHIFT);

  // The heap's pages and their list order.
  // Exactly NF of the NP slots, in any order (a constant length: the glue's
  // table offsets are then constants, which ESBMC resolves).
  for (int s = 0; s < NP; s++) {
    page[s] = new Chunk(&space, start_of(s), TOIT_PAGE_SIZE);
    CXXV_ASSUME(page[s] != nullptr);
    in_list[s] = false;
  }
  nf_h = NF;
  for (int j = 0; j < NF; j++) {
    int s = nondet_int();
    CXXV_ASSUME(0 <= s && s < NP);
    for (int k = 0; k < j; k++) CXXV_ASSUME(before_seq[k] != s);
    before_seq[j] = s;
    in_list[s] = true;
    space.chunk_list_.append(page[s]);
  }

  // The allocation window: in the last page or a reopened tail.
  space_heap.copying_ = true;
  space_heap.rust_inplace_ = true;
  space_heap.copying_current_ = null;
  space_heap.rust_tail_chunk_ = null;
  space_heap.copying_closed_used_ = nondet_ulong();
  CXXV_ASSUME(space_heap.copying_closed_used_ <= static_cast<uword>(NP) * TOIT_PAGE_SIZE);
  // An empty copying space has used nothing (the glue never empties it: the
  // list is empty only before its first page).
  CXXV_ASSUME(nf_h > 0 || space_heap.copying_closed_used_ == 0);
  space_heap.copying_stress_window_ = nondet_bool() ? 0 : WORD_SIZE * (1 + (nondet_uint() & (PW - 1)));
  space_heap.copying_pages_since_gc_ = nondet_ulong();
  space_heap.malloc_failed_ = nondet_bool();
  if (nf_h > 0) {
    int current = before_seq[nf_h - 1];
    if (nondet_bool()) {
      int c = nondet_int();
      CXXV_ASSUME(0 <= c && c < nf_h);
      current = before_seq[c];
      space_heap.copying_current_ = page[current];
    }
    uword top_words = nondet_ulong();
    uword limit_words = nondet_ulong();
    CXXV_ASSUME(top_words < limit_words && limit_words <= PW);
    space.top_ = start_of(current) + top_words * WORD_SIZE;
    space.limit_ = start_of(current) + limit_words * WORD_SIZE;
    before_top_index = current * PW + top_words;
    before_current_used = top_words * WORD_SIZE;
    heap_pages[before_top_index] = 1;  // Not yet flushed.
    if (nondet_bool()) {
      int t = nondet_int();
      uword tail_words = nondet_ulong();
      CXXV_ASSUME(0 <= t && t < nf_h && tail_words < PW);
      space_heap.rust_tail_chunk_ = page[before_seq[t]];
      space_heap.rust_tail_top_ = start_of(before_seq[t]) + tail_words * WORD_SIZE;
    }
  } else {
    space.top_ = 0;
    space.limit_ = 0;
    heap_pages[0] = 1;
  }
  before_top = space.top_;
  before_limit = space.limit_;
  before_current = space_heap.copying_current_;
  before_tail = space_heap.rust_tail_chunk_;

  // The tables kept from the last collection.
  uword capacity = nondet_ulong();
  CXXV_ASSUME(capacity <= 5 * NP + 2 * NR + 8 * (CXXV_NN + 1));
  space_heap.rust_gc_capacity_ = capacity;
  space_heap.rust_gc_tables_ = capacity == 0 ? null : static_cast<uword*>(malloc(capacity * WORD_SIZE));
  CXXV_ASSUME(capacity == 0 || space_heap.rust_gc_tables_ != null);

  // The roots and the finalizer nodes.
  root_base = nondet_ulong();
  result_base = nondet_ulong();
  CXXV_ASSUME(root_base == reinterpret_cast<uword>(root_pool) && result_base == reinterpret_cast<uword>(result_pool));
  for (int i = 0; i < NR; i++) root_slot[i] = reinterpret_cast<Object*>(root_value(i));
  root_split = NR / 2;
  nn_h = CXXV_NN;
  ncb_h = CXXV_NCB;

  // The knobs.
  pool_knobs.pages = nondet_int();
  pool_knobs.keep_hard = nondet_bool();
  pool_knobs.reserve = nondet_bool();
  rust_pool_size.store(nondet_int());
  space_heap.rust_gc_why_ = WHY_NONE;
  space_heap.rust_gc_used_after_ = 0;
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  // The sweep mode: any reason for the collection, any quota and external
  // memory, any last allocation result; the last sweep's waste and pages
  // (the waste within the bytes the heap uses).
  space_heap.rust_sweep_ = true;
  uint8 why_h = static_cast<uint8>(nondet_uint());
  CXXV_ASSUME(why_h < WHY_COUNT);
  space_heap.rust_gc_why_ = why_h;
  heap->max_heap_size_ = nondet_word();
  CXXV_ASSUME(0 <= heap->max_heap_size_ && heap->max_heap_size_ <= static_cast<word>(4 * NP) * TOIT_PAGE_SIZE);
  uword ext = nondet_ulong();
  CXXV_ASSUME(ext <= static_cast<uword>(4 * NP) * TOIT_PAGE_SIZE);
  heap->external_memory_.store(ext);
  heap->last_allocation_result_ = nondet_bool() ? ObjectHeap::ALLOCATION_OUT_OF_MEMORY : ObjectHeap::ALLOCATION_SUCCESS;
  // The invariant: the waste is within the bytes below the tops, the closed
  // pages' and the allocation page's (new_space_used >= 0). Not within the
  // closed bytes alone: after a sweep without a spare page the last kept
  // page, where allocation goes on, may hold most of the waste.
  space_heap.copying_waste_ = nondet_ulong();
  CXXV_ASSUME(space_heap.copying_waste_ <= space_heap.copying_closed_used_ + before_current_used);
  space_heap.rust_sweep_kept_ = nondet_ulong();
  CXXV_ASSUME(space_heap.rust_sweep_kept_ <= static_cast<uword>(NP));
  uword before_waste = space_heap.copying_waste_;
  // The system heap and the process's state: any (a heap collected as the
  // target of another process's collection has its process suspended).
  floor_h = nondet_word();
  headroom_h = nondet_word();
  free_h = nondet_word();
  CXXV_ASSUME(0 <= floor_h && floor_h < (1 << 24) && 0 <= headroom_h && headroom_h < (1 << 24) && 0 <= free_h);
  int state_h = nondet_int();
  CXXV_ASSUME(0 <= state_h && state_h <= Process::SUSPENDED_AWAITING_GC);
  sandbox.state_ = static_cast<Process::State>(state_h);
  // The bounds at which the policy must compact (rust_sweep_decide): a
  // collection for another process, the floor, a refused page or external
  // allocation, the system below the growth mark, the quota.
  bool at_bound = sandbox.is_suspended() || (floor_h > 0 && free_h < floor_h + headroom_h) ||
                  why_h == WHY_FLOOR || why_h == WHY_NOPAGE || why_h == WHY_OOM ||
                  heap->last_allocation_result_ == ObjectHeap::ALLOCATION_OUT_OF_MEMORY ||
                  (heap->max_heap_size_ != 0 &&
                   space.size() + ext + TOIT_PAGE_SIZE > static_cast<uword>(heap->max_heap_size_));
#endif

  before_external = heap->external_memory_;
  word before_heap_limit = heap->limit_, before_pending = heap->pending_limit_, before_max = heap->max_heap_size_;
  before_used = space_heap.new_space_used();
  before_total = space_heap.total_bytes_allocated_.load();

  bool try_hard = nondet_bool();
  space_heap.collect(try_hard);
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  CXXV_ASSERT(!sweep_called || !(try_hard || at_bound),
              "policy: a collection that tries hard, is for another process or is at a bound (floor, growth mark, refused page or allocation, quota) compacts");
  if (calls == 0) {
    CXXV_ASSERT(space_heap.copying_waste_ == before_waste,
                "failure: a collection without its tables changes nothing and reports the failure");
  }
  if (sweep_called) check_sweep(space_heap, space, heap, before_heap_limit, before_pending, before_max);
#endif

  ChunkList::Element* anchor = &space.chunk_list_.anchor_;
  if (calls == 0) {
    // Skipped, or the first page.
    if (fresh_taken == 1 && !space.chunk_list_.is_empty()) {
      CXXV_ASSERT(anchor->next_ == static_cast<ChunkList::Element*>(page[0]) && anchor->prev_ == anchor->next_ &&
                  page[0]->next_ == anchor && space.top_ == start_of(0) && space.top_ < space.limit_ &&
                  space.limit_ <= page[0]->end() && heap_pages[0] == 0 &&
                  space_heap.copying_current_ == null && space.size() == static_cast<uword>(TOIT_PAGE_SIZE) &&
                  space_heap.new_space_used() == 0,
                  "failure: a heap without pages gets one fresh page, the window at its start");
    } else {
      bool same = list_is(nf_h, before_seq);
      for (int s = 0; s < NP; s++) {
        if (freed[s] != 0 || pooled[s] != 0) same = false;
      }
      for (int i = 0; i < NR; i++) {
        if (reinterpret_cast<uword>(root_slot[i]) != root_value(i)) same = false;
      }
      CXXV_ASSERT(same && apply_calls == 0 && space.top_ == before_top && space_heap.copying_current_ == before_current &&
                  space_heap.rust_tail_chunk_ == before_tail && space_heap.malloc_failed_,
                  "failure: a collection without its tables changes nothing and reports the failure");
      CXXV_ASSERT(nf_h == 0 || (space.top_ < space.limit_ && space.limit_ <= space_heap.copying_current_chunk()->end()),
                  "failure: a collection without its tables changes nothing and reports the failure");
    }
    exit(0);
  }

  // A collection: 1 <= tn <= nf (else it stopped).
  uword tn = tn_h;
  bool spare = keep_called && keep_answer;
  CXXV_ASSERT(spare == (tn < static_cast<uword>(nf_h) && keep_answer), "pages: the spare page is considered once, when pages are freed");
  uword kept = tn + (spare ? 1 : 0);

  // results.
  for (int i = 0; i < NR; i++) {
    CXXV_ASSERT(reinterpret_cast<uword>(root_slot[i]) == result_value(i),
                "results: every root slot holds the value the collector wrote at its position");
  }
  CXXV_ASSERT(apply_calls == 1, "results: the verdicts applied once, with the arrays filled before");

  // pages.
  CXXV_ASSERT(list_is(static_cast<int>(kept), rank_slot),
              "pages: the list is the first tn pages in table order, then the spare page");
  for (uword r = 0; r < tn; r++) {
    CXXV_ASSERT(heap_pages[rank_slot[r] * PW + tused_h[r]] == 0,
                "pages: a sentinel at each kept page's new top, and at the spare page's start");
  }
  CXXV_ASSERT(!spare || heap_pages[rank_slot[tn] * PW] == 0,
              "pages: a sentinel at each kept page's new top, and at the spare page's start");
  for (int s = 0; s < NP; s++) {
    CXXV_ASSERT(clears[s] == (in_list[s] ? 1 : 0), "pages: every page's mark bits cleared once");
  }
  for (int r = 0; r < nf_h; r++) {
    int s = rank_slot[r];
    bool keep = static_cast<uword>(r) < kept;
    CXXV_ASSERT(freed[s] + pooled[s] == (keep ? 0 : 1), "pages: every other page freed exactly once, no kept page");
    CXXV_ASSERT(keep || (retain_seen ? pooled[s] == 1 : freed[s] == 1), "pages: a freed page goes to the pool only when the collection retains");
  }

  // window.
  Chunk* last = page[rank_slot[kept - 1]];
  CXXV_ASSERT(space_heap.copying_current_ == null && space_heap.copying_current_chunk() == last,
              "window: the allocation page is the last kept page");
  uword top = spare ? last->start() : last->start() + (tused_h[tn - 1] << WORD_SHIFT);
  CXXV_ASSERT(space.top_ == top && top < space.limit_ && space.limit_ <= last->end(),
              "window: the top at the spare page's start, else at the last page's new top; the limit in that page");
  Chunk* tail = page[rank_slot[tn - 1]];
  CXXV_ASSERT(spare ? (space_heap.rust_tail_chunk_ == null || space_heap.rust_tail_chunk_ == tail)
                    : space_heap.rust_tail_chunk_ == null,
              "window: the reopenable tail only with the spare page, the page before it");
  CXXV_ASSERT(!spare || space_heap.rust_tail_top_ == tail->start() + (tused_h[tn - 1] << WORD_SHIFT),
              "window: the reopenable tail only with the spare page, the page before it");
  CXXV_ASSERT(space_heap.copying_pages_since_gc_ == (spare ? 1u : 0u), "window: the spare page counts as a page taken");
  for (int r = 0; r < nf_h; r++) {
    if (static_cast<uword>(r) < kept) continue;
    Chunk* gone = page[rank_slot[r]];
    CXXV_ASSERT(!(gone->start() <= space.top_ && space.top_ < gone->end()) &&
                !(gone->start() < space.limit_ && space.limit_ <= gone->end()) &&
                space_heap.copying_current_ != gone && space_heap.rust_tail_chunk_ != gone,
                "window: nothing points into a freed page");
  }

  // accounting.
  uword live = 0;
  for (uword r = 0; r < tn; r++) live += tused_h[r] << WORD_SHIFT;
  uword size = space.size();
  CXXV_ASSERT(size == kept * TOIT_PAGE_SIZE && size % TOIT_PAGE_SIZE == 0 && size >= static_cast<uword>(TOIT_PAGE_SIZE) &&
              size <= static_cast<uword>(nf_h) * TOIT_PAGE_SIZE,
              "accounting: the space keeps tn pages and the spare page of its nf pages");
  CXXV_ASSERT(static_cast<uword>(space_heap.new_space_used()) == live, "accounting: the used bytes are the live bytes");
  CXXV_ASSERT(heap->external_memory_ == before_external && heap->limit_ == before_heap_limit &&
              heap->pending_limit_ == before_pending && heap->max_heap_size_ == before_max &&
              space_heap.old_space_.is_empty(),
              "accounting: the glue changes no external counter or limit, and takes no old-space page");
  CXXV_ASSERT(space_heap.total_bytes_allocated_.load() == before_total + static_cast<uint64>(before_used) - static_cast<uint64>(live),
              "accounting: the bytes allocated grow by the bytes used before less those after");
  exit(0);
}
