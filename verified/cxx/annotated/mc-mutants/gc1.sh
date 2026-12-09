# Copyright (C) 2026 Toit contributors.
#
# The mutants of the collector glue's model-checker families (sourced by
# run.sh at the end of its first phase; every helper of run.sh is defined):
# the mark-sweep-compact collector's phases and visitors (gc-collection-
# phases, gc-compaction-*, gc-compacted-chunk-tails, gc-mark-*), its
# finalizer processing (gc-callable-finalizer, gc-external-finalizer-*), the
# task root (gc-current-task), the chunk descriptors (gc-chunk-insert,
# gc-chunk-lifecycle*), the hosts' page layer (gc-heap-reservation,
# gc-host-pages) and the ESP32 internal-RAM trim (gc-internal-ram-range).
# Each mutant is a cpp_violation (or a wrapper of one): a minimal defect of
# src/ that must violate exactly the named property; its options are the
# family job's own (run.sh --list), the variant's flags included. Each
# defect is placed so that on every counterexample the named assertion is
# the first one to fail.

# gc1_conf ABI: the word width (GC1_BITS) and the variant flags cpp_equivalence
# appends (GC1_FLAGS) for ABI: ILP32-4k the devices' 4 KB pages.
gc1_conf() {
  GC1_BITS=32
  GC1_FLAGS=()
  [ "$1" = LP64 ] && GC1_BITS=64
  [ "$1" = ILP32-4k ] && GC1_FLAGS=(-DTOIT_HOST_SMALL_PAGES)
  return 0
}

# The input preparations of the families whose wrappers extract code from
# src/ (run.sh: compaction_scan, compaction_switch, compaction_last_fit,
# gc_chunk_with_destructor), the same extractions from the mutated copy:
# gc1_*_inc SRC INC writes the include of the family into INC.
gc1_scan_inc() {
  mkdir -p "$2" || return 1
  awk '/^GcMetadata::Destination GcMetadata::calculate_object_destinations[(]/ { planner=1 }
       planner && /^    while [(]dest.address <= dest.limit[)] [{]$/ { active=1; loops++ }
       active && /^        return dest;$/ { print "        reason = SOURCE_END;"; exits++ }
       active && /^    }$/ { print "      reason = ADVANCED; return dest;"; active=0; edges++; print; next }
       active { print }
       /^}/ { planner=0 }
       END { if (loops != 1 || exits != 1 || edges != 1 || active) exit 1 }' \
      "$1/third_party/dartino/gc_metadata.cc" > "$2/compaction_scan.inc"
}
gc1_switch_inc() {
  mkdir -p "$2" || return 1
  awk '/^GcMetadata::Destination GcMetadata::calculate_object_destinations[(]/ { planner=1 }
       planner && /if [(]src == src_start[)] [{]/ { block++; active=1; next }
       active { print; if ($0 ~ /^[[:space:]]*goto restart;/) { active=0; jumps++ } }
       /^}/ { planner=0 }
       END { if (block != 1 || jumps != 1 || active) exit 1 }' \
      "$1/third_party/dartino/gc_metadata.cc" > "$2/compaction_switch.inc" || return 1
  awk '/^GcMetadata::Destination GcMetadata::calculate_object_destinations[(]/ { planner=1 }
       planner && /^    int overhang =/ { active=1; differences++ }
       active && /^    src_start = src;/ { active=0; ends++ }
       active { print }
       /^}/ { planner=0 }
       END { if (differences != 1 || ends != 1 || active) exit 1 }' \
      "$1/third_party/dartino/gc_metadata.cc" > "$2/compaction_overhang.inc"
}
gc1_last_fit_inc() {
  mkdir -p "$2" || return 1
  awk '/^uword GcMetadata::last_line_that_fits[(]/ { active=1; bodies++; sub(/GcMetadata::/, "CheckedPlanner::") }
       active {
         sizes += gsub(/object->size[(]program[)]/, "checked_size(object, program)")
         marks += gsub(/is_marked[(]object[)]/, "header_at(object->_raw())->marked")
         dests += gsub(/get_destination[(]object[)]/, "header_at(object->_raw())->destination")
         sentinels += gsub(/has_sentinel_at[(]object->_raw[(][)][)]/, "header_at(object->_raw())->sentinel")
         print
       }
       /^}/ { active=0 }
       END { if (bodies != 1 || sizes != 2 || marks != 1 || dests != 2 || sentinels != 3 || active) exit 1 }' \
      "$1/third_party/dartino/gc_metadata.cc" > "$2/compaction_last_fit.inc"
}
gc1_chunk_inc() {
  mkdir -p "$2" || return 1
  awk '/^  delete chunk;$/ {print "  chunk->~Chunk();"; print "  ::operator delete(chunk);"; n++; next}
       {print}
       END {if (n != 1) exit 1}' "$1/third_party/dartino/object_memory.cc" > "$2/object_memory.inc"
}
# gc1_prepared PREPARE JOB ABI BITS HARNESS FILE PROPERTY FROM TO [OPTIONS...]:
# a cpp_violation whose include directory (passed first, as the family job's
# -I option) PREPARE makes from the mutated copy of src/.
gc1_prepared() {
  local prepare="$1" job="$2" abi="$3" bits="$4" harness="$5" file="$6" property="$7" from="$8" to="$9"
  shift 9
  local inc="$ACXX_WORK/$job-$(abi_tag "$abi" "$bits")"
  rm -rf "$inc"
  MUTANT_PREPARE="$prepare {SRC} $inc" cpp_violation "$job" "$abi" "$bits" "$harness" "$file" \
    "$property" "$from" "$to" "-I$inc" "$@"
}
# gc1_chunk_mutant JOB ABI BITS PROPERTY FROM TO [OPTIONS...]: a mutant of
# object_memory.cc for gc_chunk_lifecycle (gc_chunk_with_destructor's
# options: the prepared include, the mutated dartino directory, the leak
# check, then the family's own).
gc1_chunk_mutant() {
  local job="$1" abi="$2" bits="$3" property="$4" from="$5" to="$6"
  shift 6
  local dir="$ACXX_WORK/mutant-src/$job-$(abi_tag "$abi" "$bits")/src/third_party/dartino"
  gc1_prepared gc1_chunk_inc "$job" "$abi" "$bits" gc_chunk_lifecycle third_party/dartino/object_memory.cc \
    "$property" "$from" "$to" "-I$dir" --memory-leak-check "$@"
}

