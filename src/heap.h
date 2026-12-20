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

#pragma once

#include <atomic>

#include "heap_roots.h"
#include "linked.h"
#include "objects.h"
#include "primitive.h"
#include "printing.h"
#include "third_party/dartino/two_space_heap.h"

namespace toit {

#ifdef TOIT_GC_DEVICE_STATS
// EXPERIMENTAL measurement (Kconfig TOIT_GC_DEVICE_STATS; src/heap.cc):
// the phases of a collection. toit_gc_tick(P) ends the current phase and
// starts phase P; the glue (src/sandbox_gc.cc) ticks its own phases, a
// measurement-only patch of the collectors' code ticks theirs
// (verified/gc/DEVICE-GEN.md, section 12). For the C++ collector: 1 roots,
// 3 remembered set, 4 scavenge copy / mark, 5 destinations, 6 fix
// pointers, 7 compact, 8 finalizers, 9 sweep, 13 mark bits cleared,
// 14 semispace swap and old-space bookkeeping.
enum {
  DEVICE_PH_PRE,      // Glue: the policy, counting pages and roots.
  DEVICE_PH_TABLES,   // Glue: the tables (pages sorted, metadata, roots, nodes).
  DEVICE_PH_CALL,     // Proved: the entry's checks (derivation, check_ftab, the lookup).
  DEVICE_PH_GATHER,   // Proved: the card scan (gather).
  DEVICE_PH_TRACE,    // Proved: the trace.
  DEVICE_PH_PLACES,   // Proved: the places.
  DEVICE_PH_UPDATE,   // Proved: update (heap and roots).
  DEVICE_PH_SLIDE,    // Proved: slide (with fused-slide: update and slide in one walk).
  DEVICE_PH_NODES,    // Proved: the finalizer nodes.
  DEVICE_PH_SWEEP,    // Proved: the sweep.
  DEVICE_PH_COPY,     // Proved: the evacuation's copy.
  DEVICE_PH_SCATTER,  // Proved: scatter (minor), seal (evacuation).
  DEVICE_PH_APPLY,    // Glue: roots written back, verdicts, sentinels.
  DEVICE_PH_MARKCLR,  // Glue: mark bits cleared.
  DEVICE_PH_PAGES,    // Glue: the page list, freed pages, cards, the old-page tables.
  DEVICE_PH_POST,     // Glue: the rest, until the collection returns.
  DEVICE_PH_N,        // The number of phases.
};
extern "C" void toit_gc_tick(uword phase);
#endif

class ObjectNotifier;

// A class that uses a RAII destructor to free memory already
// allocated if a later allocation fails.
class InitialMemoryManager {
 public:
  Chunk* initial_chunk = null;
  Object** global_variables = null;
  Mutex* heap_mutex = null;

  void dont_auto_free() {
    initial_chunk = null;
    global_variables = null;
    heap_mutex = null;
  }

  // The initial page must hold the stack, task instance and trailing sentinel.
  static bool can_allocate_task(Program* program);

  // Allocates initial pages for heap.  Returns success.
  bool allocate();

  // Frees any of the fields that are not null.
  ~InitialMemoryManager();
};

class ObjectHeap {
 public:
  ObjectHeap(Program* program, Process* owner, Chunk* initial_chunk, Object** global_variables, Mutex* mutex);
  ~ObjectHeap();

  static word max_allocation_size() { return TOIT_PAGE_SIZE - 96; }

  inline void do_objects(const std::function<void (HeapObject*)>& func) {
    two_space_heap_.do_objects(func);
  }

  inline bool cross_process_gc_needed() const { return two_space_heap_.cross_process_gc_needed(); }
#ifdef TOIT_SANDBOX_RUST_GC
  // See TwoSpaceHeap::take_rust_cross_request.
  bool take_rust_cross_request() { return two_space_heap_.take_rust_cross_request(); }
#endif

