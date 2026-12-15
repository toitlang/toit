// Copyright (c) 2022, the Dartino project authors. Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE.md file.

#include "../../top.h"

#include "../../flags.h"
#include "../../heap.h"
#include "../../objects.h"
#include "../../process.h"
#include "two_space_heap.h"
#include "mark_sweep.h"

namespace toit {

TwoSpaceHeap::TwoSpaceHeap(Program* program, ObjectHeap* process_heap, Chunk* chunk)
    : program_(program),
      process_heap_(process_heap),
      old_space_(program, this),
      semi_space_(program, chunk) {
  semi_space_size_ = TOIT_PAGE_SIZE;
  if (chunk) water_mark_ = chunk->start();
}

TwoSpaceHeap::~TwoSpaceHeap() {
#ifdef TOIT_SANDBOX_GC_PROTOTYPES
  if (stats_ != null) {
    stats_->print(this);
    delete stats_;
  }
#endif
  // This chunk was removed from the semispace during scavenging, so neither
  // space's destructor owns it anymore.
  if (spare_chunk_) ObjectMemory::free_chunk(spare_chunk_);
#ifdef TOIT_SANDBOX_RUST_GC
  free(rust_gc_tables_);
#endif
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  rust_gen_print_stats();
  free(rust_gen_tables_);
  free(rust_gen_old_);
  free(rust_gen_used_);
  free(rust_gen_slots_);
#endif
}

word TwoSpaceHeap::max_external_allocation() {
  word result = process_heap_->max_external_allocation();
  // The heap of a sandboxed process leaves the sandbox heap floor of the
  // system heap free (Process::sandbox_heap_room).
  Process* owner = process_heap_->owner();
  if (owner == null || result < 0) return result;
  word room = owner->sandbox_heap_room();
  return (room >= 0 && room < result) ? room : result;
}

Process* TwoSpaceHeap::process() {
  return process_heap_->owner();
}

HeapObject* TwoSpaceHeap::allocate(uword size) {
  uword result = semi_space_.allocate(size);
  if (result == 0) {
    return new_space_allocation_failure(size);
  }
  return HeapObject::from_address(result);
}

#ifdef TOIT_DEBUG
static const uword MINIMUM_POST_GC_SPACE = TOIT_PAGE_SIZE >> 2;
#else
static const uword MINIMUM_POST_GC_SPACE = TOIT_PAGE_SIZE >> 1;
#endif

HeapObject* TwoSpaceHeap::new_space_allocation_failure(uword size) {
  if (size >= MINIMUM_POST_GC_SPACE) {
    large_allocation_failed_ = true;
  }
  if (process_heap_->retrying_primitive()) {
    // When we are rerunning a primitive after a GC we don't want to
    // trigger a new GC unless we abolutely have to, so we allow allocation
    // directly into old-space.
    uword result = old_space_.allocate(size);
    if (result != 0) {
      record_direct_old_allocation(result, size);
      return HeapObject::from_address(result);
    }
  }
  return null;
}

void TwoSpaceHeap::record_direct_old_allocation(uword address, uword size) {
  // New-space allocations are counted through its used-byte total.
  // This primitive retry bypasses new space, so account for it here.
  total_bytes_allocated_.fetch_add(size, std::memory_order_relaxed);
  // The code that populates newly allocated objects assumes that they
  // are in new space and does not have a write barrier.  We mark the
  // object dirty immediately, so it is checked by the next GC.
  GcMetadata::insert_into_remembered_set(address);
}

Chunk* TwoSpaceHeap::swap_semi_spaces(SemiSpace& from, SemiSpace& to) {
  water_mark_ = to.top();
  bool postpone_old_space = old_space()->is_empty() && !large_allocation_failed_;
#ifdef TOIT_DEBUG
  // Don't start promoting to old space until the post GC heap size
  // hits at least 3/4 of a page.  This keeps us in new space for
  // longer, which can flush out some bugs in tests by moving objects
  // more agressively.
  bool lots_of_survivors = to.size() - to.used() < MINIMUM_POST_GC_SPACE;
#else
  // Don't start promoting to old space until the post GC heap size
  // hits at least half a page.
  bool lots_of_survivors = GcMetadata::large_heap_heuristics() >= 40 || to.used() >= TOIT_PAGE_SIZE / 2;
#endif
  if (postpone_old_space && !lots_of_survivors) {
    // Reset the age of surviving new-space objects by putting the water mark
    // right at the start.
    water_mark_ = to.single_chunk_start();
  }
  if (process_heap_->has_max_heap_size()) {
    uword limit = process_heap_->limit();
    if (limit <= TOIT_PAGE_SIZE) {
      // If we can't expand old space it's faster to not even try.
      water_mark_ = to.single_chunk_start();
    }
  }
  Chunk* spare = from.remove_chunk();
  from.take_survivors(to);
  return spare;
}

template <class SomeSpace>
HeapObject* ScavengeVisitor::clone_into_space(Program* program, HeapObject* original, SomeSpace* to) {
  ASSERT(!to->includes(original->_raw()));
  ASSERT(!original->has_forwarding_address());
  // Copy the object to the 'to' space and insert a forwarding pointer.
  int object_size = original->size(program);
  uword new_address = to->allocate(object_size);
  if (new_address == 0) return null;
  HeapObject* target = HeapObject::from_address(new_address);
  // Copy the content of source to target.
  memcpy(reinterpret_cast<void*>(new_address), reinterpret_cast<void*>(original->_raw()), object_size);
  original->set_forwarding_address(target);
  return target;
}

inline void ScavengeVisitor::scavenge_root(Object** p) {
  if (!in_from_space(*p)) {
    return;
  }
  HeapObject* old_object = reinterpret_cast<HeapObject*>(*p);
  if (old_object->has_forwarding_address()) {
    HeapObject* destination = old_object->forwarding_address();
    *p = destination;
    if (in_to_space(destination)) *record_ = GcMetadata::NEW_SPACE_POINTERS;
  } else {
    if (old_object->_raw() < water_mark_) {
      HeapObject* moved_object = clone_into_space(program_, old_object, old_);
      // The old space may fill up.  This is a bad moment for a GC, so we
      // promote to the to-space instead.
      if (moved_object == NULL) {
        trigger_old_space_gc_ = true;
        moved_object = clone_into_space(program_, old_object, &to_);
        *record_ = GcMetadata::NEW_SPACE_POINTERS;
      }
      *p = moved_object;
    } else {
      *p = clone_into_space(program_, old_object, &to_);
      *record_ = GcMetadata::NEW_SPACE_POINTERS;
    }
    ASSERT(*p != NULL);  // In an emergency we can move to to-space.
  }
}

void ScavengeVisitor::do_roots(Object** start, word count) {
  Object** end = start + count;
  for (Object** p = start; p < end; p++) {
    scavenge_root(p);
  }
}

void SemiSpace::start_scavenge() {
  flush();

  for (auto chunk : chunk_list_) chunk->set_scavenge_pointer(chunk->start());
}

void TwoSpaceHeap::do_scavenge(ScavengeVisitor* visitor) {
  SemiSpace* from = new_space();
  SemiSpace* to = visitor->to_space();
  to->start_scavenge();
  old_space()->start_scavenge();

  process_heap_->iterate_roots(visitor);

  old_space()->visit_remembered_set(visitor);

  // Scavenge as much as possible so we can identify which objects need
  // finalizing.
  visitor->complete_scavenge();

  // Process finalizers.
  process_heap_->process_registered_callback_finalizers(visitor, from);
  process_heap_->process_finalizer_queue(visitor, from);

  // Scavenge as much as possible to find things that are reachable through
  // the finalization lambdas.  This may revive some objects that are
  // scheduled for finalization.
  visitor->complete_scavenge();

  // No more objects can be revived now, so we can process the external
  // memory freeing finalizers.
  process_heap_->process_registered_vm_finalizers(visitor, from);

  visitor->complete_scavenge();

  old_space()->end_scavenge();

  total_bytes_allocated_.fetch_sub(to->used(), std::memory_order_relaxed);
}

GcType TwoSpaceHeap::collect_new_space(bool try_hard) {
  SemiSpace* from = new_space();

  // Avoid getting time if we don't need it.  Best-case scavenges
  // are around 1us on desktop and this call is surprisingly expensive.
  uint64 start = (Flags::tracegc) ? OS::get_monotonic_time() : 0;

  // Might get set during scavenge if we fail to promote to a full old-space
  // that can't be expanded.
  malloc_failed_ = false;

  total_bytes_allocated_.fetch_add(from->used(), std::memory_order_relaxed);

  if (has_empty_new_space()) {
    if (Flags::tracegc) {
      printf("Old-space-only GC (try_hard = %s)\n", try_hard ? "true" : "false");
    }
    return collect_old_space_if_needed(try_hard, try_hard);
  }

  old_space()->flush();
  from->flush();

#ifdef TOIT_DEBUG
  if (Flags::validate_heap) validate();
#endif

  uword old_used = old_space()->used();
  word old_external = process_heap_->external_memory();
  word from_used;
  word to_used;
  bool trigger_old_space_gc;

  if (!ObjectMemory::spare_chunk_mutex()) FATAL("ObjectMemory::set_up() not called");

  if (GcMetadata::large_heap_heuristics() > 60 && spare_chunk_ == null) {
    // Try to create a spare chunk that's exclusive to this heap.
    // If this fails we fall back on the global spare chunk.  It will
    // never fail on host machines.
    spare_chunk_ = ObjectMemory::allocate_chunk(null, TOIT_PAGE_SIZE);
  }

  if (!spare_chunk_) {
    // Use shared spare chunk.
    Locker locker(ObjectMemory::spare_chunk_mutex());
    Chunk* spare_chunk = ObjectMemory::take_spare_chunk(locker);

    ScavengeVisitor visitor(program_, this, spare_chunk);
    SemiSpace* to = visitor.to_space();
    do_scavenge(&visitor);

    from_used = from->used();
    to_used = to->used();
    trigger_old_space_gc = visitor.trigger_old_space_gc();

    ObjectMemory::set_spare_chunk(locker, swap_semi_spaces(*from, *to));
  } else {
    // Use our own spare chunk. This means we don't need the lock.
    ScavengeVisitor visitor(program_, this, spare_chunk_);
    SemiSpace* to = visitor.to_space();
    do_scavenge(&visitor);

    from_used = from->used();
    to_used = to->used();
    trigger_old_space_gc = visitor.trigger_old_space_gc();

    spare_chunk_ = swap_semi_spaces(*from, *to);
#ifdef TOIT_DEBUG
    spare_chunk_->scramble();
#endif
  }

  if (Flags::tracegc) {
    uint64 end = OS::get_monotonic_time();
    int f = from_used;
    int t = to_used;
    int o = old_used;
    int oe = old_external;
    int ne = process_heap_->external_memory();
    int old = old_space()->used();

    uword overhead = old_space()->size() - old;

    char overhead_buffer[40];
    if (overhead < TOIT_PAGE_SIZE) {
      overhead_buffer[0] = '\0';
    } else {
      overhead_buffer[sizeof(overhead_buffer) - 1] = '\0';
      snprintf(overhead_buffer, sizeof(overhead_buffer) - 1, " +%dk overhead", static_cast<int>(overhead) >> 10);
    }

    char external_buffer[40];
    external_buffer[sizeof(external_buffer) - 1] = '\0';
    if (oe >> 10 == ne >> 10) {
      if (oe >> 10 == 0) {
        external_buffer[0] = '\0';
      } else {
        snprintf(external_buffer, sizeof(external_buffer) - 1, ", external %dk", oe >> 10);
      }
    } else {
      snprintf(external_buffer, sizeof(external_buffer) - 1, ", external %dk->%dk",
          oe >> 10,
          ne >> 10);
    }

    printf("%p Scavenge: %d%c->%d%c (old-gen %d%c->%d%c%s%s) %dus\n",
        process_heap_->owner(),
        (f >> 10) ? (f >> 10) : f,
        (f >> 10) ? 'k' : 'b',
        (t >> 10) ? (t >> 10) : t,
        (t >> 10) ? 'k' : 'b',
        (o >> 10) ? (o >> 10) : o,
        (o >> 10) ? 'k' : 'b',
        (old >> 10) ? (old >> 10) : old,
        (old >> 10) ? 'k' : 'b',
        overhead_buffer,
        external_buffer,
        static_cast<int>(end - start));
  }

#ifdef TOIT_SANDBOX_GC_PROTOTYPES
  if (stats_ != null) stats_->record_scavenge(to_used, old_space()->used() - old_used);
#endif

  ASSERT(from_used >= to_used);
  // Find out how much garbage was found.
  word progress = (from_used - to_used) - (old_space()->used() - old_used);
  // There's a little overhead when allocating in old space which was not there
  // in new space, so we might overstate the number of promoted bytes a little,
  // which could result in an understatement of the garbage found, even to make
  // it negative.
  if (progress > 0) {
    old_space()->report_new_space_progress(progress);
  }

  return collect_old_space_if_needed(try_hard, trigger_old_space_gc);
}

uint64 TwoSpaceHeap::total_bytes_allocated() const {
  uint64 result = total_bytes_allocated_.load(std::memory_order_relaxed);
#ifdef TOIT_SANDBOX_COPYING_HEAP
  result += new_space_used();
#else
  result += new_space()->used();
#endif
  return result;
}

GcType TwoSpaceHeap::collect_old_space_if_needed(bool force_compact, bool force) {
#ifdef TOIT_DEBUG
  if (Flags::validate_heap) {
    validate();
    old_space()->validate_before_mark_sweep(OLD_SPACE_PAGE, false);
    new_space()->validate_before_mark_sweep(NEW_SPACE_PAGE, true);
  }
#endif
  if (!force && !force_compact && !old_space()->needs_garbage_collection()) {
    return NEW_SPACE_GC;
  }

  ASSERT(old_space()->is_flushed());
  ASSERT(new_space()->is_flushed());
  return collect_old_space(force_compact);
}

#ifdef TOIT_DEBUG
void TwoSpaceHeap::validate() {
  new_space()->validate();
  old_space()->validate();
}
#endif

GcType TwoSpaceHeap::collect_old_space(bool force_compact) {
  uint64 start = OS::get_monotonic_time();
  uword old_used = old_space()->used();
  uword old_external = process_heap_->external_memory();

#ifdef TOIT_SANDBOX_GC_PROTOTYPES
  uint64 full_start = stats_ != null ? GcStats::instructions() : 0;
#endif
  bool compacted = perform_garbage_collection(force_compact);
#ifdef TOIT_SANDBOX_GC_PROTOTYPES
  if (stats_ != null) {
    stats_->record_full(compacted, GcStats::instructions() - full_start, old_space()->used(), old_space()->size());
  }
#endif

  if (Flags::tracegc) {
    uint64 end = OS::get_monotonic_time();
    int f = old_used;
    int t = old_space()->used();
    uword overhead = old_space()->size() - t;
    int oe = old_external;
    int ne = process_heap_->external_memory();

    char overhead_buffer[40];
    if (overhead < TOIT_PAGE_SIZE) {
      overhead_buffer[0] = '\0';
    } else {
      overhead_buffer[sizeof(overhead_buffer) - 1] = '\0';
      snprintf(overhead_buffer, sizeof(overhead_buffer) - 1, " +%dk overhead", static_cast<int>(overhead) >> 10);
    }

    char external_buffer[40];
    external_buffer[sizeof(external_buffer) - 1] = '\0';
    if (oe >> 10 == ne >> 10) {
      if (oe >> 10 == 0) {
        external_buffer[0] = '\0';
      } else {
        snprintf(external_buffer, sizeof(external_buffer) - 1, " (external %dk)", oe >> 10);
      }
    } else {
      snprintf(external_buffer, sizeof(external_buffer) - 1, " (external %dk->%dk)",
          oe >> 10,
          ne >> 10);
    }

    printf("%p Mark-sweep%s: %d%c->%d%c%s%s %dus\n",
        process_heap_->owner(),
        compacted ? "-compact" : "",
        (f >> 10) ? (f >> 10) : f,
        (f >> 10) ? 'k' : 'b',
        (t >> 10) ? (t >> 10) : t,
        (t >> 10) ? 'k' : 'b',
        overhead_buffer,
        external_buffer,
        static_cast<int>(end - start));
  }

  old_space()->set_promotion_failed(false);

#ifdef TOIT_DEBUG
  if (Flags::validate_heap) {
    validate();
  }
#endif

  return compacted ? COMPACTING_GC : FULL_GC;
}

bool TwoSpaceHeap::perform_garbage_collection(bool force_compact) {
  // Mark all reachable objects.  We mark all live objects in new-space too, to
  // detect liveness paths that go through new-space, but we just clear the
  // mark bits afterwards.  Dead objects in new-space are only cleared in a
  // new-space GC (scavenge).
  SemiSpace* semi_space = new_space();
  MarkingStack stack(program_);
  MarkingVisitor marking_visitor(semi_space, &stack);

  process_heap_->iterate_roots(&marking_visitor);

  stack.process(&marking_visitor, old_space(), semi_space);

  process_heap_->process_registered_callback_finalizers(&marking_visitor, old_space());
  process_heap_->process_finalizer_queue(&marking_visitor, old_space());

  stack.process(&marking_visitor, old_space(), semi_space);

  process_heap_->process_registered_vm_finalizers(&marking_visitor, old_space());

  stack.process(&marking_visitor, old_space(), semi_space);

  word regained_by_compacting = old_space()->compute_compaction_destinations();

  bool compact = force_compact || regained_by_compacting > 0;

  if (compact) {
    // We can reclaim some memory by compacting.
    compact_heap();
  } else {
    // Do a non-compacting GC this time for speed.
    sweep_heap();
  }

#ifdef TOIT_DEBUG
  if (Flags::validate_heap) validate();
#endif

  return compact;
}

void TwoSpaceHeap::sweep_heap() {
  SemiSpace* semi_space = new_space();

  old_space()->set_compacting(false);

  // Sweep over the old-space and rebuild the freelist.
  uword used_after = old_space()->sweep();

  // These are only needed during the mark phase, we can clear them without
  // looking at them.
  semi_space->clear_mark_bits();

  old_space()->set_used(used_after);
  old_space()->set_used_after_last_gc(used_after);
}

// Class for visiting pointers inside heap objects.
class HeapObjectPointerVisitor : public HeapObjectVisitor {
 public:
  HeapObjectPointerVisitor(Program* program, RootCallback* visitor)
      : HeapObjectVisitor(program)
      , visitor_(visitor) {}
  virtual ~HeapObjectPointerVisitor() {}

