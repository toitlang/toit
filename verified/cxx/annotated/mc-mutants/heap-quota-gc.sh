# Copyright (C) 2026 Toit contributors.
#
# The default build's collection and the heap quota's counters (H-GC of
# docs/sandbox-guarantee.md, 1.2 "heap jobs"): ObjectHeap::gc with the real
# driver of src/third_party/dartino/two_space_heap.cc over the real chunk
# lists, its inner loops by the contracts the access check
# (counter-access-check.sh) and the step jobs give them; the harness
# ../harness/heap_quota_gc.cc (its header states the heap, the bounds, the
# properties and every stub's contract); the extraction, the jobs and the
# mutants in this one file (sourced by run.sh with the other areas).
# Families (the counts are constants, see the harness):
#   heap-quota-gc-old       collect_old_space alone (mark-sweep and
#                           compaction): 2 old chunks, 1 registration;
#   heap-quota-gc-old-grow  the same with 1 old chunk and a GROW step in the
#                           marking (a chunk installed during the collection,
#                           then swept or compacted);
#   heap-quota-gc-scavenge  ObjectHeap::gc: the scavenge (1 object, 1 root
#                           slot: promoted, or copied to the to-space when
#                           the promotion fails), the old-space collection
#                           by the contract heap-quota-gc-old proves (S11),
#                           the limits after; 1 old chunk, 1 registration
#                           (the hosts' spare page);
#   heap-quota-gc-freertos  the same with TOIT_FREERTOS, ILP32 (the devices'
#                           take_spare_chunk, which prefers a lower fresh page
#                           and frees the other; 4 KB pages).
# Each at LP64, ILP32 and ILP32-4k (the devices' pages) but the FreeRTOS one.
# The unwinding bound: the old space's longest list plus one; memcpy (a
# promotion's copy, byte by byte) to an object's size. Measured (ILP32,
# CPU alone, Bitwuzla, 2026-12-09): old 57 s, old-grow 203 s, scavenge
# 195 s (with two root slots, the second meeting the forwarded object: 898
# s, not a family); the old-grow, scavenge and FreeRTOS families are in the
# slow tier (model-check-jobs.sh).
# Each mutant is a minimal defect of the code under test that must violate
# exactly the named property (the harness checks NEW, PAGES, EXT, TYPE, INV
# in that order after the collection).

HEAP_QUOTA_GC_MEMCPY=(--unwindsetname __memcpy_impl:0:17)
HEAP_QUOTA_GC_OLD=(-DCXXV_GC_OLD -DCXXV_OBJECTS=0 -DCXXV_OLD_CHUNKS=2 -DCXXV_GROWS=0 -DCXXV_REGISTRATIONS=1 --unwind 3 "${HEAP_QUOTA_GC_MEMCPY[@]}")
HEAP_QUOTA_GC_OLD_GROW=(-DCXXV_GC_OLD -DCXXV_OBJECTS=0 -DCXXV_OLD_CHUNKS=1 -DCXXV_GROWS=1 -DCXXV_REGISTRATIONS=0 --unwind 3 "${HEAP_QUOTA_GC_MEMCPY[@]}")
HEAP_QUOTA_GC_SCAVENGE=(-DCXXV_GC_OLD_BY_CONTRACT -DCXXV_OBJECTS=1 -DCXXV_ROOTS=1 -DCXXV_OLD_CHUNKS=1 -DCXXV_GROWS=0 -DCXXV_REGISTRATIONS=1 --unwind 3 "${HEAP_QUOTA_GC_MEMCPY[@]}")
HEAP_QUOTA_GC_FREERTOS=(-DTOIT_FREERTOS "${HEAP_QUOTA_GC_SCAVENGE[@]}")

# extract_definitions FILE ERE COUNT: the definitions whose first line
# matches ERE, each from that line to the `}` that closes it at column 0
# (a constructor whose initializer list ends in `{}`, a one-line
# definition, a static's one-line declaration: that line), exactly COUNT.
extract_definitions() {
  EXTRACT_PATTERN="$2" awk -v want="$3" '
    BEGIN { pat = ENVIRON["EXTRACT_PATTERN"] }
    !active && $0 ~ pat {
      found++; print
      if ($0 ~ /[};]$/) next
      active = 1; next
    }
    active { print; if ($0 ~ /^}$/ || $0 ~ /\{\}$/) active = 0 }
    END { if (found != want || active) exit 1 }' "$1"
}