  // Shared allocation operations.
  // Allocates an instance object in new space and fills it with nulls.
  Instance* allocate_instance(Smi* class_id);
  Array* allocate_array(word length, Object* filler);
  ByteArray* allocate_external_byte_array(word length, uint8* memory, bool dispose, bool clear_content = true);
  String* allocate_external_string(word length, uint8* memory, bool dispose);
  ByteArray* allocate_internal_byte_array(word length);
  String* allocate_internal_string(word length);
  Double* allocate_double(double value);
  LargeInteger* allocate_large_integer(int64 value);

  void queue_finalizer(CallableFinalizerNode* node) {
    runnable_finalizers_.append(node);
  }
  void process_registered_callback_finalizers(RootCallback* cb, LivenessOracle* oracle);
  void process_finalizer_queue(RootCallback* cb, LivenessOracle* oracle);
  void process_registered_vm_finalizers(RootCallback* cb, LivenessOracle* oracle);

  void iterate_finalization_roots(RootCallback* cb);
#if defined(TOIT_SANDBOX_GC_PROTOTYPES) && !defined(TOIT_EMBEDDED)
  // The heap dumps of the differential test (src/sandbox_gc.cc, TOIT_GC_DUMP):
  // calls [f] for every finalizer node: list (0 registered callback, 1
  // runnable, 2 VM), kind (0 Toit, 1 weak map, 4 VM), the node, its key and
  // lambda.
  void dump_finalizer_nodes(void* context, void (*f)(void* context, int list, int kind, void* node, Object* key, Object* lambda));
#endif
#ifdef TOIT_SANDBOX_RUST_GC
  // The finalizer nodes for the proved in-place collector (src/sandbox_gc.cc;
  // verified/gc/TRUSTED.md section 10). The node array has six words per
  // node: kind (0 Toit, 1 weak map, 2 and 3 the same in the queue, 4 VM),
  // key, lambda (0 for VM nodes), verdict, two words the collector uses;
  // the registered callback finalizers, then the queue, then the VM
  // finalizers, each in list order. [external] gets two words per VM node:
  // the key's external memory and its accounted size, read before the
  // collection (a dead key is overwritten by it).
  word rust_gc_node_count(word* callback_nodes);
  void rust_gc_fill_nodes(uword* nodes, uword* external);
  // After the collection: the verdicts acted on (KEEP: key and lambda
  // written back; QUEUE: the same and the node moved to the queue; DELETE:
  // unlinked and deleted; FREE: the external memory freed, then DELETE).
  void rust_gc_apply_verdicts(const uword* nodes, const uword* external);
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  // The node array of a minor collection (src/sandbox_gc.cc, SandboxRust-
  // Collector::collect_minor; verified/gc/src/gfin.rs): as above, but a
  // callback node whose key is old ([is_old]) gets the queued Toit kind (2:
  // KEEP whatever its key, gfin::theorem_queued_keep; the C++ keeps the node
  // in its list) and a VM node whose key is old is left out (the collector
  // would DELETE it, gfin::theorem_old_key_delete; its key does not move and
  // it has no lambda). [is_old] must give the same answers in both calls
  // (the old pages before the collection; a left-out node's key is unchanged).
  typedef bool (*RustGenIsOld)(void* data, HeapObject* key);
  word rust_gen_node_count(word* callback_nodes, RustGenIsOld is_old, void* data);
  void rust_gen_fill_nodes(uword* nodes, uword* external, RustGenIsOld is_old, void* data);
  void rust_gen_apply_verdicts(const uword* nodes, const uword* external, RustGenIsOld is_old, void* data);
#endif
#endif

#ifdef TOIT_ESP32
  // Diagnostic counters of the generational collector in untrusted heaps,
  // printed with the heartbeat (Kconfig TOIT_HEARTBEAT_S; defined only then).
  static void heartbeat_gc_counters(uint32* scavenges, uint32* full, uint32* max_us, uint32* sum_us);
  // Prints the "[gc-class]" lines: the collections of every heap by the class
  // of its process (system, trusted, untrusted), either collector.
  static void heartbeat_print_classes();
  // The footprint of untrusted heaps around their collections since the last
  // call (Kconfig TOIT_SANDBOX_GC_FOOTPRINT; defined only then; src/heap.cc).
  static void heartbeat_footprint(uint32 out[2][8]);
#endif

