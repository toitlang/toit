# Copyright (C) 2026 Toit contributors.
#
# The mutants of the collector glue's model-checker families (sourced by
# run.sh at the end of its first phase; every helper of run.sh is defined):
# the metadata tables and their accessors (gc-metadata-*, gc-page-type,
# gc-remembered-card, gc-stack-barrier, gc-overflow-*), the spare page and
# the semispace handoff (gc-spare-*, gc-scavenge-start, -phases, -alias,
# -graph), the roots (gc-process-roots, gc-root-iterator, gc-object-roots,
# gc-object-size, gc-stack-shrink), old-space promotion and sweeping
# (gc-promotion-capacity, gc-promoted-track, gc-sweep-free-region; the
# gc-sweep-chunk mutants are in run.sh) and the hosts' page layer
# (gc-page-fragmentation, -protection, -reservation, -update).
# Each mutant is a cpp_violation (or a wrapper of one): a minimal defect of
# src/ that must violate exactly the named property; its options are the
# family job's own (run.sh --list), the variant's flags included.

# gc2_mutant NAME CONFIGS HARNESS FILE PROPERTY FROM TO [OPTIONS...]: the
# mutant NAME in each configuration of CONFIGS (LP64, ILP32, ILP32-4k: the
# latter with the devices' 4 KB pages appended, as cpp_equivalence does for
# a device_pages family).
gc2_mutant() {
  local name="$1" configs="$2" config
  shift 2
  for config in $configs; do
    case "$config" in
      LP64) spawn cpp_violation "$name" LP64 64 "$@" ;;
      ILP32) spawn cpp_violation "$name" ILP32 32 "$@" ;;
      ILP32-4k) spawn cpp_violation "$name" ILP32-4k 32 "$@" -DTOIT_HOST_SMALL_PAGES ;;
    esac
  done
}

# --- gc-metadata-access (../harness/gc_metadata_access.cc) ---
# The overflow byte indexed with the card shift instead of the card-group
# shift (one bit per card, eight cards per byte): the accessor selects the
# byte of a card eight times too far.
gc2_mutant gc-metadata-access-overflow-shift "LP64 ILP32 ILP32-4k" gc_metadata_access third_party/dartino/gc_metadata.h \
  "index the overflow byte for the card" \
  "return reinterpret_cast<uint8*>((address >> CARD_SIZE_IN_BITS_LOG_2) +" \
  "return reinterpret_cast<uint8*>((address >> CARD_SIZE_LOG_2) +"

# --- gc-page-type (../harness/gc_page_type.cc) ---
# The tagged lookup shifts its halved (munged) offset by the full page shift:
# an object reads the type byte of a page at half its index.
gc2_mutant gc-page-type-munged-shift "LP64 ILP32 ILP32-4k" gc_page_type third_party/dartino/gc_metadata.h \
  "arbitrary object word selects the expected page type" \
  "singleton_.page_type_bytes_[offset >> (TOIT_PAGE_SIZE_LOG2 - 1)]);" \
  "singleton_.page_type_bytes_[offset >> TOIT_PAGE_SIZE_LOG2]);"

# --- gc-process-roots (../harness/gc_process_roots.cc) ---
# The current task's root slot skipped: the first range visited is the
# globals, not the task field.
gc2_mutant gc-process-roots-no-task "LP64 ILP32 ILP32-4k" gc_process_roots heap.cc \
  "visit the actual storage in registration order" \
  "  callback->do_root(reinterpret_cast<Object**>(&task_));
" "" \
  --unwind 3

# --- gc-promotion-capacity (../harness/gc_promotion_capacity.cc) ---
# An off-by-one in the admission bound: a request that exactly fills the
# pages under the expansion limit is rejected.
gc2_mutant gc-promotion-capacity-exact-fit "LP64 ILP32 ILP32-4k" gc_promotion_capacity third_party/dartino/object_memory_mark_sweep.cc \
  "accept exactly the requests that fit in whole pages under the expansion limit" \
  "if (capacity < overhead || size > capacity - overhead) return 0;" \
  "if (capacity < overhead || size >= capacity - overhead) return 0;"
# The chunk sized for the payload and the sentinel only: the promotion
# header the installer writes when tracking is admitted but not provided.
gc2_mutant gc-promotion-capacity-no-header "LP64 ILP32 ILP32-4k" gc_promotion_capacity third_party/dartino/object_memory_mark_sweep.cc \
  "return the requested page count with space for the installed header and sentinel" \
  "return Utils::round_up(Utils::max(size + overhead, preferred_pages), TOIT_PAGE_SIZE);" \
  "return Utils::round_up(Utils::max(size + WORD_SIZE, preferred_pages), TOIT_PAGE_SIZE);"