# --- gc-callable-finalizer (../harness/gc_callable_finalizer.cc) ---
for abi in LP64 ILP32 ILP32-4k; do
  gc1_conf "$abi"
  # The callback of a dead key scheduled with the key's finalizer bit still
  # set: the object keeps claiming an active finalizer after it was queued.
  spawn cpp_violation gc-callable-finalizer-active-bit-kept "$abi" "$GC1_BITS" gc_callable_finalizer heap_roots.cc \
    "clear only the active bit when scheduling the callback" \
    "  key_->clear_has_active_finalizer();
  // Clear the key so it is not retained." "  // Clear the key so it is not retained." \
    --unwind 3 "${GC1_FLAGS[@]}"
done

# --- gc-external-finalizer-* (../harness/gc_external_finalizer.cc) ---
for abi in LP64 ILP32; do
  gc1_conf "$abi"
  # RAW: the charge refunded before the buffer is freed: for a moment the
  # heap's external memory no longer covers a buffer it still owns.
  spawn cpp_violation gc-external-finalizer-raw-refund-first "$abi" "$GC1_BITS" gc_external_finalizer heap_roots.cc \
    "release before refunding its charge" \
    "    free(memory);
    heap_->owner()->unregister_external_allocation(accounting_size);
  }
}
#else" "    heap_->owner()->unregister_external_allocation(accounting_size);
    free(memory);
  }
}
#else" \
    -DCXXV_STORAGE_KIND=RAW --unwind 2 --memory-leak-check
  # STRING_BUFFER: the refund of a dead external string without its
  # terminating byte: one byte of external memory stays charged forever.
  spawn cpp_violation gc-external-finalizer-string_buffer-no-terminator "$abi" "$GC1_BITS" gc_external_finalizer heap_roots.cc \
    "preserve the live charge until disposal and keep the lifetime counter unchanged" \
    "    memory = string->as_external();
    // Add one because the strings are allocated with a null termination byte.
    accounting_size = string->length() + 1;" "    memory = string->as_external();
    // Add one because the strings are allocated with a null termination byte.
    accounting_size = string->length();" \
    -DCXXV_STORAGE_KIND=STRING_BUFFER --unwind 2 --memory-leak-check
  # NULL_BUFFER: a live registered key not traced: the node keeps the old
  # address of an object the collector moved.
  spawn cpp_violation gc-external-finalizer-null_buffer-untraced "$abi" "$GC1_BITS" gc_external_finalizer heap_roots.cc \
    "trace only live active keys and release owned dead or dying buffers exactly once" \
    "  if (oracle->is_alive(key_)) {
    cb->do_root(reinterpret_cast<Object**>(&key_));
    return false;  // Don't unlink me.
  }
  free_external_memory();" "  if (oracle->is_alive(key_)) {
    return false;  // Don't unlink me.
  }
  free_external_memory();" \
    -DCXXV_STORAGE_KIND=NULL_BUFFER --unwind 2 --memory-leak-check
  # MAPPED: the mapped-file case not excluded: the finalizer frees (and
  # refunds) memory the byte array never owned.
  spawn cpp_violation gc-external-finalizer-mapped-freed "$abi" "$GC1_BITS" gc_external_finalizer heap_roots.cc \
    "release the owned buffer exactly once" \
    "    if (byte_array->external_tag() == MappedFileTag) return;  // TODO(erik): release mapped file, so flash storage can be reclaimed.
    ASSERT(byte_array->has_external_address());
    ByteArray::Bytes bytes(byte_array);
    memory = bytes.address();" "    ASSERT(byte_array->has_external_address());
    ByteArray::Bytes bytes(byte_array);
    memory = bytes.address();" \
    -DCXXV_STORAGE_KIND=MAPPED --unwind 2 --memory-leak-check