  Program* program() const { return program_; }

  int64 total_bytes_allocated() const {
    uint64 total = total_external_memory_.load(std::memory_order_relaxed) +
        two_space_heap_.total_bytes_allocated();
    ASSERT(total <= INT64_MAX);
    return static_cast<int64>(total);
  }
  int64 bytes_reserved() const { return external_memory_ + two_space_heap_.size(); }
  int64 bytes_allocated() const { return external_memory_ + two_space_heap_.used(); }
  uword external_memory() const { return external_memory_; }
  bool has_limit() const { return limit_ != max_heap_size_; }
  uword limit() const { return limit_; }

#if defined(TOIT_SANDBOX_RUST_GC_EXPERIMENT) && defined(TOIT_SANDBOX_RUST_GC_GEN)
  // EXPERIMENTAL (src/sandbox_gc.cc, TwoSpaceHeap::rust_gen_external_refused).
  bool rust_gen_external_refused(word size) { return two_space_heap_.rust_gen_external_refused(size); }
#endif

  bool system_refused_memory() const {
    return
        last_allocation_result_ == ALLOCATION_OUT_OF_MEMORY ||
        two_space_heap_.cross_process_gc_needed();
  }

  enum AllocationResult {
    ALLOCATION_SUCCESS,
    ALLOCATION_HIT_LIMIT,     // The process hit its self-imposed limit, we should run GC.
    ALLOCATION_OUT_OF_MEMORY  // The system is out of memory, we should GC other processes.
  };

  void set_last_allocation_result(ObjectHeap::AllocationResult result) {
    last_allocation_result_ = result;
  }

  Process* owner() { return owner_; }

 public:
  ObjectHeap(Program* program, Process* owner);

  Task* allocate_task();
  Stack* allocate_stack(word length);
  // Convenience methods for allocating proxy like objects.
  ByteArray* allocate_proxy(int length, uint8* memory, bool dispose = false) {
    return allocate_external_byte_array(length, memory, dispose, false);
  }
  ByteArray* allocate_proxy(bool dispose = false) {
    return allocate_proxy(0, null, dispose);
  }

  void print(Printer* printer);

  Object** global_variables() const { return global_variables_; }
  Task* task() { return task_; }
  void set_task(Task* task) { task_ = task; advance_v2_epoch(); }

  // The format-2 core's epoch: changes at every garbage collection of this
  // heap and every task switch. Unchanged epoch implies that no object of
  // this heap moved and the current task's stack object and its length are
  // the same (verified/core/TRUSTED.md, "Epoch"; the core compares it
  // around C++ primitive calls).
  const uword* v2_epoch_address() const { return &v2_epoch_; }
  // The allocation top and limit of new space, for the core's inline bump
  // allocation (the fast path of SemiSpace::try_allocate).
  uword* v2_new_space_top_address() { return two_space_heap_.new_space()->v2_top_address(); }
  const uword* v2_new_space_limit_address() { return two_space_heap_.new_space()->v2_limit_address(); }

  // Garbage collection operation for runtime objects.
  GcType gc(bool try_hard);

  bool add_callable_finalizer(Instance* key, Object* lambda, bool make_weak);
  // Removes the Toit finalizer or weak-map registration of the key, if any.
  void remove_callable_finalizer(Instance* key);
  bool add_vm_finalizer(HeapObject* key);

  bool has_finalizer_to_run() const { return !runnable_finalizers_.is_empty(); }
  Object* next_finalizer_to_run();

  // Counts wrap to zero after the largest nonnegative int that fits a Smi.
  int gc_count(GcType type) {
    if (type == NEW_SPACE_GC) return gc_count_;
    if (type == FULL_GC) return full_gc_count_;
    if (type == COMPACTING_GC) return full_compacting_gc_count_;
    UNREACHABLE();
  }