# --- gc-scavenge-phases (../harness/gc_scavenge_phases.cc) ---
# No drain after the VM finalizers: tracking ends while the work they
# revealed is still unscanned.
gc2_mutant gc-scavenge-phases-no-final-drain "LP64 ILP32 ILP32-4k" gc_scavenge_phases third_party/dartino/two_space_heap.cc \
  "end tracking after the last empty scan of both spaces" \
  "  visitor->complete_scavenge();

  old_space()->end_scavenge();" "  old_space()->end_scavenge();" \
  --unwind 4

# --- gc-scavenge-start (../harness/gc_scavenge_start.cc) ---
# The object-start table of a new chunk initialized one card short (an
# exclusive bound counted as inclusive).
gc2_mutant gc-scavenge-start-starts-short "LP64 ILP32 ILP32-4k" gc_scavenge_start third_party/dartino/gc_metadata.h \
  "initialize destination object starts" \
  "uword cards = (end >> CARD_SIZE_LOG_2) - (start >> CARD_SIZE_LOG_2);" \
  "uword cards = (end >> CARD_SIZE_LOG_2) - (start >> CARD_SIZE_LOG_2) - 1;" \
  --unwind 2

# --- gc-spare-exchange (../harness/gc_spare_exchange.cc) ---
# A descriptor removed from its space without the owner update that
# reclassifies its pages: the outgoing semispace page keeps its new-space type.
gc2_mutant gc-spare-exchange-no-retype "LP64 ILP32 ILP32-4k" gc_spare_exchange third_party/dartino/object_memory.h \
  "classify the outgoing page exactly once" \
  "if (chunk) chunk->set_owner(nullptr);" "if (chunk) chunk->owner_ = nullptr;" \
  --unwind 3
# An off-by-one in the half-page survivor threshold: exactly half a page of
# survivors still resets the promotion water mark.
gc2_mutant gc-spare-exchange-half-page "LP64 ILP32 ILP32-4k" gc_spare_exchange third_party/dartino/two_space_heap.cc \
  "retain the survivor promotion threshold" \
  "to.used() >= TOIT_PAGE_SIZE / 2;" "to.used() > TOIT_PAGE_SIZE / 2;" \
  --unwind 3

# --- gc-spare-lifecycle (../harness/gc_spare_lifecycle.cc) ---
# Teardown releases the metadata before the spare page whose destruction
# still updates it.
gc2_mutant gc-spare-lifecycle-metadata-first "LP64 ILP32 ILP32-4k" gc_spare_lifecycle third_party/dartino/object_memory.cc \
  "retire the spare and mutex before releasing metadata" \
  "  free_chunk(spare_chunk_);
  spare_chunk_ = null;
  // Chunk destruction still updates the page metadata.
  GcMetadata::tear_down();
" "  GcMetadata::tear_down();
  free_chunk(spare_chunk_);
  spare_chunk_ = null;
" \
  --memory-leak-check

# --- gc-metadata-commit (../harness/gc_metadata_commit.cc) ---
# The mark-bit commit without the one-bit lookahead into the next page that
# the grey test of a one-word object reads (hosts only: the devices commit
# nothing lazily).
gc2_mutant gc-metadata-commit-no-lookahead "LP64 ILP32 ILP32-4k" gc_metadata_commit third_party/dartino/gc_metadata.h \
  "cover the required metadata with only the permitted huge-page padding" \
  "    mark_size++;
" ""

# --- gc-metadata-layout, -ec618, -esp32 (../harness/gc_metadata_layout.cc) ---
# (gc-metadata-layout/LP64 is a known no-verdict job: no mutant.)
# The overflow table's bias computed with the card shift instead of the
# card-group shift: the native accessor misses the committed overflow bytes.
gc2_mutant gc-metadata-layout-overflow-bias "ILP32" gc_metadata_layout third_party/dartino/gc_metadata.cc \
  "install each table at the bias used by the native accessors" \
  "shifted = lowest >> CARD_SIZE_IN_BITS_LOG_2;" "shifted = lowest >> CARD_SIZE_LOG_2;"
# On the EC618 (TOIT_FREERTOS, no lazy commits): a chunk's pages returned
# to the page provider before they are unclassified in the page-type table.
slow gc-metadata-layout-ec618-release-first/ILP32 3 1800   # 439 s, CPU 494 s, 0.48 / 1.07 GB
spawn cpp_violation gc-metadata-layout-ec618-release-first ILP32 32 gc_metadata_layout third_party/dartino/object_memory.cc \
  "unclassify the chunk in the published mapping before returning its reservation" \
  "  GcMetadata::mark_pages_for_chunk(this, UNKNOWN_SPACE_PAGE);
  OS::free_pages(reinterpret_cast<void*>(start_), size());