  virtual uword visit(HeapObject* object) {
    uword size = object->size(program_);
    object->roots_do(program_, visitor_);
    return size;
  }

 private:
  RootCallback* visitor_;
};

void TwoSpaceHeap::compact_heap() {
  SemiSpace* semi_space = new_space();

  old_space()->set_compacting(true);

  old_space()->clear_free_list();

  old_space()->zap_object_starts();

  FixPointersVisitor fix;
  CompactingVisitor compacting_visitor(program_, old_space(), &fix);
  old_space()->iterate_objects(&compacting_visitor);
  uword used_after = compacting_visitor.used();
  old_space()->set_used(used_after);
  old_space()->set_used_after_last_gc(used_after);

  HeapObjectPointerVisitor new_space_visitor(program_, &fix);
  // When iterating the semi-space, use the old_space to determine liveness.
  // This works because it checks the mark bits, which are all valid at this
  // point, even in the semi-space.  This means we don't fix pointers in dead
  // objects - although it's probably harmless to fix such pointers this seems
  // cleaner and might avoid a crash if an allocation failure in a primtive
  // left partially initialized objects in the semi-space.
  semi_space->iterate_objects(&new_space_visitor, old_space());

  process_heap_->iterate_roots(&fix);
  process_heap_->iterate_finalization_roots(&fix);

  semi_space->clear_mark_bits();
  old_space()->clear_mark_bits();
  old_space()->mark_chunk_ends_free();
}

#ifdef TOIT_DEBUG
void TwoSpaceHeap::find(uword word) {
  semi_space_.find(word, "data semi_space");
  old_space_.find(word, "oldspace");
#ifdef DARTINO_TARGET_OS_LINUX
  FILE* fp = fopen("/proc/self/maps", "r");
  if (fp == NULL) return;
  size_t length;
  char* line = NULL;
  while (getline(&line, &length, fp) > 0) {
    char* start;
    char* end;
    char r, w, x, p;  // Permissions.
    char filename[1000];
    memset(filename, 0, 1000);
    sscanf(line, "%p-%p %c%c%c%c %*x %*5c %*d %999c", &start, &end, &r, &w, &x,
           &p, &(filename[0]));
    // Don't search in mapped files.
    if (filename[0] != 0 && filename[0] != '[') continue;
    if (filename[0] == 0) {
      snprintf(filename, sizeof(filename), "anonymous: %p-%p %c%c%c%c", start,
               end, r, w, x, p);
    } else {
      if (filename[strlen(filename) - 1] == '\n') {
        filename[strlen(filename) - 1] = 0;
      }
    }
    // If we can't read it, skip.
    if (r != 'r') continue;
    for (char* current = start; current < end; current += 4) {
      uword w = *reinterpret_cast<uword*>(current);
      if (w == word) {
        fprintf(stderr, "Found %p in %s at %p\n", reinterpret_cast<void*>(w),
                filename, current);
      }
    }
  }
  fclose(fp);
#endif  // __linux
}
#endif  // TOIT_DEBUG

}  // namespace toit