  void add_external_root(HeapRoot* element) { external_roots_.prepend(element); }
  void remove_external_root(HeapRoot* element) { element->unlink(); }

  void iterate_chunks(void* context, process_chunk_callback_t* callback);

  void set_max_heap_size(word bytes) { max_heap_size_ = bytes; }
  word max_heap_size() const { return max_heap_size_; }

  word max_external_allocation();
  void register_external_allocation(word size);
  void unregister_external_allocation(word size);

  bool has_max_heap_size() const { return max_heap_size_ != 0; }
  bool has_pending_limit() const { return limit_ != pending_limit_; }

  bool retrying_primitive() const { return retrying_primitive_; }

  // Declares that an allocation failure of the current primitive call leaves
  // nothing behind and that the system process's callers of the primitive
  // handle its OUT_OF_MEMORY: when the system process runs out of memory in
  // it, the call fails (after the usual collections) instead of restarting
  // the device (report_allocation_failure). Set by the primitives the system
  // process serves for others (starting a container, writing an image, the
  // flash registry), at their start; cleared when the primitive call ends.
  void set_allocation_failure_recoverable() { allocation_failure_recoverable_ = true; }
  bool allocation_failure_recoverable() const { return allocation_failure_recoverable_; }

  INLINE void leave_primitive() {
    retrying_primitive_ = false;
    allocation_failure_recoverable_ = false;
    if (limit_ != pending_limit_) install_heap_limit();
  }

  void iterate_roots(RootCallback* callback);

  // Update the memory limit for triggering the next old-space GC.  We base
  // this on a multiple of the number of chunks in use and the externally
  // allocated memory just after the previous GC.
  word update_pending_limit();

 private:
  // Whether a callable finalizer node fits the quota and the sandbox floor.
  bool admit_callable_finalizer_node();
  bool prepend_callable_finalizer(Instance* key, Object* lambda, bool weak_map);
  void unlink_callable_finalizers(Instance* key);
  uword reserved_heap_bytes() const;
  Program* const program_;
  HeapObject* _allocate_raw(word byte_size) {
    return two_space_heap_.allocate(byte_size);
  }

  // The raw allocation of the allocators in heap.cc. In the copying mode of
  // sandboxed processes (src/sandbox_gc.h) the space grows by a page before
  // a collection is asked for and old space is never used.
  HeapObject* allocate_raw(word byte_size) {
#ifdef TOIT_SANDBOX_COPYING_HEAP
    if (two_space_heap_.is_copying()) return two_space_heap_.copying_allocate(byte_size);
#endif
    return _allocate_raw(byte_size);
  }

  inline uword allocate_new_space(word byte_size) {
    return two_space_heap_.allocate_new_space(byte_size);
  }

  void install_heap_limit();

  bool retrying_primitive_ = false;
  bool allocation_failure_recoverable_ = false;
  AllocationResult last_allocation_result_ = ALLOCATION_SUCCESS;

  void process_registered_finalizers_helper(FinalizerNodeFifo* list, RootCallback* cb, LivenessOracle* oracle, bool in_closure_queue);

  Process* owner_;
  TwoSpaceHeap two_space_heap_;

  static const word _UNLIMITED_EXPANSION = 0x7fffffff;

  // Number of bytes used before forcing a GC, including external memory.
  // Set to max_heap_size_ to have no limit.
  word limit_ = 0;
  // This limit will be installed at the end of the current primitive.
  word pending_limit_ = 0;

  word max_heap_size_ = 0;  // Configured max heap size, incl. external allocation.
  std::atomic<uword> external_memory_;  // Allocated external memory in bytes.
  std::atomic<uint64> total_external_memory_;  // Includes memory that was later freed.

  Task* task_ = null;
  ObjectNotifierList object_notifiers_;

