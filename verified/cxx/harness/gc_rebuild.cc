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
//     the nf pages before (heap_quota_rust's hypothesis H-GC-R; after a
//     sweep the same, after an evacuation at most the table's pages, which
//     include the target pages: its evacuation variant, the property
//     "quota: ..." below); the used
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
// The evacuation mode (-DTOIT_SANDBOX_RUST_GC_EVACUATE with the sweep's
// define; verified/gc/EVACUATE.md 8.8): the policy may choose SWEEP_EVAC;
// SandboxRustCollector::add_targets (real code) adds target pages before the
// call: ObjectMemory::allocate_chunk (and, for a trusted heap, the page
// pool's rust_pool_take) gives a free page slot, its first word garbage, or
// nothing (any outcome); TwoSpaceHeap::rust_evac_room (sandbox_gc.cc) and
// Process::sandbox_heap_room (process.cc) are the VM's code (the system's
// free bytes drop by a page per page taken from it), with any quota, floor,
// growth headroom, start bytes, external memory and words moved before; the
// table reservation for the added pages may fail. The collector
// toit_gc_collect_evacuate is constrained by exactly what the Verus text
// gives (the stub cites each item; the tops are widened to any value, as
// the sweep's: a top of pw or more must stop the VM); the glue reads each
// page's first line word through harness_line_word (the extraction renames
// the glue's one load there: ESBMC loses the line words' provenance, see
// above).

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
#if defined(TOIT_SANDBOX_RUST_GC_EVACUATE) && !defined(TOIT_SANDBOX_RUST_GC_SWEEP)
#error "the evacuation mode needs the sweep mode (src/CMakeLists.txt, verified/CMakeLists.txt)"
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
// The bound rule (rust_sweep_bound_rule, DEVICE-GEN.md stage 11): its value
// 0 .. 2, fixed per run; the state its properties name (main): the
// collection tries hard, is for another process (its process suspended),
// the heap is sandboxed, at a bound the rule keeps for it, at any bound
// (the floor, the growth mark, a refused page or allocation, the quota),
// after a refused page (WHY_NOPAGE).
static int rule_h;
// system_g: the heap is the system process's, which keeps every bound
// unless its old pages' tails count as waste (never in these jobs: they
// compile rust_sweep_decide without generations; review of the bound rule,
// A6).
static bool hard_g, other_g, untrusted_g, system_g, kept_bound_g, any_bound_g, nopage_g;
static void check_bound_rule(bool evac);
#endif
// The table's pages: the heap's nf_h pages and, in the evacuation mode, the
// target pages added before the call (nf_t = nf_h + added_h).
static int nf_t;
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
// The evacuation mode: the evacuating entry was called; the target pages
// added (count; each page's slot is in_list from the moment it is taken);
// the first line word the collector left on each table entry, whether it is
// evshared::TG_MARK, and the sum of those pages' tops (the words moved); the
// root values and node words it wrote; what rust_sweep_record got.
static bool evac_called;
static int added_h;
static bool tg_h[CXXV_NP];
static uword moved_h, before_last_words;
static uword root_out[CXXV_NR];
static const int NODE_WORDS = 6 * (CXXV_NN > 1 ? CXXV_NN : 1);
static uword node_in[NODE_WORDS], node_out[NODE_WORDS];
// Each node's six words written with any values (recorded), or compared (a
// loop over the nodes, the six words unrolled: the unwinding bound is the
// jobs' small one).
static void node_words_write(uword* nodes, uword* rec) {
  for (int n = 0; n < NODE_WORDS / 6; n++) {
    uword* r = rec + 6 * n;
    uword* p = nodes + 6 * n;
    r[0] = nondet_ulong(); r[1] = nondet_ulong(); r[2] = nondet_ulong();
    r[3] = nondet_ulong(); r[4] = nondet_ulong(); r[5] = nondet_ulong();
    p[0] = r[0]; p[1] = r[1]; p[2] = r[2]; p[3] = r[3]; p[4] = r[4]; p[5] = r[5];
  }
}
static bool node_words_are(const uword* nodes, const uword* rec) {
  bool same = true;
  for (int n = 0; n < NODE_WORDS / 6; n++) {
    const uword* r = rec + 6 * n;
    const uword* p = nodes + 6 * n;
    if (p[0] != r[0] || p[1] != r[1] || p[2] != r[2] || p[3] != r[3] || p[4] != r[4] || p[5] != r[5]) same = false;
  }
  return same;
}
static bool record_called;
static uword record_moved, record_targets;
// The knobs, fixed per run (as the VM's, which read the environment once).
static int force_h;
static uword min_h;
// The system's free bytes drop by a page per page taken (the pages come
// from the system heap).
static word sys_taken;
// evshared::TG_MARK (verified/gc/src/evshared.rs): the collector's value,
// independent of the glue's constant RUST_GC_TG_MARK.
static const uword VERUS_TG_MARK = 0xfffffffe;
// The state the policy and admission properties name (main).
static bool try_hard_h, at_bound_h, quota_ok_h, floor_ok_h;
static word room_before;
static uword size_before;
// The target pages' slots (set when a slot is handed out), and whether the
// glue wrote anything but a sentinel at a target page's start before the
// call (record_sentinel).
static bool added_slot[CXXV_NP];
static bool target_other_write;
static void admit_check();
static void check_policy();
static void evac_prune();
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
    // verdict applied (in the evacuation mode the list has the target pages
    // added before the call after the pages before: before_seq[nf_h..nf_t)).
    bool same = list_is(nf_t, before_seq);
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