done

# --- gc-chunk-insert (../harness/gc_chunk_insert.cc) ---
for abi in LP64 ILP32 ILP32-4k; do
  gc1_conf "$abi"
  # A new chunk of an existing size placed before every chunk of that size
  # instead of in address order.
  spawn cpp_violation gc-chunk-insert-equal-size-first "$abi" "$GC1_BITS" gc_chunk_insert third_party/dartino/object_memory_copying.cc \
    "chunks are ordered by size and then address" \
    "if (it->size() > chunk->size()) return true;" "if (it->size() >= chunk->size()) return true;" \
    --unwind 4 "${GC1_FLAGS[@]}"
done

# --- gc-chunk-lifecycle (../harness/gc_chunk_lifecycle.cc, prepared include) ---
for abi in LP64 ILP32; do
  gc1_conf "$abi"
  # The pages of a chunk whose descriptor could not be allocated not
  # returned: the reservation leaks on the failure path.
  spawn gc1_chunk_mutant gc-chunk-lifecycle-descriptor-failure-leak "$abi" "$GC1_BITS" \
    "both failure paths balance pages and leave accounting intact" \
    "  if (!chunk) {
    OS::free_pages(memory, size);
    return null;" "  if (!chunk) {
    return null;"
  # The chunk's charge refunded only after its descriptor was deleted: the
  # pages are unclassified and released while still charged.
  spawn gc1_chunk_mutant gc-chunk-lifecycle-uncharge-late "$abi" "$GC1_BITS" \
    "uncharge before retiring the classification" \
    "  allocated_ -= chunk->size();
  delete chunk;" "  uword size = chunk->size();
  delete chunk;
  allocated_ -= size;"
done
# FreeRTOS only (the allocator's loop over blocks outside the metadata
# range): the early return of a refused allocation moved before the release
# of the rejected blocks, which then leak.
spawn gc1_chunk_mutant gc-chunk-lifecycle-freertos-rejected-leak ILP32 32 \
  "both failure paths balance pages and leave accounting intact" \
  "  for (int i = 0; i < rejected; i++) OS::free_pages(unusable_pages[i], size);
#else
  void* memory = OS::allocate_pages(size);
#endif
  if (!memory) return null;" "  if (!memory) return null;
  for (int i = 0; i < rejected; i++) OS::free_pages(unusable_pages[i], size);
#else
  void* memory = OS::allocate_pages(size);
  if (!memory) return null;
#endif" \
  -DTOIT_FREERTOS --unwind 3

# --- gc-heap-reservation (../harness/gc_heap_reservation.cc; hosts only) ---
for abi in LP64 ILP32; do
  gc1_conf "$abi"
  # The reservation not returned when the page bitmap cannot be allocated.
  spawn cpp_violation gc-heap-reservation-bitmap-failure-leak "$abi" "$GC1_BITS" gc_heap_reservation os.cc \
    "allocation failure leaves no owned reservation" \
    "      ungrab_virtual_memory(reservation, reservation_size);
" ""
  # The reservation without the page of slack for aligning its start: the
  # aligned heap extends past the reserved range.
  spawn cpp_violation gc-heap-reservation-no-slack "$abi" "$GC1_BITS" gc_heap_reservation os.cc \
    "reserve the heap with room for alignment before requesting the bitmap" \
    "uword reservation_size = max_heap + TOIT_PAGE_SIZE;" "uword reservation_size = max_heap;"
done

# --- gc-host-pages (../harness/gc_host_pages.cc; hosts only) ---
for abi in LP64 ILP32; do
  gc1_conf "$abi"
  # The free run claimed before its commit succeeded: a refused commit
  # leaves the pages marked used forever.
  spawn cpp_violation gc-host-pages-claim-before-commit "$abi" "$GC1_BITS" gc_host_pages os.cc \
    "commit failure leaves the original free run available" \
    "  if (!OS::use_virtual_memory(address, size)) return null;
  claim_page_run(toit_heap_bits, page, pages);" "  claim_page_run(toit_heap_bits, page, pages);
  if (!OS::use_virtual_memory(address, size)) return null;" \
    --unwind 65
  # The pages decommitted before their bits are released.
  spawn cpp_violation gc-host-pages-decommit-first "$abi" "$GC1_BITS" gc_host_pages os.cc \
    "reclassify the retired pages and release their bits before decommit" \
    "  release_page_run(toit_heap_bits, page, pages);
  unuse_virtual_memory(address, size);" "  unuse_virtual_memory(address, size);
  release_page_run(toit_heap_bits, page, pages);" \
    --unwind 65
  # The hosts' Chunk constructor checking the start alone (as before branch
  # proofs/review-mainline; in_metadata_range's end bound is inclusive): a
  # run that ends past the metadata range is admitted.
  spawn cpp_violation gc-host-pages-start-only "$abi" "$GC1_BITS" gc_host_pages third_party/dartino/object_memory.cc \
    "a run that leaves the metadata range is refused" \
    "  if (!GcMetadata::contains_chunk(reinterpret_cast<void*>(start), size)) {" \
    "  if (!GcMetadata::in_metadata_range(start)) {" \
    --unwind 65
done

# --- gc-mark-all, gc-mark-all-aligned (../harness/gc_mark_all.cc) ---
for abi in LP64 ILP32 ILP32-4k; do
  gc1_conf "$abi"
  # The unaligned fast path's page-end test off by one: a word-sized write
  # whose last byte is the final mark byte of the granule is taken as safe
  # (the heap's own guard against writing the next page's marks).
  spawn cpp_violation gc-mark-all-granule-end "$abi" "$GC1_BITS" gc_mark_all third_party/dartino/gc_metadata.h \
    "select the fitting fast write or the verified range marker" \
    "byte_offset + WORD_SIZE >= granule" "byte_offset + WORD_SIZE > granule" \
    "${GC1_FLAGS[@]}"
  # The range marker handed the object's size in words instead of bytes.
  spawn cpp_violation gc-mark-all-words-not-bytes "$abi" "$GC1_BITS" gc_mark_all third_party/dartino/gc_metadata.h \
    "forward the original object and full byte count once" \
    "      slow_mark(object, size);
    } else {
      uword mask = 1;" "      slow_mark(object, size_in_words);
    } else {
      uword mask = 1;" \
    "${GC1_FLAGS[@]}"
  # Aligned marking: an object whose marks end exactly at a mark word's
  # last bit sent to the range marker (the bound off by one).
  spawn cpp_violation gc-mark-all-aligned-word-end "$abi" "$GC1_BITS" gc_mark_all third_party/dartino/gc_metadata.h \
    "select the fitting fast write or the verified range marker" \
    "if (mask_shift + size_in_words > 32) {" "if (mask_shift + size_in_words >= 32) {" \
    -DCXXV_ALIGNED_MARK "${GC1_FLAGS[@]}"
done

# --- gc-mark-range (../harness/gc_mark_range.cc) ---
for abi in LP64 ILP32; do
  gc1_conf "$abi"
  # The cursor not advanced past the bulk-filled words: the final partial
  # mark word is written over the first full one.
  spawn cpp_violation gc-mark-range-cursor "$abi" "$GC1_BITS" gc_mark_range utils.h \
    "set or clear exactly the object's bit interval and preserve all other bits" \
    "      data += full_words;
" ""
done

# --- gc-mark-queue (../harness/gc_mark_queue.cc) ---
for abi in LP64 ILP32; do
  gc1_conf "$abi"
  # The overflowing card's bit taken from the byte-granular shift: the bit
  # of another card is flagged and overflow recovery skips this one.
  spawn cpp_violation gc-mark-queue-overflow-card "$abi" "$GC1_BITS" gc_mark_queue third_party/dartino/gc_metadata.cc \
    "flag exactly the overflowing card" \
    "(address >> CARD_SIZE_LOG_2) & 7" "(address >> CARD_SIZE_IN_BITS_LOG_2) & 7"
  # The second mark read one byte instead of one word after the object:
  # that is its own first mark, so no object is ever grey.
  spawn cpp_violation gc-mark-queue-grey-byte "$abi" "$GC1_BITS" gc_mark_queue third_party/dartino/gc_metadata.h \
    "read the second mark across the card boundary when required" \
    "reinterpret_cast<uword>(object) + sizeof(uword)));" "reinterpret_cast<uword>(object) + 1));"
done

# --- gc-current-task (../harness/gc_current_task.cc) ---
for abi in LP64 ILP32 ILP32-4k; do
  gc1_conf "$abi"
  # The task root visited through a copy: the heap keeps the task's old
  # address after the collector moved it.
  spawn cpp_violation gc-current-task-stale-copy "$abi" "$GC1_BITS" gc_current_task heap.cc \
    "reload the task selected by the process-root visitor" \
    "  callback->do_root(reinterpret_cast<Object**>(&task_));" "  Task* task = task_;
  callback->do_root(reinterpret_cast<Object**>(&task));" \
    --unwind 3 "${GC1_FLAGS[@]}"
done

# --- gc-collection-phases (../harness/gc_collection_phases.cc) ---
for abi in LP64 ILP32 ILP32-4k; do
  gc1_conf "$abi"
  # The mark bits cleared before the finalizers' slots are fixed: their
  # destinations are computed from cleared marks.
  spawn cpp_violation gc-collection-phases-clear-before-fix "$abi" "$GC1_BITS" gc_collection_phases third_party/dartino/two_space_heap.cc \
    "finish pointer updates before releasing mark data" \
    "  process_heap_->iterate_finalization_roots(&fix);

  semi_space->clear_mark_bits();
  old_space()->clear_mark_bits();
" "  semi_space->clear_mark_bits();
  old_space()->clear_mark_bits();
  process_heap_->iterate_finalization_roots(&fix);
" \
    --unwind 10 "${GC1_FLAGS[@]}"
  # Compaction also when it regains nothing.
  spawn cpp_violation gc-collection-phases-compact-nothing "$abi" "$GC1_BITS" gc_collection_phases third_party/dartino/two_space_heap.cc \
    "return the selected collection mode" \
    "bool compact = force_compact || regained_by_compacting > 0;" "bool compact = force_compact || regained_by_compacting >= 0;" \
    --unwind 10 "${GC1_FLAGS[@]}"
done

# --- gc-compacted-chunk-tails (../harness/gc_compacted_chunk_tails.cc) ---
for abi in LP64 ILP32 ILP32-4k; do
  gc1_conf "$abi"
  # The cutoff rounded down: the tables of the card holding the last live
  # object are reset.
  spawn cpp_violation gc-compacted-chunk-tails-cutoff-down "$abi" "$GC1_BITS" gc_compacted_chunk_tails third_party/dartino/object_memory_mark_sweep.cc \
    "retain the final live card and reset from the next boundary" \
    "top = Utils::round_up(top, GcMetadata::CARD_SIZE);" "top = Utils::round_down(top, GcMetadata::CARD_SIZE);" \
    --unwind 3 "${GC1_FLAGS[@]}"
  # The free region extended over the chunk-end sentinel.
  spawn cpp_violation gc-compacted-chunk-tails-over-sentinel "$abi" "$GC1_BITS" gc_compacted_chunk_tails third_party/dartino/object_memory_mark_sweep.cc \
    "give the free list exactly the unused payload excluding the sentinel" \
    "    uword end = chunk->usable_end();" "    uword end = chunk->end();" \
    --unwind 3 "${GC1_FLAGS[@]}"
done

# --- gc-compaction-destinations (../harness/gc_compaction_destinations.cc) ---
for abi in LP64 ILP32 ILP32-4k; do
  gc1_conf "$abi"
  # The last destination's live end not published.
  spawn cpp_violation gc-compaction-destinations-final-top "$abi" "$GC1_BITS" gc_compaction_destinations third_party/dartino/object_memory_mark_sweep.cc \
    "publish the exact aligned live end of every destination before tail cleanup" \
    "  dest.chunk()->set_compaction_top(dest.address);
" "" \
    --unwind 3 "${GC1_FLAGS[@]}"
  # An empty source counted as reclaimable only by compacting.
  spawn cpp_violation gc-compaction-destinations-empty-sign "$abi" "$GC1_BITS" gc_compaction_destinations third_party/dartino/object_memory_mark_sweep.cc \
    "subtract independently releasable empty sources from unused destination bytes" \
    "memory_that_can_only_be_reclaimed_by_compacting -= chunk->size();" "memory_that_can_only_be_reclaimed_by_compacting += chunk->size();" \
    --unwind 3 "${GC1_FLAGS[@]}"
done

# --- gc-compaction-live-visit, gc-compaction-visit-switch
# (../harness/gc_compaction_live_visit.cc) ---
for abi in LP64 ILP32 ILP32-4k; do
  gc1_conf "$abi"
  # The live bytes counted before the moved object's pointers are fixed.
  spawn cpp_violation gc-compaction-live-visit-used-early "$abi" "$GC1_BITS" gc_compaction_live_visit third_party/dartino/object_memory_mark_sweep.cc \
    "fix the destination before advancing the visitor" \
    "  HeapObject::from_address(dest_.address)->roots_do(program_, fix_pointers_visitor_);
  used_ += size;" "  used_ += size;
  HeapObject::from_address(dest_.address)->roots_do(program_, fix_pointers_visitor_);" \
    --unwind 4 "${GC1_FLAGS[@]}"
  # The source's dirty card marked again instead of the destination's: the
  # moved object's pointers to new space are no longer remembered.
  spawn cpp_violation gc-compaction-live-visit-source-card "$abi" "$GC1_BITS" gc_compaction_live_visit third_party/dartino/object_memory_mark_sweep.cc \
    "publish the destination start and propagate the source dirty card before fixing roots" \
    "remembered_set_for(dest_.address) =" "remembered_set_for(object) =" \
    --unwind 4 "${GC1_FLAGS[@]}"
  spawn cpp_violation gc-compaction-visit-switch-source-card "$abi" "$GC1_BITS" gc_compaction_live_visit third_party/dartino/object_memory_mark_sweep.cc \
    "publish the destination start and propagate the source dirty card before fixing roots" \
    "remembered_set_for(dest_.address) =" "remembered_set_for(object) =" \
    -DCXXV_SWITCH --unwind 4 "${GC1_FLAGS[@]}"
done

# --- gc-compaction-sentinel (../harness/gc_compaction_sentinel.cc) ---
for abi in LP64 ILP32 ILP32-4k; do
  gc1_conf "$abi"
  # The sentinel's mark stored over the final mark word instead of added to
  # it: the live marks of the chunk's last card are lost before compaction.
  spawn cpp_violation gc-compaction-sentinel-overwrite "$abi" "$GC1_BITS" gc_compaction_sentinel third_party/dartino/mark_sweep.h \
    "preserve all existing marks and set the final sentinel word live for scanning" \
    "*last_bits |= 1u << 31;" "*last_bits = 1u << 31;" \
    "${GC1_FLAGS[@]}"
done

# --- gc-compaction-dead-visit (../harness/gc_compaction_dead_visit.cc) ---
for abi in LP64 ILP32; do
  gc1_conf "$abi"
  # The distance to the next live word returned in words instead of bytes.
  spawn cpp_violation gc-compaction-dead-visit-words "$abi" "$GC1_BITS" gc_compaction_dead_visit third_party/dartino/object_memory_mark_sweep.cc \
    "skip exactly to the first following live word or sentinel" \
    "return Utils::ctz(bits) << WORD_SIZE_LOG_2;" "return Utils::ctz(bits);" \
    --unwind 5
done

# --- gc-compaction-object-ends (../harness/gc_compaction_object_ends.cc) ---
for abi in LP64 ILP32; do
  gc1_conf "$abi"
  # The source end reported as the moved object's start instead of its end.
  spawn cpp_violation gc-compaction-object-ends-source-start "$abi" "$GC1_BITS" gc_compaction_object_ends third_party/dartino/gc_metadata.cc \
    "update the optional source end exactly when a live header was found" \
    "if (src_end_return != null) *src_end_return = object_address + size;" "if (src_end_return != null) *src_end_return = object_address;" \
    --unwind 3
done

# --- gc-compaction-scan (../harness/gc_compaction_scan.cc, prepared include) ---
for abi in LP64 ILP32; do
  gc1_conf "$abi"
  # The destination advanced by one byte per live word.
  spawn gc1_prepared gc1_scan_inc gc-compaction-scan-bytes "$abi" "$GC1_BITS" gc_compaction_scan third_party/dartino/gc_metadata.cc \
    "publish the exclusive cumulative destination and add one word per live bit" \
    "dest.address += Utils::popcount(*mark_bits) << WORD_SHIFT;" "dest.address += Utils::popcount(*mark_bits);" \
    --unwind 33
  # The cumulative entry published after the line's live words were added
  # (inclusive instead of exclusive).
  spawn gc1_prepared gc1_scan_inc gc-compaction-scan-inclusive "$abi" "$GC1_BITS" gc_compaction_scan third_party/dartino/gc_metadata.cc \
    "publish the exclusive cumulative destination and add one word per live bit" \
    "      *dest_table = dest.address;
      dest.address += Utils::popcount(*mark_bits) << WORD_SHIFT;" "      dest.address += Utils::popcount(*mark_bits) << WORD_SHIFT;
      *dest_table = dest.address;" \
    --unwind 33
done

# --- gc-compaction-switch (../harness/gc_compaction_switch.cc, prepared includes) ---
for abi in LP64 ILP32 ILP32-4k; do
  gc1_conf "$abi"
  # The bias of an unplaced object tail not carried to the next chunk.
  spawn gc1_prepared gc1_switch_inc gc-compaction-switch-tail-dropped "$abi" "$GC1_BITS" gc_compaction_switch third_party/dartino/gc_metadata.cc \
    "carry exactly the uncounted tail to the successor" \
    "        dest.address -= bias;
" "" \
    "${GC1_FLAGS[@]}"
  # The overhang computed with its operands swapped.
  spawn gc1_prepared gc1_switch_inc gc-compaction-switch-overhang-sign "$abi" "$GC1_BITS" gc_compaction_switch third_party/dartino/gc_metadata.cc \
    "subtract only the live suffix extending past the resumed source line" \
    "        end_of_last_source_object_moved - end_of_last_src_line_that_fits;" "        end_of_last_src_line_that_fits - end_of_last_source_object_moved;" \
    "${GC1_FLAGS[@]}"
done

# --- gc-internal-ram-range (../harness/gc_internal_ram_range.cc; ILP32 only) ---
# A heap of exactly 256 KB kept in the small metadata tier.
spawn cpp_violation gc-internal-ram-range-tier-bound ILP32 32 gc_internal_ram_range third_party/dartino/gc_metadata.cc \
  "retain the medium metadata tier" \
  "size < small_heap + malloc_prefix ?" "size <= small_heap + malloc_prefix ?"

# --- gc-compaction-card-rank (../harness/gc_compaction_card_rank.cc) ---
for abi in LP64 ILP32; do
  gc1_conf "$abi"
  # The rank of the preceding live words added in words instead of bytes.
  spawn cpp_violation gc-compaction-card-rank-words "$abi" "$GC1_BITS" gc_compaction_card_rank third_party/dartino/gc_metadata.h \
    "advance the destination by one word exactly when the preceding word is live" \
    "return base + (Utils::popcount(bits) << WORD_SHIFT);" "return base + Utils::popcount(bits);"
done

# --- gc-compaction-last-fit (../harness/gc_compaction_last_fit.cc, prepared include) ---
for abi in LP64 ILP32; do
  gc1_conf "$abi"
  # An object that exactly fills the destination taken as not fitting.
  spawn gc1_prepared gc1_last_fit_inc gc-compaction-last-fit-exact "$abi" "$GC1_BITS" gc_compaction_last_fit third_party/dartino/gc_metadata.cc \
    "return the card preceding the first overflowing live object or the card containing the sentinel" \
    "(dest + object->size(program) <= dest_limit || !is_marked(object))" "(dest + object->size(program) < dest_limit || !is_marked(object))" \
    --reserve-first-page --unwind 5
done

# --- gc-compaction-fix-roots (../harness/gc_compaction_fix_roots.cc) ---
for abi in LP64 ILP32 ILP32-4k; do
  gc1_conf "$abi"
  # The relocated root stored as a raw address, without the heap-object tag.
  spawn cpp_violation gc-compaction-fix-roots-untagged "$abi" "$GC1_BITS" gc_compaction_fix_roots third_party/dartino/object_memory_mark_sweep.cc \
    "relocate each selected old alias and preserve all other slots" \
    "*current = HeapObject::from_address(destination);" "*current = reinterpret_cast<Object*>(destination);" \
    --unwind 33 "${GC1_FLAGS[@]}"
done

# --- gc-compaction-overhang (../harness/gc_compaction_overhang.cc) ---
# ILP32 only: the LP64 job is known to give no verdict. The overhang of the
# object crossing into the resumed source line not subtracted: the second
# object's destination is off by that overhang.
# 185 s, CPU 208 s, 2.47 / 3.16 GB.
slow gc-compaction-overhang-not-subtracted/ILP32 5 1800
spawn cpp_violation gc-compaction-overhang-not-subtracted ILP32 32 gc_compaction_overhang third_party/dartino/gc_metadata.cc \
  "place the second object in the final destination exactly once" \
  "      dest.address -= overhang;" "" \
  "${overhang_limits[@]}"