  // A Toit finalizer is on one of these lists.
  FinalizerNodeFifo runnable_finalizers_;  // Contains finalizers that must be executed.
  FinalizerNodeFifo registered_callback_finalizers_;  // Toit finalizers and weak maps.

  // A VM finalizer is on this list.
  FinalizerNodeFifo registered_vm_finalizers_;

  uword v2_epoch_ = 0;
  void advance_v2_epoch() { v2_epoch_ = v2_epoch_ + 1; }
  static int next_gc_count(int count);
  void record_gc(GcType type);
  int gc_count_ = 0;
  int full_gc_count_ = 0;
  int full_compacting_gc_count_ = 0;
  Object** global_variables_ = null;

  HeapRootList external_roots_;

#ifdef TOIT_GC_DEVICE_STATS
  // EXPERIMENTAL measurement (Kconfig TOIT_GC_DEVICE_STATS, devices only,
  // default off; verified/gc/DEVICE-GEN.md): this heap's collections by kind
  // (src/heap.cc, DEVICE_GC_*), their CPU cycles, the longest, the largest
  // heap size seen around a collection and the least free system memory at
  // the start of one; printed as a "GCDEV" line when the heap dies.
  static const int DEVICE_GC_KINDS = 8;
  unsigned device_gc_n_[DEVICE_GC_KINDS] = {};
  uint64 device_gc_cycles_[DEVICE_GC_KINDS] = {};
  unsigned device_gc_max_[DEVICE_GC_KINDS] = {};
  unsigned device_gc_migrated_ = 0;
  uword device_gc_peak_size_ = 0;
  uword device_gc_min_free_ = ~static_cast<uword>(0);
  int64 device_gc_born_us_ = 0;
  uword device_gc_tables_max_ = 0;  // The proved collector's tables, the most held.
  uword device_gc_min_largest_ = ~static_cast<uword>(0);  // The least largest free block at a collection.
  void device_gc_note(int kind, uint32 cycles, uword size_before, uword free_before, uword largest_before);
  void device_gc_print();
  // Per phase (src/heap.cc, DEVICE_PH_*; toit_gc_tick): the cycles of each
  // phase summed per kind slot (DEVICE_GC_SLOTS: the C++ collector's three
  // kinds, or the proved one's minor, compacting, sweeping and evacuating
  // collections) in units of 16 cycles, and the phases of each slot's
  // longest collection in cycles. Full collections also by the heap's used
  // bytes after them (bins of 16 KB): count, 16-cycle units, longest.
  // Minor collections: young and old pages, survivor bytes, roots and
  // gathered slots (always 0 now: the aging slot buffer was removed) summed
  // (TwoSpaceHeap::device_gc_info_).
  static const int DEVICE_GC_SLOTS = 4;
  static const int DEVICE_PH_COUNT = DEVICE_PH_N;
  static const int DEVICE_GC_BINS = 8;
  uint32 device_ph_sum_[DEVICE_GC_SLOTS][DEVICE_PH_COUNT] = {};
  uint32 device_ph_max_[DEVICE_GC_SLOTS][DEVICE_PH_COUNT] = {};
  uint32 device_ph_max_used_[DEVICE_GC_SLOTS] = {};
  uint16 device_bin_n_[DEVICE_GC_SLOTS][DEVICE_GC_BINS] = {};
  uint32 device_bin_sum_[DEVICE_GC_SLOTS][DEVICE_GC_BINS] = {};
  uint32 device_bin_max_[DEVICE_GC_SLOTS][DEVICE_GC_BINS] = {};
  uint32 device_minor_info_[6] = {};
  uint32 device_minor_max_info_[6] = {};
  void device_gc_phases_print();
#endif

  // We can iterate all processes and their chunks in order
  // to produce a memory report, but we can't do that in the
  // middle of a GC that frees and allocates chunks, so this
  // per-heap mutex protects against that.
  Mutex* mutex_;

  friend class Interpreter;
  friend class ObjectNotifier;
  friend class Process;
};

} // namespace toit