#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
// A target page (add_targets): admitted (admit_check), then any free page
// slot or nothing (no memory, or no slot left: the harness's bound); from
// the system heap (its free bytes drop by the page) or the page pool. Its
// first word is garbage (a page's old contents: the glue must write the
// sentinel).
static Chunk* target_page(Space* owner, bool system) {
  admit_check();
  int s = nondet_int();
  if (nondet_bool() || !(0 <= s && s < NP) || in_list[s]) return null;
  in_list[s] = true;
  added_slot[s] = true;
  before_seq[nf_t] = s;
  nf_t++;
  added_h++;
  if (system) sys_taken += TOIT_PAGE_SIZE;
  heap_pages[s * PW] = 1;
  page[s]->owner_ = owner;
  return page[s];
}
#endif

Chunk* ObjectMemory::allocate_chunk(Space* owner, uword size) {
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  if (nf_h > 0) {
    CXXV_ASSERT(size == static_cast<uword>(TOIT_PAGE_SIZE), "admit: a target page is a page");
    return target_page(owner, true);
  }
#endif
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
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
// The evacuation mode: Process::sandbox_heap_room is the VM's
// (gc_rebuild_evac.inc); the hosts' simulated system heap
// (Flags::sandbox_system_heap) off.
void Process::count_simulated_heap() {}
// TOIT_SANDBOX_GC_VERIFY (add_targets' quota check): either.
static bool gc_verify_enabled() { return nondet_bool(); }
#endif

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
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  // The evacuation mode: every node word, any value (node_in).
  node_words_write(nodes, node_in);
#endif
  filled_nodes = nodes;
  filled_external = external;
}