" "  OS::free_pages(reinterpret_cast<void*>(start_), size());
  GcMetadata::mark_pages_for_chunk(this, UNKNOWN_SPACE_PAGE);
" \
  --multi-property -DTOIT_FREERTOS
# On the ESP32 (internal RAM only): an off-by-one in the medium-heap bound
# of the malloc prefix. A 256 KB heap keeps 148 KB instead of 200 KB, so
# the metadata does not cover the heap pages the allocator uses.
slow gc-metadata-layout-esp32-prefix-bound/ILP32 3 1800   # 243 s, CPU 275 s, 0.49 / 1.08 GB
spawn cpp_violation gc-metadata-layout-esp32-prefix-bound ILP32 32 gc_metadata_layout third_party/dartino/gc_metadata.cc \
  "cover the enclosing heap pages" \
  "uword retained = size < small_heap + malloc_prefix ? small_heap : medium_heap;" \
  "uword retained = size <= small_heap + malloc_prefix ? small_heap : medium_heap;" \
  --multi-property -DTOIT_FREERTOS -DCXXV_ESP32

# --- gc-object-roots (../harness/gc_object_roots.cc) ---
# An array's last element slot skipped.
gc2_mutant gc-object-roots-array-short "LP64 ILP32" gc_object_roots objects.cc \
  "deliver the whole field slice, including empty slices, without header words" \
  "cb->do_roots(_root_at(_offset_from(0)), length());" "cb->do_roots(_root_at(_offset_from(0)), length() - 1);" \
  --unwind 2
# The skip query reordered before the finalizer test: the visitor is asked
# about instances without an active finalizer.
gc2_mutant gc-object-roots-query-order "LP64 ILP32" gc_object_roots objects.cc \
  "only finalizable instances and tasks query the visitor" \
  "if (has_active_finalizer() && cb->skip_marking(this)) return;" \
  "if (cb->skip_marking(this) && has_active_finalizer()) return;" \
  --unwind 2

# --- gc-object-size (../harness/gc_object_size.cc) ---
# A string's size without its terminating byte: a string whose length is a
# multiple of the word size is measured one word short.
gc2_mutant gc-object-size-string-terminator "LP64 ILP32" gc_object_size objects.h \
  "native size returns the exact positive word-aligned extent of each valid representation" \
  "return _align(_offset_from(length+1));" "return _align(_offset_from(length));" \
  --unwind 2

# --- gc-overflow-byte (../harness/gc_overflow_byte.cc) ---
# The card's overflow bit cleared after tracing it instead of before: work
# the trace raises again on the same card is lost.
gc2_mutant gc-overflow-byte-clear-late "LP64 ILP32" gc_overflow_byte third_party/dartino/object_memory.cc \
  "clear the selected bit before tracing the card" \
  "    *bits &= ~mask;
    scan(first_card + i * GcMetadata::CARD_SIZE);
" "    scan(first_card + i * GcMetadata::CARD_SIZE);
    *bits &= ~mask;
" \
  --unwind 9

# --- gc-overflow-registration (../harness/gc_overflow_registration.cc) ---
# A card without a recorded start resumes at the card's first byte (inside
# whatever object reaches into the card) instead of at the deferred object.
# (Keeping the later of two registrations instead also loses the earlier
# discovery, so ESBMC may report either assertion: not a placement for one.)
gc2_mutant gc-overflow-registration-card-start "LP64 ILP32" gc_overflow_registration third_party/dartino/overflow_registration.h \
  "resume at the earliest registered start, including earlier work" \
  "if (*start == empty || offset < *start) *start = offset;" \
  "if (*start == empty) *start = offset & ~(GcMetadata::CARD_SIZE - 1); else if (offset < *start) *start = offset;" \
  --unwind 9

# --- gc-page-fragmentation (../harness/gc_page_fragmentation.cc; hosts only) ---
# The first-fit scan stops one position early: a run at the top of a bitmap
# word is never found.
gc2_mutant gc-page-fragmentation-scan-short "LP64 ILP32" gc_page_fragmentation os.cc \
  "never skip an earlier fitting run" \
  "for (unsigned j = 0; j <= 64 - pages; j++) {" "for (unsigned j = 0; j < 64 - pages; j++) {" \
  --unwind 65