# heap_quota_gc_inc SRC INC: the functions under test, from SRC (src/ or a
# mutant's copy) into INC/heap_quota_gc.inc, each found exactly once.
heap_quota_gc_inc() {
  local src="$1" inc="$2" d="$1/third_party/dartino"
  mkdir -p "$inc" || return 1
  # The driver, all of two_space_heap.cc: its includes from src/, and the
  # old-space collection (collect_old_space to compact_heap) between
  # `#ifndef CXXV_GC_OLD_BY_CONTRACT` and `#endif` (the scavenge families
  # take it by the contract heap-quota-gc-old proves).
  awk '/^#include "\.\.\/\.\.\// { sub(/"\.\.\/\.\.\//, "\""); includes++ }
       /^#include "(two_space_heap|mark_sweep)\.h"/ { sub(/"/, "\"third_party/dartino/"); includes++ }
       /^GcType TwoSpaceHeap::collect_old_space\(bool force_compact\) \{$/ { print "#ifndef CXXV_GC_OLD_BY_CONTRACT"; guarded++; open = 1 }
       { print }
       open && /^void TwoSpaceHeap::compact_heap\(\) \{$/ { last = 1 }
       open && last && /^}$/ { print "#endif  // CXXV_GC_OLD_BY_CONTRACT"; open = 0 }
       END { if (includes != 7 || guarded != 1 || open) exit 1 }' "$d/two_space_heap.cc" > "$inc/two_space_heap.inc" || return 1
  {
    # (ESBMC drops the Chunk destructor at a delete expression: free_chunk's
    # `delete chunk` spelled out as its two operations, as
    # gc_chunk_with_destructor in run.sh does.)
    extract_definitions "$d/object_memory.cc" \
      '^(Space::~Space\(\) \{|void Space::free_all_chunks\(\) \{|uword Space::size\(\) const \{|Chunk\* ObjectMemory::take_spare_chunk\(Locker& locker\) \{|void ObjectMemory::free_chunk\(Chunk\* chunk\) \{|std::atomic<uword> ObjectMemory::allocated_;|Chunk\* ObjectMemory::spare_chunk_ = null;|Mutex\* ObjectMemory::spare_chunk_mutex_ = null;)' 8 |
      awk '/^  delete chunk;$/ { print "  chunk->~Chunk();"; print "  ::operator delete(chunk);"; n++; next }
           { print }
           END { if (n != 1) exit 1 }' &&
    extract_definitions "$d/object_memory_copying.cc" \
      '^(Space::Space\(|SemiSpace::SemiSpace\(|bool SemiSpace::is_flushed\(\) \{|void SemiSpace::update_base_and_limit\(|void SemiSpace::flush\(\) \{|void Space::append\(Chunk\* chunk\) \{|void SemiSpace::append\(Chunk\* chunk\) \{|uword SemiSpace::allocate\(uword size\) \{|uword SemiSpace::used\(\) const \{|bool SemiSpace::is_alive\(|bool SemiSpace::has_active_finalizer\()' 11 &&
    extract_definitions "$d/object_memory_mark_sweep.cc" \
      '^(OldSpace::OldSpace\(|OldSpace::~OldSpace\(\) \{\}|uword OldSpace::used\(\) const \{|bool OldSpace::has_active_finalizer\()' 4 &&
    # mark_chunk_ends_free with its free-list and metadata calls renamed to
    # the harness's no-ops (each exactly once).
    extract_definitions "$d/object_memory_mark_sweep.cc" '^void OldSpace::mark_chunk_ends_free\(\) \{' 1 |
      awk '{ n += gsub(/free_list_\.add_region\(/, "harness_add_region(\\&free_list_, ");
             n += gsub(/GcMetadata::initialize_starts_for_chunk\(/, "harness_initialize_starts(");
             n += gsub(/GcMetadata::initialize_remembered_set_for_chunk\(/, "harness_initialize_remembered(");
             print }
           END { if (n != 3) exit 1 }' &&
    extract_definitions "$src/heap.cc" \
      '^(static uword combined_heap_bytes\(|uword ObjectHeap::reserved_heap_bytes\(\) const \{|static word doubled_heap_limit\(|word ObjectHeap::update_pending_limit\(\) \{|word ObjectHeap::max_external_allocation\(\) \{|void ObjectHeap::unregister_external_allocation\(word size\) \{|int ObjectHeap::next_gc_count\(int count\) \{|void ObjectHeap::record_gc\(GcType type\) \{|GcType ObjectHeap::gc\(bool try_hard\) \{)' 9
  } > "$inc/heap_quota_gc.inc"
}

heap_quota_gc_job() {
  local job="$1" abi="$2" bits="$3" name="$1/$2"
  shift 3
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/$job-$(abi_tag "$abi" "$bits")"
  rm -rf "$inc"
  heap_quota_gc_inc "${CXXV_SRC:-$REPO_ROOT/src}" "$inc" || { echo "FAIL  $name: the functions under test are not found once each"; return 1; }
  cpp_equivalence "$job" "$abi" "$bits" heap_quota_gc "-I$inc" "$@"
}
# heap_quota_gc_mutant NAME ABI BITS OPTIONS-ARRAY FILE PROPERTY FROM TO: a
# mutant of FILE (relative to src/) run with the family's options.
heap_quota_gc_mutant() {
  local name="$1" abi="$2" bits="$3" file="$5" property="$6" from="$7" to="$8"
  local -n heap_quota_gc_options="$4"
  mc_select "$name/$abi" || return 0
  local inc="$ACXX_WORK/$name-$(abi_tag "$abi" "$bits")"
  rm -rf "$inc"
  MUTANT_PREPARE="heap_quota_gc_inc {SRC} $inc" spawn cpp_violation "$name" "$abi" "$bits" heap_quota_gc "$file" \
    "$property" "$from" "$to" "-I$inc" "${heap_quota_gc_options[@]}"
}

for abi in LP64:64 ILP32:32 ILP32-4k:32; do
  a="${abi%:*}" b="${abi#*:}"
  old=HEAP_QUOTA_GC_OLD grow=HEAP_QUOTA_GC_OLD_GROW scavenge=HEAP_QUOTA_GC_SCAVENGE
  if [ "$a" = ILP32-4k ]; then
    HEAP_QUOTA_GC_OLD_4K=(-DTOIT_HOST_SMALL_PAGES "${HEAP_QUOTA_GC_OLD[@]}")
    HEAP_QUOTA_GC_OLD_GROW_4K=(-DTOIT_HOST_SMALL_PAGES "${HEAP_QUOTA_GC_OLD_GROW[@]}")
    HEAP_QUOTA_GC_SCAVENGE_4K=(-DTOIT_HOST_SMALL_PAGES "${HEAP_QUOTA_GC_SCAVENGE[@]}")
    old=HEAP_QUOTA_GC_OLD_4K grow=HEAP_QUOTA_GC_OLD_GROW_4K scavenge=HEAP_QUOTA_GC_SCAVENGE_4K
  fi
  declare -n old_options="$old" grow_options="$grow" scavenge_options="$scavenge"
  spawn heap_quota_gc_job heap-quota-gc-old "$a" "$b" "${old_options[@]}"
  spawn heap_quota_gc_job heap-quota-gc-old-grow "$a" "$b" "${grow_options[@]}"
  spawn heap_quota_gc_job heap-quota-gc-scavenge "$a" "$b" "${scavenge_options[@]}"
  unset -n old_options grow_options scavenge_options
  # Old with a GROW step, PAGES: the chunk installed during the collection
  # emptied by the compaction, unlinked but kept (the family's own mutant).
  heap_quota_gc_mutant heap-quota-gc-old-grow-kept-chunk "$a" "$b" "$grow" third_party/dartino/object_memory_mark_sweep.cc \
    "the heap holds no page outside its spaces but the spare" \
    "    if (top == chunk->start()) {
      ObjectMemory::free_chunk(chunk);" \
    "    if (top == chunk->start()) {"
  # Old, PAGES: a chunk the compaction emptied unlinked but kept.
  heap_quota_gc_mutant heap-quota-gc-old-kept-chunk "$a" "$b" "$old" third_party/dartino/object_memory_mark_sweep.cc \
    "the heap holds no page outside its spaces but the spare" \
    "    if (top == chunk->start()) {
      ObjectMemory::free_chunk(chunk);" \
    "    if (top == chunk->start()) {"
  # Old, TYPE: an old-space collection reported as a scavenge.
  heap_quota_gc_mutant heap-quota-gc-old-type "$a" "$b" "$old" third_party/dartino/two_space_heap.cc \
    "an old-space collection reports itself and clears the promotion failure" \
    "  return compacted ? COMPACTING_GC : FULL_GC;" \
    "  return NEW_SPACE_GC;"
  # Scavenge, NEW: the to-space's chunk not moved to the new space.
  heap_quota_gc_mutant heap-quota-gc-no-survivors "$a" "$b" "$scavenge" third_party/dartino/two_space_heap.cc \
    "the new space ends with exactly one page, the to-space's" \
    "  from.take_survivors(to);
" ""
  # Scavenge, PAGES: the from-space's chunk not kept as the per-heap spare.
  heap_quota_gc_mutant heap-quota-gc-spare-lost "$a" "$b" "$scavenge" third_party/dartino/two_space_heap.cc \
    "the heap holds no page outside its spaces but the spare" \
    "    spare_chunk_ = swap_semi_spaces(*from, *to);" \
    "    swap_semi_spaces(*from, *to);"
  # Scavenge, EXT: the refund added instead of subtracted.
  heap_quota_gc_mutant heap-quota-gc-refund-sign "$a" "$b" "$scavenge" heap.cc \
    "the external bytes change exactly by the refunds of dead registrations" \
    "  uword before = external_memory_.fetch_sub(released);" \
    "  uword before = external_memory_.fetch_add(released);"
  # The TYPE and INV groups' mutants at 32-bit words only: at LP64 Bitwuzla
  # gave no verdict in the fast tier's 600 s (heap-quota-gc-limit/LP64,
  # 2026-12-09); the scavenge family's LP64 class has its mutants above.
  [ "$a" = LP64 ] && continue
  # Scavenge, TYPE: the old-space collection's report dropped.
  heap_quota_gc_mutant heap-quota-gc-type "$a" "$b" "$scavenge" third_party/dartino/two_space_heap.cc \
    "a collection that freed old-space pages reports an old-space collection" \
    "  return collect_old_space(force_compact);" \
    "  collect_old_space(force_compact);
  return NEW_SPACE_GC;"
  # Scavenge, INV: the limit after an old-space collection one byte above an
  # even quota (no overflow: a bit set, not an addition).
  heap_quota_gc_mutant heap-quota-gc-limit "$a" "$b" "$scavenge" heap.cc \
    "the accounting invariant holds after the collection" \
    "    limit_ = max_heap_size_;" \
    "    limit_ = max_heap_size_ | 1;"
done
# The devices' spare page (TOIT_FREERTOS: take_spare_chunk may take a lower
# fresh page and free the shared one).
spawn heap_quota_gc_job heap-quota-gc-freertos ILP32 32 "${HEAP_QUOTA_GC_FREERTOS[@]}"
heap_quota_gc_mutant heap-quota-gc-freertos-candidate-kept ILP32 32 HEAP_QUOTA_GC_FREERTOS third_party/dartino/object_memory.cc \
  "the heap holds no page outside its spaces but the spare" \
  "    free_chunk(candidate);
  }" "  }"
heap_quota_gc_mutant heap-quota-gc-freertos-shared-kept ILP32 32 HEAP_QUOTA_GC_FREERTOS third_party/dartino/object_memory.cc \
  "the heap holds no page outside its spaces but the spare" \
  "      free_chunk(chunk);
      return candidate;" \
  "      return candidate;"