void ObjectHeap::rust_gc_apply_verdicts(const uword* nodes, const uword* external) {
  CXXV_ASSERT(calls == 1 && !refused, "results: the verdicts are applied after a collection that returned pages");
  CXXV_ASSERT(apply_calls == 0 && nodes == filled_nodes && external == filled_external,
              "results: the verdicts applied once, with the arrays filled before");
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  if (evac_called) {
    // The node words the evacuation wrote (new key and lambda addresses,
    // the verdicts), handed over unchanged.
    CXXV_ASSERT(node_words_are(nodes, node_out), "nodes: the node words handed to rust_gc_apply_verdicts are those the evacuation wrote");
  }
#endif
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
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
// A target page from the trusted heaps' page pool (add_targets: a trusted
// heap's first source, outside the pool's reserve mode), admitted as any.
static Chunk* rust_pool_take(Space* owner) {
  CXXV_ASSERT(!sandbox.policy()->is_untrusted() && !pool_knobs.reserve && nf_h > 0,
              "admit: only a trusted heap takes target pages from the page pool, outside its reserve mode");
  return target_page(owner, false);
}
#endif
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
// The bound rule: fixed per run (main); its diagnostic counter: nothing.
static int rust_sweep_bound_rule() { return rule_h; }
static void rust_sweep_count_relaxed(int, bool, int) {}
// The sweep mode's knobs (any value) and counters (nothing).
static uword rust_sweep_waste_div() {
  uword div = nondet_ulong();
  CXXV_ASSUME(div <= 64);
  return div;
}
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
// The evacuation mode: the force knob and the minimum fixed per run (main),
// so that the policy properties can name them; the evacuation trigger's
// divisor any value.
static uword rust_sweep_min_bytes() { return min_h; }
static int rust_sweep_force() { return force_h; }
static uword rust_evac_div() {
  uword div = nondet_ulong();
  CXXV_ASSUME(div <= 64);
  return div;
}
// The highest occupancy of an evacuated page: any value (safe for all:
// evcopy::evacuate).
static uword rust_evac_maxocc() { return nondet_ulong(); }
// What the diagnostics get after an evacuation: the bytes moved, the pages
// added.
static void rust_sweep_record(bool, int, uword, uword, uword, uword, uint32, uint32, uint32, uword moved = 0,
                              uword targets = 0) {
  record_called = true;
  record_moved = moved;
  record_targets = targets;
}
#else
static uword rust_sweep_min_bytes() { return nondet_ulong(); }
static int rust_sweep_force() {
  int force = nondet_int();
  CXXV_ASSUME(0 <= force && force <= 2);
  return force;
}
static void rust_sweep_record(bool, int, uword, uword, uword, uword, uint32, uint32, uint32, uword = 0, uword = 0) {}
#endif
// TOIT_SANDBOX_GC_SWEEP_FORCE=cycle (force 4): the step of the cycle, any of
// its three values. The force knob above stays in 0 .. 3 (the cycle's steps
// give forces 2, 3 and 1, which it covers), so the policy never calls it
// here; rust_sweep_decide names it.
static int rust_sweep_cycle_next() {
  int step = nondet_int();
  CXXV_ASSUME(0 <= step && step <= 2);
  return step;
}
// The system heap's floor, growth headroom and free bytes (process.cc):
// any values, fixed per run (main), so that the policy property can name
// them (in the evacuation mode the free bytes less the pages taken since).
static word floor_h, headroom_h, free_h;
word Process::sandbox_heap_floor() { return floor_h; }
word Process::sandbox_growth_headroom() { return headroom_h; }
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
word Process::system_free_bytes() { return free_h > sys_taken ? free_h - sys_taken : 0; }
// The start bytes (the margin rust_evac_room leaves above the growth mark):
// any value, fixed per run.
static word start_h;
word Process::sandbox_start_bytes() { return start_h; }
#else
word Process::system_free_bytes() { return free_h; }
#endif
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
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  // Before the call, a target page gets only its sentinel at its start.
  if (calls == 0 && address >= base && address - base < sizeof(heap_pages)) {
    uword s = (address - base) / TOIT_PAGE_SIZE;
    if (added_slot[s] && address != start_of(static_cast<int>(s))) target_other_write = true;
  }
#endif
  if (address >= base && address - base < sizeof(heap_pages)) heap_pages[(address - base) >> WORD_SHIFT] = 0;
}
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
// The glue's load of a page's first line word after the evacuation
// (`*reinterpret_cast<uword*>(ltab[i])`, renamed by the extraction): the
// address must be the first line word of a page slot (what the load
// needs); the value is read from the line-word array by index.
static uword harness_line_word(uword address) {
  int found = -1;
  for (int s = 0; s < NP; s++) {
    if (address == lines_base + static_cast<uword>(s) * LINE_BYTES) found = s;
  }
  CXXV_ASSERT(found >= 0, "results: the words moved are read from the first line word of a page");
  return found >= 0 ? lines[found * (LINE_BYTES / sizeof(uword))] : 0;
}
#endif
#define write_sentinel_at record_sentinel
namespace toit {
// The policy's reasons (gc-rebuild.sh: inside #ifdef TOIT_SANDBOX_RUST_GC_SWEEP).
#include "gc_rebuild_reasons.inc"
#include "gc_rebuild.inc"
// The sweep mode's functions (gc-rebuild.sh: extracted inside
// #ifdef TOIT_SANDBOX_RUST_GC_SWEEP, so empty for the other jobs), and the
// evacuation mode's (inside #ifdef TOIT_SANDBOX_RUST_GC_EVACUATE).
#include "gc_rebuild_sweep.inc"
#include "gc_rebuild_evac.inc"
#undef write_sentinel_at

// The policy: any answer.
bool SandboxRustCollector::keep_spare_page(ObjectHeap*, uword) {
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  bool swept = sweep_called;
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  swept = swept || evac_called;
#endif
  if (swept) {
    // After a sweep (or an evacuation): when a page has top 0 and another a
    // live object.
    bool zero = false, live = false;
    for (int r = 0; r < nf_t; r++) {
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
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  CXXV_ASSERT(added_h == 0, "admit: target pages are added only for an evacuation");
  evac_prune();
#endif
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
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  CXXV_ASSERT(added_h == 0, "admit: target pages are added only for an evacuation");
  evac_prune();
#endif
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

#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
// The evacuating collector (verified/gc entry::collect_evacuate, which is
// derive then evst::collect_ev): constrained by exactly what the Verus text
// gives, each constraint with the item it comes from; everything else any
// value. The tables as for the other entries (the target pages among them);
// budget and maxocc any values (evcopy::evacuate is proved for all).
extern "C" uword toit_gc_collect_evacuate(uword* base, uword* ftab, uword nf, uword pw, uint16* ctab, uword ncls,
                                          uword sw, uword null, uword map_cid, uword list_cid,
                                          uword tomb_cid, uword large_cid, uword* mtab, uint32* mbase, uword* ltab, uword* lbase,
                                          uword* roots, uword nroots, uword* nodes, uword ncb, uword nn,
                                          uword* tused, uword budget, uword maxocc) {
  calls++;
  evac_called = true;
  USE(budget); USE(maxocc);
  CXXV_ASSERT(calls == 1 && apply_calls == 0, "table: the collector is called once, before the verdicts are applied");
  CXXV_ASSERT(nf == static_cast<uword>(nf_t) && pw == PW, "table: nf is the heap's page count, pw the page's words");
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
  // admit: the target pages within the tables, the quota and the floor.
  TwoSpaceHeap& h = heap_under_test;
  CXXV_ASSERT(h.rust_gc_capacity_ >= rust_gc_words(nf, NR, nn_h, ncb_h) && h.rust_gc_tables_ != nullptr,
              "admit: never more pages than the tables were reserved for");
  CXXV_ASSERT(!quota_ok_h ||
              h.size() + h.process_heap_->external_memory() <= static_cast<uword>(h.process_heap_->max_heap_size_),
              "admit: the heap's pages and external memory stay within its quota when they were before");
  CXXV_ASSERT(!floor_ok_h || Process::system_free_bytes() >= floor_h + headroom_h + start_h,
              "admit: with a floor configured, a heap's pages leave the growth mark plus the start bytes free when they did before");
  // admit: each target page on the page list after the heap's pages (so in
  // Space::size and the quota from its addition), a sentinel at its start
  // and nothing else written to it before the call.
  bool targets_ok = list_is(nf_t, before_seq) && h.size() == static_cast<uword>(nf_t) * TOIT_PAGE_SIZE && !target_other_write;
  for (int j = nf_h; j < nf_t; j++) {
    if (heap_pages[before_seq[j] * PW] != 0) targets_ok = false;
  }
  CXXV_ASSERT(targets_ok, "admit: each target page is on the page list with a sentinel at its start and nothing else written to it before the call");
  // admit: at most `want` target pages: while no evacuation since the last
  // compaction moved a word, a quarter of the pages (rounded up); never more
  // than a quarter plus 2 (gc-rebuild-evac-want has the free slots to exceed
  // it; the other jobs at most one).
  uword quarter = static_cast<uword>(nf_h + 3) / 4;
  CXXV_ASSERT(static_cast<uword>(added_h) <= quarter + 2 && (before_last_words != 0 || static_cast<uword>(added_h) <= quarter),
              "admit: at most want target pages, a quarter of the pages while nothing was moved, never more than a quarter plus 2");
  uword r = nondet_ulong();
  refused = r == 0;
  if (r == 0) {
    // collect_ev: None => st, nm, lwm, tup unchanged (nothing written).
    stopping = true;
    return 0;
  }
  // entry::collect_evacuate ensures r == 0 || 1 <= r <= nf * pw; r is
  // lw + 1 (entry.rs: `Some((lwv, ..)) => lwv + 1`) and collect_ev ensures
  // lw <= c.nf * (c.pw - 1) (stronger).
  CXXV_ASSUME(r - 1 <= nf * (PW - 1));
  uword sum = 0;
  bool zero = false;
  bool full = false;
  moved_h = 0;
  for (uword i = 0; i < nf; i++) {
    uword t = nondet_ulong();
    // ev_pages (collect_ev's ev_done, on ip_st(.., final(tup), ..)): an
    // evacuated page has top 0, a target page 1 <= top <= pw - 1, every
    // other page is `swept` (sweep.rs: 0 <= e <= c.pw - 1): every top is at
    // most pw - 1, 0 anywhere. NOT assumed here (widened, as the sweep's
    // stub): a top of pw or more must stop the VM (apply_sweep's FATAL),
    // which the property "failure: ..." checks.
    if (t >= PW) full = true;
    tused[i] = t;
    tused_h[i] = t;
    sum += t;
    // The first line word: collect_ev ensures kword(lwm, p) == TG_MARK <==>
    // tg.contains(p), and ev_pages gives a target page 1 <= top <= pw - 1;
    // any other value on the other pages (EV_MARK, the live words: not
    // stated). The other line words and the mark bits: scratch (not
    // stated; the glue reads neither).
    uword kind = nondet_ulong();
    CXXV_ASSUME(kind != VERUS_TG_MARK || t >= 1);
    tg_h[i] = kind == VERUS_TG_MARK;
    if (tg_h[i]) moved_h += t;
    if (rank_slot[i] >= 0) lines[rank_slot[i] * (LINE_BYTES / sizeof(uword))] = kind;
    // Garbage where the glue must write the sentinels: a kept page's top,
    // the first page of top 0's start.
    if (t != 0 && t < PW && rank_slot[i] >= 0) heap_pages[rank_slot[i] * PW + t] = 1;
    if (t == 0 && !zero && rank_slot[i] >= 0) heap_pages[rank_slot[i] * PW] = 1;
    if (t == 0) zero = true;
  }
  // The roots and the node slots: the survivors' new addresses
  // (ip_collected's roots under the evacuation's address map, fin_done's
  // node words): any values here (the harness cannot check addresses).
  for (int i = 0; i < NR; i++) {
    root_out[i] = nondet_ulong();
    roots[i] = root_out[i];
  }
  node_words_write(nodes, node_out);
  // The live words r - 1 against the tops' sum: NOT constrained (true but
  // not proved for the evacuation: EVACUATE.md 8.7 decision 4); the glue's
  // check stops the VM.
  sweep_live_h = r - 1;
  stopping = full || sweep_live_h > sum;
  return r;
}
#endif

}  // namespace toit

#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
// admit (ObjectMemory::allocate_chunk for a target page): only for an
// evacuation, while TwoSpaceHeap::rust_evac_room (the quota and the floor)
// leaves a page, with the tables for it.
static void admit_check() {
  TwoSpaceHeap& h = heap_under_test;
  CXXV_ASSERT(h.rust_sweep_reason_ == SWEEP_EVAC && calls == 0,
              "admit: target pages are added only for an evacuation, before the call");
  CXXV_ASSERT(h.rust_evac_room() >= TOIT_PAGE_SIZE,
              "admit: a target page is taken only while rust_evac_room leaves a page");
  CXXV_ASSERT(h.rust_gc_capacity_ >= rust_gc_words(static_cast<uword>(nf_t) + 1, NR, nn_h, ncb_h),
              "admit: a target page is taken only with the tables for it");
}

// policy (rust_sweep_decide): an evacuation is never chosen on a collection
// that tries hard, is for another process, is at a bound or the quota; only
// in an evacuate mode (rust_evac_); unless forced (the test knob
// TOIT_SANDBOX_GC_SWEEP_FORCE=evacuate), not below the minimum size and only
// when rust_evac_room leaves two pages.
static void check_policy() {
  TwoSpaceHeap& h = heap_under_test;
  bool evac = h.rust_sweep_reason_ == SWEEP_EVAC;
  check_bound_rule(evac);
  CXXV_ASSERT(!evac || (!try_hard_h && !at_bound_h && h.rust_evac_),
              "policy: an evacuation is never chosen on try-hard, for another process, at a bound or the quota, outside an evacuate mode");
  CXXV_ASSERT(!evac || force_h == 3 || (size_before >= min_h && room_before >= 2 * TOIT_PAGE_SIZE),
              "policy: unless forced, an evacuation only at the minimum size and when rust_evac_room leaves two pages");
  CXXV_ASSERT(evac_called == (evac && calls == 1) && !(evac && sweep_called),
              "policy: the evacuating entry is called exactly for a collection the policy decided to evacuate");
}

// CXXV_EVAC_ONLY (the evacuation jobs): a collection the policy did not
// decide to evacuate is the sweep jobs' (the same code: the evacuation
// mode's additions run only for SWEEP_EVAC); its policy is checked here and
// the path ends.
static void evac_prune() {
#ifdef CXXV_EVAC_ONLY
  check_policy();
  CXXV_ASSUME(false);
#endif
}
#endif

#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
// The policy's guarantees under the bound rule (rust_sweep_decide; SWEEP.md
// 6.1 and EVACUATE.md 9.8 as amended in DEVICE-GEN.md stage 11), for the
// rule's every value: a collection that sweeps or evacuates [kind] neither
// tries hard (so the retry loops' try-hard attempt, after which alone a
// heap is refused, compacts), nor is made for another process, nor (a
// trusted heap) is at a bound the rule keeps, nor (a sandboxed heap) is at
// any bound; no evacuation right after a refused page.
static void check_bound_rule(bool evac) {
  bool kind = sweep_called;
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  kind = kind || evac_called || evac;
#endif
  CXXV_ASSERT(!kind || !hard_g,
              "policy: a collection that tries hard compacts");
  CXXV_ASSERT(!kind || !other_g,
              "policy: a collection for another process compacts");
  CXXV_ASSERT(!kind || untrusted_g || !kept_bound_g,
              "policy: a trusted heap at a bound the bound rule keeps (floor, refused allocation, quota; the growth mark under rule 0; a refused page under rules 0 and 1) compacts");
  CXXV_ASSERT(!kind || !untrusted_g || !any_bound_g,
              "policy: a sandboxed heap at a bound (floor, growth mark, refused page or allocation, quota) compacts");
  CXXV_ASSERT(!kind || !system_g || !any_bound_g,
              "policy: the system process's heap at a bound (floor, growth mark, refused page or allocation, quota) compacts unless its tails count as waste");
  CXXV_ASSERT(!evac || !nopage_g,
              "policy: no evacuation right after a refused page");
}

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
// After an evacuation (the evacuation mode) the same groups (pages: the
// target pages and the evacuated pages among the table's; accounting: at
// most the nf pages of the table, the target pages included), and:
//   results: every root slot holds the value the evacuation wrote there;
//   nodes: the node words handed to rust_gc_apply_verdicts are those the
//     evacuation wrote (rust_gc_apply_verdicts);
//   admit: target pages only for an evacuation, before the call, each while
//     rust_evac_room leaves a page and with the tables for it, from the
//     page pool only for a trusted heap; never more pages than the tables
//     were reserved for; the heap within its quota and, with a floor
//     configured, the system above the growth mark plus the start bytes
//     after the additions when they were before (every process, trusted
//     ones too); each target page on the page list (in
//     Space::size) with a sentinel at its start and nothing else written to
//     it before the call; at most `want` pages (a quarter of the pages,
//     rounded up, while nothing was moved; never more than a quarter plus
//     2) (ObjectMemory::allocate_chunk, rust_pool_take, record_sentinel, the
//     collector's stub);
//   quota: after the collection of a heap with a quota the pages kept are
//     at most those before,
//     or with the external memory before within the quota (heap_quota_rust's
//     evacuation variant of H-GC-R);
//   waste: the tops' bytes less the live bytes, the kept pages counted;
//   moved: the words moved are the tops' sum of the pages marked TG_MARK
//     (the target pages' rule keeps it, the diagnostics get it);
//   policy: an evacuation never on try-hard, for another process, at a bound
//     or the quota, outside an evacuate mode; unless forced, not below the
//     minimum size and only when rust_evac_room leaves two pages; the
//     evacuating entry called exactly for such a collection (check_policy).
static void check_sweep(TwoSpaceHeap& space_heap, SemiSpace& space, ObjectHeap* heap,
                        word before_heap_limit, word before_pending, word before_max) {
  int seq[NP];
  int n = 0;
  int last = -1;
  int first_zero = -1;
  uword sum = 0;
  for (int r = 0; r < nf_t; r++) {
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
    uword expected = result_value(i);
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
    if (evac_called) expected = root_out[i];
#endif
    CXXV_ASSERT(reinterpret_cast<uword>(root_slot[i]) == expected,
                "results: every root slot holds the value the collector wrote at its position");
  }
  CXXV_ASSERT(apply_calls == 1, "results: the verdicts applied once, with the arrays filled before");

  // pages.
  CXXV_ASSERT(list_is(n, seq), "pages: the list is the pages with a non-zero top in table order, then the first of top 0 if kept");
  for (int r = 0; r < nf_t; r++) {
    CXXV_ASSERT(tused_h[r] == 0 || heap_pages[rank_slot[r] * PW + tused_h[r]] == 0,
                "pages: a sentinel at each kept page's new top, and at the start of the page of top 0 kept");
  }
  CXXV_ASSERT(!spare || heap_pages[rank_slot[first_zero] * PW] == 0,
              "pages: a sentinel at each kept page's new top, and at the start of the page of top 0 kept");
  for (int s = 0; s < NP; s++) {
    CXXV_ASSERT(clears[s] == (in_list[s] ? 1 : 0), "pages: every page's mark bits cleared once");
  }
  for (int r = 0; r < nf_t; r++) {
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
  for (int r = 0; r < nf_t; r++) {
    if (tused_h[r] != 0 || (spare && r == first_zero)) continue;
    Chunk* gone = page[rank_slot[r]];
    CXXV_ASSERT(!(gone->start() <= space.top_ && space.top_ < gone->end()) &&
                !(gone->start() < space.limit_ && space.limit_ <= gone->end()) &&
                space_heap.copying_current_ != gone && space_heap.rust_tail_chunk_ != gone,
                "window: nothing points into a freed page");
  }

  uword live = sweep_live_h << WORD_SHIFT;
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  // waste (after an evacuation, before the accounting that reads it): the
  // tops' bytes less the live bytes, as apply_sweep sets it; the kept pages
  // the trigger reads.
  if (evac_called) {
    CXXV_ASSERT(space_heap.copying_waste_ == (sum << WORD_SHIFT) - live && space_heap.rust_sweep_kept_ == static_cast<uword>(kept),
                "waste: after an evacuation the waste is the tops' bytes less the live bytes, the kept pages those with a live object");
  }
#endif

  // accounting.
  uword size = space.size();
  CXXV_ASSERT(size == static_cast<uword>(n) * TOIT_PAGE_SIZE && size >= static_cast<uword>(TOIT_PAGE_SIZE) &&
              size <= static_cast<uword>(nf_t) * TOIT_PAGE_SIZE,
              "accounting: the space keeps the pages with a live object and at most one other of its nf pages");
  CXXV_ASSERT(static_cast<uword>(space_heap.new_space_used()) == live, "accounting: the used bytes are the live bytes");
  CXXV_ASSERT(space_heap.copying_waste_ == (sum << WORD_SHIFT) - live, "accounting: the waste is the tops' bytes less the live bytes");
  CXXV_ASSERT(heap->external_memory_ == before_external && heap->limit_ == before_heap_limit &&
              heap->pending_limit_ == before_pending && heap->max_heap_size_ == before_max &&
              space_heap.old_space_.is_empty(),
              "accounting: the glue changes no external counter or limit, and takes no old-space page");
  CXXV_ASSERT(space_heap.total_bytes_allocated_.load() == before_total + static_cast<uint64>(before_used) - static_cast<uint64>(live),
              "accounting: the bytes allocated grow by the bytes used before less those after");
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  // moved: the words moved are the sum of the tops of the pages whose first
  // line word is TG_MARK (at most the tops' sum: no overflow); the target
  // pages' rule keeps it when it is not 0; the diagnostics get its bytes and
  // the pages added.
  if (evac_called) {
    CXXV_ASSERT(moved_h <= sum && space_heap.rust_evac_last_words_ == (moved_h > 0 ? moved_h : before_last_words) &&
                record_called && record_moved == (moved_h << WORD_SHIFT) && record_targets == static_cast<uword>(added_h),
                "moved: the words moved are the tops' sum of the pages marked TG_MARK");
    // quota: what heap_quota_rust's evacuation variant of H-GC-R assumes of
    // the collection of a heap with a quota (that job's heaps all have one;
    // without a quota the target pages are bounded by `want` only, and an
    // unused one kept as the spare page makes the heap a page larger): the
    // pages kept are at most those before, or they and the external memory
    // before the collection are within the quota (each added page was
    // admitted against it). The external memory and the quota are
    // unchanged by the glue (accounting, above); the counts are small (no
    // wrap: at most 4 * NP pages each).
    CXXV_ASSERT(heap->max_heap_size_ == 0 || size <= size_before ||
                size + before_external <= static_cast<uword>(heap->max_heap_size_),
                "quota: with a quota, the pages kept are at most those before, or with the external memory before within the quota (H-GC-R, evacuation variant)");
  }
#endif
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
  nf_t = NF;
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
  // The bound rule's value, any, fixed per run.
  rule_h = nondet_int();
  CXXV_ASSUME(0 <= rule_h && rule_h <= 2);
  // The bounds (rust_sweep_decide): the floor, a refused page or external
  // allocation, the system below the growth mark, the quota; those the
  // bound rule keeps for a trusted heap (rule 0: all; rule 1: all but the
  // growth mark; rule 2: also not a refused page); a sandboxed heap's: all.
  // With a collection for another process: the bounds at which the policy
  // must compact (at_bound, the evacuation properties' check_policy).
  bool below_mark = floor_h > 0 && free_h < floor_h + headroom_h;
  bool quota_bound = heap->max_heap_size_ != 0 &&
                     space.size() + ext + TOIT_PAGE_SIZE > static_cast<uword>(heap->max_heap_size_);
  bool fixed_bound = why_h == WHY_FLOOR || why_h == WHY_OOM ||
                     heap->last_allocation_result_ == ObjectHeap::ALLOCATION_OUT_OF_MEMORY || quota_bound;
  untrusted_g = policy.is_untrusted();
  system_g = policy.kind_ == PrimitivePolicy::SYSTEM;
  other_g = sandbox.is_suspended();
  nopage_g = why_h == WHY_NOPAGE;
  any_bound_g = fixed_bound || below_mark || nopage_g;
  kept_bound_g = fixed_bound || (below_mark && rule_h < 1) || (nopage_g && rule_h < 2);
  bool at_bound = other_g || (untrusted_g ? any_bound_g : kept_bound_g);
  (void) at_bound;
#endif
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  // The evacuation mode: an evacuate mode or a sweep mode of the evacuation
  // build (rust_evac_), any words moved by the last evacuation, the knobs
  // fixed per run; the state the admission and policy properties name.
  space_heap.rust_evac_ = nondet_bool();
  before_last_words = space_heap.rust_evac_last_words_;
  force_h = nondet_int();
  CXXV_ASSUME(0 <= force_h && force_h <= 3);
  min_h = nondet_ulong();
  sys_taken = 0;
  start_h = nondet_word();
  CXXV_ASSUME(0 <= start_h && start_h < (1 << 24));
  room_before = space_heap.rust_evac_room();
  size_before = space_heap.size();
  quota_ok_h = heap->has_max_heap_size() && space.size() + ext <= static_cast<uword>(heap->max_heap_size_);
  // Every process: a trusted heap keeps the margin too (gc/consolidated-fixes,
  // review item 2 of PENDING-EDITS).
  floor_ok_h = floor_h > 0 && free_h >= floor_h + headroom_h + start_h;
#endif

  before_external = heap->external_memory_;
  word before_heap_limit = heap->limit_, before_pending = heap->pending_limit_, before_max = heap->max_heap_size_;
  before_used = space_heap.new_space_used();
  before_total = space_heap.total_bytes_allocated_.load();

  bool try_hard = nondet_bool();
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  try_hard_h = try_hard;
  at_bound_h = at_bound;
#endif
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  hard_g = try_hard;
#endif
  space_heap.collect(try_hard);
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  check_bound_rule(space_heap.rust_sweep_reason_ == SWEEP_EVAC);
#else
  check_bound_rule(false);
#endif
  if (calls == 0) {
    CXXV_ASSERT(space_heap.copying_waste_ == before_waste,
                "failure: a collection without its tables changes nothing and reports the failure");
  }
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  check_policy();
  if (evac_called) check_sweep(space_heap, space, heap, before_heap_limit, before_pending, before_max);
#endif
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