# The pages claimed in the bitmap before the commit that may fail.
gc2_mutant gc-page-fragmentation-claim-first "LP64 ILP32" gc_page_fragmentation os.cc \
  "commit the complete request before publishing its bits" \
  "  if (!OS::use_virtual_memory(address, size)) return null;
  claim_page_run(toit_heap_bits, page, pages);
" "  claim_page_run(toit_heap_bits, page, pages);
  if (!OS::use_virtual_memory(address, size)) return null;
" \
  --unwind 65

# --- gc-page-protection (../harness/gc_page_protection.cc; hosts only) ---
# An out-of-memory commit treated as fatal instead of a recoverable failure.
gc2_mutant gc-page-protection-enomem-fatal "LP64 ILP32" gc_page_protection os_posix.cc \
  "terminate on the specified syscall errors" \
  "  if (errno == ENOMEM) return false;
" ""
# Released pages left readable.
gc2_mutant gc-page-protection-release-readable "LP64 ILP32" gc_page_protection os_posix.cc \
  "request the correct protection" \
  "PROT_NONE) == 0) return;" "PROT_READ) == 0) return;"

# --- gc-page-reservation (../harness/gc_page_reservation.cc; hosts only) ---
# A reservation the OS granted at address zero is not released.
gc2_mutant gc-page-reservation-keep-zero "LP64 ILP32" gc_page_reservation os_posix.cc \
  "release an unusable zero-address mapping" \
  "  if (result == null) ungrab_virtual_memory(result, pages.size);
" ""

# --- gc-page-update (../harness/gc_page_update.cc; hosts only) ---
# Pages released and decommitted without the resource lock.
gc2_mutant gc-page-update-free-unlocked "LP64 ILP32" gc_page_update os.cc \
  "decommit only the released grant under the lock" \
  "void OS::free_pages(void* address, uword size) {
  Locker locker(OS::resource_mutex());
" "void OS::free_pages(void* address, uword size) {
"

# --- gc-promoted-track (../harness/gc_promoted_track.cc) ---
# The promotion header's card not dirtied: the remembered-set scan may skip
# the track and scan its not yet traversable payload.
gc2_mutant gc-promoted-track-clean-card "LP64 ILP32" gc_promoted_track third_party/dartino/object_memory_mark_sweep.cc \
  "record the track start and dirty its card only" \
  "  GcMetadata::insert_into_remembered_set(location);

  self->_set_header" "  self->_set_header" \
  --unwind 4
# The retired header words tagged as free-list regions instead of single
# free words: the heap walker reads a region size that is not there. (A
# filler written one word past the header instead fails the family's loop
# bound, --unwind 4, before any assertion: not a placement for one.)
gc2_mutant gc-promoted-track-zap-tag "LP64 ILP32" gc_promoted_track objects.cc \
  "replace each retired header word with an iterable filler" \
  "void PromotedTrack::zap() {
  uword header = SINGLE_FREE_WORD_CLASS_ID;
  header = (header << CLASS_ID_OFFSET) | SINGLE_FREE_WORD_TAG;" \
  "void PromotedTrack::zap() {
  uword header = SINGLE_FREE_WORD_CLASS_ID;
  header = (header << CLASS_ID_OFFSET) | FREE_LIST_REGION_TAG;" \
  --unwind 4

# --- gc-root-iterator (../harness/gc_root_iterator.cc) ---
# An insertion that does not update the old head's back link.
gc2_mutant gc-root-iterator-no-back-link "LP64 ILP32" gc_root_iterator linked.h \
  "registration inserts at the head" \
  "    old_next->prev_ = entry;
" ""

# --- gc-stack-barrier (../harness/gc_stack_barrier.cc) ---
# The barrier stores the clean-card value instead of the dirty one: the
# remembered-set mark is dropped. (The card index rounded up instead of down
# also wraps for a stack in the last card of the address space and writes
# outside the table: ESBMC reports the dereference first.)
gc2_mutant gc-stack-barrier-clean-value "LP64 ILP32" gc_stack_barrier third_party/dartino/gc_metadata.h \
  "the tagged stack dirties the card containing its untagged header" \
  "*reinterpret_cast<uint8*>(mark_byte) = NEW_SPACE_POINTERS;" \
  "*reinterpret_cast<uint8*>(mark_byte) = NO_NEW_SPACE_POINTERS;"

# --- gc-sweep-free-region (../harness/gc_sweep_free_region.cc) ---
# A free region at the chunk end that covers the sentinel word.
gc2_mutant gc-sweep-free-region-over-sentinel "LP64 ILP32" gc_sweep_free_region third_party/dartino/object_memory_mark_sweep.cc \
  "reserve exactly the final sentinel word" \
  "if (following_marks == 0) return {start, limit - WORD_SIZE, 0};" \
  "if (following_marks == 0) return {start, limit, 0};"

# --- gc-remembered-card (../harness/gc_remembered_card.cc) ---
# The reset of a chunk's remembered set stops one card before its end: a
# stale dirty card survives in the last card.
gc2_mutant gc-remembered-card-last-card "LP64 ILP32 ILP32-4k" gc_remembered_card third_party/dartino/gc_metadata.h \
  "clear exactly the unused card interval" \
  "uint8* to = remembered_set_for(end);" "uint8* to = remembered_set_for(end - CARD_SIZE);"

# --- gc-scavenge-alias (../harness/gc_scavenge_alias.cc) ---
# A slot updated through an existing forwarding pointer to a young copy
# without dirtying its card.
gc2_mutant gc-scavenge-alias-forwarded-clean "LP64" gc_scavenge_alias third_party/dartino/two_space_heap.cc \
  "an already forwarded alias dirties its own card exactly for a young destination" \
  "if (in_to_space(destination)) *record_ = GcMetadata::NEW_SPACE_POINTERS;
" "" \
  --unwind 25 --boolector
gc2_mutant gc-scavenge-alias-forwarded-clean "ILP32" gc_scavenge_alias third_party/dartino/two_space_heap.cc \
  "an already forwarded alias dirties its own card exactly for a young destination" \
  "if (in_to_space(destination)) *record_ = GcMetadata::NEW_SPACE_POINTERS;
" "" \
  --unwind 25
# An off-by-one at the water mark: an object starting exactly at it, which
# was allocated after the last scavenge, is promoted.
gc2_mutant gc-scavenge-alias-water-mark "LP64" gc_scavenge_alias third_party/dartino/two_space_heap.cc \
  "attempt promotion only once at the exact object size" \
  "if (old_object->_raw() < water_mark_) {" "if (old_object->_raw() <= water_mark_) {" \
  --unwind 25 --boolector
gc2_mutant gc-scavenge-alias-water-mark "ILP32" gc_scavenge_alias third_party/dartino/two_space_heap.cc \
  "attempt promotion only once at the exact object size" \
  "if (old_object->_raw() < water_mark_) {" "if (old_object->_raw() <= water_mark_) {" \
  --unwind 25

# --- gc-scavenge-graph (../harness/gc_scavenge_graph.cc) ---
# The copied chunk's scan pointer not advanced past the scanned objects.
gc2_mutant gc-scavenge-graph-scan-pointer "LP64 ILP32" gc_scavenge_graph third_party/dartino/object_memory_copying.cc \
  "allocate and scan exactly the reachable instances" \
  "  chunk->set_scavenge_pointer(current);
" "" \
  --unwind 3 --boolector

# --- gc-stack-shrink (../harness/gc_stack_shrink.cc) ---
# The live slice moved one slot short.
gc2_mutant gc-stack-shrink-slice-short "LP64 ILP32" gc_stack_shrink objects.cc \
  "move exactly the live slice" \
  "      word used = length() - top;" "      word used = length() - top - 1;" \
  --unwind 2

# --- gc-spare-selection (../harness/gc_spare_selection.cc; TOIT_FREERTOS) ---
# gc2_spare_selection_inc SRC INC: the job's object_memory.inc from SRC (the
# delete expression spelled out, as gc_chunk_with_destructor does).
gc2_spare_selection_inc() {
  mkdir -p "$2" || return 1
  awk '/^  delete chunk;$/ {print "  chunk->~Chunk();"; print "  ::operator delete(chunk);"; n++; next}
       {print}
       END {if (n != 1) exit 1}' "$1/third_party/dartino/object_memory.cc" > "$2/object_memory.inc"
}
# gc2_spare_selection_mutant NAME PROPERTY FROM TO: a mutant of
# object_memory.cc in gc-spare-selection's configuration.
gc2_spare_selection_mutant() {
  local inc="$ACXX_WORK/$1-ILP32"
  rm -rf "$inc"
  MUTANT_PREPARE="gc2_spare_selection_inc {SRC} $inc" cpp_violation "$1" ILP32 32 gc_spare_selection \
    third_party/dartino/object_memory.cc "$2" "$3" "$4" \
    "-I$inc" "-I$ACXX_WORK/mutant-src/$1-32/src/third_party/dartino" --memory-leak-check -DTOIT_FREERTOS --unwind 3
}
# The replacement spare chosen when it is higher, not lower.
spawn gc2_spare_selection_mutant gc-spare-selection-higher \
  "borrow the lower usable spare, keeping the original if allocation failed" \
  "    if (candidate->start() < chunk->start()) {" "    if (candidate->start() > chunk->start()) {"
